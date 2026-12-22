import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MobileSnapshot: Codable, Equatable {
    let deviceId: String
    let linkState: String
    let linkVersion: Int
    let tokenVersion: Int
    let stateSeq: Int
    let providerStatus: String
    let linkVerified: Bool
    var intentRequestId: String?
    var linkRequestId: String?
}

struct MobileEnvelope: CustomStringConvertible {
    let outcome: String
    let warning: String?
    let snapshot: MobileSnapshot?
    let receipt: String?
    let data: [String: Any]

    var description: String { "MobileEnvelope(\(outcome))" }

    static func isBlindWrite(_ data: [String: Any]) -> Bool {
        // Forward-compatible metadata is fine, but an unverified write cannot reveal a preference.
        Set(["topicId", "source", "consentStatus", "consentVersion"]).isDisjoint(with: data.keys)
    }
}

enum MobileResponse {
    case success(MobileEnvelope)
    case failure(code: String, status: Int, retryAfter: TimeInterval?)
    case ambiguous

    static func decode(_ data: Data?, response: URLResponse?, error: Error?,
                       request: MobileRequest, deviceId: String) -> MobileResponse {
        guard error == nil, let http = response as? HTTPURLResponse else { return .ambiguous }
        let status = http.statusCode
        switch status {
        case 200:
            guard let object = jsonObject(data),
                  let envelope = MobileEnvelope(object, request: request, deviceId: deviceId) else { return .ambiguous }
            return .success(envelope)
        case 408, 425:
            // Request Timeout and Too Early must trigger a probe, not a permanent input block.
            return .ambiguous
        case 400...499, 503:
            let retry = retryAfter(http)
            // The listener and shared WAF can answer before the Mobile API sees the request.
            if status == 429 { return .failure(code: "rate_limited", status: status, retryAfter: retry) }
            if status == 404 { return .failure(code: "mobile_not_enabled", status: status, retryAfter: retry) }
            if let code = jsonObject(data)?["code"] as? String, definitiveCodes[status]?.contains(code) == true {
                return .failure(code: code, status: status, retryAfter: retry)
            }
            // Never pass an arbitrary response string or an intermediary's error page to diagnostics.
            guard status != 503 else { return .ambiguous }
            return .failure(code: "http_\(status)", status: status, retryAfter: retry)
        default:
            return .ambiguous
        }
    }

    // A code is meaningful only at its own HTTP status. In particular, a gateway failure
    // must never invalidate a credential. dependency_unavailable may follow a commit.
    static let definitive503: Set<String> = ["policy_unavailable", "verification_unavailable"]
    private static let definitiveCodes: [Int: Set<String>] = [
        400: ["invalid_request", "parent_model_unmapped", "unsupported_region"],
        401: ["jwt_missing", "jwt_invalid", "jwt_expired", "installation_invalid"],
        403: ["jwt_subject_mismatch", "forbidden", "mobile_not_enabled"],
        409: ["stale_link", "stale_token", "stale_consent", "token_occupied", "device_occupied",
              "idempotency_conflict", "guest_unavailable", "link_pending",
              "registration_required", "workspace_misconfigured"],
        413: ["payload_too_large"],
        415: ["unsupported_media_type"],
        422: ["unknown_topic", "invalid_topic_channel"],
        503: definitive503
    ]

    private static func jsonObject(_ data: Data?) -> [String: Any]? {
        guard let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        let header = response.allHeaderFields.first { ($0.key as? String)?.lowercased() == "retry-after" }
        guard let value = (header?.value as? String)?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = TimeInterval(value), seconds.isFinite {
            return seconds
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return format.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

private extension MobileEnvelope {
    init?(_ object: [String: Any], request: MobileRequest, deviceId: String) {
        guard let id = object["requestId"] as? String, !id.isEmpty,
              let outcome = object["outcome"] as? String,
              let data = object["data"] as? [String: Any] else { return nil }
        let warning = object["warning"] as? String
        if object["warning"] != nil {
            guard let warning, ["jwt_missing", "jwt_expired", "jwt_invalid", "jwt_subject_mismatch"].contains(warning) else {
                return nil
            }
        }
        var snapshot: MobileSnapshot?
        var receipt: String?
        switch request.operation {
        case .wipe:
            guard ["applied", "duplicate"].contains(outcome),
                  let revoked = data["revoked"], MobileRequest.isBoolean(revoked), revoked as? Bool == true else { return nil }
        case .guestRead, .guestWrite, .profileRead, .profileWrite:
            guard Self.validConsent(data, outcome: outcome, request: request) else { return nil }
        case .register, .token, .intent, .link, .logout, .state:
            guard ["applied", "duplicate", "unchanged", "warning"].contains(outcome),
                  outcome != "warning" || warning != nil,
                  let bytes = try? JSONSerialization.data(withJSONObject: data),
                  let state = try? JSONDecoder().decode(MobileSnapshot.self, from: bytes),
                  state.deviceId == deviceId, state.linkVersion >= 0, state.tokenVersion >= 1, state.stateSeq >= 1,
                  ["active", "unregistered", "invalid"].contains(state.providerStatus),
                  ["guest", "link_pending", "linked"].contains(state.linkState) else { return nil }
            snapshot = state
            // The outer ID belongs to this HTTP call. Only the nested pair proves a
            // mutation, including a no-op whose sequence number did not change.
            if request.operation != .state || data["requestId"] != nil || data["outcome"] != nil {
                guard let nested = data["requestId"] as? String,
                      let result = data["outcome"] as? String, ["applied", "noop"].contains(result),
                      nested == (request.key ?? request.bodyFields["requestId"] as? String) else { return nil }
                receipt = nested
            }
        }
        self.init(outcome: outcome, warning: warning, snapshot: snapshot, receipt: receipt, data: data)
    }

    static func validConsent(_ data: [String: Any], outcome: String, request: MobileRequest) -> Bool {
        if outcome == "accepted", request.operation == .profileWrite { return isBlindWrite(data) }
        let fields = request.bodyFields
        if request.operation == .profileRead, fields["intentOnly"] as? Bool == true {
            return outcome == "accepted" && (data["consentVersion"] as? String)?.isEmpty == false
        }
        return ConsentPreference(data, outcome: outcome, topicId: fields["topicId"] as? String) != nil
    }
}

struct ConsentPreference {
    let status: HightouchPushSubscriptionStatus
    let source: HightouchPushSubscription.Source
    let version: String

    init?(_ data: [String: Any], outcome: String, topicId: String?) {
        guard outcome == "unchanged" || outcome == "applied",
              let topicId, data["topicId"] as? String == topicId,
              let status = data["consentStatus"] as? String, let choice = HightouchPushSubscriptionStatus(rawValue: status),
              let source = data["source"] as? String, let origin = HightouchPushSubscription.Source(rawValue: source),
              let version = data["consentVersion"] as? String, !version.isEmpty else { return nil }
        self.status = choice
        self.source = origin
        self.version = version
    }
}
