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
    case registrationRequired
    case authenticationFailed(HightouchPushJWTError)
    case deferred(String)
    case superseded
    case unavailable(HightouchPushUnavailableReason)
}

public enum HightouchPushDataDeletionStatus: Sendable, Equatable, Codable {
    case notRequested, pending, confirmed, noServerRecord
    case failed(String)
    case unavailable(HightouchPushUnavailableReason)
}

func mobileID() -> String { UUID().uuidString.lowercased() }

func validMobileUser(_ id: String) -> Bool {
    !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && id.rangeOfCharacter(from: .controlCharacters) == nil
}
