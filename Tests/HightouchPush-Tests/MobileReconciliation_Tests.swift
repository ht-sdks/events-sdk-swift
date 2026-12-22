import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

final class MobileReconciliation_Tests: XCTestCase {
    private let jwt = "first.payload.signature"

    private func beginSignIn(_ f: RecoveryFixture) throws -> MobileTestServer.Call {
        f.launch()
        f.engine.identify("A", jwt: jwt)
        XCTAssertFalse(f.inFlight)
        f.engine.observe("aaaa", fromOS: true)
        let registration = try f.server.take(.register)
        XCTAssertEqual(registration.fields["startLinkIntent"] as? Bool, true)
        XCTAssertNil(registration.jwt)
        XCTAssertNil(f.record?.snapshot)
        XCTAssertNotNil(registration.key)
        XCTAssertEqual(try f.records.load()?.inFlight?.key, registration.key)
        return registration
    }

    private func logout(_ f: RecoveryFixture) {
        f.engine.logout()
        XCTAssertNil(f.record?.session)
        XCTAssertNil(f.record?.guestVersion)
        XCTAssertEqual(f.record?.linkState, .unlinking)
    }

    private func checkProbe(_ probe: MobileTestServer.Call, for registration: MobileTestServer.Call) {
        XCTAssertEqual(probe.credential, registration.credential)
        XCTAssertEqual(probe.fields["requestId"] as? String, registration.key)
    }

    private func finishCancellation(_ f: RecoveryFixture, of registration: MobileTestServer.Call) throws {
        let cancel = try f.answer(.logout)
        XCTAssertEqual(cancel.credential, registration.credential)
        XCTAssertEqual(try cancel.wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version"), "0")
        XCTAssertEqual(try cancel.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"), registration.key)
        XCTAssertEqual(f.record?.guestVersion, 1)
        XCTAssertNil(f.record?.inFlight)
        XCTAssertFalse(f.inFlight)
        let device = try XCTUnwrap(f.server.devices[registration.credential.deviceId])
        XCTAssertEqual(device.linkVersion, 1)
        XCTAssertNil(device.intent)
        XCTAssertNil(device.user)
    }

    func testFirstSignInUsesRegistrationAsIntentEvenWhenReplyLostAcrossLaunch() throws {
        for lostReply in [false, true] {
            let f = try RecoveryFixture()
            let registration = try beginSignIn(f)
            let response = try f.server.apply(registration)
            if lostReply {
                f.launch()
                checkProbe(try f.answer(.state), for: registration)
            } else {
                registration.reply(response)
            }
            let link = try f.server.take(.link)
            XCTAssertEqual(f.record?.snapshot?.linkState, "link_pending")
            XCTAssertEqual(f.record?.snapshot?.intentRequestId, registration.key)
            XCTAssertEqual(f.record?.snapshot?.linkVersion, 0)
            XCTAssertNil(f.record?.guestVersion)
            XCTAssertEqual(link.fields["intentRequestId"] as? String, registration.key)
            XCTAssertEqual(link.fields["expectedLinkVersion"] as? Int, 0)
            XCTAssertEqual(link.fields["userId"] as? String, "A")
            XCTAssertNotEqual(link.key, registration.key)
            XCTAssertEqual(link.jwt, lostReply ? nil : jwt)
            link.reply(try f.server.apply(link))
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.confirmed?.key, link.key)
            XCTAssertEqual(f.record?.linkState, .linked(userId: "A", verified: !lostReply))
            XCTAssertEqual(f.server.devices[registration.credential.deviceId]?.user, "A")
            XCTAssertEqual(f.operations, lostReply ? [.register, .state, .link] : [.register, .link])
        }
    }

    func testLogoutFindsCommittedRegistrationAndIgnoresLateReply() throws {
        let f = try RecoveryFixture()
        let registration = try beginSignIn(f)
        let late = try f.server.apply(registration)
        logout(f)
        checkProbe(try f.answer(.state), for: registration)
        try finishCancellation(f, of: registration)
        registration.reply(late)
        XCTAssertEqual(f.record?.linkState, .guest)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.operations, [.register, .state, .logout])
    }

    func testSwitchBeforeFirstSnapshotDoesNotAdoptPreviousUsersIntentOrJWT() throws {
        let f = try RecoveryFixture()
        let registration = try beginSignIn(f)
        let late = try f.server.apply(registration)
        f.engine.identify("B")
        checkProbe(try f.answer(.state), for: registration)
        registration.reply(late)
        let replacement = try f.answer(.intent)
        XCTAssertNotEqual(replacement.key, registration.key)
        XCTAssertEqual(replacement.fields["expectedLinkVersion"] as? Int, 0)
        let link = try f.answer(.link)
        XCTAssertEqual(link.fields["intentRequestId"] as? String, replacement.key)
        XCTAssertEqual(link.fields["userId"] as? String, "B")
        XCTAssertNil(link.jwt)
        XCTAssertEqual(f.record?.linkState, .linked(userId: "B", verified: false))
        XCTAssertEqual(f.server.devices[registration.credential.deviceId]?.user, "B")
        XCTAssertFalse(f.inFlight)
    }

    func testEarly401CannotTurnAnInterruptedSignInIntoGuestRegistration() throws {
        let f = try RecoveryFixture()
        let registration = try beginSignIn(f)
        logout(f)
        let probe = try f.server.take(.state)
        checkProbe(probe, for: registration)
        let missing = try f.server.apply(probe)
        guard case .failure("installation_invalid", 401, _) = missing else { return XCTFail("Expected no row yet") }
        // The negative read overtakes the cancelled write. Its answer is
        // already stale by the time the SDK receives it.
        let late = try f.server.apply(registration)
        probe.reply(missing)
        let replay = try f.server.take(.register)
        XCTAssertTrue(try replay.sameWrite(as: registration))
        XCTAssertEqual(replay.key, registration.key)
        XCTAssertEqual(replay.fields["startLinkIntent"] as? Bool, true)
        XCTAssertEqual(f.record?.linkState, .unlinking)
        registration.reply(late)
        let duplicate = try f.server.apply(replay)
        guard case .success(let envelope) = duplicate else { return XCTFail("Expected registration receipt") }
        XCTAssertEqual(envelope.outcome, "duplicate")
        replay.reply(duplicate)
        try finishCancellation(f, of: registration)
        XCTAssertEqual(f.operations, [.register, .state, .register, .logout])
    }

    func testTransientRegistrationProbeFailureHonorsRetryAfterAcrossWakeAndRestart() throws {
        let f = try RecoveryFixture()
        let registration = try beginSignIn(f)
        logout(f)
        let transient = MobileResponse.failure(code: "policy_unavailable", status: 503, retryAfter: 60)
        checkProbe(try f.answer(.state, with: transient), for: registration)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.inFlight?.key, registration.key)
        XCTAssertEqual(f.record?.floors[.state], f.inputs.now.addingTimeInterval(60))
        _ = try f.server.apply(registration)
        f.launch()
        f.engine.trigger()
        f.advance(59)
        XCTAssertFalse(f.inFlight)
        XCTAssertFalse(f.server.hasPending)
        XCTAssertEqual(f.record?.linkState, .unlinking)
        f.advance(1)
        checkProbe(try f.answer(.state), for: registration)
        try finishCancellation(f, of: registration)
        XCTAssertEqual(f.operations, [.register, .state, .state, .logout])
    }

    func testCollectionOffNeverReplaysRegistrationAfterNegativeProbe() throws {
        let f = try RecoveryFixture()
        let registration = try beginSignIn(f)
        f.inputs.collection = false
        logout(f)
        checkProbe(try f.answer(.state), for: registration)
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertFalse(f.server.hasPending)
        XCTAssertEqual(f.record?.linkState, .unlinking)
        _ = try f.server.apply(registration)
        f.launch()
        f.advance(60)
        checkProbe(try f.answer(.state), for: registration)
        try finishCancellation(f, of: registration)
        XCTAssertEqual(f.operations, [.register, .state, .state, .logout])
    }

    func testDisabledSDKDefersEvenCancellationButCollectionOffAllowsSafetyOnly() throws {
        let f = try RecoveryFixture()
        let registration = try beginSignIn(f)
        _ = try f.server.apply(registration)
        f.inputs.enabled = false
        logout(f)
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertFalse(f.server.hasPending)
        f.inputs.collection = false
        f.inputs.enabled = true
        f.engine.trigger()
        checkProbe(try f.answer(.state), for: registration)
        try finishCancellation(f, of: registration)
        f.engine.observe("bbbb", fromOS: true)
        f.engine.identify("B")
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertFalse(f.server.hasPending)
        XCTAssertEqual(f.operations, [.register, .state, .logout])
        XCTAssertEqual(f.server.devices[registration.credential.deviceId]?.token, "aaaa")
    }

    func testLogoutRacesDirectLinkAtVersionZero() throws {
        for linkWins in [true, false] {
            let f = try RecoveryFixture()
            let registration = try beginSignIn(f)
            registration.reply(try f.server.apply(registration))
            let link = try f.server.take(.link)
            logout(f)
            if linkWins {
                let late = try f.server.apply(link)
                let stale = try f.answer(.logout)
                try f.answer(.state)
                let retry = try f.answer(.logout)
                XCTAssertNotEqual(stale.key, retry.key)
                XCTAssertEqual(try retry.wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version"), "1")
                link.reply(late)
            } else {
                try finishCancellation(f, of: registration)
                let rejected = try f.server.apply(link)
                guard case .failure("stale_link", 409, _) = rejected else { return XCTFail("Late link applied") }
                link.reply(rejected)
            }
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.guestVersion, linkWins ? 2 : 1)
            XCTAssertNil(f.record?.confirmed)
            XCTAssertNil(f.server.devices[registration.credential.deviceId]?.user)
        }
    }

    func testGuestChoiceSurvivesNoopAndRotationButNotANewGuestSession() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        let topic = mobileID()
        func read() throws -> HightouchPushSubscription {
            var subscription: HightouchPushSubscription?
            f.engine.submit(.init(operation: .guestRead, pkid: nil, topicId: topic, status: nil,
                                  version: nil, jwt: nil)) { if case .loaded(let value) = $0 { subscription = value } }
            try f.answer(.guestRead)
            return try XCTUnwrap(subscription)
        }
        let initial = try read()
        XCTAssertEqual(initial.source, .default)
        var saved: HightouchPushSubscription?
        f.engine.submit(.init(operation: .guestWrite, pkid: nil, topicId: topic, status: .unsubscribed,
                              version: initial.version, jwt: nil)) { if case .saved(let value) = $0 { saved = value } }
        let write = try f.answer(.guestWrite)
        XCTAssertEqual(saved?.source, .explicit)
        XCTAssertEqual(saved?.status, .unsubscribed)
        guard case .failure("stale_consent", 409, _) = try f.server.apply(write) else {
            return XCTFail("An accepted write must spend the displayed version")
        }
        let noop = try MobileRequest(operation: .logout, fields: ["deviceId": id, "expectedLinkVersion": 0])
        let response = try f.server.apply(.init(request: noop, environment: f.environment,
                                                credential: write.credential, jwt: nil, reply: { _ in }))
        guard case .success(let envelope) = response else { return XCTFail("Guest logout failed") }
        XCTAssertEqual(envelope.data["outcome"] as? String, "noop")
        XCTAssertEqual(envelope.snapshot?.stateSeq, 1)
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(try read().status, .unsubscribed)
        f.engine.identify("A")
        try f.answer(.intent)
        try f.answer(.link)
        f.engine.logout()
        try f.answer(.logout)
        let current = try read()
        XCTAssertEqual(current.source, .default)
        XCTAssertEqual(current.status, .subscribed)
        guard case .failure("stale_link", 409, _) = try f.server.apply(write) else {
            return XCTFail("Previous guest session is still writable")
        }
        var fields = write.fields
        fields["expectedLinkVersion"] = try XCTUnwrap(f.record?.guestVersion)
        let stale = try MobileRequest(operation: .guestWrite, fields: fields)
        guard case .failure("stale_consent", 409, _) = try f.server.apply(.init(
            request: stale, environment: f.environment, credential: write.credential, jwt: nil, reply: { _ in }
        )) else { return XCTFail("Previous guest's default version was accepted") }
    }

    func testSeededConvergenceAfterHostChangesAndLostReplies() throws {
        for seed: UInt64 in [17, 91, 64509] {
            var state = seed
            func pick(_ count: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1
                return Int((state >> 32) % UInt64(count))
            }
            let f = try RecoveryFixture()
            let id = try f.register()
            // The model tracks host inputs only. Never derive the target
            // identity or token from a snapshot or the SDK's desired state.
            var user: String?
            var token = "aaaa"
            func changeUser(_ next: String?) {
                user = next
                if let next { f.engine.identify(next) } else { f.engine.logout() }
            }
            for step in 0..<32 {
                let context = "seed \(seed), step \(step)"
                switch pick(6) {
                case 0, 1: changeUser(pick(2) == 0 ? "A" : "B")
                case 2: changeUser(nil)
                case 3:
                    token = token == "aaaa" ? "bbbb" : "aaaa"
                    f.engine.observe(token, fromOS: true)
                case 4: f.launch()
                default: f.engine.trigger()
                }
                if f.inFlight {
                    let call = try f.server.take()
                    let response = try f.server.apply(call)
                    switch pick(4) {
                    case 0: f.launch() // committed, no reply
                    case 1:
                        changeUser(user == "A" ? nil : "A")
                        call.reply(response) // superseded reply
                    case 2:
                        call.reply(.ambiguous)
                        f.advance(60)
                    default: call.reply(response)
                    }
                }
                try f.drain()
                // A relaunch can require a fresh OS callback to finish a rotation.
                f.engine.observe(token, fromOS: true)
                try f.drain()
                let remote = try XCTUnwrap(f.server.devices[id], context)
                let record = try XCTUnwrap(f.record, context)
                XCTAssertFalse(f.server.hasPending, context)
                XCTAssertEqual(f.server.devices.count, 1, context)
                XCTAssertEqual(remote.user, user, context)
                XCTAssertEqual(remote.token, token, context)
                XCTAssertEqual(record.session?.userId, user, context)
                XCTAssertEqual(record.acknowledged?.version, remote.tokenVersion, context)
                XCTAssertEqual(record.acknowledged?.hash, mobileHash(Data(token.utf8)), context)
                XCTAssertEqual(record.snapshot?.stateSeq, remote.sequence, context)
                XCTAssertEqual(record.snapshot?.linkVersion, remote.linkVersion, context)
                XCTAssertEqual(record.confirmed?.key, remote.link, context)
                XCTAssertEqual(record.linkState, user.map { .linked(userId: $0, verified: false) } ?? .guest, context)
                XCTAssertNil(record.inFlight, context)
                if user == nil { XCTAssertNil(remote.intent, context) }
            }
        }
    }
}
