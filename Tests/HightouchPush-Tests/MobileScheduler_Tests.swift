import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

/// Shared by the pure scheduler and journal tests. All dates are relative to one fixed send.
struct MobileStateFixture {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let environment = try! MobileEnvironment(appId: mobileID(), region: .awsUsEast1)
    let device = mobileID()
    let generation = mobileID()
    let launch = mobileID()
    let session = MobileSession(userId: "A")
    let intent = mobileID()
    let metadata = DeviceMetadata(fields: ["locale": "en_US"])

    func scheduler(after seconds: TimeInterval = 0, enabled: Bool = true, collection: Bool = true,
                   metadata: DeviceMetadata? = nil) -> MobileScheduler {
        MobileScheduler(now: now.addingTimeInterval(seconds), launch: launch,
                        gate: MobileGate(enabled: enabled, collection: collection),
                        metadata: metadata ?? self.metadata, interval: 60)
    }

    func snapshot(_ state: String = "guest", version: Int = 0, token: Int = 1, seq: Int = 1,
                  intent: String? = nil, link: String? = nil, device: String? = nil) -> MobileSnapshot {
        MobileSnapshot(deviceId: device ?? self.device, linkState: state, linkVersion: version,
                       tokenVersion: token, stateSeq: seq, providerStatus: "active",
                       guestPaused: version > 0, linkVerified: link != nil,
                       intentRequestId: intent, linkRequestId: link)
    }

    var first: MobileRecord {
        var record = MobileRecord(environment: environment, deviceId: device, generation: generation)
        record.observed = .init(value: "aabbccdd", launch: launch)
        return record
    }

    var guest: MobileRecord {
        var record = first
        record.state = .confirmed
        record.snapshot = snapshot()
        record.acknowledged = .init(hash: record.observed!.hash, suffix: "ccdd", metadataHash: metadata.hash,
                                    version: 1, time: now)
        return record
    }

    var pending: MobileRecord {
        var record = guest
        record.session = session
        record.snapshot = snapshot("link_pending", version: 1, seq: 2, intent: intent)
        record.intent = .init(sessionId: session.id, key: intent, version: 1)
        return record
    }
}

final class MobileScheduler_Tests: XCTestCase {
    private let f = MobileStateFixture()

    func testRegistrationAcceptsOnlyItsOwnPendingIntentInTheSameSession() throws {
        var initial = f.first
        initial.session = f.session
        let registration = try f.scheduler().attempt(.register, initial)
        var signedIn = initial
        signedIn.snapshot = f.snapshot("link_pending", intent: registration.key)
        signedIn.completeAttempt(registration, now: f.now, receipt: registration.key)
        XCTAssertEqual(signedIn.intent?.key, registration.key)
        XCTAssertEqual(signedIn.intent?.version, 0)

        var other = initial
        other.snapshot = f.snapshot("link_pending", intent: mobileID())
        other.completeAttempt(registration, now: f.now, receipt: registration.key)
        XCTAssertNil(other.intent)

        var switched = initial
        switched.session = MobileSession(userId: "B")
        switched.snapshot = signedIn.snapshot
        switched.completeAttempt(registration, now: f.now, receipt: registration.key)
        XCTAssertNil(switched.intent)
    }

    func testLaneOrderAndCollectionGates() throws {
        let scheduler = f.scheduler()
        var registration = f.first
        registration.session = f.session
        var detach = f.guest
        detach.session = f.session
        detach.observed = .init(value: "bbcc", launch: f.launch)
        var rotation = f.pending
        rotation.observed = detach.observed
        var evidence = rotation
        evidence.attempts[.link] = try scheduler.attempt(.link, f.pending)
        var logout = evidence
        logout.beginLogout()
        var wipe = logout
        wipe.beginWipe(decommission: false)
        var decommission = f.guest
        decommission.beginWipe(decommission: true)

        typealias Action = MobileScheduler.Action
        let rows: [(String, MobileRecord, Action, Action)] = [
            ("wipe", wipe, .write(.wipe), .write(.wipe)),
            ("decommission", decommission, .write(.wipe), .write(.wipe)),
            ("logout supersedes ambiguous link", logout, .probe(.logout), .probe(.logout)),
            ("probe before rotation", evidence, .probe(.link), .idle),
            ("register before detach", registration, .write(.register), .idle),
            ("detach before rotation", detach, .write(.intent), .idle),
            ("rotate before linking", rotation, .write(.token), .idle),
            ("resume intent", f.pending, .write(.link), .idle),
            ("up to date", f.guest, .idle, .idle)
        ]
        for (name, record, open, collectionOff) in rows {
            XCTAssertEqual(scheduler.next(record), open, name)
            XCTAssertEqual(f.scheduler(collection: false).next(record), collectionOff, name)
            XCTAssertEqual(f.scheduler(enabled: false).next(record), .idle, name)
            XCTAssertEqual(f.scheduler(enabled: false, collection: false).next(record), .idle, name)
        }
    }

    func testParkedLinkDoesNotStarveHeartbeatSwitchOrSafety() {
        var record = f.pending
        record.authBlock = .missing
        var scheduler = f.scheduler(after: 60)
        XCTAssertEqual(f.scheduler().next(record), .idle)
        XCTAssertEqual(scheduler.next(record), .write(.token))
        scheduler.parked = [.link, .token, .register]
        record.session = MobileSession(userId: "B")
        record.authBlock = nil
        XCTAssertEqual(scheduler.next(record), .write(.intent))
        scheduler.configurationBlocked = true
        XCTAssertEqual(scheduler.next(record), .idle)
        record.beginLogout()
        XCTAssertEqual(scheduler.next(record), .write(.logout))
        record.beginWipe(decommission: false)
        XCTAssertEqual(scheduler.next(record), .write(.wipe))
    }

    func testProbeDependencyAndSafetyBypassOfStandardFloor() throws {
        let scheduler = f.scheduler()
        var record = f.pending
        record.attempts[.link] = try scheduler.attempt(.link, record)
        record.floors = [.standard: f.now.addingTimeInterval(10), .registration: f.now.addingTimeInterval(20)]
        XCTAssertEqual(scheduler.next(record), .idle)
        XCTAssertEqual(f.scheduler(after: 10).next(record), .probe(.link))
        record.beginLogout()
        XCTAssertEqual(scheduler.next(record), .write(.logout))
        let cancel = try scheduler.attempt(.logout, record)
        XCTAssertEqual(cancel.expectedVersion, 1)
        XCTAssertEqual(cancel.cancel, f.intent)
        record.attempts[.logout] = cancel
        record.attempts[.logout]?.phase = .conflict
        XCTAssertEqual(scheduler.next(record), .idle, "Do not resend stale DELETE while the probe is throttled")
        XCTAssertEqual(f.scheduler(after: 10).next(record), .probe(.logout))
        record.beginWipe(decommission: false)
        XCTAssertEqual(scheduler.next(record), .write(.wipe))
        record.floors[.safety] = f.now.addingTimeInterval(5)
        XCTAssertEqual(scheduler.next(record), .idle)
        XCTAssertEqual(f.scheduler(after: 5).next(record), .write(.wipe))
        record.attempts[.wipe] = try scheduler.attempt(.wipe, record)
        record.attempts[.wipe]?.phase = .conflict
        XCTAssertEqual(f.scheduler(after: 10).next(record), .probe(.wipe))
    }

    func testRegistrationAndRotationNeedCurrentLaunchEvidenceButHeartbeatDoesNot() {
        for launch in [nil, mobileID()] {
            var first = f.first
            first.observed?.launch = launch
            XCTAssertEqual(f.scheduler().next(first), .idle)
            var guest = f.guest
            guest.observed?.launch = launch
            XCTAssertEqual(f.scheduler(after: 59).next(guest), .idle)
            XCTAssertEqual(f.scheduler(after: 60).next(guest), .write(.token))
            let changed = DeviceMetadata(fields: ["locale": "fr_FR"])
            XCTAssertEqual(f.scheduler(metadata: changed).next(guest), .write(.token))
            guest.observed = .init(value: "ddcc", launch: launch)
            XCTAssertEqual(f.scheduler(after: 60, metadata: changed).next(guest), .idle)
            guest.observed?.launch = f.launch
            XCTAssertEqual(f.scheduler().next(guest), .write(.token))
        }
        for state in [MobileRecord.State.invalidated, .revoked] {
            var record = f.first
            record.state = state
            XCTAssertEqual(f.scheduler().next(record), .idle)
        }
    }

    func testRegistrationFloorAndBlockDoNotPreventCollectingEvidence() throws {
        let scheduler = f.scheduler()
        var record = f.first
        record.floors[.registration] = f.now.addingTimeInterval(60)
        XCTAssertEqual(scheduler.next(record), .idle)
        XCTAssertEqual(f.scheduler(after: 60).next(record), .write(.register))
        let attempt = try scheduler.attempt(.register, record)
        record.blocked[attempt.fingerprint] = "invalid_request"
        XCTAssertEqual(f.scheduler(after: 60).next(record), .idle)
        record.stateProbe = .ordinary
        XCTAssertEqual(scheduler.next(record), .probe(nil))
        XCTAssertEqual(f.scheduler(collection: false).next(record), .idle)
        record.stateProbe = .unsubscribe
        XCTAssertEqual(f.scheduler(collection: false).next(record), .probe(nil))
        XCTAssertEqual(f.scheduler(enabled: false).next(record), .idle)
        record.stateProbe = nil
        record.attempts[.register] = attempt
        XCTAssertEqual(scheduler.next(record), .probe(.register))
    }

    func testBlockedFingerprintsAreScopedToLogicalInputsNotServerVersions() {
        let scheduler = f.scheduler(after: 60)
        var record = f.guest
        let token = scheduler.fingerprint(.token, record)
        record.blocked[token] = "stale_token"
        record.applySnapshot(f.snapshot(token: 2, seq: 2))
        XCTAssertEqual(scheduler.next(record), .idle)
        record.observed = .init(value: "aabb", launch: f.launch)
        XCTAssertEqual(scheduler.next(record), .write(.token))
        record.session = f.session
        let detach = scheduler.fingerprint(.intent, record)
        record.blocked[detach] = "stale_link"
        XCTAssertEqual(scheduler.next(record), .idle, "Never rotate onto the previous profile")
        record.session = MobileSession(userId: "A")
        XCTAssertEqual(scheduler.next(record), .write(.intent))
        record.beginLogout()
        XCTAssertEqual(scheduler.next(record), .finishLogout)
        record.beginWipe(decommission: false)
        XCTAssertEqual(scheduler.next(record), .write(.wipe))
    }

    func testRegistrationPauseAndMetadataFallback() throws {
        let scheduler = f.scheduler()
        var first = f.first
        XCTAssertNil(try scheduler.attempt(.register, first).request.bodyFields["startLinkIntent"])
        first.session = f.session
        XCTAssertEqual(try scheduler.attempt(.register, first).request.bodyFields["startLinkIntent"] as? Bool, true)
        for (op, initial) in [(MobileOperation.register, first), (.token, f.guest)] {
            var record = initial
            let original = try scheduler.attempt(op, record)
            XCTAssertNotNil(original.request.bodyFields["metadata"])
            record.omitMetadata.insert(original.fingerprint)
            let fallback = try scheduler.attempt(op, record)
            XCTAssertNil(fallback.request.bodyFields["metadata"])
            XCTAssertNotEqual(original.key, fallback.key)
            XCTAssertEqual(original.fingerprint, fallback.fingerprint)
        }
    }

    func testReplayFreezesBytesUntilInputVersionSessionOrReceiptWindowChanges() throws {
        var record = f.guest
        let token = try f.scheduler(after: 60).attempt(.token, record)
        record.attempts[.token] = token
        let later = f.scheduler(after: 61)
        let replay = try later.attempt(.token, record)
        XCTAssertEqual(replay.key, token.key)
        XCTAssertEqual(replay.request.body, token.request.body)
        XCTAssertEqual(replay.created, token.created)
        XCTAssertEqual(replay.lastSent, later.now)
        XCTAssertTrue(replay.replayed)
        XCTAssertNotEqual(try f.scheduler(after: 60 + 86400).attempt(.token, record).key, token.key)
        for change in [
            { (r: inout MobileRecord) in r.session = self.f.session },
            { r in r.observed = .init(value: "bbaa", launch: self.f.launch) },
            { r in r.applySnapshot(self.f.snapshot(token: 2, seq: 2)) }
        ] {
            var updated = record
            change(&updated)
            XCTAssertNotEqual(try later.attempt(.token, updated).key, token.key)
        }
        let changed = f.scheduler(metadata: .init(fields: ["locale": "de_DE"]))
        XCTAssertNotEqual(try changed.attempt(.token, record).key, token.key)
    }

    func testDeleteReplayRequiresMatchingVersionCancelAndReceiptLifetime() throws {
        for operation in [MobileOperation.logout, .wipe] {
            var record = f.guest
            if operation == .logout { record.logout = .init(cancel: [f.intent: 0]) }
            else { record.beginWipe(decommission: false) }
            let first = try f.scheduler().attempt(operation, record)
            record.attempts[operation] = first
            record.attempts[operation]?.phase = .ready
            let lifetime: TimeInterval = operation == .wipe ? 30 * 86400 : 86400
            XCTAssertEqual(try f.scheduler(after: lifetime - 1).attempt(operation, record).key, first.key)
            XCTAssertNotEqual(try f.scheduler(after: lifetime).attempt(operation, record).key, first.key)
            if operation == .logout {
                let other = mobileID()
                record.logout?.cancel = [other: 0]
                let replacement = try f.scheduler().attempt(operation, record)
                XCTAssertNotEqual(replacement.key, first.key)
                XCTAssertEqual(replacement.cancel, other)
                record.logout?.cancel = [f.intent: 0]
            }
            record.applySnapshot(f.snapshot("link_pending", version: 1, seq: 2, intent: f.intent))
            let advanced = try f.scheduler().attempt(operation, record)
            XCTAssertNotEqual(advanced.key, first.key)
            XCTAssertEqual(advanced.expectedVersion, 1)
        }
    }

    func testProbeDecisionTable() throws {
        let scheduler = f.scheduler()
        let register = try scheduler.attempt(.register, f.first)
        let token = try scheduler.attempt(.token, f.guest)
        var signingIn = f.guest
        signingIn.session = f.session
        let intent = try scheduler.attempt(.intent, signingIn)
        let link = try scheduler.attempt(.link, f.pending)
        var cancelling = f.guest
        cancelling.logout = .init(cancel: [intent.key: 0])
        let logout = try scheduler.attempt(.logout, cancelling)
        let wipe = try scheduler.attempt(.wipe, f.guest)
        let guest = f.snapshot()
        let rotated = f.snapshot(token: 2, seq: 2)
        let own = f.snapshot("link_pending", version: 1, seq: 2, intent: intent.key)
        let pending = try XCTUnwrap(f.pending.snapshot)
        let linked = f.snapshot("linked", version: 2, seq: 3, link: link.key)
        let other = f.snapshot("linked", version: 2, seq: 3, link: mobileID())

        let rows: [(MobileAttempt, MobileSnapshot, String?, AttemptResolver.Decision)] = [
            (register, guest, nil, .complete),
            (register, guest, register.key, .complete),
            (token, guest, token.key, .complete),
            (token, rotated, token.key, .complete),
            (token, guest, nil, .replay),
            (token, guest, mobileID(), .replay),
            (token, rotated, nil, .replace),
            (intent, own, nil, .complete),
            (intent, guest, nil, .replay),
            (intent, pending, nil, .replace),
            (intent, other, intent.key, .replace),
            (link, linked, nil, .complete),
            (link, linked, link.key, .complete),
            (link, pending, nil, .replay),
            (link, other, link.key, .replace),
            (link, guest, nil, .replace),
            (logout, guest, nil, .replay),
            (logout, guest, mobileID(), .replay),
            (logout, guest, logout.key, .complete),
            (logout, own, nil, .replace),
            (logout, other, logout.key, .replace),
            (wipe, guest, nil, .replay)
        ]
        for (index, row) in rows.enumerated() {
            let (attempt, snapshot, receipt, expected) = row
            XCTAssertEqual(AttemptResolver.resolve(attempt, snapshot: snapshot, receipt: receipt),
                           expected, "probe row \(index): \(attempt.operation)")
        }
    }

    func testRejectedReplayedLinkNeedsEvidenceBeforeAuthBlock() throws {
        let scheduler = f.scheduler()
        var record = f.pending
        record.attempts[.link] = try scheduler.attempt(.link, record)
        var replay = try scheduler.attempt(.link, record)
        replay.rejected = .expired
        record.attempts[.link] = replay
        XCTAssertEqual(scheduler.next(record), .probe(.link))
        let committed = f.snapshot("linked", version: 2, seq: 3, link: replay.key)
        XCTAssertEqual(AttemptResolver.resolve(replay, snapshot: committed, receipt: replay.key), .complete)
        record.applySnapshot(committed)
        record.completeAttempt(replay, now: f.now, receipt: replay.key)
        XCTAssertEqual(record.confirmed?.key, replay.key)
        XCTAssertNil(record.authBlock)
        XCTAssertEqual(scheduler.next(record), .idle)
    }

    func testPoolMapAndBackoffBounds() {
        XCTAssertEqual(MobilePool.pool(.register), .registration)
        for op in [MobileOperation.intent, .logout, .wipe] {
            XCTAssertEqual(MobilePool.pool(op), .safety)
        }
        for op in [MobileOperation.token, .link, .state, .guestRead, .profileRead, .guestWrite, .profileWrite] {
            XCTAssertEqual(MobilePool.pool(op), .standard)
        }
        for op in [MobileOperation.guestWrite, .profileWrite] {
            XCTAssertEqual(MobilePool.pool(op, unsubscribe: true), .safety)
        }
        for (safety, cap) in [(false, 300.0), (true, 60.0)] {
            for (count, base) in [(1, 2.0), (2, 4.0), (3, 8.0), (9, cap), (100, cap)] {
                for jitter in [0.5, 0.75, 1.0] {
                    XCTAssertEqual(RetryPolicy.delay(count, safety: safety, jitter: jitter, retryAfter: nil), base * jitter)
                }
            }
            XCTAssertEqual(RetryPolicy.delay(1, safety: safety, jitter: 0.5, retryAfter: 60), 60)
            XCTAssertEqual(RetryPolicy.delay(3, safety: safety, jitter: 1, retryAfter: 2), 8)
            XCTAssertEqual(RetryPolicy.delay(1, safety: safety, jitter: 1, retryAfter: 7200), 3600)
        }
    }

    func testPlainText429UsesBackoffWithoutMobileEnvelope() throws {
        let response = HTTPURLResponse(url: f.environment.baseURL, statusCode: 429, httpVersion: nil, headerFields: nil)
        let request = try f.scheduler().attempt(.register, f.first).request
        let decoded = MobileResponse.decode(Data("Too many requests".utf8), response: response, error: nil,
                                            request: request, deviceId: f.device)
        guard case let .failure(code, status, retry) = decoded else { return XCTFail("Expected rate limit") }
        XCTAssertEqual(code, "rate_limited")
        XCTAssertEqual(status, 429)
        XCTAssertNil(retry)
        XCTAssertEqual(RetryPolicy.delay(2, safety: false, jitter: 1, retryAfter: retry), 4)
    }
}
