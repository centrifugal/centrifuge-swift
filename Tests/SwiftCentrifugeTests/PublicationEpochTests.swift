import Foundation
import Network
import SwiftProtobuf
import Testing
@testable import SwiftCentrifuge

/// Tests for taking the stream epoch from a publication. Subscribing to a channel
/// nobody has published to yet may give an epoch the client can't keep (empty, or
/// a placeholder chosen by the server): the stream is created by the first
/// publication, which carries the real epoch. A later resubscribe with recovery
/// must send that epoch. Private subscription fields aren't readable, so the
/// position is asserted over the wire against the in-process FakeCentrifugoServer.
@Suite(.serialized, .timeLimit(.minutes(1)))
final class PublicationEpochTests: @unchecked Sendable {

    private final class SubDelegate: CentrifugeSubscriptionDelegate, @unchecked Sendable {
        var onSub: (() -> Void)?
        var onPub: (() -> Void)?
        func onSubscribed(_ s: CentrifugeSubscription, _ e: CentrifugeSubscribedEvent) { onSub?() }
        func onPublication(_ s: CentrifugeSubscription, _ e: CentrifugePublicationEvent) { onPub?() }
    }

    private final class ClientDelegate: CentrifugeClientDelegate, @unchecked Sendable {
        var onServerSub: (() -> Void)?
        var onServerPub: (() -> Void)?
        func onSubscribed(_ c: CentrifugeClient, _ e: CentrifugeServerSubscribedEvent) { onServerSub?() }
        func onPublication(_ c: CentrifugeClient, _ e: CentrifugeServerPublicationEvent) { onServerPub?() }
    }

    private let server: FakeCentrifugoServer

    init() throws {
        server = FakeCentrifugoServer()
        try server.start()
    }

    deinit {
        server.stop()
    }

    private func clientConfig() -> CentrifugeClientConfig {
        var cfg = CentrifugeClientConfig()
        cfg.minReconnectDelay = 0.05
        cfg.maxReconnectDelay = 0.2
        return cfg
    }

    private func publish(_ channel: String, offset: UInt64, epoch: String) {
        var pub = Centrifugal_Centrifuge_Protocol_Publication()
        pub.data = Data("{}".utf8)
        pub.offset = offset
        pub.epoch = epoch
        var push = FakeCentrifugoServer.PPush()
        push.channel = channel
        push.pub = pub
        server.sendPush(push)
    }

    /// Subscribes with the given epoch/offset in the subscribe result, delivers the
    /// given publications, reconnects and returns the resubscribe request.
    private func resubscribeAfter(
        subscribeEpoch: String, subscribeOffset: UInt64, pubs: [(UInt64, String)]
    ) async throws -> Centrifugal_Centrifuge_Protocol_SubscribeRequest {
        server.onSubscribe = { _, _ in
            var r = FakeCentrifugoServer.PSubscribeResult()
            r.recoverable = true
            r.epoch = subscribeEpoch
            r.offset = subscribeOffset
            return r
        }
        let client = CentrifugeClient(endpoint: server.url, config: clientConfig())
        client.connect()
        defer { client.disconnect() }

        let firstSubscribed = Expectation("first subscribed")
        let resubscribed = Expectation("resubscribed")
        let published = Expectation("publications")
        published.expectedFulfillmentCount = pubs.count
        var subCount = 0
        let d = SubDelegate()
        d.onSub = {
            subCount += 1
            if subCount == 1 { firstSubscribed.fulfill() } else { resubscribed.fulfill() }
        }
        d.onPub = { published.fulfill() }
        let sub = try client.newSubscription(channel: "ch", delegate: d, config: CentrifugeSubscriptionConfig())
        sub.subscribe()
        await fulfillment(of: firstSubscribed, within: 5)

        for (offset, epoch) in pubs {
            publish("ch", offset: offset, epoch: epoch)
        }
        await fulfillment(of: published, within: 5)

        server.closeConnection()
        await fulfillment(of: resubscribed, within: 8)
        return try #require(server.lastSubscribe())
    }

    @Test func placeholderEpochReplacedByFirstPublication() async throws {
        let req = try await resubscribeAfter(subscribeEpoch: "-", subscribeOffset: 0, pubs: [(1, "E1")])
        #expect(req.recover)
        #expect(req.epoch == "E1", "resubscribe must carry the epoch of the first publication")
        #expect(req.offset == 1)
    }

    @Test func emptyEpochReplacedByFirstPublication() async throws {
        let req = try await resubscribeAfter(subscribeEpoch: "", subscribeOffset: 0, pubs: [(1, "E1")])
        #expect(req.recover)
        #expect(req.epoch == "E1", "resubscribe must carry the epoch of the first publication")
        #expect(req.offset == 1)
    }

    @Test func publicationWithoutEpochKeepsEpoch() async throws {
        let req = try await resubscribeAfter(subscribeEpoch: "abc", subscribeOffset: 5, pubs: [(6, "")])
        #expect(req.recover)
        #expect(req.epoch == "abc", "a publication without epoch must not clear the known one")
        #expect(req.offset == 6)
    }

    @Test func serverSubPlaceholderEpochReplacedByFirstPublication() async throws {
        server.onCommand = { cmd in
            guard cmd.hasConnect else { return nil }
            var result = FakeCentrifugoServer.PConnectResult()
            result.client = "fake-client"
            var subResult = FakeCentrifugoServer.PSubscribeResult()
            subResult.recoverable = true
            subResult.epoch = "-"
            subResult.offset = 0
            result.subs = ["news": subResult]
            var reply = FakeCentrifugoServer.PReply()
            reply.id = cmd.id
            reply.connect = result
            return reply
        }

        let cd = ClientDelegate()
        let firstServerSub = Expectation("first server sub")
        let resubscribed = Expectation("resubscribed after reconnect")
        let published = Expectation("publication")
        var subCount = 0
        cd.onServerSub = {
            subCount += 1
            if subCount == 1 { firstServerSub.fulfill() } else { resubscribed.fulfill() }
        }
        cd.onServerPub = { published.fulfill() }
        let client = CentrifugeClient(endpoint: server.url, config: clientConfig(), delegate: cd)
        client.connect()
        defer { client.disconnect() }
        await fulfillment(of: firstServerSub, within: 5)

        publish("news", offset: 1, epoch: "E1")
        await fulfillment(of: published, within: 5)

        server.closeConnection()
        await fulfillment(of: resubscribed, within: 8)

        let req = try #require(
            server.received().last(where: { $0.hasConnect })?.connect.subs["news"],
            "reconnect must request recovery for the server-side sub"
        )
        #expect(req.recover)
        #expect(req.epoch == "E1", "reconnect must carry the epoch of the first publication")
        #expect(req.offset == 1)
    }
}
