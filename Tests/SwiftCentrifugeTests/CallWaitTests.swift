import Foundation
import Network
import SwiftProtobuf
import Testing
@testable import SwiftCentrifuge

/// Calls made while the client is connecting wait for the connection, also
/// across a reconnect; only disconnect() (or their timeout) ends the wait.
@Suite(.serialized, .timeLimit(.minutes(1)))
final class CallWaitTests: @unchecked Sendable {

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        var get: T { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    }

    private let server: FakeCentrifugoServer

    init() throws {
        server = FakeCentrifugoServer()
        try server.start()
    }

    deinit {
        server.stop()
    }

    private func makeClient() -> CentrifugeClient {
        var cfg = CentrifugeClientConfig()
        cfg.minReconnectDelay = 0.05
        cfg.maxReconnectDelay = 0.2
        return CentrifugeClient(endpoint: server.url, config: cfg)
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @Test func callWaitsAcrossReconnect() async throws {
        let firstConnect = Box(true)
        server.dropCommand = { cmd in
            guard cmd.hasConnect, firstConnect.get else { return false }
            firstConnect.set(false)
            return true
        }
        let client = makeClient()
        client.connect()
        defer { client.disconnect() }
        #expect(await waitUntil(3) { self.server.received().contains(where: \.hasConnect) })

        let done = Expectation("rpc completed")
        let failure = Box<Error?>(nil)
        client.rpc(method: "m", data: Data()) { res in
            if case .failure(let error) = res { failure.set(error) }
            done.fulfill()
        }
        // The first attempt fails; the client reconnects and the call goes out then.
        server.closeConnection()
        await fulfillment(of: done, within: 5)
        #expect(failure.get == nil, "rpc failed: \(String(describing: failure.get))")
        #expect(!server.received().filter(\.hasRpc).isEmpty)
    }

    @Test func disconnectEndsTheWait() async throws {
        server.dropCommand = { cmd in cmd.hasConnect }
        let client = makeClient()
        client.connect()
        #expect(await waitUntil(3) { self.server.received().contains(where: \.hasConnect) })

        let done = Expectation("rpc completed")
        let failure = Box<Error?>(nil)
        client.rpc(method: "m", data: Data()) { res in
            if case .failure(let error) = res { failure.set(error) }
            done.fulfill()
        }
        client.disconnect()
        await fulfillment(of: done, within: 3)
        if case CentrifugeError.clientDisconnected? = failure.get {} else {
            Issue.record("expected clientDisconnected, got \(String(describing: failure.get))")
        }
    }

    /// Calls made one after the other reach the server in that order.
    @Test func callsMadeWhileConnectingKeepTheirOrder() async throws {
        let hold = Box(true)
        server.dropCommand = { cmd in cmd.hasConnect && hold.get }
        let client = makeClient()
        client.connect()
        defer { client.disconnect() }
        #expect(await waitUntil(3) { self.server.received().contains(where: \.hasConnect) })

        for i in 1...40 {
            client.rpc(method: "\(i)", data: Data()) { _ in }
        }
        hold.set(false)
        server.closeConnection()
        #expect(await waitUntil(5) { self.server.received().filter(\.hasRpc).count == 40 })
        #expect(server.received().filter(\.hasRpc).map(\.rpc.method) == (1...40).map { "\($0)" })
    }

    @Test func callsMadeWhileSubscribingKeepTheirOrder() async throws {
        let hold = Box(true)
        server.dropCommand = { cmd in cmd.hasSubscribe && hold.get }
        let client = makeClient()
        let delegate = NoopSubscriptionDelegate()
        let sub = try client.newSubscription(channel: "news", delegate: delegate)
        client.connect()
        defer { client.disconnect() }
        sub.subscribe()
        #expect(await waitUntil(3) { self.server.received().contains(where: \.hasSubscribe) })

        for i in 1...40 {
            sub.publish(data: Data("\(i)".utf8)) { _ in }
        }
        hold.set(false)
        server.closeConnection()
        #expect(await waitUntil(5) { self.server.received().filter(\.hasPublish).count == 40 })
        let order = server.received().filter(\.hasPublish).map { String(decoding: $0.publish.data, as: UTF8.self) }
        #expect(order == (1...40).map { "\($0)" })
    }

    private final class NoopSubscriptionDelegate: CentrifugeSubscriptionDelegate {}
}
