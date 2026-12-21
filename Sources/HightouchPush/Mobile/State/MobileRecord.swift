import Foundation

struct MobileSession: Codable {
    enum Origin: String, Codable { case migratedFromLegacy, identify }
    var id = mobileID()
    let userId: String
    var origin: Origin = .identify

    func matches(_ user: String) -> Bool { userId.utf8.elementsEqual(user.utf8) }
}

struct MobileAttempt: Codable {
    enum Phase: String, Codable { case uncertain, ready, conflict }
    let request: MobileRequest
    let generation: String
    let sessionId: String?
    let fingerprint: String
    let created: Date
    var lastSent: Date
    var phase: Phase = .uncertain
    var replayed = false
    var rejected: HightouchPushJWTError?
    var token: String?
    var metadataHash: String?
    var expectedVersion: Int?
    var expectedTokenResult: Int?
    var cancel: String?
    var conflict: String?
    var operation: MobileOperation { request.operation }
    var key: String { request.key! } // Only keyed lifecycle writes are journaled.
}

/// Single transaction boundary for desired state, evidence, and safety obligations.
/// A credential or JWT must never become a member of this value.
struct MobileRecord: Codable {
    enum State: String, Codable { case unconfirmed, confirmed, revoked, invalidated }
    enum StateProbe: String, Codable { case ordinary, unsubscribe }
    struct Legacy: Codable {
        let deviceId: String
        var token: String?
        var sent = false
        var appId: String?
    }
    struct Intent: Codable {
        let sessionId: String
        let key: String
        let version: Int
    }
    struct Link: Codable {
        let sessionId: String
        let key: String
        let verified: Bool
    }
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
    struct Logout: Codable {
        var cancel = [String: Int]()
        var probe = false
    }
    struct Wipe: Codable {
        var recheckAfter: Date?
        var queued: MobileSession?
        var decommission = false
    }
    let environment: MobileEnvironment
    let deviceId: String
    let generation: String
    var state = State.unconfirmed
    var revision = 0
    var session: MobileSession?
    var observed: Token?
    var acknowledged: Acknowledgement?
    var snapshot: MobileSnapshot?
    var link: Link?
    var intent: Intent?
    // A probe can find no receipt before a late intent commits. If a switch
    // replaces that attempt, retain its cancellation key until the version moves.
    var outstandingIntents = [String: Int]()
    var logout: Logout?
    var wipe: Wipe?
    var deletion = HightouchPushDataDeletionStatus.notRequested
    var legacy: Legacy?
    var attempts = [MobileOperation: MobileAttempt]()
    var authBlock: HightouchPushJWTError?
    var floors = [MobilePool: Date]()
    var conflicts = [String: Int]()
    var blocked = [String: String]()
    var omitMetadata = Set<String>()
    var collision = false
    var stateProbe: StateProbe?
    var lastRegistrationSend: Date?

    var retired: Bool { state == .revoked || state == .invalidated }
    var desired: MobileSession? { wipe?.queued ?? session }
    var confirmed: Link? { link?.sessionId == session?.id ? link : nil }
    var guestVersion: Int? {
        guard state == .confirmed, snapshot?.linkState == "guest", desired == nil,
              logout == nil, wipe == nil, intent == nil, attempts[.intent] == nil,
              outstandingIntents.isEmpty else { return nil }
        return snapshot?.linkVersion
    }

    var linkState: HightouchPushLinkState {
        if wipe != nil { return .unavailable(.deletionPending) }
        if logout != nil { return .unlinking }
        guard state == .confirmed else { return .registrationRequired }
        if let session {
            if let link = confirmed { return .linked(userId: session.userId, verified: link.verified) }
            return .pending(userId: session.userId, error: authBlock)
        }
        return guestVersion == nil ? .unlinking : .guest
    }

    func inboxFence(userId: String, token: String) -> String? {
        guard !retired, let session, session.matches(userId), let link = confirmed,
              logout == nil, wipe == nil, let ack = acknowledged,
              ack.hash == mobileHash(Data(token.utf8)), observed?.hash == ack.hash else { return nil }
        return [generation, session.id, link.key, ack.hash].joined(separator: ":")
    }

    func tombstone(_ status: HightouchPushDataDeletionStatus) -> Self {
        var dead = Self(environment: environment, deviceId: deviceId, generation: generation)
        dead.state = .revoked
        dead.session = wipe?.queued
        dead.deletion = status
        dead.floors = floors
        dead.legacy = legacy
        return dead
    }

    mutating func beginLogout() {
        revision += 1
        defer {
            session = nil
            wipe?.queued = nil
            authBlock = nil
            link = nil
            intent = nil
        }
        guard wipe == nil, !retired else { return }
        guard session != nil || logout != nil || intent != nil || attempts[.intent] != nil || !outstandingIntents.isEmpty ||
                (snapshot != nil && snapshot?.linkState != "guest") else { return }
        var barrier = logout ?? Logout()
        barrier.cancel.merge(outstandingIntents) { _, version in version }
        outstandingIntents.removeAll()
        if let intent { barrier.cancel[intent.key] = intent.version - 1 }
        if let pending = attempts[.intent] { barrier.cancel[pending.key] = pending.expectedVersion }
        if attempts.values.contains(where: { $0.phase != .ready }) { barrier.probe = true }
        attempts[.intent] = nil
        attempts[.link] = nil
        logout = barrier
    }

    mutating func beginWipe(decommission: Bool) {
        if var pending = legacy, !pending.sent, pending.token == nil, observed?.hash == acknowledged?.hash {
            pending.token = observed?.value
            legacy = pending
        }
        beginLogout()
        logout = nil
        if wipe == nil {
            wipe = Wipe(recheckAfter: state == .unconfirmed ? lastRegistrationSend?.addingTimeInterval(600) : nil)
            attempts.removeAll()
        }
        if decommission { wipe?.decommission = true }
        observed = nil
        acknowledged = nil
        deletion = .pending
    }

    mutating func applySnapshot(_ next: MobileSnapshot) {
        guard next.deviceId == deviceId, next.stateSeq > (snapshot?.stateSeq ?? 0) else { return }
        snapshot = next
        outstandingIntents = outstandingIntents.filter { $0.value >= next.linkVersion }
        if next.linkState != "linked" || next.linkRequestId != link?.key { link = nil }
        if next.linkState != "link_pending" || next.intentRequestId != intent?.key { intent = nil }
        if next.tokenVersion != acknowledged?.version { acknowledged = nil }
        if var barrier = logout {
            barrier.cancel = barrier.cancel.filter { $0.value >= next.linkVersion || $0.key == next.intentRequestId }
            logout = barrier
        }
    }
}
