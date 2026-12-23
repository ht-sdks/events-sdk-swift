enum ConsentRequest {
    case guestRead(topicId: String)
    case guestWrite(topicId: String, status: HightouchPushSubscriptionStatus, version: HightouchPushConsentVersion)
    case profileRead(profileId: String, topicId: String, jwt: String?)
    case prepare(profileId: String, topicId: String, jwt: String?)
    case profileWrite(profileId: String, topicId: String, status: HightouchPushSubscriptionStatus,
                      version: HightouchPushConsentVersion, jwt: String?)

    var profileId: String? {
        switch self {
        case .profileRead(let id, _, _), .prepare(let id, _, _), .profileWrite(let id, _, _, _, _): return id
        case .guestRead, .guestWrite: return nil
        }
    }

    var topicId: String {
        switch self {
        case .guestRead(let topic), .guestWrite(let topic, _, _), .profileRead(_, let topic, _),
             .prepare(_, let topic, _), .profileWrite(_, let topic, _, _, _): return topic
        }
    }

    var jwt: String? {
        switch self {
        case .profileRead(_, _, let jwt), .prepare(_, _, let jwt), .profileWrite(_, _, _, _, let jwt): return jwt
        case .guestRead, .guestWrite: return nil
        }
    }

    var version: HightouchPushConsentVersion? {
        switch self {
        case .guestWrite(_, _, let version), .profileWrite(_, _, _, let version, _): return version
        default: return nil
        }
    }

    var requiresCollection: Bool {
        switch self {
        case .profileRead: return true
        case .guestWrite(_, let status, _), .profileWrite(_, _, let status, _, _): return status == .subscribed
        case .guestRead, .prepare: return false
        }
    }

    var isUnsubscribe: Bool { version != nil && !requiresCollection }

    // A reread never repeats a PUT or reuses a JWT supplied before a refresh.
    var reread: Self {
        if let profileId { return .profileRead(profileId: profileId, topicId: topicId, jwt: nil) }
        return .guestRead(topicId: topicId)
    }

    func wire(for binding: ConsentBinding) throws -> MobileRequest {
        let topic = binding.topicId
        switch self {
        case .guestRead, .guestWrite:
            guard case .guest(let link) = binding.subject else { throw MobileRequestError.invalidRequest }
            if case .guestWrite(_, let status, let version) = self {
                return try MobileRequest(.guestWrite(.init(deviceId: binding.deviceId, expectedLinkVersion: link,
                    topicId: topic, consentStatus: status, expectedConsentVersion: version.value)))
            }
            return try MobileRequest(.guestRead(.init(deviceId: binding.deviceId, expectedLinkVersion: link, topicId: topic)))
        case .profileRead(let id, _, _):
            return try MobileRequest(.profileRead(.init(profileId: id, topicId: topic, intentOnly: nil)))
        case .prepare(let id, _, _):
            return try MobileRequest(.profileRead(.init(profileId: id, topicId: topic, intentOnly: true)))
        case .profileWrite(let id, _, let status, let version, _):
            return try MobileRequest(.profileWrite(.init(profileId: id, topicId: topic,
                consentStatus: status, expectedConsentVersion: version.value)))
        }
    }
}
