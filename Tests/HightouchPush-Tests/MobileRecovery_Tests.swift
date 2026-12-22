import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

extension MobileTestServer {
    func applyCompetingIntent(after call: Call, expectedLinkVersion: Int) throws {
        let request = try MobileRequest(.intent(.init(deviceId: call.credential.deviceId,
                                                       expectedLinkVersion: expectedLinkVersion)))
        _ = try apply(.init(request: request, environment: call.environment,
                            credential: call.credential, jwt: nil, reply: { _ in }))
    }
}

final class RecoveryFixture {
    final class Inputs {
        var enabled = true
        var collection = true
        var cached: String?
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var timers = [(Date, () -> Void)]()
        var boundary = 0
        var crashAt: Int?
        var crashed = false

        func check(_ after: Bool) throws {
            if crashed { throw CocoaError(.fileWriteNoPermission) }
            boundary += 1
            XCTAssertEqual(after, boundary.isMultiple(of: 2))
            if boundary == crashAt { crashed = true }
            if crashed { throw CocoaError(.fileWriteNoPermission) }
        }
    }

    let environment = try! MobileEnvironment(appId: mobileID(), region: .awsUsEast1)
    let credentials = InMemoryInstallationStore()
    let server = MobileTestServer()
    let inputs = Inputs()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(mobileID())
    let records: MobileRecordStore
    var host: MobileHost
    var engine: MobileSyncEngine!
    var restartFacade: ((RecoveryFixture) throws -> Void)?
    var interruptedAt: Int?

    init() throws {
        let directory = self.directory, inputs = self.inputs
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var store = MobileRecordStore { directory }
        store.boundary = inputs.check
        records = store
        host = MobileHost(gate: { MobileGate(enabled: inputs.enabled, collection: inputs.collection) },
                          cachedToken: { inputs.cached }, interval: 3600)
    }

    deinit {
        engine?.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    func makeRuntime(store: InstallationStoring? = nil) -> MobileRuntime {
        inputs.timers.removeAll()
        return MobileRuntime(records: records, credentials: store ?? credentials, client: server,
                             now: { [inputs] in inputs.now },
                             metadata: { DeviceMetadata(fields: ["locale": "en_US"]) },
                             jitter: { 1 }, delay: { [inputs] seconds, action in
                                 inputs.timers.append((inputs.now.addingTimeInterval(seconds), action))
                             })
    }

    func launch(legacy: Bool = false, store: InstallationStoring? = nil, destination: MobileEnvironment? = nil) {
        engine?.stop()
        engine = MobileSyncEngine(runtime: makeRuntime(store: store), host: host)
        engine.configure(legacy ? nil : (destination ?? environment), host: host)
    }

    // Drain the engine queue after each scripted result, before changing inputs.
    var inFlight: Bool { engine.queue.sync { engine.flight != nil } }
    var record: MobileRecord? { engine.queue.sync { engine.view.record } }
    var operations: [MobileOperation] { server.history.map(\.op) }

    func advance(_ seconds: TimeInterval) {
        engine.queue.sync {
            inputs.now.addTimeInterval(seconds)
            let due = inputs.timers.filter { $0.0 <= inputs.now }
            inputs.timers.removeAll { $0.0 <= inputs.now }
            due.forEach { $0.1() }
        }
        engine.queue.sync {}
    }

    @discardableResult
    func answer(_ op: MobileOperation? = nil, with response: MobileResponse? = nil,
                file: StaticString = #filePath, line: UInt = #line) throws -> MobileTestServer.Call {
        let call = try server.take(op, file: file, line: line)
        call.reply(try response ?? server.apply(call))
        engine.queue.sync {}
        return call
    }

    func drain() throws {
        for _ in 0..<12 {
            guard inFlight else { return }
            try answer()
        }
        XCTFail("Did not settle: \(operations)")
    }

    @discardableResult
    func register(linked: Bool = false) throws -> String {
        launch()
        engine.observe("aaaa", fromOS: true)
        let registration = try answer(.register)
        if linked {
            engine.identify("A")
            try answer(.intent)
            try answer(.link)
        }
        return registration.credential.deviceId
    }
}

final class MobileRecovery_Tests: XCTestCase {
    func testBootstrapAndReusedIdentifyEachCommitOnlyOnce() throws {
        let f = try RecoveryFixture()
        f.launch()
        XCTAssertEqual(f.inputs.boundary, 2, "One before/after rename pair")
        f.engine.identify("A", jwt: "test.payload.signature")
        f.engine.observe("aaaa", fromOS: true)
        try f.answer(.register)
        try f.answer(.link)
        XCTAssertEqual(f.record?.confirmed?.verified, true)
        let before = f.inputs.boundary
        f.engine.identify("A")
        XCTAssertEqual(f.inputs.boundary - before, 2)
        XCTAssertFalse(f.inFlight)
    }

    func testTimedOutLinkCannotReplayAfterLogout() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.engine.identify("A")
        try f.answer(.intent)
        let late = try f.answer(.link, with: .ambiguous)
        f.engine.logout()
        try f.answer(.logout)
        guard case .failure("stale_link", 409, _) = try f.server.apply(late) else {
            return XCTFail("Late link wasn't fenced by logout")
        }
        f.launch()
        f.advance(60)
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.snapshot?.linkState, .guest)
        XCTAssertNil(f.record?.session)
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertEqual(f.operations.filter { $0 == .link }.count, 1)
    }

    func testGuestCancelSurvivesRelaunchAndCompletesFromNoopReceipt() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.engine.identify("A")
        let intent = try f.server.take(.intent)
        f.inputs.collection = false
        f.engine.logout()
        XCTAssertEqual(try f.records.load()?.inFlight?.key, intent.key)
        try f.answer(.state)
        let cancel = try f.server.take(.logout)
        XCTAssertEqual(try cancel.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"), intent.key)
        _ = try f.server.apply(cancel) // response lost, no change to stateSeq
        f.launch()
        let probe = try f.answer(.state)
        XCTAssertEqual(probe.fields["requestId"] as? String, cancel.key)
        XCTAssertEqual(f.record?.unlinking, false)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.server.devices[id]?.sequence, 1)
        guard case .failure("stale_link", 409, _) = try f.server.apply(intent) else {
            return XCTFail("A late intent must not attach after the guest cancel")
        }
    }

    func testIntentWinsRaceAndStaleCancelIsReplacedAtCurrentVersion() throws {
        for superseded in [false, true] {
            let f = try RecoveryFixture()
            let id = try f.register()
            f.engine.identify("A")
            let intent = try f.server.take(.intent)
            f.engine.logout()
            try f.answer(.state)
            let cancel = try f.server.take(.logout)
            XCTAssertEqual(try cancel.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"), intent.key)
            let late = try f.server.apply(intent)
            if superseded {
                try f.server.applyCompetingIntent(after: intent, expectedLinkVersion: 1)
            }
            let current = try XCTUnwrap(f.server.devices[id]?.intent)
            cancel.reply(try f.server.apply(cancel)) // stale_link
            try f.answer(.state)
            let unlink = try f.answer(.logout)
            XCTAssertNotEqual(cancel.key, unlink.key)
            XCTAssertEqual(try unlink.wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version"), superseded ? "2" : "1")
            XCTAssertEqual(try unlink.wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"), current)
            intent.reply(late)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.unlinking, false)
            XCTAssertEqual(f.record?.snapshot?.linkState, .guest)
            XCTAssertNil(f.server.devices[id]?.intent)
        }
    }

    private final class AuthObserver: HightouchPushAuthDelegate {
        var failures = [HightouchPushAuthNotice]()
        func hightouchPush(didReceiveAuthenticationNotice failure: HightouchPushAuthNotice) { failures.append(failure) }
    }

    func testCommittedLinkWithLostReplyAndExpiredJWTUsesReceiptBeforeReportingFailure() throws {
        for commitAfterProbe in [false, true] {
            let f = try RecoveryFixture()
            let observer = AuthObserver()
            f.host.delegate = { observer }
            let id = try f.register()
            f.engine.identify("A", jwt: "test.payload.signature")
            try f.answer(.intent)
            let link = try f.server.take(.link)
            XCTAssertNotNil(link.jwt)
            if !commitAfterProbe {
                _ = try f.server.apply(link)
                f.server.expiredJWT = link.jwt
            }
            link.reply(.ambiguous)
            f.advance(2)
            let probe = try f.answer(.state)
            XCTAssertEqual(probe.fields["requestId"] as? String, link.key)
            if commitAfterProbe {
                // The first send commits after the state read. The server authorizes
                // the replay before looking up its receipt, so it answers jwt_expired.
                _ = try f.server.apply(link)
                f.server.expiredJWT = link.jwt
                let replay = try f.answer(.link)
                XCTAssertTrue(try replay.sameWrite(as: link))
                XCTAssertEqual(replay.jwt, link.jwt)
                let second = try f.answer(.state)
                XCTAssertEqual(second.fields["requestId"] as? String, link.key)
            }
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.confirmed?.key, link.key)
            XCTAssertEqual(f.record?.confirmed?.verified, true)
            XCTAssertNil(f.record?.authBlock)
            XCTAssertEqual(f.server.devices[id]?.user, "A")
            let delivered = expectation(description: "main queue drained")
            DispatchQueue.main.async { delivered.fulfill() }
            wait(for: [delivered], timeout: 3)
            XCTAssertTrue(observer.failures.isEmpty)
        }
    }

    func testJournaledRegistrationProbes401AndWaitsForOSBeforeExactReplay() throws {
        let f = try RecoveryFixture()
        f.launch()
        f.engine.observe("aaaa", fromOS: true)
        let first = try f.server.take(.register)
        XCTAssertEqual(try f.records.load()?.inFlight?.key, first.key)
        f.inputs.cached = "aaaa"
        f.launch()
        let probe = try f.answer(.state)
        XCTAssertEqual(probe.fields["requestId"] as? String, first.key)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.state, .unconfirmed)
        f.engine.observe("aaaa", fromOS: true)
        let replay = try f.answer(.register)
        XCTAssertEqual(replay.credential, first.credential)
        XCTAssertTrue(try replay.sameWrite(as: first))
        XCTAssertEqual(f.record?.state, .confirmed)
        XCTAssertFalse(f.inFlight)
    }

    func testWipeInDoubtRegistrationRechecksAfterTenMinutesWithoutRegisteringAgain() throws {
        for commitsLate in [false, true] {
            let f = try RecoveryFixture()
            f.launch()
            f.engine.observe("aaaa", fromOS: true)
            let registration = try f.server.take(.register)
            f.inputs.collection = false
            f.engine.logout(wipe: true)
            let first = try f.answer(.wipe)
            XCTAssertEqual(try first.wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version"), "0")
            XCTAssertEqual(f.record?.deletion, .pending)
            f.launch()
            f.advance(599)
            f.inputs.collection = true
            f.engine.observe("bbbb", fromOS: true)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(try f.credentials.read(f.environment.key), registration.credential)
            if commitsLate { registration.reply(try f.server.apply(registration)) }
            f.advance(1)
            let retry = try f.answer(.wipe)
            XCTAssertTrue(try retry.sameWrite(as: first))
            XCTAssertEqual(f.record?.deletion, commitsLate ? .confirmed : .noServerRecord)
            XCTAssertNil(try f.credentials.read(f.environment.key))
            XCTAssertTrue(f.server.devices.isEmpty)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.operations, [.register, .wipe, .wipe])
        }
    }

    func testLostWipeResponseReplaysExactDeleteForDuplicateReceiptBeforeQueuedLogin() throws {
        let f = try RecoveryFixture()
        let old = try f.register(linked: true)
        f.inputs.collection = false
        f.engine.logout(wipe: true)
        let wipe = try f.server.take(.wipe)
        _ = try f.server.apply(wipe)
        f.inputs.collection = true
        f.engine.identify("B")
        f.launch()
        let replay = try f.server.take(.wipe)
        XCTAssertTrue(try replay.sameWrite(as: wipe))
        let response = try f.server.apply(replay)
        guard case .success(let envelope) = response else { return XCTFail("Expected wipe receipt") }
        XCTAssertEqual(envelope.outcome, .duplicate)
        replay.reply(response)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.deletion, .confirmed)
        XCTAssertNil(try f.credentials.read(f.environment.key))
        f.engine.observe("bbbb", fromOS: true)
        let fresh = try f.answer(.register)
        XCTAssertNotEqual(fresh.credential.deviceId, old)
        XCTAssertEqual(fresh.fields["startLinkIntent"] as? Bool, true)
        try f.answer(.link)
        XCTAssertEqual(f.server.devices[fresh.credential.deviceId]?.user, "B")
    }

    func testUnchangedStaleTokenAndLinkStopAfterThreeConflicts() throws {
        for op in [MobileOperation.token, .intent, .link] {
            let f = try RecoveryFixture()
            let id = try f.register()
            let code = op == .token ? "stale_token" : "stale_link"
            if op == .token { f.engine.observe("bbbb", fromOS: true) }
            else { f.engine.identify("A") }
            if op == .link { try f.answer(.intent) }
            var keys = Set<String>()
            for i in 1...3 {
                let failed = try f.answer(op, with: .failure(code: code, status: 409, retryAfter: nil))
                keys.insert(try XCTUnwrap(failed.key))
                if i < 3 || f.inFlight { try f.answer(.state) }
            }
            f.engine.trigger()
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(keys.count, 3)
            XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, code)
            XCTAssertEqual(f.server.devices[id]?.sequence, op == .link ? 2 : 1)
        }
    }

    func testBadMetadataIsOmittedOnceThenInputIsBlocked() throws {
        for op in [MobileOperation.register, .token] {
            let f = try RecoveryFixture()
            if op == .token { try f.register() } else { f.launch() }
            f.engine.observe("bbbb", fromOS: true)
            let bad = MobileResponse.failure(code: "invalid_request", status: 400, retryAfter: nil)
            let first = try f.answer(op, with: bad)
            let fallback = try f.answer(op, with: bad)
            XCTAssertNotNil(first.fields["metadata"])
            XCTAssertNil(fallback.fields["metadata"])
            XCTAssertNotEqual(first.key, fallback.key)
            f.engine.trigger()
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, "invalid_request")
            f.engine.observe("cccc", fromOS: true)
            let changed = try f.answer(op)
            XCTAssertNotNil(changed.fields["metadata"])
            XCTAssertFalse(f.inFlight)
        }
    }

    func testOccupiedTokenStopsEvenIfOSRedeliversItAndNeverReplacesInstallation() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        for _ in 0..<3 {
            f.engine.observe("bbbb", fromOS: true)
            try f.answer(.token, with: .failure(code: "token_occupied", status: 409, retryAfter: nil))
            try f.answer(.state)
            XCTAssertFalse(f.inFlight)
        }
        f.engine.observe("bbbb", fromOS: true)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.failures.values.compactMap(\.blocked).first, "token_occupied")
        XCTAssertEqual(f.operations, [.register, .token, .state, .token, .state, .token, .state])
        XCTAssertEqual(f.engine.view.deviceId, id)
        XCTAssertEqual(f.server.devices[id]?.token, "aaaa")
        f.engine.observe("cccc", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(f.server.devices[id]?.token, "cccc")
    }

    func testReconfigureFencesLateResponsesAndDecommissionsBeforeChangingRegion() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        f.engine.observe("bbbb", fromOS: true)
        let old = try f.server.take(.token)
        let result = try f.server.apply(old)
        f.engine.configure(f.environment, host: f.host)
        let probe = try f.server.take(.state)
        old.reply(result)
        XCTAssertEqual(f.record?.acknowledged?.version, 1)
        probe.reply(try f.server.apply(probe))
        XCTAssertEqual(f.record?.acknowledged?.version, 2)

        f.engine.identify("A")
        let intent = try f.server.take(.intent)
        let late = try f.server.apply(intent)
        let next = try MobileEnvironment(appId: f.environment.appId, region: .awsUsEast2)
        f.engine.configure(next, host: f.host)
        XCTAssertNil(f.engine.view.deviceId)
        XCTAssertNil(try f.credentials.read(next.key))
        XCTAssertEqual(try f.records.load()?.environment, f.environment)
        // The intent advanced the old link version while the client still had 0.
        try f.drain()
        XCTAssertEqual(f.operations.last, .wipe)
        XCTAssertTrue(f.server.history.allSatisfy { $0.environment == f.environment })
        XCTAssertNil(f.server.devices[id])
        XCTAssertNotEqual(try f.records.load()?.environment, f.environment)
        XCTAssertNil(try f.credentials.read(f.environment.key))
        XCTAssertEqual(try f.records.load()?.environment, next)
        intent.reply(late)
        XCTAssertNil(f.record?.intent)
        XCTAssertNil(f.record?.session)
        XCTAssertFalse(f.inFlight)
        f.engine.observe("bbbb", fromOS: true)
        let fresh = try f.answer(.register)
        XCTAssertEqual(fresh.environment, next)
        XCTAssertNotEqual(fresh.credential.deviceId, id)
    }

    func testRestoredTokenCannotClaimAnInstallationOrSeedASession() throws {
        let f = try RecoveryFixture()
        f.inputs.cached = "aaaa"
        f.launch()
        f.engine.observe("aaaa", fromOS: false)
        f.engine.trigger()
        XCTAssertFalse(f.inFlight)
        XCTAssertNil(f.record?.session)
        XCTAssertNil(f.record?.observed?.launch)
        f.engine.observe("bbbb", fromOS: true)
        let registration = try f.answer(.register)
        XCTAssertEqual(registration.fields["token"] as? String, "bbbb")
        XCTAssertNil(registration.fields["startLinkIntent"])
        XCTAssertNotNil(f.record?.guestVersion)
        XCTAssertFalse(f.inFlight)
    }

    struct DeniedStore: InstallationStoring {
        func read(_ key: String) throws -> InstallationCredential? { nil }
        func add(_ credential: InstallationCredential, for key: String) throws { throw InstallationStoreError.inaccessible }
        func update(_ credential: InstallationCredential, for key: String) throws { XCTFail("Unexpected replacement") }
        func delete(_ key: String) throws { XCTFail("Unexpected deletion") }
    }

    func testCredentialAndRecordWriteFailuresNeverPublishOrSendAnUncommittedInstallation() throws {
        for denyCredentials in [true, false] {
            let f = try RecoveryFixture()
            if !denyCredentials { f.inputs.crashAt = 1 }
            f.launch(store: denyCredentials ? DeniedStore() : nil)
            f.engine.observe("aaaa", fromOS: true)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.engine.view.unavailable, .credentialStorage)
            XCTAssertNil(f.engine.view.deviceId)
            XCTAssertNotEqual(try f.records.load()?.environment, f.environment)
            // The Keychain precedes the ownership marker. A failed record write
            // may leave an orphan; it must never be used for registration.
            let orphan = try f.credentials.read(f.environment.key)
            if denyCredentials { XCTAssertNil(orphan) }
            else { XCTAssertNotNil(orphan) }
            f.inputs.crashed = false
            f.inputs.crashAt = nil
            f.inputs.boundary = 0
            f.launch()
            XCTAssertFalse(f.inFlight)
            f.engine.observe("aaaa", fromOS: true)
            let fresh = try f.answer(.register)
            XCTAssertNotEqual(fresh.credential, orphan)
        }
    }

    func testRemovingRegionAcrossLaunchesCannotEnableLegacyUntilWipeIsAcknowledged() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.inputs.collection = false
        f.inputs.enabled = false
        f.launch(legacy: true)
        XCTAssertFalse(f.engine.view.legacy)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(try f.records.load()?.wipe, true)
        f.inputs.enabled = true
        f.engine.trigger()
        let wipe = try f.server.take(.wipe)
        XCTAssertEqual(wipe.environment, f.environment)
        _ = try f.server.apply(wipe)
        f.launch(legacy: true)
        XCTAssertFalse(f.engine.view.legacy)
        XCTAssertNotNil(try f.credentials.read(f.environment.key))
        let replay = try f.answer(.wipe)
        XCTAssertTrue(try replay.sameWrite(as: wipe))
        XCTAssertTrue(f.engine.view.legacy)
        XCTAssertNil(try f.records.load()?.environment)
        XCTAssertNil(try f.credentials.read(f.environment.key))
        XCTAssertNil(f.server.devices[id])
    }

    func testSwitchWithCollectionOffUnlinksPreviousUserBeforeResumingSignIn() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.inputs.collection = false
        f.engine.identify("B")
        try f.settle([.logout])
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertEqual(try f.records.load()?.session?.userId, "B")
        XCTAssertFalse(f.inFlight)

        f.inputs.collection = true
        f.engine.trigger()
        try f.answer(.intent)
        try f.answer(.link)
        XCTAssertEqual(f.server.devices[id]?.user, "B")
    }

    func testRejectedLogoutDoesNotBlockLogoutAtANewLinkVersion() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.inputs.collection = false
        f.engine.identify("B")
        try f.answer(.logout, with: .failure(code: "invalid_request", status: 400, retryAfter: nil))
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.server.devices[id]?.user, "A")

        f.inputs.collection = true
        f.engine.trigger()
        try f.answer(.intent)
        try f.answer(.link)
        XCTAssertEqual(f.server.devices[id]?.user, "B")

        f.inputs.collection = false
        f.engine.identify("C")
        try f.answer(.logout)
        f.launch()
        try f.settle([.state])
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertEqual(f.record?.session?.userId, "C")
    }

    func testSwitchWithCollectionOffUnlinksDuringTokenRecoveryBackoff() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.engine.observe("bbbb", fromOS: true)
        let token = try f.server.take(.token)
        _ = try f.server.apply(token)
        token.reply(.ambiguous)
        f.advance(2)
        try f.answer(.state, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))

        f.inputs.collection = false
        f.engine.identify("B")
        try f.answer(.logout)
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertEqual(f.server.devices[id]?.token, "bbbb")
        XCTAssertEqual(f.record?.session?.userId, "B")
        XCTAssertFalse(f.inFlight)
    }

    func testSameUserJWTUpgradeWithCollectionOffKeepsExistingAssociation() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.inputs.collection = false
        f.engine.setJWT("fresh.payload.signature", userId: "A")
        XCTAssertNil(f.record?.confirmed)
        XCTAssertFalse(f.inFlight)
        f.launch()
        XCTAssertFalse(f.server.hasPending)
        XCTAssertEqual(f.server.devices[id]?.user, "A")
    }

    func testDisablingCollectionDuringRateLimitedSwitchUnlinksPreviousUser() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.engine.identify("B")
        try f.answer(.intent, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))
        XCTAssertEqual(f.server.devices[id]?.user, "A")
        XCTAssertFalse(f.inFlight)

        f.inputs.collection = false
        f.engine.trigger()
        try f.answer(.logout)
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertEqual(try f.records.load()?.session?.userId, "B")
        f.advance(60)
        XCTAssertFalse(f.inFlight)

        f.inputs.collection = true
        f.engine.trigger()
        try f.answer(.intent)
        try f.answer(.link)
        XCTAssertEqual(f.server.devices[id]?.user, "B")
    }

    func testDisablingCollectionWhileSwitchIntentCommitsDefersOnlyTheLink() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.engine.identify("B")
        f.inputs.collection = false
        f.engine.trigger()
        let intent = try f.answer(.intent)
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertFalse(f.inFlight)

        f.launch()
        XCTAssertFalse(f.inFlight)
        f.inputs.collection = true
        f.engine.trigger()
        let link = try f.answer(.link)
        XCTAssertEqual(link.fields["intentRequestId"] as? String, intent.key)
        XCTAssertEqual(f.server.devices[id]?.user, "B")
    }

    func testSwitchWithCollectionOffRecoversCommittedLogoutBeforeLinkingNewUser() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.inputs.collection = false
        f.engine.identify("B")
        let logout = try f.server.take(.logout)
        _ = try f.server.apply(logout)
        f.launch()
        let probe = try f.answer(.state)
        XCTAssertEqual(probe.fields["requestId"] as? String, logout.key)
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.session?.userId, "B")

        f.inputs.collection = true
        f.engine.trigger()
        try f.answer(.intent)
        try f.answer(.link)
        XCTAssertEqual(f.server.devices[id]?.user, "B")
        XCTAssertFalse(f.inFlight)
    }

    func testSignInWithCollectionOffPreservesRateLimitedLogoutAcrossRestart() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.inputs.collection = false
        f.engine.logout()
        try f.answer(.logout, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))
        f.engine.identify("B")
        XCTAssertEqual(try f.records.load()?.session?.userId, "B")
        f.launch()
        try f.settle([.state])
        f.advance(59)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.server.devices[id]?.user, "A")
        f.advance(1)
        try f.settle([.logout])
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertEqual(f.record?.session?.userId, "B")
        XCTAssertFalse(f.inFlight)
    }

    func testCollectionOffAndSDKDisabledGateOrdinaryWorkButOnlyDisabledDefersSafety() throws {
        for disabled in [true, false] {
            let f = try RecoveryFixture()
            f.inputs.enabled = !disabled
            f.inputs.collection = disabled
            f.launch()
            f.engine.identify("A")
            f.engine.observe("aaaa", fromOS: true)
            XCTAssertFalse(f.inFlight)
            f.inputs.enabled = true
            f.inputs.collection = true
            f.engine.trigger()
            try f.answer(.register)
            try f.answer(.link)
            f.inputs.enabled = !disabled
            f.inputs.collection = disabled
            f.engine.observe("bbbb", fromOS: true)
            f.engine.identify("A")
            XCTAssertFalse(f.inFlight)
            f.engine.logout()
            XCTAssertEqual(f.inFlight, !disabled)
            if disabled {
                f.inputs.enabled = true
                f.inputs.collection = false
                f.engine.trigger()
            }
            try f.answer(.logout)
            XCTAssertFalse(f.inFlight)
            XCTAssertEqual(f.record?.snapshot?.linkState, .guest)
            f.inputs.enabled = !disabled
            f.engine.logout(wipe: true)
            XCTAssertEqual(f.inFlight, !disabled)
            if disabled {
                f.inputs.enabled = true
                f.engine.trigger()
            }
            try f.answer(.wipe)
            XCTAssertEqual(f.record?.deletion, .confirmed)
            XCTAssertTrue(f.server.devices.isEmpty)
        }
    }

    func testCollectionOffDefersBlockedInputProbeButPermitsGuestUnsubscribeProbe() throws {
        let f = try RecoveryFixture()
        try f.register()
        let topic = mobileID()
        let done = expectation(description: "stale guest version rejected")
        f.engine.submit(.guestRead(topicId: topic)) { result in
            guard case .loaded(let value) = result else { return XCTFail("Expected a version") }
            f.engine.submit(.guestWrite(topicId: topic, status: .unsubscribed, version: value.choice.version)) { result in
                XCTAssertEqual(result, .notGuest)
                done.fulfill()
            }
        }
        let read = try f.server.take(.guestRead)
        f.inputs.collection = false
        read.reply(.preference("v1", status: .subscribed, source: .default))
        try f.answer(.guestWrite, with: .failure(code: "stale_link", status: 409, retryAfter: nil))
        try f.answer(.state)
        wait(for: [done], timeout: 3)
        var saved = try XCTUnwrap(f.record)
        saved.failures[.token] = .init(input: "blocked", blocked: "invalid_request")
        try f.records.save(saved)
        f.launch()
        XCTAssertFalse(f.inFlight)
        f.inputs.collection = true
        f.engine.trigger()
        try f.answer(.state)
        XCTAssertFalse(f.inFlight)
    }

    func testCollectionOffAllowsUnsubscribeAndVersionReadButDisabledAllowsNeither() throws {
        let f = try RecoveryFixture()
        try f.register()
        let topic = mobileID()
        let results = expectation(description: "every consent request settles")
        results.expectedFulfillmentCount = 5
        func submit(_ choice: HightouchPushSubscriptionStatus?, expected: HightouchPushSubscriptionResult) {
            let jwt = "test.payload.signature"
            let request = choice.map {
                ConsentRequest.profileWrite(profileId: "A", topicId: topic, status: $0,
                                            version: .init(external: "v1"), jwt: jwt)
            } ?? .prepare(profileId: "A", topicId: topic, jwt: jwt)
            f.engine.submit(request) { result in
                XCTAssertEqual(result, expected)
                results.fulfill()
            }
            f.engine.queue.sync {}
        }
        f.inputs.enabled = false
        submit(nil, expected: .unavailable(.sdkDisabled))
        submit(.unsubscribed, expected: .unavailable(.sdkDisabled))
        XCTAssertFalse(f.inFlight)
        f.inputs.enabled = true
        f.inputs.collection = false
        submit(.subscribed, expected: .unavailable(.dataCollectionDisabled))
        XCTAssertFalse(f.inFlight)
        let forbidden = MobileResponse.failure(code: "forbidden", status: 403, retryAfter: nil)
        submit(nil, expected: .rejected("forbidden"))
        let read = try f.answer(.profileRead, with: forbidden)
        XCTAssertEqual(read.fields["intentOnly"] as? Bool, true)
        submit(.unsubscribed, expected: .rejected("forbidden"))
        let unsubscribe = try f.answer(.profileWrite, with: forbidden)
        XCTAssertEqual(unsubscribe.fields["consentStatus"] as? String, "unsubscribed")
        wait(for: [results], timeout: 3)
        XCTAssertFalse(f.inFlight)
    }

    func testInvalidProviderNeedsNewOSTokenAndHeartbeatCannotReviveIt() throws {
        let f = try RecoveryFixture()
        let id = try f.register()
        let requested = expectation(description: "fresh token requested after provider rejection")
        f.host.requestToken = { requested.fulfill() }
        f.engine.configure(f.environment, host: f.host)
        f.server.devices[id]?.provider = "invalid"
        f.advance(3600)
        f.engine.trigger()
        try f.answer(.token)
        wait(for: [requested], timeout: 3)
        XCTAssertEqual(f.record?.snapshot?.providerStatus, .invalid)
        f.engine.observe("aaaa", fromOS: true)
        XCTAssertFalse(f.inFlight)
        XCTAssertEqual(f.record?.snapshot?.providerStatus, .invalid)
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token)
        XCTAssertEqual(f.record?.snapshot?.providerStatus, .active)
        XCTAssertEqual(f.record?.acknowledged?.version, 2)
    }

    func testStandardFloorDoesNotDelayLogoutEvenWithAmbiguousIntent() throws {
        let f = try RecoveryFixture()
        let id = try f.register(linked: true)
        f.engine.observe("bbbb", fromOS: true)
        try f.answer(.token, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))
        f.launch()
        XCTAssertEqual(f.record?.floors[.standard], f.inputs.now.addingTimeInterval(60))
        f.engine.identify("B")
        let intent = try f.server.take(.intent)
        f.engine.logout()
        let unlink = try f.answer(.logout)
        XCTAssertEqual(try unlink.wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version"), "2")
        XCTAssertNil(f.server.devices[id]?.user)
        XCTAssertFalse(f.operations.contains(.state))
        XCTAssertFalse(f.inFlight)
        guard case .failure("stale_link", 409, _) = try f.server.apply(intent) else {
            return XCTFail("Cancelled intent could still apply")
        }
    }

    // Measure the real number of record/index renames first. Repeat from a clean
    // installation for each side of each rename, discarding the failed writer,
    // timers and launch ID, but keeping the directory, credentials and server.
    private enum Scenario {
        case register, identify, rotate, logout, cancel, wipe, decommission
    }

    func testCrashBeforeAndAfterEveryOrdinaryRecordWrite() throws {
        for scenario in [Scenario.register, .identify, .rotate] { try sweep(scenario) }
    }

    func testCrashBeforeAndAfterEverySafetyRecordWrite() throws {
        for scenario in [Scenario.logout, .cancel, .wipe, .decommission] { try sweep(scenario) }
    }

    private func sweep(_ scenario: Scenario) throws {
        let boundaries = try exercise(scenario, crashAt: nil)
        XCTAssertGreaterThanOrEqual(boundaries, 2)
        XCTAssertTrue(boundaries.isMultiple(of: 2))
        for point in 0..<boundaries { _ = try exercise(scenario, crashAt: point + 1) }
    }

    private func exercise(_ scenario: Scenario, crashAt: Int?) throws -> Int {
        let f = try RecoveryFixture()
        let context = "\(scenario), boundary \(crashAt ?? 0)"
        let decommission = scenario == .decommission
        var held: MobileTestServer.Call?
        if scenario != .register {
            try f.register(linked: scenario != .identify && scenario != .cancel)
            if scenario == .cancel {
                f.engine.identify("A")
                held = try f.server.take(.intent)
            }
        }
        f.inputs.boundary = 0
        f.inputs.crashAt = crashAt
        switch scenario {
        case .register:
            f.launch()
            if !f.inputs.crashed { f.engine.observe("aaaa", fromOS: true) }
        case .identify: f.engine.identify("A")
        case .rotate: f.engine.observe("bbbb", fromOS: true)
        case .logout, .cancel, .wipe:
            f.inputs.collection = false
            f.engine.logout(wipe: scenario == .wipe)
        case .decommission: f.engine.configure(nil, host: f.host)
        }
        try f.drain()
        let count = f.inputs.boundary
        if let crashAt {
            XCTAssertTrue(f.inputs.crashed, context)
            XCTAssertEqual(count, crashAt, context)
            f.inputs.crashed = false
            f.inputs.crashAt = nil
            f.inputs.boundary = 0
            f.launch(legacy: decommission)
            try f.drain()
            // The host repeats a command only if interrupted *before* its
            // first durable write. APNs evidence must be refreshed on launch.
            switch scenario {
            case .register: f.engine.observe("aaaa", fromOS: true)
            case .rotate: f.engine.observe("bbbb", fromOS: true)
            case .identify where crashAt == 1: f.engine.identify("A")
            case .logout, .cancel, .wipe:
                if crashAt == 1 { f.engine.logout(wipe: scenario == .wipe) }
            default: break
            }
            try f.drain()
        }
        XCTAssertFalse(f.inFlight, context)
        XCTAssertNil(f.engine.view.unavailable, context)
        let record = f.record
        XCTAssertFalse(record?.unlinking == true, context)
        XCTAssertFalse(record?.wipe == true, context)
        XCTAssertNil(record?.inFlight, context)
        if scenario == .wipe || decommission {
            XCTAssertTrue(f.server.devices.isEmpty, context)
            XCTAssertNil(try f.credentials.read(f.environment.key), context)
            if decommission {
                XCTAssertTrue(f.engine.view.legacy, context)
                XCTAssertNil(try f.records.load()?.environment, context)
            } else {
                XCTAssertEqual(record?.deletion, .confirmed, context)
            }
        } else {
            let id = try XCTUnwrap(f.engine.view.deviceId, context)
            let remote = try XCTUnwrap(f.server.devices[id], context)
            XCTAssertEqual(f.server.devices.count, 1, context)
            XCTAssertEqual(record?.state, .confirmed, context)
            XCTAssertEqual(record?.acknowledged?.version, remote.tokenVersion, context)
            XCTAssertEqual(remote.token, scenario == .rotate ? "bbbb" : "aaaa", context)
            XCTAssertEqual(record?.snapshot?.stateSeq, remote.sequence, context)
            if scenario == .identify || scenario == .rotate {
                XCTAssertEqual(record?.confirmed?.key, remote.link, context)
                XCTAssertEqual(remote.user, "A", context)
                XCTAssertEqual(remote.linkVersion, 2, context)
            } else {
                XCTAssertNotNil(record?.guestVersion, context)
                XCTAssertNil(remote.user, context)
                if let held { XCTAssertTrue(remote.cancelled.contains(try XCTUnwrap(held.key)), context) }
            }
        }
        return count
    }
}
