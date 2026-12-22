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

    func testGoldenRequests() throws {
        let fixtures: [(MobileOperation, String, String, [String: Any], String?)] = [
            (.register, "POST", "devices",
             ["deviceId": device, "token": "01af", "platform": "ios", "startLinkIntent": true,
              "metadata": ["osNotificationPermission": "not_determined", "os": "iOS"]],
             #"{"deviceId":"\#(device)","metadata":{"os":"iOS","osNotificationPermission":"not_determined"},"platform":"ios","startLinkIntent":true,"token":"01af"}"#),
            (.register, "POST", "devices",
             ["deviceId": device, "token": "01af", "platform": "ios"],
             #"{"deviceId":"\#(device)","platform":"ios","token":"01af"}"#),
            (.token, "PUT", "devices/token",
             ["deviceId": device, "expectedTokenVersion": 5, "token": "ffee", "metadata": ["locale": "en_US"]],
             #"{"deviceId":"\#(device)","expectedTokenVersion":5,"metadata":{"locale":"en_US"},"token":"ffee"}"#),
            (.intent, "PUT", "devices/link-intent",
             ["deviceId": device, "expectedLinkVersion": 0],
             #"{"deviceId":"\#(device)","expectedLinkVersion":0}"#),
            (.link, "PUT", "devices/link",
             ["deviceId": device, "expectedLinkVersion": 1, "intentRequestId": intent, "userId": " U "],
             #"{"deviceId":"\#(device)","expectedLinkVersion":1,"intentRequestId":"\#(intent)","userId":" U "}"#),
            (.logout, "DELETE", "devices/link",
             ["deviceId": device, "expectedLinkVersion": 100, "cancelIntent": intent], nil),
            (.wipe, "DELETE", "devices", ["deviceId": device, "expectedLinkVersion": 0], nil),
            (.state, "POST", "devices/state", ["deviceId": device, "requestId": key],
             #"{"deviceId":"\#(device)","requestId":"\#(key)"}"#),
            (.guestRead, "POST", "devices/subscriptions/read",
             ["deviceId": device, "expectedLinkVersion": 0, "topicId": topic],
             #"{"deviceId":"\#(device)","expectedLinkVersion":0,"topicId":"\#(topic)"}"#),
            (.guestWrite, "PUT", "devices/subscriptions",
             ["deviceId": device, "expectedLinkVersion": 0, "topicId": topic, "consentStatus": "unsubscribed",
              "expectedConsentVersion": "v1"],
             #"{"consentStatus":"unsubscribed","deviceId":"\#(device)","expectedConsentVersion":"v1","expectedLinkVersion":0,"topicId":"\#(topic)"}"#),
            (.profileRead, "POST", "subscriptions/read",
             ["profileId": "U", "topicId": topic.uppercased(), "intentOnly": true],
             #"{"intentOnly":true,"profileId":"U","topicId":"\#(topic)"}"#),
            (.profileWrite, "PUT", "subscriptions",
             ["profileId": "U", "topicId": topic, "consentStatus": "subscribed", "expectedConsentVersion": "v2"],
             #"{"consentStatus":"subscribed","expectedConsentVersion":"v2","profileId":"U","topicId":"\#(topic)"}"#)
        ]
        XCTAssertEqual(Set(fixtures.map { $0.0 }), Set(MobileOperation.allCases))
        for (op, method, path, fields, expected) in fixtures {
            let keyed = [.register, .token, .intent, .link, .logout, .wipe].contains(op)
            let model = try MobileRequest(operation: op, key: keyed ? key : nil, fields: fields)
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
            var extra = fields
            extra["operation"] = "register"
            XCTAssertThrowsError(try MobileRequest(operation: op, key: model.key, fields: extra))
        }
    }

    func testStrictInputsAndOptionalFields() throws {
        let invalid: [(MobileOperation, [String: Any])] = [
            (.register, ["deviceId": device, "token": "", "platform": "ios"]),
            (.register, ["deviceId": device, "token": "0g", "platform": "ios"]),
            (.register, ["deviceId": device, "token": "AA", "platform": "ios"]),
            (.register, ["deviceId": device, "token": "a", "platform": "ios"]),
            (.register, ["deviceId": device, "platform": "ios"]),
            (.register, ["deviceId": device, "token": "aa", "platform": "ios", "startLinkIntent": 1]),
            (.register, ["deviceId": device, "token": "aa", "platform": "ios", "startLinkIntent": "true"]),
            (.register, ["deviceId": device, "token": "aa", "platform": "ios", "startLinkIntent": NSNull()]),
            (.register, ["deviceId": device, "token": "aa", "platform": "ios", "metadata": ["jwt": jwt]]),
            (.state, ["deviceId": "22222222-2222-1222-8222-2222222222bb"]),
            (.state, ["deviceId": "22222222-2222-4222-0222-2222222222bb"]),
            (.wipe, ["deviceId": device, "expectedLinkVersion": 2, "cancelIntent": key]),
            (.logout, ["deviceId": device, "expectedLinkVersion": -1]),
            (.logout, ["deviceId": device, "expectedLinkVersion": "01"]),
            (.profileRead, ["topicId": topic, "profileId": " \n"]),
            (.guestRead, ["topicId": topic, "deviceId": device, "expectedLinkVersion": 0, "intentOnly": true])
        ]
        for (operation, fields) in invalid {
            XCTAssertThrowsError(try MobileRequest(operation: operation, fields: fields))
        }
        let cancel: String? = nil
        let logout = try MobileRequest(operation: .logout, fields: [
            "deviceId": device, "expectedLinkVersion": 0, "cancelIntent": cancel as Any
        ])
        XCTAssertNil(try wire(logout, jwt: nil).value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent"))
        let register = try MobileRequest(operation: .register, fields: [
            "deviceId": device, "token": "abcd", "platform": "ios", "startLinkIntent": false,
            "metadata": ["sdkVersion": "2", "timezone": "not/a/zone", "os": "a\n", "deviceModel": String(repeating: "🦉", count: 129)]
        ])
        XCTAssertEqual(register.bodyFields["metadata"] as? [String: String], ["sdkVersion": "2"])
        XCTAssertEqual(register.bodyFields["startLinkIntent"] as? Bool, false)
        XCTAssertFalse(String(reflecting: register).contains("abcd"))
    }

    func testIdentityAndMetadataDistinguishControlsFromFormatCharacters() throws {
        func link(_ user: String) throws -> MobileRequest {
            try MobileRequest(operation: .link, fields: [
                "deviceId": device, "expectedLinkVersion": 1, "intentRequestId": intent, "userId": user
            ])
        }
        func profile(_ user: String) throws -> MobileRequest {
            try MobileRequest(operation: .profileRead, fields: ["profileId": user, "topicId": topic])
        }
        let joined = " A\u{200D}B "
        XCTAssertTrue(validMobileUser(joined))
        XCTAssertEqual(try link(joined).bodyFields["userId"] as? String, joined)
        XCTAssertEqual(try profile(joined).bodyFields["profileId"] as? String, joined)
        for invalid in ["", "  ", "a\u{0}b", "a\nb", "a\u{7F}b", "a\u{9F}b"] {
            XCTAssertFalse(validMobileUser(invalid))
            XCTAssertThrowsError(try link(invalid))
            XCTAssertThrowsError(try profile(invalid))
        }
        let register = try MobileRequest(operation: .register, fields: [
            "deviceId": device, "token": "abcd", "platform": "ios",
            "metadata": ["deviceModel": joined, "os": "a\u{9F}b"]
        ])
        XCTAssertEqual(register.bodyFields["metadata"] as? [String: String], ["deviceModel": joined])
    }

    func testLifecycleKeysAndCredentialScope() throws {
        let fields: [String: Any] = ["deviceId": app, "expectedLinkVersion": 0]
        XCTAssertThrowsError(try MobileRequest(operation: .state, key: key, fields: ["deviceId": device]))
        XCTAssertThrowsError(try MobileRequest(operation: .intent, key: "invalid", fields: fields))
        for operation in [MobileOperation.intent, .logout] {
            let request = try MobileRequest(operation: operation, fields: fields)
            XCTAssertNotNil(request.key)
            XCTAssertThrowsError(try wire(request, jwt: nil))
        }
    }

    func testLimitIsOnFinalUTF8BytesAndJWTIsSuppliedAtSendTime() throws {
        func link(_ id: String) throws -> MobileRequest {
            try MobileRequest(operation: .link, key: key, fields: [
                "deviceId": device, "expectedLinkVersion": 1, "intentRequestId": intent, "userId": id
            ])
        }
        let raw = "  e\u{301}  "
        let request = try link(raw)
        XCTAssertEqual(Array(try XCTUnwrap(request.bodyFields["userId"] as? String).utf8), Array(raw.utf8))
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
        let state = try MobileRequest(operation: .state, fields: ["deviceId": device, "requestId": key])
        let snapshot = #""deviceId":"\#(device)","linkState":"guest","linkVersion":0,"tokenVersion":1,"stateSeq":1,"providerStatus":"invalid","linkVerified":false"#
        let bare = #"{"requestId":"\#(key)","outcome":"unchanged","data":{\#(snapshot)}}"#
        guard case .success(let read) = decode(200, bare, for: state) else { return XCTFail() }
        XCTAssertNil(read.receipt)
        XCTAssertEqual(read.snapshot?.providerStatus, "invalid")
        let noop = #"{"requestId":"\#(app)","outcome":"unchanged","data":{\#(snapshot),"requestId":"\#(key)","outcome":"noop"}}"#
        guard case .success(let cancelled) = decode(200, noop, for: state) else { return XCTFail() }
        XCTAssertEqual(cancelled.receipt, key)
        XCTAssertEqual(cancelled.snapshot, read.snapshot)
        let replay = #"{"requestId":"\#(app)","outcome":"duplicate","warning":"jwt_expired","data":{\#(snapshot),"requestId":"\#(key)","outcome":"applied"}}"#
        guard case .success(let result) = decode(200, replay, for: state) else { return XCTFail() }
        XCTAssertEqual(result.warning, "jwt_expired")
        XCTAssertEqual(result.receipt, key)
        for bad in ["", "{}", bare.replacingOccurrences(of: device, with: app),
                    noop.replacingOccurrences(of: key, with: intent), noop.replacingOccurrences(of: "noop", with: "other")] {
            guard case .ambiguous = decode(200, bad, for: state) else { return XCTFail("Invalid probe accepted") }
        }
    }

    func testWipeAndConsentSuccessShapes() throws {
        let wipe = try MobileRequest(operation: .wipe, key: key, fields: ["deviceId": device, "expectedLinkVersion": 0])
        let revoked = #"{"requestId":"\#(key)","outcome":"duplicate","data":{"revoked":true}}"#
        guard case .success(let deletion) = decode(200, revoked, for: wipe) else { return XCTFail() }
        XCTAssertNil(deletion.receipt)
        XCTAssertNil(deletion.snapshot)
        guard case .ambiguous = decode(200, revoked.replacingOccurrences(of: "true", with: "1"), for: wipe) else {
            return XCTFail("A malformed answer must not erase the credential")
        }
        let prepare = try MobileRequest(operation: .profileRead, fields: ["profileId": "U", "topicId": topic, "intentOnly": true])
        let version = #"{"requestId":"\#(key)","outcome":"accepted","data":{"consentVersion":"v1"}}"#
        guard case .success(let prepared) = decode(200, version, for: prepare) else { return XCTFail() }
        XCTAssertEqual(prepared.data["consentVersion"] as? String, "v1")
        let write = try MobileRequest(operation: .profileWrite, fields: [
            "profileId": "U", "topicId": topic, "consentStatus": "subscribed", "expectedConsentVersion": "v1"
        ])
        let accepted = #"{"requestId":"\#(key)","outcome":"accepted","warning":"jwt_missing","data":{}}"#
        guard case .success(let unverified) = decode(200, accepted, for: write) else { return XCTFail() }
        XCTAssertEqual(unverified.warning, "jwt_missing")
        XCTAssertTrue(unverified.data.isEmpty)
        let additive = accepted.replacingOccurrences(of: "{}", with: #"{"futureField":true}"#)
        guard case .success = decode(200, additive, for: write) else { return XCTFail("Additive metadata rejected") }
        for field in ["topicId", "source", "consentStatus", "consentVersion"] {
            let disclosed = additive.replacingOccurrences(of: "futureField", with: field)
            guard case .ambiguous = decode(200, disclosed, for: write) else {
                return XCTFail("Blind write unexpectedly disclosed \(field)")
            }
        }
        let read = try MobileRequest(operation: .guestRead, fields: ["deviceId": device, "topicId": topic, "expectedLinkVersion": 0])
        let guest = #"{"requestId":"\#(key)","outcome":"unchanged","data":{"topicId":"\#(topic)","consentVersion":"v2","consentStatus":"subscribed","source":"default"}}"#
        guard case .success(let value) = decode(200, guest, for: read) else { return XCTFail() }
        XCTAssertEqual(value.data["consentVersion"] as? String, "v2")
        guard case .ambiguous = decode(200, accepted, for: read) else { return XCTFail() }
        let guestWrite = try MobileRequest(operation: .guestWrite, fields: [
            "deviceId": device, "expectedLinkVersion": 0, "topicId": topic,
            "consentStatus": "subscribed", "expectedConsentVersion": "v2"
        ])
        let explicit = #"{"requestId":"\#(key)","outcome":"unchanged","data":{"topicId":"\#(topic)","consentVersion":"v3","consentStatus":"subscribed","source":"explicit"}}"#
        guard case .success(let saved) = decode(200, explicit, for: guestWrite) else { return XCTFail() }
        XCTAssertEqual(saved.data["source"] as? String, "explicit")
        XCTAssertEqual(saved.data["consentVersion"] as? String, "v3")
    }

    func testStatusFirstAndSanitizedErrors() throws {
        let request = try MobileRequest(operation: .state, fields: ["deviceId": device])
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

    func testRedirectsAreDeclinedEvenOnTheSameHost() throws {
        let request = try MobileRequest(operation: .state, fields: ["deviceId": device])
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
        let request = try MobileRequest(operation: .state, fields: ["deviceId": device])
        let done = expectation(description: "Throttle")
        client.send(request, environment: try MobileEnvironment(appId: app, region: .awsUsEast1), credential: credential, jwt: nil) {
            defer { done.fulfill() }
            guard case .failure("rate_limited", 429, nil) = $0 else { return XCTFail("Expected a WAF throttle") }
        }
        wait(for: [done], timeout: 5)
    }

    func testTransportRejectsInvalidJWTBeforeStartingTask() throws {
        let client = MobileAPIClient(protocolClasses: [PlainTextThrottle.self])
        let request = try MobileRequest(operation: .profileRead, fields: ["profileId": "user", "topicId": topic])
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
        let request = try MobileRequest(operation: .state, fields: ["deviceId": device])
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
