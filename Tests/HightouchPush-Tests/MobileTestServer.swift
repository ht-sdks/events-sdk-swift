import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HightouchPush

/// The transport only queues calls. Tests control when the server sees a request
/// and when (or whether) the client sees the result. Cancellation isn't rollback.
final class MobileTestServer: MobileSending {
    struct Call: MobileCancellable {
        let request: MobileRequest
        let environment: MobileEnvironment
        let credential: InstallationCredential
        let transmission: Result<URLRequest, Error>
        let reply: @Sendable (MobileResponse) -> Void

        init(request: MobileRequest, environment: MobileEnvironment, credential: InstallationCredential,
             jwt: String?, reply: @escaping @Sendable (MobileResponse) -> Void) {
            self.request = request
            self.environment = environment
            self.credential = credential
            self.reply = reply
            transmission = Result { try request.urlRequest(environment: environment, credential: credential, jwt: jwt) }
        }

        var op: MobileOperation { request.operation }
        var wire: URLRequest { get throws { try transmission.get() } }
        var key: String? { try? wire.value(forHTTPHeaderField: "Idempotency-Key") }
        var jwt: String? {
            guard let auth = try? wire.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Bearer ") else { return nil }
            return String(auth.dropFirst("Bearer ".count))
        }
        var fields: [String: Any] {
            guard let body = try? wire.httpBody else { return [:] }
            guard let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                XCTFail("Malformed request body for \(op)")
                return [:]
            }
            return fields
        }
        func cancel() {} // A cancelled call can still commit and/or deliver a late response.

        func sameWrite(as other: Call) throws -> Bool {
            let a = try wire, b = try other.wire
            return a.url == b.url && a.httpMethod == b.httpMethod && a.httpBody == b.httpBody &&
                a.allHTTPHeaderFields?.filter { $0.key.lowercased() != "authorization" } ==
                b.allHTTPHeaderFields?.filter { $0.key.lowercased() != "authorization" }
        }
    }

    private let condition = NSCondition()
    private var pending = [Call]()
    private(set) var history = [Call]()

    var hasPending: Bool {
        condition.lock()
        defer { condition.unlock() }
        return !pending.isEmpty
    }

    func send(_ request: MobileRequest, environment: MobileEnvironment, credential: InstallationCredential,
              jwt: String?, completion: @escaping @Sendable (MobileResponse) -> Void) -> MobileCancellable {
        let call = Call(request: request, environment: environment, credential: credential,
                        jwt: jwt, reply: completion)
        condition.lock()
        pending.append(call)
        condition.signal()
        condition.unlock()
        return call
    }

    func take(_ expected: MobileOperation? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> Call {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while pending.isEmpty && condition.wait(until: deadline) {}
        let call = try XCTUnwrap(pending.first, "Missing \(expected?.rawValue ?? "request")", file: file, line: line)
        pending.removeFirst()
        history.append(call)
        if let expected { XCTAssertEqual(call.op, expected, file: file, line: line) }
        return call
    }

    // Only the test thread drives this model. It survives every simulated launch.
    struct Device {
        let environment: MobileEnvironment
        let credential: InstallationCredential
        var token: String
        var user: String?
        var intent: String?
        var link: String?
        var verified = false
        var provider = "active"
        var sequence = 1
        var tokenVersion = 1
        var linkVersion = 0
        var cancelled = Set<String>()
        var guestChoices = [String: (status: String, revision: Int)]()

        var snapshot: [String: Any] {
            var data: [String: Any] = [
                "deviceId": credential.deviceId, "stateSeq": sequence, "tokenVersion": tokenVersion,
                "linkVersion": linkVersion, "providerStatus": provider,
                "linkState": link != nil ? "linked" : intent != nil ? "link_pending" : "guest",
                "linkVerified": verified
            ]
            data["intentRequestId"] = intent
            data["linkRequestId"] = link
            return data
        }
    }

    private var receipts = [String: [String: (call: Call, result: String)]]()
    private var claimed = Set<String>()
    var devices = [String: Device]()
    var expiredJWT: String?
    var verifiesJWT = true
    private struct ProfileTopic: Hashable {
        let environment: String
        let profile: Data
        let topic: String
    }
    private var choices = [ProfileTopic: (status: String, version: Int)]()

    /// Apply the version checks and mutation independently of the SDK's journal.
    /// Use the real decoder, including the distinct HTTP ID and nested receipt.
    func apply(_ call: Call) throws -> MobileResponse {
        let wire = try call.wire
        let fields = call.fields
        XCTAssertEqual(wire.value(forHTTPHeaderField: "X-Hightouch-App-Id"), call.environment.appId.lowercased())
        let isProfile = call.op == .profileRead || call.op == .profileWrite
        let secret = wire.value(forHTTPHeaderField: "X-Hightouch-Device-Secret")
        XCTAssertTrue(secret == (isProfile ? nil : call.credential.secret), "Wrong device secret scope")
        let id = try isProfile ? call.credential.deviceId :
            XCTUnwrap(fields["deviceId"] as? String ?? wire.value(forHTTPHeaderField: "X-Hightouch-Device-Id"))
        XCTAssertEqual(id, call.credential.deviceId)
        let key = call.key ?? fields["requestId"] as? String
        let receipt = key.flatMap { receipts[id]?[$0] }
        func success(_ outcome: String, _ data: [String: Any]) throws -> MobileResponse {
            let bytes = try JSONSerialization.data(withJSONObject: [
                "requestId": mobileID(), "outcome": outcome, "data": data
            ])
            let http = HTTPURLResponse(url: try XCTUnwrap(wire.url), statusCode: 200, httpVersion: nil, headerFields: nil)
            let response = MobileResponse.decode(bytes, response: http, error: nil, request: call.request, deviceId: id)
            if case .ambiguous = response { XCTFail("Malformed fixture for \(call.op)") }
            return response
        }
        func snapshot(_ device: Device, _ outcome: String, _ result: String?) throws -> MobileResponse {
            var data = device.snapshot
            if let result {
                data["requestId"] = key
                data["outcome"] = result
            }
            return try success(outcome, data)
        }
        // Unlike lifecycle writes, consent has no idempotency receipt. Keep
        // the committed choice even when the test drops the response.
        if isProfile {
            let topic = try XCTUnwrap(fields["topicId"] as? String)
            let profile = try XCTUnwrap(fields["profileId"] as? String)
            let scope = ProfileTopic(environment: call.environment.key, profile: Data(profile.utf8), topic: topic)
            var choice = choices[scope] ?? (status: "subscribed", version: 1)
            if call.op == .profileWrite {
                guard fields["expectedConsentVersion"] as? String == "v\(choice.version)" else {
                    return .failure(code: "stale_consent", status: 409, retryAfter: nil)
                }
                choice.status = try XCTUnwrap(fields["consentStatus"] as? String)
                choice.version += 1
                choices[scope] = choice
            }
            let version = "v\(choice.version)"
            if fields["intentOnly"] as? Bool == true { return try success("accepted", ["consentVersion": version]) }
            return try success(call.op == .profileRead ? "unchanged" : "applied", [
                "topicId": topic, "consentStatus": choice.status, "consentVersion": version,
                "source": choice.version == 1 ? "default" : "explicit"
            ])
        }
        let stale = MobileResponse.failure(code: "stale_link", status: 409, retryAfter: nil)
        if call.op == .link, let jwt = call.jwt, jwt == expiredJWT {
            return .failure(code: "jwt_expired", status: 401, retryAfter: nil)
        }
        if let receipt, call.op != .state {
            guard try call.sameWrite(as: receipt.call) else {
                return .failure(code: "idempotency_conflict", status: 409, retryAfter: nil)
            }
            if call.op == .wipe { return try success("duplicate", ["revoked": true]) }
        }
        if call.op == .register && receipt == nil {
            guard claimed.insert(id).inserted else {
                return .failure(code: "device_occupied", status: 409, retryAfter: nil)
            }
            let token = try XCTUnwrap(fields["token"] as? String)
            // A reinstall takes ownership of the address, not the old session.
            if let previous = devices.first(where: { $0.value.environment == call.environment && $0.value.token == token }) {
                devices[previous.key] = nil
            }
            devices[id] = Device(environment: call.environment, credential: call.credential, token: token,
                                 intent: fields["startLinkIntent"] as? Bool == true ? key : nil)
        }
        guard var device = devices[id], device.environment == call.environment, device.credential == call.credential else {
            return .failure(code: "installation_invalid", status: 401, retryAfter: nil)
        }
        if call.op == .state {
            return try snapshot(device, receipt?.result == "applied" ? "applied" : "unchanged", receipt?.result)
        }
        if let receipt { return try snapshot(device, "duplicate", receipt.result) }
        let version = fields["expectedLinkVersion"] as? Int ??
            wire.value(forHTTPHeaderField: "X-Hightouch-Link-Version").flatMap(Int.init)
        if let version, version != device.linkVersion { return stale }
        if call.op == .guestRead || call.op == .guestWrite {
            guard device.intent == nil, device.link == nil else { return stale }
            let topic = try XCTUnwrap(fields["topicId"] as? String)
            // Model an opt-out topic. The opaque precondition belongs to this
            // installation, guest session and topic, not just a revision number.
            var choice = device.guestChoices[topic] ?? (status: "subscribed", revision: 0)
            func consentVersion() -> String { "\(id):\(device.linkVersion):\(topic):\(choice.revision)" }
            var outcome = "unchanged"
            if call.op == .guestWrite {
                guard fields["expectedConsentVersion"] as? String == consentVersion() else {
                    return .failure(code: "stale_consent", status: 409, retryAfter: nil)
                }
                let status = try XCTUnwrap(fields["consentStatus"] as? String)
                if choice.status != status { outcome = "applied" }
                choice = (status, choice.revision + 1)
                device.guestChoices[topic] = choice
                devices[id] = device
            }
            return try success(outcome, [
                "topicId": topic, "consentStatus": choice.status, "consentVersion": consentVersion(),
                "source": choice.revision == 0 ? "default" : "explicit"
            ])
        }
        let writeID = try XCTUnwrap(key)
        let cancel = wire.value(forHTTPHeaderField: "X-Hightouch-Cancel-Intent")
        var noop = false
        switch call.op {
        case .register: break
        case .token:
            guard fields["expectedTokenVersion"] as? Int == device.tokenVersion else {
                return .failure(code: "stale_token", status: 409, retryAfter: nil)
            }
            let token = try XCTUnwrap(fields["token"] as? String)
            if device.token != token {
                guard !devices.values.contains(where: { $0.environment == call.environment && $0.token == token }) else {
                    return .failure(code: "token_occupied", status: 409, retryAfter: nil)
                }
                device.tokenVersion += 1
                device.token = token
                device.provider = "active"
            }
        case .intent:
            guard !device.cancelled.contains(writeID) else { return stale }
            device.intent = writeID
            device.link = nil
            device.user = nil
            device.verified = false
        case .link:
            guard device.link == nil, let intent = device.intent,
                  fields["intentRequestId"] as? String == intent else { return stale }
            device.link = writeID
            device.user = try XCTUnwrap(fields["userId"] as? String)
            device.verified = verifiesJWT && call.jwt != nil
        case .logout:
            noop = device.intent == nil && device.link == nil
            if let cancel {
                guard noop || cancel == device.intent else { return stale }
                device.cancelled.insert(cancel)
            }
            device.link = nil
            device.intent = nil
            device.user = nil
            device.verified = false
        case .wipe:
            devices[id] = nil
            receipts[id, default: [:]][writeID] = (call, "applied")
            return try success("applied", ["revoked": true])
        default:
            XCTFail("Unexpected operation \(call.op)")
            return .ambiguous
        }
        if !noop && call.op != .register {
            device.sequence += 1
            if call.op != .token {
                device.linkVersion += 1
                device.guestChoices.removeAll()
                device.cancelled.removeAll()
            }
        }
        devices[id] = device
        let result = noop ? "noop" : "applied"
        receipts[id, default: [:]][writeID] = (call, result)
        return try snapshot(device, noop ? "unchanged" : "applied", result)
    }
}
