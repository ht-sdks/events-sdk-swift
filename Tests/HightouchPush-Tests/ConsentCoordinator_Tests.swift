import XCTest
@testable import HightouchPush

final class ConsentCoordinator_Tests: XCTestCase {
    private let coordinator = ConsentCoordinator()
    private let topic = "b2ed807f-1a9a-4a20-882c-65875422cfeb"
    private let device = "a73db5c5-9f4b-4fd8-a6d4-fd6b213eec65"
    private var sent: [MobileRequest] = []
    private var tokens: [String?] = []

    private func context(environment: String = "app", session: String? = "login", generation: String = "install",
                         link: Int? = nil, seconds: TimeInterval = 0) -> ConsentContext {
        ConsentContext(environmentKey: environment, sessionId: session, generation: generation, deviceId: device,
                       guestLinkVersion: link, now: Date(timeIntervalSince1970: seconds))
    }

    private func read(_ pkid: String = "A", prepare: Bool = false) -> ConsentRequest {
        ConsentRequest(operation: .profileRead, pkid: pkid, topicId: topic, status: nil,
                       version: nil, jwt: "a.b.c", intentOnly: prepare)
    }

    private func write(_ version: HightouchPushConsentVersion?, pkid: String = "A",
                       topicId: String? = nil) -> ConsentRequest {
        ConsentRequest(operation: .profileWrite, pkid: pkid, topicId: topicId ?? topic,
                       status: .unsubscribed, version: version, jwt: "a.b.c")
    }

    private func guest(_ version: HightouchPushConsentVersion? = nil) -> ConsentRequest {
        ConsentRequest(operation: version == nil ? .guestRead : .guestWrite, pkid: nil, topicId: topic,
                       status: version == nil ? nil : .subscribed, version: version, jwt: nil)
    }

    private func success(_ outcome: String, _ data: [String: Any], warning: String? = nil) -> MobileResponse {
        .success(MobileEnvelope(outcome: outcome, warning: warning, snapshot: nil, receipt: nil, data: data))
    }

    private func preference(_ version: String, status: HightouchPushSubscriptionStatus = .unsubscribed,
                            source: HightouchPushSubscription.Source = .default) -> MobileResponse {
        success("unchanged", [
            "topicId": topic, "consentVersion": version, "consentStatus": status.rawValue,
            "source": source.rawValue
        ])
    }

    /// Without scripted responses even one attempted send fails the test.
    private func run(_ request: ConsentRequest, in scope: ConsentContext? = nil,
                     _ responses: MobileResponse...) -> HightouchPushSubscriptionResult {
        var remaining = responses[...]
        var results: [HightouchPushSubscriptionResult] = []
        coordinator.submit(request, context: scope ?? context(), send: { [self] request, jwt, complete in
            sent.append(request)
            tokens.append(jwt)
            guard let response = remaining.popFirst() else { return XCTFail("Unexpected \(request)") }
            complete(response)
        }, completion: { results.append($0) })
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(results.count, 1)
        return results.first ?? .superseded
    }

    func testReadAndUnchangedWriteUseTheDisplayedVersionEvenAfterAnotherRead() {
        guard case .loaded(let first) = run(read(), preference("first")),
              case .loaded(let second) = run(read(), preference("second")) else { return XCTFail() }
        XCTAssertEqual(first.topicId, topic)
        XCTAssertEqual(first.source, .default)
        XCTAssertEqual(sent[0].bodyFields as? [String: String], ["profileId": "A", "topicId": topic])
        let copy = first.version
        guard case .saved(let saved) = run(write(copy), preference("after")) else { return XCTFail() }
        XCTAssertEqual(sent[2].bodyFields as? [String: String], [
            "profileId": "A", "topicId": topic, "expectedConsentVersion": "first", "consentStatus": "unsubscribed"
        ])
        XCTAssertEqual(run(write(first.version)), .needsVersion(.alreadyUsed))
        let stale = MobileResponse.failure(code: "stale_consent", status: 409, retryAfter: nil)
        XCTAssertEqual(run(write(second.version), stale), .staleConsent)
        XCTAssertEqual(sent.last?.bodyFields["expectedConsentVersion"] as? String, "second")
        XCTAssertEqual(run(write(second.version)), .needsVersion(.alreadyUsed))
        XCTAssertEqual(run(write(saved.version), success("accepted", [:])), .savedUnverified(warning: nil))
        XCTAssertEqual(sent.last?.bodyFields["expectedConsentVersion"] as? String, "after")
        XCTAssertEqual(tokens, Array(repeating: "a.b.c", count: 5))
    }

    func testIntentOnlyAndUnverifiedWarningAreCompleteWithoutAFullRead() {
        let prepared = run(read(prepare: true), success("accepted", ["consentVersion": "intent"], warning: "jwt_missing"))
        guard case .prepared(let version) = prepared else { return XCTFail() }
        XCTAssertEqual(sent.first?.bodyFields["intentOnly"] as? Bool, true)
        XCTAssertEqual(run(write(version), success("accepted", ["extra": true], warning: "jwt_expired")),
                       .savedUnverified(warning: .expired))
        XCTAssertEqual(run(write(version)), .needsVersion(.alreadyUsed))
        XCTAssertEqual(sent.map(\.operation), [.profileRead, .profileWrite])
    }

    func testVersionBindsExactUTF8TopicEnvironmentSessionGenerationAndAge() {
        guard case .loaded(let displayed) = run(read("é"), preference("version")) else { return XCTFail() }
        let version = displayed.version
        let choice = write(version, pkid: "é")
        XCTAssertEqual(run(write(nil)), .needsVersion(.missing))
        XCTAssertEqual(run(write(version, pkid: "e\u{301}")), .needsVersion(.mismatched))
        XCTAssertEqual(run(write(version, pkid: "é", topicId: device)), .needsVersion(.mismatched))
        XCTAssertEqual(run(choice, in: context(environment: "other")), .needsVersion(.mismatched))
        XCTAssertEqual(run(choice, in: context(session: "new login")), .needsVersion(.mismatched))
        XCTAssertEqual(run(choice, in: context(generation: "new install")), .needsVersion(.mismatched))
        XCTAssertEqual(run(guest(version), in: context(session: nil, link: 0)), .needsVersion(.mismatched))
        XCTAssertEqual(run(choice, in: context(seconds: 86_400)), .needsVersion(.expired))
        coordinator.invalidate()
        XCTAssertEqual(run(choice), .needsVersion(.invalidated))
    }

    func testExternalVersionsAreProfileOnlyAndBoundOnFirstUse() {
        let version = HightouchPushConsentVersion(external: "imported")
        let copy = version
        XCTAssertEqual(run(write(.init(external: ""))), .needsVersion(.missing))
        XCTAssertEqual(run(guest(version), in: context(session: nil, link: 1)), .needsVersion(.mismatched))
        XCTAssertEqual(run(write(version), .failure(code: "jwt_missing", status: 401, retryAfter: nil)),
                       .authenticationFailed(.missing))
        XCTAssertEqual(run(write(version, pkid: "B")), .needsVersion(.mismatched))
        XCTAssertEqual(run(write(version, topicId: device)), .needsVersion(.mismatched))
        XCTAssertEqual(run(write(version), success("accepted", [:])), .savedUnverified(warning: nil))
        XCTAssertEqual(run(write(copy)), .needsVersion(.alreadyUsed))
        XCTAssertFalse(String(describing: version).contains("imported"))
    }

    func testGuestChoiceMatchingDefaultStillWritesExplicitConsentWithDisplayedVersion() {
        let scope = context(session: nil, link: 0)
        XCTAssertEqual(run(guest(), in: context(session: nil)), .notGuest)
        XCTAssertEqual(run(guest(), in: context(link: 0)), .notGuest)
        guard case .loaded(let initial) = run(guest(), in: scope, preference("old", status: .subscribed)) else {
            return XCTFail()
        }
        XCTAssertEqual(initial.status, .subscribed)
        XCTAssertEqual(initial.source, .default)
        let update = guest(initial.version)
        XCTAssertEqual(run(update, in: context(session: nil, link: 2)), .needsVersion(.mismatched))
        guard case .saved(let saved) = run(update, in: scope, preference("new", status: .subscribed, source: .explicit))
        else { return XCTFail() }
        XCTAssertEqual(saved.status, .subscribed)
        XCTAssertEqual(saved.source, .explicit)
        XCTAssertEqual(sent.last?.bodyFields["consentStatus"] as? String, "subscribed")
        XCTAssertEqual(sent.last?.bodyFields["expectedConsentVersion"] as? String, "old")
        XCTAssertEqual(sent.last?.bodyFields["deviceId"] as? String, device)
        XCTAssertEqual(sent.last?.bodyFields["expectedLinkVersion"] as? Int, 0)
        XCTAssertEqual(run(update, in: scope), .needsVersion(.alreadyUsed))
        XCTAssertEqual(run(guest(saved.version), in: scope, .failure(code: "stale_link", status: 409, retryAfter: nil)),
                       .notGuest)
        XCTAssertEqual(sent.last?.bodyFields["expectedConsentVersion"] as? String, "new")
        XCTAssertEqual(run(guest(saved.version), in: scope), .needsVersion(.alreadyUsed))
        XCTAssertEqual(sent.map(\.operation), [.guestRead, .guestWrite, .guestWrite])
        XCTAssertTrue(tokens.allSatisfy { $0 == nil })
    }

    func testDefinitiveFailuresKeepVersionUntilStaleConsent() {
        guard case .loaded(let displayed) = run(read(), preference("choice")) else { return XCTFail() }
        let update = write(displayed.version)
        let errors: [(Int, String, HightouchPushSubscriptionResult)] = [
            (401, "jwt_invalid", .authenticationFailed(.invalid)),
            (403, "jwt_subject_mismatch", .authenticationFailed(.subjectMismatch)),
            (429, "rate_limited", .deferred("rate_limited")),
            (503, "verification_unavailable", .deferred("verification_unavailable")),
            (503, "policy_unavailable", .deferred("policy_unavailable")),
            (403, "forbidden", .rejected("forbidden")),
            (422, "invalid_topic_channel", .rejected("invalid_topic_channel")),
            (400, "parent_model_unmapped", .rejected("parent_model_unmapped")),
            (409, "stale_consent", .staleConsent)
        ]
        for (status, code, expected) in errors {
            XCTAssertEqual(run(update, .failure(code: code, status: status, retryAfter: nil)), expected)
        }
        XCTAssertEqual(run(update), .needsVersion(.alreadyUsed))
        XCTAssertTrue(sent.dropFirst().allSatisfy { $0.operation == .profileWrite })
    }

    func testAmbiguousWriteRereadsExactlyOnceWithoutReplaying() {
        guard case .loaded(let displayed) = run(read(), preference("first")) else { return XCTFail() }
        let result = run(write(displayed.version), .ambiguous, preference("current"))
        guard case .indeterminate(let current?) = result else { return XCTFail() }
        XCTAssertEqual(current.status, .unsubscribed)
        XCTAssertEqual(run(write(displayed.version)), .needsVersion(.alreadyUsed))
        XCTAssertEqual(sent.map(\.operation), [.profileRead, .profileWrite, .profileRead])
        XCTAssertEqual(tokens, ["a.b.c", "a.b.c", nil], "Use the current scoped token for the follow-up read")
        XCTAssertEqual(sent.last?.bodyFields as? [String: String], ["profileId": "A", "topicId": topic])
        XCTAssertEqual(run(write(current.version), success("applied", [:]),
                           .failure(code: "forbidden", status: 403, retryAfter: nil)), .indeterminate(current: nil))
        XCTAssertEqual(sent.count, 5)
    }

    func testGuestAmbiguousRereadKeepsGuestScopeAndStopsAfterOneFailure() {
        let scope = context(session: nil, link: 3)
        guard case .loaded(let initial) = run(guest(), in: scope, preference("old"))
        else { return XCTFail() }
        let update = guest(initial.version)
        XCTAssertEqual(run(update, in: scope, .ambiguous, .ambiguous), .indeterminate(current: nil))
        XCTAssertEqual(run(update, in: scope), .needsVersion(.alreadyUsed))
        XCTAssertEqual(sent.map(\.operation), [.guestRead, .guestWrite, .guestRead])
        XCTAssertEqual(sent.first?.body, sent.last?.body)
        XCTAssertTrue(tokens.allSatisfy { $0 == nil })
    }

    func testLocalRefusalAndSupersessionDoNotConsumeDisplayedVersion() {
        guard case .loaded(let displayed) = run(read(), preference("first")) else { return XCTFail() }
        XCTAssertEqual(run(write(displayed.version, topicId: "invalid")), .rejected("invalid_request"))
        let update = write(displayed.version)
        XCTAssertEqual(run(update, .failure(code: "superseded", status: 400, retryAfter: nil)), .superseded)
        XCTAssertEqual(run(update, success("accepted", [:])), .savedUnverified(warning: nil))
    }

    func testCompetingWriteWaitsThenFailsAndUnrelatedTopicIsIndependent() {
        guard case .loaded(let first) = run(read(), preference("first")),
              case .loaded(let second) = run(read(), preference("second")) else { return XCTFail() }
        var replies: [(MobileResponse) -> Void] = []
        var results: [HightouchPushSubscriptionResult] = []
        for version in [first.version, second.version] {
            coordinator.submit(write(version), context: context(), send: { _, _, reply in replies.append(reply) },
                               completion: { results.append($0) })
        }
        XCTAssertEqual(replies.count, 1)
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(run(write(.init(external: "other"), topicId: device), success("accepted", [:])),
                       .savedUnverified(warning: nil))
        replies.first?(success("accepted", [:]))
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(results, [.savedUnverified(warning: nil), .needsVersion(.invalidated)])
    }

    func testInvalidationCompletesQueuedCallsOnceAndFencesLateReread() {
        var replies: [(MobileResponse) -> Void] = []
        var results: [HightouchPushSubscriptionResult] = []
        let send: ConsentCoordinator.Send = { _, _, complete in replies.append(complete) }
        let complete: ConsentCoordinator.Completion = { results.append($0) }
        coordinator.submit(write(.init(external: "first")), context: context(), send: send, completion: complete)
        coordinator.submit(read(), context: context(), send: send, completion: complete)
        replies.first?(.ambiguous)
        replies.first?(success("accepted", [:]))
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(replies.count, 2)
        let staleReply = replies.last
        coordinator.invalidate()
        coordinator.submit(read(), context: context(), send: send, completion: complete)
        staleReply?(preference("late"))
        XCTAssertEqual(results, [.superseded, .superseded])
        replies.last?(.ambiguous)
        XCTAssertEqual(results, [.superseded, .superseded, .deferred("ambiguous")])
    }
}
