import Foundation

enum InboxFence: Equatable {
    case legacy
    case mobile(confirmation: String)
}

struct MobileSession: Codable {
    var id = mobileID()
    let userId: String
    func matches(_ user: String) -> Bool { userId.utf8.elementsEqual(user.utf8) }
}

/// Evidence of one possible mutation, never a queue of requests. The session
/// ID identifies a sign-in, not a user: logout then A is a different A.
struct InFlight: Codable {
    let operation: MobileOperation
    let key: String
    let sessionId: String?
    let at: Date
    var tokenHash: String?
    var metadataHash: String?
    var cancel: String?
}

struct MobileRecord: Codable {
    enum State: String, Codable { case unconfirmed, confirmed, revoked, invalidated }
    enum StateProbe: String, Codable { case ordinary, unsubscribe, recovery, collision, conflict }
    struct Token: Codable {
        let value: String
        var launch: String?
        var hash: String { mobileHash(Data(value.utf8)) }
    }
    struct Acknowledgement: Codable, Equatable {
        let hash: String
        let suffix: String
        let metadataHash: String?
        let version: Int
        let time: Date
    }
    struct Owned: Codable {
        let sessionId: String
        let key: String
        var verified = false
    }

    let environment: MobileEnvironment
    let deviceId: String
    var state = State.unconfirmed
    var session: MobileSession?
    // Keep the previous association until a guest snapshot or the new session's intent is confirmed.
    var previousAssociation: Bool?
    var observed: Token?
    var deletion = HightouchPushDataDeletionStatus.notRequested
    var wipe = false
    var registrationSent: Date?
    var snapshot: MobileSnapshot?
    var acknowledged: Acknowledgement?
    var intent: Owned?
    var link: Owned?
    var inFlight: InFlight?
    var stateProbe: StateProbe?
    var authBlock: HightouchPushJWTError?
    var floors = [MobilePool: Date]()
    // Retain at most the current input per operation, not a history of sessions or tokens.
    struct Failure: Codable {
        let input: String
        var conflicts = 0
        var blocked: String?
    }
    var failures = [MobileOperation: Failure]()
    var omitMetadata: String?
    var collision = false

    var retired: Bool { state == .revoked || state == .invalidated }
    var confirmed: Owned? { link?.sessionId == session?.id ? link : nil }
    var unlinking: Bool {
        guard !wipe, !retired else { return false }
        if inFlight?.operation == .logout { return true }
        return session == nil && mayHaveAssociation
    }
    private var mayHaveAssociation: Bool {
        if let snapshot, snapshot.linkState != .guest { return true }
        switch inFlight?.operation {
        case .register: return inFlight?.sessionId != nil
        case .intent, .link, .logout: return true
        default: return stateProbe == .recovery
        }
    }
    var guestVersion: Int? {
        guard !wipe, !unlinking, session == nil, snapshot?.linkState == .guest else { return nil }
        return snapshot?.linkVersion
    }
    var linkState: HightouchPushLinkState {
        if wipe { return .unavailable(.deletionPending) }
        if unlinking { return .unlinking }
        guard let session else { return guestVersion == nil ? .registrationRequired : .guest }
        if let link = confirmed { return .linked(userId: session.userId, verified: link.verified) }
        return snapshot == nil ? .registrationRequired : .pending(userId: session.userId, error: authBlock)
    }

    func inboxFence(userId: String, token: String) -> InboxFence? {
        guard !wipe, snapshot?.providerStatus == .active, let session, session.matches(userId), let link = confirmed,
              let ack = acknowledged, observed?.value == token, observed?.hash == ack.hash else { return nil }
        return .mobile(confirmation: [deviceId, session.id, link.key, ack.hash].joined(separator: ":"))
    }

    mutating func setSession(_ user: MobileSession?) {
        previousAssociation = user != nil && mayHaveAssociation ? true : nil
        session = user
        authBlock = nil
        link = nil
        intent = nil
        // A DELETE at a known non-guest version fences even an outstanding
        // link. A guest hold or first registration, however, needs evidence.
        if user == nil, snapshot != nil, snapshot?.linkState != .guest,
           inFlight?.operation != .wipe, inFlight?.operation != .logout { inFlight = nil }
    }

    mutating func reconcilePreviousAssociation() {
        if !mayHaveAssociation || intent != nil || confirmed != nil { previousAssociation = nil }
    }

    mutating func beginWipe() {
        setSession(nil)
        if !wipe {
            inFlight = nil
            stateProbe = nil
            wipe = true
        }
        deletion = .pending
        observed = nil
        acknowledged = nil
    }

    /// Equal-sequence reads still prove ownership, including after a crash.
    mutating func accept(_ next: MobileSnapshot, receipt: String?, now: Date) {
        guard next.deviceId == deviceId else { return }
        if next.stateSeq > (snapshot?.stateSeq ?? 0) {
            // A rejected logout only applies to the link version it tried to remove.
            if snapshot?.linkVersion != next.linkVersion { failures[.logout] = nil }
            snapshot = next
            if next.linkState != .linked || link?.key != next.linkRequestId { link = nil }
            if next.linkState != .linkPending || intent?.key != next.intentRequestId { intent = nil }
            if acknowledged?.version != next.tokenVersion { acknowledged = nil }
        }
        state = .confirmed
        guard let write = inFlight, let server = snapshot else { return }
        if let token = observed, token.hash == write.tokenHash,
           (write.operation == .register && server.tokenVersion == 1 || write.operation == .token && receipt == write.key) {
            acknowledged = .init(hash: token.hash, suffix: String(token.value.suffix(4)),
                                 metadataHash: write.metadataHash, version: server.tokenVersion, time: now)
        }
        guard let session, write.sessionId == session.id else { return }
        if [.register, .intent].contains(write.operation), server.linkState == .linkPending,
           server.intentRequestId == write.key {
            intent = Owned(sessionId: session.id, key: write.key)
        }
        if write.operation == .link, server.linkState == .linked, server.linkRequestId == write.key {
            link = Owned(sessionId: session.id, key: write.key, verified: server.linkVerified)
            authBlock = nil
        }
    }
}
