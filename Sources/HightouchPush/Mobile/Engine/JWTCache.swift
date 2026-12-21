import Foundation

/// Memory only. The engine calls all methods and receives all completions on its serial queue.
/// Reset on session or installation changes, before allowing a new session to use the cache.
final class JWTCache {
    private struct Key: Hashable {
        let user: Data
        let session: String

        init(_ userId: String, _ sessionId: String) {
            user = Data(userId.utf8) // Swift String equality normalizes canonically equivalent IDs.
            session = sessionId
        }
    }

    private struct Token {
        let jwt: String
        let expiry: TimeInterval?

        init(_ jwt: String) {
            self.jwt = jwt
            expiry = Self.decodeExpiry(jwt)
        }

        // Only a refresh hint. Verification, including the subject and expiry, belongs to the server.
        private static func decodeExpiry(_ jwt: String) -> TimeInterval? {
            struct Payload: Decodable { let exp: TimeInterval }
            let parts = jwt.split(separator: ".")
            guard parts.count == 3 else { return nil }
            var payload = parts[1]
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
    private var tokens: [Key: Token] = [:]
    private var pending: [Key: Request] = [:]
    private var mismatches: [Key: Set<String>] = [:]

    init(queue: DispatchQueue, timeout: TimeInterval = 10, now: @escaping () -> Date = Date.init) {
        self.queue = queue
        self.timeout = timeout
        self.now = now
    }

    /// Header safety and compact shape only. Don't require readable claims or a particular algorithm.
    static func valid(_ jwt: String) -> Bool {
        let visibleASCII = UInt8(ascii: "!")...UInt8(ascii: "~")
        guard jwt.utf8.count <= 4096,
              jwt.utf8.allSatisfy({ visibleASCII.contains($0) && $0 != UInt8(ascii: ",") }) else { return false }
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty }
    }

    func reset(keepingTokens: Bool = false) {
        let requests = pending.values
        pending.removeAll()
        if !keepingTokens {
            tokens.removeAll()
            mismatches.removeAll()
        }
        for request in requests { request.complete(nil) }
    }

    func current(userId: String, sessionId: String) -> String? {
        tokens[Key(userId, sessionId)]?.jwt
    }

    func set(_ jwt: String, userId: String, sessionId: String) {
        let key = Key(userId, sessionId)
        guard usable(jwt, for: key) else { return }
        tokens[key] = Token(jwt)
        pending.removeValue(forKey: key)?.complete(jwt)
    }

    func reject(_ jwt: String?, userId: String, sessionId: String, error: HightouchPushJWTError) {
        guard let jwt, error != .verificationUnavailable else { return }
        let key = Key(userId, sessionId)
        if error == .subjectMismatch {
            mismatches[key, default: []].insert(mobileHash(Data(jwt.utf8)))
        }
        // A newer setter or provider answer may have arrived while the request was in flight.
        if tokens[key]?.jwt == jwt { tokens[key] = nil }
    }

    private func usable(_ jwt: String, for key: Key) -> Bool {
        Self.valid(jwt) && mismatches[key]?.contains(mobileHash(Data(jwt.utf8))) != true
    }

    func token(userId: String, sessionId: String, explicit: String?, delegate: HightouchPushAuthDelegate?,
               reason: HightouchPushJWTRequestReason, completion: @escaping (String?) -> Void) {
        let key = Key(userId, sessionId)
        if let explicit {
            guard usable(explicit, for: key) else { return completion(nil) }
            tokens[key] = Token(explicit)
            if let request = pending.removeValue(forKey: key) {
                request.complete(explicit)
                return completion(explicit)
            }
        }

        let cached = tokens[key]
        guard let delegate, #available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *) else {
            return completion(cached?.jwt)
        }
        var requestReason = reason
        if let cached {
            guard let expiry = cached.expiry, expiry <= now().timeIntervalSince1970 + 60 else {
                return completion(cached.jwt)
            }
            requestReason = .expiring
        }
        if let request = pending[key] {
            request.completions.append(completion)
            return
        }

        let request = Request()
        request.completions.append(completion)
        pending[key] = request
        let deliver: (String?) -> Void = { [weak self, weak request, queue] answer in
            queue.async { [weak self, weak request] in
                guard let self, let request, self.pending[key] === request else { return }
                self.pending[key] = nil
                request.cancel = nil
                if let answer, self.usable(answer, for: key) { self.tokens[key] = Token(answer) }
                // On a failed proactive refresh, let the server decide about the original JWT.
                request.complete(self.tokens[key]?.jwt)
            }
        }
        let task = Task.detached { [requestReason] in
            guard !Task.isCancelled else { return }
            deliver(await delegate.hightouchPushJWT(forUserId: userId, reason: requestReason))
        }
        // Host cancellation handlers may block. Neither the engine nor the timeout waits for them.
        request.cancel = { DispatchQueue.global().async { task.cancel() } }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self, weak request] in
            guard let self, let request, self.pending[key] === request else { return }
            self.pending[key] = nil
            request.complete(self.tokens[key]?.jwt)
        }
    }
}
