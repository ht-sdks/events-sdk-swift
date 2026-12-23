import Foundation
import XCTest
@testable import HightouchPush

/// Measure the uninterrupted script, then fail each side of each record/index
/// rename once. `begin()` separates a scenario's preconditions from its trace;
/// the basic enrollment, link and safety traces also have their own sweeps.
/// This models losing the writer, not a power cut, a second crash in recovery,
/// or atomicity with Keychain, the network, or main-queue callbacks.
func sweepCrashes(file: StaticString = #filePath, line: UInt = #line,
                  _ script: (RecoveryFixture, () -> Void) throws -> Void) throws {
    func run(_ point: Int?) throws -> Int {
        let f = try RecoveryFixture()
        var armed = false
        try script(f) {
            XCTAssertFalse(armed, file: file, line: line)
            armed = true
            f.inputs.boundary = 0
            f.inputs.crashAt = point
        }
        XCTAssertTrue(armed, file: file, line: line)
        XCTAssertFalse(f.inFlight, f.trace, file: file, line: line)
        XCTAssertFalse(f.server.hasPending, f.trace, file: file, line: line)
        XCTAssertEqual(f.interruptedAt, point, f.trace, file: file, line: line)
        XCTAssertNil(f.engine.view.unavailable, f.trace, file: file, line: line)
        return f.inputs.boundary
    }
    let count = try run(nil)
    XCTAssertGreaterThan(count, 0, file: file, line: line)
    XCTAssertTrue(count.isMultiple(of: 2), file: file, line: line)
    for index in 0..<count { _ = try run(index + 1) }
}

extension RecoveryFixture {
    var trace: String { "boundary \(interruptedAt ?? inputs.crashAt ?? 0): \(operations)" }

    /// Preserve the configured destination (including removal of a region),
    /// scripted server, clock and stores, but no writer, timers, JWTs or launch ID.
    func recover() throws {
        engine.queue.sync {}
        guard inputs.crashed else { return }
        XCTAssertNil(interruptedAt, trace)
        interruptedAt = inputs.boundary
        inputs.crashed = false
        inputs.crashAt = nil
        inputs.boundary = 0
        if let restartFacade {
            try restartFacade(self)
        } else {
            let target = engine.queue.sync { engine.target }
            launch(legacy: target == nil, destination: target)
        }
        // A decommission may still mask the old environment until its DELETE.
        XCTAssertNotEqual(engine.view.unavailable, .credentialStorage, trace)
    }

    /// Only reissue a host command lost *before* its first commit. In that
    /// case hold dispatch at bootstrap until the host restores its input.
    func command(_ issue: () -> Void) throws {
        let before = inputs.boundary
        issue()
        let lost = inputs.crashed && inputs.boundary == before + 1
        let enabled = inputs.enabled
        if lost { inputs.enabled = false }
        try recover()
        inputs.enabled = enabled
        if lost { issue() }
    }

    func deliver(_ call: MobileTestServer.Call, _ response: MobileResponse) throws {
        call.reply(response)
        try recover()
    }

    /// A restart may insert evidence probes or replay a journaled request.
    /// Always apply results to the independent server before acknowledging.
    func settle(_ allowed: Set<MobileOperation>,
                reply: (MobileTestServer.Call) throws -> MobileResponse? = { _ in nil }) throws {
        for _ in 0..<16 {
            guard inFlight else { return }
            let call = try server.take()
            XCTAssertTrue(allowed.contains(call.op), trace)
            try deliver(call, reply(call) ?? server.apply(call))
        }
        XCTFail("Did not settle: \(trace)")
    }

    /// Only a restart since this callback can justify asking APNs again.
    func observeAndConfirmToken(_ token: String, operation: MobileOperation) throws {
        func observeAndSettle() throws {
            engine.observe(token, fromOS: true)
            try recover()
            try settle([operation, .state])
        }
        let expectedHash = mobileHash(Data(token.utf8))
        let launch = engine.runtime.launch
        try observeAndSettle()
        if engine.runtime.launch != launch, record?.acknowledged?.hash != expectedHash {
            try observeAndSettle()
        }
        XCTAssertEqual(record?.acknowledged?.hash, expectedHash, trace)
    }
}
