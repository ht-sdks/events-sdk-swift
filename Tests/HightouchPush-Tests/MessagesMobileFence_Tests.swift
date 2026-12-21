import XCTest
@testable import HightouchPush
import Hightouch

#if canImport(CoreData) && (os(iOS) || os(macOS) || targetEnvironment(macCatalyst))

final class MessagesMobileFence_Tests: XCTestCase {
    private final class Identity {
        var owner = MessageOwner(kind: .userId, id: "Jos\u{e9}")
        var token = "aabb"
        var confirmedUser: String? = "Jos\u{e9}"
        var confirmedToken = "aabb"
        var generation = "install-1"
        var session = "session-1"

        func fence(userId: String, token: String) -> String? {
            guard let confirmedUser, confirmedUser.utf8.elementsEqual(userId.utf8),
                  confirmedToken == token else { return nil }
            return "\(generation):\(session):\(confirmedToken)"
        }
    }

    private let identity = Identity()
    private let suite = "MessagesMobileFence-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var store: MessageStore!
    private var coordinator: MessagesSyncCoordinator!

    override func setUpWithError() throws {
        StubMessagesURLProtocol.reset()
        store = try makeStore()
        try replaceAllSync(store, [makeMessage(id: "cached")], owner: identity.owner)
        let analytics = Analytics(configuration: Configuration(writeKey: suite))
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

    func testNewTokenConfirmationDoesNotInheritSameUsersCooldown() throws {
        try sync()
        identity.token = "ccdd"
        identity.confirmedToken = identity.token
        try sync(updatesCooldown: false)
        XCTAssertEqual(StubMessagesURLProtocol.requestCount, 2)
    }

    func testStaleEmptyResponseCannotClearCacheOrStampCooldown() throws {
        let owner = identity.owner
        let changes: [(Identity) -> Void] = [
            { $0.owner = MessageOwner(kind: .userId, id: "Jose\u{301}") }, // Same Swift string, distinct bytes.
            { $0.generation = "install-2" },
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
