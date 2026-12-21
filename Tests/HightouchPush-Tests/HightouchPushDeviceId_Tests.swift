import XCTest
@testable import Hightouch
@testable import HightouchPush

final class HightouchPushDeviceId_Tests: XCTestCase {

    // MARK: - Storage

    private func temporaryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("device-id")
    }

    private func makeStore(at url: URL) throws -> DeviceIdStore {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return DeviceIdStore(fileURL: { url })
    }

    func testDeviceIdIsTheSameAfterARestart() throws {
        let url = temporaryFileURL()

        let first = try makeStore(at: url).getOrCreate()
        let afterRestart = try makeStore(at: url).getOrCreate()

        XCTAssertNotNil(first)
        XCTAssertEqual(first, afterRestart)
    }

    func testANewDeviceIdIsMintedOnceTheStoredOneIsGone() throws {
        let url = temporaryFileURL()
        let first = try makeStore(at: url).getOrCreate()

        try FileManager.default.removeItem(at: url)
        let afterUninstall = try makeStore(at: url).getOrCreate()

        XCTAssertNotNil(afterUninstall)
        XCTAssertNotEqual(first, afterUninstall)
    }

    func testNoDeviceIdIsMintedWhileTheStoredOneCannotBeRead() throws {
        let url = temporaryFileURL()
        let stored = try makeStore(at: url).getOrCreate()
        let readableCopy = url.appendingPathExtension("copy")
        try FileManager.default.moveItem(at: url, to: readableCopy)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let store = try makeStore(at: url)

        XCTAssertNil(store.getOrCreate())

        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: readableCopy, to: url)
        XCTAssertEqual(store.getOrCreate(), stored)
    }

    func testNoDeviceIdIsMintedWhenStorageReturnsPermissionError() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let stored = try makeStore(at: url).getOrCreate()

        final class Flag: @unchecked Sendable {
            var locked = true
        }
        let flag = Flag()
        let store = DeviceIdStore(fileURL: {
            if flag.locked {
                throw CocoaError(.fileReadNoPermission)
            }
            return url
        })

        XCTAssertNil(store.getOrCreate())

        flag.locked = false
        XCTAssertEqual(store.getOrCreate(), stored)
    }

    func testStoredDeviceIdTrimsSurroundingWhitespace() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let expected = UUID().uuidString
        try "  \(expected)\n".write(to: url, atomically: true, encoding: .utf8)

        let store = DeviceIdStore(fileURL: { url })
        XCTAssertEqual(store.getOrCreate(), expected)
    }

    #if !os(Linux)
    func testDeviceIdFileIsExcludedFromBackup() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try makeStore(at: url).getOrCreate()
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }
    #endif

    func testDeviceIdStaysStableForTheProcessWhenItCannotBeStored() {
        struct NoDirectory: Error {}
        let store = DeviceIdStore(fileURL: { throw NoDirectory() })

        XCTAssertNotNil(store.getOrCreate())
        XCTAssertEqual(store.getOrCreate(), store.getOrCreate())
    }

    func testDefaultFileIsInTheHightouchDirectory() throws {
        let url = try DeviceIdStore.defaultFileURL()

        XCTAssertEqual(Array(url.pathComponents.suffix(2)), ["Hightouch", "device-id"])
    }

    // MARK: - Events

    func testDeviceIdIsSentOnTokenEventsAndSurvivesLogoutAndUserSwitch() throws {
        let apnsKey = "com.hightouch.push.apnsToken"
        let lastUploadKey = "com.hightouch.push.lastTokenUploadAt"
        let url = temporaryFileURL()
        UserDefaults.standard.removeObject(forKey: apnsKey)
        UserDefaults.standard.removeObject(forKey: lastUploadKey)
        HightouchPush.deviceIdStore = try makeStore(at: url)
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "\(name)-device-id-\(UUID().uuidString)"),
            config: HightouchPushConfig(appId: "device-id-app")
        )
        let output = OutputReaderPlugin()
        HightouchPush.analytics.add(plugin: output)
        waitUntilStarted(analytics: HightouchPush.analytics)
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            HightouchPush.analytics.storage.hardReset(doYouKnowHowToUseThis: true)
            UserDefaults.standard.removeObject(forKey: apnsKey)
            UserDefaults.standard.removeObject(forKey: lastUploadKey)
        }

        HightouchPush.register(token: Data([0x01, 0x02, 0x03, 0x04]))
        HightouchPush.identify(userId: "user-1")
        HightouchPush.logout()
        HightouchPush.identify(userId: "user-2")
        HightouchPush.identify(userId: "user-3")
        HightouchPush.register(token: Data([0x05, 0x06, 0x07, 0x08]))

        let expectedDeviceId = try XCTUnwrap(HightouchPush.deviceId)
        let deviceIds = output.events
            .compactMap { $0 as? TrackEvent }
            .filter { $0.event == "CEP Push Token Events" }
            .map { $0.properties?.dictionaryValue?["device_id"] as? String }
        XCTAssertEqual(deviceIds.count, 4)
        XCTAssertTrue(deviceIds.allSatisfy { $0 == expectedDeviceId })
    }

    func testDeviceIdIsIncludedInBasePropertiesForPushAndInAppChannels() throws {
        let url = temporaryFileURL()
        HightouchPush.deviceIdStore = try makeStore(at: url)
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }

        let expectedDeviceId = try XCTUnwrap(HightouchPush.deviceId)
        XCTAssertEqual(CepEventTracking.baseProperties(channel: .push)["device_id"] as? String, expectedDeviceId)
        XCTAssertEqual(CepEventTracking.baseProperties(channel: .inApp)["device_id"] as? String, expectedDeviceId)
    }

    func testBasePropertiesOmitsDeviceIdWhenStoredIdCannotBeRead() {
        HightouchPush.deviceIdStore = DeviceIdStore(fileURL: { throw CocoaError(.fileReadNoPermission) })
        defer { HightouchPush.deviceIdStore = .shared }

        let properties = CepEventTracking.baseProperties(channel: .push)
        XCTAssertFalse(properties.keys.contains("device_id"))
    }

    // MARK: - Analytics Event Enrichment (context.htevents.device_id)

    private final class AllEventsReaderPlugin: Plugin {
        let type: PluginType = .after
        weak var analytics: Analytics?
        var events = [RawEvent]()

        func execute<T: RawEvent>(event: T?) -> T? {
            if let event {
                events.append(event)
            }
            return event
        }
    }

    private func contextDeviceId(of event: RawEvent?) -> String? {
        event?.context?.dictionaryValue?[keyPath: "htevents.device_id"] as? String
    }

    func testDeviceIdIsStampedOnAllAnalyticsEventTypes() throws {
        let url = temporaryFileURL()
        HightouchPush.deviceIdStore = try makeStore(at: url)
        let analytics = Analytics(configuration: Configuration(writeKey: "\(name)-\(UUID().uuidString)"))
        HightouchPush.initialize(
            analytics: analytics,
            config: HightouchPushConfig(appId: "all-types-app")
        )
        let reader = AllEventsReaderPlugin()
        analytics.add(plugin: reader)
        waitUntilStarted(analytics: analytics)
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        }

        let expectedDeviceId = try XCTUnwrap(HightouchPush.deviceId)

        analytics.track(name: "Item Viewed", properties: ["sku": "abc"])
        analytics.screen(title: "Home", category: "Tab")
        analytics.identify(userId: "user-1", traits: ["plan": "pro"])
        analytics.group(groupId: "group-1", traits: ["name": "Acme"])
        analytics.alias(newId: "user-1-alias")

        XCTAssertEqual(reader.events.count, 5)
        XCTAssertTrue(reader.events[0] is TrackEvent)
        XCTAssertTrue(reader.events[1] is ScreenEvent)
        XCTAssertTrue(reader.events[2] is IdentifyEvent)
        XCTAssertTrue(reader.events[3] is GroupEvent)
        XCTAssertTrue(reader.events[4] is AliasEvent)

        for event in reader.events {
            XCTAssertEqual(contextDeviceId(of: event), expectedDeviceId)
            // context.device.id must remain untouched (distinct from htevents.device_id)
            XCTAssertNotEqual(
                event.context?.dictionaryValue?[keyPath: "device.id"] as? String,
                expectedDeviceId
            )
        }

        // Verify wire JSON structure at context.htevents.device_id.
        let encoded = try JSONEncoder().encode(try XCTUnwrap(reader.events.first as? TrackEvent))
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let wireContext = try XCTUnwrap(wire["context"] as? [String: Any])
        let wireHtevents = try XCTUnwrap(wireContext["htevents"] as? [String: Any])
        XCTAssertEqual(wireHtevents["device_id"] as? String, expectedDeviceId)
    }

    func testDeviceIdStampedBeforeLoginDuringSessionAndAfterLogout() throws {
        let apnsKey = "com.hightouch.push.apnsToken"
        let lastUploadKey = "com.hightouch.push.lastTokenUploadAt"
        let url = temporaryFileURL()
        UserDefaults.standard.removeObject(forKey: apnsKey)
        UserDefaults.standard.removeObject(forKey: lastUploadKey)
        HightouchPush.deviceIdStore = try makeStore(at: url)
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "\(name)-\(UUID().uuidString)"),
            config: HightouchPushConfig(appId: "lifecycle-app")
        )
        let reader = AllEventsReaderPlugin()
        HightouchPush.analytics.add(plugin: reader)
        waitUntilStarted(analytics: HightouchPush.analytics)
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            HightouchPush.analytics.storage.hardReset(doYouKnowHowToUseThis: true)
            UserDefaults.standard.removeObject(forKey: apnsKey)
            UserDefaults.standard.removeObject(forKey: lastUploadKey)
        }

        let expectedDeviceId = try XCTUnwrap(HightouchPush.deviceId)

        // Before login (anonymous / guest)
        HightouchPush.analytics.track(name: "Guest Browse")
        HightouchPush.analytics.screen(title: "Catalog")

        // Login
        HightouchPush.register(token: Data([0xaa, 0xbb, 0xcc, 0xdd]))
        HightouchPush.identify(userId: "user-1")
        HightouchPush.analytics.track(name: "Logged In Action")

        // Logout (does not re-register anonymously; resets anonymousId but keeps device_id)
        let anonymousIdBeforeLogout = HightouchPush.anonymousId
        HightouchPush.logout()
        XCTAssertNotEqual(HightouchPush.anonymousId, anonymousIdBeforeLogout)

        // After logout (guest again)
        HightouchPush.analytics.track(name: "Post Logout Browse")
        HightouchPush.analytics.screen(title: "Login")

        let guestBrowse = try XCTUnwrap(reader.events.compactMap { $0 as? TrackEvent }.first { $0.event == "Guest Browse" })
        let catalogScreen = try XCTUnwrap(reader.events.compactMap { $0 as? ScreenEvent }.first { $0.name == "Catalog" })
        let identifyEvent = try XCTUnwrap(reader.events.compactMap { $0 as? IdentifyEvent }.first)
        let loggedInAction = try XCTUnwrap(reader.events.compactMap { $0 as? TrackEvent }.first { $0.event == "Logged In Action" })
        let postLogoutBrowse = try XCTUnwrap(reader.events.compactMap { $0 as? TrackEvent }.first { $0.event == "Post Logout Browse" })
        let loginScreen = try XCTUnwrap(reader.events.compactMap { $0 as? ScreenEvent }.first { $0.name == "Login" })

        XCTAssertNil(guestBrowse.userId)
        XCTAssertNil(postLogoutBrowse.userId)
        for event: RawEvent in [guestBrowse, catalogScreen, identifyEvent, loggedInAction, postLogoutBrowse, loginScreen] {
            XCTAssertEqual(contextDeviceId(of: event), expectedDeviceId)
        }

        // CEP token events still carry properties.device_id AND context.htevents.device_id,
        // and logout emits only `disabled` (no anonymous re-registration).
        let tokenEvents = reader.events
            .compactMap { $0 as? TrackEvent }
            .filter { $0.event == CepEventTracking.pushTokenEvents }
        XCTAssertEqual(
            tokenEvents.map { $0.properties?.dictionaryValue?["provider_event_type"] as? String },
            [CepEventTracking.tokenRegistered, CepEventTracking.tokenDisabled]
        )
        for tokenEvent in tokenEvents {
            XCTAssertEqual(tokenEvent.properties?.dictionaryValue?["device_id"] as? String, expectedDeviceId)
            XCTAssertEqual(contextDeviceId(of: tokenEvent), expectedDeviceId)
        }
    }

    func testAnalyticsWithoutHightouchPushDoesNotStampDeviceId() {
        let analytics = Analytics(configuration: Configuration(writeKey: "\(name)-\(UUID().uuidString)"))
        let reader = AllEventsReaderPlugin()
        analytics.add(plugin: reader)
        waitUntilStarted(analytics: analytics)
        defer {
            analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        }

        analytics.track(name: "Plain Event")
        analytics.screen(title: "Plain Screen")
        analytics.identify(userId: "plain-user")

        XCTAssertEqual(reader.events.count, 3)
        for event in reader.events {
            XCTAssertNil(event.context?.dictionaryValue?["htevents"])
        }
    }

    func testDeviceIdPluginOmitsContextFieldWhenStoredIdCannotBeReadAndRecoversAfterUnlock() throws {
        let url = temporaryFileURL()
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        let stored = try XCTUnwrap(try makeStore(at: url).getOrCreate())

        final class LockState: @unchecked Sendable {
            var locked = true
        }
        let lockState = LockState()
        HightouchPush.deviceIdStore = DeviceIdStore(fileURL: {
            if lockState.locked {
                throw CocoaError(.fileReadNoPermission)
            }
            return url
        })

        let analytics = Analytics(configuration: Configuration(writeKey: "\(name)-\(UUID().uuidString)"))
        HightouchPush.initialize(
            analytics: analytics,
            config: HightouchPushConfig(appId: "locked-app")
        )
        let reader = AllEventsReaderPlugin()
        analytics.add(plugin: reader)
        waitUntilStarted(analytics: analytics)
        defer { analytics.storage.hardReset(doYouKnowHowToUseThis: true) }

        analytics.track(name: "Before Unlock")
        let beforeUnlock = try XCTUnwrap(reader.events.last)
        XCTAssertNil(beforeUnlock.context?.dictionaryValue?["htevents"])

        lockState.locked = false
        analytics.track(name: "After Unlock")
        let afterUnlock = try XCTUnwrap(reader.events.last)
        XCTAssertEqual(contextDeviceId(of: afterUnlock), stored)
    }

    func testDeviceIdPluginPreservesExistingHteventsContextFields() throws {
        let url = temporaryFileURL()
        HightouchPush.deviceIdStore = try makeStore(at: url)
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }

        let expectedDeviceId = try XCTUnwrap(HightouchPush.deviceId)
        let plugin = DeviceIdPlugin()

        var event = TrackEvent(event: "Schema Event", properties: nil)
        event.context = try JSON([
            "device": ["id": "vendor-device-id"],
            "htevents": ["schemaVersion": "v2"],
        ])

        let enriched = try XCTUnwrap(plugin.execute(event: event))
        XCTAssertEqual(enriched.context?.dictionaryValue?[keyPath: "htevents.schemaVersion"] as? String, "v2")
        XCTAssertEqual(enriched.context?.dictionaryValue?[keyPath: "htevents.device_id"] as? String, expectedDeviceId)
        XCTAssertEqual(enriched.context?.dictionaryValue?[keyPath: "device.id"] as? String, "vendor-device-id")
    }

    func testRepeatedInitializeDoesNotRegisterDuplicateDeviceIdPlugins() throws {
        let url = temporaryFileURL()
        HightouchPush.deviceIdStore = try makeStore(at: url)
        let analytics = Analytics(configuration: Configuration(writeKey: "\(name)-\(UUID().uuidString)"))
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        }

        HightouchPush.initialize(analytics: analytics, config: HightouchPushConfig(appId: "app-1"))
        HightouchPush.initialize(analytics: analytics, config: HightouchPushConfig(appId: "app-1"))

        var deviceIdPluginCount = 0
        analytics.apply { plugin in
            if plugin is DeviceIdPlugin {
                deviceIdPluginCount += 1
            }
        }
        XCTAssertEqual(deviceIdPluginCount, 1)
    }

    func testWipeDataDeletedEventCarriesContextDeviceId() throws {
        let apnsKey = "com.hightouch.push.apnsToken"
        let lastUploadKey = "com.hightouch.push.lastTokenUploadAt"
        let url = temporaryFileURL()
        UserDefaults.standard.removeObject(forKey: apnsKey)
        UserDefaults.standard.removeObject(forKey: lastUploadKey)
        HightouchPush.deviceIdStore = try makeStore(at: url)
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "\(name)-\(UUID().uuidString)"),
            config: HightouchPushConfig(appId: "wipe-device-id-app")
        )
        let reader = AllEventsReaderPlugin()
        HightouchPush.analytics.add(plugin: reader)
        waitUntilStarted(analytics: HightouchPush.analytics)
        defer {
            HightouchPush.deviceIdStore = .shared
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            HightouchPush.analytics.storage.hardReset(doYouKnowHowToUseThis: true)
            UserDefaults.standard.removeObject(forKey: apnsKey)
            UserDefaults.standard.removeObject(forKey: lastUploadKey)
        }

        let expectedDeviceId = try XCTUnwrap(HightouchPush.deviceId)
        HightouchPush.register(token: Data([0x11, 0x22, 0x33, 0x44]))
        HightouchPush.identify(userId: "wipe-user")

        HightouchPush.wipeData()

        let deletedEvents = reader.events
            .compactMap { $0 as? TrackEvent }
            .filter {
                $0.event == CepEventTracking.pushTokenEvents
                    && ($0.properties?.dictionaryValue?["provider_event_type"] as? String) == CepEventTracking.tokenDeleted
            }
        XCTAssertEqual(deletedEvents.count, 1)
        let deleted = try XCTUnwrap(deletedEvents.first)
        XCTAssertEqual(contextDeviceId(of: deleted), expectedDeviceId)
        XCTAssertEqual(deleted.properties?.dictionaryValue?["device_id"] as? String, expectedDeviceId)
    }
}
