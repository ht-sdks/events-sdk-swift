import Foundation
import XCTest
@testable import HightouchPush

final class MobileAuthFlow_Tests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(mobileID())
    private let api = MobileTestServer()
    private let environment = try! MobileEnvironment(appId: mobileID(), region: .awsUsEast1)
    private var engine: MobileSyncEngine!
    private var host = MobileHost(gate: { MobileGate(enabled: true, collection: true) })
    private let jwt = "first.payload.signature"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runtime = MobileRuntime(records: MobileRecordStore { [directory] in directory },
                                    credentials: InMemoryInstallationStore(), client: api)
        engine = MobileSyncEngine(runtime: runtime, host: host)
        engine.configure(environment, host: host)
        engine.observe("1122334455667788", fromOS: true)
        try answer(.register)
    }

    override func tearDownWithError() throws {
        engine?.stop()
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    @discardableResult private func answer(_ op: MobileOperation, _ response: MobileResponse? = nil) throws -> MobileTestServer.Call {
        let call = try api.take(op)
        call.reply(try response ?? api.apply(call))
        engine.queue.sync {}
        return call
    }

    private func park() throws {
        let done = expectation(description: "identify resolves when parked")
        engine.identify("A") { result in
            XCTAssertEqual(result, .authenticationFailed(.missing))
            done.fulfill()
        }
        try answer(.intent)
        try answer(.link, .failure(code: "jwt_missing", status: 401, retryAfter: nil))
        wait(for: [done], timeout: 3)
        XCTAssertEqual(engine.view.record?.authBlock, .missing)
    }

    func testParkedLinkAllowsUnsubscribeTokenRotationAndLogout() throws {
        try park()
        let saved = expectation(description: "unsubscribe without link")
        let request = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: mobileID(),
                                     status: .unsubscribed, version: .init(external: "v1"), jwt: nil)
        engine.submit(request) { result in
            XCTAssertEqual(result, .savedUnverified(warning: nil))
            saved.fulfill()
        }
        try answer(.profileWrite, .success(.init(outcome: "accepted", warning: nil, snapshot: nil, receipt: nil, data: [:])))
        wait(for: [saved], timeout: 3)
        engine.observe("aabbcc", fromOS: true)
        try answer(.token)
        engine.logout()
        try answer(.logout)
        XCTAssertNotNil(engine.view.record?.guestVersion)
    }

    func testParkedLinkCannotStarveWipe() throws {
        try park()
        engine.logout(wipe: true)
        try answer(.wipe)
        XCTAssertEqual(engine.view.record?.deletion, .confirmed)
    }

    func testSwitchIsNewIntentAndDoesNotReuseAPreviousJWT() throws {
        try park()
        engine.identify("B")
        try answer(.intent)
        let link = try answer(.link)
        XCTAssertEqual(link.fields["userId"] as? String, "B")
        XCTAssertNil(link.jwt)
    }

    func testSwitchThenLogoutCancelsBothUnresolvedIntentKeys() throws {
        engine.identify("A")
        let first = try api.take(.intent)
        engine.identify("B")
        try answer(.state)
        let second = try api.take(.intent)
        engine.logout()
        try answer(.state)
        let cancels = try [answer(.logout), answer(.logout)].map {
            try $0.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent")
        }
        XCTAssertEqual(Set(cancels), Set([first.key, second.key]))
        for late in [first, second] {
            guard case .failure("stale_link", 409, _) = try api.apply(late) else {
                return XCTFail("A late request could still attach")
            }
        }
        XCTAssertNotNil(engine.view.record?.guestVersion)
    }

    func testCredentialResetDuringSessionDoesNotSendOrReplayIdentity() throws {
        let id = engine.view.deviceId
        try engine.runtime.credentials.delete(environment.key)
        let ended = expectation(description: "invalidation ends sign-in")
        engine.identify("A", jwt: jwt) { _ in ended.fulfill() }
        wait(for: [ended], timeout: 3)
        XCTAssertEqual(engine.queue.sync { engine.view.record?.state }, .invalidated)
        XCTAssertNil(engine.view.record?.session)
        engine.observe("1122334455667788", fromOS: false)
        XCTAssertNil(engine.view.deviceId)
        engine.observe("1122334455667788", fromOS: true)
        let registration = try answer(.register)
        XCTAssertNil(registration.fields["startLinkIntent"])
        XCTAssertNotEqual(engine.view.deviceId, id)
        XCTAssertNotNil(engine.view.record?.guestVersion)
    }

    func testUnrecognizedInstallationReenrollsAsGuestOnlyOnFreshCallback() throws {
        let old = engine.view.deviceId
        engine.identify("A", jwt: jwt)
        try answer(.intent, .failure(code: "installation_invalid", status: 401, retryAfter: nil))
        XCTAssertNil(engine.view.record?.session)
        XCTAssertNil(try engine.runtime.credentials.read(environment.key))
        engine.trigger()
        engine.observe("1122334455667788", fromOS: false)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        engine.observe("1122334455667788", fromOS: true)
        let registration = try answer(.register)
        XCTAssertNotEqual(registration.credential.deviceId, old)
        XCTAssertNil(registration.fields["startLinkIntent"])
        XCTAssertNotNil(engine.view.record?.guestVersion)
    }

    func testSetterResumesExistingIntentAndDoesNotPersistJWTOrSecret() throws {
        try park()
        engine.setJWT(jwt, userId: "wrong")
        XCTAssertEqual(engine.view.record?.authBlock, .missing)
        engine.setJWT(jwt, userId: "A")
        let link = try answer(.link)
        XCTAssertEqual(link.jwt, jwt)
        XCTAssertEqual(api.history.filter { $0.op == .intent }.count, 1)
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: url)
            XCTAssertNil(data.range(of: Data(jwt.utf8)))
            XCTAssertNil(data.range(of: Data(link.credential.secret.utf8)))
        }
    }

    func testLogoutAndSameUserSupersedesEarlierContinuationAndLateResponse() throws {
        let done = expectation(description: "superseded once")
        engine.identify("A", jwt: jwt) { result in
            XCTAssertEqual(result, .superseded)
            done.fulfill()
        }
        try answer(.intent)
        let old = try api.take(.link)
        let oldAnswer = try api.apply(old)
        let first = engine.view.record?.session?.id
        engine.logout()
        engine.identify("A")
        XCTAssertNotEqual(first, engine.view.record?.session?.id)
        try answer(.state)
        try answer(.logout)
        try answer(.intent)
        old.reply(oldAnswer)
        let current = try answer(.link)
        XCTAssertNil(current.jwt)
        XCTAssertEqual(engine.view.record?.confirmed?.key, current.key)
        wait(for: [done], timeout: 3)
    }

    func testSameUserReverifiesOnlyOnDistinctExplicitJWT() throws {
        engine.identify("A")
        try answer(.intent)
        try answer(.link)
        engine.identify("A")
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        engine.identify("A", jwt: jwt)
        try answer(.intent)
        let retry = try api.take(.link)
        guard case .success(let envelope) = try api.apply(retry) else { return XCTFail() }
        let s = try XCTUnwrap(envelope.snapshot)
        let unverified = MobileSnapshot(deviceId: s.deviceId, linkState: s.linkState, linkVersion: s.linkVersion,
                                        tokenVersion: s.tokenVersion, stateSeq: s.stateSeq, providerStatus: "active",
                                        guestPaused: true, linkVerified: false, linkRequestId: retry.key)
        retry.reply(.success(.init(outcome: "applied", warning: nil, snapshot: unverified, receipt: retry.key, data: [:])))
        engine.identify("A", jwt: jwt)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        engine.identify("A", jwt: "new.payload.signature")
        try answer(.intent)
        try answer(.link)
        XCTAssertEqual(engine.view.record?.confirmed?.verified, true)
        engine.identify("A", jwt: "third.payload.signature")
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
    }

    private final class Provider: HightouchPushAuthDelegate {
        var observe: ((HightouchPushAuthFailure) -> Void)?
        var request: ((HightouchPushJWTRequestReason) -> Void)?
        func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String? {
            request?(reason)
            if reason == .rejected(.expired) { return "new.payload.signature" }
            return nil
        }
        func hightouchPush(didFailAuthentication failure: HightouchPushAuthFailure) { observe?(failure) }
    }

    func testIdentifyAfterUnlockDoesNotDeferSignInToAnotherEnvironment() throws {
        let next = try MobileEnvironment(appId: environment.appId, region: .awsUsEast2)
        engine.configure(next, host: host)
        let refused = expectation(description: "refused during decommission")
        engine.identify("A", jwt: jwt) { result in
            XCTAssertEqual(result, .unavailable(.deletionPending))
            refused.fulfill()
        }
        wait(for: [refused], timeout: 2)
        try answer(.wipe)
        XCTAssertNil(engine.view.record?.desired)
        engine.observe("aabb", fromOS: true)
        XCTAssertNil(try answer(.register).fields["startLinkIntent"])
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })

        let credentials = engine.runtime.credentials
        engine.stop()
        var locked = true
        let records = MobileRecordStore { [directory] in
            if locked { throw CocoaError(.fileReadNoPermission) }
            return directory
        }
        engine = MobileSyncEngine(runtime: .init(records: records, credentials: credentials, client: api), host: host)
        engine.configure(next, host: host)
        XCTAssertEqual(engine.view.unavailable, .credentialStorage)
        locked = false
        let linked = expectation(description: "unlock before notification")
        engine.identify("B", jwt: jwt) { result in
            XCTAssertEqual(result, .linked(verified: true))
            linked.fulfill()
        }
        try answer(.intent)
        let call = try answer(.link)
        XCTAssertEqual(call.fields["userId"] as? String, "B")
        XCTAssertEqual(call.jwt, jwt)
        wait(for: [linked], timeout: 2)
    }

    func testLateDelegateReceivesPendingErrorOnceWithoutPollingOnTokenObservations() throws {
        try park()
        let provider = Provider()
        let notified = expectation(description: "late delegate")
        notified.assertForOverFulfill = true
        provider.observe = {
            XCTAssertEqual($0.error, .missing)
            XCTAssertEqual($0.disposition, .rejected)
            XCTAssertTrue($0.deviceIsLinkPending)
            notified.fulfill()
        }
        host.delegate = { provider }
        engine.configure(environment, host: host)
        wait(for: [notified], timeout: 2)
        engine.trigger(refreshAuth: false)
        XCTAssertNil(engine.queue.sync { engine.authRequest })
        for fromOS in [false, true, false] {
            engine.observe("1122334455667788", fromOS: fromOS)
            XCTAssertNil(engine.queue.sync { engine.authRequest })
        }
        let requested = expectation(description: "foreground can request another token")
        provider.request = {
            XCTAssertEqual($0, .rejected(.missing))
            requested.fulfill()
        }
        engine.trigger()
        wait(for: [requested], timeout: 2)
    }

    func testMissingJWTOnlyRetriesUnauthenticatedOncePerLaunch() throws {
        try park()
        let runtime = MobileRuntime(records: engine.runtime.records, credentials: engine.runtime.credentials, client: api)
        engine.stop()
        engine = MobileSyncEngine(runtime: runtime, host: host)
        engine.configure(environment, host: host)
        let retry = try answer(.link, .failure(code: "jwt_missing", status: 401, retryAfter: nil))
        XCTAssertNil(retry.jwt)
        try answer(.state) // The replay could have committed before the rejection.
        XCTAssertEqual(engine.view.record?.authBlock, .missing)
        engine.trigger()
        engine.configure(environment, host: host)
        engine.observe("1122334455667788", fromOS: false)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        XCTAssertEqual(api.history.filter { $0.op == .link }.count, 2)
    }

    func testProviderRefreshesRejectedLinkWithSameKeyAndExplicitSubject() throws {
        let provider = Provider()
        host.delegate = { provider }
        engine.configure(environment, host: host)
        engine.identify(" A ", jwt: jwt)
        try answer(.intent)
        let failed = try answer(.link, .failure(code: "jwt_expired", status: 401, retryAfter: nil))
        let retry = try answer(.link)
        XCTAssertEqual(retry.key, failed.key)
        XCTAssertEqual(retry.jwt, "new.payload.signature")
        XCTAssertEqual(retry.fields["userId"] as? String, " A ")
        XCTAssertEqual(engine.view.record?.confirmed?.verified, true)
    }

    func testConsentJWTRefreshPreservesVersionAndChoice() throws {
        let provider = Provider()
        host.delegate = { provider }
        engine.configure(environment, host: host)
        let saved = expectation(description: "saved after refresh")
        let choice = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: mobileID(),
                                    status: .unsubscribed, version: .init(external: "screen-version"), jwt: jwt)
        engine.submit(choice) { result in
            XCTAssertEqual(result, .savedUnverified(warning: nil))
            saved.fulfill()
        }
        let first = try answer(.profileWrite, .failure(code: "jwt_expired", status: 401, retryAfter: nil))
        let retry = try answer(.profileWrite, .success(.init(outcome: "accepted", warning: nil, snapshot: nil, receipt: nil, data: [:])))
        XCTAssertEqual(first.request.body, retry.request.body)
        XCTAssertEqual(retry.jwt, "new.payload.signature")
        XCTAssertEqual(retry.fields["expectedConsentVersion"] as? String, "screen-version")
        wait(for: [saved], timeout: 3)
    }

    func testWarningIsAcceptedAndDelegateGetsDispositionOnMain() throws {
        let provider = Provider()
        let received = expectation(description: "accepted warning")
        provider.observe = { failure in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(failure.disposition, .acceptedWithWarning)
            XCTAssertEqual(failure.operation, .link)
            XCTAssertFalse(failure.deviceIsLinkPending)
            received.fulfill()
        }
        host.delegate = { provider }
        engine.configure(environment, host: host)
        engine.identify("A")
        try answer(.intent)
        let link = try api.take(.link)
        guard case .success(let result) = try api.apply(link) else { return XCTFail() }
        link.reply(.success(.init(outcome: "warning", warning: "jwt_missing", snapshot: result.snapshot,
                                  receipt: result.receipt, data: result.data)))
        wait(for: [received], timeout: 3)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        XCTAssertEqual(engine.view.record?.confirmed?.verified, false)
    }
}
