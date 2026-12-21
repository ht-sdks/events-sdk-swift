import Foundation
import XCTest
@testable import HightouchPush

final class MobileRecord_Tests: XCTestCase {
    private let f = MobileStateFixture()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(mobileID())
    private var file: URL { directory.appendingPathComponent("mobile-\(f.environment.key).json") }
    private var store: MobileRecordStore { MobileRecordStore(directory: { [directory] in directory }) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private enum Crash: Error { case interrupted }

    /// Run the same transition twice. Before rename a new reader must see the exact old bytes
    /// (or no file); after rename even a thrown error must leave the new state recoverable.
    private func commitAndReopen(_ record: MobileRecord) throws -> MobileRecord {
        let old = try FileManager.default.fileExists(atPath: file.path) ? Data(contentsOf: file) : nil
        for afterRename in [false, true] {
            var writer = store
            writer.boundary = { committed in
                if committed == afterRename { throw Crash.interrupted }
            }
            XCTAssertThrowsError(try writer.save(record)) { XCTAssertTrue($0 is Crash) }
            if !afterRename {
                if let old {
                    XCTAssertEqual(try Data(contentsOf: file), old)
                } else {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                }
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(files.contains { $0.hasPrefix(".mobile-") })
        }
        let recovered = try XCTUnwrap(store.load(f.environment))
        XCTAssertEqual(recovered.generation, record.generation)
        XCTAssertEqual(recovered.revision, record.revision)
        XCTAssertEqual(recovered.snapshot, record.snapshot)
        XCTAssertEqual(recovered.attempts.mapValues(\.key), record.attempts.mapValues(\.key))
        return recovered
    }

    func testAtomicReplacementAndBackupProtectionOfBothRecordAndIndex() throws {
        XCTAssertNil(try store.load(f.environment))
        XCTAssertNil(try store.index().active)
        XCTAssertFalse(try store.index().migrated)
        try store.save(MobileIndex(active: f.environment, migrated: true))
        try store.save(f.first)
        try store.save(f.guest)
        XCTAssertEqual(try store.load(f.environment)?.state, .confirmed)
        XCTAssertEqual(try store.index().active, f.environment)
        let index = directory.appendingPathComponent("mobile-index.json")
        for url in [file, index] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            #if !os(Linux)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            #endif
            #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
            #endif
        }
        try store.remove(f.environment)
        try store.remove(f.environment)
        XCTAssertNil(try store.load(f.environment))
        XCTAssertTrue(try store.index().migrated)
    }

    func testIndexRetainsOldEnvironmentUntilDecommissionCommits() throws {
        try store.save(MobileIndex(active: f.environment, migrated: true))
        for afterRename in [false, true] {
            var writer = store
            writer.boundary = { committed in
                if committed == afterRename { throw Crash.interrupted }
            }
            XCTAssertThrowsError(try writer.save(MobileIndex(active: nil, migrated: true))) {
                XCTAssertTrue($0 is Crash)
            }
            let recovered = try store.index()
            XCTAssertEqual(recovered.active, afterRename ? nil : f.environment)
            XCTAssertTrue(recovered.migrated)
        }
    }

    func testFailedProtectionNeverPublishesStagedBytes() throws {
        var denied = store
        denied.protect = { url in
            XCTAssertNotEqual(url, self.file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            throw CocoaError(.fileWriteNoPermission)
        }
        denied.boundary = { _ in XCTFail("Protection must succeed before commit") }
        XCTAssertThrowsError(try denied.save(f.first))
        XCTAssertNil(try store.load(f.environment))
        try store.save(f.guest)
        let old = try Data(contentsOf: file)
        XCTAssertThrowsError(try denied.save(f.pending))
        XCTAssertEqual(try Data(contentsOf: file), old)
        XCTAssertThrowsError(try denied.save(MobileIndex(active: f.environment)))
        XCTAssertNil(try store.index().active)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.lastPathComponent])
    }

    func testUnavailableBeforeUnlockIsNotTreatedAsAnEmptyStore() throws {
        try store.save(f.pending)
        var locked = true
        let reader = MobileRecordStore { [directory] in
            if locked { throw CocoaError(.fileReadNoPermission) }
            return directory
        }
        XCTAssertThrowsError(try reader.load(f.environment))
        XCTAssertThrowsError(try reader.index())
        XCTAssertThrowsError(try reader.legacyID())
        XCTAssertThrowsError(try reader.save(f.first))
        locked = false
        XCTAssertEqual(try reader.load(f.environment)?.intent?.key, f.intent)
        XCTAssertNil(try reader.legacyID())
        let legacy = directory.appendingPathComponent("device-id")
        try Data("invalid".utf8).write(to: legacy)
        XCTAssertNil(try reader.legacyID())
        let original = UUID().uuidString
        try Data(" \(original)\n".utf8).write(to: legacy)
        XCTAssertEqual(try reader.legacyID(), original)
    }

    func testCorruptMisplacedAndCrossGenerationRecordsFailClosed() throws {
        try Data("{".utf8).write(to: file)
        XCTAssertThrowsError(try store.load(f.environment))
        let other = try MobileEnvironment(appId: f.environment.appId, region: .awsUsEast2)
        XCTAssertNil(try store.load(other))
        let foreign = MobileRecord(environment: other, deviceId: f.device, generation: f.generation)
        try JSONEncoder().encode(foreign).write(to: file)
        XCTAssertThrowsError(try store.load(f.environment))

        let token = try f.scheduler().attempt(.token, f.guest)
        var wrongGeneration = MobileRecord(environment: f.environment, deviceId: f.device, generation: mobileID())
        wrongGeneration.attempts[.token] = token
        var wrongOperation = f.guest
        wrongOperation.attempts[.link] = token
        for invalid in [wrongGeneration, wrongOperation] {
            try JSONEncoder().encode(invalid).write(to: file)
            XCTAssertThrowsError(try store.load(f.environment))
        }
    }

    func testRegistrationCrashBeforeSendAndBeforeAcknowledgement() throws {
        var record = try commitAndReopen(f.first)
        let attempt = try f.scheduler().attempt(.register, record)
        record.lastRegistrationSend = attempt.lastSent
        record.attempts[.register] = attempt
        record = try commitAndReopen(record)
        XCTAssertEqual(record.state, .unconfirmed)
        let later = MobileScheduler(now: f.now.addingTimeInterval(5), launch: mobileID(),
                                    gate: MobileGate(enabled: true, collection: true), metadata: f.metadata, interval: 60)
        XCTAssertEqual(later.next(record), .probe(.register))

        // A 401 on this first probe is the engine's signal to mark the same POST ready.
        record.attempts[.register]?.phase = .ready
        record.observed?.launch = later.launch // OS re-delivered the same token on the new launch.
        XCTAssertEqual(later.next(record), .write(.register))
        let replay = try later.attempt(.register, record)
        XCTAssertEqual(replay.key, attempt.key)
        XCTAssertEqual(replay.generation, attempt.generation)
        XCTAssertEqual(replay.request.body, attempt.request.body)
        record.attempts[.register] = replay
        record = try commitAndReopen(record)
        XCTAssertEqual(later.next(record), .probe(.register))
        record.applySnapshot(f.snapshot())
        record.completeAttempt(replay, now: later.now, receipt: nil)
        record = try commitAndReopen(record)
        XCTAssertEqual(record.state, .confirmed)
        XCTAssertEqual(record.acknowledged?.time, later.now)
        XCTAssertEqual(record.acknowledged?.hash, record.observed?.hash)
        XCTAssertTrue(record.attempts.isEmpty)
        XCTAssertEqual(later.next(record), .idle)
    }

    func testRelaunchBetweenIntentAndLinkAndLateResponseForSameUser() throws {
        var record = f.guest
        record.session = f.session
        let scheduler = f.scheduler()
        let intent = try scheduler.attempt(.intent, record)
        record.attempts[.intent] = intent
        record = try commitAndReopen(record)
        XCTAssertEqual(scheduler.next(record), .probe(.intent))
        record.applySnapshot(f.snapshot("link_pending", version: 1, seq: 2, intent: intent.key))
        record.completeAttempt(intent, now: f.now, receipt: nil)
        record = try commitAndReopen(record)
        XCTAssertEqual(record.intent?.sessionId, f.session.id)
        XCTAssertEqual(record.intent?.version, 1)
        XCTAssertEqual(scheduler.next(record), .write(.link))
        let link = try scheduler.attempt(.link, record)
        XCTAssertEqual(link.request.bodyFields["intentRequestId"] as? String, intent.key)
        record.attempts[.link] = link
        record.beginLogout()
        record.session = MobileSession(userId: f.session.userId)
        record = try commitAndReopen(record)
        XCTAssertNotEqual(record.session?.id, link.sessionId)
        XCTAssertNil(record.attempts[.link])
        XCTAssertEqual(scheduler.next(record), .probe(.logout))
        record.applySnapshot(f.snapshot("linked", version: 2, seq: 3, link: link.key))
        record.completeAttempt(link, now: f.now, receipt: link.key)
        XCTAssertNil(record.confirmed)
        XCTAssertNil(record.link)
        XCTAssertTrue(record.logout?.cancel.isEmpty == true)
        XCTAssertNil(try scheduler.attempt(.logout, record).cancel)
    }

    func testGuestNoopReceiptCompletesWithoutMovingSequence() throws {
        var record = f.guest
        record.session = f.session
        let scheduler = f.scheduler()
        let intent = try scheduler.attempt(.intent, record)
        record.attempts[.intent] = intent
        record.beginLogout()
        record.beginLogout()
        record = try commitAndReopen(record)
        XCTAssertEqual(record.logout?.cancel, [intent.key: 0])
        XCTAssertNil(record.attempts[.intent])
        XCTAssertEqual(scheduler.next(record), .probe(.logout))
        record.logout?.probe = false
        XCTAssertEqual(scheduler.next(record), .write(.logout))
        let cancel = try scheduler.attempt(.logout, record)
        XCTAssertEqual(cancel.cancel, intent.key)
        record.attempts[.logout] = cancel
        record = try commitAndReopen(record)
        let unchanged = f.snapshot()
        record.applySnapshot(unchanged)
        XCTAssertEqual(record.logout?.cancel, [intent.key: 0])
        XCTAssertEqual(AttemptResolver.resolve(cancel, snapshot: unchanged, receipt: cancel.key), .complete)
        record.completeAttempt(cancel, now: f.now, receipt: cancel.key)
        record = try commitAndReopen(record)
        XCTAssertEqual(record.snapshot?.stateSeq, 1)
        XCTAssertEqual(record.logout?.cancel, [:])
        XCTAssertEqual(scheduler.next(record), .finishLogout)
    }

    func testLateIntentWinsRaceAndOnlyLiveCancelIdSurvives() throws {
        var record = f.pending
        let scheduler = f.scheduler()
        let pending = try scheduler.attempt(.intent, record)
        record.attempts[.intent] = pending
        record.authBlock = .missing
        record.beginLogout()
        XCTAssertNil(record.authBlock)
        XCTAssertNil(record.session)
        XCTAssertNil(record.intent)
        XCTAssertEqual(record.logout?.cancel, [f.intent: 0, pending.key: 1])
        record.applySnapshot(f.snapshot("link_pending", version: 2, seq: 3, intent: pending.key))
        XCTAssertEqual(record.logout?.cancel, [pending.key: 1])
        let cancel = try scheduler.attempt(.logout, record)
        XCTAssertEqual(cancel.expectedVersion, 2)
        XCTAssertEqual(cancel.cancel, pending.key)
        record.applySnapshot(f.snapshot(version: 3, seq: 4))
        XCTAssertEqual(record.logout?.cancel, [:])
    }

    func testWipeOfUnsentRegistrationIsLocalButInDoubtKeepsTenMinuteWindow() throws {
        var record = f.first
        record.beginWipe(decommission: false)
        XCTAssertNil(record.wipe?.recheckAfter)
        XCTAssertEqual(f.scheduler().next(record), .finishWipe)
        record = f.first
        record.session = f.session
        let registration = try f.scheduler().attempt(.register, record)
        record.attempts[.register] = registration
        record.lastRegistrationSend = registration.lastSent
        record = try commitAndReopen(record)
        record.beginWipe(decommission: false)
        record = try commitAndReopen(record)
        XCTAssertEqual(record.wipe?.recheckAfter, registration.lastSent.addingTimeInterval(600))
        XCTAssertNil(record.session)
        XCTAssertNil(record.observed)
        XCTAssertEqual(record.deletion, .pending)
        for seconds in [0.0, 599, 600] {
            let scheduler = f.scheduler(after: seconds, collection: false)
            XCTAssertEqual(scheduler.next(record), .write(.wipe))
            XCTAssertEqual(try scheduler.attempt(.wipe, record).expectedVersion, 0)
        }
    }

    func testDecommissionResumesExactDeleteAndKeepsQueuedLoginSeparate() throws {
        try store.save(MobileIndex(active: f.environment, migrated: true))
        var record = f.pending
        record.authBlock = .expired
        record.beginWipe(decommission: false)
        XCTAssertNil(record.authBlock)
        XCTAssertNil(record.acknowledged)
        XCTAssertNil(record.intent)
        XCTAssertNil(record.logout)
        let wipe = try f.scheduler().attempt(.wipe, record)
        record.attempts[.wipe] = wipe
        record.wipe?.queued = MobileSession(userId: "B")
        record = try commitAndReopen(record)
        XCTAssertEqual(record.desired?.userId, "B")
        XCTAssertNil(record.session)
        XCTAssertEqual(f.scheduler().next(record), .write(.wipe))
        record.beginWipe(decommission: true)
        record = try commitAndReopen(record)
        XCTAssertTrue(record.wipe?.decommission == true)
        XCTAssertNil(record.desired)
        XCTAssertEqual(try store.index().active?.baseURL, record.environment.baseURL)
        let later = f.scheduler(after: 2 * 86400, collection: false)
        XCTAssertEqual(later.next(record), .write(.wipe))
        let replay = try later.attempt(.wipe, record)
        XCTAssertEqual(replay.key, wipe.key)
        XCTAssertEqual(replay.expectedVersion, wipe.expectedVersion)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(replay.request), try encoder.encode(wipe.request))
    }

    func testPersistedFloorsBudgetsAndBlocksAreIndependent() throws {
        var record = f.guest
        let token = f.scheduler().fingerprint(.token, record)
        record.floors = [.safety: f.now.addingTimeInterval(5), .standard: f.now.addingTimeInterval(90),
                         .registration: f.now.addingTimeInterval(120)]
        record.conflicts[token] = 3
        record.blocked[token] = "stale_token"
        record.omitMetadata.insert(token)
        let floors = record.floors
        record = try commitAndReopen(record)
        XCTAssertEqual(record.floors, floors)
        XCTAssertEqual(record.conflicts[token], 3)
        XCTAssertEqual(record.blocked[token], "stale_token")
        XCTAssertTrue(record.omitMetadata.contains(token))
        XCTAssertEqual(f.scheduler(after: 90).next(record), .idle)
        record.observed = .init(value: "bbaa", launch: f.launch)
        XCTAssertEqual(f.scheduler(after: 89).next(record), .idle)
        XCTAssertEqual(f.scheduler(after: 90).next(record), .write(.token))
        record.beginWipe(decommission: false)
        XCTAssertEqual(f.scheduler(after: 4).next(record), .idle)
        XCTAssertEqual(f.scheduler(after: 5).next(record), .write(.wipe))
    }

    func testOnlyNewerSameDeviceSnapshotsCanInvalidateInferredState() {
        var record = f.pending
        record.applySnapshot(f.snapshot(seq: 3, device: mobileID()))
        record.applySnapshot(f.snapshot(seq: 2))
        record.applySnapshot(f.snapshot(seq: 1))
        XCTAssertEqual(record.snapshot, f.pending.snapshot)
        XCTAssertEqual(record.intent?.key, f.intent)
        let key = mobileID()
        record.applySnapshot(f.snapshot("linked", version: 2, seq: 3, link: key))
        XCTAssertNil(record.intent)
        record.link = .init(sessionId: f.session.id, key: key, verified: true)
        record.applySnapshot(f.snapshot("linked", version: 2, token: 2, seq: 4, link: key))
        XCTAssertEqual(record.confirmed?.key, key)
        XCTAssertNil(record.acknowledged)
        record.applySnapshot(f.snapshot("linked", version: 4, token: 2, seq: 6, link: mobileID()))
        XCTAssertNil(record.link)
    }

    func testHeartbeatReceiptAfterRelaunchRefreshesTimeWithoutChangingTokenVersion() throws {
        let scheduler = f.scheduler(after: 60)
        var record = f.guest
        let heartbeat = try scheduler.attempt(.token, record)
        record.attempts[.token] = heartbeat
        record = try commitAndReopen(record)
        XCTAssertEqual(scheduler.next(record), .probe(.token))
        let latest = f.snapshot(seq: 2)
        record.applySnapshot(latest)
        XCTAssertEqual(record.acknowledged?.time, f.now)
        XCTAssertEqual(AttemptResolver.resolve(heartbeat, snapshot: latest, receipt: nil), .replay)
        XCTAssertEqual(AttemptResolver.resolve(heartbeat, snapshot: latest, receipt: heartbeat.key), .complete)
        record.completeAttempt(heartbeat, now: scheduler.now, receipt: heartbeat.key)
        record = try commitAndReopen(record)
        XCTAssertEqual(record.acknowledged?.time, scheduler.now)
        XCTAssertEqual(record.acknowledged?.version, 1)
        XCTAssertEqual(scheduler.next(record), .idle)
    }

    func testOnlyAttributableTokenReceiptStampsAcknowledgementAndClearsItsBudget() throws {
        var record = f.guest
        record.observed = .init(value: "00112233", launch: f.launch)
        let attempt = try f.scheduler().attempt(.token, record)
        record.attempts[.token] = attempt
        record.conflicts = [attempt.fingerprint: 2, "other": 1]
        record.applySnapshot(f.snapshot(token: 2, seq: 2))
        for receipt in [nil, mobileID()] {
            var unmatched = record
            unmatched.completeAttempt(attempt, now: f.now, receipt: receipt)
            XCTAssertNil(unmatched.acknowledged)
        }
        let changes: [(inout MobileRecord) -> Void] = [
            { $0.observed = .init(value: "ffff") },
            { $0.applySnapshot(self.f.snapshot(token: 3, seq: 3)) },
            { $0.session = self.f.session },
            { $0.logout = .init() },
            { $0.beginWipe(decommission: false) }
        ]
        for change in changes {
            var stale = record
            change(&stale)
            stale.completeAttempt(attempt, now: f.now, receipt: attempt.key)
            XCTAssertNil(stale.acknowledged)
        }
        let foreign = try f.scheduler().attempt(.token, MobileStateFixture().guest)
        record.completeAttempt(foreign, now: f.now, receipt: foreign.key)
        XCTAssertEqual(record.attempts[.token]?.key, attempt.key)
        record.completeAttempt(attempt, now: f.now, receipt: attempt.key)
        XCTAssertEqual(record.acknowledged?.hash, record.observed?.hash)
        XCTAssertEqual(record.acknowledged?.suffix, "2233")
        XCTAssertEqual(record.acknowledged?.version, 2)
        XCTAssertEqual(record.acknowledged?.metadataHash, f.metadata.hash)
        XCTAssertEqual(record.acknowledged?.time, f.now)
        XCTAssertEqual(record.conflicts, ["other": 1])
        XCTAssertTrue(record.attempts.isEmpty)
    }

    func testGuestVersionRequiresUncontestedGuestAndSessionMatchingIsByteExact() throws {
        XCTAssertEqual(f.guest.guestVersion, 0)
        let pending = try f.scheduler().attempt(.intent, f.guest)
        let changes: [(inout MobileRecord) -> Void] = [
            { $0.state = .unconfirmed }, { $0.snapshot = self.f.pending.snapshot },
            { $0.session = self.f.session }, { $0.logout = .init() }, { $0.wipe = .init() },
            { $0.intent = self.f.pending.intent }, { $0.attempts[.intent] = pending }
        ]
        for change in changes {
            var record = f.guest
            change(&record)
            XCTAssertNil(record.guestVersion)
        }
        let session = MobileSession(userId: "Jos\u{e9}")
        XCTAssertTrue(session.matches("Jos\u{e9}"))
        XCTAssertFalse(session.matches("Jose\u{301}"))
    }
}
