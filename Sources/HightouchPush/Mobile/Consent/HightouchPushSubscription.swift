public enum HightouchPushSubscriptionStatus: String, Codable, Sendable {
    case subscribed
    case unsubscribed
}

/// Equality includes the identity of the single-use version. Separate reads can
/// compare unequal even when they display the same preference.
public struct HightouchPushSubscription: Sendable, Equatable {
    public enum Source: String, Codable, Sendable {
        case `default`
        case explicit
    }

    public var topicId: String { choice.topicId }
    public let status: HightouchPushSubscriptionStatus
    public let source: Source
    /// Pass this exact choice back when saving what was displayed.
    public let choice: HightouchPushSubscriptionChoice
}

public enum HightouchPushConsentVersionReason: Sendable, Equatable {
    case missing
    case mismatched
    case expired
    case alreadyUsed
    case invalidated
}

/// Results containing a version or subscription compare by version identity,
/// not just the displayed preference or the underlying server value.
public enum HightouchPushSubscriptionResult: Sendable, Equatable {
    case loaded(HightouchPushSubscription)
    case prepared(HightouchPushSubscriptionChoice)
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
