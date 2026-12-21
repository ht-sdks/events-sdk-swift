import Foundation
import CoreFoundation
import Hightouch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MobileOperation: String, Codable, CaseIterable {
    case register, token, intent, link, logout, wipe, state
    case guestRead, guestWrite, profileRead, profileWrite

    fileprivate struct Route {
        let method: String
        let path: String
        let required: Set<String>
        let optional: Set<String>

        init(_ method: String, _ path: String, _ required: Set<String>, optional: Set<String> = []) {
            self.method = method
            self.path = path
            self.required = required
            self.optional = optional
        }
    }

    fileprivate var route: Route {
        let session: Set<String> = ["deviceId", "expectedLinkVersion"]
        let choice: Set<String> = ["topicId", "expectedConsentVersion", "consentStatus"]
        switch self {
        case .register:
            return Route("POST", "devices", ["deviceId", "token", "platform"], optional: ["metadata", "startPaused"])
        case .token:
            return Route("PUT", "devices/token", ["deviceId", "token", "expectedTokenVersion"], optional: ["metadata"])
        case .intent:
            return Route("PUT", "devices/link-intent", session)
        case .link:
            return Route("PUT", "devices/link", session.union(["intentRequestId", "userId"]))
        case .logout:
            return Route("DELETE", "devices/link", session, optional: ["cancelIntent"])
        case .wipe:
            return Route("DELETE", "devices", session)
        case .state:
            return Route("POST", "devices/state", ["deviceId"], optional: ["requestId"])
        case .guestRead:
            return Route("POST", "devices/subscriptions/read", session.union(["topicId"]))
        case .guestWrite:
            return Route("PUT", "devices/subscriptions", session.union(choice))
        case .profileRead:
            return Route("POST", "subscriptions/read", ["profileId", "topicId"], optional: ["intentOnly"])
        case .profileWrite:
            return Route("PUT", "subscriptions", choice.union(["profileId"]))
        }
    }

    var isLifecycleWrite: Bool {
        switch self {
        case .register, .token, .intent, .link, .logout, .wipe: return true
        default: return false
        }
    }

    fileprivate var isProfile: Bool { self == .profileRead || self == .profileWrite }
}

enum MobileRequestError: Error {
    case invalidRequest, payloadTooLarge, invalidJWT
}

/// Journal only the stable inputs. Neither credential is part of a replay; the caller
/// must supply them again at send time, including a possibly refreshed bearer token.
struct MobileRequest: Codable, CustomStringConvertible {
    let operation: MobileOperation
    let key: String?
    let body: Data?
    private let deletion: Deletion?

    private struct Deletion: Codable {
        let deviceId: String
        let expectedLinkVersion: Int
        let cancelIntent: String?
    }

    private static let maxBodySize = 16 * 1024

    var description: String { "MobileRequest(\(operation.rawValue))" }

    init(operation: MobileOperation, key: String? = nil, fields: [String: Any]) throws {
        self.operation = operation
        if operation.isLifecycleWrite {
            self.key = try Self.uuid(key ?? UUID().uuidString)
        } else {
            guard key == nil else { throw MobileRequestError.invalidRequest }
            self.key = nil
        }

        let input = try Self.validated(fields, for: operation)
        if operation.route.method == "DELETE" {
            guard let id = input["deviceId"] as? String, let version = input["expectedLinkVersion"] as? Int else {
                throw MobileRequestError.invalidRequest
            }
            deletion = Deletion(deviceId: id, expectedLinkVersion: version, cancelIntent: input["cancelIntent"] as? String)
            body = nil
        } else {
            deletion = nil
            guard JSONSerialization.isValidJSONObject(input) else { throw MobileRequestError.invalidRequest }
            let bytes = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
            guard bytes.count <= Self.maxBodySize else { throw MobileRequestError.payloadTooLarge }
            body = bytes
        }
    }

    // Reject corrupt attempts while loading the journal, before the engine can use
    // a missing receipt key. Validate the body without ever re-encoding its bytes.
    init(from decoder: Decoder) throws {
        let stored = try decoder.container(keyedBy: CodingKeys.self)
        operation = try stored.decode(MobileOperation.self, forKey: .operation)
        key = try stored.decodeIfPresent(String.self, forKey: .key)
        body = try stored.decodeIfPresent(Data.self, forKey: .body)
        deletion = try stored.decodeIfPresent(Deletion.self, forKey: .deletion)
        guard operation.isLifecycleWrite == (key != nil),
              (operation.route.method == "DELETE") == (deletion != nil),
              (body == nil) == (deletion != nil) else { throw MobileRequestError.invalidRequest }
        if let key, try Self.uuid(key) != key { throw MobileRequestError.invalidRequest }
        if let deletion {
            var fields: [String: Any] = ["deviceId": deletion.deviceId, "expectedLinkVersion": deletion.expectedLinkVersion]
            fields["cancelIntent"] = deletion.cancelIntent
            _ = try Self.validated(fields, for: operation)
        } else {
            guard let body, body.count <= Self.maxBodySize else { throw MobileRequestError.payloadTooLarge }
            _ = try Self.validated(bodyFields, for: operation)
        }
    }

    private static func validated(_ fields: [String: Any], for operation: MobileOperation) throws -> [String: Any] {
        let route = operation.route
        var input = fields
        if operation == .logout, let cancel = input["cancelIntent"], (cancel as? String?) == .some(nil) {
            input.removeValue(forKey: "cancelIntent")
        }
        guard route.required.isSubset(of: input.keys),
              Set(input.keys).isSubset(of: route.required.union(route.optional)) else {
            throw MobileRequestError.invalidRequest
        }
        for (name, value) in input {
            switch name {
            case "deviceId", "intentRequestId", "requestId", "cancelIntent", "topicId":
                input[name] = try Self.uuid(value, device: name == "deviceId")
            case "expectedLinkVersion", "expectedTokenVersion":
                guard let version = value as? Int, !Self.isBoolean(value),
                      (0...9_007_199_254_740_991).contains(Int64(version)) else { throw MobileRequestError.invalidRequest }
            case "startPaused", "intentOnly":
                guard Self.isBoolean(value) else { throw MobileRequestError.invalidRequest }
            case "platform":
                guard value as? String == "ios" else { throw MobileRequestError.invalidRequest }
            case "token":
                guard let token = value as? String, !token.isEmpty, token.utf8.count.isMultiple(of: 2),
                      token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw MobileRequestError.invalidRequest
                }
            case "userId", "profileId":
                guard let id = value as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !Self.hasControlCharacters(id) else { throw MobileRequestError.invalidRequest }
            case "expectedConsentVersion":
                guard let version = value as? String, !version.isEmpty else { throw MobileRequestError.invalidRequest }
            case "consentStatus":
                guard let status = value as? String, ["subscribed", "unsubscribed"].contains(status) else {
                    throw MobileRequestError.invalidRequest
                }
            case "metadata":
                input[name] = try Self.metadata(value)
            default:
                throw MobileRequestError.invalidRequest
            }
        }

        return input
    }

    private static func uuid(_ value: Any, device: Bool = false) throws -> String {
        guard let text = value as? String, let id = UUID(uuidString: text), text.uppercased() == id.uuidString,
              !device || (id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2) else {
            throw MobileRequestError.invalidRequest
        }
        return id.uuidString.lowercased()
    }

    static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func metadata(_ value: Any) throws -> [String: String] {
        let allowed: Set<String> = ["os", "osVersion", "deviceModel", "locale", "timezone", "sdkVersion", "osNotificationPermission"]
        guard let fields = value as? [String: String], allowed.isSuperset(of: fields.keys) else {
            throw MobileRequestError.invalidRequest
        }
        return fields.filter { name, text in
            guard (1...256).contains(text.utf16.count), !hasControlCharacters(text) else { return false }
            switch name {
            case "timezone": return TimeZone(identifier: text) != nil
            case "osNotificationPermission":
                return ["authorized", "provisional", "ephemeral", "denied", "not_determined"].contains(text)
            default: return true
            }
        }
    }

    var bodyFields: [String: Any] {
        guard let body else { return [:] }
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }

    func urlRequest(environment: MobileEnvironment, credential: InstallationCredential, jwt: String?) throws -> URLRequest {
        let route = operation.route
        guard operation.isProfile || (deletion?.deviceId ?? bodyFields["deviceId"] as? String) == credential.deviceId else {
            throw MobileRequestError.invalidRequest
        }
        let url = environment.baseURL.appendingPathComponent(route.path)
        var result = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        result.httpMethod = route.method
        result.setValue("application/json", forHTTPHeaderField: "Accept")
        result.setValue("analytics-ios/\(Analytics.version())", forHTTPHeaderField: "User-Agent")
        result.setValue(environment.appId.lowercased(), forHTTPHeaderField: "X-Hightouch-App-Id")
        result.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        if !operation.isProfile {
            result.setValue(credential.secret, forHTTPHeaderField: "X-Hightouch-Device-Secret")
        }
        if operation.isProfile || operation == .link, let jwt {
            guard JWTCache.valid(jwt) else { throw MobileRequestError.invalidJWT }
            result.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        }
        if let deletion {
            result.setValue(deletion.deviceId, forHTTPHeaderField: "X-Hightouch-Device-Id")
            result.setValue(String(deletion.expectedLinkVersion), forHTTPHeaderField: "X-Hightouch-Link-Version")
            result.setValue(deletion.cancelIntent, forHTTPHeaderField: "X-Hightouch-Cancel-Intent")
        } else {
            result.setValue("application/json", forHTTPHeaderField: "Content-Type")
            result.httpBody = body
        }
        return result
    }
}
