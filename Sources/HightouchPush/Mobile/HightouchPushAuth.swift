/// Why push is asking the host app for a JWT.
public enum HightouchPushJWTRequestReason: Equatable, Sendable {
    case initial
    case expiring
    case rejected(HightouchPushJWTError)
}

/// The Mobile API's authentication error and warning codes.
public enum HightouchPushJWTError: String, Codable, Sendable {
    case missing = "jwt_missing"
    case invalid = "jwt_invalid"
    case expired = "jwt_expired"
    case subjectMismatch = "jwt_subject_mismatch"
    case verificationUnavailable = "verification_unavailable"
}

/// The installation can no longer authenticate with its previous credential.
public enum HightouchPushInstallationResetReason: Equatable, Sendable {
    /// The server no longer recognizes this installation.
    case invalidCredential
    /// The installation credential is no longer present on this device.
    case credentialLost
}

/// A failure or warning for one operation. This does not indicate the app's verification policy.
public struct HightouchPushAuthNotice: Equatable, Sendable {
    public enum Operation: Equatable, Sendable {
        case link
        case subscriptionRead
        case subscriptionUpdate
    }

    public enum Disposition: Equatable, Sendable {
        case rejected
        /// The server accepted the operation without verifying the user. Do not replay it.
        case acceptedWithWarning
    }

    public let userId: String
    public let error: HightouchPushJWTError
    public let operation: Operation
    public let disposition: Disposition
    public let deviceIsLinkPending: Bool
}

/// Supplies JWTs for push and receives authentication notices.
/// The config holds this delegate weakly. Keep a strong reference in your app.
public protocol HightouchPushAuthDelegate: AnyObject {
    /// Fetch a JWT from your backend for this exact user ID, or return `nil` if unavailable.
    /// Calls can run off the main thread and overlap each other and main-queue callbacks.
    /// Protect shared mutable state. Cancellation is cooperative: the SDK stops waiting
    /// after 10 seconds or when the session ends and ignores late replies.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String?

    /// Called on the main queue. Check the disposition before deciding how to recover.
    func hightouchPush(didReceiveAuthenticationNotice notice: HightouchPushAuthNotice)
}

public extension HightouchPushAuthDelegate {
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func hightouchPushJWT(forUserId userId: String, reason: HightouchPushJWTRequestReason) async -> String? {
        nil
    }

    func hightouchPush(didReceiveAuthenticationNotice notice: HightouchPushAuthNotice) {}
}

/// Observes installation changes on the main queue.
/// The config holds this observer weakly. Keep a strong reference in your app.
public protocol HightouchPushInstallationObserver: AnyObject {
    /// A new installation starts as a guest. Identify the signed-in user again if appropriate.
    func hightouchPushDidResetInstallation(reason: HightouchPushInstallationResetReason)

    /// Called when the status of a data deletion request changes.
    func hightouchPush(didUpdateDataDeletionStatus status: HightouchPushDataDeletionStatus)
}

public extension HightouchPushInstallationObserver {
    func hightouchPushDidResetInstallation(reason: HightouchPushInstallationResetReason) {}
    func hightouchPush(didUpdateDataDeletionStatus status: HightouchPushDataDeletionStatus) {}
}
