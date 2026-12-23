import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MobileSnapshot: Codable, Equatable, Sendable {
    enum LinkState: String, Codable, Sendable {
        case guest, linked
        case linkPending = "link_pending"
    }

    enum ProviderStatus: String, Codable, Sendable {
        case active, invalid, unregistered
    }

    let deviceId: String
    let linkState: LinkState
    let linkVersion: Int
    let tokenVersion: Int
    let stateSeq: Int
    let providerStatus: ProviderStatus
    let linkVerified: Bool
    var intentRequestId: String?
    var linkRequestId: String?
}

struct ConsentPreference: Sendable, CustomStringConvertible {
    let status: HightouchPushSubscriptionStatus
    let source: HightouchPushSubscription.Source
    let version: String

    var description: String { "ConsentPreference(<redacted>)" }
}

struct MobileEnvelope: Sendable, CustomStringConvertible {
    enum Outcome: String, Decodable, Sendable {
        case applied, duplicate, unchanged, warning, accepted
    }

    enum Payload: Sendable, CustomStringConvertible {
        case snapshot(MobileSnapshot, receipt: String?)
        case revoked
        case preference(ConsentPreference)
        case prepared(String)
        case acceptedBlind

        var description: String { "MobileEnvelope.Payload(<redacted>)" }
    }

    let outcome: Outcome
    let warning: HightouchPushJWTError?
    let payload: Payload

    var snapshot: MobileSnapshot? {
        guard case .snapshot(let snapshot, _) = payload else { return nil }
        return snapshot
    }

    var receipt: String? {
        guard case .snapshot(_, let receipt) = payload else { return nil }
        return receipt
    }

    var description: String { "MobileEnvelope(\(outcome.rawValue))" }
}

enum MobileResponse: Sendable {
    case success(MobileEnvelope)
    case failure(code: String, status: Int, retryAfter: TimeInterval?)
    case ambiguous

    static func decode(_ data: Data?, response: URLResponse?, error: Error?,
                       request: MobileRequest, deviceId: String) -> MobileResponse {
        decode(data, response: response, error: error, expecting: Expectation(request, deviceId: deviceId))
    }

    // Only carry the fields needed to validate a reply across the URLSession boundary.
    enum Expectation: Sendable {
        case snapshot(deviceId: String, requestId: String?, probe: Bool)
        case revoked
        case preference(topicId: String, allowsBlind: Bool)
        case prepared

        init(_ request: MobileRequest, deviceId: String) {
            switch request.payload {
            case .register, .token, .intent, .link, .logout:
                self = .snapshot(deviceId: deviceId, requestId: request.key, probe: false)
            case .state(let state):
                self = .snapshot(deviceId: deviceId, requestId: state.requestId, probe: true)
            case .wipe: self = .revoked
            case .guestRead(let read): self = .preference(topicId: read.topicId, allowsBlind: false)
            case .guestWrite(let write): self = .preference(topicId: write.topicId, allowsBlind: false)
            case .profileRead(let read):
                self = read.intentOnly == true ? .prepared : .preference(topicId: read.topicId, allowsBlind: false)
            case .profileWrite(let write): self = .preference(topicId: write.topicId, allowsBlind: true)
            }
        }
    }

    static func decode(_ data: Data?, response: URLResponse?, error: Error?, expecting: Expectation) -> MobileResponse {
        guard error == nil, let http = response as? HTTPURLResponse else { return .ambiguous }
        let status = http.statusCode
        switch status {
        case 200:
            let decoder = JSONDecoder()
            decoder.userInfo[MobileEnvelope.expectationKey] = expecting
            guard let data, let envelope = try? decoder.decode(MobileEnvelope.self, from: data) else { return .ambiguous }
            return .success(envelope)
        case 408, 425:
            // Request Timeout and Too Early must trigger a probe, not a permanent input block.
            return .ambiguous
        case 400...499, 503:
            let retry = retryAfter(http)
            // The listener and shared WAF can answer before the Mobile API sees the request.
            if status == 429 { return .failure(code: "rate_limited", status: status, retryAfter: retry) }
            if status == 404 { return .failure(code: "mobile_not_enabled", status: status, retryAfter: retry) }
            if let data, let code = try? JSONDecoder().decode(Failure.self, from: data).code,
               definitiveCodes[status]?.contains(code) == true {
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

    private struct Failure: Decodable {
        let code: String
    }

    private static let httpDate: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return format
    }()

    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        let header = response.allHeaderFields.first { ($0.key as? String)?.lowercased() == "retry-after" }
        guard let value = (header?.value as? String)?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = TimeInterval(value), seconds.isFinite {
            return seconds
        }
        return httpDate.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

extension MobileEnvelope: Decodable {
    fileprivate static let expectationKey = CodingUserInfoKey(rawValue: "MobileResponse.Expectation")!
    private enum Invalid: Error { case response }
    private enum Keys: CodingKey { case requestId, outcome, warning, data }
    private enum WipeKey: CodingKey { case revoked }
    private enum ReceiptKeys: CodingKey { case requestId, outcome }
    private enum Mutation: String, Decodable { case applied, noop }
    private enum PreferenceKeys: CodingKey {
        case topicId, consentStatus, source, consentVersion
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: Keys.self)
        guard let expected = decoder.userInfo[Self.expectationKey] as? MobileResponse.Expectation,
              try !root.decode(String.self, forKey: .requestId).isEmpty else { throw Invalid.response }
        outcome = try root.decode(Outcome.self, forKey: .outcome)
        // A present warning must be a known success warning, never null or an auth failure.
        warning = root.contains(.warning) ? try root.decode(HightouchPushJWTError.self, forKey: .warning) : nil
        guard warning != .verificationUnavailable, outcome != .warning || warning != nil else { throw Invalid.response }

        switch expected {
        case .revoked:
            let data = try root.nestedContainer(keyedBy: WipeKey.self, forKey: .data)
            guard outcome == .applied || outcome == .duplicate,
                  try data.decode(Bool.self, forKey: .revoked) else { throw Invalid.response }
            payload = .revoked
        case .prepared:
            let data = try root.nestedContainer(keyedBy: PreferenceKeys.self, forKey: .data)
            let version = try data.decode(String.self, forKey: .consentVersion)
            guard outcome == .accepted, !version.isEmpty else { throw Invalid.response }
            payload = .prepared(version)
        case .preference(let topicId, let allowsBlind):
            let data = try root.nestedContainer(keyedBy: PreferenceKeys.self, forKey: .data)
            if outcome == .accepted {
                // Unknown metadata is fine. No preference key may be present, even as null.
                guard allowsBlind, data.allKeys.isEmpty else { throw Invalid.response }
                payload = .acceptedBlind
            } else {
                let version = try data.decode(String.self, forKey: .consentVersion)
                guard outcome == .unchanged || outcome == .applied, !version.isEmpty,
                      try data.decode(String.self, forKey: .topicId) == topicId else { throw Invalid.response }
                payload = .preference(try ConsentPreference(
                    status: data.decode(HightouchPushSubscriptionStatus.self, forKey: .consentStatus),
                    source: data.decode(HightouchPushSubscription.Source.self, forKey: .source),
                    version: version
                ))
            }
        case .snapshot(let deviceId, let requestId, let probe):
            let state = try root.decode(MobileSnapshot.self, forKey: .data)
            guard outcome != .accepted, state.deviceId == deviceId,
                  state.linkVersion >= 0, state.tokenVersion >= 1, state.stateSeq >= 1 else { throw Invalid.response }
            // Only the nested pair proves a mutation. A probe may legitimately have no receipt.
            let data = try root.nestedContainer(keyedBy: ReceiptKeys.self, forKey: .data)
            if probe && data.allKeys.isEmpty {
                payload = .snapshot(state, receipt: nil)
            } else {
                let nested = try data.decode(String.self, forKey: .requestId)
                _ = try data.decode(Mutation.self, forKey: .outcome)
                guard nested == requestId else { throw Invalid.response }
                payload = .snapshot(state, receipt: nested)
            }
        }
    }
}
