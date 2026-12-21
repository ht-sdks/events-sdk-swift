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

    func testUpgradeRetiresOnlyTheOriginalLegacyRowAtMostOnce() throws {
        let collector = Collector()
        let analytics = analytics(collector)
        defer { analytics.storage.hardReset(doYouKnowHowToUseThis: true) }
        try sweepCrashes { f, begin in
            collector.events.removeAll()
            let legacyID = UUID().uuidString
            try Data(legacyID.utf8).write(to: f.directory.appendingPathComponent("device-id"))
            f.inputs.cached = "aaaa"
            f.inputs.user = "A"
            f.host.cleanup = { CepEventTracking.retireLegacy(analytics: analytics, environment: $0, legacy: $1) }
            begin()
            f.launch()
            try f.recover()
            // A credential without the first ownership record is a reinstall.
            let orphan = f.interruptedAt == 1
            XCTAssertEqual(f.record?.session?.userId, orphan ? nil : "A", f.trace)
            XCTAssertFalse(f.inFlight, f.trace)
            f.inputs.cached = "bbbb"
            f.engine.observe("bbbb", fromOS: true)
            let interruptedObservation = f.inputs.crashed
            try f.recover()
            if interruptedObservation {
                try f.settle([.state])
                f.engine.observe("bbbb", fromOS: true)
            }
            let registration = try f.server.take(.register)
            XCTAssertNotEqual(registration.credential.deviceId, legacyID, f.trace)
            XCTAssertEqual(registration.fields["startLinkIntent"] as? Bool, orphan ? nil : true, f.trace)
            registration.reply(try f.server.apply(registration))
            f.engine.queue.sync {}
            // The marker commits before the asynchronous analytics handoff.
            // Losing the process exactly there may drop cleanup, never repeat
            // it. No local rename can guarantee exactly-once external delivery.
            let durable = try XCTUnwrap(f.records.load(f.environment))
            let lostHandoff = f.inputs.crashed && f.inputs.boundary.isMultiple(of: 2) &&
                durable.legacy?.sent == true && durable.attempts.isEmpty
            try f.recover()
            try f.settle([.state, .intent, .link])
            f.launch()
            try f.recover()
            drainCallbacks()
            let retired = collector.events.filter { $0.event == CepEventTracking.pushTokenEvents }
            XCTAssertEqual(retired.count, orphan || lostHandoff ? 0 : 1, f.trace)
            XCTAssertEqual(f.record?.legacy?.sent, orphan ? nil : true, f.trace)
            XCTAssertEqual(f.server.devices[registration.credential.deviceId]?.user, orphan ? nil : "A", f.trace)
            if let event = retired.first {
                let row = try XCTUnwrap(event.properties?.dictionaryValue)
                XCTAssertEqual(row["device_id"] as? String, legacyID, f.trace)
                XCTAssertEqual(row["token"] as? String, "aaaa", f.trace)
                XCTAssertEqual(row["provider_event_type"] as? String, "deleted", f.trace)
            }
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
            try f.confirmToken("bbbb", operation: .token)
            XCTAssertNotNil(f.record?.inboxFence(userId: "A", token: "bbbb"), f.trace)
            XCTAssertNil(f.record?.inboxFence(userId: "B", token: "bbbb"), f.trace)
            XCTAssertEqual(f.server.devices[id]?.token, "bbbb", f.trace)
        }
    }

    func testFullFlowRedactsAnalyticsErrorsAndDiagnosticsAcrossRestarts() throws {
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
            let config = HightouchPushConfig(appId: f.environment.appId, mobileRegion: .awsUsEast1)
            f.restartFacade = { fixture in
                HightouchPush.testingRuntime = fixture.makeRuntime()
                HightouchPush.initialize(analytics: analytics, config: config)
                fixture.engine = try XCTUnwrap(HightouchPush.mobile.engine)
            }
            begin()
            try f.restartFacade?(f)
            try f.recover()
            let token = Data([0xde, 0xad, 0xbe, 0xef, 0xaa, 0xbb])
            let jwt = "private.payload.signature"
            HightouchPush.register(token: token)
            try f.recover()
            try f.confirmToken(HightouchPush.hexEncode(token), operation: .register)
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
