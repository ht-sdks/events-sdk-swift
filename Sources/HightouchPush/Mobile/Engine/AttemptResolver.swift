import Foundation

enum AttemptResolver {
    enum Decision: Equatable { case complete, replay, replace }

    /// A state read includes the *current* snapshot, not the snapshot at the
    /// time the receipt was issued. Only attribute what is still provable.
    static func resolve(_ attempt: MobileAttempt, snapshot: MobileSnapshot, receipt: String?) -> Decision {
        let matched = receipt == attempt.key
        switch attempt.operation {
        case .register: return .complete
        case .token:
            if matched { return .complete }
            return snapshot.tokenVersion == attempt.expectedVersion ? .replay : .replace
        case .intent:
            if snapshot.linkState == "link_pending" && snapshot.intentRequestId == attempt.key { return .complete }
            return snapshot.linkVersion == attempt.expectedVersion ? .replay : .replace
        case .link:
            if snapshot.linkState == "linked" && snapshot.linkRequestId == attempt.key { return .complete }
            return snapshot.linkState == "link_pending" && snapshot.linkVersion == attempt.expectedVersion ? .replay : .replace
        case .logout:
            if matched && snapshot.linkState == "guest" { return .complete }
            return snapshot.linkVersion == attempt.expectedVersion ? .replay : .replace
        default: return .replay
        }
    }
}

extension MobileRecord {
    /// Receipt completion is intentionally independent of applySnapshot: a
    /// guest cancellation has a receipt but does not increment stateSeq.
    mutating func completeAttempt(_ attempt: MobileAttempt, now: Date, receipt: String?) {
        guard attempt.generation == generation, let snapshot else { return }
        attempts[attempt.operation] = nil
        conflicts[attempt.fingerprint] = nil
        if attempt.operation == .logout {
            if let key = attempt.cancel { logout?.cancel[key] = nil }
            return
        }
        if attempt.operation == .register { state = .confirmed }
        guard attempt.sessionId == session?.id, logout == nil, wipe == nil else { return }
        switch attempt.operation {
        case .register, .token:
            guard let token = attempt.token, observed?.value == token else { return }
            if attempt.operation == .register && snapshot.tokenVersion != 1 { return }
            // A sign-in registration already holds a link intent for this session.
            if attempt.operation == .register, let session,
               attempt.request.bodyFields["startLinkIntent"] as? Bool == true,
               snapshot.linkState == "link_pending", snapshot.intentRequestId == attempt.key {
                intent = Intent(sessionId: session.id, key: attempt.key, version: snapshot.linkVersion)
            }
            if attempt.operation == .token {
                guard receipt == attempt.key, let previous = attempt.expectedVersion,
                      snapshot.tokenVersion <= previous + 1 else { return }
                if let expected = attempt.expectedTokenResult, expected != snapshot.tokenVersion { return }
            }
            acknowledged = Acknowledgement(hash: mobileHash(Data(token.utf8)), suffix: String(token.suffix(4)),
                                           metadataHash: attempt.metadataHash, version: snapshot.tokenVersion, time: now)
        case .intent:
            if let session {
                intent = Intent(sessionId: session.id, key: attempt.key, version: snapshot.linkVersion)
            }
        case .link:
            if let session {
                link = Link(sessionId: session.id, key: attempt.key, verified: snapshot.linkVerified)
                authBlock = nil
            }
        default: break
        }
    }
}
