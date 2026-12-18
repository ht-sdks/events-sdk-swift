#if os(iOS) || targetEnvironment(macCatalyst)
import XCTest
@testable import Hightouch
@testable import HightouchPush
import UIKit

// A short injected deadline races a slow sync; the real 20s deadline would make this test too slow.
final class HightouchAppIntegrationCommand_Tests: XCTestCase {

    private final class FakeSilentPushDelegate: HightouchSilentPushDelegate {
        private(set) var receiveCallCount = 0
        private(set) var lastCustomData: [String: String]?

        func receive(customData: [String: String]) async {
            receiveCallCount += 1
            lastCustomData = customData
        }
    }

    private var silentPushDelegate: FakeSilentPushDelegate!

    override func setUp() {
        super.setUp()
        silentPushDelegate = FakeSilentPushDelegate()
        HightouchMessages.resetForTesting()
    }

    override func tearDown() {
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "\(name)-appintegration-teardown"),
            config: HightouchPushConfig(appId: "appintegration-teardown")
        )
        HightouchMessages.resetForTesting()
        silentPushDelegate = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func initialize(
        includeSilentPushDelegate: Bool = true,
        messagesEnabled: Bool = true,
        errorHandler: ((Error) -> Void)? = nil
    ) {
        var config = HightouchPushConfig(appId: "appintegration-test-app")
        if includeSilentPushDelegate {
            config.silentPushDelegate = silentPushDelegate
        }
        if messagesEnabled {
            var messages = HightouchMessagesConfig()
            messages.syncOnLaunch = false
            config.messages = messages
            HightouchMessages.testStoreLocation = .ephemeral
        }
        var configuration = Configuration(writeKey: "\(name)-appintegration")
        if let errorHandler = errorHandler {
            configuration = configuration.errorHandler(errorHandler)
        }
        HightouchPush.initialize(configuration: configuration, config: config)
    }

    private func hightouchUserInfo(
        messageId: String? = "push-msg-1",
        command: [String: Any]? = nil,
        customData: [String: String]? = nil
    ) -> [AnyHashable: Any] {
        var hightouch: [String: Any] = [:]
        if let messageId = messageId { hightouch["messageId"] = messageId }
        if let command = command { hightouch["command"] = command }
        if let customData = customData { hightouch["customData"] = customData }
        return [
            "aps": ["content-available": 1],
            "hightouch": hightouch,
        ]
    }

    @discardableResult
    private func driveApplication(_ userInfo: [AnyHashable: Any]) -> [UIBackgroundFetchResult] {
        var results: [UIBackgroundFetchResult] = []
        let completed = expectation(description: "fetch completion")
        HightouchAppIntegration.application(
            UIApplication.shared,
            didReceiveRemoteNotification: userInfo,
            fetchCompletionHandler: { result in
                results.append(result)
                completed.fulfill()
            }
        )
        wait(for: [completed], timeout: 5)
        return results
    }

    // MARK: - Regression: the pre-existing customData path is untouched

    func testCustomDataPushStillReachesSilentPushDelegateAndCompletesNewData() {
        initialize()

        let results = driveApplication(hightouchUserInfo(customData: ["foo": "bar"]))

        XCTAssertEqual(results, [.newData])
        XCTAssertEqual(silentPushDelegate.receiveCallCount, 1)
        XCTAssertEqual(silentPushDelegate.lastCustomData, ["foo": "bar"])
    }

    func testCustomDataPushWithNoDelegateCompletesNoData() {
        initialize(includeSilentPushDelegate: false)

        let results = driveApplication(hightouchUserInfo(customData: ["foo": "bar"]))

        XCTAssertEqual(results, [.noData])
    }

    func testNonHightouchPushCompletesNoData() {
        initialize()

        let completed = expectation(description: "fetch completion")
        var captured: UIBackgroundFetchResult?
        HightouchAppIntegration.application(
            UIApplication.shared,
            didReceiveRemoteNotification: ["aps": ["alert": "hi"]],
            fetchCompletionHandler: { result in
                captured = result
                completed.fulfill()
            }
        )
        wait(for: [completed], timeout: 5)

        XCTAssertEqual(captured, .noData)
    }

    private func assertNoDelivery(_ output: OutputReaderPlugin, file: StaticString = #filePath, line: UInt = #line) {
        let events = output.events.compactMap { $0 as? TrackEvent }
        XCTAssertFalse(events.contains {
            $0.properties?["provider_event_type"]?.stringValue == "delivered"
        }, file: file, line: line)
    }

    // MARK: - Inbox sync commands

    func testSyncWithChangesCompletesWithNewDataWithoutTrackingDelivery() {
        initialize()
        let output = OutputReaderPlugin()
        HightouchPush.analytics.add(plugin: output)
        waitUntilStarted(analytics: HightouchPush.analytics)
        let completed = expectation(description: "fetch completion")

        HightouchMessagesTrigger.handle(
            userInfo: hightouchUserInfo(command: ["verb": "syncMessages"]),
            completionHandler: { result in
                XCTAssertEqual(result, .newData)
                completed.fulfill()
            },
            sync: { _ in .changed(messageCount: 3) }
        )

        wait(for: [completed], timeout: 5)
        assertNoDelivery(output)
    }

    func testCommandWithoutCustomDataCompletesWithoutTrackingDelivery() {
        initialize()
        let output = OutputReaderPlugin()
        HightouchPush.analytics.add(plugin: output)
        waitUntilStarted(analytics: HightouchPush.analytics)

        let userInfo = hightouchUserInfo(messageId: nil, command: ["verb": "syncMessages"])
        let results = driveApplication(userInfo)

        XCTAssertEqual(results, [.noData], "there's no user id, so the real sync no-ops")

        assertNoDelivery(output)
    }

    // MARK: - Exactly-once completion

    func testCompletionFiresExactlyOnceForACommandPush() {
        initialize()

        let userInfo = hightouchUserInfo(command: ["verb": "syncMessages"])
        let results = driveApplication(userInfo)

        XCTAssertEqual(results.count, 1)
    }

    func testCompletionFiresExactlyOnceWhenDeadlineRacesASlowSync() {
        initialize()
        let output = OutputReaderPlugin()
        HightouchPush.analytics.add(plugin: output)
        waitUntilStarted(analytics: HightouchPush.analytics)

        let userInfo = hightouchUserInfo(command: ["verb": "syncMessages"])
        var results: [UIBackgroundFetchResult] = []
        let lock = NSLock()
        let deadlineFired = expectation(description: "deadline-driven completion")
        let slowSyncReturned = expectation(description: "slow sync eventually returns")

        HightouchMessagesTrigger.handle(
            userInfo: userInfo,
            completionHandler: { result in
                lock.lock(); results.append(result); lock.unlock()
                deadlineFired.fulfill()
            },
            isInitialized: true,
            deadline: 0.05,
            sync: { _ in
                try? await Task.sleep(nanoseconds: 300_000_000)
                slowSyncReturned.fulfill()
                return .changed(messageCount: 1)
            }
        )

        wait(for: [deadlineFired], timeout: 2)
        wait(for: [slowSyncReturned], timeout: 2)

        lock.lock()
        let finalResults = results
        lock.unlock()
        XCTAssertEqual(finalResults, [.noData], "the deadline must win the race, only once, and not report .failed")

        // Let the slow sync's (ignored) completion drain through main.
        let drained = expectation(description: "main drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        assertNoDelivery(output)
    }

    // MARK: - Messages not enabled

    func testCommandWithMessagesDisabledReportsAnErrorAndDoesNoWork() {
        var reported: [Error] = []
        initialize(messagesEnabled: false, errorHandler: { reported.append($0) })
        let output = OutputReaderPlugin()
        HightouchPush.analytics.add(plugin: output)
        waitUntilStarted(analytics: HightouchPush.analytics)

        let results = driveApplication(hightouchUserInfo(command: ["verb": "syncMessages"]))

        XCTAssertEqual(results, [.noData])
        XCTAssertEqual(reported.compactMap { ($0 as? MessagesNotEnabledError)?.verb }, ["syncMessages"])
        assertNoDelivery(output)
    }

    // MARK: - Sync failure

    func testFailedWhenSyncFails() {
        initialize()
        let output = OutputReaderPlugin()
        HightouchPush.analytics.add(plugin: output)
        waitUntilStarted(analytics: HightouchPush.analytics)

        let userInfo = hightouchUserInfo(command: ["verb": "syncMessages"])
        let completed = expectation(description: "fetch completion")
        var captured: UIBackgroundFetchResult?

        HightouchMessagesTrigger.handle(
            userInfo: userInfo,
            completionHandler: { result in
                captured = result
                completed.fulfill()
            },
            isInitialized: true,
            sync: { _ in .failed(URLError(.timedOut)) }
        )

        wait(for: [completed], timeout: 5)
        XCTAssertEqual(captured, .failed)
        assertNoDelivery(output)
    }

    // MARK: - Not initialized

    func testNoDataWhenNotInitialized() {
        let userInfo = hightouchUserInfo(command: ["verb": "syncMessages"])
        let completed = expectation(description: "fetch completion")
        var captured: UIBackgroundFetchResult?
        var syncWasCalled = false

        HightouchMessagesTrigger.handle(
            userInfo: userInfo,
            completionHandler: { result in
                captured = result
                completed.fulfill()
            },
            isInitialized: false,
            sync: { _ in
                syncWasCalled = true
                return .changed(messageCount: 1)
            }
        )

        wait(for: [completed], timeout: 5)
        XCTAssertEqual(captured, .noData)
        XCTAssertFalse(syncWasCalled, "a push that arrived before initialize() must not attempt any work")
    }

    // MARK: - Forward compatibility

    func testUnknownVerbFallsThroughToLegacyPath() {
        initialize()

        let userInfo = hightouchUserInfo(messageId: "push-msg-2", command: ["verb": "someFutureVerb"])
        let results = driveApplication(userInfo)

        XCTAssertEqual(results, [.noData])
        XCTAssertEqual(silentPushDelegate.receiveCallCount, 0)
    }
}
#endif
