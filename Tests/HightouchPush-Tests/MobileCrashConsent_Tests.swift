import Foundation
import XCTest
@testable import HightouchPush

final class MobileCrashConsent_Tests: XCTestCase {
    private func choice(_ topic: String, _ status: HightouchPushSubscriptionStatus? = nil,
                        _ version: HightouchPushConsentVersion? = nil, intentOnly: Bool = false) -> ConsentRequest {
        ConsentRequest(operation: status == nil ? .profileRead : .profileWrite, pkid: "A",
                       topicId: topic, status: status, version: version, jwt: nil, intentOnly: intentOnly)
    }

    private func read(_ f: RecoveryFixture, _ topic: String) throws -> HightouchPushSubscription {
        var loaded: HightouchPushSubscription?
        f.engine.submit(choice(topic)) { if case .loaded(let value) = $0 { loaded = value } }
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
    // Sweep a foreground wake while a stale screen or unacknowledged PUT is
    // outstanding, and the subsequent cold start; don't invent consent writes.
    func testStaleScreenCannotOverwriteCompetingCommit() throws {
        try sweepCrashes { f, begin in
            try f.register()
            let topic = mobileID()
            let first = try read(f, topic)
            let stale = try read(f, topic)
            begin()
            var result: HightouchPushSubscriptionResult?
            f.engine.submit(choice(topic, .unsubscribed, first.version)) { result = $0 }
            try f.answer(.profileWrite)
            guard case .saved = result else { return XCTFail(f.trace) }
            f.engine.trigger()
            try f.recover()
            local(f, choice(topic, .subscribed, stale.version), .needsVersion(.invalidated))
            f.launch()
            try f.recover()
            XCTAssertFalse(f.inFlight, f.trace)
            XCTAssertEqual(try read(f, topic).status, .unsubscribed, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .profileWrite }.count, 1, f.trace)
        }
    }

    func testAmbiguousWriteIsReadBackButNeverReplayed() throws {
        try sweepCrashes { f, begin in
            try f.register()
            let topic = mobileID()
            let first = try read(f, topic)
            begin()
            var result: HightouchPushSubscriptionResult?
            f.engine.submit(choice(topic, .unsubscribed, first.version)) { result = $0 }
            let write = try f.server.take(.profileWrite)
            _ = try f.server.apply(write)
            f.engine.trigger()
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
            try f.register()
            let topic = mobileID()
            var version: HightouchPushConsentVersion?
            f.engine.submit(.init(operation: .guestRead, pkid: nil, topicId: topic, status: nil,
                                  version: nil, jwt: nil)) { if case .loaded(let value) = $0 { version = value.version } }
            try f.answer(.guestRead, with: .success(.init(outcome: "unchanged", warning: nil, snapshot: nil,
                                                         receipt: nil, data: ["topicId": topic, "consentStatus": "subscribed",
                                                         "source": "default", "guestPaused": false, "consentVersion": "v1"])))
            f.inputs.collection = false
            begin()
            f.engine.submit(.init(operation: .guestWrite, pkid: nil, topicId: topic, status: .unsubscribed,
                                  version: version, jwt: nil)) { _ in }
            let write = try f.server.take(.guestWrite)
            try f.deliver(write, .failure(code: "stale_link", status: 409, retryAfter: nil))
            try f.settle([.state])
            XCTAssertNil(f.record?.stateProbe, f.trace)
            XCTAssertEqual(f.operations.filter { $0 == .guestWrite }.count, 1, f.trace)
            // A crash before saving the probe obligation loses the entire
            // in-memory call; once committed, the probe must run even gated.
            if f.interruptedAt != 1 { XCTAssertTrue(f.operations.contains(.state), f.trace) }
        }
    }

    func testClosedGateKeepsDesiredLoginButDefersEnrollment() throws {
        for disabled in [false, true] {
            try sweepCrashes { f, begin in
                f.inputs.enabled = !disabled
                f.inputs.collection = disabled
                f.launch()
                begin()
                f.inputs.user = "A"
                try f.command { f.engine.identify("A") }
                try f.command { f.engine.observe("aaaa", fromOS: true) }
                XCTAssertFalse(f.inFlight, f.trace)
                XCTAssertEqual(f.record?.desired?.userId, "A", f.trace)
                f.inputs.enabled = true
                f.inputs.collection = true
                f.engine.trigger()
                try f.recover()
                try f.settle([.state, .register, .intent, .link])
                if f.record?.state == .unconfirmed {
                    XCTAssertNotNil(f.interruptedAt, f.trace)
                    f.engine.observe("aaaa", fromOS: true)
                    try f.settle([.register, .intent, .link])
                }
                XCTAssertEqual(f.server.history.first { $0.op == .register }?.fields["startLinkIntent"] as? Bool, true, f.trace)
                XCTAssertEqual(f.server.devices.values.first?.user, "A", f.trace)
                XCTAssertNotNil(f.record?.confirmed, f.trace)
            }
        }
    }

    func testDisabledAndCollectionOffGateConsentOrdinaryWorkAndSafety() throws {
        for disabled in [false, true] {
            try sweepCrashes { f, begin in
                try f.register(linked: true)
                f.inputs.enabled = !disabled
                f.inputs.collection = disabled
                let topic = mobileID()
                let blocked: HightouchPushSubscriptionResult = .unavailable(disabled ? .sdkDisabled : .dataCollectionDisabled)
                begin()
                try f.command { f.engine.identify("B") }
                f.engine.observe("bbbb", fromOS: true)
                try f.recover()
                local(f, choice(topic), blocked)
                local(f, choice(topic, .subscribed, .init(external: "v1")), blocked)
                if disabled {
                    local(f, choice(topic, intentOnly: true), blocked)
                    local(f, choice(topic, .unsubscribed, .init(external: "v1")), blocked)
                } else {
                    var version: HightouchPushConsentVersion?
                    f.engine.submit(choice(topic, intentOnly: true)) { if case .prepared(let value) = $0 { version = value } }
                    try f.answer(.profileRead)
                    var saved: HightouchPushSubscription?
                    f.engine.submit(choice(topic, .unsubscribed, version)) { if case .saved(let value) = $0 { saved = value } }
                    try f.answer(.profileWrite)
                    XCTAssertEqual(saved?.status, .unsubscribed, f.trace)
                }
                for op in [MobileOperation.logout, .wipe] {
                    f.inputs.enabled = !disabled
                    try f.command { f.engine.logout(wipe: op == .wipe) }
                    XCTAssertEqual(f.inFlight, !disabled, f.trace)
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
