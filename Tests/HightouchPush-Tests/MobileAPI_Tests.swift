import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import Hightouch
@testable import HightouchPush

final class MobileAPI_Tests: XCTestCase {
    private let app = "11111111-1111-4111-8111-1111111111aa"
    private let device = "22222222-2222-4222-8222-2222222222bb"
    private let key = "33333333-3333-4333-8333-3333333333cc"
    private let intent = "44444444-4444-4444-8444-4444444444dd"
    private let topic = "55555555-5555-4555-8555-5555555555ee"
    private let secret = String(repeating: "A", count: 43)
    private let jwt = "header.claims.signature"
    private let base = "https://api.us-east-1.hightouch.com/v1/mobile"

    private var credential: InstallationCredential {
        InstallationCredential(deviceId: device, generation: key, secret: secret)
    }

    private func wire(_ request: MobileRequest, jwt: String?) throws -> URLRequest {
        try request.urlRequest(environment: MobileEnvironment(appId: app.uppercased(), region: .awsUsEast1),
                               credential: credential, jwt: jwt)
    }

    private func fields(_ request: MobileRequest) throws -> [String: Any] {
        let body = try XCTUnwrap(wire(request, jwt: nil).httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    func testGoldenRequests() throws {
        let fixtures: [(MobileOperation, String, String, MobileRequest.Payload, String?)] = try [
            (.register, "POST", "devices",
             .register(.init(deviceId: device, token: "01af",
                             metadata: ["osNotificationPermission": "not_determined", "os": "iOS"], startLinkIntent: true)),
             #"{"deviceId":"\#(device)","metadata":{"os":"iOS","osNotificationPermission":"not_determined"},"platform":"ios","startLinkIntent":true,"token":"01af"}"#),
            (.register, "POST", "devices",
             .register(.init(deviceId: device, token: "01af")),
             #"{"deviceId":"\#(device)","platform":"ios","token":"01af"}"#),
            (.token, "PUT", "devices/token",
             .token(.init(deviceId: device, token: "ffee", expectedTokenVersion: 5, metadata: ["locale": "en_US"])),
             #"{"deviceId":"\#(device)","expectedTokenVersion":5,"metadata":{"locale":"en_US"},"token":"ffee"}"#),
            (.intent, "PUT", "devices/link-intent",
             .intent(.init(deviceId: device, expectedLinkVersion: 0)),
             #"{"deviceId":"\#(device)","expectedLinkVersion":0}"#),
            (.link, "PUT", "devices/link",
             .link(.init(deviceId: device, expectedLinkVersion: 1, intentRequestId: intent, userId: " U ")),
             #"{"deviceId":"\#(device)","expectedLinkVersion":1,"intentRequestId":"\#(intent)","userId":" U "}"#),
            (.logout, "DELETE", "devices/link",
             .logout(.init(deviceId: device, expectedLinkVersion: 100, cancelIntent: intent.uppercased())), nil),
            (.wipe, "DELETE", "devices", .wipe(.init(deviceId: device, expectedLinkVersion: 0)), nil),
            (.state, "POST", "devices/state", .state(.init(deviceId: device, requestId: key.uppercased())),
             #"{"deviceId":"\#(device)","requestId":"\#(key)"}"#),
            (.guestRead, "POST", "devices/subscriptions/read",
             .guestRead(.init(deviceId: device, expectedLinkVersion: 0, topicId: topic)),
             #"{"deviceId":"\#(device)","expectedLinkVersion":0,"topicId":"\#(topic)"}"#),
            (.guestWrite, "PUT", "devices/subscriptions",
             .guestWrite(.init(deviceId: device, expectedLinkVersion: 0, topicId: topic,
                               consentStatus: .unsubscribed, expectedConsentVersion: "v1")),
             #"{"consentStatus":"unsubscribed","deviceId":"\#(device)","expectedConsentVersion":"v1","expectedLinkVersion":0,"topicId":"\#(topic)"}"#),
            (.profileRead, "POST", "subscriptions/read",
             .profileRead(.init(profileId: "U", topicId: topic.uppercased(), intentOnly: true)),
             #"{"intentOnly":true,"profileId":"U","topicId":"\#(topic)"}"#),
            (.profileWrite, "PUT", "subscriptions",
             .profileWrite(.init(profileId: "U", topicId: topic, consentStatus: .subscribed, expectedConsentVersion: "v2")),
             #"{"consentStatus":"subscribed","expectedConsentVersion":"v2","profileId":"U","topicId":"\#(topic)"}"#)
        ]
        XCTAssertEqual(Set(fixtures.map { $0.0 }), Set(MobileOperation.allCases))
        for (op, method, path, payload, expected) in fixtures {
            let keyed = [.register, .token, .intent, .link, .logout, .wipe].contains(op)
            let model = try MobileRequest(payload, key: keyed ? key.uppercased() : nil)
            XCTAssertEqual(model.operation, op)
            let request = try wire(model, jwt: jwt)
            XCTAssertEqual(request.url?.absoluteString, "\(base)/\(path)")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.httpMethod, method)
            XCTAssertEqual(request.httpBody, expected.map { Data($0.utf8) }, "\(op)")
            var headers = [
                "accept": "application/json", "user-agent": "analytics-ios/\(Analytics.version())",
                "x-hightouch-app-id": app
            ]
            if keyed { headers["idempotency-key"] = key }
            if op != .profileRead && op != .profileWrite { headers["x-hightouch-device-secret"] = secret }
            if op == .profileRead || op == .profileWrite || op == .link { headers["authorization"] = "Bearer \(jwt)" }
            if method == "DELETE" {
                headers["x-hightouch-device-id"] = device
                headers["x-hightouch-link-version"] = op == .logout ? "100" : "0"
                if op == .logout { headers["x-hightouch-cancel-intent"] = intent }
                XCTAssertNil(request.httpBodyStream)
            } else {
                headers["content-type"] = "application/json"
            }
            let actual = (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: actual), headers, "\(op)")
            if !keyed { XCTAssertThrowsError(try MobileRequest(payload, key: key)) }
        }
    }

    func testStrictInputsAndOptionalFields() throws {
        for token in ["", "0g", "AA", "a"] {
            XCTAssertThrowsError(try MobileRequest(.register(.init(deviceId: device, token: token))))
            XCTAssertThrowsError(try MobileRequest(.token(.init(deviceId: device, token: token, expectedTokenVersion: 1))))
        }
        XCTAssertThrowsError(try MobileRequest(.register(.init(deviceId: device, token: "aa", metadata: ["jwt": jwt]))))
        XCTAssertThrowsError(try MobileRequest(.state(.init(deviceId: "22222222-2222-1222-8222-2222222222bb"))))
        XCTAssertThrowsError(try MobileRequest(.state(.init(deviceId: "22222222-2222-4222-0222-2222222222bb"))))
        XCTAssertThrowsError(try MobileRequest(.state(.init(deviceId: device, requestId: "invalid"))))
        XCTAssertThrowsError(try MobileRequest(.logout(.init(deviceId: device, expectedLinkVersion: -1))))
        XCTAssertThrowsError(try MobileRequest(.logout(.init(deviceId: device, expectedLinkVersion: 0, cancelIntent: ""))))
        #if arch(arm64) || arch(x86_64)
        XCTAssertThrowsError(try MobileRequest(.wipe(.init(deviceId: device, expectedLinkVersion: 9_007_199_254_740_992))))
        #endif
        XCTAssertThrowsError(try MobileRequest(.profileRead(.init(profileId: " \n", topicId: topic))))
        XCTAssertThrowsError(try MobileRequest(.guestRead(.init(deviceId: device, expectedLinkVersion: 0, topicId: ""))))
        XCTAssertThrowsError(try MobileRequest(.profileWrite(.init(
            profileId: "U", topicId: topic, consentStatus: .subscribed, expectedConsentVersion: ""))))
        XCTAssertThrowsError(try MobileRequest(.guestWrite(.init(
            deviceId: device, expectedLinkVersion: 0, topicId: topic, consentStatus: .subscribed, expectedConsentVersion: ""))))
        let logout = try MobileRequest(.logout(.init(deviceId: device, expectedLinkVersion: 0, cancelIntent: nil)))
        XCTAssertNil(try wire(logout, jwt: nil).value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"))
        let metadata = ["sdkVersion": "2", "timezone": "not/a/zone", "os": "a\n", "osNotificationPermission": "unknown",
                        "deviceModel": String(repeating: "🦉", count: 129)]
        let register = try MobileRequest(.register(.init(deviceId: device, token: "abcd", metadata: metadata, startLinkIntent: false)))
        XCTAssertEqual(try fields(register)["metadata"] as? [String: String], ["sdkVersion": "2"])
        XCTAssertEqual(try fields(register)["startLinkIntent"] as? Bool, false)
        XCTAssertFalse(String(reflecting: register).contains("abcd"))
        XCTAssertFalse(String(reflecting: register.payload).contains("abcd"))
    }

    func testIdentityAndMetadataDistinguishControlsFromFormatCharacters() throws {
        func link(_ user: String) throws -> MobileRequest {
            try MobileRequest(.link(.init(deviceId: device, expectedLinkVersion: 1, intentRequestId: intent, userId: user)))
        }
        func profile(_ user: String) throws -> MobileRequest {
            try MobileRequest(.profileRead(.init(profileId: user, topicId: topic)))
        }
        let joined = " A\u{200D}B "
        XCTAssertTrue(validMobileUser(joined))
        XCTAssertEqual(try fields(link(joined))["userId"] as? String, joined)
        XCTAssertEqual(try fields(profile(joined))["profileId"] as? String, joined)
        for invalid in ["", "  ", "a\u{0}b", "a\nb", "a\u{7F}b", "a\u{9F}b"] {
            XCTAssertFalse(validMobileUser(invalid))
            XCTAssertThrowsError(try link(invalid))
            XCTAssertThrowsError(try profile(invalid))
        }
        let register = try MobileRequest(.register(.init(deviceId: device, token: "abcd",
                                                        metadata: ["deviceModel": joined, "os": "a\u{9F}b"])))
        XCTAssertEqual(try fields(register)["metadata"] as? [String: String], ["deviceModel": joined])
    }

    func testLifecycleKeysAndCredentialScope() throws {
        let intent = try MobileRequest.Payload.intent(.init(deviceId: app, expectedLinkVersion: 0))
        let logout = try MobileRequest.Payload.logout(.init(deviceId: app, expectedLinkVersion: 0))
        XCTAssertThrowsError(try MobileRequest(.state(.init(deviceId: device)), key: key))
        XCTAssertThrowsError(try MobileRequest(intent, key: "invalid"))
        for payload in [intent, logout] {
            let request = try MobileRequest(payload)
            XCTAssertNotNil(request.key)
            XCTAssertThrowsError(try wire(request, jwt: nil))
        }
    }

    func testLimitIsOnFinalUTF8BytesAndJWTIsSuppliedAtSendTime() throws {
        func link(_ id: String) throws -> MobileRequest {
            try MobileRequest(.link(.init(deviceId: device, expectedLinkVersion: 1, intentRequestId: intent, userId: id)), key: key)
        }
        let raw = "  e\u{301}  "
        let request = try link(raw)
        XCTAssertEqual(Array(try XCTUnwrap(fields(request)["userId"] as? String).utf8), Array(raw.utf8))
        let padding = 16 * 1024 - (try XCTUnwrap(request.body)).count
        let full = raw + String(repeating: "x", count: padding)
        XCTAssertEqual(try link(full).body?.count, 16 * 1024)
        XCTAssertThrowsError(try link(full + "a")) {
            XCTAssertEqual($0 as? MobileRequestError, .payloadTooLarge)
        }
        let first = try wire(request, jwt: nil)
        let authorized = try wire(request, jwt: jwt)
        XCTAssertNil(first.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(authorized.value(forHTTPHeaderField: "Authorization"), "Bearer \(jwt)")
        XCTAssertEqual(first.httpBody, authorized.httpBody)
        for invalid in ["a.b.c\r\n", "a.b.c,d", "a.b", "a.b." + String(repeating: "c", count: 4093)] {
            XCTAssertThrowsError(try wire(request, jwt: invalid))
        }
    }

    private func decode(_ status: Int, _ json: String, for request: MobileRequest, retry: String? = nil) -> MobileResponse {
        let response = HTTPURLResponse(url: URL(string: base)!, statusCode: status, httpVersion: nil,
                                       headerFields: retry.map { ["Retry-After": $0] })
        return MobileResponse.decode(Data(json.utf8), response: response, error: nil, request: request, deviceId: device)
    }

    func testReceiptsAreNestedIncludingGuestNoOpAndReplayWarnings() throws {
        let state = try MobileRequest(.state(.init(deviceId: device, requestId: key.uppercased())))
        let snapshot = #""deviceId":"\#(device)","linkState":"guest","linkVersion":0,"tokenVersion":1,"stateSeq":1,"providerStatus":"invalid","linkVerified":false"#
        let bare = #"{"requestId":"\#(key)","outcome":"unchanged","data":{\#(snapshot)}}"#
        guard case .success(let read) = decode(200, bare, for: state) else { return XCTFail() }
        XCTAssertNil(read.receipt)
        XCTAssertEqual(read.snapshot?.providerStatus, .invalid)
        XCTAssertEqual(read.snapshot?.linkState, .guest)
        let noop = #"{"requestId":"\#(app)","outcome":"unchanged","data":{\#(snapshot),"requestId":"\#(key)","outcome":"noop"}}"#
        guard case .success(let cancelled) = decode(200, noop, for: state) else { return XCTFail() }
        XCTAssertEqual(cancelled.receipt, key)
        XCTAssertEqual(cancelled.snapshot, read.snapshot)
        let replay = #"{"requestId":"\#(app)","outcome":"duplicate","warning":"jwt_expired","data":{\#(snapshot),"requestId":"\#(key)","outcome":"applied"}}"#
        guard case .success(let result) = decode(200, replay, for: state) else { return XCTFail() }
        XCTAssertEqual(result.warning, .expired)
        XCTAssertEqual(result.outcome, .duplicate)
        XCTAssertEqual(result.receipt, key)
        let mutation = try MobileRequest(.logout(.init(deviceId: device, expectedLinkVersion: 0)), key: key)
        guard case .ambiguous = decode(200, bare, for: mutation) else { return XCTFail("Missing mutation receipt") }
        guard case .success = decode(200, noop, for: mutation) else { return XCTFail("Missing noop") }
        for bad in ["", "{}", bare.replacingOccurrences(of: device, with: app),
                    bare.replacingOccurrences(of: "guest", with: "other"),
                    bare.replacingOccurrences(of: "invalid", with: "other"),
                    bare.replacingOccurrences(of: "unchanged", with: "warning"),
                    bare.replacingOccurrences(of: "unchanged", with: "accepted"),
                    bare.replacingOccurrences(of: #""linkVersion":0"#, with: #""linkVersion":-1"#),
                    bare.replacingOccurrences(of: #""tokenVersion":1"#, with: #""tokenVersion":0"#),
                    bare.replacingOccurrences(of: #""stateSeq":1"#, with: #""stateSeq":0"#),
                    bare.replacingOccurrences(of: snapshot, with: snapshot + #","requestId":null"#),
                    bare.replacingOccurrences(of: snapshot, with: snapshot + #","outcome":"noop""#),
                    replay.replacingOccurrences(of: "jwt_expired", with: "verification_unavailable"),
                    replay.replacingOccurrences(of: #""jwt_expired""#, with: "null"),
                    noop.replacingOccurrences(of: key, with: intent), noop.replacingOccurrences(of: "noop", with: "other")] {
            guard case .ambiguous = decode(200, bad, for: state) else { return XCTFail("Invalid probe accepted") }
        }
    }

    func testWipeAndConsentSuccessShapes() throws {
        let wipe = try MobileRequest(.wipe(.init(deviceId: device, expectedLinkVersion: 0)), key: key)
        let revoked = #"{"requestId":"\#(key)","outcome":"duplicate","data":{"revoked":true}}"#
        guard case .success(let deletion) = decode(200, revoked, for: wipe) else { return XCTFail() }
        XCTAssertNil(deletion.receipt)
        XCTAssertNil(deletion.snapshot)
        guard case .revoked = deletion.payload else { return XCTFail() }
        guard case .ambiguous = decode(200, revoked.replacingOccurrences(of: "true", with: "1"), for: wipe) else {
            return XCTFail("A malformed answer must not erase the credential")
        }
        let prepare = try MobileRequest(.profileRead(.init(profileId: "U", topicId: topic, intentOnly: true)))
        let version = #"{"requestId":"\#(key)","outcome":"accepted","data":{"consentVersion":"v1"}}"#
        guard case .success(let prepared) = decode(200, version, for: prepare) else { return XCTFail() }
        guard case .prepared("v1") = prepared.payload else { return XCTFail() }
        XCTAssertFalse(String(reflecting: prepared.payload).contains("v1"))
        let write = try MobileRequest(.profileWrite(.init(profileId: "U", topicId: topic, consentStatus: .subscribed,
                                                         expectedConsentVersion: "v1")))
        let accepted = #"{"requestId":"\#(key)","outcome":"accepted","warning":"jwt_missing","data":{}}"#
        guard case .success(let unverified) = decode(200, accepted, for: write) else { return XCTFail() }
        XCTAssertEqual(unverified.warning, .missing)
        guard case .acceptedBlind = unverified.payload else { return XCTFail() }
        let additive = accepted.replacingOccurrences(of: "{}", with: #"{"futureField":true}"#)
        guard case .success = decode(200, additive, for: write) else { return XCTFail("Additive metadata rejected") }
        for field in ["topicId", "source", "consentStatus", "consentVersion"] {
            for value in ["true", "null"] {
                let disclosed = additive.replacingOccurrences(of: "futureField", with: field)
                    .replacingOccurrences(of: "true", with: value)
                guard case .ambiguous = decode(200, disclosed, for: write) else {
                    return XCTFail("Blind write unexpectedly disclosed \(field)")
                }
            }
        }
        let read = try MobileRequest(.guestRead(.init(deviceId: device, expectedLinkVersion: 0, topicId: topic)))
        let guest = #"{"requestId":"\#(key)","outcome":"unchanged","data":{"topicId":"\#(topic)","consentVersion":"v2","consentStatus":"subscribed","source":"default"}}"#
        guard case .success(let value) = decode(200, guest, for: read) else { return XCTFail() }
        guard case .preference(let preference) = value.payload else { return XCTFail() }
        XCTAssertEqual(preference.version, "v2")
        XCTAssertEqual(preference.status, .subscribed)
        XCTAssertEqual(preference.source, .default)
        guard case .ambiguous = decode(200, accepted, for: read) else { return XCTFail() }
        let guestWrite = try MobileRequest(.guestWrite(.init(deviceId: device, expectedLinkVersion: 0, topicId: topic,
                                                             consentStatus: .subscribed, expectedConsentVersion: "v2")))
        let explicit = #"{"requestId":"\#(key)","outcome":"unchanged","data":{"topicId":"\#(topic)","consentVersion":"v3","consentStatus":"subscribed","source":"explicit"}}"#
        guard case .success(let saved) = decode(200, explicit, for: guestWrite) else { return XCTFail() }
        guard case .preference(let choice) = saved.payload else { return XCTFail() }
        XCTAssertEqual(choice.source, .explicit)
        XCTAssertEqual(choice.version, "v3")
        let profile = try MobileRequest(.profileRead(.init(profileId: "U", topicId: topic, intentOnly: false)))
        guard case .success = decode(200, explicit, for: profile),
              case .success = decode(200, explicit, for: write),
              case .ambiguous = decode(200, version, for: profile),
              case .ambiguous = decode(200, explicit, for: prepare),
              case .ambiguous = decode(200, accepted, for: guestWrite) else { return XCTFail("Wrong consent shape") }
        for bad in [guest.replacingOccurrences(of: topic, with: app), guest.replacingOccurrences(of: "v2", with: ""),
                    guest.replacingOccurrences(of: "subscribed", with: "unknown"),
                    guest.replacingOccurrences(of: "default", with: "unknown")] {
            guard case .ambiguous = decode(200, bad, for: read) else { return XCTFail("Invalid preference accepted") }
        }
    }

    func testConsentVersionIdentityAndSharedUse() {
        let binding = ConsentBinding(epoch: UUID(), environmentKey: "test", sessionId: "session", generation: key,
                                     subject: .profile(Data("U".utf8)), topicId: topic)
        let original = HightouchPushSubscriptionChoice(profileId: "U", topicId: topic, externalVersion: "opaque")
        let copy = original
        let independent = HightouchPushSubscriptionChoice(profileId: "U", topicId: topic, externalVersion: "opaque")
        XCTAssertEqual(copy, original)
        XCTAssertNotEqual(original, independent)
        XCTAssertFalse(String(reflecting: original).contains("opaque"))
        let now = Date()
        XCTAssertNil(original.version.beginWrite(for: binding, now: now))
        copy.version.consume()
        XCTAssertEqual(original.version.beginWrite(for: binding, now: now), .alreadyUsed)
        XCTAssertNil(independent.version.beginWrite(for: binding, now: now))
        XCTAssertNotEqual(HightouchPushSubscriptionResult.prepared(original), .prepared(independent))
    }

    func testStatusFirstAndSanitizedErrors() throws {
        let request = try MobileRequest(.state(.init(deviceId: device)))
        let cases = [
            (404, "", "mobile_not_enabled"), (429, "WAF", "rate_limited"),
            (401, #"{"code":"installation_invalid"}"#, "installation_invalid"),
            (401, #"{"code":"jwt_expired"}"#, "jwt_expired"),
            (403, #"{"code":"jwt_subject_mismatch"}"#, "jwt_subject_mismatch"),
            (409, #"{"code":"stale_link"}"#, "stale_link"),
            (409, #"{"code":"mobile_import_disabled"}"#, "http_409"),
            (409, #"{"code":"installation_invalid"}"#, "http_409"),
            (400, #"{"code":"\#(jwt)"}"#, "http_400"),
            (503, #"{"code":"verification_unavailable"}"#, "verification_unavailable"),
            (503, #"{"code":"policy_unavailable"}"#, "policy_unavailable")
        ]
        for (status, body, expected) in cases {
            guard case .failure(let code, let actual, let retry) = decode(status, body, for: request, retry: "45") else {
                return XCTFail("Expected definitive \(status)")
            }
            XCTAssertEqual(actual, status)
            XCTAssertEqual(code, expected)
            XCTAssertEqual(retry, 45)
        }
        for (status, body) in [(302, ""), (408, ""), (425, #"{"code":"invalid_request"}"#),
                               (500, ""), (502, ""), (503, ""), (503, #"{"code":"dependency_unavailable"}"#),
                               (504, #"{"code":"installation_invalid"}"#)] {
            guard case .ambiguous = decode(status, body, for: request) else { return XCTFail("Expected ambiguous \(status)") }
        }
    }

    func testRetryAfterHTTPDateAndMalformedHeader() throws {
        let request = try MobileRequest(.state(.init(deviceId: device)))
        func retry(_ header: String) -> TimeInterval? {
            guard case .failure("rate_limited", 429, let delay) = decode(429, "", for: request, retry: header) else {
                XCTFail("Expected throttle")
                return nil
            }
            return delay
        }
        let future = try XCTUnwrap(retry("Fri, 01 Jan 2100 00:00:00 GMT"))
        XCTAssertEqual(future, Date(timeIntervalSince1970: 4_102_444_800).timeIntervalSinceNow, accuracy: 2)
        XCTAssertEqual(retry("Sun, 06 Nov 1994 08:49:37 GMT"), 0)
        XCTAssertNil(retry("yesterday"))
        XCTAssertNil(retry("-1"))
    }

    func testServerObservesTransmittedHeadersAndBody() throws {
        let server = MobileTestServer()
        let environment = try MobileEnvironment(appId: app, region: .awsUsEast1)
        let installation = credential
        let register = try MobileRequest(.register(.init(deviceId: device, token: "abcd", startLinkIntent: true)), key: key)
        _ = server.send(register, environment: environment, credential: installation, jwt: jwt) { _ in }
        let registration = try server.take(.register)
        XCTAssertNil(registration.jwt)
        XCTAssertEqual(registration.fields["platform"] as? String, "ios")
        XCTAssertEqual(registration.key, key)
        guard case .success(let pending) = try server.apply(registration) else { return XCTFail() }
        XCTAssertEqual(pending.snapshot?.linkState, .linkPending)

        let link = try MobileRequest(.link(.init(deviceId: device, expectedLinkVersion: 0, intentRequestId: key, userId: "U")))
        _ = server.send(link, environment: environment, credential: installation, jwt: jwt) { _ in }
        let linking = try server.take(.link)
        XCTAssertEqual(linking.jwt, jwt)
        guard case .success(let linked) = try server.apply(linking) else { return XCTFail() }
        XCTAssertEqual(linked.snapshot?.linkState, .linked)
        XCTAssertEqual(linked.snapshot?.linkVerified, true)
    }

    func testRedirectsAreDeclinedEvenOnTheSameHost() throws {
        let request = try MobileRequest(.state(.init(deviceId: device)))
        let wireRequest = try wire(request, jwt: nil)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: wireRequest)
        let redirect = try XCTUnwrap(HTTPURLResponse(url: URL(string: base)!, statusCode: 307, httpVersion: nil, headerFields: nil))
        let declined = expectation(description: "Declined")
        MobileRedirectDelegate().urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: wireRequest) {
            XCTAssertNil($0)
            declined.fulfill()
        }
        wait(for: [declined], timeout: 1)
    }

    func testTransportRecognizesPlainTextWAFResponse() throws {
        let client = MobileAPIClient(protocolClasses: [PlainTextThrottle.self])
        let request = try MobileRequest(.state(.init(deviceId: device)))
        let done = expectation(description: "Throttle")
        client.send(request, environment: try MobileEnvironment(appId: app, region: .awsUsEast1), credential: credential, jwt: nil) {
            defer { done.fulfill() }
            guard case .failure("rate_limited", 429, nil) = $0 else { return XCTFail("Expected a WAF throttle") }
        }
        wait(for: [done], timeout: 5)
    }

    func testTransportRejectsInvalidJWTBeforeStartingTask() throws {
        let client = MobileAPIClient(protocolClasses: [PlainTextThrottle.self])
        let request = try MobileRequest(.profileRead(.init(profileId: "user", topicId: topic)))
        let environment = try MobileEnvironment(appId: app, region: .awsUsEast1)
        let done = expectation(description: "Local JWT rejection")
        let handle = client.send(request, environment: environment, credential: credential, jwt: "a.b.c,d") {
            defer { done.fulfill() }
            guard case .failure("jwt_invalid", 401, nil) = $0 else { return XCTFail("Expected invalid JWT") }
        }
        XCTAssertFalse(handle is URLSessionTask)
        wait(for: [done], timeout: 5)
    }

    func testTransportTimeoutIsAmbiguous() throws {
        try assertAmbiguousTransport(TimeoutProtocol.self)
    }

    func testTransportCancellationInFlightIsAmbiguous() throws {
        try assertAmbiguousTransport(PendingProtocol.self, cancel: true)
    }

    #if !canImport(FoundationNetworking)
    // swift-corelibs-foundation traps in URLProtocolClient.wasRedirectedTo.
    func testTransportRefusesRedirectWithoutSendingToDestination() throws {
        try assertAmbiguousTransport(RedirectProtocol.self)
    }
    #endif

    private func assertAmbiguousTransport(_ stub: MobileStubProtocol.Type, cancel: Bool = false) throws {
        let client = MobileAPIClient(protocolClasses: [stub])
        let request = try MobileRequest(.state(.init(deviceId: device)))
        let environment = try MobileEnvironment(appId: app, region: .awsUsEast1)
        let started = expectation(forNotification: stub.started, object: nil, handler: nil)
        let done = expectation(description: "Ambiguous transport result")
        let handle = client.send(request, environment: environment, credential: credential, jwt: nil) {
            defer { done.fulfill() }
            guard case .ambiguous = $0 else { return XCTFail("Expected an ambiguous result") }
        }
        wait(for: [started], timeout: 5)
        if cancel { handle.cancel() }
        wait(for: [done], timeout: 5)
    }
}

private class MobileStubProtocol: URLProtocol {
    class var started: Notification.Name { Notification.Name(String(reflecting: self) + ".started") }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        NotificationCenter.default.post(name: Self.started, object: nil)
    }
    override func stopLoading() {}
}

private final class PlainTextThrottle: MobileStubProtocol {
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("Too many requests".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class TimeoutProtocol: MobileStubProtocol {
    override func startLoading() {
        super.startLoading()
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
    }
}

private final class PendingProtocol: MobileStubProtocol {}

#if !canImport(FoundationNetworking)
private final class RedirectProtocol: MobileStubProtocol {
    override func startLoading() {
        let destination = URL(string: "https://redirect.invalid/devices/state")!
        guard request.url != destination else {
            XCTFail("Mobile client followed the redirect")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": destination.absoluteString])!
        var redirect = request
        redirect.url = destination
        super.startLoading()
        client?.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: response)
        // When the delegate declines, URLSession still waits for the original 307 response.
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
