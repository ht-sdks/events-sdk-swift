/// Only these service errors (and JWT errors) have recovery semantics. Other
/// HTTP failures keep their sanitized status code for reporting and persistence.
enum MobileFailureCode: String, Sendable {
    case invalidRequest = "invalid_request"
    case parentModelUnmapped = "parent_model_unmapped"
    case unsupportedRegion = "unsupported_region"
    case installationInvalid = "installation_invalid"
    case forbidden
    case mobileNotEnabled = "mobile_not_enabled"
    case staleLink = "stale_link"
    case staleToken = "stale_token"
    case staleConsent = "stale_consent"
    case tokenOccupied = "token_occupied"
    case deviceOccupied = "device_occupied"
    case idempotencyConflict = "idempotency_conflict"
    case guestUnavailable = "guest_unavailable"
    case linkPending = "link_pending"
    case registrationRequired = "registration_required"
    case workspaceMisconfigured = "workspace_misconfigured"
    case payloadTooLarge = "payload_too_large"
    case unsupportedMediaType = "unsupported_media_type"
    case unknownTopic = "unknown_topic"
    case invalidTopicChannel = "invalid_topic_channel"
    case policyUnavailable = "policy_unavailable"
    case rateLimited = "rate_limited"

    var status: Int {
        switch self {
        case .invalidRequest, .parentModelUnmapped, .unsupportedRegion: return 400
        case .installationInvalid: return 401
        case .forbidden, .mobileNotEnabled: return 403
        case .staleLink, .staleToken, .staleConsent, .tokenOccupied, .deviceOccupied,
             .idempotencyConflict, .guestUnavailable, .linkPending, .registrationRequired,
             .workspaceMisconfigured: return 409
        case .payloadTooLarge: return 413
        case .unsupportedMediaType: return 415
        case .unknownTopic, .invalidTopicChannel: return 422
        case .rateLimited: return 429
        case .policyUnavailable: return 503
        }
    }
}

extension HightouchPushJWTError {
    var status: Int {
        switch self {
        case .missing, .invalid, .expired: return 401
        case .subjectMismatch: return 403
        case .verificationUnavailable: return 503
        }
    }
}
