import XCTest
@testable import HightouchPush

@available(tvOS 13.0, *)
final class JWTCache_Tests: XCTestCase {
    private let queue = DispatchQueue(label: "JWTCache_Tests")
    private lazy var cache = JWTCache(queue: queue)

    private final class Provider: HightouchPushAuthDelegate {
        let reply: (String, HightouchPushJWTRequestReason) async -> String?

        init(_ reply: @escaping (String, HightouchPushJWTRequestReason) async -> String?) {
            self.reply = reply
        }

        func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String? {
            await reply(userId, reason)
        }
    }

    func testWireCodes() throws {
        let codes: [HightouchPushJWTError: String] = [
            .missing: "jwt_missing", .invalid: "jwt_invalid", .expired: "jwt_expired",
            .subjectMismatch: "jwt_subject_mismatch", .verificationUnavailable: "verification_unavailable"
        ]
        for (error, code) in codes {
            let data = try JSONEncoder().encode(error)
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"\(code)\"")
            XCTAssertEqual(try JSONDecoder().decode(HightouchPushJWTError.self, from: data), error)
        }
    }

    func testShapeAndByteLimitWithoutVerifyingClaims() {
        let limit = "a.b." + String(repeating: "x", count: 4092)
        XCTAssertTrue(JWTCache.valid(limit))
        XCTAssertTrue(JWTCache.valid("not-json._-.signature"))
        for jwt in [limit + "x", "", ".b.c", "a..c", "a.b.", "a.b", "a.b.c.d", "a.b. c",
                    "a.b.c,", "a.\tb.c", "a.b.c\r\n", "a.b.c\u{0}", "a.b.c\u{00A0}"] {
            XCTAssertFalse(JWTCache.valid(jwt))
        }
    }

    func testExactUserAndSessionBindingAndRejectedTokenGuard() {
        queue.sync {
            let user = "caf\u{e9}"
            cache.set("a.b.c", userId: user, sessionId: "1")
            XCTAssertNil(cache.current(userId: "cafe\u{301}", sessionId: "1"))
            XCTAssertNil(cache.current(userId: user, sessionId: "2"))
            cache.set("a.b.d", userId: user, sessionId: "1")
            cache.reject("a.b.c", userId: user, sessionId: "1", error: .subjectMismatch)
            cache.reject(nil, userId: user, sessionId: "1", error: .missing)
            cache.set("a.b.c", userId: user, sessionId: "1")
            XCTAssertEqual(cache.current(userId: user, sessionId: "1"), "a.b.d")
            cache.reject("a.b.d", userId: user, sessionId: "1", error: .expired)
            XCTAssertNil(cache.current(userId: user, sessionId: "1"))
            cache.set("a.b.c", userId: "other", sessionId: "1")
            XCTAssertEqual(cache.current(userId: "other", sessionId: "1"), "a.b.c")
            cache.reset()
            XCTAssertNil(cache.current(userId: "other", sessionId: "1"))
        }
    }

    func testOldSessionRejectionCannotEvictOrBlockSameTokenAfterSignIn() {
        queue.sync {
            cache.set("a.b.c", userId: "u", sessionId: "old")
            cache.reset()
            cache.set("a.b.c", userId: "u", sessionId: "new")
            cache.reject("a.b.c", userId: "u", sessionId: "old", error: .subjectMismatch)
            XCTAssertEqual(cache.current(userId: "u", sessionId: "new"), "a.b.c")
            cache.set("a.b.other", userId: "u", sessionId: "new")
            cache.set("a.b.c", userId: "u", sessionId: "new")
            XCTAssertEqual(cache.current(userId: "u", sessionId: "new"), "a.b.c")
        }
    }

    private func jwt(expiresIn seconds: Int) -> String {
        let exp = Int(Date().timeIntervalSince1970) + seconds
        let payload = Data("{\"exp\":\(exp)}".utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }

    func testExpiryUsesInjectedClockForTheSixtySecondMargin() {
        let now = Date(timeIntervalSince1970: 1_600_000_000)
        let cache = JWTCache(queue: queue, now: { now })
        let payload = Data("{\"exp\":1600000061}".utf8).base64EncodedString()
        let jwt = "header.\(payload).signature"
        let provider = Provider { _, _ in XCTFail("Not expiring yet"); return nil }
        var current: String?
        queue.sync {
            cache.token(userId: "A", sessionId: "1", explicit: jwt, delegate: provider, reason: .initial) {
                current = $0
            }
        }
        XCTAssertEqual(current, jwt)
    }

    func testChecksExpiryBeforeUseAndCoalescesRefresh() {
        let expiring = jwt(expiresIn: 30)
        let fresh = jwt(expiresIn: 3600)
        let called = expectation(description: "one provider invocation")
        called.assertForOverFulfill = true
        let finished = expectation(description: "both callers receive the new token")
        finished.expectedFulfillmentCount = 2
        let provider = Provider { [queue] user, reason in
            dispatchPrecondition(condition: .notOnQueue(queue))
            XCTAssertEqual(user, "u")
            XCTAssertEqual(reason, .expiring)
            called.fulfill()
            return fresh
        }
        queue.sync {
            cache.token(userId: "u", sessionId: "s", explicit: fresh, delegate: provider, reason: .initial) {
                XCTAssertEqual($0, fresh)
            }
            cache.set(expiring, userId: "u", sessionId: "s")
            cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: nil, reason: .initial) {
                XCTAssertEqual($0, expiring)
            }
            for _ in 0..<2 {
                cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: provider, reason: .initial) { [queue] in
                    dispatchPrecondition(condition: .onQueue(queue))
                    XCTAssertEqual($0, fresh)
                    finished.fulfill()
                }
            }
        }
        wait(for: [called, finished], timeout: 2)
        queue.sync { XCTAssertEqual(cache.current(userId: "u", sessionId: "s"), fresh) }
    }

    func testInvalidExplicitDoesNotFallBackAndProviderCannotRestoreSubjectMismatch() {
        let done = expectation(description: "rejected provider answer")
        let provider = Provider { _, reason in
            XCTAssertEqual(reason, .rejected(.subjectMismatch))
            return "a.b.c"
        }
        queue.sync {
            cache.set("a.b.c", userId: "u", sessionId: "s")
            cache.token(userId: "u", sessionId: "s", explicit: "bad", delegate: provider, reason: .initial) {
                XCTAssertNil($0)
            }
            XCTAssertEqual(cache.current(userId: "u", sessionId: "s"), "a.b.c")
            cache.reject("a.b.c", userId: "u", sessionId: "s", error: .subjectMismatch)
            cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: provider, reason: .rejected(.subjectMismatch)) {
                XCTAssertNil($0)
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 2)
    }

    func testDelegateCannotRefreshWithTheJustRejectedToken() {
        for error in [HightouchPushJWTError.expired, .invalid] {
            let done = expectation(description: "no retry using \(error)")
            let provider = Provider { _, _ in "a.b.rejected" }
            queue.sync {
                cache.set("a.b.rejected", userId: "u", sessionId: "s")
                cache.reject("a.b.rejected", userId: "u", sessionId: "s", error: error)
                cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: provider, reason: .rejected(error)) {
                    XCTAssertNil($0)
                    done.fulfill()
                }
            }
            wait(for: [done], timeout: 2)
            queue.sync { XCTAssertNil(cache.current(userId: "u", sessionId: "s")) }
        }
    }

    func testLaterRejectionsInSameSessionCanRefreshAgain() {
        for replacement in ["a.b.first", "a.b.second"] {
            let done = expectation(description: "fresh token for this rejection")
            let provider = Provider { _, reason in
                XCTAssertEqual(reason, .rejected(.expired))
                return replacement
            }
            queue.sync {
                let old = cache.current(userId: "u", sessionId: "s") ?? "a.b.initial"
                cache.set(old, userId: "u", sessionId: "s")
                cache.reject(old, userId: "u", sessionId: "s", error: .expired)
                cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: provider, reason: .rejected(.expired)) {
                    XCTAssertEqual($0, replacement)
                    done.fulfill()
                }
            }
            wait(for: [done], timeout: 2)
        }
    }

    func testResetAndExplicitTokensResolveWaitersAndFenceLateAnswers() {
        for action in ["reset", "setter", "explicit"] {
            let started = expectation(description: action)
            let processed = expectation(description: "late answer discarded: \(action)")
            let completed = expectation(description: "both waiters: \(action)")
            completed.expectedFulfillmentCount = 2
            completed.assertForOverFulfill = true
            var reply: CheckedContinuation<String?, Never>?
            let provider = Provider { _, reason in
                XCTAssertEqual(reason, .initial)
                return await withCheckedContinuation {
                    reply = $0
                    started.fulfill()
                }
            }
            queue.sync {
                for _ in 0..<2 {
                    cache.token(userId: "u", sessionId: action, explicit: nil, delegate: provider, reason: .initial) {
                        XCTAssertEqual($0, action == "reset" ? nil : "a.b.new")
                        completed.fulfill()
                    }
                }
            }
            wait(for: [started], timeout: 2)
            queue.sync {
                cache.didProcessProviderAnswer = { processed.fulfill() }
                switch action {
                case "reset":
                    cache.reset()
                    cache.set("a.b.new", userId: "u", sessionId: action)
                case "setter":
                    cache.set("a.b.new", userId: "u", sessionId: action)
                default:
                    cache.token(userId: "u", sessionId: action, explicit: "a.b.new", delegate: provider, reason: .initial) {
                        XCTAssertEqual($0, "a.b.new")
                    }
                }
            }
            wait(for: [completed], timeout: 2)
            reply?.resume(returning: "a.b.stale")
            wait(for: [processed], timeout: 2)
            queue.sync {
                XCTAssertEqual(cache.current(userId: "u", sessionId: action), "a.b.new")
            }
        }
    }

    func testTimeoutDoesNotWaitForProviderOrConsumeANewerRequest() {
        cache = JWTCache(queue: queue, timeout: 0.2)
        let started = expectation(description: "uncooperative provider started")
        let timedOut = expectation(description: "provider timed out")
        timedOut.assertForOverFulfill = true
        let replacementStarted = expectation(description: "same provider called again")
        let processed = expectation(description: "timed-out answer discarded")
        let completed = expectation(description: "new request completed")
        var staleReply: CheckedContinuation<String?, Never>?
        var newReply: CheckedContinuation<String?, Never>?
        let provider = Provider { _, reason in
            await withCheckedContinuation {
                if reason == .initial {
                    staleReply = $0
                    started.fulfill()
                } else {
                    newReply = $0
                    replacementStarted.fulfill()
                }
            }
        }
        queue.sync {
            cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: provider, reason: .initial) {
                XCTAssertNil($0)
                timedOut.fulfill()
            }
        }
        wait(for: [started, timedOut], timeout: 2, enforceOrder: true)
        queue.sync {
            cache.didProcessProviderAnswer = { processed.fulfill() }
            cache.token(userId: "u", sessionId: "s", explicit: nil, delegate: provider, reason: .rejected(.expired)) {
                XCTAssertEqual($0, "a.b.new")
                completed.fulfill()
            }
        }
        wait(for: [replacementStarted], timeout: 2)
        staleReply?.resume(returning: "a.b.stale")
        wait(for: [processed], timeout: 2)
        queue.sync {
            cache.didProcessProviderAnswer = nil
            XCTAssertNil(cache.current(userId: "u", sessionId: "s"))
        }
        newReply?.resume(returning: "a.b.new")
        wait(for: [completed], timeout: 2)
        queue.sync { XCTAssertEqual(cache.current(userId: "u", sessionId: "s"), "a.b.new") }
    }
}
