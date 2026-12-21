public enum HightouchPushSubscriptionStatus: String, Sendable {
    case subscribed
    case unsubscribed
}

public struct HightouchPushSubscription: Sendable, Equatable {
    public enum Source: String, Sendable {
        case `default`
        case explicit
    }

    public let topicId: String
    public let status: HightouchPushSubscriptionStatus
    public let source: Source
    /// Present only for older guest responses that include the delivery pause flag.
    public let guestPaused: Bool?
    /// Pass this exact version back when saving the choice displayed to the user.
    public let version: HightouchPushConsentVersion
}

public enum HightouchPushConsentVersionReason: Sendable, Equatable {
    case missing
    case mismatched
    case expired
    case alreadyUsed
    case invalidated
}

public enum HightouchPushSubscriptionResult: Sendable, Equatable {
    case loaded(HightouchPushSubscription)
    case prepared(HightouchPushConsentVersion)
    case saved(HightouchPushSubscription)
    /// The write completed but the server cannot disclose the resulting preference.
    case savedUnverified(warning: HightouchPushJWTError?)
    /// No write was sent. Read again and ask the user to confirm the choice.
    case needsVersion(HightouchPushConsentVersionReason)
    /// The server rejected the version. Read again before asking the user to confirm.
    case staleConsent
    /// The write may have succeeded. A subsequent read cannot establish who wrote.
    case indeterminate(current: HightouchPushSubscription?)
    case notGuest
    case authenticationFailed(HightouchPushJWTError)
    case unavailable(HightouchPushUnavailableReason)
    case deferred(String)
    case rejected(String)
    case superseded
}
