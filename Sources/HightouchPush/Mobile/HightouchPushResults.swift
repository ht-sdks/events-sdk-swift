import Foundation

public enum HightouchPushUnavailableReason: String, Sendable, Codable {
    case mobileAPINotConfigured, unsupportedPlatform, invalidConfiguration, credentialStorage
    case sdkDisabled, dataCollectionDisabled, deletionPending, invalidUserId, superseded
}

/// A local sign-in and an acknowledged server link are distinct.
public enum HightouchPushLinkState: Sendable, Equatable {
    case unavailable(HightouchPushUnavailableReason)
    case registrationRequired, guest, unlinking
    case pending(userId: String, error: HightouchPushJWTError?)
    case linked(userId: String, verified: Bool)
}

public enum HightouchPushIdentifyResult: Sendable, Equatable {
    case linked(verified: Bool, warning: HightouchPushJWTError? = nil)
    /// The existing link was reused. No new JWT was verified by the server.
    case reusedLink
    case registrationRequired
    case authenticationFailed(HightouchPushJWTError)
    /// The reason is a diagnostic code (for example, `collection_disabled`), not a
    /// display message or retry instruction. Treat unknown codes as deferred.
    case deferred(String)
    case superseded
    case unavailable(HightouchPushUnavailableReason)
}

public enum HightouchPushDataDeletionStatus: Sendable, Equatable, Codable {
    case notRequested, pending, confirmed, noServerRecord
    /// The reason is a diagnostic code, not a display message or retry instruction.
    /// New codes may be added; treat unknown codes as failures.
    case failed(String)
    case unavailable(HightouchPushUnavailableReason)
}

func mobileID() -> String { UUID().uuidString.lowercased() }
