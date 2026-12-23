import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

final class MobileCrashSafety_Tests: XCTestCase {
    func testTimedOutLinkNeverReplaysAfterLogout() throws {
        try sweepCrashes { f, begin in
            let id = try f.register()
            f.engine.identify("A")
            try f.answer(.intent)
            let late = try f.server.take(.link)
            f.inputs.collection = false
            begin()
            try f.deliver(late, .ambiguous)
            try f.command { f.engine.logout() }
            try f.settle([.state, .logout])
            f.inputs.collection = true
            f.advance(60)
            try f.recover()
            f.engine.trigger()
            try f.recover()
            try f.settle([.state, .logout])
            XCTAssertNotNil(f.record?.guestVersion, f.trace)
            XCTAssertNil(f.server.devices[id]?.user, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .link }.count, 1, f.trace)
            guard case .failure("stale_link", 409, _) = try f.server.apply(late) else {
                return XCTFail(f.trace)
            }
        }
    }

    func testGuestCancelReceiptAndIntentWinningTheRace() throws {
        for intentWins in [false, true] {
            try sweepCrashes { f, begin in
                let id = try f.register()
                f.engine.identify("A")
                let intent = try f.server.take(.intent)
                f.inputs.collection = false
                begin()
                try f.command { f.engine.logout() }
                var cancel: MobileTestServer.Call?
                try f.settle([.state, .logout]) { call in
                    guard call.op == .logout else { return nil }
                    let wire = try call.wire
                    let header = wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent")
                    let version = wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version")
                    if let first = cancel {
                        XCTAssertTrue(intentWins, f.trace)
                        XCTAssertNotEqual(first.key, call.key, f.trace)
                        XCTAssertEqual(version, "2", f.trace)
                        XCTAssertEqual(header, f.server.devices[id]?.intent, f.trace)
                        XCTAssertNotEqual(header, intent.key, f.trace)
                        return nil
                    }
                    cancel = call
                    XCTAssertEqual(header, intent.key, f.trace)
                    XCTAssertEqual(version, "0", f.trace)
                    if !intentWins {
                        _ = try f.server.apply(call) // guest no-op, lost reply
                        return .ambiguous
                    }
                    let late = try f.server.apply(intent)
                    try f.server.applyCompetingIntent(after: intent, expectedLinkVersion: 1)
                    intent.reply(late)
                    return nil // the original cancel now gets stale_link
                }
                f.advance(2)
                try f.recover()
                try f.settle([.state, .logout])
                XCTAssertNotNil(cancel, f.trace)
                XCTAssertNotNil(f.record?.guestVersion, f.trace)
                XCTAssertNil(f.server.devices[id]?.intent, f.trace)
                XCTAssertEqual(f.operations.filter { $0 == .logout }.count, intentWins ? 2 : 1, f.trace)
                if !intentWins {
                    XCTAssertTrue(try XCTUnwrap(f.server.devices[id]).cancelled.contains(XCTUnwrap(intent.key)), f.trace)
                }
            }
        }
    }

    func testJournaledRegistrationReplaysOnlyAfterStateAndFreshOSCallback() throws {
        try sweepCrashes { f, begin in
            f.launch()
            let credential = try XCTUnwrap(f.credentials.read(f.environment.key))
            begin()
            f.engine.observe("aaaa", fromOS: true)
            try f.recover()
            // A crash while journaling can itself require a 401 probe.
            if f.interruptedAt != nil {
                try f.settle([.state])
                f.engine.observe("aaaa", fromOS: true)
            }
            let first = try f.server.take(.register)
            let key = try XCTUnwrap(first.key, f.trace)
            let probeStart = f.server.history.count
            f.inputs.cached = "aaaa"
            f.launch()
            try f.recover()
            try f.settle([.state])
            let probes = f.server.history.dropFirst(probeStart).filter { $0.op == .state }
            XCTAssertFalse(probes.isEmpty, f.trace)
            for probe in probes {
                XCTAssertEqual(probe.fields["requestId"] as? String, key, f.trace)
            }
            XCTAssertEqual(f.record?.state, .unconfirmed, f.trace)
            try f.observeAndConfirmToken("aaaa", operation: .register)
            let writes = f.server.history.filter { $0.op == .register }
            XCTAssertEqual(writes.count, 2, f.trace)
            XCTAssertTrue(try XCTUnwrap(writes.last).sameWrite(as: first), f.trace)
            XCTAssertEqual(try f.credentials.read(f.environment.key), credential, f.trace)
            XCTAssertEqual(f.record?.state, .confirmed, f.trace)
        }
    }

    func testInDoubtRegistrationWipeKeepsRecheckDeadlineAndNeverRegistersAgain() throws {
        for lateCommit in [false, true] {
            try sweepCrashes { f, begin in
                f.launch()
                f.engine.observe("aaaa", fromOS: true)
                let registration = try f.server.take(.register)
                f.inputs.collection = false
                begin()
                try f.command { f.engine.logout(wipe: true) }
                try f.settle([.wipe])
                let initialWipes = f.server.history.filter { $0.op == .wipe }
                let first = try XCTUnwrap(initialWipes.first, f.trace)
                f.advance(599)
                try f.recover()
                XCTAssertFalse(f.inFlight, f.trace)
                XCTAssertEqual(f.record?.deletion, .pending, f.trace)
                XCTAssertEqual(try f.credentials.read(f.environment.key), registration.credential, f.trace)
                if lateCommit { registration.reply(try f.server.apply(registration)) }
                f.advance(1)
                try f.recover()
                try f.settle([.wipe])
                let wipes = f.server.history.filter { $0.op == .wipe }
                XCTAssertGreaterThan(wipes.count, initialWipes.count, f.trace)
                XCTAssertTrue(try wipes.dropFirst().allSatisfy { try $0.sameWrite(as: first) }, f.trace)
                XCTAssertEqual(f.operations.filter { $0 == .register }.count, 1, f.trace)
                XCTAssertEqual(f.record?.deletion, lateCommit ? .confirmed : .noServerRecord, f.trace)
                XCTAssertTrue(f.server.devices.isEmpty, f.trace)
                XCTAssertNil(try f.credentials.read(f.environment.key), f.trace)
            }
        }
    }

    func testLostWipeReceiptAndRegionRemovalResumeExactDelete() throws {
        for legacy in [false, true] {
            try sweepCrashes { f, begin in
                try f.register(linked: true)
                f.inputs.collection = false
                begin()
                if legacy {
                    f.inputs.enabled = false
                    f.launch(legacy: true)
                    try f.recover()
                    XCTAssertFalse(f.engine.view.legacy, f.trace)
                    XCTAssertFalse(f.inFlight, f.trace)
                    f.inputs.enabled = true
                    f.engine.trigger()
                    try f.recover()
                } else {
                    try f.command { f.engine.logout(wipe: true) }
                }
                let first = try f.server.take(.wipe)
                _ = try f.server.apply(first)
                f.launch(legacy: legacy)
                try f.recover()
                XCTAssertFalse(f.engine.view.legacy, f.trace)
                try f.settle([.wipe]) { replay in
                    XCTAssertTrue(try replay.sameWrite(as: first), f.trace)
                    let response = try f.server.apply(replay)
                    guard case .success(let envelope) = response else {
                        XCTFail(f.trace)
                        return response
                    }
                    XCTAssertEqual(envelope.outcome, .duplicate, f.trace)
                    return response
                }
                XCTAssertGreaterThanOrEqual(f.operations.filter { $0 == .wipe }.count, 2, f.trace)
                XCTAssertTrue(f.server.devices.isEmpty, f.trace)
                XCTAssertNil(try f.credentials.read(f.environment.key), f.trace)
                if legacy {
                    XCTAssertTrue(f.engine.view.legacy, f.trace)
                    XCTAssertNil(try f.records.load()?.environment, f.trace)
                } else {
                    XCTAssertEqual(f.record?.deletion, .confirmed, f.trace)
                }
            }
        }
    }

    func testStandardFloorDoesNotDelayLogout() throws {
        try sweepCrashes { f, begin in
            let id = try f.register(linked: true)
            f.engine.observe("bbbb", fromOS: true)
            try f.answer(.token, with: .failure(code: "rate_limited", status: 429, retryAfter: 60))
            begin()
            f.launch()
            try f.recover()
            try f.command { f.engine.identify("B") }
            // Recovery of a hold uses the independent state pool.
            var intent = f.inFlight ? try f.server.take() : nil
            if let probe = intent, probe.op == .state {
                try f.deliver(probe, f.server.apply(probe))
                intent = try f.server.take(.intent)
            }
            if let intent { XCTAssertEqual(intent.op, .intent, f.trace) }
            XCTAssertEqual(f.record?.inFlight?.operation, .intent, f.trace)
            try f.command { f.engine.logout() }
            try f.settle([.state, .logout])
            XCTAssertEqual(f.record?.floors[.standard], f.inputs.now.addingTimeInterval(60), f.trace)
            XCTAssertNotNil(f.record?.guestVersion, f.trace)
            XCTAssertNil(f.server.devices[id]?.user, f.trace)
            if let intent {
                guard case .failure("stale_link", 409, _) = try f.server.apply(intent) else {
                    return XCTFail(f.trace)
                }
            } else {
                XCTAssertNotNil(f.interruptedAt, f.trace)
            }
        }
    }
}
