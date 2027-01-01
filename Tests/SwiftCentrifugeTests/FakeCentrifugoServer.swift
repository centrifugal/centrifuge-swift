import Foundation
import Network
import SwiftProtobuf
@testable import SwiftCentrifuge

/// In-process Centrifugo fake server for tests, speaking the protobuf protocol
/// over a WebSocket (Network.framework). It is intentionally protocol-level and
/// generic: it provides sensible defaults for the connect/subscribe/unsubscribe
/// handshake, captures received commands for assertions, and exposes hooks + raw
/// push senders so new scenarios can be added WITHOUT touching the client under
/// test or this helper.
///
/// This exists because some features (channel compaction, and in future others)
/// are Centrifugo PRO only and can't be exercised against the OSS docker-compose
/// server the other suites use; and because a fake gives deterministic control of
/// timing, errors and reconnects.
///
/// How to extend (most→least common):
///   - Customize a subscribe reply:
///       server.onSubscribe = { channel, req in
///           var r = SubscribeResult(); r.recoverable = true; return r
///       }
///   - Negotiate channel compaction (assign a numeric id when the client offers it):
///       server.onSubscribe = { channel, req in
///           var r = SubscribeResult(); if req.flag & 1 != 0 { r.id = 42 }; return r
///       }
///   - Push to a subscription:
///       server.publishId(42, data)              // by numeric id (compaction)
///       server.publishChannel("news", data)     // by channel name
///   - Fully control any command reply (return nil to fall through):
///       server.onCommand = { cmd in cmd.hasRpc ? errorReply(cmd.id) : nil }
///   - Never reply, leaving the request pending:
///       server.dropCommand = { cmd in cmd.hasRpc }
///   - Send anything the protocol allows:
///       server.sendPush({ var p = Push(); p.disconnect = ...; return p }())
///   - Drive a reconnect:        server.closeConnection()
///   - Assert on what the client sent:  server.received() / server.lastSubscribe()
///
/// `@unchecked Sendable`: all mutable state is guarded by `lock`; `listener`/
/// `queue` are set-once/immutable. The closures are invoked on the server queue.
/// Required because the instance is captured in Network.framework's @Sendable
/// connection/receive handlers, and the test target compiles under Swift 6.
final class FakeCentrifugoServer: @unchecked Sendable {
    typealias PCommand = Centrifugal_Centrifuge_Protocol_Command
    typealias PReply = Centrifugal_Centrifuge_Protocol_Reply
    typealias PPush = Centrifugal_Centrifuge_Protocol_Push
    typealias PSubscribeRequest = Centrifugal_Centrifuge_Protocol_SubscribeRequest
    typealias PSubscribeResult = Centrifugal_Centrifuge_Protocol_SubscribeResult
    typealias PConnectResult = Centrifugal_Centrifuge_Protocol_ConnectResult

    private var listener: NWListener!
    private let queue = DispatchQueue(label: "fake.centrifugo.server")
    private let lock = NSLock()
    private var current: NWConnection?
    private var _received: [PCommand] = []
    private var _accepted = 0
    private var open = Set<ObjectIdentifier>()

    /// connect reply fields. Override to set expires/ttl/data/etc.
    var connectResult: PConnectResult = {
        var res = PConnectResult()
        res.client = "fake-client"; res.version = "0.0.0"; res.ping = 25
        return res
    }()

    /// Full override for any command — return a Reply to send, or nil to fall
    /// through to default handling.
    var onCommand: ((PCommand) -> PReply?)?

    /// Swallow a command without replying — return true to drop it. The client's
    /// request stays outstanding, e.g. so it is still pending when the connection
    /// closes. Checked before `onCommand`; the command is still recorded.
    var dropCommand: ((PCommand) -> Bool)?

    /// Customize the subscribe result per channel (default: empty result).
    var onSubscribe: ((String, PSubscribeRequest) -> PSubscribeResult)?

    var port: UInt16 { listener.port!.rawValue }
    var url: String { "ws://127.0.0.1:\(port)/connection/websocket" }

    /// A copy of all commands received from the client, in order.
    func received() -> [PCommand] { lock.lock(); defer { lock.unlock() }; return _received }

    /// Number of connections accepted so far.
    var accepted: Int { lock.lock(); defer { lock.unlock() }; return _accepted }

    /// Number of accepted connections the client has not closed yet.
    var openConnections: Int { lock.lock(); defer { lock.unlock() }; return open.count }

    /// The most recent subscribe request the client sent, or nil.
    func lastSubscribe() -> PSubscribeRequest? {
        lock.lock(); defer { lock.unlock() }
        return _received.last(where: { $0.hasSubscribe })?.subscribe
    }

    func start() throws {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self = self else { return }
            self.lock.lock()
            self.current = conn
            self._accepted += 1
            self.open.insert(ObjectIdentifier(conn))
            self.lock.unlock()
            conn.start(queue: self.queue)
            self.receive(conn)
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() { listener.cancel(); lock.lock(); current?.cancel(); lock.unlock() }

    /// Close the active connection from the server side, triggering the client's
    /// automatic reconnect.
    func closeConnection() { lock.lock(); let c = current; lock.unlock(); c?.cancel() }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self = self else { return }
            // An error, or the final context without data: the client closed the socket.
            let closed = error != nil || (context?.isFinal == true && (data?.isEmpty ?? true))
            if closed || conn.state == .cancelled {
                self.lock.lock(); self.open.remove(ObjectIdentifier(conn)); self.lock.unlock()
                return
            }
            if let data = data, !data.isEmpty { self.handleFrame(conn, data) }
            self.receive(conn)
        }
    }

    private func handleFrame(_ conn: NWConnection, _ data: Data) {
        let stream = InputStream(data: data)
        stream.open()
        defer { stream.close() }
        while true {
            guard let cmd = try? BinaryDelimited.parse(messageType: PCommand.self, from: stream) else { break }
            dispatch(conn, cmd)
        }
    }

    private func dispatch(_ conn: NWConnection, _ cmd: PCommand) {
        lock.lock(); _received.append(cmd); lock.unlock()

        if dropCommand?(cmd) == true { return }

        if let onCommand = onCommand, let reply = onCommand(cmd) {
            send(conn, reply)
            return
        }

        if cmd.hasConnect {
            var r = PReply(); r.id = cmd.id; r.connect = connectResult
            send(conn, r)
        } else if cmd.hasSubscribe {
            let res = onSubscribe?(cmd.subscribe.channel, cmd.subscribe) ?? PSubscribeResult()
            var r = PReply(); r.id = cmd.id; r.subscribe = res
            send(conn, r)
        } else if cmd.hasUnsubscribe {
            var r = PReply(); r.id = cmd.id; r.unsubscribe = Centrifugal_Centrifuge_Protocol_UnsubscribeResult()
            send(conn, r)
        } else if cmd.id != 0 {
            // Reply to anything else with an empty result to avoid client timeouts.
            var r = PReply(); r.id = cmd.id
            send(conn, r)
        }
    }

    // --- raw escape hatches ---------------------------------------------------

    private func send(_ conn: NWConnection?, _ reply: PReply) { send(conn, [reply]) }

    private func send(_ conn: NWConnection?, _ replies: [PReply], followedBy raw: Data = Data(), text: Bool = false) {
        // No live connection: drop the send rather than trap. A test that needed
        // it then fails on its own wait with a description of what did not
        // arrive, instead of a force-unwrap taking down the whole test process
        // and every other suite's results with it.
        guard let conn else { return }
        let out = OutputStream.toMemory()
        out.open()
        for reply in replies {
            try? BinaryDelimited.serialize(message: reply, to: out)
        }
        out.close()
        let data = (out.property(forKey: .dataWrittenToMemoryStreamKey) as! Data) + raw
        let meta = NWProtocolWebSocket.Metadata(opcode: text ? .text : .binary)
        let ctx = NWConnection.ContentContext(identifier: "send", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func currentConn() -> NWConnection? { lock.lock(); defer { lock.unlock() }; return current }

    /// Send a raw reply to the active connection.
    func sendReply(_ reply: PReply) { send(currentConn(), reply) }

    /// Send several raw replies to the active connection in one WebSocket frame.
    /// `raw` is added to the frame as it is, e.g. to send what isn't the protocol.
    func sendFrame(_ replies: [PReply], followedBy raw: Data = Data()) { send(currentConn(), replies, followedBy: raw) }

    /// Send a text frame: the Protobuf protocol has binary ones only.
    func sendText(_ text: String) { send(currentConn(), [], followedBy: Data(text.utf8), text: true) }

    /// Send a raw push (wrapped in a reply) to the active connection.
    func sendPush(_ push: PPush) { var r = PReply(); r.push = push; sendReply(r) }

    /// Send a Disconnect push (e.g. code 3014 state invalidated). Centrifugo can
    /// also deliver disconnects as WebSocket close frames; both funnel through the
    /// client's processDisconnect.
    func disconnect(_ code: UInt32, _ reason: String) {
        var d = Centrifugal_Centrifuge_Protocol_Disconnect()
        d.code = code
        d.reason = reason
        var push = PPush()
        push.disconnect = d
        sendPush(push)
    }

    /// Send an Unsubscribe push for a channel (e.g. code 2502 state invalidated).
    func unsubscribe(_ channel: String, _ code: UInt32, _ reason: String) {
        var u = Centrifugal_Centrifuge_Protocol_Unsubscribe()
        u.code = code
        u.reason = reason
        var push = PPush()
        push.channel = channel
        push.unsubscribe = u
        sendPush(push)
    }

    // --- typed push senders ---------------------------------------------------
    //
    // Channel compaction pushes carry a numeric id and no channel; otherwise the
    // channel name is used. The *Id variants address by numeric id, the *Channel
    // variants by channel name.

    func publishId(_ id: Int64, _ data: Data) {
        var pub = Centrifugal_Centrifuge_Protocol_Publication(); pub.data = data
        var push = PPush(); push.id = id; push.pub = pub
        sendPush(push)
    }

    /// Publish to a channel. Pass `delta: true` to mark the payload as a delta
    /// from the previously published value (only makes sense when the subscribe
    /// result negotiated delta compression).
    func publishChannel(_ channel: String, _ data: Data, delta: Bool = false) {
        var pub = Centrifugal_Centrifuge_Protocol_Publication(); pub.data = data; pub.delta = delta
        var push = PPush(); push.channel = channel; push.pub = pub
        sendPush(push)
    }

    func joinId(_ id: Int64, _ client: String) {
        var info = Centrifugal_Centrifuge_Protocol_ClientInfo(); info.client = client
        var join = Centrifugal_Centrifuge_Protocol_Join(); join.info = info
        var push = PPush(); push.id = id; push.join = join
        sendPush(push)
    }

    func leaveId(_ id: Int64, _ client: String) {
        var info = Centrifugal_Centrifuge_Protocol_ClientInfo(); info.client = client
        var leave = Centrifugal_Centrifuge_Protocol_Leave(); leave.info = info
        var push = PPush(); push.id = id; push.leave = leave
        sendPush(push)
    }
}
