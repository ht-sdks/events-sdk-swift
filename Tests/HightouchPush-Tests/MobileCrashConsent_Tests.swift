import Foundation
import XCTest
@testable import HightouchPush

final class MobileCrashConsent_Tests: XCTestCase {
    private func profileWrite(topicId: String, status: HightouchPushSubscriptionStatus,
                              version: HightouchPushConsentVersion) -> ConsentRequest {
        .profileWrite(profileId: "A", topicId: topicId, status: status, version: version, jwt: nil)
    }

    private func read(_ f: RecoveryFixture, _ topic: String) throws -> HightouchPushSubscription {
        var loaded: HightouchPushSubscription?
        f.engine.submit(.profileRead(profileId: "A", topicId: topic, jwt: nil)) {
            if case .loaded(let value) = $0 { loaded = value }
        }
        try f.answer(.profileRead)
        return try XCTUnwrap(loaded, f.trace)
    }

    private func local(_ f: RecoveryFixture, _ request: ConsentRequest, _ expected: HightouchPushSubscriptionResult) {
        var result: HightouchPushSubscriptionResult?
        f.engine.submit(request) { result = $0 }
        f.engine.queue.sync {}
        XCTAssertEqual(result, expected, f.trace)
        XCTAssertFalse(f.inFlight, f.trace)
    }

    // Successful consent and ambiguous writes intentionally have no journal.
    // A plain wake does not save. Repeat the same OS token to exercise a real
    // persistence boundary with a stale screen or an unacknowledged PUT.
    func testStaleScreenCannotOverwriteCompetingCommit() throws {
        try sweepCrashes { f, begin in
            try f.register()
            let topic = mobileID()
            let first = try read(f, topic)
            let stale = try read(f, topic)
            begin()
            var result: HightouchPushSubscriptionResult?
            f.engine.submit(profileWrite(topicId: topic, status: .unsubscribed, version: first.choice.version)) { result = $0 }
            try f.answer(.profileWrite)
            guard case .saved = result else { return XCTFail(f.trace) }
            f.engine.observe("aaaa", fromOS: true)
            try f.recover()
            let outdated = profileWrite(topicId: topic, status: .subscribed, version: stale.choice.version)
            let restarted = f.interruptedAt != nil
            if restarted {
                local(f, outdated, .needsVersion(.invalidated))
            } else {
                // Independently read versions share the server's precondition,
                // not the local single-use flag of the winning write.
                f.engine.submit(outdated) { result = $0 }
                let rejected = try f.answer(.profileWrite)
                XCTAssertEqual(rejected.fields["expectedConsentVersion"] as? String, stale.choice.version.value, f.trace)
                XCTAssertEqual(result, .staleConsent, f.trace)
                local(f, outdated, .needsVersion(.alreadyUsed))
            }
            f.launch()
            try f.recover()
            XCTAssertFalse(f.inFlight, f.trace)
            XCTAssertEqual(try read(f, topic).status, .unsubscribed, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .profileWrite }.count, restarted ? 1 : 2, f.trace)
        }
    }

    func testAmbiguousWriteIsReadBackButNeverReplayed() throws {
        try sweepCrashes { f, begin in
            try f.register()
            let topic = mobileID()
            let first = try read(f, topic)
            begin()
            var result: HightouchPushSubscriptionResult?
            f.engine.submit(profileWrite(topicId: topic, status: .unsubscribed, version: first.choice.version)) { result = $0 }
            let write = try f.server.take(.profileWrite)
            _ = try f.server.apply(write)
            f.engine.observe("aaaa", fromOS: true)
            try f.recover()
            if f.interruptedAt == nil {
                try f.deliver(write, .ambiguous)
                try f.answer(.profileRead)
                guard case .indeterminate(let current) = result else { return XCTFail(f.trace) }
                XCTAssertEqual(current?.status, .unsubscribed, f.trace)
            } else {
                // No continuation survives a process death. Even a late
                // callback from the discarded writer cannot restart the PUT.
                write.reply(.ambiguous)
                XCTAssertFalse(f.inFlight, f.trace)
            }
            f.launch()
            try f.recover()
            XCTAssertFalse(f.inFlight, f.trace)
            XCTAssertEqual(try read(f, topic).status, .unsubscribed, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .profileWrite }.count, 1, f.trace)
        }
    }

    func testUnsubscribeProbeSurvivesCrashWithCollectionOff() throws {
        try sweepCrashes { f, begin in
            let id = try f.register()
            let topic = mobileID()
            var version: HightouchPushConsentVersion?
            f.engine.submit(.guestRead(topicId: topic)) {
                if case .loaded(let value) = $0 { version = value.choice.version }
            }
            try f.answer(.guestRead)
            let guestVersion = try XCTUnwrap(version, f.trace)
            f.server.devices[id]?.linkVersion += 2
            f.server.devices[id]?.sequence += 2
            f.inputs.collection = false
            begin()
            f.engine.submit(.guestWrite(topicId: topic, status: .unsubscribed, version: guestVersion)) { _ in }
            let write = try f.server.take(.guestWrite)
            try f.deliver(write, f.server.apply(write))
            try f.settle([.state])
            XCTAssertNil(f.record?.stateProbe, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .guestWrite }.count, 1, f.trace)
            // A crash before saving the probe obligation loses the entire
            // in-memory call; once committed, the probe must run even gated.
            if f.interruptedAt != 1 {
                XCTAssertTrue(f.operations.contains(.state), f.trace)
                XCTAssertEqual(f.record?.guestVersion, 2, f.trace)
            }
        }
    }

    func testClosedGateKeepsDesiredLoginButDefersEnrollment() throws {
        for disabled in [false, true] {
            try sweepCrashes { f, begin in
                f.inputs.enabled = !disabled
                f.inputs.collection = disabled
                f.launch()
                begin()
                try f.command { f.engine.identify("A") }
                var observationLaunch: String?
                try f.command {
                    observationLaunch = f.engine.runtime.launch
                    f.engine.observe("aaaa", fromOS: true)
                }
                XCTAssertFalse(f.inFlight, f.trace)
                XCTAssertEqual(f.record?.session?.userId, "A", f.trace)
                f.inputs.enabled = true
                f.inputs.collection = true
                f.engine.trigger()
                try f.recover()
                try f.settle([.state, .register, .link])
                if f.record?.state == .unconfirmed, observationLaunch != f.engine.runtime.launch {
                    f.engine.observe("aaaa", fromOS: true)
                    try f.settle([.register, .link])
                }
                let registration = try XCTUnwrap(f.server.history.first { $0.op == .register }, f.trace)
                XCTAssertEqual(registration.fields["startLinkIntent"] as? Bool, true, f.trace)
                let link = try XCTUnwrap(f.server.history.first { $0.op == .link }, f.trace)
                XCTAssertEqual(link.fields["intentRequestId"] as? String, registration.key, f.trace)
                XCTAssertEqual(link.fields["expectedLinkVersion"] as? Int, 0, f.trace)
                XCTAssertEqual(f.server.devices[registration.credential.deviceId]?.user, "A", f.trace)
                XCTAssertEqual(f.record?.confirmed?.key, link.key, f.trace)
                XCTAssertEqual(f.operations.filter { $0 != .state }, [.register, .link], f.trace)
            }
        }
    }

    func testDisabledAndCollectionOffGateConsentOrdinaryWorkAndSafety() throws {
        for disabled in [false, true] {
            try sweepCrashes { f, begin in
                let id = try f.register(linked: true)
                f.inputs.enabled = !disabled
                f.inputs.collection = disabled
                let topic = mobileID()
                let blocked: HightouchPushSubscriptionResult = .unavailable(disabled ? .sdkDisabled : .dataCollectionDisabled)
                begin()
                try f.command { f.engine.identify("B") }
                if !disabled {
                    try f.settle([.logout, .state])
                    XCTAssertNil(f.server.devices[id]?.user, f.trace)
                    XCTAssertEqual(f.record?.session?.userId, "B", f.trace)
                }
                f.engine.observe("bbbb", fromOS: true)
                try f.recover()
                let prepare = ConsentRequest.prepare(profileId: "A", topicId: topic, jwt: nil)
                local(f, .profileRead(profileId: "A", topicId: topic, jwt: nil), blocked)
                local(f, profileWrite(topicId: topic, status: .subscribed, version: .init(external: "v1")), blocked)
                if disabled {
                    local(f, prepare, blocked)
                    local(f, profileWrite(topicId: topic, status: .unsubscribed, version: .init(external: "v1")), blocked)
                } else {
                    var version: HightouchPushConsentVersion?
                    f.engine.submit(prepare) { if case .prepared(let choice) = $0 { version = choice.version } }
                    try f.answer(.profileRead)
                    let prepared = try XCTUnwrap(version, f.trace)
                    var saved: HightouchPushSubscription?
                    f.engine.submit(profileWrite(topicId: topic, status: .unsubscribed, version: prepared)) {
                        if case .saved(let value) = $0 { saved = value }
                    }
                    try f.answer(.profileWrite)
                    XCTAssertEqual(saved?.status, .unsubscribed, f.trace)
                }
                for op in [MobileOperation.logout, .wipe] {
                    f.inputs.enabled = !disabled
                    try f.command { f.engine.logout(wipe: op == .wipe) }
                    // A collection-off switch already detached A. B never linked.
                    XCTAssertEqual(f.inFlight, !disabled && op == .wipe, f.trace)
                    if disabled {
                        f.inputs.enabled = true
                        f.inputs.collection = false
                        f.engine.trigger()
                        try f.recover()
                    }
                    try f.settle([op, .state])
                    if op == .logout { XCTAssertNotNil(f.record?.guestVersion, f.trace) }
                }
                XCTAssertEqual(f.record?.deletion, .confirmed, f.trace)
                XCTAssertTrue(f.server.devices.isEmpty, f.trace)
            }
        }
    }
}
