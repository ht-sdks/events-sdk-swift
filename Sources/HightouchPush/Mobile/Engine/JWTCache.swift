import Foundation

/// Memory only. The engine calls all methods and receives all completions on its serial queue.
/// Reset on session or installation changes, before allowing a new session to use the cache.
final class JWTCache {
    private struct Key: Equatable {
        let user: Data
        // A → logout → A: a late rejection must not evict the new sign-in's token.
        let session: String

        init(_ userId: String, _ sessionId: String) {
            user = Data(userId.utf8) // Swift String equality normalizes canonically equivalent IDs.
            session = sessionId
        }
    }

    private struct Token {
        let jwt: String
        let expiry: TimeInterval?

        init(_ jwt: String, payload: Substring) {
            self.jwt = jwt
            expiry = Self.decodeExpiry(payload)
        }

        // Only a refresh hint. Verification, including the subject and expiry, belongs to the server.
        private static func decodeExpiry(_ encoded: Substring) -> TimeInterval? {
            struct Payload: Decodable { let exp: TimeInterval }
            var payload = encoded
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            payload += String(repeating: "=", count: (4 - payload.utf8.count % 4) % 4)
            guard let data = Data(base64Encoded: payload) else { return nil }
            return try? JSONDecoder().decode(Payload.self, from: data).exp
        }
    }

    /// Object identity fences each provider generation, including successive requests for one key.
    private final class Request {
        var completions: [(String?) -> Void] = []
        var cancel: (() -> Void)?

        func complete(_ jwt: String?) {
            cancel?()
            for completion in completions { completion(jwt) }
        }
    }

    private let queue: DispatchQueue
    private let timeout: TimeInterval
    private let now: () -> Date
    // The engine shares this cache only with consent for the active user.
    // An unrelated profile gets its own short-lived cache.
    private var owner: Key?
    private var cached: Token?
    private var pending: Request?
    private var mismatches = Set<String>()
    private var lastRejected: String?

    /// Test synchronization on the writer queue, including after a stale answer is discarded.
    var didProcessProviderAnswer: (() -> Void)?

    init(queue: DispatchQueue, timeout: TimeInterval = 10, now: @escaping () -> Date = Date.init) {
        self.queue = queue
        self.timeout = timeout
        self.now = now
    }

    /// Header safety and compact shape only. Don't require readable claims or a particular algorithm.
    static func valid(_ jwt: String) -> Bool {
        validatedPayload(jwt) != nil
    }

    private static func validatedPayload(_ jwt: String) -> Substring? {
        let visibleASCII = UInt8(ascii: "!")...UInt8(ascii: "~")
        guard jwt.utf8.count <= 4096,
              jwt.utf8.allSatisfy({ visibleASCII.contains($0) && $0 != UInt8(ascii: ",") }) else { return nil }
        let parts = jwt.split(separator: ".", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return parts[1]
    }

    func reset(keepingTokens: Bool = false) {
        let request = pending
        pending = nil
        if !keepingTokens {
            owner = nil
            cached = nil
            lastRejected = nil
            mismatches.removeAll()
        }
        request?.complete(nil)
    }

    func current(userId: String, sessionId: String) -> String? {
        owner == Key(userId, sessionId) ? cached?.jwt : nil
    }

    private func bind(_ userId: String, _ sessionId: String) {
        let key = Key(userId, sessionId)
        guard key != owner else { return }
        reset()
        owner = key
    }

    func set(_ jwt: String, userId: String, sessionId: String) {
        bind(userId, sessionId)
        guard let token = usableToken(jwt) else { return }
        install(token)
    }

    private func install(_ token: Token) {
        let request = pending
        pending = nil
        cached = token
        request?.complete(token.jwt)
    }

    func reject(_ jwt: String?, userId: String, sessionId: String, error: HightouchPushJWTError) {
        guard let jwt, error != .verificationUnavailable, owner == Key(userId, sessionId) else { return }
        // A newer setter or provider answer may have arrived while the request was in flight.
        let current = cached?.jwt == jwt
        guard current || error == .subjectMismatch else { return }
        let fingerprint = mobileHash(Data(jwt.utf8))
        if error == .subjectMismatch {
            mismatches.insert(fingerprint)
        }
        if current {
            lastRejected = fingerprint
            cached = nil
        }
    }

    private func usableToken(_ jwt: String, excluding rejectedFingerprint: String? = nil) -> Token? {
        guard let payload = Self.validatedPayload(jwt) else { return nil }
        if !mismatches.isEmpty || rejectedFingerprint != nil {
            let fingerprint = mobileHash(Data(jwt.utf8))
            guard !mismatches.contains(fingerprint), fingerprint != rejectedFingerprint else { return nil }
        }
        return Token(jwt, payload: payload)
    }

    func token(userId: String, sessionId: String, explicit: String?, delegate: HightouchPushAuthDelegate?,
               reason: HightouchPushJWTRequestReason, refreshCached: Bool = false,
               completion: @escaping (String?) -> Void) {
        bind(userId, sessionId)
        if let explicit {
            guard let token = usableToken(explicit) else { return completion(nil) }
            let waiting = pending != nil
            install(token)
            if waiting { return completion(explicit) }
        }
        guard let delegate, #available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *) else {
            return completion(cached?.jwt)
        }
        var requestReason = reason
        if let cached, !refreshCached {
            guard let expiry = cached.expiry, expiry <= now().timeIntervalSince1970 + 60 else {
                return completion(cached.jwt)
            }
            requestReason = .expiring
        }
        if let request = pending {
            request.completions.append(completion)
            return
        }

        let request = Request()
        request.completions.append(completion)
        pending = request
        let deliver: (String?) -> Void = { [weak self, weak request, queue] answer in
            queue.async { [weak self, weak request] in
                defer { self?.didProcessProviderAnswer?() }
                guard let self, let request, self.pending === request else { return }
                self.pending = nil
                request.cancel = nil
                if let answer, let token = self.usableToken(answer, excluding: self.lastRejected) {
                    self.cached = token
                }
                // On a failed proactive refresh, let the server decide about the original JWT.
                request.complete(self.cached?.jwt)
            }
        }
        let task = Task.detached { [requestReason] in
            guard !Task.isCancelled else { return }
            deliver(await delegate.hightouchPushJWT(forUserId: userId, reason: requestReason))
        }
        // Host cancellation handlers may block. Neither the engine nor the timeout waits for them.
        request.cancel = { DispatchQueue.global().async { task.cancel() } }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self, weak request] in
            guard let self, let request, self.pending === request else { return }
            self.pending = nil
            request.complete(self.cached?.jwt)
        }
    }
}
