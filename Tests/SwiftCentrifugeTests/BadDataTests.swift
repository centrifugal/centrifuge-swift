import Foundation
import Testing
@testable import SwiftCentrifuge

/// Data that can't be decoded, usually the login page of a public network: it may
/// stand in place of a message, so the client must tell the app and reconnect.
@Suite(.serialized, .timeLimit(.minutes(1)))
final class BadDataTests: @unchecked Sendable {

    private final class ClientDelegate: CentrifugeClientDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
        var onConnectedHandler: (() -> Void)?

        private func add(_ event: String) { lock.lock(); _events.append(event); lock.unlock() }

        func onConnecting(_ c: CentrifugeClient, _ e: CentrifugeConnectingEvent) { add("connecting \(e.code)") }
        func onConnected(_ c: CentrifugeClient, _ e: CentrifugeConnectedEvent) { add("connected"); onConnectedHandler?() }
        func onDisconnected(_ c: CentrifugeClient, _ e: CentrifugeDisconnectedEvent) { add("disconnected \(e.code)") }
        func onMessage(_ c: CentrifugeClient, _ e: CentrifugeMessageEvent) {
            add("message \(String(decoding: e.data, as: UTF8.self))")
        }
        func onError(_ c: CentrifugeClient, _ e: CentrifugeErrorEvent) {
            if case CentrifugeError.transportError = e.error { add("transport error") } else { add("error \(e.error)") }
        }
    }

    private let server = FakeCentrifugoServer()
    private let delegate = ClientDelegate()
    private let loginPage = Data("<html>Please log in</html>".utf8)

    init() throws { try server.start() }

    deinit { server.stop() }

    private func client(minDelay: Double, maxDelay: Double, native: Bool = false) -> CentrifugeClient {
        var cfg = CentrifugeClientConfig()
        cfg.minReconnectDelay = minDelay
        cfg.maxReconnectDelay = maxDelay
        cfg.useNativeWebSocket = native
        return CentrifugeClient(endpoint: server.url, config: cfg, delegate: delegate)
    }

    private func message(_ text: String) -> FakeCentrifugoServer.PReply {
        var reply = FakeCentrifugoServer.PReply()
        reply.push.message.data = Data(text.utf8)
        return reply
    }

    @Test func reconnectsWithAnErrorEvent() async throws {
        let first = Expectation("connected"), second = Expectation("connected again")
        second.expectedFulfillmentCount = 2
        delegate.onConnectedHandler = { first.fulfill(); second.fulfill() }
        let client = self.client(minDelay: 0.01, maxDelay: 0.05)
        client.connect()
        defer { client.disconnect() }
        await fulfillment(of: [first], within: 5)

        // What came before the bad data is handled, what follows it isn't.
        server.sendFrame([message("before")], followedBy: loginPage)
        server.sendReply(message("after"))
        await fulfillment(of: [second], within: 5)

        #expect(delegate.events == [
            "connecting 0", "connected", "message before", "transport error", "connecting 1", "connected",
        ])
    }

    /// The Protobuf protocol has binary frames only.
    @Test(arguments: [false, true], [Data("<html>Please log in</html>".utf8), Data([0x3C, 0x68, 0xE9, 0x3E])])
    func reconnectsOnATextFrame(native: Bool, text: Data) async throws {
        let first = Expectation("connected"), second = Expectation("connected again")
        second.expectedFulfillmentCount = 2
        delegate.onConnectedHandler = { first.fulfill(); second.fulfill() }
        let client = self.client(minDelay: 0.01, maxDelay: 0.05, native: native)
        client.connect()
        defer { client.disconnect() }
        await fulfillment(of: [first], within: 5)

        server.sendText(text)
        await fulfillment(of: [second], within: 5)
        #expect(delegate.events == ["connecting 0", "connected", "transport error", "connecting 1", "connected"])
    }

    @Test func reconnectsWhenItComesInsteadOfTheConnectReply() async throws {
        let connected = Expectation("connected")
        delegate.onConnectedHandler = { connected.fulfill() }
        server.dropCommand = { [unowned server, loginPage] cmd in
            guard cmd.hasConnect, server.accepted == 1 else { return false }
            server.sendFrame([], followedBy: loginPage)
            return true
        }
        let client = self.client(minDelay: 0.01, maxDelay: 0.05)
        client.connect()
        defer { client.disconnect() }
        await fulfillment(of: [connected], within: 5)
        #expect(delegate.events == ["connecting 0", "transport error", "connected"])
    }

    /// A faulty server may send it after every connect, which alone starts the
    /// delay from the minimum.
    @Test func delayGrowsWhileConnectionsEndThisWay() async throws {
        delegate.onConnectedHandler = { [unowned server, loginPage] in server.sendFrame([], followedBy: loginPage) }
        let client = self.client(minDelay: 0.02, maxDelay: 30)
        client.connect()
        defer { client.disconnect() }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        // About 50 or more with a delay that doesn't grow.
        #expect((2...20).contains(server.accepted), "\(server.accepted) connections")
    }
}
