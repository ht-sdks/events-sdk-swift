import Foundation
@_spi(HightouchInternal) import Hightouch

#if canImport(CoreData) && (os(iOS) || os(macOS) || targetEnvironment(macCatalyst))
import CoreData

/// Cooldown and coalescing are per owner and, in mobile mode, per confirmed installation,
/// session and token. A forced sync always queues behind an in-flight fetch.
final class MessagesSyncCoordinator {
    typealias Completion = (Result<HightouchMessagesChange, Error>) -> Void

    private struct Scope {
        let owner: MessageOwner
        let deviceToken: String
        let fence: InboxFence
        let cooldownKey: String

        init(owner: MessageOwner, deviceToken: String, fence: InboxFence) {
            self.owner = owner
            self.deviceToken = deviceToken
            self.fence = fence
            switch fence {
            case .legacy:
                cooldownKey = owner.storageKey
            case .mobile(let confirmation):
                // Scope the cooldown to this confirmation without persisting it in the clear.
                cooldownKey = "mobile:" + mobileHash(Data("\(owner.storageKey)\n\(confirmation)".utf8))
            }
        }
    }

    static let minCooldown: TimeInterval = 60

    static let lastSyncedAtDefaultsKey = "com.hightouch.messages.lastSyncedAt"

    static let lastSyncedOwnerDefaultsKey = "com.hightouch.messages.lastSyncedOwner"

    /// Jittered so clients hitting a struggling server don't retry in lockstep.
    private static let retryDelayRange: ClosedRange<TimeInterval> = 0.05...0.25

    private let analytics: Analytics
    private let config: HightouchMessagesConfig
    private let store: MessageStore
    private let client: MessagesHTTPClient
    private let userDefaults: UserDefaults

    private let ownerProvider: (Analytics) -> MessageOwner?

    private let deviceTokenProvider: () -> String?
    private let inboxFence: (String, String) -> InboxFence?

    private let stateQueue = DispatchQueue(label: "com.hightouch.messages.sync.coordinator")
    private var inFlightScope: Scope?
    private var inFlightCompletions: [Completion] = []
    /// Re-resolves the owner when it starts.
    private var queuedFollowUp: (force: Bool, updatesCooldown: Bool, completions: [Completion])?

    init(
        analytics: Analytics,
        config: HightouchMessagesConfig,
        store: MessageStore,
        client: MessagesHTTPClient? = nil,
        userDefaults: UserDefaults = .standard,
        ownerProvider: @escaping (Analytics) -> MessageOwner? = MessageOwner.current,
        deviceTokenProvider: @escaping () -> String? = { HightouchPush.deviceTokenHex },
        inboxFence: @escaping (String, String) -> InboxFence? = HightouchPush.inboxFence(userId:token:)
    ) {
        self.analytics = analytics
        self.config = config
        self.store = store
        self.client = client ?? MessagesHTTPClient(analytics: analytics, config: config)
        self.userDefaults = userDefaults
        self.ownerProvider = ownerProvider
        self.deviceTokenProvider = deviceTokenProvider
        self.inboxFence = inboxFence
    }

    static func shouldSync(lastSyncedAt: TimeInterval, now: TimeInterval, cooldown: TimeInterval, force: Bool) -> Bool {
        if force { return true }
        return (now - lastSyncedAt) >= max(cooldown, minCooldown)
    }

    /// `completion` always runs on the main queue. Skipped syncs report an empty success.
    /// `updatesCooldown: false` leaves legacy identity syncs unstamped. Mobile identity
    /// syncs already require confirmation and are safe to count toward the cooldown.
    func sync(force: Bool, updatesCooldown: Bool = true, completion: Completion?) {
        stateQueue.async {
            self.begin(force: force, updatesCooldown: updatesCooldown, completions: completion.map { [$0] } ?? [])
        }
    }

    /// Must be called on `stateQueue`.
    private func begin(force: Bool, updatesCooldown: Bool, completions: [Completion]) {
        // The fetch sends the user id and device token outside the event pipeline, so the gate in
        // Analytics.process doesn't cover it.
        guard analytics.enabled, analytics.dataCollectionEnabled else {
            deliver(.success(HightouchMessagesChange()), to: completions)
            return
        }

        // Even a forced sync must not reconcile the empty inbox the gateway returns
        // for an anonymous owner or a token that hasn't been linked to this user yet.
        guard let owner = ownerProvider(analytics), owner.kind == .userId,
              let deviceToken = deviceTokenProvider(), !deviceToken.isEmpty,
              let fence = inboxFence(owner.id, deviceToken) else {
            deliver(.success(HightouchMessagesChange()), to: completions)
            return
        }
        let scope = Scope(owner: owner, deviceToken: deviceToken, fence: fence)

        if let inFlightScope = inFlightScope {
            if !force && inFlightScope.cooldownKey == scope.cooldownKey {
                inFlightCompletions += completions
            } else {
                let pending = queuedFollowUp
                queuedFollowUp = (force: force || (pending?.force ?? false),
                                  updatesCooldown: updatesCooldown && (pending?.updatesCooldown ?? true),
                                  completions: (pending?.completions ?? []) + completions)
            }
            return
        }

        let lastSyncedAt = userDefaults.string(forKey: MessagesSyncCoordinator.lastSyncedOwnerDefaultsKey) == scope.cooldownKey
            ? userDefaults.double(forKey: MessagesSyncCoordinator.lastSyncedAtDefaultsKey)
            : 0
        guard MessagesSyncCoordinator.shouldSync(
            lastSyncedAt: lastSyncedAt,
            now: Date().timeIntervalSince1970,
            cooldown: config.foregroundSyncCooldown,
            force: force
        ) else {
            deliver(.success(HightouchMessagesChange()), to: completions)
            return
        }

        inFlightScope = scope
        inFlightCompletions = completions
        performFetch(scope: scope, updatesCooldown: updatesCooldown || fence != .legacy, retriesRemaining: 1)
    }

    /// Also called on the Core Data writer. Read only the live gates and identity
    /// snapshots here; don't synchronously dispatch back to the coordinator.
    private func isCurrent(_ scope: Scope) -> Bool {
        guard analytics.enabled, analytics.dataCollectionEnabled else { return false }
        if case .mobile = scope.fence {
            guard let owner = ownerProvider(analytics), owner.kind == .userId,
                  owner.id.utf8.elementsEqual(scope.owner.id.utf8),
                  deviceTokenProvider() == scope.deviceToken else { return false }
        }
        return inboxFence(scope.owner.id, scope.deviceToken) == scope.fence
    }

    private func performFetch(scope: Scope, updatesCooldown: Bool, retriesRemaining: Int) {
        guard isCurrent(scope) else {
            finish(.success(HightouchMessagesChange()))
            return
        }
        client.fetchMessages(owner: scope.owner, deviceToken: scope.deviceToken) { [weak self] result in
            guard let self = self else { return }
            guard self.isCurrent(scope) else {
                self.finish(.success(HightouchMessagesChange()))
                return
            }
            switch result {
            case .success(let response):
                self.handleFetchSuccess(response, scope: scope, updatesCooldown: updatesCooldown)
            case .failure(let error):
                if retriesRemaining > 0, MessagesSyncCoordinator.isRetryable(error) {
                    let delay = TimeInterval.random(in: MessagesSyncCoordinator.retryDelayRange)
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                        self.performFetch(
                            scope: scope,
                            updatesCooldown: updatesCooldown, retriesRemaining: retriesRemaining - 1
                        )
                    }
                } else {
                    self.analytics.reportInternalError(error)
                    self.finish(.failure(error))
                }
            }
        }
    }

    /// 5xx and transport failures retry once; a 4xx won't succeed on repeat.
    private static func isRetryable(_ error: Error) -> Bool {
        if let httpError = error as? MessagesHTTPClientError, case .statusCode(let code) = httpError {
            return code >= 500
        }
        return true
    }

    private func handleFetchSuccess(_ response: MessagesFetchResponse, scope: Scope, updatesCooldown: Bool) {
        if response.malformedCount > 0 {
            let error = MalformedMessagesError(count: response.malformedCount)
            analytics.reportInternalError(error)
            // Replacing with an empty set would delete the owner's whole cache.
            if response.messages.isEmpty {
                finish(.failure(error))
                return
            }
        }

        // The server still returns dismissed messages; a closure so the log is read on the write
        // queue, in order with dismissals' deletes.
        store.reconcile(
            response.messages, owner: scope.owner, maxStoredMessages: config.maxStoredMessages,
            isStillCurrent: { [weak self] in self?.isCurrent(scope) == true },
            suppressing: { HightouchMessages.dismissedIds(owner: scope.owner) }
        ) { [weak self] result in
            guard let self = self else { return }
            guard self.isCurrent(scope) else {
                self.finish(.success(HightouchMessagesChange()))
                return
            }
            switch result {
            case .success(let outcome):
                if updatesCooldown {
                    self.userDefaults.set(Date().timeIntervalSince1970, forKey: MessagesSyncCoordinator.lastSyncedAtDefaultsKey)
                    self.userDefaults.set(scope.cooldownKey, forKey: MessagesSyncCoordinator.lastSyncedOwnerDefaultsKey)
                }

                let change = HightouchMessagesChange(
                    insertedIds: outcome.insertedIds,
                    updatedIds: outcome.updatedIds,
                    removedIds: outcome.removedIds
                )
                if !change.insertedIds.isEmpty || !change.updatedIds.isEmpty || !change.removedIds.isEmpty {
                    HightouchMessages.notifyChange(change)
                }
                self.finish(.success(change))
            case .failure(is MessageStore.StaleReconciliation):
                // The gate may already have reopened. A skipped write never counts as a sync.
                self.finish(.success(HightouchMessagesChange()))
            case .failure(let error):
                self.analytics.reportInternalError(error)
                self.finish(.failure(error))
            }
        }
    }

    private func finish(_ result: Result<HightouchMessagesChange, Error>) {
        stateQueue.async {
            let completions = self.inFlightCompletions
            self.inFlightCompletions = []
            self.inFlightScope = nil
            self.deliver(result, to: completions)

            if let followUp = self.queuedFollowUp {
                self.queuedFollowUp = nil
                self.begin(force: followUp.force, updatesCooldown: followUp.updatesCooldown, completions: followUp.completions)
            }
        }
    }

    private func deliver(_ result: Result<HightouchMessagesChange, Error>, to completions: [Completion]) {
        guard !completions.isEmpty else { return }
        DispatchQueue.main.async {
            for completion in completions {
                completion(result)
            }
        }
    }
}
#endif
