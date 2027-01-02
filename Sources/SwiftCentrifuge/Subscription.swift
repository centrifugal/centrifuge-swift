//
//  Subscription.swift
//  SwiftCentrifuge
//
//  Created by Alexander Emelin on 03/01/2019.
//  Copyright © 2019 Alexander Emelin. All rights reserved.
//

import Foundation

public typealias CentrifugeSubscriptionTokenGetter = (_ event: CentrifugeSubscriptionTokenEvent, _ completion: @escaping (Result<String, Error>) -> Void) -> Void

public typealias CentrifugeSubscriptionStateGetter = (_ event: CentrifugeSubscriptionGetStateEvent, _ completion: @escaping (Result<CentrifugeStreamPosition, Error>) -> Void) -> Void


public enum DeltaType: String {
    case fossil
}

public struct CentrifugeSubscriptionConfig {
    public init(minResubscribeDelay: Double = 0.5, maxResubscribeDelay: Double = 20.0, token: String = "", data: Data? = nil, since: CentrifugeStreamPosition? = nil, positioned: Bool = false, recoverable: Bool = false, joinLeave: Bool = false, tokenGetter: CentrifugeSubscriptionTokenGetter? = nil, delta: DeltaType? = nil, tagsFilter: CentrifugeFilterNode? = nil, stateGetter: CentrifugeSubscriptionStateGetter? = nil) {
        self.minResubscribeDelay = minResubscribeDelay
        self.maxResubscribeDelay = maxResubscribeDelay
        self.token = token
        self.tokenGetter = tokenGetter
        self.data = data
        self.since = since
        self.positioned = positioned
        self.recoverable = recoverable
        self.joinLeave = joinLeave
        self.delta = delta
        self.tagsFilter = tagsFilter
        self.stateGetter = stateGetter
    }

    public var minResubscribeDelay = 0.5
    public var maxResubscribeDelay = 20.0
    public var token: String = ""
    public var delta: DeltaType? = nil
    /// Server-side publication filter based on publication tags. When set, the
    /// server delivers only publications whose tags match the filter. Must be
    /// enabled for the namespace on the server (`allow_tags_filter`) and cannot
    /// be combined with `delta`. Build with the ``CentrifugeFilter`` helpers.
    public var tagsFilter: CentrifugeFilterNode? = nil
    public var data: Data? = nil
    public var since: CentrifugeStreamPosition? = nil
    public var positioned: Bool = false
    public var recoverable: Bool = false
    public var joinLeave: Bool = false
    public var tokenGetter: CentrifugeSubscriptionTokenGetter?

    /// Called to load the app's current state and stream position.
    /// Requires Centrifugo >= 6.8.0.
    ///
    /// The SDK calls the getter:
    /// - On initial subscribe (no saved position)
    /// - On reconnect when recovery fails (server returns error 112 —
    ///   unrecoverable position)
    ///
    /// NOT called on reconnects where the server successfully recovers missed
    /// publications — in that case the recovered publications arrive as events
    /// and the getter is skipped.
    ///
    /// The app should load its data from its own source of truth (database,
    /// API), render it, and complete with the stream position. The SDK
    /// subscribes with recovery from the returned position, so any publications
    /// between the state read and the subscribe are delivered as publication
    /// events.
    ///
    /// IMPORTANT: inside the getter, read the stream position FIRST, then read
    /// your data. This ensures the position is a lower bound — any data loaded
    /// after the position read is guaranteed to be included. The reverse order
    /// can produce gaps.
    ///
    /// Recovered publications may overlap with data already loaded by the
    /// getter. This works correctly when updates are idempotent (applying the
    /// same update twice produces the same result). For non-idempotent updates,
    /// deduplicate by publication offset.
    ///
    /// On error, the SDK emits an error event with
    /// `CentrifugeError.subscriptionGetStateError` and retries with backoff.
    public var stateGetter: CentrifugeSubscriptionStateGetter?
}

public enum CentrifugeSubscriptionState: Sendable {
    case unsubscribed
    case subscribing
    case subscribed
}

public class CentrifugeSubscription: @unchecked Sendable {
    
    public let channel: String
    
    private var internalState: CentrifugeSubscriptionState = .unsubscribed
    
    private var recover: Bool = false
    // since or stateGetter gave a position: stateGetter isn't called until the server
    // refuses to recover from it.
    private var stateLoaded: Bool = false
    private var offset: UInt64 = 0
    private var epoch: String = ""
    private var prevValue: Data?
    // Numeric channel ID assigned by the server when channel compaction is
    // negotiated. Pushes then carry this ID instead of the channel name.
    // Touched only on the client syncQueue (subscribe reply / unsubscribe).
    private var pushId: Int64 = 0
    
    fileprivate var token: String?
    fileprivate var delta: String?
    fileprivate var tagsFilter: CentrifugeFilterNode?
    fileprivate var deltaNegotiated: Bool = false
    fileprivate var refreshTask: DispatchWorkItem?
    fileprivate var resubscribeTask: DispatchWorkItem?
    fileprivate var resubscribeAttempts: Int = 0
    // Identifies the current subscribe attempt, or the current subscribed session.
    // Changes on every subscribe attempt and every state change; token and state
    // requests, subscribe replies and refresh steps check it and are dropped when
    // they belong to an attempt or session that is over. Touched only on syncQueue.
    fileprivate var attempt: UInt64 = 0
    // Set once the subscription is removed from the client: it can't subscribe
    // again (the client no longer routes anything to it). Touched only on syncQueue.
    fileprivate var removed = false
    
    weak var delegate: CentrifugeSubscriptionDelegate?
    var config: CentrifugeSubscriptionConfig
    
    /// Calls that wait for the subscription, in the order the app made them: that of the keys.
    private var callbacks: [UInt64: ((Error?) -> ())] = [:]
    private var lastCallback: UInt64 = 0
    private weak var centrifuge: CentrifugeClient?
    private let log: CentrifugeLogger
    
    init(centrifuge: CentrifugeClient, channel: String, config: CentrifugeSubscriptionConfig, delegate: CentrifugeSubscriptionDelegate, log: CentrifugeLogger) {
        self.centrifuge = centrifuge
        self.channel = channel
        self.delegate = delegate
        self.config = config
        self.log = log
        if let since = config.since {
            self.recover = true
            self.stateLoaded = true
            self.offset = since.offset
            self.epoch = since.epoch
        }
        if (config.delta != nil) {
            self.delta = config.delta?.rawValue
        }
        self.tagsFilter = config.tagsFilter
        if (config.token != "") {
            self.token = config.token;
        }
    }
    
    public var state: CentrifugeSubscriptionState {
        get {
            return CentrifugeClient.barrierQueue.sync { internalState }
        }
        set (newState) {
            CentrifugeClient.barrierQueue.async(flags: .barrier) { self.internalState = newState }
        }
    }
    
    /// Sets the server-side publication tags filter. Applied on the next
    /// subscribe attempt, not the current one. Pass `nil` to clear it. Cannot be
    /// combined with delta compression. Build with the ``CentrifugeFilter`` helpers.
    /// - Throws: ``CentrifugeError/configurationError(message:)`` if delta is enabled.
    public func setTagsFilter(_ tagsFilter: CentrifugeFilterNode?) throws {
        if tagsFilter != nil && self.delta != nil {
            throw CentrifugeError.configurationError(message: "cannot use delta and tags filter together")
        }
        // Hop onto syncQueue asynchronously: delegate callbacks (onSubscribed,
        // onPublication, onError, ...) are themselves invoked on syncQueue, so a
        // synchronous hop would deadlock when this is called from one.
        //
        // A subscribe() the same caller issues afterwards also hops onto
        // syncQueue, so FIFO ordering puts the filter in place before it runs.
        // This does not extend to a resubscribe the SDK starts itself later in
        // the block that invoked the callback (e.g. the automatic resubscribe
        // right after onConnected) - that one still uses the previous filter,
        // and the new one applies from the subscribe attempt after it.
        self.centrifuge?.syncQueue.async { [weak self] in
            self?.tagsFilter = tagsFilter
        }
    }

    public func subscribe() {
        self.centrifuge?.syncQueue.async { [weak self] in
            guard
                let strongSelf = self,
                strongSelf.state == .unsubscribed
            else { return }
            guard !strongSelf.removed else {
                strongSelf.delegate?.onError(
                    strongSelf,
                    CentrifugeSubscriptionErrorEvent(error: CentrifugeError.configurationError(
                        message: "subscription to \(strongSelf.channel) was removed from the client, create a new one"))
                )
                return
            }
            strongSelf.log.debug("start subscribing \(strongSelf.channel)")
            strongSelf.state = .subscribing
            if strongSelf.centrifuge?.state == .connected {
                strongSelf.resubscribe()
            }
        }
    }
    
    public func unsubscribe() {
        processUnsubscribe(sendUnsubscribe: true, code: unsubscribedCodeUnsubscribeCalled, reason: "unsubscribe called")
    }
    
    public func publish(data: Data, completion: @escaping (Result<CentrifugePublishResult, Error>) -> ()) {
        self.waitForSubscribe(completion: { [weak self, channel = self.channel] error in
            if let err = error {
                completion(.failure(err))
                return
            }
            self?.centrifuge?.publish(channel: channel, data: data, completion: completion)
        })
    }
    
    public func presence(completion: @escaping (Result<CentrifugePresenceResult, Error>) -> ()) {
        self.waitForSubscribe(completion: { [weak self, channel = self.channel] error in
            if let err = error {
                completion(.failure(err))
                return
            }
            self?.centrifuge?.presence(channel: channel, completion: completion)
        })
    }
    
    public func presenceStats(completion: @escaping (Result<CentrifugePresenceStatsResult, Error>) -> ()) {
        self.waitForSubscribe(completion: { [weak self, channel = self.channel] error in
            if let err = error {
                completion(.failure(err))
                return
            }
            self?.centrifuge?.presenceStats(channel: channel, completion: completion)
        })
    }
    
    public func history(limit: Int32 = 0, since: CentrifugeStreamPosition? = nil, reverse: Bool = false, completion: @escaping (Result<CentrifugeHistoryResult, Error>) -> ()) {
        self.waitForSubscribe(completion: { [weak self, channel = self.channel] error in
            if let err = error {
                completion(.failure(err))
                return
            }
            self?.centrifuge?.history(channel: channel, limit: limit, since: since, reverse: reverse, completion: completion)
        })
    }
    
    func setOffset(offset: UInt64) {
        self.offset = offset
    }
    
    func emitSubscribeError(err: Error) {
        self.delegate?.onError(
            self,
            CentrifugeSubscriptionErrorEvent(error: CentrifugeError.subscriptionSubscribeError(error: err))
        )
    }
    
    func sendSubscribe(channel: String, token: String, attempt: UInt64) {
        var streamPosition = StreamPosition()
        if self.recover {
            streamPosition.offset = self.offset
            streamPosition.epoch = self.epoch
        }
        // Always offer channel compaction: when the server supports and allows it,
        // the subscribe result carries a numeric channel ID and subsequent pushes
        // use that ID instead of the string channel name.
        var flag: Int64 = subscriptionFlagChannelCompaction
        if self.config.stateGetter != nil {
            // Ask the server to reject the subscribe with error 112 when recovery
            // from the provided position is impossible, instead of returning
            // recovered=false — so we can call the state getter again to reload state.
            flag |= subscriptionFlagRejectUnrecovered
        }
        self.centrifuge?.subscribe(channel: self.channel, token: token, delta: self.delta, tagsFilter: self.tagsFilter, data: self.config.data, recover: self.recover, streamPosition: streamPosition, positioned: self.config.positioned, recoverable: self.config.recoverable, joinLeave: self.config.joinLeave, flag: flag, completion: { [weak self, weak centrifuge = self.centrifuge] res, error in
            guard let centrifuge = centrifuge else { return }
            guard let strongSelf = self else { return }
            guard strongSelf.attempt == attempt, strongSelf.state == .subscribing else { return }
            
            if let err = error {
                switch err {
                case CentrifugeError.clientDisconnected:
                    // The connection is gone; the subscription resubscribes once the
                    // client is connected again. Not a subscribe failure.
                    return
                case CentrifugeError.replyError(let code, let message, let temporary):
                    if code == errorCodeUnrecoverablePosition && strongSelf.config.stateGetter != nil {
                        // Unrecoverable position with state getter: reset position so the
                        // next subscribe attempt calls the getter to reload app state from
                        // scratch. No error event emitted — matches other SDKs.
                        strongSelf.recover = false
                        strongSelf.stateLoaded = false
                        strongSelf.offset = 0
                        strongSelf.epoch = ""
                        strongSelf.prevValue = nil
                        strongSelf.scheduleResubscribe()
                        return
                    }
                    if code == 109 && strongSelf.config.tokenGetter == nil {
                        // The token expired and there is no getter to get another one:
                        // unauthorized, like a connection (instead of subscribing again
                        // without a token, which the server denies).
                        strongSelf.delegate?.onError(
                            strongSelf,
                            CentrifugeSubscriptionErrorEvent(error: CentrifugeError.configurationError(
                                message: "subscription token expired but no tokenGetter set"))
                        )
                        strongSelf.failUnauthorized(sendUnsubscribe: false)
                        return
                    }
                    if code == 109 { // Token expired.
                        strongSelf.token = nil
                        strongSelf.scheduleResubscribe(zeroDelay: true)
                        strongSelf.emitSubscribeError(err: err)
                        return
                    } else if temporary {
                        strongSelf.scheduleResubscribe()
                        strongSelf.emitSubscribeError(err: err)
                        return
                    } else {
                        strongSelf.dropRefusedToken()
                        strongSelf.moveToUnsubscribed(sendUnsubscribe: false, code: code, reason: message)
                        return
                    }
                case CentrifugeError.timeout:
                    strongSelf.emitSubscribeError(err: err)
                    centrifuge.syncQueue.async { [weak self, weak centrifuge = centrifuge] in
                        // Not if the connection the subscribe was sent on is gone
                        // meanwhile (its teardown starts a new attempt).
                        guard let strongSelf = self, strongSelf.attempt == attempt else { return }
                        centrifuge?.reconnect(code: connectingCodeSubscribeTimeout, reason: "subscribe timeout")
                    }
                    return
                default:
                    strongSelf.emitSubscribeError(err: err)
                    strongSelf.scheduleResubscribe()
                    return
                }
            }
            
            guard let result = res else { return }
            
            strongSelf.recover = result.recoverable
            // A reply with neither an offset nor an epoch has no position: the server
            // knows no stream of the channel, e.g. its broker read from a replica that
            // lags behind. It doesn't replace the position known already.
            if result.offset > 0 || !result.epoch.isEmpty {
                strongSelf.epoch = result.epoch
                strongSelf.offset = result.offset
            }
            strongSelf.deltaNegotiated = result.delta
            // Channel compaction: register the numeric channel ID assigned by the
            // server (0 when not negotiated — also clears a stale ID from a previous
            // subscribe session).
            strongSelf.setPushId(result.id)
            for (_, cb) in strongSelf.callbacks.sorted(by: { $0.key < $1.key }) {
                cb(nil)
            }
            strongSelf.callbacks.removeAll(keepingCapacity: false)
            strongSelf.state = .subscribed
            strongSelf.attempt &+= 1
            strongSelf.resubscribeAttempts = 0
            
            if result.expires {
                strongSelf.startSubscriptionRefresh(ttl: result.ttl)
            }

            strongSelf.delegate?.onSubscribed(
                strongSelf,
                CentrifugeSubscribedEvent(wasRecovering: result.wasRecovering, recovered: result.recovered, positioned: result.positioned, recoverable: result.recoverable, streamPosition: result.positioned || result.recoverable ? StreamPosition(offset: result.offset, epoch: result.epoch) : nil, data: result.data)
            )
            result.publications.forEach { [weak self] pub in
                guard let strongSelf = self else { return }
                strongSelf.handlePublication(pub: pub)
            }
        })
    }
    
    func handlePublication(pub: Centrifugal_Centrifuge_Protocol_Publication) {
        guard self.state == .subscribed else { return }
        var info: CentrifugeClientInfo? = nil;
        if pub.hasInfo {
            info = CentrifugeClientInfo(client: pub.info.client, user: pub.info.user, connInfo: pub.info.connInfo, chanInfo: pub.info.chanInfo)
        }
        guard let data = applyDelta(pub: pub) else {
            // A delta that can't be applied (no base to apply it to, or a corrupt
            // one) means the stream from the server is broken. As in centrifuge-js,
            // where the exception thrown by applying it ends message handling: the
            // client disconnects with "bad protocol" and doesn't reconnect. The
            // publication is not delivered and the position doesn't move.
            self.log.error("can't apply delta publication in channel \(self.channel)")
            self.centrifuge?.failBadProtocol(reason: "exception during message handling: can't apply delta")
            return
        }
        let event = CentrifugePublicationEvent(data: data, offset: pub.offset, tags: pub.tags, info: info)
        if pub.offset > 0 {
            self.setOffset(offset: pub.offset)
            // The first publication of a stream carries its epoch: the subscribe
            // result may not have had one to give yet (no stream existed before).
            if !pub.epoch.isEmpty {
                self.epoch = pub.epoch
            }
        }
        self.delegate?.onPublication(self, event)
    }

    /// The publication's payload with its delta applied, or nil when the delta
    /// can't be applied.
    private func applyDelta(pub: Centrifugal_Centrifuge_Protocol_Publication) -> Data? {
        var eventData = pub.data
        if pub.delta && self.deltaNegotiated {
            guard let base = prevValue, let data = try? DeltaFossil.applyDelta(source: base, delta: pub.data) else {
                return nil
            }
            eventData = data
            self.prevValue = data
        } else if deltaNegotiated {
            self.prevValue = pub.data
        }
        return eventData
    }

    private func scheduleResubscribe(zeroDelay: Bool = false) {
        // For the attempt that failed: once another attempt started (or the state
        // changed), this retry is not needed anymore.
        let attempt = self.attempt
        self.centrifuge?.syncQueue.async { [weak self] in
            guard let strongSelf = self, strongSelf.attempt == attempt else { return }
            guard strongSelf.state == .subscribing else { return }
            guard strongSelf.centrifuge != nil else { return }
            var delay = strongSelf.centrifuge!.getBackoffDelay(
                step: strongSelf.resubscribeAttempts,
                minDelay: strongSelf.config.minResubscribeDelay,
                maxDelay: strongSelf.config.maxResubscribeDelay
            )
            if strongSelf.resubscribeAttempts == 0 && zeroDelay {
                // Only apply zero delay for cases when we got a first subscribe error.
                delay = 0
            }
            strongSelf.log.debug("schedule resubscribe for \(strongSelf.channel) in \(delay) seconds")
            strongSelf.resubscribeAttempts += 1
            strongSelf.resubscribeTask?.cancel()
            strongSelf.resubscribeTask = DispatchWorkItem { [weak self] in
                guard let strongSelf = self, strongSelf.attempt == attempt else { return }
                guard strongSelf.state == .subscribing else { return }
                strongSelf.centrifuge?.syncQueue.async { [weak self] in
                    guard let strongSelf = self, strongSelf.attempt == attempt else { return }
                    guard strongSelf.state == .subscribing else { return }
                    if strongSelf.centrifuge?.state == .connected {
                        strongSelf.log.debug("resubscribing on \(strongSelf.channel)")
                        strongSelf.resubscribe()
                    }
                }
            }
            strongSelf.centrifuge?.syncQueue.asyncAfter(deadline: .now() + delay, execute: strongSelf.resubscribeTask!)
        }
    }
    
    private func getSubscriptionToken(channel: String, completion: @escaping (Result<String, Error>)->()) {
        self.centrifuge?.syncQueue.async { [weak self] in
            guard let strongSelf = self else { return }
            let once = CallOnce()
            strongSelf.config.tokenGetter?(CentrifugeSubscriptionTokenEvent(channel: channel)) {[weak self] result in
                guard once.claim(), let strongSelf = self else { return }
                strongSelf.centrifuge?.syncQueue.async { [weak self] in
                    guard self != nil else { return }
                    completion(result)
                }
            }
        }
    }
    
    private func isCurrentSession(_ attempt: UInt64) -> Bool {
        return self.attempt == attempt && self.state == .subscribed
    }

    private func startSubscriptionRefresh(ttl: UInt32) {
        // One refresh chain per subscribed session: a new step replaces the pending
        // one, and the chain stops at its next step once the session it was started
        // for is over (a resubscribe starts its own chain).
        self.refreshTask?.cancel()
        let attempt = self.attempt
        let refreshTask = DispatchWorkItem { [weak self] in
            guard let strongSelf = self else { return }
            strongSelf.centrifuge?.syncQueue.async { [weak self] in
                guard let strongSelf = self, strongSelf.isCurrentSession(attempt) else { return }
                strongSelf.getSubscriptionToken(channel: strongSelf.channel, completion: { [weak self] result in
                    guard let strongSelf = self, strongSelf.isCurrentSession(attempt) else { return }
                    switch result {
                    case .success(let token):
                        if token == "" {
                            strongSelf.failUnauthorized(sendUnsubscribe: true);
                            return
                        }
                        strongSelf.refreshWithToken(token: token, attempt: attempt)
                    case .failure(let error):
                        guard strongSelf.centrifuge != nil else { return }
                        if let centrifugeError = error as? CentrifugeError {
                            switch centrifugeError {
                            case .unauthorized:
                                strongSelf.failUnauthorized(sendUnsubscribe: true);
                                return
                            default:
                                break
                            }
                        }
                        let ttl = UInt32(floor((strongSelf.centrifuge!.getBackoffDelay(step: 0, minDelay: 5, maxDelay: 10))))
                        strongSelf.startSubscriptionRefresh(ttl: ttl)
                        guard let strongSelf = self else { return }
                        strongSelf.delegate?.onError(
                            strongSelf,
                            CentrifugeSubscriptionErrorEvent(error: CentrifugeError.subscriptionTokenError(error: error))
                        )
                        return
                    }
                })
            }
        }
        
        self.centrifuge?.syncQueue.asyncAfter(deadline: .now() + Double(ttl), execute: refreshTask)
        self.refreshTask = refreshTask
    }
    
    /// The server refused the subscription for good, maybe because of the token: a later
    /// subscribe() gets a new one. Without a getter there is none to get.
    private func dropRefusedToken() {
        if self.config.tokenGetter != nil {
            self.token = nil
        }
    }
    
    func refreshWithToken(token: String, attempt: UInt64) {
        self.centrifuge?.syncQueue.async { [weak self] in
            guard let strongSelf = self, strongSelf.isCurrentSession(attempt) else { return }
            strongSelf.token = token
            strongSelf.centrifuge?.sendSubRefresh(token: token, channel: strongSelf.channel, completion: { [weak self] result, error in
                guard let strongSelf = self, strongSelf.isCurrentSession(attempt) else { return }
                guard strongSelf.centrifuge != nil else { return }
                if let err = error {
                    switch err {
                    case CentrifugeError.replyError(let code, let message, let temporary):
                        if !temporary {
                            strongSelf.dropRefusedToken()
                            strongSelf.moveToUnsubscribed(sendUnsubscribe: true, code: code, reason: message)
                            return
                        }
                    case CentrifugeError.clientDisconnected:
                        // processDisconnect fails pending replies just before it
                        // moves this subscription to subscribing, which cancels the
                        // refresh; the resubscribe starts a new one. Not a refresh
                        // failure worth reporting.
                        return
                    default:
                        break
                    }
                    // Retry with backoff. Scheduled before the callout because
                    // delegate callbacks run inline and may re-enter the client.
                    let ttl = UInt32(floor((strongSelf.centrifuge!.getBackoffDelay(step: 0, minDelay: 5, maxDelay: 10))))
                    strongSelf.startSubscriptionRefresh(ttl: ttl)
                    strongSelf.delegate?.onError(
                        strongSelf,
                        CentrifugeSubscriptionErrorEvent(error: CentrifugeError.subscriptionRefreshError(error: err))
                    )
                    return
                }
                if let res = result {
                    if res.expires {
                        strongSelf.startSubscriptionRefresh(ttl: res.ttl)
                    }
                }
            })
        }
    }
    
    func resubscribeIfNecessary() {
        if (self.state == .subscribing) {
            self.resubscribeTask?.cancel()
            self.resubscribe()
        }
    }
    
    func resubscribe() {
        // stateGetter: ask the app for its current state position. Only called
        // when we don't have a saved position (first subscribe or after a
        // position reset due to unrecoverable position error 112). On normal
        // reconnects with a valid saved position we skip the getter and let the
        // server try recovery — the getter is only called again if recovery fails.
        self.attempt &+= 1
        let attempt = self.attempt
        if self.config.stateGetter != nil && !self.stateLoaded {
            self.getSubscriptionState(channel: self.channel, completion: { [weak self] result in
                guard let strongSelf = self, strongSelf.attempt == attempt, strongSelf.state == .subscribing else { return }
                switch result {
                case .success(let position):
                    strongSelf.recover = true
                    strongSelf.stateLoaded = true
                    strongSelf.offset = position.offset
                    strongSelf.epoch = position.epoch
                    strongSelf.continueResubscribe(attempt: attempt)
                case .failure(let error):
                    strongSelf.delegate?.onError(
                        strongSelf,
                        CentrifugeSubscriptionErrorEvent(error: CentrifugeError.subscriptionGetStateError(error: error))
                    )
                    strongSelf.scheduleResubscribe()
                }
            })
            return
        }
        self.continueResubscribe(attempt: attempt)
    }

    private func getSubscriptionState(channel: String, completion: @escaping (Result<CentrifugeStreamPosition, Error>)->()) {
        self.centrifuge?.syncQueue.async { [weak self] in
            guard let strongSelf = self else { return }
            let once = CallOnce()
            strongSelf.config.stateGetter?(CentrifugeSubscriptionGetStateEvent(channel: channel)) { [weak self] result in
                guard once.claim(), let strongSelf = self else { return }
                strongSelf.centrifuge?.syncQueue.async { [weak self] in
                    guard self != nil else { return }
                    completion(result)
                }
            }
        }
    }

    private func continueResubscribe(attempt: UInt64) {
        if self.token != nil || self.config.tokenGetter != nil {
            if self.token != nil {
                let token = self.token!
                self.sendSubscribe(channel: self.channel, token: token, attempt: attempt)
            } else {
                self.getSubscriptionToken(channel: self.channel, completion: { [weak self] result in
                    guard let strongSelf = self, strongSelf.attempt == attempt, strongSelf.state == .subscribing else { return }
                    switch result {
                    case .success(let token):
                        if token == "" {
                            strongSelf.failUnauthorized(sendUnsubscribe: false);
                            return
                        }
                        strongSelf.centrifuge?.syncQueue.async { [weak self] in
                            guard let strongSelf = self, strongSelf.attempt == attempt, strongSelf.state == .subscribing else { return }
                            // Kept for the next subscribes, until the server refuses it: a
                            // reconnect mustn't ask the app's backend for every channel.
                            strongSelf.token = token
                            strongSelf.sendSubscribe(channel: strongSelf.channel, token: token, attempt: attempt)
                        }
                    case .failure(let error):
                        guard let strongSelf = self else { return }
                        if let centrifugeError = error as? CentrifugeError {
                            switch centrifugeError {
                            case .unauthorized:
                                strongSelf.failUnauthorized(sendUnsubscribe: false);
                                return
                            default:
                                break
                            }
                        }
                        strongSelf.delegate?.onError(
                            strongSelf,
                            CentrifugeSubscriptionErrorEvent(error: CentrifugeError.subscriptionTokenError(error: error))
                        )
                        strongSelf.scheduleResubscribe()
                        return
                    }
                })
            }
        } else {
            self.sendSubscribe(channel: self.channel, token: "", attempt: attempt)
        }
    }
    
    private func waitForSubscribe(completion: @escaping (Error?) -> ()) {
        self.centrifuge?.syncQueue.async { [weak self] in
            guard let strongSelf = self, let timeout = strongSelf.centrifuge?.config.timeout else { return }
            
            if strongSelf.state == .unsubscribed {
                completion(CentrifugeError.subscriptionUnsubscribed)
                return
            }
            
            if strongSelf.state == .subscribed {
                completion(nil)
                return
            }
            
            // OK, let's wait.
            
            strongSelf.lastCallback += 1
            let id = strongSelf.lastCallback
            
            let timeoutTask = DispatchWorkItem { [weak self] in
                guard let strongSelf = self else { return }
                strongSelf.callbacks[id] = nil
                completion(CentrifugeError.timeout)
            }
            
            strongSelf.callbacks[id] = { [weak self] error in
                guard self != nil else { return }
                timeoutTask.cancel()
                completion(error)
            }
            
            strongSelf.centrifuge?.scheduleTimeout(after: timeout, timeoutTask)
        }
    }
    
    func moveToSubscribingUponDisconnect(code: UInt32, reason: String) {
        if self.state == .unsubscribed {
            return
        }
        let prevState = self.state
        self.state = .subscribing
        self.attempt &+= 1
        self.resubscribeAttempts = 0
        self.refreshTask?.cancel()
        self.resubscribeTask?.cancel()
        
        if prevState == .subscribed {
            self.delegate?.onSubscribing(
                self,
                CentrifugeSubscribingEvent(code: code, reason: reason)
            )
        }
    }
    
    /// Ends the subscription from any thread: the app's unsubscribe() and a removal.
    func processUnsubscribe(sendUnsubscribe: Bool, code: UInt32, reason: String) {
        // `self` subscription should not be weakified before sending to `async`
        // (i.e. keeping the strong reference should be safe)
        //
        // If we "weakify" `self` then important operations could be skipped:
        // - no callbacks or delegates will be invoked
        // - the client will not send "unsubscribe" command to the server
        self.centrifuge?.syncQueue.async {
            self.moveToUnsubscribed(sendUnsubscribe: sendUnsubscribe, code: code, reason: reason)
        }
    }

    /// Ends the subscription now. What the server or a token getter decided about the
    /// current attempt must use this one: queued, it could run after an unsubscribe()
    /// and subscribe() of the app and end the newer attempt. Runs on the client syncQueue.
    func moveToUnsubscribed(sendUnsubscribe: Bool, code: UInt32, reason: String) {
        if self.state == .unsubscribed {
            return
        }

        self.refreshTask?.cancel()
        self.resubscribeTask?.cancel()

        self.state = .unsubscribed
        self.attempt &+= 1
        self.resubscribeAttempts = 0
        // Channel compaction ID is no longer valid once unsubscribed.
        self.setPushId(0)

        for (_, cb) in self.callbacks.sorted(by: { $0.key < $1.key }) {
            cb(CentrifugeError.subscriptionUnsubscribed)
        }

        self.callbacks.removeAll(keepingCapacity: true)

        self.delegate?.onUnsubscribed(
            self,
            CentrifugeUnsubscribedEvent(code: code, reason: reason)
        )

        if sendUnsubscribe {
            self.centrifuge?.unsubscribe(sub: self)
        }
    }
    
    /// Marks the subscription as removed from the client. Queued on syncQueue before
    /// its unsubscribe, so a subscribe() made after removeSubscription() sees it.
    func markRemoved() {
        self.centrifuge?.syncQueue.async {
            self.removed = true
        }
    }

    private func failUnauthorized(sendUnsubscribe: Bool) -> Void {
        self.moveToUnsubscribed(sendUnsubscribe: sendUnsubscribe, code: unsubscribedCodeUnauthorized, reason: "unauthorized")
    }

    // Update the channel compaction ID registration in the client's push routing
    // registry. Pass 0 to clear (no compaction / sub gone). Always re-registers
    // even when the ID is unchanged: the client drops the registry on transport
    // teardown and on reconnect the server commonly assigns the same ID again, so
    // the registration must be restored. Runs on the client syncQueue.
    private func setPushId(_ id: Int64) {
        if id == 0 && self.pushId == 0 {
            return
        }
        let oldId = self.pushId
        self.pushId = id
        self.centrifuge?.updateSubscriptionPushId(sub: self, oldId: oldId, newId: id)
    }

    // Resets cached subscription state on "state invalidated" (unsubscribe code
    // 2502 or connection disconnect code 3014) so the resubscribe starts from
    // scratch: clears the token (next subscribe fetches a fresh one via the token
    // getter when configured, else resubscribes with an empty token), the recovery
    // position (offset/epoch/recover — forcing a full re-sync from the head instead
    // of stream recovery), the fossil delta base (a stale base would corrupt
    // decoding of the first publication), and the channel-compaction ID mapping.
    // Runs on the client syncQueue.
    func invalidateState() {
        // nil token routes the next resubscribe through the token getter. Without a
        // getter there is no new token to get: keep the one the subscription has (a
        // static token) and resubscribe with it - the server rejects it if it's no
        // longer valid.
        if self.config.tokenGetter != nil {
            self.token = nil
        }
        // Reset the recovery position to a sentinel epoch ("_") the server can
        // never match (offset 0); leave the recover flag untouched. A recoverable
        // subscription then resubscribes with wasRecovering=true, recovered=false
        // (app reloads via its recovery-failure path); a non-recoverable one just
        // resubscribes (the sentinel is not sent). The real epoch/offset are
        // adopted from the subscribe reply.
        // Only for a subscription with a position: a reply without one keeps what is
        // stored, and the sentinel would report a loss that didn't happen. A reply
        // without recovery clears the recover flag, but leaves the position.
        if self.recover || self.stateLoaded || self.offset > 0 || !self.epoch.isEmpty {
            self.epoch = "_"
        }
        self.offset = 0
        self.prevValue = nil
        self.setPushId(0)
    }
}
