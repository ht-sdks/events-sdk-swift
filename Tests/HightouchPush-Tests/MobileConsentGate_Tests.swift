import XCTest
@testable import HightouchPush

@available(tvOS 13.0, *)
final class MobileConsentGate_Tests: XCTestCase {
    private final class Delegate: HightouchPushAuthDelegate {
        var provide: () async -> String? = { nil }
        var observe: (HightouchPushAuthFailure) -> Void = { _ in }

        func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String? {
            await provide()
        }

        func hightouchPush(didFailAuthentication failure: HightouchPushAuthFailure) {
            XCTAssertTrue(Thread.isMainThread)
            observe(failure)
        }
    }

    private let topic = mobileID()
    private let jwt = "test.payload.signature"

    private func read() -> ConsentRequest {
        ConsentRequest(operation: .profileRead, pkid: "A", topicId: topic, status: nil,
                       version: nil, jwt: jwt)
    }

    private func submit(_ f: RecoveryFixture, _ request: ConsentRequest, during: () throws -> Void = {}) throws
        -> HightouchPushSubscriptionResult {
        let done = expectation(description: "\(request.operation) settles")
        done.assertForOverFulfill = true
        var result: HightouchPushSubscriptionResult?
        f.engine.submit(request) {
            result = $0
            done.fulfill()
        }
        try during()
        wait(for: [done], timeout: 3)
        return try XCTUnwrap(result)
    }

    private func accepted(warning: String? = nil) -> MobileResponse {
        .success(.init(outcome: "accepted", warning: warning, snapshot: nil, receipt: nil, data: [:]))
    }

    func testProbeDiscoveringUnlinkDuringJWTRequestReleasesConsentBinding() throws {
        let f = try RecoveryFixture()
        let delegate = Delegate()
        let waiting = expectation(description: "JWT requested")
        var reply: CheckedContinuation<String?, Never>?
        delegate.provide = {
            await withCheckedContinuation {
                reply = $0
                waiting.fulfill()
            }
        }
        f.host.delegate = { delegate }
        let id = try f.register()
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token, with: .failure(code: "stale_token", status: 409, retryAfter: nil))
        let request = ConsentRequest(operation: .profileRead, pkid: "A", topicId: topic,
                                     status: nil, version: nil, jwt: nil)
        let result = try submit(f, request) {
            wait(for: [waiting], timeout: 3)
            f.server.devices[id]?.intent = mobileID()
            f.server.devices[id]?.linkVersion += 1
            f.server.devices[id]?.sequence += 1
            try f.answer(.state)
            XCTAssertEqual(f.record?.linkState, .unlinking)
            reply?.resume(returning: jwt)
        }
        XCTAssertEqual(result, .deferred("unlinking"))
        try f.answer(.logout)
        try f.answer(.token)
        let next = try submit(f, read()) { try f.answer(.profileRead) }
        guard case .loaded = next else { return XCTFail("The binding should be reusable after unlink") }
        XCTAssertEqual(f.operations.filter { $0 == .profileRead }.count, 1)
    }

    func testLostCredentialSupersedesUnsentProfileWriteBeforeReservingConsent() throws {
        let f = try RecoveryFixture()
        try f.register()
        let request = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: topic,
                                     status: .subscribed, version: .init(external: "v1"), jwt: jwt)
        try f.credentials.delete(f.environment.key)
        f.credentials.onRead = { [weak engine = f.engine] in XCTAssertNil(engine?.flightConsent) }
        XCTAssertEqual(try submit(f, request), .superseded)
        XCTAssertEqual(f.record?.state, .invalidated)
        XCTAssertFalse(f.server.hasPending)
        XCTAssertEqual(f.operations, [.register])
    }

    func testAmbiguousUnsubscribeDoesNotAuthorizeFullRereadWithCollectionOff() throws {
        let f = try RecoveryFixture()
        let delegate = Delegate()
        let authorized = expectation(description: "only the unsubscribe requests authorization")
        authorized.assertForOverFulfill = true
        delegate.provide = { authorized.fulfill(); return nil }
        f.host.delegate = { delegate }
        try f.register()
        f.inputs.collection = false
        let request = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: topic,
                                     status: .unsubscribed, version: .init(external: "v1"), jwt: nil)
        let result = try submit(f, request) { try f.answer(.profileWrite, with: .ambiguous) }
        wait(for: [authorized], timeout: 3)
        XCTAssertEqual(result, .indeterminate(current: nil))
        XCTAssertEqual(try submit(f, request), .needsVersion(.alreadyUsed))
        XCTAssertEqual(f.operations, [.register, .profileWrite])
    }

    func testGateClosingWhileProviderWaitsPreservesDisplayedVersion() throws {
        for disabled in [true, false] {
            let f = try RecoveryFixture()
            let delegate = Delegate()
            let waiting = expectation(description: "provider waiting")
            var reply: CheckedContinuation<String?, Never>?
            delegate.provide = {
                await withCheckedContinuation {
                    reply = $0
                    waiting.fulfill()
                }
            }
            f.host.delegate = { delegate }
            try f.register()
            let result = try submit(f, read()) {
                try f.answer(.profileRead, with: .success(.init(
                    outcome: "unchanged", warning: nil, snapshot: nil, receipt: nil, data: [
                        "topicId": topic, "consentVersion": "displayed",
                        "consentStatus": "unsubscribed", "source": "explicit"
                    ])))
            }
            guard case .loaded(let preference) = result else { return XCTFail("Expected a displayed version") }
            let choice = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: topic, status: .subscribed,
                                        version: preference.version, jwt: nil)
            let refused = try submit(f, choice) {
                wait(for: [waiting], timeout: 3)
                f.inputs.enabled = !disabled
                f.inputs.collection = disabled
                reply?.resume(returning: jwt)
            }
            XCTAssertEqual(refused, .unavailable(disabled ? .sdkDisabled : .dataCollectionDisabled))
            XCTAssertFalse(f.inFlight)
            XCTAssertNil(f.record?.stateProbe)

            f.inputs.enabled = true
            f.inputs.collection = true
            delegate.provide = { "new.payload.signature" }
            let retried = try submit(f, choice) {
                let call = try f.answer(.profileWrite, with: accepted())
                XCTAssertEqual(call.fields["expectedConsentVersion"] as? String, "displayed")
                XCTAssertEqual(call.jwt, "new.payload.signature")
            }
            XCTAssertEqual(retried, .savedUnverified(warning: nil))
            XCTAssertEqual(try submit(f, choice), .needsVersion(.alreadyUsed))
            XCTAssertEqual(f.operations, [.register, .profileRead, .profileWrite])
        }
    }

    func testProfileReadRechecksCollectionAtTransportPreflight() throws {
        let f = try RecoveryFixture()
        try f.register()
        f.engine.queue.sync {
            // Close the gate only once the writer has reserved the transport slot.
            f.engine.host.gate = { [weak engine = f.engine] in
                MobileGate(enabled: true, collection: engine?.flightConsent == nil)
            }
        }
        XCTAssertEqual(try submit(f, read()), .unavailable(.dataCollectionDisabled))
        XCTAssertFalse(f.inFlight)
        XCTAssertNil(f.record?.stateProbe)
    }

    func testQueuedGuestReadDetectsChangedLinkWithoutProbing() throws {
        let f = try RecoveryFixture()
        let device = try f.register()
        f.engine.observe("bbbb", fromOS: true)
        let guest = ConsentRequest(operation: .guestRead, pkid: nil, topicId: topic, status: nil, version: nil, jwt: nil)
        let result = try submit(f, guest) {
            // The token response reveals a newer guest session while the read waits for the slot.
            XCTAssertEqual(f.engine.queue.sync { f.engine.pendingConsent.count }, 1)
            f.server.devices[device]?.linkVersion += 2
            try f.answer(.token)
        }
        XCTAssertEqual(result, .notGuest)
        XCTAssertEqual(f.record?.guestVersion, 2)
        XCTAssertNil(f.record?.stateProbe)
        XCTAssertFalse(f.inFlight)
    }

    func testProfileAndGuestConsentDistinguishLogoutPendingWipeAndRevocation() throws {
        let f = try RecoveryFixture()
        try f.register(linked: true)
        let guest = ConsentRequest(operation: .guestRead, pkid: nil, topicId: topic, status: nil, version: nil, jwt: nil)
        f.engine.logout()
        XCTAssertEqual(f.record?.unlinking, true)
        XCTAssertEqual(f.record?.wipe, false)
        XCTAssertEqual(try submit(f, read()), .deferred("unlinking"))
        XCTAssertEqual(try submit(f, guest), .notGuest)
        try f.answer(.logout)
        XCTAssertEqual(f.record?.unlinking, false)
        XCTAssertNotNil(f.record?.guestVersion)
        f.engine.logout(wipe: true)
        XCTAssertEqual(f.record?.wipe, true)
        XCTAssertEqual(try submit(f, read()), .unavailable(.deletionPending))
        XCTAssertEqual(try submit(f, guest), .notGuest)
        try f.answer(.wipe)
        XCTAssertEqual(f.record?.state, .revoked)
        XCTAssertEqual(f.record?.wipe, false)
        XCTAssertEqual(try submit(f, read()), .deferred("registration_required"))
        XCTAssertEqual(try submit(f, guest), .notGuest)
        XCTAssertFalse(f.inFlight)
    }

    func testGuestConsentUnavailableWhileRegistrationIntentAwaitsJWT() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.identify("A")
        f.engine.observe("aaaa", fromOS: true)
        try f.answer(.register)
        try f.answer(.link, with: .failure(code: "jwt_missing", status: 401, retryAfter: nil))
        let guest = ConsentRequest(operation: .guestRead, pkid: nil, topicId: topic, status: nil, version: nil, jwt: nil)
        XCTAssertEqual(try submit(f, guest), .notGuest)
        XCTAssertEqual(f.record?.authBlock, .missing)
        XCTAssertFalse(f.inFlight)
        f.engine.logout()
        try f.answer(.logout)
        let result = try submit(f, guest) {
            let call = try f.answer(.guestRead)
            XCTAssertEqual(call.fields["expectedLinkVersion"] as? Int, 1)
        }
        guard case .loaded(let subscription) = result else { return XCTFail("Expected a new guest session") }
        XCTAssertEqual(subscription.status, .subscribed)
        XCTAssertEqual(f.operations, [.register, .link, .logout, .guestRead])
    }

    func testMissingAndInvalidatedInstallationsAreNotPendingDeletions() throws {
        let f = try RecoveryFixture()
        f.launch(legacy: true)
        XCTAssertEqual(try submit(f, read()), .unavailable(.mobileAPINotConfigured))
        try f.register()
        f.engine.identify("A")
        try f.answer(.intent, with: .failure(code: "installation_invalid", status: 401, retryAfter: nil))
        XCTAssertEqual(f.record?.state, .invalidated)
        XCTAssertEqual(try submit(f, read()), .deferred("registration_required"))
        XCTAssertFalse(f.inFlight)
    }

    func testConsentAuthCallbacksWithCollectionOffDistinguishOperationAndDisposition() throws {
        let f = try RecoveryFixture()
        let delegate = Delegate()
        let warning = expectation(description: "link warning")
        let consent = expectation(description: "distinct consent callbacks")
        consent.expectedFulfillmentCount = 3
        consent.assertForOverFulfill = true
        var callbacks = [HightouchPushAuthFailure]()
        delegate.observe = { failure in
            callbacks.append(failure)
            if failure.operation == .link { warning.fulfill() } else { consent.fulfill() }
        }
        f.host.delegate = { delegate }
        try f.register()
        f.engine.identify("A")
        try f.answer(.intent)
        let link = try f.server.take(.link)
        guard case .success(let envelope) = try f.server.apply(link) else { return XCTFail() }
        link.reply(.success(.init(outcome: "warning", warning: "jwt_missing", snapshot: envelope.snapshot,
                                  receipt: envelope.receipt, data: envelope.data)))
        wait(for: [warning], timeout: 3)
        f.engine.queue.sync { f.inputs.collection = false }
        let missing = MobileResponse.failure(code: "jwt_missing", status: 401, retryAfter: nil)
        let prepare = ConsentRequest(operation: .profileRead, pkid: "A", topicId: topic, status: nil,
                                     version: nil, jwt: nil, intentOnly: true)
        let update = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: topic, status: .unsubscribed,
                                    version: .init(external: "displayed"), jwt: nil)
        // Only exact duplicates are suppressed.
        for _ in 0..<2 {
            XCTAssertEqual(try submit(f, prepare) { try f.answer(.profileRead, with: missing) },
                           .authenticationFailed(.missing))
        }
        XCTAssertEqual(try submit(f, update) { try f.answer(.profileWrite, with: missing) },
                       .authenticationFailed(.missing))
        XCTAssertEqual(try submit(f, update) { try f.answer(.profileWrite, with: accepted(warning: "jwt_missing")) },
                       .savedUnverified(warning: .missing))
        wait(for: [consent], timeout: 3)
        XCTAssertEqual(callbacks.map(\.operation), [.link, .subscriptionRead, .subscriptionUpdate, .subscriptionUpdate])
        XCTAssertEqual(callbacks.map(\.disposition), [.acceptedWithWarning, .rejected, .rejected, .acceptedWithWarning])
        XCTAssertTrue(callbacks.allSatisfy { $0.error == .missing && $0.userId == "A" })
    }
}
