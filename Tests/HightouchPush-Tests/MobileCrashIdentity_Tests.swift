import Foundation
import XCTest
@testable import HightouchPush

final class MobileCrashIdentity_Tests: XCTestCase {
    private let jwt = "first.payload.signature"

    func testParkedLinkAllowsHeartbeatUnsubscribeAndSafetyOrSwitch() throws {
        for next in [MobileOperation.logout, .wipe, .intent] {
            try sweepCrashes { f, begin in
                let id = try f.register()
                f.engine.identify("A")
                try f.answer(.intent)
                begin()
                func rejectA(_ call: MobileTestServer.Call) -> MobileResponse? {
                    guard call.op == .link, call.fields["userId"] as? String == "A" else { return nil }
                    return .failure(code: "jwt_missing", status: 401, retryAfter: nil)
                }
                try f.settle([.link, .state], reply: rejectA)
                XCTAssertEqual(f.record?.authBlock, .missing, f.trace)
                f.advance(3600)
                f.engine.trigger()
                try f.recover()
                try f.settle([.token, .state, .link], reply: rejectA)
                XCTAssertEqual(f.record?.acknowledged?.time, f.inputs.now, f.trace)
                XCTAssertEqual(f.record?.authBlock, .missing, f.trace)

                let unsubscribe = ConsentRequest(operation: .profileWrite, pkid: "A", topicId: mobileID(),
                                                 status: .unsubscribed, version: .init(external: "v1"), jwt: nil)
                var result: HightouchPushSubscriptionResult?
                f.engine.submit(unsubscribe) { result = $0 }
                try f.answer(.profileWrite, with: .success(.init(outcome: "accepted", warning: nil,
                                                                snapshot: nil, receipt: nil, data: [:])))
                XCTAssertEqual(result, .savedUnverified(warning: nil), f.trace)
                if next == .intent {
                    try f.command { f.engine.identify("B") }
                    try f.settle([.intent, .state, .link]) { call in
                        if call.op == .link { XCTAssertEqual(call.fields["userId"] as? String, "B", f.trace) }
                        return nil
                    }
                    XCTAssertEqual(f.server.devices[id]?.user, "B", f.trace)
                    XCTAssertEqual(f.record?.confirmed?.key, f.server.devices[id]?.link, f.trace)
                } else {
                    try f.command { f.engine.logout(wipe: next == .wipe) }
                    try f.settle([next, .state])
                    if next == .wipe {
                        XCTAssertEqual(f.record?.deletion, .confirmed, f.trace)
                        XCTAssertNil(f.server.devices[id], f.trace)
                    } else {
                        XCTAssertNotNil(f.record?.guestVersion, f.trace)
                        XCTAssertNil(f.server.devices[id]?.intent, f.trace)
                    }
                }
                XCTAssertNil(f.record?.authBlock, f.trace)
            }
        }
    }

    private final class Observer: HightouchPushAuthDelegate {
        func hightouchPush(didFailAuthentication failure: HightouchPushAuthFailure) {
            XCTFail("Committed link reported \(failure.error)")
        }
    }

    func testLostCommittedLinkUsesReceiptAfterJWTExpiry() throws {
        try sweepCrashes { f, begin in
            let observer = Observer()
            f.host.delegate = { observer }
            let id = try f.register()
            f.engine.identify("A", jwt: jwt)
            try f.answer(.intent)
            let link = try f.server.take(.link)
            _ = try f.server.apply(link)
            f.server.expiredJWT = link.jwt
            begin()
            try f.deliver(link, .ambiguous)
            f.advance(2)
            try f.recover()
            try f.settle([.state]) { probe in
                XCTAssertEqual(probe.fields["requestId"] as? String, link.key, f.trace)
                return nil
            }
            XCTAssertEqual(f.record?.confirmed?.key, link.key, f.trace)
            XCTAssertEqual(f.record?.confirmed?.verified, true, f.trace)
            XCTAssertNil(f.record?.authBlock, f.trace)
            XCTAssertEqual(f.server.devices[id]?.user, "A", f.trace)
            let delivered = expectation(description: "auth callbacks drained")
            DispatchQueue.main.async { delivered.fulfill() }
            wait(for: [delivered], timeout: 2)
        }
    }

    @available(tvOS 13.0, *)
    private final class HeldProvider: HightouchPushAuthDelegate {
        let requested = XCTestExpectation(description: "provider suspended")
        let returned = XCTestExpectation(description: "late answer returned")
        var pending: CheckedContinuation<String?, Never>?

        func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String? {
            defer { returned.fulfill() }
            return await withCheckedContinuation {
                pending = $0
                requested.fulfill()
            }
        }
    }

    func testLogoutAndSameUserFenceOldProviderContinuationAndResponse() throws {
        guard #available(tvOS 13.0, *) else { throw XCTSkip("Requires an async JWT provider") }
        try sweepCrashes { f, begin in
            let provider = HeldProvider()
            var delegate: HeldProvider? = provider
            f.host.delegate = { delegate }
            let id = try f.register()
            let ended = expectation(description: "first login superseded")
            f.engine.identify("A") { result in
                XCTAssertEqual(result, .superseded)
                ended.fulfill()
            }
            try f.answer(.intent)
            wait(for: [provider.requested], timeout: 2)
            delegate = nil
            // Explicit input wins the first link while the cancelled provider
            // is still suspended. Hold both its answer and the server reply.
            f.engine.setJWT(jwt, userId: "A")
            let previous = try f.server.take(.link)
            let late = try f.server.apply(previous)
            let first = try XCTUnwrap(f.record?.session?.id)
            begin()
            try f.command { f.engine.logout() }
            try f.settle([.state, .logout])
            try f.command { f.engine.identify("A") }
            XCTAssertNotEqual(f.record?.session?.id, first, f.trace)
            provider.pending?.resume(returning: "late.payload.signature")
            wait(for: [provider.returned], timeout: 2)
            previous.reply(late)
            try f.settle([.state, .intent, .link]) { call in
                XCTAssertNil(call.jwt, f.trace)
                return nil
            }
            XCTAssertEqual(f.server.devices[id]?.user, "A", f.trace)
            XCTAssertEqual(f.record?.confirmed?.key, f.server.devices[id]?.link, f.trace)
            XCTAssertNotEqual(f.record?.confirmed?.key, previous.key, f.trace)
            XCTAssertEqual(f.record?.confirmed?.verified, false, f.trace)
            let second = try XCTUnwrap(f.record?.session?.id)
            XCTAssertNil(f.engine.queue.sync { f.engine.cache.current(userId: "A", sessionId: second) }, f.trace)
            wait(for: [ended], timeout: 2)
        }
    }

    func testSameAndDifferentEnvironmentFenceLateRepliesAndDecommission() throws {
        try sweepCrashes { f, begin in
            let id = try f.register()
            f.engine.observe("bbbb", fromOS: true)
            let token = try f.server.take(.token)
            let result = try f.server.apply(token)
            begin()
            f.engine.configure(f.environment, host: f.host)
            try f.recover()
            token.reply(result)
            XCTAssertEqual(f.record?.acknowledged?.version, 1, f.trace)
            try f.settle([.state])
            XCTAssertEqual(f.record?.acknowledged?.version, 2, f.trace)
            try f.command { f.engine.identify("A") }
            // If interrupted before handoff the journal is probed first.
            var intent = try f.server.take()
            if intent.op == .state {
                try f.deliver(intent, f.server.apply(intent))
                intent = try f.server.take(.intent)
            }
            XCTAssertEqual(intent.op, .intent, f.trace)
            let late = try f.server.apply(intent)
            let next = try MobileEnvironment(appId: f.environment.appId, region: .awsUsEast2)
            f.engine.configure(next, host: f.host)
            try f.recover()
            XCTAssertNil(f.engine.view.deviceId, f.trace)
            XCTAssertNil(try f.credentials.read(next.key), f.trace)
            XCTAssertEqual(try f.records.index().active, f.environment, f.trace)
            try f.settle([.wipe, .state])
            intent.reply(late)
            XCTAssertNil(f.record?.desired, f.trace)
            XCTAssertNil(f.record?.intent, f.trace)
            XCTAssertTrue(f.server.history.allSatisfy { $0.environment == f.environment }, f.trace)
            XCTAssertNil(f.server.devices[id], f.trace)
            XCTAssertNil(try f.records.load(f.environment), f.trace)
            XCTAssertNil(try f.credentials.read(f.environment.key), f.trace)
            XCTAssertEqual(try f.records.index().active, next, f.trace)
            XCTAssertNotEqual(f.engine.view.deviceId, id, f.trace)
        }
    }

    func testUnverifiedLinkReverifiesOnceOnlyOnExplicitJWT() throws {
        try sweepCrashes { f, begin in
            let id = try f.register(linked: true)
            let first = try XCTUnwrap(f.record?.confirmed)
            XCTAssertFalse(first.verified)
            begin()
            f.engine.trigger()
            try f.recover()
            XCTAssertFalse(f.inFlight, f.trace)
            XCTAssertEqual(f.record?.confirmed?.key, first.key, f.trace)
            try f.command { f.engine.identify("A", jwt: jwt) }
            try f.settle([.state, .intent, .link]) { call in
                // Enforcement began after the first link. A launch loses
                // in-memory JWTs, so an interrupted sign-in may park.
                guard call.op == .link && call.jwt == nil else { return nil }
                return .failure(code: "jwt_missing", status: 401, retryAfter: nil)
            }
            if f.record?.authBlock == .missing {
                f.engine.setJWT(jwt, userId: "A")
                try f.settle([.link])
            }
            f.engine.identify("A", jwt: jwt)
            try f.recover()
            XCTAssertEqual(f.record?.confirmed?.verified, true, f.trace)
            XCTAssertEqual(f.record?.confirmed?.key, f.server.devices[id]?.link, f.trace)
            XCTAssertEqual(f.server.history.filter { $0.jwt == jwt }.count, 1, f.trace)
        }
    }
}
