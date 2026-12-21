import Foundation
import Hightouch

enum MobilePool: String, Codable {
    case safety, registration, standard

    static func pool(_ op: MobileOperation, unsubscribe: Bool = false) -> Self {
        switch op {
        case .register: return .registration
        case .intent, .logout, .wipe: return .safety
        case .guestWrite, .profileWrite: return unsubscribe ? .safety : .standard
        default: return .standard
        }
    }
}

enum RetryPolicy {
    static func delay(_ count: Int, safety: Bool, jitter: Double, retryAfter: TimeInterval?) -> TimeInterval {
        let base = min(safety ? 60 : 300, pow(2, Double(count)))
        return min(3600, max(retryAfter ?? 0, base * jitter))
    }
}

struct DeviceMetadata {
    let fields: [String: String]
    var hash: String {
        mobileHash((try? JSONEncoder.sorted.encode(fields)) ?? Data())
    }

    static func current() -> Self {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        var fields = [
            "os": "iOS", "osVersion": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            "deviceModel": model, "locale": Locale.current.identifier, "sdkVersion": Analytics.version()
        ]
        let zone = TimeZone.current.identifier
        if TimeZone.knownTimeZoneIdentifiers.contains(zone) { fields["timezone"] = zone }
        fields["osNotificationPermission"] = HightouchPush.cachedNotificationPermission?.rawValue
        return Self(fields: fields.filter { _, value in
            (1...256).contains(value.utf16.count) && !hasControlCharacters(value)
        })
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}

struct MobileGate {
    let enabled: Bool
    let collection: Bool
    var open: Bool { enabled && collection }
}

struct MobileScheduler {
    enum Action: Equatable {
        case write(MobileOperation), probe(MobileOperation?), finishLogout, finishWipe, idle

        var isProbe: Bool {
            if case .probe = self { return true }
            return false
        }
    }
    let now: Date
    let launch: String
    let gate: MobileGate
    let metadata: DeviceMetadata
    let interval: TimeInterval
    var parked = Set<MobileOperation>()
    var configurationBlocked = false

    func fingerprint(_ op: MobileOperation, _ record: MobileRecord) -> String {
        let input: String
        switch op {
        case .register, .token: input = (record.observed?.hash ?? "") + metadata.hash
        case .intent, .link: input = record.session?.id ?? ""
        default: input = record.generation
        }
        return op.rawValue + ":" + mobileHash(Data(input.utf8))
    }

    func next(_ r: MobileRecord) -> Action {
        func ready(_ op: MobileOperation) -> Bool {
            !parked.contains(op) && (r.floors[.pool(op)] ?? .distantPast) <= now &&
                r.blocked[fingerprint(op, r)] == nil
        }
        guard gate.enabled else { return .idle }
        if r.wipe != nil {
            guard !r.retired && (r.state == .confirmed || r.lastRegistrationSend != nil) else { return .finishWipe }
            guard ready(.wipe) else { return .idle }
            if r.attempts[.wipe]?.phase == .conflict { return ready(.state) ? .probe(.wipe) : .idle }
            return .write(.wipe) // A state read cannot find a revocation receipt.
        }
        if let logout = r.logout {
            guard ready(.logout) else { return .idle }
            if r.attempts[.logout]?.phase == .conflict { return ready(.state) ? .probe(.logout) : .idle }
            if (logout.probe || r.attempts[.logout]?.phase == .uncertain) && ready(.state) {
                return .probe(.logout)
            }
            if (r.snapshot == nil || r.snapshot?.linkState == "guest") && logout.cancel.isEmpty {
                return .finishLogout
            }
            return .write(.logout)
        }
        guard !r.retired else { return .idle }
        if r.stateProbe == .unsubscribe && ready(.state) { return .probe(nil) }
        guard gate.open, !configurationBlocked else { return .idle }
        if r.stateProbe == .ordinary && ready(.state) { return .probe(nil) }
        for op in [MobileOperation.register, .intent, .token, .link] {
            if let attempt = r.attempts[op], attempt.phase != .ready {
                return ready(.state) ? .probe(op) : .idle
            }
        }
        let fresh = r.observed?.launch == launch
        if r.state == .unconfirmed { return fresh && ready(.register) ? .write(.register) : .idle }
        let needsLink = r.session != nil && r.confirmed == nil
        if needsLink && r.intent?.sessionId != r.session?.id {
            return ready(.intent) ? .write(.intent) : .idle
        }
        if let token = r.observed, ready(.token), fresh || token.hash == r.acknowledged?.hash {
            let changed = token.hash != r.acknowledged?.hash
            let due = now.timeIntervalSince(r.acknowledged?.time ?? .distantPast) >= interval
            if changed || due || metadata.hash != r.acknowledged?.metadataHash { return .write(.token) }
        }
        if needsLink && r.authBlock == nil && ready(.link) { return .write(.link) }
        return .idle
    }

    func attempt(_ op: MobileOperation, _ r: MobileRecord) throws -> MobileAttempt {
        let fingerprint = fingerprint(op, r)
        let version = op == .token ? r.snapshot?.tokenVersion : r.snapshot?.linkVersion ?? 0
        var fields: [String: Any] = ["deviceId": r.deviceId]
        var cancel: String?
        switch op {
        case .register, .token:
            fields["token"] = r.observed?.value
            if !r.omitMetadata.contains(fingerprint) { fields["metadata"] = metadata.fields }
            if op == .register {
                fields["platform"] = "ios"
                if r.session != nil { fields["startLinkIntent"] = true }
            } else { fields["expectedTokenVersion"] = version }
        case .intent, .link, .logout, .wipe:
            fields["expectedLinkVersion"] = version
            if op == .link {
                fields["intentRequestId"] = r.intent?.key
                fields["userId"] = r.session?.userId
            } else if op == .logout {
                cancel = r.snapshot?.linkState == "guest" ? r.logout?.cancel.keys.sorted().first : r.snapshot?.intentRequestId
                fields["cancelIntent"] = cancel
            }
        default: preconditionFailure("Only lifecycle writes are journaled")
        }
        // A queued post-barrier login does not change the DELETE. A new link
        // version, cancel target or expired receipt does require a new key.
        let receiptLifetime: TimeInterval = op == .wipe ? 30 * 86400 : 86400
        if var old = r.attempts[op], old.generation == r.generation,
           old.fingerprint == fingerprint, old.expectedVersion == version, old.cancel == cancel,
           now.timeIntervalSince(old.created) < receiptLifetime,
           op == .wipe || op == .logout || old.sessionId == r.session?.id {
            old.phase = .uncertain
            old.lastSent = now
            old.replayed = true
            return old
        }
        let request = try MobileRequest(operation: op, key: mobileID(), fields: fields)
        let expectedTokenResult = op == .token ? r.acknowledged.map {
            $0.version + ($0.hash == r.observed?.hash ? 0 : 1)
        } : nil
        return MobileAttempt(request: request, generation: r.generation, sessionId: r.session?.id,
                             fingerprint: fingerprint, created: now, lastSent: now,
                             token: fields["token"] as? String, metadataHash: metadata.hash,
                             expectedVersion: version, expectedTokenResult: expectedTokenResult, cancel: cancel)
    }
}
