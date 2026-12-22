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

        var authSession: String { context.sessionId ?? context.generation }
        var authOperation: HightouchPushAuthFailure.Operation {
            request.operation == .profileRead ? .subscriptionRead : .subscriptionUpdate
        }

        var pool: MobilePool {
            .pool(request.operation, unsubscribe: request.bodyFields["consentStatus"] as? String == "unsubscribed")
        }
    }

    func submit(_ request: ConsentRequest, completion: @escaping (HightouchPushSubscriptionResult) -> Void) {
        queue.async { [self] in
            if !self.initialized || self.unavailable != nil { self.wake() }
            if let code = consentRejectionCode(request.operation, gate: host.gate(),
                                               status: request.status?.rawValue, intentOnly: request.intentOnly) {
                return completion(ConsentCoordinator.localRejection(code))
            }
            if let jwt = request.jwt, !JWTCache.valid(jwt) { return completion(.authenticationFailed(.invalid)) }
            guard let r = self.record else { return completion(.unavailable(.mobileAPINotConfigured)) }
            let context = ConsentContext(environmentKey: r.environment.key, sessionId: r.session?.id,
                                         generation: r.generation, deviceId: r.deviceId,
                                         guestLinkVersion: r.guestVersion, now: self.runtime.now())
            // An unrelated profile's JWT must not be available to a later call.
            let shared = request.pkid.map { r.session?.matches($0) == true } ?? false
            let tokens = shared ? self.cache : JWTCache(queue: self.queue, now: self.runtime.now)
            self.consent.submit(request, context: context, send: { [weak self] wire, jwt, finish in
                guard let self else { return }
                let work = ConsentWork(epoch: self.consentEpoch, request: wire, context: context, cache: tokens, user: request.pkid,
                                       complete: finish, token: jwt)
                self.authorize(work, reason: .initial)
            }, completion: completion)
        }
    }

    // Apply the same policy at submission, after authorization and immediately before sending.
    private func consentRejectionCode(_ operation: MobileOperation, gate: MobileGate, status: String?,
                                      intentOnly: Bool, expectedLinkVersion: Int? = nil) -> String? {
        if !gate.enabled { return HightouchPushUnavailableReason.sdkDisabled.rawValue }
        if let unavailable { return unavailable.rawValue }
        if !gate.collection && (status == HightouchPushSubscriptionStatus.subscribed.rawValue ||
                                (operation == .profileRead && !intentOnly)) {
            return HightouchPushUnavailableReason.dataCollectionDisabled.rawValue
        }
        guard let record else { return HightouchPushUnavailableReason.mobileAPINotConfigured.rawValue }
        if operation == .guestRead || operation == .guestWrite {
            guard let current = record.guestVersion else { return "not_guest" }
            if let expectedLinkVersion, current != expectedLinkVersion { return "not_guest" }
        } else {
            if record.wipe { return HightouchPushUnavailableReason.deletionPending.rawValue }
            if record.unlinking { return "unlinking" }
            if record.retired { return "registration_required" }
        }
        return nil
    }

    func consentRejection(_ request: MobileRequest, gate: MobileGate) -> MobileResponse? {
        let fields = request.bodyFields
        guard let code = consentRejectionCode(request.operation, gate: gate, status: fields["consentStatus"] as? String,
                                             intentOnly: fields["intentOnly"] as? Bool == true,
                                             expectedLinkVersion: fields["expectedLinkVersion"] as? Int) else { return nil }
        return .failure(code: code, status: 0, retryAfter: nil)
    }

    private func authorize(_ work: ConsentWork, reason: HightouchPushJWTRequestReason) {
        // An ambiguous unsubscribe may ask for a full read while collection is off.
        if let rejection = consentRejection(work.request, gate: host.gate()) {
            return work.complete(rejection)
        }
        guard let user = work.user else { return enqueue(work) }
        work.cache.token(userId: user, sessionId: work.authSession,
                         explicit: work.token, delegate: host.delegate(), reason: reason) { [weak self] token in
            guard let self, self.consentEpoch == work.epoch else { return }
            if case .rejected(let error) = reason, token == nil {
                self.notifyAuth(user, error, work.authOperation, .rejected)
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
              record?.wipe == false, record?.unlinking == false else {
            // A probe can discover a pending unlink without invalidating the consent queue.
            return work.complete(consentRejection(work.request, gate: host.gate())
                ?? .failure(code: "superseded", status: 0, retryAfter: nil))
        }
        pendingConsent.append(work)
        queue.async { self.drive() }
    }

    func driveConsent() {
        let work = pendingConsent.removeFirst()
        if let rejection = consentRejection(work.request, gate: host.gate()) {
            work.complete(rejection)
            queue.async { self.drive() }
            return
        }
        // A standard-pool floor can make the scheduler idle while an
        // installation probe is still owed. Do not let a guest PUT use
        // its separate safety pool to jump that probe on the same device.
        if work.request.operation == .guestWrite, let record, host.gate().collection || record.stateProbe == .unsubscribe,
           record.stateProbe != nil || record.inFlight != nil {
            work.complete(.failure(code: "evidence_pending", status: 0, retryAfter: nil))
            queue.async { self.drive() }
            return
        }
        if let floor = record?.floors[work.pool], floor > runtime.now() {
            work.complete(.failure(code: "rate_limited", status: 429, retryAfter: nil))
            queue.async { self.drive() }
            return
        }
        transmit(work.request, jwt: work.token, consent: work.complete) { [weak self] response in
            guard let self else { return }
            self.receiveConsent(response, work: work)
            self.drive()
        }
    }

    private func receiveConsent(_ response: MobileResponse, work: ConsentWork) {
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
                backoff(work.request.operation, after: after, pool: code == "verification_unavailable" ? .verification : work.pool)
                persist()
            } else if let user = work.user, let error = HightouchPushJWTError(rawValue: code) {
                work.cache.reject(work.token, userId: user, sessionId: work.authSession, error: error)
                if !work.refreshed {
                    var retry = work
                    retry.refreshed = true
                    retry.token = nil
                    return authorize(retry, reason: .rejected(error))
                }
                notifyAuth(user, error, work.authOperation, .rejected)
            } else if ["workspace_misconfigured", "parent_model_unmapped", "guest_unavailable", "forbidden",
                       "mobile_not_enabled", "unsupported_region"].contains(code) {
                report(code)
            }
        case .success(let envelope):
            if let user = work.user, let warning = envelope.warning.flatMap(HightouchPushJWTError.init(rawValue:)) {
                notifyAuth(user, warning, work.authOperation, .acceptedWithWarning)
            }
        case .ambiguous: break
        }
        work.complete(response)
    }
}
