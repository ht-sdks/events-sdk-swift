import Foundation

/// Keep this choice with the displayed preference, or prepare it before a blind change.
/// Copies share one use and compare equal. Independent reads and imports are distinct,
/// even when the server returns the same opaque value.
public struct HightouchPushSubscriptionChoice: Sendable, Equatable, CustomStringConvertible {
    public let topicId: String
    /// `nil` for a guest choice, which can only be used on its original installation.
    public let profileId: String?
    let version: HightouchPushConsentVersion

    public var description: String { "HightouchPushSubscriptionChoice(<redacted>)" }

    /// Import a profile version from Consent Center batch-get. The server checks
    /// its original scope and issuance time. Never import a guest version.
    public init(profileId: String, topicId: String, externalVersion: String) {
        self.profileId = profileId
        self.topicId = topicId
        version = .init(external: externalVersion)
    }

    init(_ value: String, for binding: ConsentBinding, now: Date) {
        topicId = binding.topicId
        switch binding.subject {
        case .profile(let bytes): profileId = String(decoding: bytes, as: UTF8.self)
        case .guest: profileId = nil
        }
        version = .init(value, for: binding, now: now)
    }
}

/// An opaque, single-use precondition. Keep it with the choice the user saw.
/// Copies compare equal and share one use. Separate reads or imports create
/// distinct handles, even for the same underlying server value.
struct HightouchPushConsentVersion: Sendable, Equatable, CustomStringConvertible {
    // Copies share one use. An imported version can reach different engine queues
    // before its first use, so bind it under the same lock as the consumed flag.
    private final class Usage: @unchecked Sendable {
        let lock = NSLock()
        var scope: (binding: ConsentBinding, issuedAt: Date)?
        var consumed = false
    }

    let value: String
    private let usage = Usage()

    var description: String { "HightouchPushConsentVersion(<redacted>)" }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.usage === rhs.usage }

    init(_ value: String, for binding: ConsentBinding, now: Date) {
        self.value = value
        usage.scope = (binding, now)
    }

    /// Import a profile consent version from Consent Center batch-get.
    /// The server checks its original issuance time and scope.
    init(external: String) {
        value = external
    }

    func beginWrite(for binding: ConsentBinding, now: Date) -> HightouchPushConsentVersionReason? {
        usage.lock.withLock {
            if let scope = usage.scope {
                guard scope.binding.epoch == binding.epoch else { return .invalidated }
                guard scope.binding == binding else { return .mismatched }
                guard now.timeIntervalSince(scope.issuedAt) < 24 * 60 * 60 else { return .expired }
            } else {
                guard case .profile = binding.subject else { return .mismatched }
                usage.scope = (binding, now)
            }
            return usage.consumed ? .alreadyUsed : nil
        }
    }

    func consume() {
        usage.lock.withLock { usage.consumed = true }
    }
}

struct ConsentBinding: Hashable {
    enum Subject: Hashable {
        // Swift String equality would conflate canonically equivalent profile IDs.
        case profile(Data)
        case guest(deviceId: String, linkVersion: Int)
    }

    let epoch: UUID
    let environmentKey: String
    let sessionId: String?
    let generation: String
    let subject: Subject
    let topicId: String
}
