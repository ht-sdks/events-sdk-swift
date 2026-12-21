import Foundation

extension MobileSyncEngine {
    struct ConsentWork {
        let epoch: Int
        let request: MobileRequest
        let context: ConsentContext
        let cache: JWTCache
        let user: String?
        let complete: (MobileResponse) -> Void
        var token: String?
        var refreshed = false

        var pool: MobilePool {
            .pool(request.operation, unsubscribe: request.bodyFields["consentStatus"] as? String == "unsubscribed")
        }
    }

    func submit(_ request: ConsentRequest, completion: @escaping (HightouchPushSubscriptionResult) -> Void) {
        queue.async { [self] in
            if !self.initialized || self.unavailable != nil { self.wake() }
            if let error = self.unavailable { return completion(.unavailable(error)) }
            let gate = self.host.gate()
            guard gate.enabled else { return completion(.unavailable(.sdkDisabled)) }
            guard gate.collection || (request.status != .subscribed &&
                (request.operation != .profileRead || request.intentOnly)) else {
                return completion(.unavailable(.dataCollectionDisabled))
            }
            if let jwt = request.jwt, !JWTCache.valid(jwt) { return completion(.authenticationFailed(.invalid)) }
            guard let r = self.record, r.wipe == nil, r.logout == nil, !r.retired else {
                return completion(request.pkid == nil ? .notGuest : .unavailable(.deletionPending))
            }
            let context = ConsentContext(environmentKey: r.environment.key, sessionId: r.session?.id,
                                         generation: r.generation, deviceId: r.deviceId,
                                         guestLinkVersion: r.guestVersion, now: self.runtime.now())
            // An unrelated profile's JWT must not be available to a later call.
            let shared = request.pkid.map { r.session?.matches($0) == true } ?? false
            let tokens = shared ? self.cache : JWTCache(queue: self.queue)
            self.consent.submit(request, context: context, send: { [weak self] wire, jwt, finish in
                guard let self else { return }
                let work = ConsentWork(epoch: self.consentEpoch, request: wire, context: context, cache: tokens, user: request.pkid,
                                       complete: finish, token: jwt)
                self.authorize(work, reason: .initial)
            }, completion: completion)
        }
    }

    func consentAllowed(_ request: MobileRequest, gate: MobileGate) -> Bool {
        guard gate.enabled, record?.logout == nil, record?.wipe == nil else { return false }
        let fields = request.bodyFields
        if let link = fields["expectedLinkVersion"] as? Int, record?.guestVersion != link { return false }
        return gate.collection || (fields["consentStatus"] as? String != "subscribed" &&
            (request.operation != .profileRead || fields["intentOnly"] as? Bool == true))
    }

    private func authorize(_ work: ConsentWork, reason: HightouchPushJWTRequestReason) {
        guard let user = work.user else { return enqueue(work) }
        work.cache.token(userId: user, sessionId: work.context.sessionId ?? work.context.generation,
                         explicit: work.token, delegate: host.delegate(), reason: reason) { [weak self] token in
            guard let self, self.consentEpoch == work.epoch else { return }
            if case .rejected(let error) = reason, token == nil {
                self.notifyAuth(user, error, work.request.operation == .profileRead ? .subscriptionRead : .subscriptionUpdate, .rejected)
                work.complete(.failure(code: error.rawValue, status: 401, retryAfter: nil))
                return
            }
            if work.token != nil && token == nil {
                work.complete(.failure(code: "jwt_subject_mismatch", status: 403, retryAfter: nil))
                return
            }
            var authorized = work
            authorized.token = token
            self.enqueue(authorized)
        }
    }

    private func enqueue(_ work: ConsentWork) {
        guard record?.generation == work.context.generation, record?.session?.id == work.context.sessionId,
              record?.wipe == nil, record?.logout == nil else { return }
        pendingConsent.append(work)
        queue.async { self.drive() }
    }

    func driveConsent() {
        let work = pendingConsent.removeFirst()
        if let floor = record?.floors[work.pool], floor > runtime.now() {
            work.complete(.failure(code: "rate_limited", status: 429, retryAfter: nil))
            queue.async { self.drive() }
            return
        }
        guard consentAllowed(work.request, gate: host.gate()) else {
            work.complete(.failure(code: "stale_link", status: 409, retryAfter: nil))
            queue.async { self.drive() }
            return
        }
        flightConsent = work.complete
        transmit(work.request, jwt: work.token, action: nil) { [weak self] response in
            guard let self else { return }
            self.receiveConsent(response, work: work)
            self.drive()
        }
    }

    private func receiveConsent(_ response: MobileResponse, work: ConsentWork) {
        let operation: HightouchPushAuthFailure.Operation = work.request.operation == .profileRead
            ? .subscriptionRead : .subscriptionUpdate
        switch response {
        case .failure(let code, let status, let after):
            if code == "installation_invalid" {
                work.complete(response)
                return invalidate(.invalidCredential)
            }
            if code == "stale_link" {
                if work.pool == .safety {
                    record?.stateProbe = .unsubscribe
                } else if record?.stateProbe == nil {
                    record?.stateProbe = .ordinary
                }
                persist()
            }
            if status == 429 || status == 503 {
                backoff(work.request.operation, after: after, pool: work.pool)
                persist()
            } else if let user = work.user, let error = HightouchPushJWTError(rawValue: code) {
                work.cache.reject(work.token, userId: user, sessionId: work.context.sessionId ?? work.context.generation, error: error)
                if !work.refreshed {
                    var retry = work
                    retry.refreshed = true
                    retry.token = nil
                    return authorize(retry, reason: .rejected(error))
                }
                notifyAuth(user, error, operation, .rejected)
            } else if ["workspace_misconfigured", "parent_model_unmapped", "guest_unavailable", "forbidden",
                       "mobile_not_enabled", "unsupported_region"].contains(code) {
                report(code)
            }
        case .success(let envelope):
            if let user = work.user, let warning = envelope.warning.flatMap(HightouchPushJWTError.init(rawValue:)) {
                notifyAuth(user, warning, operation, .acceptedWithWarning)
            }
        case .ambiguous: break
        }
        work.complete(response)
    }
}
