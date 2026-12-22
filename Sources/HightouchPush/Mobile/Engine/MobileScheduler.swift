import Foundation
import Hightouch

enum MobilePool: String, Codable {
    case safety, registration, standard, hold, state, verification

    static func pool(_ op: MobileOperation, unsubscribe: Bool = false) -> Self {
        switch op {
        case .register: return .registration
        case .intent: return .hold
        case .state: return .state
        case .logout, .wipe: return .safety
        case .guestWrite, .profileWrite: return unsubscribe ? .safety : .standard
        default: return .standard
        }
    }
}

enum RetryPolicy {
    static let maxFloorDelay: TimeInterval = 86_400

    static func remaining(until floor: Date?, now: Date) -> TimeInterval {
        min(maxFloorDelay, max(0, floor?.timeIntervalSince(now) ?? 0))
    }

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
    enum Action: Equatable { case write(MobileOperation), probe, finishWipe, idle }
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

    // Only set after a successful evidence read (or a negative registration
    // probe). A restart always asks the server again before retrying.
    var retryKey: String?

    func canRepeat(_ write: InFlight, _ r: MobileRecord) -> Bool {
        gate.open && !configurationBlocked && r.observed?.launch == launch && write.tokenHash == r.observed?.hash &&
            write.metadataHash == metadata.hash && (0..<86400).contains(now.timeIntervalSince(write.at))
    }

    func next(_ r: MobileRecord) -> Action {
        func ready(_ op: MobileOperation) -> Bool {
            let safety = r.wipe || r.unlinking || r.stateProbe == .unsubscribe
            if let failure = r.failures[op], failure.blocked != nil, failure.input == fingerprint(op, r) { return false }
            return (safety || !parked.contains(op)) && RetryPolicy.remaining(until: r.floors[.pool(op)], now: now) == 0
        }
        func send(_ op: MobileOperation) -> Action { ready(op) ? .write(op) : .idle }
        guard gate.enabled else { return .idle }
        if r.wipe && (r.retired || (r.snapshot == nil && r.registrationSent == nil)) { return .finishWipe }
        guard !r.retired else { return .idle }
        if r.wipe && r.stateProbe == nil { return send(.wipe) }
        if !r.wipe && !r.unlinking && r.stateProbe != .unsubscribe && (!gate.collection || configurationBlocked) {
            return .idle
        }
        if r.stateProbe != nil || (r.inFlight != nil && retryKey != r.inFlight?.key) {
            return ready(.state) ? .probe : .idle
        }
        if let write = r.inFlight {
            if write.operation == .register && !canRepeat(write, r) {
                if !r.unlinking && r.observed?.launch != launch { return .idle }
                return ready(.state) ? .probe : .idle
            }
            if write.operation == .intent && write.sessionId != r.session?.id { return send(.logout) }
            if write.operation == .logout { return send(.logout) }
        }
        if r.unlinking && r.snapshot != nil { return send(.logout) }
        guard gate.collection, !configurationBlocked else { return .idle }
        let fresh = r.observed?.launch == launch
        guard r.snapshot != nil else { return fresh ? send(.register) : .idle }
        let signingIn = r.session != nil && r.confirmed == nil
        if signingIn && r.intent == nil { return send(.intent) }
        if let token = r.observed, ready(.token) {
            let changed = token.hash != r.acknowledged?.hash
            let age = now.timeIntervalSince(r.acknowledged?.time ?? .distantPast)
            let heartbeat = age >= interval || age < 0 || metadata.hash != r.acknowledged?.metadataHash
            if changed ? fresh : heartbeat && r.snapshot?.providerStatus == "active" { return .write(.token) }
        }
        if signingIn && r.authBlock == nil && RetryPolicy.remaining(until: r.floors[.verification], now: now) == 0 {
            return send(.link)
        }
        return .idle
    }

    func request(_ op: MobileOperation, _ r: MobileRecord) throws -> (MobileRequest, InFlight) {
        let previous = r.inFlight
        var write = InFlight(operation: op, key: mobileID(), sessionId: r.session?.id, at: now)
        var fields: [String: Any] = ["deviceId": r.deviceId]
        switch op {
        case .register, .token:
            fields["token"] = r.observed?.value
            if r.omitMetadata != fingerprint(op, r) { fields["metadata"] = metadata.fields }
            write.tokenHash = r.observed?.hash
            write.metadataHash = metadata.hash
            if op == .register {
                fields["platform"] = "ios"
                // A negative read may race the first POST. Only regenerate the
                // original inputs under its key, even if logout intervened.
                if let previous, previous.operation == .register { write = previous }
                if write.sessionId != nil { fields["startLinkIntent"] = true }
            } else { fields["expectedTokenVersion"] = r.snapshot?.tokenVersion }
        case .intent, .link, .logout, .wipe:
            fields["expectedLinkVersion"] = r.snapshot?.linkVersion ?? 0
            if let previous, previous.operation == op {
                let lifetime: TimeInterval = op == .wipe ? 30 * 86400 : 86400
                if (0..<lifetime).contains(now.timeIntervalSince(previous.at)) { write = previous }
                // A new cancellation still fences the original hold, not its expired DELETE.
                if op == .logout { write.cancel = previous.cancel }
            }
            if op == .link {
                fields["intentRequestId"] = r.intent?.key
                fields["userId"] = r.session?.userId
            } else if op == .logout {
                if r.snapshot?.linkState != "guest" { write.cancel = r.snapshot?.intentRequestId }
                else if previous?.operation == .intent { write.cancel = previous?.key }
                fields["cancelIntent"] = write.cancel
            }
        default: throw MobileRequestError.invalidRequest
        }
        return (try MobileRequest(operation: op, key: write.key, fields: fields), write)
    }
}
