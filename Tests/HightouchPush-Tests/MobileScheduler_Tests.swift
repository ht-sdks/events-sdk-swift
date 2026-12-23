import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

/// Shared by the pure scheduler and state tests. All dates are relative to one fixed send.
struct MobileStateFixture {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let environment = try! MobileEnvironment(appId: mobileID(), region: .awsUsEast1)
    let device = mobileID()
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

    func snapshot(_ state: MobileSnapshot.LinkState = .guest, version: Int = 0, token: Int = 1, seq: Int = 1,
                  intent: String? = nil, link: String? = nil, device: String? = nil) -> MobileSnapshot {
        MobileSnapshot(deviceId: device ?? self.device, linkState: state, linkVersion: version,
                       tokenVersion: token, stateSeq: seq, providerStatus: .active,
                       linkVerified: link != nil,
                       intentRequestId: intent, linkRequestId: link)
    }

    var first: MobileRecord {
        var record = MobileRecord(environment: environment, deviceId: device)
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
        record.snapshot = snapshot(.linkPending, version: 1, seq: 2, intent: intent)
        record.intent = .init(sessionId: session.id, key: intent)
        return record
    }
}

final class MobileScheduler_Tests: XCTestCase {
    private let f = MobileStateFixture()

    func testInstallationFailureBlocksOnlyItsDevice() {
        let plan = f.scheduler()
        var current = f.pending
        current.setSession(nil)
        let other = MobileRecord(environment: f.environment, deviceId: mobileID())
        let input = plan.fingerprint(.logout, current)
        XCTAssertEqual(input, "logout:" + mobileHash(Data(f.device.utf8)))
        current.failures[.logout] = .init(input: input, blocked: "invalid_request")
        XCTAssertEqual(plan.next(current), .idle)
        current.failures[.logout] = .init(input: plan.fingerprint(.logout, other), blocked: "invalid_request")
        XCTAssertEqual(plan.next(current), .write(.logout))
    }

    func testDecisionTable() throws {
        var signingIn = f.guest
        signingIn.setSession(f.session)
        var logout = f.pending
        logout.setSession(nil)
        var wipe = f.pending
        wipe.beginWipe()
        var local = f.first
        local.beginWipe()
        var lost = f.first
        lost.setSession(f.session)
        lost.inFlight = try f.scheduler().request(.register, lost).1
        lost.setSession(nil)
        var blocked = lost
        blocked.floors[.state] = f.now.addingTimeInterval(40)
        var parked = f.pending
        parked.authBlock = .missing
        var rotated = parked
        rotated.observed = .init(value: "bbbb", launch: f.launch)
        var restored = rotated
        restored.observed?.launch = nil
        let table: [(MobileRecord, MobileScheduler.Action, MobileScheduler.Action)] = [
            (f.first, .write(.register), .idle), (f.guest, .idle, .idle),
            (signingIn, .write(.intent), .idle), (f.pending, .write(.link), .idle),
            (parked, .idle, .idle), (rotated, .write(.token), .idle), (restored, .idle, .idle),
            (logout, .write(.logout), .write(.logout)), (wipe, .write(.wipe), .write(.wipe)),
            (local, .finishWipe, .finishWipe), (lost, .probe, .probe), (blocked, .idle, .idle)
        ]
        for (state, open, closed) in table {
            XCTAssertEqual(f.scheduler().next(state), open)
            XCTAssertEqual(f.scheduler(collection: false).next(state), closed)
            XCTAssertEqual(f.scheduler(enabled: false).next(state), .idle)
        }
        XCTAssertEqual(f.scheduler(after: 40).next(blocked), .probe)
        XCTAssertEqual(f.scheduler(after: 60).next(parked), .write(.token))
    }

    func testFirstRegistrationOwnsOnlyMatchingIntentInSameSession() throws {
        struct Payload: Decodable {
            let startLinkIntent: Bool?
            let intentRequestId: String?
            let expectedLinkVersion: Int?
        }
        func payload(_ request: MobileRequest) throws -> Payload {
            try JSONDecoder().decode(Payload.self, from: XCTUnwrap(request.body))
        }
        let plan = f.scheduler()
        var initial = f.first
        XCTAssertNil(try payload(plan.request(.register, initial).0).startLinkIntent)
        initial.session = f.session
        let (request, evidence) = try plan.request(.register, initial)
        XCTAssertEqual(try payload(request).startLinkIntent, true)
        for sameSession in [true, false] {
            for sameKey in [true, false] {
                var state = initial
                state.inFlight = evidence
                if !sameSession { state.setSession(MobileSession(userId: f.session.userId)) }
                state.accept(f.snapshot(.linkPending, intent: sameKey ? evidence.key : mobileID()),
                             receipt: evidence.key, now: f.now)
                state.inFlight = nil
                let owned = sameSession && sameKey
                XCTAssertEqual(plan.next(state), .write(owned ? .link : .intent))
                if owned {
                    let link = try plan.request(.link, state).0
                    let body = try payload(link)
                    XCTAssertEqual(body.intentRequestId, evidence.key)
                    XCTAssertEqual(body.expectedLinkVersion, 0)
                    XCTAssertNotEqual(link.key, evidence.key)
                }
            }
        }
    }

    func testHoldAndVerificationFloorsDoNotBlockSafetyOrRotation() {
        var state = f.pending
        state.floors[.verification] = f.now.addingTimeInterval(90)
        state.floors[.hold] = f.now.addingTimeInterval(100)
        XCTAssertEqual(f.scheduler().next(state), .idle)
        XCTAssertEqual(f.scheduler(after: 60).next(state), .write(.token))
        state.setSession(MobileSession(userId: "B"))
        XCTAssertEqual(f.scheduler(after: 60).next(state), .idle)
        state.setSession(nil)
        XCTAssertEqual(f.scheduler().next(state), .write(.logout))
    }

    func testDeleteKeysExpireWithoutChangingTheCancellationTarget() throws {
        for op in [MobileOperation.logout, .wipe] {
            var state = f.guest
            state.inFlight = try f.scheduler().request(.intent, state).1
            let original = try f.scheduler().request(op, state).1
            state.inFlight = original
            let lifetime: TimeInterval = op == .wipe ? 30 * 86400 : 86400
            XCTAssertEqual(try f.scheduler(after: lifetime - 1).request(op, state).1.key, original.key)
            let renewed = try f.scheduler(after: lifetime).request(op, state).1
            XCTAssertNotEqual(renewed.key, original.key)
            XCTAssertEqual(renewed.cancel, original.cancel)
            if op == .logout { XCTAssertNotNil(renewed.cancel) }
        }
    }

    func testPoolMapAndBackoffBounds() {
        XCTAssertEqual(MobilePool.pool(.register), .registration)
        XCTAssertEqual(MobilePool.pool(.intent), .hold)
        XCTAssertEqual(MobilePool.pool(.state), .state)
        for op in [MobileOperation.logout, .wipe] {
            XCTAssertEqual(MobilePool.pool(op), .safety)
        }
        for op in [MobileOperation.token, .link, .guestRead, .profileRead, .guestWrite, .profileWrite] {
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
        let request = try f.scheduler().request(.register, f.first).0
        let decoded = MobileResponse.decode(Data("Too many requests".utf8), response: response, error: nil,
                                            request: request, deviceId: f.device)
        guard case let .failure(code, status, retry) = decoded else { return XCTFail("Expected rate limit") }
        XCTAssertEqual(code, "rate_limited")
        XCTAssertEqual(status, 429)
        XCTAssertNil(retry)
        XCTAssertEqual(RetryPolicy.delay(2, safety: false, jitter: 1, retryAfter: retry), 4)
    }
}
