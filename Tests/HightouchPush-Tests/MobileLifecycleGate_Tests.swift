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
        XCTAssertEqual(f.record?.inFlight?.key, pending.key)
        XCTAssertEqual(f.record?.inFlight?.tokenHash, mobileHash(Data("bbbb".utf8)))
        let done = expectation(description: "read completes after evidence")
        f.engine.submit(.init(operation: .guestRead, pkid: nil, topicId: mobileID(), status: nil,
                              version: nil, jwt: nil)) { result in
            XCTAssertEqual(result, .rejected("forbidden"))
            done.fulfill()
        }
        XCTAssertEqual(f.engine.queue.sync { f.engine.pendingConsent.count }, 1)
        pending.reply(.failure(code: "stale_token", status: 409, retryAfter: nil))
        let probe = try f.answer(.state)
        // The server definitively refused this write; only a fresh snapshot is owed.
        XCTAssertNil(probe.fields["requestId"])
        try f.answer(.guestRead, with: .failure(code: "forbidden", status: 403, retryAfter: nil))
        let retry = try f.answer(.token)
        XCTAssertNotEqual(retry.key, pending.key)
        XCTAssertEqual(f.record?.acknowledged?.version, 2)
        wait(for: [done], timeout: 2)
    }

    func testGuestWriteCannotBypassEvidenceDuringAStatePoolFloor() throws {
        let f = try RecoveryFixture()
        try f.register()
        let topic = mobileID()
        var version: HightouchPushConsentVersion?
        f.engine.submit(.init(operation: .guestRead, pkid: nil, topicId: topic, status: nil,
                              version: nil, jwt: nil)) { if case .loaded(let value) = $0 { version = value.version } }
        try f.answer(.guestRead)
        let choice = ConsentRequest(operation: .guestWrite, pkid: nil, topicId: topic, status: .unsubscribed,
                                    version: try XCTUnwrap(version), jwt: nil)
        f.engine.observe("bbbb", fromOS: true)
        let token = try f.server.take(.token)
        _ = try f.server.apply(token)
        token.reply(.ambiguous)
        f.advance(2)
        let probe = try f.answer(.state, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))
        XCTAssertEqual(probe.fields["requestId"] as? String, token.key)
        XCTAssertEqual(f.record?.floors[.state], f.inputs.now.addingTimeInterval(60))
        let deferred = expectation(description: "wait for proof of rotation")
        f.engine.submit(choice) {
            XCTAssertEqual($0, .deferred("evidence_pending"))
            deferred.fulfill()
        }
        wait(for: [deferred], timeout: 2)
        XCTAssertFalse(f.inFlight)
        f.advance(60)
        let retry = try f.answer(.state)
        XCTAssertEqual(retry.fields["requestId"] as? String, token.key)
        XCTAssertEqual(f.record?.acknowledged?.version, 2)
        var saved: HightouchPushSubscription?
        f.engine.submit(choice) { if case .saved(let value) = $0 { saved = value } }
        let write = try f.answer(.guestWrite)
        XCTAssertEqual(write.fields["expectedConsentVersion"] as? String, version?.value)
        XCTAssertEqual(saved?.status, .unsubscribed)
    }

    func testIntentRateLimitDoesNotDelayLogout() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.engine.identify("B")
        try f.answer(.intent, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))
        XCTAssertEqual(f.record?.floors, [.hold: f.inputs.now.addingTimeInterval(60)])
        XCTAssertFalse(f.inFlight)
        f.engine.logout()
        try f.answer(.logout)
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertNotNil(f.record?.guestVersion)
        f.advance(60)
        XCTAssertFalse(f.inFlight)
    }

    func testVerificationBackoffAllowsTokenRotationBeforeLinkRetry() throws {
        let f = try RecoveryFixture()
        try f.register()
        f.engine.identify("A", jwt: "test.payload.signature")
        let intent = try f.answer(.intent)
        try f.answer(.link, with: .failure(code: "verification_unavailable", status: 503, retryAfter: 60))
        XCTAssertEqual(f.record?.floors, [.verification: f.inputs.now.addingTimeInterval(60)])
        XCTAssertNil(f.record?.authBlock)
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token)
        f.advance(59)
        XCTAssertFalse(f.inFlight)
        f.advance(1)
        let link = try f.answer(.link)
        XCTAssertEqual(link.fields["intentRequestId"] as? String, intent.key)
        XCTAssertEqual(link.jwt, "test.payload.signature")
        XCTAssertEqual(f.record?.confirmed?.verified, true)
        XCTAssertEqual(f.operations, [.register, .intent, .link, .token, .link])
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

    func testSignedInRegistrationOwnsVersionZeroIntentWhileLinkIsAuthBlocked() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.identify("A")
        let session = try XCTUnwrap(f.record?.session?.id)
        f.engine.observe("aaaa", fromOS: true)
        let registration = try f.answer(.register)
        XCTAssertEqual(registration.fields["startLinkIntent"] as? Bool, true)
        XCTAssertEqual(f.record?.snapshot?.linkState, "link_pending")
        XCTAssertEqual(f.record?.snapshot?.linkVersion, 0)
        XCTAssertEqual(f.record?.intent?.key, registration.key)
        XCTAssertEqual(f.record?.intent?.sessionId, session)
        XCTAssertNil(f.record?.guestVersion)
        let blocked = try f.answer(.link, with: .failure(code: "jwt_missing", status: 401, retryAfter: nil))
        XCTAssertEqual(blocked.fields["expectedLinkVersion"] as? Int, 0)
        XCTAssertEqual(blocked.fields["intentRequestId"] as? String, registration.key)
        f.engine.trigger(refreshAuth: false)
        XCTAssertEqual(f.record?.authBlock, .missing)
        XCTAssertFalse(f.inFlight)
        f.engine.setJWT("new.payload.signature", userId: "A")
        let linked = try f.answer(.link)
        XCTAssertEqual(linked.fields["intentRequestId"] as? String, registration.key)
        XCTAssertEqual(f.record?.confirmed?.key, linked.key)
        XCTAssertEqual(f.record?.confirmed?.verified, true)
        XCTAssertEqual(f.operations, [.register, .link, .link])
    }
}
