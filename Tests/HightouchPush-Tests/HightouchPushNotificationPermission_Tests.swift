import XCTest
#if os(Linux)
import FoundationNetworking
#endif
@testable import Hightouch
@testable import HightouchPush
#if os(iOS) || targetEnvironment(macCatalyst)
import UIKit
import UserNotifications
#endif

final class HightouchPushNotificationPermission_Tests: XCTestCase {

    private let apnsKey = "com.hightouch.push.apnsToken"
    private let lastUploadKey = "com.hightouch.push.lastTokenUploadAt"
    private let cachedPermissionKey = "com.hightouch.push.osNotificationPermission"
    private let lastReportedPermissionKey = "com.hightouch.push.lastReportedOsNotificationPermission"
    private let tokenA = Data([0x01, 0x02, 0x03, 0x04])
    private let tokenB = Data([0x0a, 0x0b, 0x0c, 0x0d])

    private var reader: FakeNotificationPermissionReader!
    private var output: OutputReaderPlugin!
    private var originalApplicationIsActive: (() -> Bool)!

    override func setUp() {
        super.setUp()
        clearStoredState()
        HightouchPush.resetForcedUploadForTesting()
        originalApplicationIsActive = HightouchPush.applicationIsActive
        HightouchPush.applicationIsActive = { false }
        reader = FakeNotificationPermissionReader()
        HightouchPush.notificationPermissionReader = reader
        initializeAndAttachOutput()
    }

    override func tearDown() {
        HightouchPush.analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        HightouchPush.notificationPermissionReader = SystemNotificationPermissionReader()
        HightouchPush.applicationIsActive = originalApplicationIsActive
        HightouchPush.resetForcedUploadForTesting()
        clearStoredState()
        super.tearDown()
    }

    private func clearStoredState() {
        for key in [apnsKey, lastUploadKey, cachedPermissionKey, lastReportedPermissionKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func initializeAndAttachOutput(config: HightouchPushConfig = HightouchPushConfig(appId: "os-permission-app")) {
        let analytics = Analytics(configuration: Configuration(writeKey: "\(name)-os-permission").flushPolicies([]))
        output = OutputReaderPlugin()
        analytics.add(plugin: output)
        waitUntilStarted(analytics: analytics)
        HightouchPush.initialize(analytics: analytics, config: config)
    }

    private func tokenEvents(ofType providerEventType: String) -> [TrackEvent] {
        output.events.compactMap { $0 as? TrackEvent }
            .filter { $0.event == "CEP Push Token Events" }
            .filter { $0.properties?.dictionaryValue?["provider_event_type"] as? String == providerEventType }
    }

    private var registrations: [TrackEvent] { tokenEvents(ofType: "registered") }

    private func permission(of event: TrackEvent?) -> String? {
        event?.properties?.dictionaryValue?["os_notification_permission"] as? String
    }

    private var lastReported: String? { UserDefaults.standard.string(forKey: lastReportedPermissionKey) }

    // MARK: - Wire values

    func testWireValues() {
        XCTAssertEqual(
            OsNotificationPermission.allCases.map(\.rawValue),
            ["authorized", "provisional", "ephemeral", "denied", "not_determined"]
        )
        XCTAssertEqual(OsNotificationPermission.property, "os_notification_permission")
    }

    func testStoredValueRoundTripsAndUnknownStringsAreRejected() {
        for permission in OsNotificationPermission.allCases {
            XCTAssertEqual(OsNotificationPermission(rawValue: permission.rawValue), permission)
        }
        XCTAssertNil(OsNotificationPermission(rawValue: "notDetermined"))
        XCTAssertNil(OsNotificationPermission(rawValue: ""))
    }

    // MARK: - initialize

    func testInitializeWarmsTheCacheWithoutUploading() {
        UserDefaults.standard.set(tokenA, forKey: apnsKey)
        reader.permission = .authorized
        let readsBefore = reader.readCount

        initializeAndAttachOutput()

        XCTAssertEqual(reader.readCount, readsBefore + 1)
        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .authorized)
        XCTAssertTrue(registrations.isEmpty, "initialize only reads; the APNs callback or a foreground registers")
    }

    func testInitializeWhileTheAppIsAlreadyActiveRegistersAChangedPermission() {
        HightouchPush.register(token: tokenA)
        XCTAssertNil(permission(of: registrations.last))
        HightouchPush.applicationIsActive = { true }
        reader.permission = .authorized

        initializeAndAttachOutput()

        XCTAssertEqual(lastReported, "authorized", "no didBecomeActive follows a lazy initialize, so it reports now")
        XCTAssertEqual(registrations.count, 1)
        XCTAssertEqual(permission(of: registrations.last), "authorized")
    }

    func testInitializeWhileTheAppIsAlreadyActiveWithAnUnchangedPermissionUploadsNothing() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)
        HightouchPush.applicationIsActive = { true }

        initializeAndAttachOutput()

        XCTAssertTrue(registrations.isEmpty)
    }

    // MARK: - register(token:)

    func testRegisterStampsTheCachedPermission() {
        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()

        HightouchPush.register(token: tokenA)

        XCTAssertEqual(registrations.count, 1)
        XCTAssertEqual(permission(of: registrations.last), "denied")
        XCTAssertEqual(lastReported, "denied")
    }

    func testRegisterWithoutACachedPermissionOmitsTheProperty() {
        HightouchPush.register(token: tokenA)

        XCTAssertEqual(registrations.count, 1)
        XCTAssertNil(registrations.last?.properties?.dictionaryValue?["os_notification_permission"])
        XCTAssertNil(lastReported)
    }

    func testChangedPermissionUploadsInsideTheHeartbeatInterval() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)
        XCTAssertEqual(registrations.count, 1)

        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()

        XCTAssertEqual(registrations.count, 2, "a permission change must upload despite the heartbeat window")
        XCTAssertEqual(permission(of: registrations.last), "denied")
        XCTAssertEqual(lastReported, "denied")

        HightouchPush.register(token: tokenA)
        XCTAssertEqual(registrations.count, 2, "the change was reported, so the next register is deduped")
    }

    func testUnchangedPermissionDoesNotUploadInsideTheHeartbeatInterval() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)

        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)

        XCTAssertEqual(registrations.count, 1)
    }

    func testAPermissionFirstReadAfterTheTokenUploadsIsReported() {
        HightouchPush.register(token: tokenA)
        XCTAssertNil(permission(of: registrations.last))

        reader.permission = .notDetermined
        HightouchPush.refreshNotificationPermission()

        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "not_determined")
    }

    func testUploadWithoutAPermissionClearsTheLastReportedValueSoTheNextReadIsAChange() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)

        reader.permission = nil
        HightouchPush.refreshNotificationPermission()
        XCTAssertNil(HightouchPush.cachedNotificationPermission)
        XCTAssertEqual(registrations.count, 1, "an unknown read alone is not a change")

        HightouchPush.register(token: tokenB)
        XCTAssertEqual(registrations.count, 2)
        XCTAssertNil(permission(of: registrations.last))
        XCTAssertNil(lastReported)

        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        XCTAssertEqual(registrations.count, 3, "the backend cleared its value, so the same value is reported again")
        XCTAssertEqual(permission(of: registrations.last), "authorized")
    }

    // MARK: - refreshNotificationPermission

    func testRefreshWithoutATokenOnlyUpdatesTheCache() {
        reader.permission = .provisional
        var completed = false

        HightouchPush.refreshNotificationPermission { completed = true }

        XCTAssertTrue(completed)
        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .provisional)
        XCTAssertTrue(registrations.isEmpty)
        XCTAssertNil(lastReported)
    }

    func testRefreshWithATokenUploadsOnChangeBeforeCompleting() {
        HightouchPush.register(token: tokenA)
        reader.permission = .authorized
        var registrationsAtCompletion: Int?

        HightouchPush.refreshNotificationPermission {
            registrationsAtCompletion = self.registrations.count
        }

        XCTAssertEqual(registrationsAtCompletion, 2)
        XCTAssertEqual(permission(of: registrations.last), "authorized")
    }

    func testRefreshReportsWhetherItUploaded() {
        HightouchPush.register(token: tokenA)
        reader.permission = .ephemeral
        var results: [Bool] = []

        HightouchPush.refreshNotificationPermissionReportingUpload { results.append($0) }
        HightouchPush.refreshNotificationPermissionReportingUpload { results.append($0) }

        XCTAssertEqual(results, [true, false])
        XCTAssertEqual(permission(of: registrations.last), "ephemeral")
    }

    func testRefreshWaitsForAnAsynchronousRead() {
        HightouchPush.register(token: tokenA)
        reader.defersCompletion = true
        reader.permission = .denied
        var completed = false

        HightouchPush.refreshNotificationPermission { completed = true }

        XCTAssertFalse(completed)
        XCTAssertEqual(registrations.count, 1)

        reader.completePendingReads()

        XCTAssertTrue(completed)
        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testLateRefreshCannotUndoANewerPermissionOrBlockPushHandling() {
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        reader.defersCompletion = true
        var flushesWhenHandled: [Int] = []
        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {
            flushesWhenHandled.append(flushes.flushCount)
        }

        reader.defersCompletion = false
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        reader.permission = .notDetermined
        reader.completePendingReads()

        XCTAssertEqual(flushesWhenHandled, [1])
        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .authorized)
        XCTAssertEqual(lastReported, "authorized")
        XCTAssertEqual(registrations.compactMap(permission), ["authorized"])
    }

    func testLateInitializationReadCannotOverwriteANewerRefresh() {
        reader.defersCompletion = true
        initializeAndAttachOutput()
        reader.defersCompletion = false
        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()

        reader.permission = .authorized
        reader.completePendingReads()
        HightouchPush.register(token: tokenA)

        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testRegisterWhileAReadIsPendingStampsThePreviousValueAndTheReadThenReportsTheNewOne() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)
        reader.defersCompletion = true
        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()

        HightouchPush.register(token: tokenB)
        XCTAssertEqual(permission(of: registrations.last), "authorized")

        reader.completePendingReads()
        XCTAssertEqual(registrations.count, 3)
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testRefreshFromABackgroundThreadDoesItsWorkAndCompletesOnTheMainThread() {
        HightouchPush.register(token: tokenA)
        reader.permission = .denied
        let completed = expectation(description: "refresh completion")

        DispatchQueue.global().async {
            HightouchPush.refreshNotificationPermission {
                XCTAssertTrue(Thread.isMainThread)
                completed.fulfill()
            }
        }
        wait(for: [completed], timeout: 5)

        XCTAssertEqual(reader.readsOnMainThread.last, true)
        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testAReaderCompletingOnABackgroundQueueStillRegistersOnTheMainThread() {
        HightouchPush.register(token: tokenA)
        reader.completionQueue = DispatchQueue.global()
        reader.permission = .provisional
        let completed = expectation(description: "refresh completion")

        HightouchPush.refreshNotificationPermission {
            XCTAssertTrue(Thread.isMainThread)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)

        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "provisional")
    }

    func testRefreshBeforeInitializeDoesNothingButStillCompletes() {
        HightouchPush.register(token: tokenA)
        reader.permission = .denied
        let readsBefore = reader.readCount
        var results: [Bool] = []

        HightouchPush.refreshNotificationPermissionReportingUpload(isInitialized: false) { results.append($0) }

        XCTAssertEqual(results, [false])
        XCTAssertEqual(reader.readCount, readsBefore, "the OS must not be asked before initialize()")
        XCTAssertNil(HightouchPush.cachedNotificationPermission)
        XCTAssertEqual(registrations.count, 1)
    }

    // MARK: - logout and wipeData

    func testLogoutStampsTheDisabledEventWithTheCachedPermission() {
        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)
        HightouchPush.identify(userId: "os-permission-user")

        HightouchPush.logout()

        let disabled = tokenEvents(ofType: "disabled")
        XCTAssertEqual(disabled.count, 1)
        XCTAssertEqual(permission(of: disabled.first), "denied")
    }

    func testLogoutWithoutACachedPermissionOmitsTheProperty() {
        HightouchPush.register(token: tokenA)
        HightouchPush.identify(userId: "os-permission-user")

        HightouchPush.logout()

        let disabled = tokenEvents(ofType: "disabled")
        XCTAssertEqual(disabled.count, 1)
        XCTAssertNil(disabled.first?.properties?.dictionaryValue?["os_notification_permission"])
    }

    func testWipeDataClearsTheLastReportedPermissionAndKeepsTheCache() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)
        XCTAssertEqual(lastReported, "authorized")

        HightouchPush.wipeData()

        XCTAssertNil(lastReported)
        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .authorized)
        let deletions = tokenEvents(ofType: "deleted")
        XCTAssertEqual(deletions.count, 1)
        XCTAssertNil(deletions.first?.properties?.dictionaryValue?["os_notification_permission"])

        HightouchPush.setDataCollectionEnabled(true)

        XCTAssertEqual(permission(of: registrations.last), "authorized", "re-enabling reports the permission again")
        XCTAssertEqual(lastReported, "authorized")
    }

    // MARK: - Data collection

    func testWithDataCollectionOffAChangeUploadsNothingAndIsNotRecordedAsReported() {
        HightouchPush.register(token: tokenA)
        HightouchPush.setDataCollectionEnabled(false)

        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()

        XCTAssertEqual(registrations.count, 1)
        XCTAssertNil(lastReported)
        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .denied, "the read is still stored locally")

        HightouchPush.setDataCollectionEnabled(true)

        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "denied")
        XCTAssertEqual(lastReported, "denied")
    }

    func testWithTheKillSwitchOffAChangeIsNotRecordedAsReported() {
        HightouchPush.register(token: tokenA)
        HightouchPush.analytics.enabled = false

        reader.permission = .denied
        HightouchPush.refreshNotificationPermission()

        XCTAssertEqual(registrations.count, 1)
        XCTAssertNil(lastReported)
    }

    // MARK: - Silent push wake

    private func attachFlushCounter() -> FlushCountingPlugin {
        let counter = FlushCountingPlugin()
        HightouchPush.analytics.add(plugin: counter)
        return counter
    }

    func testPushWakeWaitsForTheReadBeforeHandlingThePush() {
        HightouchPush.register(token: tokenA)
        reader.defersCompletion = true
        reader.permission = .denied
        var registrationsWhenHandled: Int?

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {
            registrationsWhenHandled = self.registrations.count
        }
        XCTAssertNil(registrationsWhenHandled, "the push must not be handled before the read completes")

        reader.completePendingReads()

        XCTAssertEqual(registrationsWhenHandled, 2)
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testPushWakeTimeoutContinuesOnceAndIgnoresTheLateRead() {
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        reader.defersCompletion = true
        let handled = expectation(description: "push handled without waiting for settings")
        var flushesWhenHandled: [Int] = []

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true, timeout: 0) {
            flushesWhenHandled.append(flushes.flushCount)
            handled.fulfill()
        }
        reader.defersCompletion = false
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        wait(for: [handled], timeout: 2)

        reader.permission = .denied
        reader.completePendingReads()

        XCTAssertEqual(flushesWhenHandled, [1])
        XCTAssertEqual(flushes.flushCount, 1)
        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .authorized)
    }

    func testTimedOutCommandWakeDoesNotReportALatePermission() {
        HightouchPush.register(token: tokenA)
        reader.defersCompletion = true
        let handled = expectation(description: "command handling started")
        var calls = 0
        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: false, timeout: 0) {
            calls += 1
            handled.fulfill()
        }
        wait(for: [handled], timeout: 2)

        reader.permission = .denied
        reader.completePendingReads()

        XCTAssertEqual(calls, 1)
        XCTAssertEqual(registrations.count, 1)
        XCTAssertNil(lastReported)
        reader.defersCompletion = false
        HightouchPush.refreshNotificationPermission()
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testPushWakeInTheBackgroundFlushesTheUploadBeforeHandlingThePush() {
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        reader.permission = .denied
        var flushesWhenHandled: Int?

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {
            flushesWhenHandled = flushes.flushCount
        }

        XCTAssertEqual(flushesWhenHandled, 1)
    }

    func testColdPushWakeFlushesRegistrationAfterStartupBeforeCompleting() throws {
        UserDefaults.standard.set(tokenA, forKey: apnsKey)
        let analytics = Analytics(configuration: Configuration(writeKey: UUID().uuidString).flushPolicies([]))
        let destination = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = PushTestRecordingHTTPClient(analytics: analytics)
        destination.httpClient = client
        HightouchPush.initialize(analytics: analytics, config: HightouchPushConfig(appId: "os-permission-app"))
        reader.permission = .denied
        let handled = expectation(description: "cold push handled")

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {
            let properties = client.uploadedBatches.flatMap { $0 }.compactMap { $0["properties"] as? [String: Any] }
            XCTAssertEqual(properties.compactMap { $0["provider_event_type"] as? String }, ["registered"])
            XCTAssertEqual(properties.first?["os_notification_permission"] as? String, "denied")
            handled.fulfill()
        }

        wait(for: [handled], timeout: 5)
    }

    func testPushWakeFlushesIfAppBackgroundsDuringRead() {
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        HightouchPush.applicationIsActive = { true }
        reader.defersCompletion = true
        reader.permission = .denied

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {}
        HightouchPush.applicationIsActive = { false }
        reader.completePendingReads()

        XCTAssertEqual(flushes.flushCount, 1)
    }

    func testPushWakeLeavesTheFlushToAPushThatFlushesWhenHandled() {
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        reader.permission = .denied
        var handled = false

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: false) { handled = true }

        XCTAssertTrue(handled)
        XCTAssertEqual(registrations.count, 2, "the upload is still tracked, for the push's own flush to send")
        XCTAssertEqual(flushes.flushCount, 0)
    }

    func testPushWakeInTheForegroundDoesNotFlush() {
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        HightouchPush.applicationIsActive = { true }
        reader.permission = .denied

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {}

        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(flushes.flushCount, 0)
    }

    func testPushWakeWithoutAnUploadDoesNotFlush() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)
        let flushes = attachFlushCounter()
        var handled = false

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) { handled = true }

        XCTAssertTrue(handled)
        XCTAssertEqual(registrations.count, 1)
        XCTAssertEqual(flushes.flushCount, 0)
    }

    // MARK: - iOS: status mapping, foreground and silent push wake

    #if os(iOS) || targetEnvironment(macCatalyst)
    func testPermissionRefreshesDoNotRepeatAPNsRegistrationCallbacks() {
        let plugin = RegistrationRecorder()
        HightouchPush.analytics.add(plugin: plugin)
        HightouchPush.register(token: tokenA)
        reader.permission = .authorized

        HightouchPush.refreshNotificationPermission()
        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: true) {}

        XCTAssertEqual(plugin.tokens, [tokenA])
        XCTAssertEqual(permission(of: registrations.last), "authorized")
    }

    func testCommandWakeLeavesForcedRegistrationForTheLoginCallback() {
        HightouchPush.register(token: tokenA)
        HightouchPush.identify(userId: "os-permission-user")
        let flushes = attachFlushCounter()
        reader.permission = .authorized

        HightouchPush.refreshNotificationPermissionOnPushWake(flushUpload: false) {}

        XCTAssertEqual(flushes.flushCount, 0)
        XCTAssertEqual(permission(of: registrations.last), "authorized")
        HightouchPush.register(token: tokenA)
        XCTAssertEqual(flushes.flushCount, 1)
    }

    func testMapsEveryAuthorizationStatus() {
        XCTAssertEqual(OsNotificationPermission(UNAuthorizationStatus.authorized), .authorized)
        XCTAssertEqual(OsNotificationPermission(UNAuthorizationStatus.provisional), .provisional)
        XCTAssertEqual(OsNotificationPermission(UNAuthorizationStatus.denied), .denied)
        XCTAssertEqual(OsNotificationPermission(UNAuthorizationStatus.notDetermined), .notDetermined)
        if #available(iOS 14.0, macCatalyst 14.0, *) {
            XCTAssertEqual(OsNotificationPermission(UNAuthorizationStatus.ephemeral), .ephemeral)
        }
    }

    func testUnknownAuthorizationStatusMapsToNil() throws {
        let future = try XCTUnwrap(UNAuthorizationStatus(rawValue: 99))
        XCTAssertNil(OsNotificationPermission(future))
    }

    func testSystemReaderCompletesWithNilOutsideAnAppBundle() {
        var results: [OsNotificationPermission?] = []

        SystemNotificationPermissionReader().read { results.append($0) }

        XCTAssertEqual(results.count, 1, "the SPM test runner is not an app bundle, so it completes at once")
        XCTAssertNil(results.first ?? nil)
    }

    func testForegroundHeartbeatReportsAChangedPermissionOnce() {
        HightouchPush.register(token: tokenA)
        reader.permission = .denied

        HightouchPush.handleForegroundHeartbeat()
        HightouchPush.handleForegroundHeartbeat()

        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testForegroundHeartbeatWithoutATokenOnlyUpdatesTheCache() {
        reader.permission = .authorized

        HightouchPush.handleForegroundHeartbeat()

        XCTAssertEqual(HightouchPush.cachedNotificationPermission, .authorized)
        XCTAssertTrue(registrations.isEmpty)
    }

    func testDidBecomeActiveRefreshesThePermission() {
        HightouchPush.register(token: tokenA)
        reader.permission = .authorized
        let readsBefore = reader.readCount

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let deadline = Date().addingTimeInterval(2)
        while registrations.count < 2, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertGreaterThan(reader.readCount, readsBefore)
        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(permission(of: registrations.last), "authorized")
    }

    private func driveSilentPush(
        _ userInfo: [AnyHashable: Any],
        onComplete: @escaping () -> Void = {}
    ) -> UIBackgroundFetchResult? {
        var captured: UIBackgroundFetchResult?
        let completed = expectation(description: "fetch completion")
        HightouchAppIntegration.application(
            UIApplication.shared,
            didReceiveRemoteNotification: userInfo,
            fetchCompletionHandler: { result in
                captured = result
                onComplete()
                completed.fulfill()
            }
        )
        wait(for: [completed], timeout: 5)
        return captured
    }

    func testSilentPushWakeReportsAChangedPermissionBeforeHandlingThePush() {
        HightouchPush.register(token: tokenA)
        reader.permission = .denied
        let readsBefore = reader.readCount
        var registrationsAtCompletion: Int?

        let result = driveSilentPush(["aps": ["content-available": 1]]) {
            registrationsAtCompletion = self.registrations.count
        }

        XCTAssertEqual(result, .noData, "the push itself is handled as before")
        XCTAssertEqual(reader.readCount, readsBefore + 1)
        XCTAssertEqual(registrationsAtCompletion, 2, "the registration is tracked before the OS is told we are done")
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }

    func testSilentPushWakeWithAnUnchangedPermissionUploadsNothing() {
        reader.permission = .authorized
        HightouchPush.refreshNotificationPermission()
        HightouchPush.register(token: tokenA)

        let result = driveSilentPush(["aps": ["content-available": 1]])

        XCTAssertEqual(result, .noData)
        XCTAssertEqual(registrations.count, 1)
    }

    private let commandPush: [AnyHashable: Any] = [
        "aps": ["content-available": 1],
        "hightouch": ["command": ["verb": "syncMessages"]],
    ]

    func testCommandWakeFlushesPermissionAndDeliveryTogetherWhenMessagesAreEnabled() throws {
        HightouchMessages.resetForTesting()
        defer { HightouchMessages.resetForTesting() }
        XCTAssertFalse(HightouchAppIntegration.flushesWhenHandled(commandPush), "messages off: nothing flushes it")

        var config = HightouchPushConfig(appId: "os-permission-app")
        var messages = HightouchMessagesConfig()
        messages.syncOnLaunch = false
        config.messages = messages
        HightouchMessages.testStoreLocation = .ephemeral
        initializeAndAttachOutput(config: config)

        XCTAssertTrue(HightouchAppIntegration.flushesWhenHandled(commandPush))
        let destination = try XCTUnwrap(HightouchPush.analytics.find(pluginType: SegmentDestination.self))
        let client = PushTestRecordingHTTPClient(analytics: HightouchPush.analytics)
        destination.httpClient = client
        HightouchPush.register(token: tokenA)
        HightouchPush.analytics.flush()
        client.uploadedBatches.removeAll()
        let flushes = attachFlushCounter()
        reader.permission = .denied

        XCTAssertEqual(driveSilentPush(commandPush), .noData)

        XCTAssertEqual(flushes.flushCount, 1)
        let properties = client.uploadedBatches.flatMap { $0 }.compactMap { $0["properties"] as? [String: Any] }
        XCTAssertEqual(properties.compactMap { $0["provider_event_type"] as? String }, ["registered", "delivered"])
        XCTAssertEqual(properties.first?["os_notification_permission"] as? String, "denied")
    }

    func testAPlainOrCustomDataPushDoesNotFlushWhenHandled() {
        XCTAssertFalse(HightouchAppIntegration.flushesWhenHandled(["aps": ["content-available": 1]]))
        XCTAssertFalse(HightouchAppIntegration.flushesWhenHandled([
            "aps": ["content-available": 1],
            "hightouch": ["messageId": "push-msg-1", "customData": ["foo": "bar"]],
        ]))
    }

    func testSilentPushWakeStillRunsTheCustomDataDelegate() {
        let delegate = RecordingSilentPushDelegate()
        var config = HightouchPushConfig(appId: "os-permission-app")
        config.silentPushDelegate = delegate
        initializeAndAttachOutput(config: config)
        HightouchPush.register(token: tokenA)
        reader.permission = .denied

        let result = driveSilentPush([
            "aps": ["content-available": 1],
            "hightouch": ["messageId": "push-msg-1", "customData": ["foo": "bar"]],
        ])

        XCTAssertEqual(result, .newData)
        XCTAssertEqual(delegate.received, [["foo": "bar"]])
        XCTAssertEqual(permission(of: registrations.last), "denied")
    }
    #endif
}

/// Mutated by the test on the main thread only, so unchecked.
private final class FakeNotificationPermissionReader: NotificationPermissionReading, @unchecked Sendable {
    var permission: OsNotificationPermission?
    var defersCompletion = false
    var completionQueue: DispatchQueue?
    private(set) var readsOnMainThread: [Bool] = []
    private var pending: [(OsNotificationPermission?) -> Void] = []

    var readCount: Int { readsOnMainThread.count }

    func read(completion: @escaping @Sendable (OsNotificationPermission?) -> Void) {
        readsOnMainThread.append(Thread.isMainThread)
        let permission = permission
        if defersCompletion {
            pending.append(completion)
        } else if let completionQueue {
            completionQueue.async { completion(permission) }
        } else {
            completion(permission)
        }
    }

    func completePendingReads() {
        let completions = pending
        pending.removeAll()
        completions.forEach { $0(permission) }
    }
}

private final class FlushCountingPlugin: UtilityPlugin {
    let type = PluginType.after
    weak var analytics: Analytics?
    private(set) var flushCount = 0

    func flush() {
        flushCount += 1
    }
}

#if os(iOS) || targetEnvironment(macCatalyst)
private final class RegistrationRecorder: UtilityPlugin, RemoteNotifications {
    let type = PluginType.utility
    weak var analytics: Analytics?
    private(set) var tokens: [Data] = []

    func registeredForRemoteNotifications(deviceToken: Data) {
        tokens.append(deviceToken)
    }
}

private final class RecordingSilentPushDelegate: HightouchSilentPushDelegate {
    private(set) var received: [[String: String]] = []

    func receive(customData: [String: String]) async {
        received.append(customData)
    }
}
#endif
