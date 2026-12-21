import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

final class MobileSafety_Tests: XCTestCase {
    private let invalid = MobileResponse.failure(code: "installation_invalid", status: 401, retryAfter: nil)
    private let occupied = MobileResponse.failure(code: "device_occupied", status: 409, retryAfter: nil)
    private let paused = MobileResponse.failure(code: "operation_paused", status: 503, retryAfter: nil)

    private final class Observer: HightouchPushAuthDelegate {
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
            f.host.delegate = { observer }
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
            XCTAssertNil(f.record?.desired)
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

    func testCredentialLossBeforeFirstRegistrationKeepsLegacyCleanupUntilReEnrollment() throws {
        let f = try RecoveryFixture()
        let observer = Observer()
        let legacy = UUID().uuidString
        try legacy.write(to: f.directory.appendingPathComponent("device-id"), atomically: true, encoding: .utf8)
        f.inputs.cached = "aaaa"
        f.host.delegate = { observer }
        var cleanups = [MobileRecord.Legacy]()
        f.host.cleanup = { _, row in cleanups.append(row) }
        f.launch()
        XCTAssertEqual(f.record?.legacy?.sent, false)
        try f.credentials.delete(f.environment.key)
        f.launch()
        drainCallbacks()
        XCTAssertEqual(observer.resets, [.credentialLost])
        XCTAssertEqual(f.record?.state, .invalidated)
        XCTAssertTrue(cleanups.isEmpty)

        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.register)
        f.launch()
        drainCallbacks()
        XCTAssertEqual(cleanups.map(\.deviceId), [legacy])
        XCTAssertEqual(cleanups.first?.token, "aaaa")
        XCTAssertEqual(f.record?.legacy?.sent, true)
    }

    func testMissingCredentialDuringWipeFailsOnceAndPermitsFreshEnrollment() throws {
        for relaunch in [false, true] {
            let f = try RecoveryFixture()
            let observer = Observer()
            f.host.delegate = { observer }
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
            XCTAssertEqual(try f.records.load(f.environment)?.state, .revoked)
            f.engine.trigger()
            f.launch()
            drainCallbacks()
            XCTAssertEqual(observer.deletions, [.failed("credential_lost")])
            XCTAssertTrue(observer.resets.isEmpty)
            XCTAssertNil(f.engine.view.unavailable)
            XCTAssertEqual(f.record?.state, .revoked)
            XCTAssertEqual(f.record?.deletion, .failed("credential_lost"))
            XCTAssertNil(f.record?.wipe)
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
            f.host.delegate = { observer }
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
            XCTAssertNil(try f.records.load(f.environment))
            XCTAssertEqual(try f.records.index().active, next)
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
            XCTAssertEqual(probe.fields["requestId"] as? String, wipe.key)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.deletion, .pending)
            XCTAssertEqual(f.record?.state, .unconfirmed)
            XCTAssertNotNil(try f.records.load(f.environment)?.wipe)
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
            let intent = try MobileRequest(operation: .intent, fields: ["deviceId": id, "expectedLinkVersion": 2])
            _ = try f.server.apply(.init(request: intent, environment: f.environment,
                                         credential: credential, jwt: nil, reply: { _ in }))
            f.inputs.collection = false
            if barrier == .decommission { f.launch(legacy: true) }
            else { f.engine.logout(wipe: barrier == .wipe) }
            let op: MobileOperation = barrier == .logout ? .logout : .wipe
            let first = try f.answer(op) // 409 stale_link
            let failures: [MobileResponse] = [.ambiguous, .failure(code: "rate_limited", status: 429, retryAfter: 17), paused]
            // Outlast both the conflict budget and the eight-attempt ordinary retry budget.
            for (i, delay) in [2, 17, 8, 16, 32, 60, 60, 60, 60].enumerated() {
                let probe = try f.answer(.state, with: failures[i % failures.count])
                XCTAssertEqual(probe.fields["requestId"] as? String, first.key)
                let saved = try XCTUnwrap(f.records.load(f.environment))
                XCTAssertTrue(saved.blocked.isEmpty)
                if barrier == .logout { XCTAssertNotNil(saved.logout) }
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
                XCTAssertNil(f.record?.logout)
                XCTAssertNotNil(f.record?.guestVersion)
            case .wipe:
                XCTAssertEqual(f.record?.deletion, .confirmed)
                XCTAssertNil(f.server.devices[id])
            case .decommission:
                XCTAssertTrue(f.engine.view.legacy)
                XCTAssertNil(try f.records.index().active)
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
                XCTAssertEqual(try f.records.load(f.environment)?.deletion, .pending)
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
        XCTAssertFalse(f.inFlight)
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
                XCTAssertEqual(probe.fields["requestId"] as? String, first.key)
            }
            let fresh = try f.answer(.register)
            XCTAssertNotEqual(fresh.credential.deviceId, first.credential.deviceId)
            XCTAssertNotEqual(fresh.credential.generation, first.credential.generation)
            XCTAssertEqual(fresh.fields["startLinkIntent"] as? Bool, true)
            try f.answer(.intent)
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
        XCTAssertEqual(f.record?.blocked.values.first, "device_occupied")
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
        XCTAssertEqual(probe.fields["requestId"] as? String, first.key)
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
        XCTAssertEqual(probe.fields["requestId"] as? String, first.key)
        let retry = try f.answer(.token, with: conflict)
        XCTAssertNotEqual(first.key, retry.key)
        XCTAssertEqual(try first.wire.httpBody, try retry.wire.httpBody)
        f.engine.trigger()
        drainCallbacks()
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(reports, ["idempotency_conflict"])
        XCTAssertEqual(f.record?.blocked.values.first, "idempotency_conflict")
        f.engine.observe("cccc", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(f.server.devices[id]?.token, "cccc")
    }

    func testMobileNotEnabledAutomaticallyRetriesAtSixtySeconds() throws {
        for status in [403, 404] {
            let f = try RecoveryFixture()
            f.launch()
            f.engine.observe("aaaa", fromOS: true)
            let error = MobileResponse.failure(code: "mobile_not_enabled", status: status, retryAfter: nil)
            let first = try f.answer(.register, with: error)
            f.advance(59)
            XCTAssertFalse(f.inFlight)
            XCTAssertFalse(f.engine.view.legacy)
            f.advance(1)
            let retry = try f.answer(.register)
            XCTAssertTrue(try retry.sameWrite(as: first))
            XCTAssertEqual(f.record?.state, .confirmed)
        }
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
        XCTAssertTrue(try retry.sameWrite(as: first))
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
        let first = try f.answer(.register, with: paused)
        for delay in [2, 4, 8, 16, 32, 64, 128] {
            f.advance(TimeInterval(delay))
            let retry = try f.answer(.register, with: paused)
            XCTAssertTrue(try retry.sameWrite(as: first))
        }
        f.advance(3600)
        f.engine.observe("aaaa", fromOS: false)
        XCTAssertFalse(f.inFlight)
        f.engine.trigger()
        let resumed = try f.answer(.register)
        XCTAssertTrue(try resumed.sameWrite(as: first))
        XCTAssertEqual(f.record?.state, .confirmed)
    }

    func testBlockedInputGetsOneProbePerLaunchAndResumesOnlyOnChangedSnapshot() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.engine.identify("A")
        try f.answer(.intent, with: .failure(code: "invalid_request", status: 400, retryAfter: nil))
        XCTAssertEqual(f.record?.blocked.values.first, "invalid_request")
        f.launch()
        try f.answer(.state)
        f.engine.configure(f.environment, host: f.host)
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.blocked.values.first, "invalid_request")

        f.server.devices[id]?.paused = true
        f.server.devices[id]?.sequence += 1
        f.launch()
        try f.answer(.state)
        try f.answer(.intent)
        try f.answer(.link)
        XCTAssertEqual(f.record?.blocked.isEmpty, true)
        XCTAssertEqual(f.server.devices[id]?.user, "A")
        XCTAssertEqual(f.operations, [.register, .intent, .state, .state, .intent, .link])
        XCTAssertFalse(f.inFlight)
    }
}
