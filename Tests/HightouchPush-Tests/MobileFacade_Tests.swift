import XCTest
@testable import Hightouch
@_spi(HightouchInternal) @testable import HightouchPush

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
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(mobileID())
    private let server = MobileTestServer()
    private let collector = Collector()
    private var analytics: Analytics!
    private var savedToken: Data?
    private let config = HightouchPushConfig(appId: mobileID(), mobileRegion: .awsUsEast1)
    private var engine: MobileSyncEngine { HightouchPush.mobile.engine! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        savedToken = UserDefaults.standard.data(forKey: tokenKey)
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
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    @discardableResult private func answer(_ operation: MobileOperation) throws -> MobileTestServer.Call {
        let call = try server.take(operation)
        call.reply(try server.apply(call))
        engine.queue.sync {}
        return call
    }

    func testUpgradeSeedsOnceAndCleansOnlyTheOriginalLegacyRow() throws {
        let legacy = UUID().uuidString
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("device-id"))
        UserDefaults.standard.set(Data([0xde, 0xad]), forKey: tokenKey)
        analytics.identify(userId: "A")
        HightouchPush.initialize(analytics: analytics, config: config)
        XCTAssertEqual(HightouchPush.userId, "A")
        XCTAssertNotEqual(HightouchPush.deviceId, legacy)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        HightouchPush.register(token: Data([0xbe, 0xef]))
        let registration = try answer(.register)
        XCTAssertEqual(registration.fields["startPaused"] as? Bool, true)
        try answer(.intent)
        try answer(.link)
        HightouchPush.initialize(analytics: analytics, config: config)
        HightouchPush.logout()
        try answer(.logout)
        HightouchPush.wipeData()
        try answer(.wipe)
        let drained = expectation(description: "cleanup delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 3)
        XCTAssertEqual(collector.tokenEvents.count, 1)
        let properties = try XCTUnwrap(collector.tokenEvents.first?.properties?.dictionaryValue)
        XCTAssertEqual(properties["device_id"] as? String, legacy)
        XCTAssertEqual(properties["token"] as? String, "dead")
        XCTAssertEqual(properties["provider_event_type"] as? String, "deleted")
        analytics.identify(userId: "restored")
        HightouchPush.initialize(analytics: analytics, config: config)
        XCTAssertNil(HightouchPush.userId)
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
        let diagnostics = String(describing: HightouchPush.mobileDiagnostics)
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
}
