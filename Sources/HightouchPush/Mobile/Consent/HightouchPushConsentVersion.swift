import Foundation

/// An opaque, single-use precondition. Keep it with the choice the user saw.
public struct HightouchPushConsentVersion: Sendable, Equatable, CustomStringConvertible {
    fileprivate enum ID: Hashable, Sendable {
        case issued(UUID)
        case external(String)
    }

    let value: String
    fileprivate let id: ID
    fileprivate let issuedAt: Date?

    public var description: String { "HightouchPushConsentVersion(<redacted>)" }

    fileprivate init(value: String, now: Date) {
        self.value = value
        id = .issued(UUID())
        issuedAt = now
    }

    /// Import a profile consent version from Consent Center batch-get.
    /// The server checks its original issuance time and scope.
    public init(external: String) {
        value = external
        id = .external(mobileHash(Data(external.utf8)))
        issuedAt = nil
    }
}

struct ConsentBinding: Hashable {
    enum Subject: Hashable {
        // Swift String equality would conflate canonically equivalent profile IDs.
        case profile(Data)
        case guest(deviceId: String, linkVersion: Int)
    }

    let environmentKey: String
    let sessionId: String?
    let generation: String
    let subject: Subject
    let topicId: String
}

/// Queue-confined metadata only; the coordinator never looks up a replacement token.
struct ConsentVersions {
    private static let lifetime: TimeInterval = 24 * 60 * 60

    private struct Entry {
        let binding: ConsentBinding
        let expires: Date
        var reason: HightouchPushConsentVersionReason?
    }

    private var entries: [HightouchPushConsentVersion.ID: Entry] = [:]
    private var nextPrune = Date.distantPast

    private mutating func remember(_ version: HightouchPushConsentVersion, for binding: ConsentBinding, now: Date) {
        // Batch eviction so opening a screen with many topics doesn't copy the table on each read.
        if now >= nextPrune {
            entries = entries.filter { $0.value.expires > now }
            nextPrune = now.addingTimeInterval(60 * 60)
        }
        entries[version.id] = Entry(binding: binding, expires: now.addingTimeInterval(Self.lifetime))
    }

    mutating func issue(_ value: String, for binding: ConsentBinding, now: Date) -> HightouchPushConsentVersion {
        let version = HightouchPushConsentVersion(value: value, now: now)
        remember(version, for: binding, now: now)
        return version
    }

    mutating func beginWrite(
        _ version: HightouchPushConsentVersion, for binding: ConsentBinding, now: Date
    ) -> HightouchPushConsentVersionReason? {
        guard !version.value.isEmpty else { return .missing }
        if let issuedAt = version.issuedAt, now.timeIntervalSince(issuedAt) >= Self.lifetime {
            return .expired
        }
        if case .external = version.id {
            guard case .profile = binding.subject else { return .mismatched }
            if entries[version.id] == nil {
                remember(version, for: binding, now: now)
            }
        }
        guard let entry = entries[version.id] else { return .invalidated }
        guard entry.binding == binding else { return .mismatched }
        guard entry.expires > now else { return .expired }
        if let reason = entry.reason { return reason }

        // Invalidate other screens immediately. Keep the submitted version retryable
        // until a commit, stale precondition or ambiguous result consumes it.
        for (id, other) in entries where id != version.id && other.binding == binding && other.reason == nil {
            entries[id]?.reason = .invalidated
        }
        return nil
    }

    mutating func consume(_ version: HightouchPushConsentVersion) {
        entries[version.id]?.reason = .alreadyUsed
    }
}
