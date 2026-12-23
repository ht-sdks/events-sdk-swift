import XCTest
@testable import HightouchPush
@_spi(HightouchInternal) import Hightouch

#if canImport(CoreData) && (os(iOS) || os(macOS) || targetEnvironment(macCatalyst))
import CoreData

final class MessagesMobileFence_Tests: XCTestCase {
    private final class Identity {
        var owner = MessageOwner(kind: .userId, id: "Jos\u{e9}")
        var token = "aabb"
        var confirmedUser: String? = "Jos\u{e9}"
        var confirmedToken = "aabb"
        var deviceId = "install-1"
        var session = "session-1"
        var afterNextFence: (() -> Void)?
        var engine: MobileSyncEngine?

        func fence(userId: String, token: String) -> InboxFence? {
            if let engine { return engine.view.record?.inboxFence(userId: userId, token: token) }
            guard let confirmedUser, confirmedUser.utf8.elementsEqual(userId.utf8),
                  confirmedToken == token else { return nil }
            let snapshot = "\(deviceId):\(session):\(confirmedToken)"
            if let callback = afterNextFence {
                afterNextFence = nil
                callback()
            }
            return .mobile(confirmation: snapshot)
        }
    }

    private let identity = Identity()
    private let suite = "MessagesMobileFence-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var analytics = Analytics(configuration: Configuration(writeKey: suite))
    private var store: MessageStore!
    private var coordinator: MessagesSyncCoordinator!

    override func setUpWithError() throws {
        StubMessagesURLProtocol.reset()
        store = try makeStore()
        try replaceAllSync(store, [makeMessage(id: "cached")], owner: identity.owner)
        waitUntilStarted(analytics: analytics)
        let config = HightouchMessagesConfig()
        let client = MessagesHTTPClient(analytics: analytics, config: config, protocolClasses: [StubMessagesURLProtocol.self])
        coordinator = MessagesSyncCoordinator(
            analytics: analytics, config: config, store: store, client: client, userDefaults: defaults,
            ownerProvider: { [identity] _ in identity.owner },
            deviceTokenProvider: { [identity] in identity.token },
            inboxFence: identity.fence(userId:token:)
        )
    }

    override func tearDown() {
        StubMessagesURLProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
        UserDefaults.standard.removePersistentDomain(forName: "com.hightouch.storage.\(suite)")
        coordinator = nil
        store = nil
        super.tearDown()
    }

    @discardableResult
    private func sync(force: Bool = false, updatesCooldown: Bool = true) throws -> HightouchMessagesChange {
        let done = expectation(description: "sync completed")
        var result: Result<HightouchMessagesChange, Error>?
        coordinator.sync(force: force, updatesCooldown: updatesCooldown) {
            result = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(result).get()
    }

    private func assertCacheAndCooldownUntouched(owner: MessageOwner) {
        XCTAssertEqual(store.messages(matching: HightouchMessageQuery(), owner: owner).map(\.messageId), ["cached"])
        XCTAssertNil(defaults.object(forKey: MessagesSyncCoordinator.lastSyncedAtDefaultsKey))
        XCTAssertNil(defaults.object(forKey: MessagesSyncCoordinator.lastSyncedOwnerDefaultsKey))
    }

    func testLinkConfirmedWithOldTokenWaitsForNewTokenConfirmation() throws {
        identity.token = "ccdd"
        identity.confirmedUser = nil
        try sync(force: true) // launch
        identity.confirmedUser = identity.owner.id
        try sync(updatesCooldown: false) // link confirmed
        try sync() // foreground
        try sync(force: true) // silent push
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 0)
        assertCacheAndCooldownUntouched(owner: identity.owner)

        identity.confirmedToken = identity.token
        let change = try sync(updatesCooldown: false) // token confirmed
        XCTAssertEqual(change.removedIds, ["cached"])
        try sync()
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 1)
        let request = try XCTUnwrap(StubMessagesURLProtocol.capturedRequests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-hightouch-device-token"), identity.token)
    }

    func testReplacementDeviceDoesNotInheritSameUsersCooldown() throws {
        try sync()
        identity.deviceId = "install-2"
        try sync()
        try sync()
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
    }

    func testNewTokenConfirmationDoesNotInheritSameUsersCooldown() throws {
        try sync()
        let original = "\(identity.owner.storageKey)\ninstall-1:session-1:aabb"
        XCTAssertEqual(defaults.string(forKey: MessagesSyncCoordinator.lastSyncedOwnerDefaultsKey),
                       "mobile:" + mobileHash(Data(original.utf8)))
        identity.token = "ccdd"
        identity.confirmedToken = identity.token
        try sync(updatesCooldown: false)
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
    }

    func testEngineFenceRejectsInactiveProvidersAndPreservesCachedInbox() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        identity.engine = f.engine
        identity.owner = MessageOwner(kind: .userId, id: "A")
        identity.token = "aaaa"
        try replaceAllSync(store, [makeMessage(id: "cached")], owner: identity.owner)
        for status in ["invalid", "unregistered"] {
            f.server.devices[id]?.provider = status
            f.server.devices[id]?.sequence += 1
            f.engine.queue.sync { f.engine.record?.stateProbe = .ordinary }
            f.engine.trigger()
            try f.answer(.state)
            XCTAssertEqual(f.record?.snapshot?.providerStatus.rawValue, status)
            XCTAssertNil(f.record?.inboxFence(userId: "A", token: identity.token))
            try sync(force: true)
            XCTAssertEqual(StubMessagesURLProtocol.requestCount, 0)
            assertCacheAndCooldownUntouched(owner: identity.owner)
        }
    }

    func testEngineTokenRotationBypassesCooldownAndQueuesBehindStaleFetch() throws {
        let f = try RecoveryFixture()
        let deviceId = try f.register(linked: true)
        identity.engine = f.engine
        identity.owner = MessageOwner(kind: .userId, id: "A")
        identity.token = "aaaa"
        let initial = try XCTUnwrap(f.record?.inboxFence(userId: "A", token: "aaaa"))
        let session = try XCTUnwrap(f.record?.session)
        let link = try XCTUnwrap(f.record?.confirmed)
        let ack = try XCTUnwrap(f.record?.acknowledged)
        XCTAssertEqual(initial, .mobile(confirmation: "\(deviceId):\(session.id):\(link.key):\(ack.hash)"))
        try sync()
        try sync()
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 1)

        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token)
        identity.token = "bbbb"
        XCTAssertNotEqual(initial, try XCTUnwrap(f.record?.inboxFence(userId: "A", token: "bbbb")))
        let followUp = expectation(description: "fetch for the latest confirmed token")
        StubMessagesURLProtocol.onRequest = { [identity, coordinator] count in
            guard count == 2 else { return }
            f.engine.observe("cccc", fromOS: true)
            do { try f.answer(.token) } catch { return XCTFail("\(error)") }
            identity.token = "cccc"
            coordinator?.sync(force: false) { _ in followUp.fulfill() }
        }
        try sync()
        wait(for: [followUp], timeout: 5)
        XCTAssertEqual(StubMessagesURLProtocol.capturedRequests.map {
            $0.value(forHTTPHeaderField: "x-hightouch-device-token")
        }, ["aaaa", "bbbb", "cccc"])
    }

    func testStaleEmptyResponseCannotClearCacheOrStampCooldown() throws {
        let owner = identity.owner
        let changes: [(Identity) -> Void] = [
            { $0.owner = MessageOwner(kind: .userId, id: "Jose\u{301}") }, // Same Swift string, distinct bytes.
            { $0.deviceId = "install-2" },
            { $0.session = "session-2" },
            { $0.token = "ccdd" },
            { $0.confirmedUser = nil }
        ]
        for (index, change) in changes.enumerated() {
            StubMessagesURLProtocol.onRequest = { [identity] _ in change(identity) }
            let result = try sync(force: true)
            XCTAssertTrue(result.removedIds.isEmpty)
            XCTAssertEqual(StubMessagesURLProtocol.requestCount, index + 1)
            assertCacheAndCooldownUntouched(owner: owner)
            identity.owner = owner
            identity.token = identity.confirmedToken
        }
    }

    func testRetryableFailureDoesNotRetryUnderADifferentSession() throws {
        StubMessagesURLProtocol.enqueue(status: 500, body: Data())
        StubMessagesURLProtocol.onRequest = { [identity] _ in identity.session = "new-session" }
        try sync(force: true)
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 1)
        assertCacheAndCooldownUntouched(owner: identity.owner)
    }

    func testClosingEitherGateDuringFetchDiscardsSuccessAndFailure() throws {
        StubMessagesURLProtocol.onRequest = { [analytics] _ in analytics.dataCollectionEnabled = false }
        let change = try sync(force: true)
        XCTAssertTrue(change.removedIds.isEmpty)
        assertCacheAndCooldownUntouched(owner: identity.owner)

        analytics.dataCollectionEnabled = true
        StubMessagesURLProtocol.enqueue(status: 401, body: Data())
        StubMessagesURLProtocol.onRequest = { [analytics] _ in analytics.enabled = false }
        try sync(force: true) // A stale HTTP error is an unchanged sync, not a failure.
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
        assertCacheAndCooldownUntouched(owner: identity.owner)
    }

    private func assertDiscardedBeforeWrite(_ invalidate: @escaping () -> Void) throws {
        let owner = identity.owner
        let writer = store.writeContext
        StubMessagesURLProtocol.onRequest = { [identity] _ in
            // Let HTTP completion see a valid snapshot, then put the invalidation ahead
            // of reconcile on the same serial writer. No sleeps or cross-queue waits.
            identity.afterNextFence = { writer.perform { invalidate() } }
        }
        let result = try sync(force: true)
        XCTAssertTrue(result.insertedIds.isEmpty && result.updatedIds.isEmpty && result.removedIds.isEmpty)
        assertCacheAndCooldownUntouched(owner: owner)
    }

    func testSessionChangedBeforeQueuedWriteCannotClearCache() throws {
        try assertDiscardedBeforeWrite { [identity] in identity.session = "session-2" }
        XCTAssertEqual(identity.session, "session-2")
        StubMessagesURLProtocol.onRequest = nil
        XCTAssertEqual(try sync().removedIds, ["cached"])
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
    }

    func testFenceRestoredAtCompletionDoesNotTurnSkippedWriteIntoSuccessWithCooldown() throws {
        let writer = store.writeContext
        try assertDiscardedBeforeWrite { [identity] in
            let original = identity.session
            identity.session = "temporary-session"
            identity.afterNextFence = {
                XCTAssertFalse(writer.hasChanges, "Check the fence before staging any changes")
                identity.session = original
            }
        }
        XCTAssertEqual(identity.session, "session-1")
    }

    func testClosingEitherGateBeforeQueuedWriteCannotReplaceCache() throws {
        StubMessagesURLProtocol.enqueue(status: 200, body: Data(#"{"messages":[{"messageId":"new"}]}"#.utf8))
        try assertDiscardedBeforeWrite { [analytics] in analytics.dataCollectionEnabled = false }
        XCTAssertFalse(analytics.dataCollectionEnabled)
        analytics.dataCollectionEnabled = true
        try assertDiscardedBeforeWrite { [analytics] in analytics.enabled = false }
        XCTAssertFalse(analytics.enabled)
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
    }

    func testScopeLostWhileStagingDiscardsChangesBeforeSaveAndSkipsPruning() throws {
        let other = MessageOwner(kind: .userId, id: "other")
        try replaceAllSync(store, [makeMessage(id: "expired", expiresAt: .distantPast)], owner: other)
        let writer = store.writeContext
        let done = expectation(description: "staged replacement cancelled")
        store.reconcile([try makeMessage(id: "new")], owner: identity.owner, maxStoredMessages: 1,
                        isStillCurrent: { !writer.hasChanges }) { result in
            if case .failure(is MessageStore.StaleReconciliation) = result {
                XCTAssertFalse(writer.hasChanges)
            } else {
                XCTFail("Expected a stale reconciliation")
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        assertCacheAndCooldownUntouched(owner: identity.owner)
        XCTAssertEqual(totalRowCount(store), 2)
    }

    func testConfirmationDuringFetchQueuesNewSyncInsteadOfJoiningStaleOne() {
        let first = expectation(description: "stale fetch discarded")
        let second = expectation(description: "confirmed token fetched")
        StubMessagesURLProtocol.onRequest = { [identity, coordinator] count in
            guard count == 1 else { return }
            identity.token = "ccdd"
            identity.confirmedToken = identity.token
            coordinator?.sync(force: false, updatesCooldown: false) { result in
                XCTAssertEqual((try? result.get())?.removedIds, ["cached"])
                second.fulfill()
            }
        }
        coordinator.sync(force: false) { result in
            XCTAssertEqual((try? result.get())?.removedIds, [])
            first.fulfill()
        }
        wait(for: [first, second], timeout: 5)
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
    }
}
#endif
