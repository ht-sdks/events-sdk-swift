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
        let registration = try answer(.register)
        XCTAssertNil(registration.fields["startLinkIntent"])
        XCTAssertEqual(engine.view.record?.guestVersion, 0)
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

    func testSwitchCancelsUnresolvedIntentBeforeStartingAnother() throws {
        engine.identify("A")
        let first = try api.take(.intent)
        engine.identify("B")
        let probe = try answer(.state)
        XCTAssertEqual(probe.fields["requestId"] as? String, first.key)
        let cancelA = try answer(.logout)
        XCTAssertEqual(try cancelA.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"), first.key)
        guard case .failure("stale_link", 409, _) = try api.apply(first) else {
            return XCTFail("A could still attach after switching to B")
        }
        let second = try api.take(.intent)
        XCTAssertNotEqual(second.key, first.key)
        engine.logout()
        let secondProbe = try answer(.state)
        XCTAssertEqual(secondProbe.fields["requestId"] as? String, second.key)
        let cancelB = try answer(.logout)
        XCTAssertEqual(try cancelB.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"), second.key)
        guard case .failure("stale_link", 409, _) = try api.apply(second) else {
            return XCTFail("B could still attach after logout")
        }
        XCTAssertNotNil(engine.view.record?.guestVersion)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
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
        let first = try XCTUnwrap(engine.view.record?.session?.id)
        engine.logout()
        // The client still sees link_pending. Its versioned DELETE races
        // the committed link, so it must reconcile the stale version.
        let logout = try api.take(.logout)
        engine.identify("A")
        XCTAssertNotEqual(first, engine.view.record?.session?.id)
        let stale = try api.apply(logout)
        guard case .failure("stale_link", 409, _) = stale else { return XCTFail("Expected a stale logout") }
        logout.reply(stale)
        try answer(.state)
        XCTAssertNil(engine.view.record?.confirmed)
        let next = try answer(.intent)
        XCTAssertEqual(next.fields["expectedLinkVersion"] as? Int, 2)
        old.reply(oldAnswer)
        let current = try answer(.link)
        XCTAssertNil(current.jwt)
        XCTAssertEqual(current.fields["intentRequestId"] as? String, next.key)
        XCTAssertNotEqual(current.key, old.key)
        XCTAssertEqual(engine.view.record?.confirmed?.key, current.key)
        wait(for: [done], timeout: 3)
    }

    private func assertReused(_ token: String? = nil) throws {
        let key = try XCTUnwrap(engine.view.record?.confirmed?.key)
        let done = expectation(description: "existing link reused")
        engine.identify("A", jwt: token) { result in
            XCTAssertEqual(result, .reusedLink)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(engine.view.record?.confirmed?.key, key)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        XCTAssertFalse(api.hasPending)
    }

    private func link(_ token: String? = nil, verified: Bool = false) throws {
        let done = expectation(description: "new link acknowledged")
        engine.identify("A", jwt: token) { result in
            XCTAssertEqual(result, .linked(verified: verified))
            done.fulfill()
        }
        let intent = try answer(.intent)
        let link = try answer(.link)
        XCTAssertEqual(link.fields["intentRequestId"] as? String, intent.key)
        XCTAssertEqual(link.jwt, token)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(engine.view.record?.confirmed?.verified, verified)
    }

    func testVerifiedLinkReusesExistingVerificationWithoutSendingNewJWT() throws {
        try link(jwt, verified: true)
        try assertReused("replacement.payload.signature")
        engine.setJWT("another.payload.signature", userId: "A")
        XCTAssertFalse(api.hasPending)
        XCTAssertEqual(api.history.map(\.op), [.register, .intent, .link])
    }

    func testFreshIdentifyUpgradesUnverifiedLinkWithinSameSession() throws {
        try link()
        let session = try XCTUnwrap(engine.view.record?.session?.id)
        let original = try XCTUnwrap(engine.view.record?.confirmed?.key)
        try assertReused()
        try link(jwt, verified: true)
        XCTAssertEqual(engine.view.record?.session?.id, session)
        XCTAssertNotEqual(engine.view.record?.confirmed?.key, original)
        XCTAssertEqual(api.history.map(\.op), [.register, .intent, .link, .intent, .link])
    }

    func testSetterUpgradesOnlyTheCurrentUsersUnverifiedLink() throws {
        try link()
        engine.setJWT(jwt, userId: "B")
        XCTAssertFalse(api.hasPending)
        engine.setJWT(jwt, userId: "A")
        XCTAssertNil(engine.view.record?.confirmed)
        let hold = try answer(.intent)
        let upgraded = try answer(.link)
        XCTAssertEqual(upgraded.fields["intentRequestId"] as? String, hold.key)
        XCTAssertEqual(upgraded.jwt, jwt)
        XCTAssertEqual(engine.view.record?.linkState, .linked(userId: "A", verified: true))
        XCTAssertFalse(api.hasPending)
    }

    func testOffModeNeverStartsAnotherHoldForATriedJWT() throws {
        api.verifiesJWT = false
        try link(jwt)
        try assertReused(jwt)
        let second = "second.payload.signature"
        try link(second)
        for tried in [second, jwt] {
            engine.setJWT(tried, userId: "A")
            engine.trigger()
            try assertReused(tried)
        }
        XCTAssertEqual(engine.view.record?.confirmed?.verified, false)
        XCTAssertEqual(api.history.map(\.op), [.register, .intent, .link, .intent, .link])
        engine.logout()
        try answer(.logout)
        try link()
        api.verifiesJWT = true
        try link(jwt, verified: true)
    }

    func testOnlyExplicitIdentifyChecksDelegateForUntriedUpgradeToken() throws {
        api.verifiesJWT = false
        try link(jwt)
        let provider = Provider()
        provider.initial = jwt
        host.delegate = { provider }
        engine.configure(environment, host: host)
        engine.trigger()
        XCTAssertNil(engine.queue.sync { engine.authRequest })
        try assertReused()
        api.verifiesJWT = true
        provider.initial = "fresh.payload.signature"
        let done = expectation(description: "delegate upgraded link")
        engine.identify("A") { result in
            XCTAssertEqual(result, .linked(verified: true))
            done.fulfill()
        }
        try answer(.intent)
        XCTAssertEqual(try answer(.link).jwt, provider.initial)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(engine.view.record?.confirmed?.verified, true)
        XCTAssertFalse(api.hasPending)
    }

    private final class Provider: HightouchPushAuthDelegate {
        var initial: String?
        var observe: ((HightouchPushAuthFailure) -> Void)?
        var request: ((HightouchPushJWTRequestReason) -> Void)?
        func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String? {
            request?(reason)
            if reason == .rejected(.expired) { return "new.payload.signature" }
            return initial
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
        XCTAssertNil(engine.view.record?.session)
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
        XCTAssertNil(engine.view.record?.inFlight)
        XCTAssertEqual(engine.view.record?.authBlock, .missing)
        engine.trigger()
        engine.configure(environment, host: host)
        engine.observe("1122334455667788", fromOS: false)
        XCTAssertFalse(engine.queue.sync { engine.flight != nil })
        XCTAssertEqual(api.history.filter { $0.op == .link }.count, 2)
    }

    func testProviderRefreshesRejectedLinkForSameSessionIntentAndExplicitSubject() throws {
        let provider = Provider()
        host.delegate = { provider }
        engine.configure(environment, host: host)
        engine.identify(" A ", jwt: jwt)
        let session = try XCTUnwrap(engine.view.record?.session?.id)
        let intent = try answer(.intent)
        let failed = try answer(.link, .failure(code: "jwt_expired", status: 401, retryAfter: nil))
        let retry = try answer(.link)
        XCTAssertEqual(failed.jwt, jwt)
        XCTAssertEqual(engine.view.record?.session?.id, session)
        XCTAssertEqual(retry.fields["intentRequestId"] as? String, intent.key)
        XCTAssertEqual(retry.request.body, failed.request.body)
        XCTAssertEqual(engine.view.record?.confirmed?.key, retry.key)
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
