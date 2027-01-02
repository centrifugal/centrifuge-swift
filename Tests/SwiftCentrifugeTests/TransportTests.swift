import Foundation
import Network
import SwiftProtobuf
import Testing
@testable import SwiftCentrifuge

/// Connection lifecycle tests over both transports: the client opens a new
/// transport for every connection attempt, closes the old one itself (also on a
/// dead link or mid-handshake), and limits the opening handshake by
/// `config.timeout`.
@Suite(.serialized, .timeLimit(.minutes(1)))
final class TransportTests: @unchecked Sendable {

    private final class ClientDelegate: CentrifugeClientDelegate, @unchecked Sendable {
        let lock = NSLock()
        var connected = 0
        var connecting = 0
        var errors: [Error] = []
        var onConn: (() -> Void)?
        var onErr: ((CentrifugeErrorEvent) -> Void)?
        func onConnected(_ c: CentrifugeClient, _ e: CentrifugeConnectedEvent) {
            lock.lock(); connected += 1; lock.unlock()
            onConn?()
        }
        func onConnecting(_ c: CentrifugeClient, _ e: CentrifugeConnectingEvent) {
            lock.lock(); connecting += 1; lock.unlock()
        }
        func onError(_ c: CentrifugeClient, _ e: CentrifugeErrorEvent) {
            lock.lock(); errors.append(e.error); lock.unlock()
            onErr?(e)
        }
        var connectingCount: Int { lock.lock(); defer { lock.unlock() }; return connecting }
        var connectedCount: Int { lock.lock(); defer { lock.unlock() }; return connected }
    }

    private struct NoLogger: CentrifugeLogger {
        func log(level: CentrifugeLoggerLevel, message: @autoclosure () -> String,
                 file: StaticString, function: StaticString, line: UInt) {}
    }

    private final class SubDelegate: CentrifugeSubscriptionDelegate, @unchecked Sendable {
        var onSub: (() -> Void)?
        var onPub: ((CentrifugePublicationEvent) -> Void)?
        func onSubscribed(_ s: CentrifugeSubscription, _ e: CentrifugeSubscribedEvent) { onSub?() }
        func onPublication(_ s: CentrifugeSubscription, _ e: CentrifugePublicationEvent) { onPub?(e) }
    }

    /// Accepts TCP connections and never answers: a server (or a proxy) that hangs
    /// in the WebSocket upgrade.
    private final class SilentTCPServer: @unchecked Sendable {
        private var listener: NWListener!
        private let queue = DispatchQueue(label: "silent.tcp.server")
        private let lock = NSLock()
        private var _accepted = 0
        private var open = Set<ObjectIdentifier>()

        var port: UInt16 { listener.port!.rawValue }
        var url: String { "ws://127.0.0.1:\(port)/connection/websocket" }
        var accepted: Int { lock.lock(); defer { lock.unlock() }; return _accepted }
        var openConnections: Int { lock.lock(); defer { lock.unlock() }; return open.count }

        func start() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] conn in
                guard let self = self else { return }
                self.lock.lock(); self._accepted += 1; self.open.insert(ObjectIdentifier(conn)); self.lock.unlock()
                conn.start(queue: self.queue)
                self.receive(conn)
            }
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
        }

        func stop() { listener.cancel() }

        private func receive(_ conn: NWConnection) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, isComplete, error in
                guard let self = self else { return }
                if isComplete || error != nil {
                    self.lock.lock(); self.open.remove(ObjectIdentifier(conn)); self.lock.unlock()
                    conn.cancel()
                    return
                }
                self.receive(conn)
            }
        }
    }

    private func makeConfig(native: Bool) -> CentrifugeClientConfig {
        var cfg = CentrifugeClientConfig()
        cfg.useNativeWebSocket = native
        cfg.minReconnectDelay = 0.05
        cfg.maxReconnectDelay = 0.2
        return cfg
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// A link that goes dead without closing (no data, no FIN): the client notices
    /// the missing pings and must reconnect at once, without waiting for the old
    /// socket to close - it never will.
    @Test(arguments: [false, true])
    func deadLinkReconnects(native: Bool) async throws {
        let server = FakeCentrifugoServer()
        var res = FakeCentrifugoServer.PConnectResult()
        res.client = "fake-client"; res.version = "0.0.0"; res.ping = 1
        server.connectResult = res
        try server.start()
        defer { server.stop() }
        let proxy = BlackholeProxy(upstreamPort: server.port)
        try proxy.start()
        defer { proxy.stop() }

        var cfg = makeConfig(native: native)
        cfg.maxServerPingDelay = 0.3
        let delegate = ClientDelegate()
        let first = Expectation("connected")
        let second = Expectation("reconnected after the link went dead")
        second.expectedFulfillmentCount = 2
        delegate.onConn = { first.fulfill(); second.fulfill() }
        let client = CentrifugeClient(endpoint: proxy.url, config: cfg, delegate: delegate)
        client.connect()
        defer { client.disconnect() }

        await fulfillment(of: first, within: 5)
        proxy.blackhole()
        await fulfillment(of: second, within: 5)
        #expect(proxy.accepted == 2)
        // The dead socket is closed by the client, not left behind.
        #expect(await waitUntil(3) { proxy.openConnections == 1 }, "open connections: \(proxy.openConnections)")
    }

    /// A server that accepts the TCP connection but never answers the upgrade: each
    /// attempt fails after `config.timeout` with an error event and the client
    /// retries. `disconnect()` closes the socket of the attempt in progress, and a
    /// later `connect()` starts a new attempt.
    @Test(arguments: [false, true])
    func hangingHandshakeTimesOut(native: Bool) async throws {
        let server = SilentTCPServer()
        try server.start()
        defer { server.stop() }

        var cfg = makeConfig(native: native)
        cfg.timeout = 0.5
        let delegate = ClientDelegate()
        let timedOut = Expectation("transport timeout reported")
        timedOut.expectedFulfillmentCount = 2
        delegate.onErr = { e in
            if case CentrifugeError.transportError(let error) = e.error,
               case CentrifugeError.timeout? = error as? CentrifugeError {
                timedOut.fulfill()
            }
        }
        let client = CentrifugeClient(endpoint: server.url, config: cfg, delegate: delegate)
        client.connect()
        defer { client.disconnect() }

        await fulfillment(of: timedOut, within: 5)
        #expect(await waitUntil(3) { server.accepted >= 3 }, "accepted: \(server.accepted)")
        #expect(client.state == .connecting)

        client.disconnect()
        #expect(await waitUntil(3) { server.openConnections == 0 }, "open connections: \(server.openConnections)")

        let before = server.accepted
        client.connect()
        #expect(await waitUntil(3) { server.accepted > before }, "connect() after disconnect() made no attempt")
    }

    /// Attempts given up just as the server answers their handshake leave no connection
    /// open. A server that waits for the client would keep each of them.
    @Test func closedAsHandshakeEnds() async throws {
        let server = RawWebSocketServer()
        // Around the 200 ms after which each is given up.
        server.upgradeDelay = { n in 0.190 + Double(n % 20) / 1000 }
        try server.start()
        defer { server.stop() }

        let queue = DispatchQueue(label: "sync")
        let url = try #require(URL(string: server.url))
        for _ in 0..<60 {
            queue.async {
                let ws = NativeWebSocket(
                    request: URLRequest(url: url), urlSessionConfigurationProvider: nil,
                    tlsSkipVerify: false, tlsChallengeHandler: nil, queue: queue,
                    log: NoLogger())
                ws.connect()
                queue.asyncAfter(deadline: .now() + 0.2) { ws.close() }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await waitUntil(3) { server.upgraded == 60 }, "upgrades: \(server.upgraded)")
        #expect(await waitUntil(5) { server.openConnections == 0 }, "open connections: \(server.openConnections)")
    }

    /// The same when the app lets go of the client at that moment, with or without a
    /// disconnect() before.
    @Test(arguments: [true, false])
    func clientReleasedAsHandshakeEnds(disconnect: Bool) async throws {
        let server = RawWebSocketServer()
        server.upgradeDelay = { n in 0.190 + Double(n % 20) / 1000 }
        try server.start()
        defer { server.stop() }

        for _ in 0..<100 {
            let client = CentrifugeClient(endpoint: server.url, config: makeConfig(native: true))
            client.connect()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                if disconnect { client.disconnect() }
                // The last reference goes away here.
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await waitUntil(3) { server.upgraded == 100 }, "upgrades: \(server.upgraded)")
        #expect(await waitUntil(5) { server.openConnections == 0 }, "open connections: \(server.openConnections)")
    }

    /// Messages larger than 1 MiB (URLSessionWebSocketTask's default limit) are
    /// delivered; the server decides how large a message may be.
    @Test(arguments: [false, true])
    func largeMessageDelivered(native: Bool) async throws {
        let server = FakeCentrifugoServer()
        try server.start()
        defer { server.stop() }

        let delegate = ClientDelegate()
        let client = CentrifugeClient(endpoint: server.url, config: makeConfig(native: native), delegate: delegate)
        client.connect()
        defer { client.disconnect() }

        let subscribed = Expectation("subscribed")
        let published = Expectation("large publication")
        let size = 2 * 1024 * 1024
        let d = SubDelegate()
        d.onSub = { subscribed.fulfill() }
        d.onPub = { e in if e.data.count == size { published.fulfill() } }
        let sub = try client.newSubscription(channel: "big", delegate: d)
        sub.subscribe()
        await fulfillment(of: subscribed, within: 5)

        server.publishChannel("big", Data(repeating: 0x61, count: size))
        await fulfillment(of: published, within: 10)
        #expect(delegate.connectingCount == 1, "the client reconnected \(delegate.connectingCount - 1) time(s)")
    }

    /// A message that ends the connection (here a disconnect push) also ends the
    /// frame it came in: the rest of the frame is not delivered.
    @Test(arguments: [false, true])
    func restOfFrameDroppedAfterDisconnectPush(native: Bool) async throws {
        let server = FakeCentrifugoServer()
        try server.start()
        defer { server.stop() }

        let client = CentrifugeClient(endpoint: server.url, config: makeConfig(native: native))
        client.connect()
        defer { client.disconnect() }

        let subscribed = Expectation("subscribed")
        let published = Expectation("publication after the disconnect push")
        published.isInverted = true
        let d = SubDelegate()
        d.onSub = { subscribed.fulfill() }
        d.onPub = { _ in published.fulfill() }
        let sub = try client.newSubscription(channel: "ch", delegate: d)
        sub.subscribe()
        await fulfillment(of: subscribed, within: 5)

        var disconnect = Centrifugal_Centrifuge_Protocol_Disconnect()
        disconnect.code = 3000
        disconnect.reason = "reconnect"
        var r1 = FakeCentrifugoServer.PReply()
        r1.push.disconnect = disconnect
        var pub = Centrifugal_Centrifuge_Protocol_Publication()
        pub.data = Data("{}".utf8)
        var r2 = FakeCentrifugoServer.PReply()
        r2.push.channel = "ch"
        r2.push.pub = pub
        server.sendFrame([r1, r2])

        await fulfillment(of: published, within: 0.5)
    }

    /// Many short-lived connections in a row: every attempt has its own socket,
    /// which is closed and released while the server may still be sending.
    @Test(arguments: [false, true])
    func rapidReconnectsAreSafe(native: Bool) async throws {
        let server = FakeCentrifugoServer()
        try server.start()
        defer { server.stop() }

        let delegate = ClientDelegate()
        let client = CentrifugeClient(endpoint: server.url, config: makeConfig(native: native), delegate: delegate)
        defer { client.disconnect() }
        for i in 1...150 {
            client.connect()
            #expect(await waitUntil(3) { delegate.connectedCount == i }, "connect \(i)")
            // Keep the server writing while the client closes the socket.
            for _ in 0..<20 { server.publishChannel("ch", Data(repeating: 0x61, count: 1024)) }
            client.disconnect()
        }
    }

    /// Receiving a large message takes time linear in its size (it was quadratic
    /// on the Starscream transport: 8 MB took seconds).
    @Test(arguments: [false, true])
    func largeMessageReceivedQuickly(native: Bool) async throws {
        let server = FakeCentrifugoServer()
        try server.start()
        defer { server.stop() }

        let client = CentrifugeClient(endpoint: server.url, config: makeConfig(native: native))
        client.connect()
        defer { client.disconnect() }

        let subscribed = Expectation("subscribed")
        let published = Expectation("large publication")
        let size = 16 * 1024 * 1024
        let d = SubDelegate()
        d.onSub = { subscribed.fulfill() }
        d.onPub = { e in if e.data.count == size { published.fulfill() } }
        let sub = try client.newSubscription(channel: "big", delegate: d)
        sub.subscribe()
        await fulfillment(of: subscribed, within: 5)

        server.publishChannel("big", Data(repeating: 0x61, count: size))
        await fulfillment(of: published, within: 3)
    }

    /// A frame whose header is split across reads (a complete frame and the first
    /// bytes of the next one arrive together, the rest later) is delivered once the
    /// rest arrives. The header's length must not be read before it's all there.
    @Test(arguments: [300, 70000], [2, 3, 5, 9])
    func frameHeaderSplitAcrossReads(size: Int, split: Int) async throws {
        let server = RawWebSocketServer()
        let prefixSize = Locked(0)
        server.onCommand = { cmd in
            guard cmd.hasConnect else { return }
            var result = Centrifugal_Centrifuge_Protocol_ConnectResult()
            result.client = "raw-client"
            result.data = Data(repeating: 0x61, count: size)
            var reply = RawWebSocketServer.PReply()
            reply.id = cmd.id
            reply.connect = result
            // A complete frame first: a message push of the current prefix size.
            var first = RawWebSocketServer.PReply()
            first.push.message.data = Data(repeating: 0x62, count: prefixSize.get)
            let head = RawWebSocketServer.frame(RawWebSocketServer.payload([first]))
            let frame = RawWebSocketServer.frame(RawWebSocketServer.payload([reply]))
            server.write(head + frame.prefix(split))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                server.write(frame.dropFirst(split))
            }
        }
        try server.start()
        defer { server.stop() }

        final class Delegate: CentrifugeClientDelegate, @unchecked Sendable {
            let count = Locked(0)
            let size: Int
            init(size: Int) { self.size = size }
            func onConnected(_ c: CentrifugeClient, _ e: CentrifugeConnectedEvent) {
                if e.data?.count == size { count.set(count.get + 1) }
            }
        }
        let delegate = Delegate(size: size)
        var cfg = makeConfig(native: false)
        cfg.timeout = 3
        let client = CentrifugeClient(endpoint: server.url, config: cfg, delegate: delegate)
        defer { client.disconnect() }
        var expected = 0
        for prefix in [0, 200, 1500] {
            for _ in 0..<3 {
                prefixSize.set(prefix)
                expected += 1
                client.connect()
                let ok = await waitUntil(1.5) { delegate.count.get == expected }
                #expect(ok, "connect reply not delivered (prefix \(prefix))")
                if !ok { return }
                client.disconnect()
            }
        }
    }

    private final class Locked<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        var get: T { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    }
}
