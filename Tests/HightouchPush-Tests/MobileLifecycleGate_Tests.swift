import XCTest
@testable import Hightouch
@testable import HightouchPush

final class MobileLifecycleGate_Tests: XCTestCase {
    func testExtensionAndUnsupportedPlatformNeverResolveAnInstallation() {
        let analytics = Analytics(configuration: Configuration(writeKey: mobileID()).autoAddSegmentDestination(false))
        waitUntilStarted(analytics: analytics)
        defer {
            HightouchPush.testingRuntime = nil
            analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        }
        let config = HightouchPushConfig(appId: mobileID(), mobileRegion: .awsUsEast1)
        HightouchPush.testingRuntime = .init(records: MobileRecordStore {
            XCTFail("An extension must not read or mint an installation")
            throw CocoaError(.fileReadNoPermission)
        })
        let binding = HightouchPush.configureMobile(analytics: analytics, config: config, bundlePath: "Host.app/Push.appex")
        XCTAssertNil(binding.engine)
        XCTAssertEqual(binding.failure, .unsupportedPlatform)
        XCTAssertNil(binding.deviceId)
        XCTAssertEqual(HightouchPush.linkState, .unavailable(.unsupportedPlatform))
        #if !(os(iOS) || targetEnvironment(macCatalyst))
        HightouchPush.testingRuntime = nil
        let unsupported = HightouchPush.configureMobile(analytics: analytics, config: config, bundlePath: "Host.app")
        XCTAssertNil(unsupported.engine)
        XCTAssertEqual(unsupported.failure, .unsupportedPlatform)
        #endif
    }

    func testConsentCannotOvertakeTokenEvidence() throws {
        let f = try RecoveryFixture()
        try f.register()
        f.engine.observe("bbbb", fromOS: true)
        let pending = try f.server.take(.token)
        let done = expectation(description: "read completes after evidence")
        f.engine.submit(.init(operation: .guestRead, pkid: nil, topicId: mobileID(), status: nil,
                              version: nil, jwt: nil)) { result in
            XCTAssertEqual(result, .rejected("forbidden"))
            done.fulfill()
        }
        XCTAssertEqual(f.engine.queue.sync { f.engine.pendingConsent.count }, 1)
        pending.reply(.failure(code: "stale_token", status: 409, retryAfter: nil))
        let probe = try f.answer(.state)
        XCTAssertEqual(probe.fields["requestId"] as? String, pending.key)
        try f.answer(.guestRead, with: .failure(code: "forbidden", status: 403, retryAfter: nil))
        try f.answer(.token)
        wait(for: [done], timeout: 2)
    }

    func testSameClockTokenRotationNotifiesButLossOfProofDoesNot() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        let original = try XCTUnwrap(f.record?.acknowledged)
        var confirmations = 0
        f.host.identityChanged = { confirmations += 1 }
        f.engine.configure(f.environment, host: f.host)
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(f.record?.acknowledged?.time, original.time)
        XCTAssertNotEqual(f.record?.acknowledged?.hash, original.hash)
        let confirmed = expectation(description: "first notification drained")
        DispatchQueue.main.async { confirmed.fulfill() }
        wait(for: [confirmed], timeout: 2)
        XCTAssertEqual(confirmations, 1)

        f.server.devices[id]?.sequence += 1
        f.server.devices[id]?.tokenVersion += 1
        f.engine.observe("cccc", fromOS: true)
        try f.answer(.token, with: .failure(code: "stale_token", status: 409, retryAfter: nil))
        let probe = try f.server.take(.state)
        f.inputs.collection = false
        probe.reply(try f.server.apply(probe))
        XCTAssertNil(f.record?.acknowledged)
        let drained = expectation(description: "notification queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        XCTAssertEqual(confirmations, 1)
    }

    func testUpgradeWithoutCachedTokenRetiresUsingConfirmedAddressAndOriginalAppID() throws {
        let f = try RecoveryFixture()
        let id = UUID().uuidString
        try id.write(to: f.directory.appendingPathComponent("device-id"), atomically: true, encoding: .utf8)
        let cleanup = expectation(description: "one legacy retirement")
        let original = f.environment.appId.uppercased()
        f.host.appId = original
        f.host.cleanup = { _, legacy in
            XCTAssertEqual(legacy.appId, original)
            XCTAssertEqual(legacy.deviceId, id)
            XCTAssertEqual(legacy.token, "aaaa")
            cleanup.fulfill()
        }
        try f.register()
        wait(for: [cleanup], timeout: 2)
        XCTAssertNil(f.record?.legacy?.token)
        XCTAssertEqual(f.record?.legacy?.sent, true)
    }
}
