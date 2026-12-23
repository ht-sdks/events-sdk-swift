import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

final class MobileSafety_Tests: XCTestCase {
    private let invalid = MobileResponse.failure(code: "installation_invalid", status: 401, retryAfter: nil)
    private let occupied = MobileResponse.failure(code: "device_occupied", status: 409, retryAfter: nil)
    private let policyUnavailable = MobileResponse.failure(code: "policy_unavailable", status: 503, retryAfter: nil)

    private final class Observer: HightouchPushInstallationObserver {
        var resets = [HightouchPushInstallationResetReason]()
        var deletions = [HightouchPushDataDeletionStatus]()
        var deletionReported: XCTestExpectation?
        var tokenRequests = 0

        func hightouchPushDidResetInstallation(reason: HightouchPushInstallationResetReason) {
            XCTAssertTrue(Thread.isMainThread)
            resets.append(reason)
        }

        func hightouchPush(didUpdateDataDeletionStatus status: HightouchPushDataDeletionStatus) {
            XCTAssertTrue(Thread.isMainThread)
            deletions.append(status)
            deletionReported?.fulfill()
        }
    }

    private func drainCallbacks() {
        let done = expectation(description: "main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 3)
    }

    func testInvalidationAndWipeDoNotRequestAutomaticReRegistration() throws {
        for wipe in [false, true] {
            let f = try RecoveryFixture()
            let old = try f.register(linked: true)
            // Install the spy after startup, which legitimately requests a token.
            let observer = Observer()
            f.host.installationObserver = { observer }
            f.host.requestToken = { observer.tokenRequests += 1 }
            f.engine.configure(f.environment, host: f.host)
            if wipe {
                f.engine.logout(wipe: true)
                try f.answer(.wipe)
            } else {
                f.engine.observe("bbbb", fromOS: true)
                try f.answer(.token, with: invalid)
            }
            f.engine.trigger()
            f.launch()
            f.engine.observe("aaaa", fromOS: false)
            f.engine.trigger()
            f.advance(3600)
            drainCallbacks()
            XCTAssertEqual(observer.resets, wipe ? [] : [.invalidCredential])
            XCTAssertEqual(observer.deletions, wipe ? [.confirmed] : [])
            XCTAssertEqual(observer.tokenRequests, 0)
            XCTAssertEqual(f.record?.state, wipe ? .revoked : .invalidated)
            XCTAssertNil(f.record?.session)
            XCTAssertNil(try f.credentials.read(f.environment.key))
            XCTAssertFalse(f.inFlight)

            f.engine.observe("bbbb", fromOS: true)
            let fresh = try f.answer(.register)
            XCTAssertNotEqual(fresh.credential.deviceId, old)
            XCTAssertNil(fresh.fields["startLinkIntent"])
            XCTAssertNotNil(f.record?.guestVersion)
            XCTAssertFalse(f.inFlight)
        }
    }

    func testCredentialLossBeforeFirstRegistrationRequiresFreshCallback() throws {
        let f = try RecoveryFixture()
        let observer = Observer()
        f.inputs.cached = "aaaa"
        f.host.installationObserver = { observer }
        f.launch()
        try f.credentials.delete(f.environment.key)
        f.launch()
        drainCallbacks()
        XCTAssertEqual(observer.resets, [.credentialLost])
        XCTAssertEqual(f.record?.state, .invalidated)
        XCTAssertFalse(f.inFlight)
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.register)
        XCTAssertNotNil(f.record?.guestVersion)
    }

    func testMissingCredentialDuringWipeFailsOnceAndPermitsFreshEnrollment() throws {
        for relaunch in [false, true] {
            let f = try RecoveryFixture()
            let observer = Observer()
            f.host.installationObserver = { observer }
            let old = try f.register()
            f.engine.logout(wipe: true)
            try f.answer(.wipe, with: .ambiguous)
            XCTAssertEqual(f.record?.deletion, .pending)
            try f.credentials.delete(f.environment.key)
            let failed = expectation(description: "missing wipe credential reported")
            observer.deletionReported = failed
            if relaunch { f.launch() } else { f.advance(2) }
            wait(for: [failed], timeout: 3)
            XCTAssertNil(f.engine.view.unavailable)
            XCTAssertEqual(try f.records.load()?.state, .revoked)
            f.engine.trigger()
            f.launch()
            drainCallbacks()
            XCTAssertEqual(observer.deletions, [.failed("credential_lost")])
            XCTAssertTrue(observer.resets.isEmpty)
            XCTAssertNil(f.engine.view.unavailable)
            XCTAssertEqual(f.record?.state, .revoked)
            XCTAssertEqual(f.record?.deletion, .failed("credential_lost"))
            XCTAssertEqual(f.record?.wipe, false)
            XCTAssertEqual(f.operations, [.register, .wipe])
            XCTAssertFalse(f.inFlight)

            f.engine.observe("bbbb", fromOS: true)
            let fresh = try f.answer(.register)
            XCTAssertNotEqual(fresh.credential.deviceId, old)
            XCTAssertNotNil(f.record?.guestVersion)
        }
    }

    func testMissingCredentialBeforeOrDuringDecommissionReportsFailureAndReleasesOldEnvironment() throws {
        for missingAtBootstrap in [true, false] {
            let f = try RecoveryFixture()
            let observer = Observer()
            f.host.installationObserver = { observer }
            let old = try f.register()
            let next = try MobileEnvironment(appId: f.environment.appId, region: .awsUsEast2)
            let failed = expectation(description: "failed decommission reported")
            observer.deletionReported = failed
            if missingAtBootstrap { try f.credentials.delete(f.environment.key) }
            f.engine.configure(next, host: f.host)
            if !missingAtBootstrap {
                try f.answer(.wipe, with: .ambiguous)
                XCTAssertEqual(f.engine.view.unavailable, .deletionPending)
                try f.credentials.delete(f.environment.key)
                f.advance(2)
            }
            wait(for: [failed], timeout: 3)
            f.engine.trigger()
            drainCallbacks()
            XCTAssertEqual(observer.deletions, [.failed("credential_lost")])
            XCTAssertNil(f.engine.view.unavailable)
            XCTAssertNotEqual(try f.records.load()?.environment, f.environment)
            XCTAssertEqual(try f.records.load()?.environment, next)
            XCTAssertFalse(f.inFlight)
            f.engine.observe("bbbb", fromOS: true)
            let registration = try f.answer(.register)
            XCTAssertEqual(registration.environment, next)
            XCTAssertNotEqual(registration.credential.deviceId, old)
        }
    }

    func testUnconfirmedWipeProbeCannotReplaceCredentialOrSpinBeforeRecheck() throws {
        for (response, commitsLate) in [(invalid, true), (occupied, false)] {
            let f = try RecoveryFixture()
            f.launch()
            f.engine.observe("aaaa", fromOS: true)
            let registration = try f.server.take(.register)
            f.engine.logout(wipe: true)
            let wipe = try f.answer(.wipe, with: .failure(code: "stale_link", status: 409, retryAfter: nil))
            let probe = try f.answer(.state, with: response)
            XCTAssertNil(probe.fields["requestId"])
            XCTAssertNotNil(wipe.key)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.deletion, .pending)
            XCTAssertEqual(f.record?.state, .unconfirmed)
            XCTAssertEqual(try f.records.load()?.wipe, true)
            if commitsLate { f.launch() }
            f.advance(599)
            f.engine.trigger()
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(try f.credentials.read(f.environment.key), registration.credential)
            if commitsLate { registration.reply(try f.server.apply(registration)) }
            f.advance(1)
            let retry = try f.answer(.wipe)
            XCTAssertEqual(retry.credential, registration.credential)
            XCTAssertEqual(f.record?.deletion, commitsLate ? .confirmed : .noServerRecord)
            XCTAssertTrue(f.server.devices.isEmpty)
            XCTAssertNil(try f.credentials.read(f.environment.key))
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.operations, [.register, .wipe, .state, .wipe])
        }
    }

    func testTransientConflictProbesDoNotExhaustLogoutWipeOrDecommission() throws {
        enum Barrier { case logout, wipe, decommission }
        for barrier in [Barrier.logout, .wipe, .decommission] {
            let f = try RecoveryFixture()
            let id = try f.register(linked: true)
            // A concurrent intent advances the server's link version behind the SDK's back.
            let credential = try XCTUnwrap(f.credentials.read(f.environment.key))
            try f.server.applyCompetingIntent(after: XCTUnwrap(f.server.history.last), expectedLinkVersion: 2)
            f.inputs.collection = false
            if barrier == .decommission { f.launch(legacy: true) }
            else { f.engine.logout(wipe: barrier == .wipe) }
            let op: MobileOperation = barrier == .logout ? .logout : .wipe
            let first = try f.answer(op) // 409 stale_link
            let failures: [MobileResponse] = [.ambiguous, .failure(code: "rate_limited", status: 429, retryAfter: 17), policyUnavailable]
            // Outlast both the conflict budget and the eight-attempt ordinary retry budget.
            for (i, delay) in [2, 17, 8, 16, 32, 60, 60, 60, 60].enumerated() {
                let probe = try f.answer(.state, with: failures[i % failures.count])
                XCTAssertNil(probe.fields["requestId"])
                let saved = try XCTUnwrap(f.records.load())
                XCTAssertTrue(saved.failures.values.compactMap(\.blocked).isEmpty)
                if barrier == .logout { XCTAssertTrue(saved.unlinking) }
                else { XCTAssertEqual(saved.deletion, .pending) }
                XCTAssertEqual(try f.credentials.read(f.environment.key), credential)
                f.advance(TimeInterval(delay - 1))
                XCTAssertFalse(f.inFlight)
                f.advance(1)
            }
            try f.answer(.state)
            let retry = try f.answer(op)
            XCTAssertNotEqual(retry.key, first.key)
            XCTAssertEqual(try retry.wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version"), "3")
            XCTAssertFalse(f.inFlight)
            switch barrier {
            case .logout:
                XCTAssertEqual(f.record?.unlinking, false)
                XCTAssertNotNil(f.record?.guestVersion)
            case .wipe:
                XCTAssertEqual(f.record?.deletion, .confirmed)
                XCTAssertNil(f.server.devices[id])
            case .decommission:
                XCTAssertTrue(f.engine.view.legacy)
                XCTAssertNil(try f.records.load()?.environment)
                XCTAssertNil(f.server.devices[id])
            }
        }
    }

    func testRepeatedStaleLinksThrottleButDoNotBlockDecommission() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.launch(legacy: true)
        for i in 1...3 {
            f.server.devices[id]?.sequence += 1
            f.server.devices[id]?.linkVersion += 1
            try f.answer(.wipe) // The version changed after the DELETE was sent.
            if i == 3 {
                XCTAssertFalse(f.inFlight)
                XCTAssertEqual(try f.records.load()?.deletion, .pending)
                XCTAssertFalse(f.engine.view.legacy)
                f.advance(2)
            }
            try f.answer(.state)
        }
        try f.answer(.wipe)
        XCTAssertNil(f.server.devices[id])
        XCTAssertTrue(f.engine.view.legacy)
    }

    func testOccupiedDeviceAdoptsRegistrationWhenProbeProvesOwnership() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.observe("aaaa", fromOS: true)
        let registration = try f.server.take(.register)
        _ = try f.server.apply(registration)
        registration.reply(occupied)
        let probe = try f.answer(.state)
        XCTAssertEqual(probe.credential, registration.credential)
        XCTAssertEqual(f.record?.state, .confirmed)
        XCTAssertEqual(f.engine.view.deviceId, registration.credential.deviceId)
        // A conflict proves neither the token nor the original request key.
        let update = try f.answer(.token)
        XCTAssertEqual(update.credential, registration.credential)
        XCTAssertFalse(f.inFlight)
    }

    func testMatchingDeviceIDDoesNotAuthorizeAChangedSecret() throws {
        let f = try RecoveryFixture()
        f.launch()
        let current = try XCTUnwrap(f.credentials.read(f.environment.key))
        let altered = InstallationCredential(deviceId: current.deviceId, secret: try InstallationCredential.mint().secret,
                                             createdAt: current.createdAt)
        try f.credentials.update(altered, for: f.environment.key)
        f.engine.observe("aaaa", fromOS: true)
        XCTAssertEqual(f.engine.view.unavailable, .credentialStorage)
        XCTAssertTrue(f.operations.isEmpty)
    }

    func testCollisionReplacesCredentialOnceButRetainsSessionAndJWT() throws {
        for probeResponse: MobileResponse? in [invalid, occupied, nil] {
            let f = try RecoveryFixture()
            f.launch()
            let jwt = "test.payload.signature"
            f.engine.identify("A", jwt: jwt)
            let session = try XCTUnwrap(f.record?.session)
            f.engine.observe("aaaa", fromOS: true)
            let first = try f.answer(.register, with: probeResponse == nil ? invalid : occupied)
            if let probeResponse {
                let probe = try f.answer(.state, with: probeResponse)
                XCTAssertEqual(probe.credential, first.credential)
                XCTAssertNil(probe.fields["requestId"])
            }
            let fresh = try f.answer(.register)
            XCTAssertNotEqual(fresh.credential.deviceId, first.credential.deviceId)
            XCTAssertTrue(fresh.credential.secret != first.credential.secret)
            XCTAssertEqual(fresh.fields["startLinkIntent"] as? Bool, true)
            let link = try f.answer(.link)
            XCTAssertEqual(link.jwt, jwt)
            XCTAssertEqual(f.record?.session?.id, session.id)
            XCTAssertEqual(f.record?.confirmed?.verified, true)
            XCTAssertFalse(f.inFlight)
        }
    }

    func testSecondDeviceCollisionBlocksRegistrationAndReportsIt() throws {
        let f = try RecoveryFixture()
        var reports = [String]()
        f.host.report = { reports.append($0) }
        f.launch()
        f.engine.observe("aaaa", fromOS: true)
        let first = try f.answer(.register, with: occupied)
        try f.answer(.state, with: invalid)
        let second = try f.answer(.register, with: occupied)
        try f.answer(.state, with: occupied)
        f.engine.trigger()
        drainCallbacks()
        XCTAssertNotEqual(first.credential, second.credential)
        XCTAssertEqual(try f.credentials.read(f.environment.key), second.credential)
        XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, "device_occupied")
        XCTAssertEqual(reports, ["device_occupied"])
        XCTAssertFalse(f.inFlight)
    }

    func testRegistrationIdempotencyConflictRekeysAfterNegativeProbeWithoutReplacingCredential() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.observe("aaaa", fromOS: true)
        let conflict = MobileResponse.failure(code: "idempotency_conflict", status: 409, retryAfter: nil)
        let first = try f.answer(.register, with: conflict)
        let probe = try f.answer(.state) // No row exists yet: 401 installation_invalid.
        XCTAssertNil(probe.fields["requestId"])
        let retry = try f.answer(.register)
        XCTAssertNotEqual(retry.key, first.key)
        XCTAssertEqual(retry.credential, first.credential)
        XCTAssertEqual(f.record?.state, .confirmed)
    }

    func testIdempotencyConflictProbesThenRekeysOnlyOnce() throws {
        let f = try RecoveryFixture()
        let conflict = MobileResponse.failure(code: "idempotency_conflict", status: 409, retryAfter: nil)
        var reports = [String]()
        f.host.report = { reports.append($0) }
        let id = try f.register()
        f.engine.observe("bbbb", fromOS: true)
        let first = try f.answer(.token, with: conflict)
        let probe = try f.answer(.state)
        XCTAssertNil(probe.fields["requestId"])
        let retry = try f.answer(.token, with: conflict)
        XCTAssertNotEqual(first.key, retry.key)
        XCTAssertEqual(try first.wire.httpBody, try retry.wire.httpBody)
        try f.answer(.state)
        f.engine.trigger()
        drainCallbacks()
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(reports, ["idempotency_conflict"])
        XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, "idempotency_conflict")
        f.engine.observe("cccc", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(f.server.devices[id]?.token, "cccc")
    }

    func testMobileNotEnabledParksRegistrationUntilNextLaunch() throws {
        for status in [403, 404] {
            let f = try RecoveryFixture()
            f.launch()
            f.engine.observe("aaaa", fromOS: true)
            let error = MobileResponse.failure(code: "mobile_not_enabled", status: status, retryAfter: nil)
            let first = try f.answer(.register, with: error)
            XCTAssertTrue(f.inputs.timers.isEmpty)
            f.advance(86_400)
            f.engine.trigger()
            f.engine.observe("aaaa", fromOS: true)
            XCTAssertFalse(f.inFlight)
            XCTAssertFalse(f.engine.view.legacy)
            f.launch()
            f.engine.observe("aaaa", fromOS: true)
            let retry = try f.answer(.register)
            XCTAssertEqual(try retry.wire.httpBody, try first.wire.httpBody)
            XCTAssertEqual(f.record?.state, .confirmed)
        }
    }

    func testConfigurationErrorDuringReplayKeepsUncertainSignInForLogout() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.identify("A")
        f.engine.observe("aaaa", fromOS: true)
        let original = try f.server.take(.register)
        f.engine.logout()
        try f.answer(.state)
        _ = try f.server.apply(original)
        let retry = try f.answer(.register, with: .failure(code: "mobile_not_enabled", status: 403, retryAfter: nil))
        XCTAssertEqual(retry.key, original.key)
        XCTAssertEqual(f.record?.linkState, .unlinking)
        f.advance(59)
        XCTAssertFalse(f.inFlight)
        f.advance(1)
        try f.answer(.state)
        try f.answer(.logout)
        XCTAssertEqual(f.record?.linkState, .guest)
        XCTAssertFalse(f.inFlight)
    }

    func testBackwardsClockCapsPersistedSafetyFloorWithoutRearming() throws {
        let f = try RecoveryFixture()
        try f.register(linked: true)
        f.engine.logout()
        try f.answer(.logout, with: .failure(code: "rate_limited", status: 429, retryAfter: 120))
        f.inputs.now.addTimeInterval(-7 * 86_400)
        f.launch()
        try f.answer(.state)
        let deadline = f.inputs.now.addingTimeInterval(86_400)
        XCTAssertEqual(f.inputs.timers.last?.0, deadline)
        XCTAssertEqual(try f.records.load()?.floors[.safety], deadline)
        f.advance(86_399)
        XCTAssertFalse(f.inFlight)
        f.advance(1)
        try f.answer(.logout)
        XCTAssertEqual(f.record?.linkState, .guest)
    }

    func testNegativeRegistrationAgeDoesNotExtendRecheckWindow() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.identify("A")
        f.engine.observe("aaaa", fromOS: true)
        _ = try f.server.take(.register)
        f.inputs.now.addTimeInterval(-60)
        f.inputs.collection = false
        f.engine.logout()
        try f.answer(.state)
        XCTAssertNil(f.record?.inFlight)
        XCTAssertFalse(f.inFlight)
        XCTAssertTrue(f.inputs.timers.isEmpty)
    }

    func testMobileNotEnabledKeepsWipeAndRetriesWithCollectionOff() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.inputs.collection = false
        f.engine.logout(wipe: true)
        let first = try f.answer(.wipe, with: .failure(code: "mobile_not_enabled", status: 403, retryAfter: nil))
        f.engine.trigger()
        f.advance(59)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.deletion, .pending)
        XCTAssertEqual(try f.credentials.read(f.environment.key), first.credential)
        f.advance(1)
        let retry = try f.answer(.wipe)
        XCTAssertEqual(try retry.wire.httpBody, try first.wire.httpBody)
        XCTAssertEqual(f.record?.deletion, .confirmed)
        XCTAssertNil(f.server.devices[id])
    }

    func testUnsupportedRegionParksOrdinaryWorkUntilNextLaunch() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token, with: .failure(code: "unsupported_region", status: 400, retryAfter: nil))
        f.advance(3600)
        f.engine.trigger()
        f.engine.observe("bbbb", fromOS: true)
        XCTAssertFalse(f.inFlight)
        XCTAssertFalse(f.engine.view.legacy)
        f.launch()
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(f.server.devices[id]?.token, "bbbb")
    }

    func testOrdinaryWorkParksAfterEightAttemptsUntilTriggered() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.observe("aaaa", fromOS: true)
        let first = try f.answer(.register, with: policyUnavailable)
        for delay in [2, 4, 8, 16, 32, 64, 128] {
            f.advance(TimeInterval(delay))
            let retry = try f.answer(.register, with: policyUnavailable)
            XCTAssertEqual(try retry.wire.httpBody, try first.wire.httpBody)
        }
        f.advance(3600)
        f.engine.observe("aaaa", fromOS: false)
        XCTAssertFalse(f.inFlight)
        f.engine.trigger()
        let resumed = try f.answer(.register)
        XCTAssertEqual(try resumed.wire.httpBody, try first.wire.httpBody)
        XCTAssertEqual(f.record?.state, .confirmed)
    }

    func testBlockedInputGetsOneProbePerLaunchAndResumesOnlyOnChangedSnapshot() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.engine.identify("A")
        try f.answer(.intent, with: .failure(code: "invalid_request", status: 400, retryAfter: nil))
        XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, "invalid_request")
        f.launch()
        try f.answer(.state)
        f.engine.configure(f.environment, host: f.host)
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, "invalid_request")

        f.server.devices[id]?.sequence += 1
        f.launch()
        try f.answer(.state)
        try f.answer(.intent)
        try f.answer(.link)
        XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).isEmpty, true)
        XCTAssertEqual(f.server.devices[id]?.user, "A")
        XCTAssertEqual(f.operations, [.register, .intent, .state, .state, .intent, .link])
        XCTAssertFalse(f.inFlight)
    }
}
