import Foundation
import XCTest
@testable import HightouchPush

final class MobileCrashFailure_Tests: XCTestCase {
    func testStaleVersionsAndOccupiedTokenRetainBoundedConflictBudgets() throws {
        for (op, code) in [(MobileOperation.intent, "stale_link"), (.link, "stale_link"),
                           (.token, "stale_token"), (.token, "token_occupied")] {
            try sweepCrashes { f, begin in
                let id = try f.register()
                begin()
                if op == .token {
                    try f.command { f.engine.observe("bbbb", fromOS: true) }
                } else {
                    try f.command { f.engine.identify("A") }
                }
                var failures = 0
                for _ in 0..<6 {
                    try f.settle([.intent, op, .state]) { call in
                        guard call.op == op else { return nil }
                        failures += 1
                        return .failure(code: code, status: 409, retryAfter: nil)
                    }
                    if f.record?.blocked.values.first == code || op != .token { break }
                    // A token conflict can require a fresh OS observation after
                    // launch; token_occupied requires one even without a crash.
                    f.engine.observe("bbbb", fromOS: true)
                    try f.recover()
                }
                XCTAssertEqual(f.record?.blocked.values.first, code, f.trace)
                XCTAssertEqual(f.record?.conflicts.values.first, 3, f.trace)
                // At most one failed reply may have been lost before its commit.
                XCTAssertTrue((3...(f.interruptedAt == nil ? 3 : 4)).contains(failures), f.trace)
                XCTAssertEqual(f.engine.view.deviceId, id, f.trace)
                XCTAssertEqual(f.operations.filter { $0 == .register }.count, 1, f.trace)
                XCTAssertEqual(f.server.devices[id]?.token, "aaaa", f.trace)
                XCTAssertNil(f.server.devices[id]?.user, f.trace)
            }
        }
    }

    func testMetadataFallbackBlocksOnlyTheRejectedInput() throws {
        for op in [MobileOperation.register, .token] {
            try sweepCrashes { f, begin in
                if op == .register { f.launch() } else { try f.register() }
                begin()
                try f.command { f.engine.observe("bbbb", fromOS: true) }
                var writes = [MobileTestServer.Call]()
                for _ in 0..<3 {
                    try f.settle([op, .state]) { call in
                        guard call.op == op else { return nil }
                        writes.append(call)
                        return .failure(code: "invalid_request", status: 400, retryAfter: nil)
                    }
                    if f.record?.blocked.values.first == "invalid_request" { break }
                    f.engine.observe("bbbb", fromOS: true)
                    try f.recover()
                }
                XCTAssertEqual(f.record?.blocked.values.first, "invalid_request", f.trace)
                XCTAssertNotNil(writes.first?.fields["metadata"], f.trace)
                XCTAssertNil(writes.last?.fields["metadata"], f.trace)
                XCTAssertNotEqual(writes.first?.key, writes.last?.key, f.trace)
                XCTAssertEqual(Set(writes.compactMap(\.key)).count, 2, f.trace)
                f.engine.observe("cccc", fromOS: true)
                try f.recover()
                try f.confirmToken("cccc", operation: op)
                XCTAssertNotNil(f.server.history.last(where: { $0.op == op })?.fields["metadata"], f.trace)
            }
        }
    }

    func testRestoredContainerRequiresFreshCallbackAndNeverSeedsCachedUser() throws {
        try sweepCrashes { f, begin in
            f.inputs.cached = "aaaa"
            f.inputs.user = "restored"
            begin()
            f.launch()
            try f.recover()
            f.engine.observe("aaaa", fromOS: false)
            try f.recover()
            XCTAssertFalse(f.inFlight, f.trace)
            XCTAssertNil(f.record?.desired, f.trace)
            f.inputs.cached = "bbbb"
            f.engine.observe("bbbb", fromOS: true)
            try f.recover()
            try f.confirmToken("bbbb", operation: .register)
            XCTAssertNotNil(f.record?.guestVersion, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .register }.count, 1, f.trace)
            XCTAssertEqual(f.server.devices.values.first?.token, "bbbb", f.trace)
        }
    }

    func testDeniedStoreRecoveryNeverSendsWithAnOrphan() throws {
        // A denied Keychain add has no record boundary. Exercise the first
        // successful writer after denial, including its own orphan window.
        for denyKeychain in [true, false] {
            try sweepCrashes { f, begin in
                if !denyKeychain { f.inputs.crashAt = 1 }
                f.launch(store: denyKeychain ? MobileRecovery_Tests.DeniedStore() : nil)
                XCTAssertEqual(f.engine.view.unavailable, .credentialStorage)
                XCTAssertFalse(f.inFlight)
                XCTAssertNil(f.engine.view.deviceId)
                let orphan = try f.credentials.read(f.environment.key)
                XCTAssertEqual(orphan == nil, denyKeychain)
                f.inputs.crashed = false
                begin()
                f.launch()
                try f.recover()
                XCTAssertFalse(f.inFlight, f.trace)
                f.engine.observe("aaaa", fromOS: true)
                try f.recover()
                try f.confirmToken("aaaa", operation: .register)
                let registration = try XCTUnwrap(f.server.history.first { $0.op == .register })
                XCTAssertNotEqual(registration.credential, orphan, f.trace)
                XCTAssertEqual(registration.credential, try f.credentials.read(f.environment.key), f.trace)
            }
        }
    }

    func testInvalidProviderCannotBeRevivedBySameToken() throws {
        try sweepCrashes { f, begin in
            let id = try f.register()
            f.server.devices[id]?.provider = "invalid"
            begin()
            f.advance(3600)
            f.engine.trigger()
            try f.recover()
            try f.settle([.state, .token])
            XCTAssertEqual(f.record?.snapshot?.providerStatus, "invalid", f.trace)
            f.engine.observe("aaaa", fromOS: true)
            try f.recover()
            XCTAssertFalse(f.inFlight, f.trace)
            XCTAssertEqual(f.record?.snapshot?.providerStatus, "invalid", f.trace)
            f.engine.observe("bbbb", fromOS: true)
            try f.recover()
            try f.confirmToken("bbbb", operation: .token)
            XCTAssertEqual(f.record?.snapshot?.providerStatus, "active", f.trace)
            XCTAssertEqual(f.server.devices[id]?.tokenVersion, 2, f.trace)
        }
    }
}
