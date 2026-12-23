import XCTest
@_spi(HightouchInternal) @testable import Hightouch
@_spi(HightouchInternal) @testable import HightouchPush
#if os(iOS) || targetEnvironment(macCatalyst)
import UIKit
#endif

final class MobileFacade_Tests: XCTestCase {
    private final class Collector: Plugin {
        let type = PluginType.after
        weak var analytics: Analytics?
        var events = [RawEvent]()
        func execute<T: RawEvent>(event: T?) -> T? {
            if let event { events.append(event) }
            return event
        }
        var tokenEvents: [TrackEvent] {
            events.compactMap { $0 as? TrackEvent }.filter { $0.event == CepEventTracking.pushTokenEvents }
        }
    }

    private let tokenKey = "com.hightouch.push.apnsToken"
    private let permissionKey = "com.hightouch.push.osNotificationPermission"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(mobileID())
    private let server = MobileTestServer()
    private let collector = Collector()
    private var analytics: Analytics!
    private var savedToken: Data?
    private var savedPermission: String?
    private let config = HightouchPushConfig(appId: mobileID(), mobileRegion: .awsUsEast1)
    private var engine: MobileSyncEngine { HightouchPush.mobile.engine! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        savedToken = UserDefaults.standard.data(forKey: tokenKey)
        savedPermission = UserDefaults.standard.string(forKey: permissionKey)
        UserDefaults.standard.removeObject(forKey: tokenKey)
        HightouchPush.testingRuntime = MobileRuntime(records: MobileRecordStore { [directory] in directory },
                                                    credentials: InMemoryInstallationStore(), client: server,
                                                    metadata: { DeviceMetadata(fields: [:]) })
        analytics = Analytics(configuration: Configuration(writeKey: mobileID()).autoAddSegmentDestination(false))
        analytics.add(plugin: collector)
        waitUntilStarted(analytics: analytics)
    }

    override func tearDownWithError() throws {
        HightouchPush.testingRuntime = nil
        analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        if let savedToken { UserDefaults.standard.set(savedToken, forKey: tokenKey) }
        else { UserDefaults.standard.removeObject(forKey: tokenKey) }
        if let savedPermission { UserDefaults.standard.set(savedPermission, forKey: permissionKey) }
        else { UserDefaults.standard.removeObject(forKey: permissionKey) }
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    @discardableResult private func answer(_ operation: MobileOperation) throws -> MobileTestServer.Call {
        let call = try server.take(operation)
        call.reply(try server.apply(call))
        engine.queue.sync {}
        return call
    }

    func testUpgradeStartsAsGuestWithoutRetiringTheLegacyRow() throws {
        let legacy = UUID().uuidString
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("device-id"))
        UserDefaults.standard.set(Data([0xde, 0xad]), forKey: tokenKey)
        analytics.identify(userId: "A")
        HightouchPush.initialize(analytics: analytics, config: config)
        XCTAssertNil(analytics.find(pluginType: DeviceToken.self)?.token)
        XCTAssertEqual(analytics.userId, "A")
        XCTAssertNil(HightouchPush.userId)
        XCTAssertFalse(server.hasPending)
        HightouchPush.register(token: Data([0xbe, 0xef]))
        let registration = try answer(.register)
        XCTAssertNotEqual(registration.credential.deviceId, legacy)
        XCTAssertEqual(registration.fields["token"] as? String, "beef")
        XCTAssertNil(registration.fields["startLinkIntent"])
        XCTAssertEqual(HightouchPush.linkState, .guest)
        HightouchPush.initialize(analytics: analytics, config: config)
        XCTAssertNil(HightouchPush.userId)
        XCTAssertFalse(server.hasPending)
        HightouchPush.wipeData()
        try answer(.wipe)
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 3)
        XCTAssertTrue(collector.tokenEvents.isEmpty)
    }

    func testPushResumeFiresOnlyAfterAnalyticsTransitionsToEnabled() {
        var states = [Bool]()
        analytics.onPushResume = { [weak self] in
            if let self { states.append(self.analytics.enabled) }
        }
        analytics.enabled = true
        analytics.enabled = false
        analytics.enabled = false
        XCTAssertTrue(states.isEmpty)
        analytics.enabled = true
        analytics.enabled = true
        XCTAssertEqual(states, [true])
    }

    func testRebindingMovesResumeCallbackToNewAnalyticsInstance() {
        let other = Analytics(configuration: Configuration(writeKey: mobileID()).autoAddSegmentDestination(false))
        defer { other.storage.hardReset(doYouKnowHowToUseThis: true) }
        waitUntilStarted(analytics: other)
        HightouchPush.initialize(analytics: analytics, config: config)
        XCTAssertNotNil(analytics.onPushResume)
        XCTAssertNil(other.onPushResume)
        HightouchPush.initialize(analytics: other, config: config)
        XCTAssertNil(analytics.onPushResume)
        XCTAssertNotNil(other.onPushResume)
    }

    private func resumeRemovalWithCollectionOff(wipe: Bool) throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.identify(userId: "A")
        HightouchPush.setJWT("test.payload.signature", forUserId: "A")
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        try answer(.link)
        XCTAssertEqual(HightouchPush.linkState, .linked(userId: "A", verified: true))

        analytics.enabled = false
        if wipe {
            HightouchPush.wipeData()
            XCTAssertEqual(HightouchPush.dataDeletionStatus, .pending)
        } else {
            HightouchPush.setDataCollectionEnabled(false)
            HightouchPush.logout()
            XCTAssertEqual(HightouchPush.linkState, .unlinking)
        }
        XCTAssertFalse(server.hasPending)
        analytics.enabled = true
        try answer(wipe ? .wipe : .logout)
        XCTAssertFalse(HightouchPush.isDataCollectionEnabled)
        XCTAssertFalse(server.hasPending)
    }

    func testEnablingAnalyticsResumesLogoutWithCollectionOff() throws {
        try resumeRemovalWithCollectionOff(wipe: false)
        XCTAssertEqual(HightouchPush.linkState, .guest)
    }

    func testEnablingAnalyticsResumesWipeWithCollectionOff() throws {
        try resumeRemovalWithCollectionOff(wipe: true)
        XCTAssertEqual(HightouchPush.dataDeletionStatus, .confirmed)
    }

    func testFailedSafetyStorageReportsUnavailableAndRetriesOnWake() throws {
        var locked = false
        HightouchPush.testingRuntime?.records = MobileRecordStore { [directory] in
            if locked { throw CocoaError(.fileWriteNoPermission) }
            return directory
        }
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.identify(userId: "A")
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        try answer(.link)

        locked = true
        HightouchPush.wipeData()
        XCTAssertEqual(HightouchPush.dataDeletionStatus, .unavailable(.credentialStorage))
        XCTAssertNil(analytics.userId)
        XCTAssertFalse(server.hasPending)
        locked = false
        engine.trigger()
        try answer(.wipe)
        XCTAssertEqual(HightouchPush.dataDeletionStatus, .confirmed)
    }

    func testNoTokenEventsAndNoSecretsOnAnalyticsOrDiagnostics() throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xde, 0xad, 0xbe, 0xef, 0x11, 0x22]))
        let registration = try answer(.register)
        let jwt = "test.payload.signature"
        HightouchPush.identify(userId: "A")
        HightouchPush.setJWT(jwt, forUserId: "A")
        try answer(.intent)
        let link = try answer(.link)
        XCTAssertEqual(link.jwt, jwt)
        XCTAssertEqual(HightouchPush.linkState, .linked(userId: "A", verified: true))
        XCTAssertNotNil(HightouchPush.inboxFence(userId: "A", token: "deadbeef1122"))
        analytics.identify(userId: "B")
        XCTAssertEqual(HightouchPush.userId, "A")
        XCTAssertNil(HightouchPush.inboxFence(userId: "B", token: "deadbeef1122"))
        HightouchPush.register(token: Data([1, 2, 3, 4, 5, 6]))
        XCTAssertNil(HightouchPush.inboxFence(userId: "A", token: "010203040506"))
        try answer(.token)
        XCTAssertNotNil(HightouchPush.inboxFence(userId: "A", token: "010203040506"))
        CepEventTracking.track(name: CepEventTracking.engagementEvents)
        let fields = HightouchPush.mobileDiagnostics
        XCTAssertEqual(fields["deviceId"], registration.credential.deviceId)
        XCTAssertNil(fields["generation"])
        let diagnostics = String(describing: fields)
        HightouchPush.logout()
        try answer(.logout)
        HightouchPush.wipeData()
        try answer(.wipe)
        XCTAssertEqual(HightouchPush.dataDeletionStatus, .confirmed)
        XCTAssertTrue(collector.tokenEvents.isEmpty)
        XCTAssertTrue(collector.events.contains { ($0 as? TrackEvent)?.event == CepEventTracking.engagementEvents })
        for secret in [jwt, registration.credential.secret, "deadbeef1122", "010203040506"] {
            XCTAssertFalse(diagnostics.contains(secret))
            XCTAssertFalse(String(describing: collector.events).contains(secret))
        }
    }

    func testOverrideCannotSilentlyFallBackToLegacy() {
        var invalid = config
        invalid.mobileBaseURLOverride = URL(string: "http://localhost:9097/v1/mobile")
        HightouchPush.initialize(analytics: analytics, config: invalid)
        HightouchPush.register(token: Data([1, 2]))
        HightouchPush.identify(userId: "A")
        HightouchPush.logout()
        HightouchPush.wipeData()
        XCTAssertEqual(HightouchPush.linkState, .unavailable(.invalidConfiguration))
        XCTAssertTrue(collector.tokenEvents.isEmpty)
    }

    func testLegacyUpgradeWithoutCachedTokenRedactsEvenWhenDeviceTokenIsInstalledLater() throws {
        // Simulate a platform where Analytics doesn't preinstall DeviceToken.
        if let plugin = analytics.find(pluginType: DeviceToken.self) { analytics.remove(plugin: plugin) }
        HightouchPush.initialize(analytics: analytics, config: .init(appId: config.appId))
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        XCTAssertEqual(analytics.find(pluginType: DeviceToken.self)?.token, "abcd")
        analytics.track(name: "after upgrade")
        let context = try XCTUnwrap(collector.events.last?.context?.dictionaryValue)
        XCTAssertNil(context[keyPath: "device.token"])
        XCTAssertEqual(context[keyPath: "htevents.device_id"] as? String, try XCTUnwrap(HightouchPush.deviceId))
    }

    func testLegacyAnalyticsKeepsItsTokenAndIDWhenAnotherInstanceEnablesMobile() throws {
        let original = HightouchPush.deviceIdStore
        HightouchPush.deviceIdStore = DeviceIdStore { [directory] in directory.appendingPathComponent("device-id") }
        defer { HightouchPush.deviceIdStore = original }
        UserDefaults.standard.set(Data([0xde, 0xad]), forKey: tokenKey)
        HightouchPush.initialize(analytics: analytics, config: .init(appId: config.appId))
        let legacyID = try XCTUnwrap(HightouchPush.deviceId)
        let other = Analytics(configuration: Configuration(writeKey: mobileID()).autoAddSegmentDestination(false))
        defer { other.storage.hardReset(doYouKnowHowToUseThis: true) }
        waitUntilStarted(analytics: other)
        HightouchPush.initialize(analytics: other, config: config)
        XCTAssertNotEqual(HightouchPush.deviceId, legacyID)
        analytics.track(name: "still legacy")
        let context = try XCTUnwrap(collector.events.last?.context?.dictionaryValue)
        XCTAssertEqual(context[keyPath: "device.token"] as? String, "dead")
        XCTAssertEqual(context[keyPath: "htevents.device_id"] as? String, legacyID)
    }

    func testEarlierMobileAnalyticsNeverStampsTheNextEnvironmentsID() throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        let originalID = try XCTUnwrap(HightouchPush.deviceId)
        let other = Analytics(configuration: Configuration(writeKey: mobileID()).autoAddSegmentDestination(false))
        defer { other.storage.hardReset(doYouKnowHowToUseThis: true) }
        waitUntilStarted(analytics: other)
        HightouchPush.initialize(analytics: other, config: .init(appId: config.appId, mobileRegion: .awsUsEast2))
        try answer(.wipe)
        XCTAssertNotEqual(try XCTUnwrap(HightouchPush.deviceId), originalID)
        analytics.track(name: "previous environment")
        let context = try XCTUnwrap(collector.events.last?.context?.dictionaryValue)
        XCTAssertNil(context[keyPath: "htevents.device_id"])
        XCTAssertNil(context[keyPath: "device.token"])
    }

    func testReturningToLegacyKeepsRedactingUntilDecommissionCompletes() throws {
        let original = HightouchPush.deviceIdStore
        HightouchPush.deviceIdStore = DeviceIdStore { [directory] in directory.appendingPathComponent("device-id") }
        defer { HightouchPush.deviceIdStore = original }
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        HightouchPush.initialize(analytics: analytics, config: .init(appId: config.appId))
        analytics.track(name: "pending decommission")
        let pending = try XCTUnwrap(collector.events.last?.context?.dictionaryValue)
        XCTAssertNil(pending[keyPath: "htevents.device_id"])
        XCTAssertNil(pending[keyPath: "device.token"])
        try answer(.wipe)
        analytics.track(name: "back to legacy")
        let legacy = try XCTUnwrap(collector.events.last?.context?.dictionaryValue)
        XCTAssertEqual(legacy[keyPath: "htevents.device_id"] as? String, try XCTUnwrap(HightouchPush.deviceId))
        XCTAssertEqual(legacy[keyPath: "device.token"] as? String, "abcd")
    }

    func testLogoutBeforeFirstUnlockResetsAnalyticsOnceAndUnlinksOnUnlock() throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.identify(userId: "A")
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        try answer(.link)

        var runtime = engine.runtime
        var locked = true
        runtime.records = MobileRecordStore { [directory] in
            if locked { throw CocoaError(.fileReadNoPermission) }
            return directory
        }
        HightouchPush.testingRuntime = runtime
        HightouchPush.initialize(analytics: analytics, config: config)
        XCTAssertEqual(HightouchPush.linkState, .unavailable(.credentialStorage))
        XCTAssertEqual(analytics.userId, "A")
        let signedInID = analytics.anonymousId
        HightouchPush.logout()
        let signedOutID = analytics.anonymousId
        XCTAssertNil(analytics.userId)
        XCTAssertNotEqual(signedOutID, signedInID)
        HightouchPush.logout()
        XCTAssertEqual(analytics.anonymousId, signedOutID)

        locked = false
        #if os(iOS) || targetEnvironment(macCatalyst)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #else
        engine.trigger()
        #endif
        try answer(.logout)
        XCTAssertEqual(HightouchPush.linkState, .guest)
        XCTAssertNil(HightouchPush.userId)
    }

    private struct PermissionReader: NotificationPermissionReading {
        let permission: OsNotificationPermission
        func read(completion: @escaping @Sendable (OsNotificationPermission?) -> Void) {
            completion(permission)
        }
    }

    func testPermissionRefreshUpdatesMobileMetadataWithoutLegacyUploadOrDuplicate() throws {
        let reader = HightouchPush.notificationPermissionReader
        defer { HightouchPush.notificationPermissionReader = reader }
        HightouchPush.notificationPermissionReader = PermissionReader(permission: .denied)
        HightouchPush.testingRuntime?.metadata = DeviceMetadata.current
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        let registration = try answer(.register)
        XCTAssertEqual((registration.fields["metadata"] as? [String: String])?["osNotificationPermission"], "denied")

        HightouchPush.notificationPermissionReader = PermissionReader(permission: .authorized)
        HightouchPush.refreshNotificationPermission()
        let update = try answer(.token)
        XCTAssertEqual(update.fields["token"] as? String, "abcd")
        XCTAssertEqual((update.fields["metadata"] as? [String: String])?["osNotificationPermission"], "authorized")
        HightouchPush.refreshNotificationPermission()
        XCTAssertFalse(server.hasPending)
        XCTAssertTrue(collector.tokenEvents.isEmpty)
    }
}

@available(iOS 13, macOS 10.15, tvOS 13, watchOS 6, *)
extension MobileFacade_Tests {
    private struct Traits: Codable { let plan: String }

    func testLegacyAsyncAPIsAreUnavailableWithoutChangingIdentity() async {
        HightouchPush.initialize(analytics: analytics, config: .init(appId: config.appId))
        let topic = mobileID()
        let traits: [String: Any] = ["plan": "basic"]
        let identities = [
            await HightouchPush.identify(userId: "A", jwt: "a.b.c"),
            await HightouchPush.identify(userId: "B", traits: traits, jwt: nil),
            await HightouchPush.identify(userId: "C", traits: Traits(plan: "pro"), jwt: "a.b.c")
        ]
        XCTAssertEqual(identities, Array(repeating: .unavailable(.mobileAPINotConfigured), count: 3))
        XCTAssertNil(HightouchPush.userId)
        XCTAssertNil(analytics.userId)
        XCTAssertFalse(collector.events.contains { $0 is IdentifyEvent })

        let subscriptions = [
            await HightouchPush.getSubscription(profileId: "A", topicId: topic),
            await HightouchPush.prepareSubscriptionUpdate(profileId: "A", topicId: topic),
            await HightouchPush.updateSubscription(.init(profileId: "A", topicId: topic, externalVersion: "v1"),
                                                   status: .subscribed),
            await HightouchPush.getGuestSubscription(topicId: topic),
            await HightouchPush.updateGuestSubscription(.init("v1", for: ConsentBinding(
                epoch: UUID(), environmentKey: "test", sessionId: nil, deviceId: mobileID(),
                subject: .guest(linkVersion: 0), topicId: topic
            ), now: Date()), status: .unsubscribed)
        ]
        XCTAssertEqual(subscriptions, Array(repeating: .unavailable(.mobileAPINotConfigured), count: 5))
    }

    @MainActor
    func testMobileAsyncIdentifyOverloadsForwardTraitsJWTAndLinkResult() async throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        let pending = await HightouchPush.identify(userId: "A", jwt: nil)
        XCTAssertEqual(pending, .registrationRequired)
        let traits: [String: Any] = ["plan": "basic"]
        let updated = await HightouchPush.identify(userId: "A", traits: traits, jwt: "first.b.c")
        XCTAssertEqual(updated, .registrationRequired)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        let registration = try answer(.register)
        XCTAssertEqual(registration.fields["startLinkIntent"] as? Bool, true)
        let firstLink = try answer(.link)
        XCTAssertEqual(firstLink.fields["intentRequestId"] as? String, registration.key)
        XCTAssertEqual(firstLink.fields["expectedLinkVersion"] as? Int, 0)
        XCTAssertEqual(firstLink.jwt, "first.b.c")

        let anonymousID = analytics.anonymousId
        async let switched = HightouchPush.identify(userId: "B", traits: Traits(plan: "pro"), jwt: "next.b.c")
        try answer(.intent)
        let link = try answer(.link)
        XCTAssertEqual(link.jwt, "next.b.c")
        XCTAssertEqual(link.fields["userId"] as? String, "B")
        let result = await switched
        XCTAssertEqual(result, .linked(verified: true))
        XCTAssertEqual(HightouchPush.userId, "B")
        XCTAssertNotEqual(analytics.anonymousId, anonymousID)
        let events = collector.events.compactMap { $0 as? IdentifyEvent }
        XCTAssertEqual(events.compactMap(\.userId), ["A", "A", "B"])
        XCTAssertEqual(events.compactMap { $0.traits?.dictionaryValue?["plan"] as? String }, ["basic", "pro"])
    }

    @MainActor
    func testAsyncIdentifyWithNewJWTReusesExistingVerifiedLink() async throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        let pending = await HightouchPush.identify(userId: "A", jwt: "first.b.c")
        XCTAssertEqual(pending, .registrationRequired)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        XCTAssertEqual(try answer(.link).jwt, "first.b.c")
        XCTAssertEqual(HightouchPush.linkState, .linked(userId: "A", verified: true))

        let result = await HightouchPush.identify(userId: "A", jwt: "replacement.b.c")
        XCTAssertEqual(result, .reusedLink)
        XCTAssertEqual(HightouchPush.linkState, .linked(userId: "A", verified: true))
        XCTAssertFalse(server.hasPending)
    }

    @MainActor
    func testAsyncIdentifyUpgradesUnverifiedLinkWithoutResettingAnalytics() async throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.identify(userId: "A")
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        try answer(.link)
        XCTAssertEqual(HightouchPush.linkState, .linked(userId: "A", verified: false))
        let anonymousId = analytics.anonymousId
        async let upgrade = HightouchPush.identify(userId: "A", jwt: "replacement.b.c")
        try answer(.intent)
        XCTAssertEqual(try answer(.link).jwt, "replacement.b.c")
        let result = await upgrade
        XCTAssertEqual(result, .linked(verified: true))
        XCTAssertEqual(HightouchPush.linkState, .linked(userId: "A", verified: true))
        XCTAssertEqual(analytics.anonymousId, anonymousId)
        XCTAssertFalse(server.hasPending)
    }

    func testMobileIdentifyRechecksLockedStorageBeforeChangingAnalytics() async {
        var locked = true
        HightouchPush.testingRuntime?.records = MobileRecordStore { [directory] in
            if locked { throw CocoaError(.fileReadNoPermission) }
            return directory
        }
        HightouchPush.initialize(analytics: analytics, config: config)
        let unavailable = await HightouchPush.identify(userId: "A", jwt: "a.b.c")
        XCTAssertEqual(unavailable, .unavailable(.credentialStorage))
        XCTAssertNil(analytics.userId)
        locked = false
        let accepted = await HightouchPush.identify(userId: "B", jwt: "b.c.d")
        XCTAssertEqual(accepted, .registrationRequired)
        XCTAssertEqual(HightouchPush.userId, "B")
        XCTAssertEqual(analytics.userId, "B")
        XCTAssertEqual(collector.events.compactMap { ($0 as? IdentifyEvent)?.userId }, ["B"])
    }

    @MainActor
    func testMobileAsyncProfileConsentForwardsProfileJWTAndPreparedVersion() async throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        let topic = mobileID()
        async let read = HightouchPush.getSubscription(profileId: "A", topicId: topic, jwt: "a.b.c")
        let full = try server.take(.profileRead)
        XCTAssertEqual(full.fields as? [String: String], ["profileId": "A", "topicId": topic])
        XCTAssertEqual(full.jwt, "a.b.c")
        full.reply(.preference("read", status: .unsubscribed, source: .explicit))
        guard case .loaded(let displayed) = await read else { return XCTFail("Expected a profile preference") }
        XCTAssertEqual(displayed.status, .unsubscribed)

        let wrongScope = await HightouchPush.updateGuestSubscription(displayed.choice, status: .subscribed)
        XCTAssertEqual(wrongScope, .needsVersion(.mismatched))
        async let prepare = HightouchPush.prepareSubscriptionUpdate(profileId: "A", topicId: topic, jwt: "d.e.f")
        let intent = try server.take(.profileRead)
        XCTAssertEqual(intent.fields["intentOnly"] as? Bool, true)
        XCTAssertEqual(intent.jwt, "d.e.f")
        intent.reply(.success(.init(outcome: .accepted, warning: nil, payload: .prepared("prepared"))))
        guard case .prepared(let choice) = await prepare else { return XCTFail("Expected a prepared choice") }

        async let update = HightouchPush.updateSubscription(choice, status: .subscribed, jwt: "g.h.i")
        let write = try server.take(.profileWrite)
        XCTAssertEqual(write.jwt, "g.h.i")
        XCTAssertEqual(write.fields as? [String: String], ["profileId": "A", "topicId": topic,
                       "expectedConsentVersion": "prepared", "consentStatus": "subscribed"])
        write.reply(.preference("saved", status: .subscribed, source: .explicit, applied: true))
        guard case .saved(let saved) = await update else { return XCTFail("Expected a saved profile preference") }
        XCTAssertEqual(saved.status, .subscribed)
    }

    @MainActor
    func testMobileAsyncGuestConsentForwardsDisplayedVersionAndLink() async throws {
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.register(token: Data([0xab, 0xcd]))
        try answer(.register)
        let topic = mobileID()
        async let read = HightouchPush.getGuestSubscription(topicId: topic)
        let initial = try server.take(.guestRead)
        XCTAssertNil(initial.jwt)
        XCTAssertEqual(initial.fields["deviceId"] as? String, HightouchPush.deviceId)
        XCTAssertEqual(initial.fields["topicId"] as? String, topic)
        initial.reply(.preference("displayed", status: .unsubscribed, source: .explicit))
        guard case .loaded(let displayed) = await read else { return XCTFail("Expected a guest preference") }
        XCTAssertEqual(displayed.status, .unsubscribed)

        let wrongScope = await HightouchPush.updateSubscription(displayed.choice, status: .subscribed)
        XCTAssertEqual(wrongScope, .needsVersion(.mismatched))
        async let update = HightouchPush.updateGuestSubscription(displayed.choice, status: .subscribed)
        let write = try server.take(.guestWrite)
        XCTAssertNil(write.jwt)
        XCTAssertEqual(write.fields["expectedLinkVersion"] as? Int, 0)
        XCTAssertEqual(write.fields["expectedConsentVersion"] as? String, "displayed")
        XCTAssertEqual(write.fields["consentStatus"] as? String, "subscribed")
        write.reply(.preference("saved", status: .subscribed, source: .explicit, applied: true))
        guard case .saved(let saved) = await update else { return XCTFail("Expected a saved guest preference") }
        XCTAssertEqual(saved.status, .subscribed)
    }
}
