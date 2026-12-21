import Foundation

extension MobileSyncEngine {
    enum IdentityChange { case accepted, switched, rejected }

    /// Decide on the writer, then let the facade emit analytics outside the queue.
    @discardableResult
    func identify(_ userId: String, jwt: String? = nil, completion: Completion? = nil) -> IdentityChange {
        guard validMobileUser(userId) else { completion?(.unavailable(.invalidUserId)); return .rejected }
        if let jwt, !JWTCache.valid(jwt) { completion?(.authenticationFailed(.invalid)); return .rejected }
        return queue.sync {
            if !initialized || unavailable == .credentialStorage { wake(driveAfter: false) }
            guard initialized, unavailable == nil, let previous = record, previous.wipe?.decommission != true else {
                completion?(.unavailable(unavailable ?? (legacy ? .mobileAPINotConfigured : .deletionPending)))
                drive()
                return .rejected
            }
            let switched = previous.desired?.matches(userId) == false
            guard let r = applyIdentity(userId, jwt: jwt) else {
                completion?(.authenticationFailed(.subjectMismatch))
                return .rejected
            }
            if let completion { waiters.append(completion) }
            guard persist() else { return .rejected }
            if let link = r.confirmed { settle(.linked(verified: link.verified)) }
            else if r.wipe != nil { settle(.deferred("wipe_pending")) }
            else if r.state != .confirmed { settle(.registrationRequired) }
            else if !host.gate().open { settle(.deferred("collection_disabled")) }
            wake(refreshAuth: true)
            return switched ? .switched : .accepted
        }
    }

    private func applyIdentity(_ userId: String, jwt: String?) -> MobileRecord? {
        guard var r = record else { return nil }
        if r.desired?.matches(userId) != true {
            resetAuth()
            r.revision += 1
            let fresh = MobileSession(userId: userId)
            if r.wipe != nil { r.wipe?.queued = fresh }
            else { r.session = fresh }
            r.link = nil
            r.intent = nil
            r.authBlock = nil
            // Never continue a superseded link. Keep the intent as evidence.
            r.attempts[.link] = nil
            if r.attempts[.intent]?.phase == .ready { r.attempts[.intent] = nil }
            if flight != nil && r.wipe == nil && r.logout == nil { cancelFlight() }
        }
        if let jwt, let session = r.desired {
            // A setter can synchronously finish a provider request and
            // journal a link. Do not overwrite that journal with `r`.
            record = r
            cache.set(jwt, userId: userId, sessionId: session.id)
            if let live = record { r = live }
            guard cache.current(userId: userId, sessionId: session.id) == jwt else { return nil }
            if let key = r.attempts[.link]?.key, !tried.contains(mobileHash(Data(jwt.utf8))) {
                refreshedAttempts.remove(key)
            }
            r.authBlock = nil
            if r.confirmed?.verified == false && !tried.contains(mobileHash(Data(jwt.utf8))) {
                r.link = nil
                r.revision += 1
            }
        }
        for op in [MobileOperation.intent, .link] {
            let key = scheduler.fingerprint(op, r)
            r.blocked[key] = nil
            r.conflicts[key] = nil
        }
        record = r
        return r
    }

    func setJWT(_ jwt: String, userId: String) {
        guard JWTCache.valid(jwt) else { return }
        input { engine in
            guard let session = engine.record?.desired, session.matches(userId) else { return }
            engine.cache.set(jwt, userId: userId, sessionId: session.id)
            if engine.cache.current(userId: userId, sessionId: session.id) == jwt {
                if let key = engine.record?.attempts[.link]?.key, !engine.tried.contains(mobileHash(Data(jwt.utf8))) {
                    engine.refreshedAttempts.remove(key)
                }
                engine.record?.authBlock = nil
            }
        }
    }

    func prepareLink() {
        guard authRequest == nil, let session = record?.session else { return }
        let id = mobileID()
        authRequest = id
        cache.token(userId: session.userId, sessionId: session.id, explicit: nil,
                    delegate: host.delegate(), reason: .initial) { [weak self] jwt in
            guard let self, self.authRequest == id else { return }
            self.authRequest = nil
            guard self.flight == nil, self.record?.session?.id == session.id else { return }
            if let jwt { self.tried.insert(mobileHash(Data(jwt.utf8))) }
            self.write(.link, jwt: jwt)
        }
    }

    func rejectLink(_ error: HightouchPushJWTError, key: String) {
        guard let session = record?.session else { return }
        record?.authBlock = error
        guard refreshedAttempts.insert(key).inserted else {
            settle(.authenticationFailed(error))
            notifyAuth(session.userId, error, .link, .rejected)
            return
        }
        refreshBlock(session, error: error)
    }

    func recoverAuthBlock(explicit: Bool) {
        guard authRequest == nil, host.gate().open, let r = record, let session = r.session,
              let error = r.authBlock else { return }
        let firstWake = recoveredSession != session.id
        recoveredSession = session.id
        if error == .missing && firstWake {
            // prepareLink will ask the provider once, or retry unauthenticated
            // once. A rejection of this retry must not start another refresh.
            if let key = r.attempts[.link]?.key { refreshedAttempts.insert(key) }
            record?.authBlock = nil
            persist()
            return
        }
        if firstWake || explicit {
            refreshBlock(session, error: error)
        } else {
            notifyAuth(session.userId, error, .link, .rejected)
        }
    }

    private func refreshBlock(_ session: MobileSession, error: HightouchPushJWTError) {
        let id = mobileID()
        authRequest = id
        recoveredSession = session.id
        cache.token(userId: session.userId, sessionId: session.id, explicit: nil,
                    delegate: host.delegate(), reason: .rejected(error)) { [weak self] jwt in
            guard let self, self.authRequest == id, self.record?.session?.id == session.id else { return }
            self.authRequest = nil
            if jwt != nil {
                self.record?.authBlock = nil
                if self.persist() { self.queue.async { self.drive() } }
            } else {
                self.settle(.authenticationFailed(error))
                self.notifyAuth(session.userId, error, .link, .rejected)
            }
        }
    }

    struct AuthNotice: Hashable {
        let session: String?
        let generation: String?
        let userHash: String
        let error: HightouchPushJWTError
        let operation: HightouchPushAuthFailure.Operation
        let disposition: HightouchPushAuthFailure.Disposition
    }

    func notifyAuth(_ user: String, _ error: HightouchPushJWTError, _ operation: HightouchPushAuthFailure.Operation,
                    _ disposition: HightouchPushAuthFailure.Disposition) {
        let session = record?.session?.id
        let generation = record?.generation
        guard host.delegate() != nil else { return }
        let notice = AuthNotice(session: session, generation: generation, userHash: mobileHash(Data(user.utf8)),
                                error: error, operation: operation, disposition: disposition)
        let failure = HightouchPushAuthFailure(userId: user, error: error, operation: operation,
                                             disposition: disposition, deviceIsLinkPending: record?.intent != nil)
        DispatchQueue.main.async { [weak self, host, epoch] in
            let gate = host.gate()
            guard let self, let delegate = host.delegate(), gate.enabled, operation != .link || gate.collection else { return }
            let view = self.view
            guard view.epoch == epoch, view.record?.generation == generation,
                  view.record?.session?.id == session, self.notified.insert(notice).inserted else { return }
            delegate.hightouchPush(didFailAuthentication: failure)
        }
    }
}
