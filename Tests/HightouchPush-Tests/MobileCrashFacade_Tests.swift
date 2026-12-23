import Foundation
import XCTest
@_spi(HightouchInternal) @testable import Hightouch
@_spi(HightouchInternal) @testable import HightouchPush

final class MobileCrashFacade_Tests: XCTestCase {
    private final class Collector: Plugin {
        let type = PluginType.after
        weak var analytics: Analytics?
        var events = [TrackEvent]()
        var output = [String]()

        func execute<T: RawEvent>(event: T?) -> T? {
            guard let event else { return nil }
            if let track = event as? TrackEvent { events.append(track) }
            do {
                output.append(String(decoding: try JSONEncoder().encode(event), as: UTF8.self))
            } catch {
                XCTFail("Could not inspect analytics event")
            }
            return event
        }
    }

    private func drainCallbacks() {
        let drained = expectation(description: "main queue callbacks delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 3)
    }

    private func analytics(_ collector: Collector) -> Analytics {
        let config = Configuration(writeKey: mobileID()).autoAddSegmentDestination(false)
            .errorHandler { collector.output.append($0.localizedDescription) }
        let analytics = Analytics(configuration: config)
        analytics.add(plugin: collector)
        waitUntilStarted(analytics: analytics)
        return analytics
    }

    private func register(_ token: Data, in f: RecoveryFixture) throws {
        let launch = f.engine.runtime.launch
        let hash = mobileHash(Data(HightouchPush.hexEncode(token).utf8))
        func receiveCallback() throws {
            HightouchPush.register(token: token)
            try f.recover()
            try f.settle([.register, .state])
        }
        try receiveCallback()
        if launch != f.engine.runtime.launch, f.record?.acknowledged?.hash != hash {
            try receiveCallback()
        }
        XCTAssertEqual(f.record?.acknowledged?.hash, hash, f.trace)
    }

    func testUpgradeRemainsGuestAcrossRestartsDespiteExistingAnalyticsIdentityAndToken() throws {
        let legacyID = UUID().uuidString
        try sweepFacadeCrashes(prepare: { f, analytics in
            try Data(legacyID.utf8).write(to: f.directory.appendingPathComponent("device-id"))
            UserDefaults.standard.set(Data([0xaa, 0xaa]), forKey: "com.hightouch.push.apnsToken")
            analytics.identify(userId: "A")
        }) { f, analytics, collector in
            XCTAssertEqual(analytics.userId, "A", f.trace)
            XCTAssertNil(HightouchPush.userId, f.trace)
            XCTAssertNil(f.record?.session, f.trace)
            XCTAssertFalse(f.inFlight, f.trace)
            try register(Data([0xbb, 0xbb]), in: f)
            let registration = try XCTUnwrap(f.server.history.first { $0.op == .register }, f.trace)
            let id = registration.credential.deviceId
            XCTAssertNotEqual(id, legacyID, f.trace)
            XCTAssertNil(registration.fields["startLinkIntent"], f.trace)
            XCTAssertEqual(registration.fields["token"] as? String, "bbbb", f.trace)

            try f.restartFacade?(f)
            try f.recover()
            drainCallbacks()
            XCTAssertEqual(analytics.userId, "A", f.trace)
            XCTAssertNil(HightouchPush.userId, f.trace)
            XCTAssertEqual(HightouchPush.linkState, .guest, f.trace)
            XCTAssertEqual(try f.records.load()?.guestVersion, 0, f.trace)
            XCTAssertNil(f.server.devices[id]?.user, f.trace)
            XCTAssertEqual(f.operations.filter { $0 != .state }, [.register], f.trace)
            XCTAssertFalse(collector.events.contains { $0.event == CepEventTracking.pushTokenEvents }, f.trace)
        }
    }

    func testInboxFenceRequiresBothConfirmedLinkAndRotatedToken() throws {
        try sweepCrashes { f, begin in
            let id = try f.register()
            f.engine.identify("A")
            try f.answer(.intent)
            let link = try f.server.take(.link)
            let response = try f.server.apply(link)
            begin()
            f.inputs.cached = "bbbb"
            let launch = f.engine.runtime.launch
            f.engine.observe("bbbb", fromOS: true)
            try f.recover()
            try f.deliver(link, response)
            XCTAssertEqual(f.server.devices[id]?.token, "aaaa", f.trace)
            XCTAssertNil(f.record?.inboxFence(userId: "A", token: "bbbb"), f.trace)
            XCTAssertNil(f.record?.inboxFence(userId: "A", token: "aaaa"), f.trace)
            try f.settle([.state, .token]) { call in
                if call.op == .token {
                    XCTAssertEqual(f.record?.confirmed?.key, link.key, f.trace)
                    XCTAssertNil(f.record?.inboxFence(userId: "A", token: "bbbb"), f.trace)
                }
                return nil
            }
            if launch != f.engine.runtime.launch, f.record?.acknowledged?.hash != mobileHash(Data("bbbb".utf8)) {
                try f.observeAndConfirmToken("bbbb", operation: .token)
            }
            XCTAssertNotNil(f.record?.inboxFence(userId: "A", token: "bbbb"), f.trace)
            XCTAssertNil(f.record?.inboxFence(userId: "B", token: "bbbb"), f.trace)
            XCTAssertEqual(f.server.devices[id]?.token, "bbbb", f.trace)
        }
    }

    private func sweepFacadeCrashes(prepare: (RecoveryFixture, Analytics) throws -> Void = { _, _ in },
                                    run: (RecoveryFixture, Analytics, Collector) throws -> Void) throws {
        let keys = ["apnsToken", "lastTokenUploadAt", "lastReportedOsNotificationPermission", "osNotificationPermission"]
            .map { "com.hightouch.push." + $0 }
        let defaults = UserDefaults.standard
        let saved = keys.map { defaults.object(forKey: $0) }
        let collector = Collector()
        let analytics = analytics(collector)
        defer {
            HightouchPush.testingRuntime = nil
            analytics.storage.hardReset(doYouKnowHowToUseThis: true)
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        try sweepCrashes { f, begin in
            HightouchPush.testingRuntime = nil
            defaults.removeObject(forKey: keys[0])
            analytics.reset()
            analytics.dataCollectionEnabled = true
            collector.events.removeAll()
            collector.output.removeAll()
            try prepare(f, analytics)
            let config = HightouchPushConfig(appId: f.environment.appId, mobileRegion: .awsUsEast1)
            f.restartFacade = { fixture in
                HightouchPush.testingRuntime = fixture.makeRuntime()
                HightouchPush.initialize(analytics: analytics, config: config)
                fixture.engine = try XCTUnwrap(HightouchPush.mobile.engine)
            }
            begin()
            try f.restartFacade?(f)
            try f.recover()
            try run(f, analytics, collector)
        }
    }

    func testFullFlowRedactsAnalyticsErrorsAndDiagnosticsAcrossRestarts() throws {
        try sweepFacadeCrashes { f, analytics, collector in
            let token = Data([0xde, 0xad, 0xbe, 0xef, 0xaa, 0xbb])
            let jwt = "private.payload.signature"
            try register(token, in: f)
            let secret = try XCTUnwrap(f.server.history.first?.credential.secret)
            try f.command {
                HightouchPush.performIdentify(userId: "A", jwt: jwt) { analytics.identify(userId: "A") }
            }
            collector.output.append(String(describing: HightouchPush.mobileDiagnostics))
            try f.settle([.state, .intent, .link])
            XCTAssertNotNil(f.record?.confirmed, f.trace)
            CepEventTracking.track(name: CepEventTracking.engagementEvents)
            collector.output.append(String(describing: HightouchPush.mobileDiagnostics))
            try f.command { HightouchPush.logout() }
            try f.settle([.state, .logout])
            try f.command { HightouchPush.wipeData() }
            try f.settle([.wipe])
            drainCallbacks()
            XCTAssertEqual(HightouchPush.dataDeletionStatus, .confirmed, f.trace)
            XCTAssertTrue(collector.events.contains { $0.event == CepEventTracking.engagementEvents }, f.trace)
            XCTAssertFalse(collector.events.contains { $0.event == CepEventTracking.pushTokenEvents }, f.trace)
            for sensitive in [secret, jwt, HightouchPush.hexEncode(token)] {
                XCTAssertFalse(collector.output.contains { $0.contains(sensitive) }, f.trace)
            }
        }
    }
}
