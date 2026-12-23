import Foundation
import Hightouch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MobileOperation: String, Codable, CaseIterable, Sendable {
    case register, token, intent, link, logout, wipe, state
    case guestRead, guestWrite, profileRead, profileWrite

    fileprivate var route: (method: String, path: String) {
        switch self {
        case .register: return ("POST", "devices")
        case .token: return ("PUT", "devices/token")
        case .intent: return ("PUT", "devices/link-intent")
        case .link: return ("PUT", "devices/link")
        case .logout: return ("DELETE", "devices/link")
        case .wipe: return ("DELETE", "devices")
        case .state: return ("POST", "devices/state")
        case .guestRead: return ("POST", "devices/subscriptions/read")
        case .guestWrite: return ("PUT", "devices/subscriptions")
        case .profileRead: return ("POST", "subscriptions/read")
        case .profileWrite: return ("PUT", "subscriptions")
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

/// In-memory wire inputs. Credentials are supplied only at send time.
struct MobileRequest: Sendable, CustomStringConvertible {
    enum Payload: Sendable, CustomStringConvertible {
        case register(Register)
        case token(Token)
        case intent(Session)
        case link(Link)
        case logout(Logout)
        case wipe(Session)
        case state(State)
        case guestRead(GuestRead)
        case guestWrite(GuestWrite)
        case profileRead(ProfileRead)
        case profileWrite(ProfileWrite)

        var description: String { "MobileRequest.Payload(<redacted>)" }
    }

    let payload: Payload
    let operation: MobileOperation
    let key: String?
    let body: Data?
    private let deviceId: String?

    var description: String { "MobileRequest(\(operation.rawValue))" }

    init(_ payload: Payload, key: String? = nil) throws {
        self.payload = payload
        switch payload {
        case .register(let value): (operation, deviceId, body) = (.register, value.deviceId, try Self.encode(value))
        case .token(let value): (operation, deviceId, body) = (.token, value.deviceId, try Self.encode(value))
        case .intent(let value): (operation, deviceId, body) = (.intent, value.deviceId, try Self.encode(value))
        case .link(let value): (operation, deviceId, body) = (.link, value.deviceId, try Self.encode(value))
        case .logout(let value): (operation, deviceId, body) = (.logout, value.deviceId, nil)
        case .wipe(let value): (operation, deviceId, body) = (.wipe, value.deviceId, nil)
        case .state(let value): (operation, deviceId, body) = (.state, value.deviceId, try Self.encode(value))
        case .guestRead(let value): (operation, deviceId, body) = (.guestRead, value.deviceId, try Self.encode(value))
        case .guestWrite(let value): (operation, deviceId, body) = (.guestWrite, value.deviceId, try Self.encode(value))
        case .profileRead(let value): (operation, deviceId, body) = (.profileRead, nil, try Self.encode(value))
        case .profileWrite(let value): (operation, deviceId, body) = (.profileWrite, nil, try Self.encode(value))
        }

        if operation.isLifecycleWrite {
            self.key = try Self.uuid(key ?? UUID().uuidString)
        } else {
            guard key == nil else { throw MobileRequestError.invalidRequest }
            self.key = nil
        }

        if let body, body.count > 16 * 1024 { throw MobileRequestError.payloadTooLarge }
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    private static func uuid(_ text: String, device: Bool = false) throws -> String {
        guard let id = UUID(uuidString: text), text.uppercased() == id.uuidString,
              !device || isUUIDv4(id) else {
            throw MobileRequestError.invalidRequest
        }
        return id.uuidString.lowercased()
    }

    private static func version(_ value: Int) throws -> Int {
        guard (0...9_007_199_254_740_991).contains(Int64(value)) else { throw MobileRequestError.invalidRequest }
        return value
    }

    private static func validatedToken(_ token: String) throws -> String {
        guard token.utf8.count.isMultiple(of: 2), isLowercaseHex(token) else { throw MobileRequestError.invalidRequest }
        return token
    }

    private static func validatedMetadata(_ fields: [String: String]) throws -> [String: String] {
        let allowed: Set<String> = ["os", "osVersion", "deviceModel", "locale", "timezone", "sdkVersion", "osNotificationPermission"]
        guard allowed.isSuperset(of: fields.keys) else { throw MobileRequestError.invalidRequest }
        return fields.filter { name, text in
            guard (1...256).contains(text.utf16.count), !hasControlCharacters(text) else { return false }
            switch name {
            case "timezone": return TimeZone(identifier: text) != nil
            case "osNotificationPermission": return OsNotificationPermission(rawValue: text) != nil
            default: return true
            }
        }
    }

    func urlRequest(environment: MobileEnvironment, credential: InstallationCredential, jwt: String?) throws -> URLRequest {
        let route = operation.route
        guard operation.isProfile || deviceId == credential.deviceId else {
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
        if let body {
            result.setValue("application/json", forHTTPHeaderField: "Content-Type")
            result.httpBody = body
        } else {
            let version: Int
            switch payload {
            case .logout(let logout):
                version = logout.expectedLinkVersion
                result.setValue(logout.cancelIntent, forHTTPHeaderField: "X-Hightouch-Cancel-Intent")
            case .wipe(let wipe): version = wipe.expectedLinkVersion
            default: throw MobileRequestError.invalidRequest
            }
            result.setValue(credential.deviceId, forHTTPHeaderField: "X-Hightouch-Device-Id")
            result.setValue(String(version), forHTTPHeaderField: "X-Hightouch-Link-Version")
        }
        return result
    }
}

extension MobileRequest {
    struct Register: Encodable, Sendable {
        let deviceId: String
        let token: String
        let platform = "ios"
        let metadata: [String: String]?
        let startLinkIntent: Bool?

        init(deviceId: String, token: String, metadata: [String: String]? = nil, startLinkIntent: Bool? = nil) throws {
            self.deviceId = try uuid(deviceId, device: true)
            self.token = try validatedToken(token)
            self.metadata = try metadata.map(validatedMetadata)
            self.startLinkIntent = startLinkIntent
        }
    }

    struct Token: Encodable, Sendable {
        let deviceId: String
        let token: String
        let expectedTokenVersion: Int
        let metadata: [String: String]?

        init(deviceId: String, token: String, expectedTokenVersion: Int, metadata: [String: String]? = nil) throws {
            self.deviceId = try uuid(deviceId, device: true)
            self.token = try validatedToken(token)
            self.expectedTokenVersion = try version(expectedTokenVersion)
            self.metadata = try metadata.map(validatedMetadata)
        }
    }

    struct Session: Encodable, Sendable {
        let deviceId: String
        let expectedLinkVersion: Int

        init(deviceId: String, expectedLinkVersion: Int) throws {
            self.deviceId = try uuid(deviceId, device: true)
            self.expectedLinkVersion = try version(expectedLinkVersion)
        }
    }

    struct Link: Encodable, Sendable {
        let deviceId: String
        let expectedLinkVersion: Int
        let intentRequestId: String
        let userId: String

        init(deviceId: String, expectedLinkVersion: Int, intentRequestId: String, userId: String) throws {
            guard validMobileUser(userId) else { throw MobileRequestError.invalidRequest }
            self.deviceId = try uuid(deviceId, device: true)
            self.expectedLinkVersion = try version(expectedLinkVersion)
            self.intentRequestId = try uuid(intentRequestId)
            self.userId = userId
        }
    }

    struct Logout: Sendable {
        let deviceId: String
        let expectedLinkVersion: Int
        let cancelIntent: String?

        init(deviceId: String, expectedLinkVersion: Int, cancelIntent: String? = nil) throws {
            self.deviceId = try uuid(deviceId, device: true)
            self.expectedLinkVersion = try version(expectedLinkVersion)
            self.cancelIntent = try cancelIntent.map { try uuid($0) }
        }
    }

    struct State: Encodable, Sendable {
        let deviceId: String
        let requestId: String?

        init(deviceId: String, requestId: String? = nil) throws {
            self.deviceId = try uuid(deviceId, device: true)
            self.requestId = try requestId.map { try uuid($0) }
        }
    }

    struct GuestRead: Encodable, Sendable {
        let deviceId: String
        let expectedLinkVersion: Int
        let topicId: String

        init(deviceId: String, expectedLinkVersion: Int, topicId: String) throws {
            self.deviceId = try uuid(deviceId, device: true)
            self.expectedLinkVersion = try version(expectedLinkVersion)
            self.topicId = try uuid(topicId)
        }
    }

    struct GuestWrite: Encodable, Sendable {
        let deviceId: String
        let expectedLinkVersion: Int
        let topicId: String
        let consentStatus: HightouchPushSubscriptionStatus
        let expectedConsentVersion: String

        init(deviceId: String, expectedLinkVersion: Int, topicId: String,
             consentStatus: HightouchPushSubscriptionStatus, expectedConsentVersion: String) throws {
            guard !expectedConsentVersion.isEmpty else { throw MobileRequestError.invalidRequest }
            self.deviceId = try uuid(deviceId, device: true)
            self.expectedLinkVersion = try version(expectedLinkVersion)
            self.topicId = try uuid(topicId)
            self.consentStatus = consentStatus
            self.expectedConsentVersion = expectedConsentVersion
        }
    }

    struct ProfileRead: Encodable, Sendable {
        let profileId: String
        let topicId: String
        let intentOnly: Bool?

        init(profileId: String, topicId: String, intentOnly: Bool? = nil) throws {
            guard validMobileUser(profileId) else { throw MobileRequestError.invalidRequest }
            self.profileId = profileId
            self.topicId = try uuid(topicId)
            self.intentOnly = intentOnly
        }
    }

    struct ProfileWrite: Encodable, Sendable {
        let profileId: String
        let topicId: String
        let consentStatus: HightouchPushSubscriptionStatus
        let expectedConsentVersion: String

        init(profileId: String, topicId: String, consentStatus: HightouchPushSubscriptionStatus,
             expectedConsentVersion: String) throws {
            guard validMobileUser(profileId), !expectedConsentVersion.isEmpty else { throw MobileRequestError.invalidRequest }
            self.profileId = profileId
            self.topicId = try uuid(topicId)
            self.consentStatus = consentStatus
            self.expectedConsentVersion = expectedConsentVersion
        }
    }
}
