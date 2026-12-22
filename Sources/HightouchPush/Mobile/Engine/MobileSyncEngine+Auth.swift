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
            guard initialized, unavailable == nil, let previous = record, previous.environment == target else {
                completion?(.unavailable(unavailable ?? (legacy ? .mobileAPINotConfigured : .deletionPending)))
                drive()
                return .rejected
            }
            let switched = previous.session?.matches(userId) == false
            guard let r = applyIdentity(userId, jwt: jwt) else {
                completion?(.authenticationFailed(.subjectMismatch))
                return .rejected
            }
            if let completion { waiters.append(completion) }
            guard persist() else { return .rejected }
            if r.confirmed?.verified == false, jwt == nil, let session = r.session,
               host.gate().open, let delegate = host.delegate() {
                checkForUpgrade(session, delegate: delegate)
            } else if r.confirmed != nil { settle(.reusedLink) }
            else if r.wipe { settle(.deferred("wipe_pending")) }
            else if r.state != .confirmed { settle(.registrationRequired) }
            else if !host.gate().open { settle(.deferred("collection_disabled")) }
            wake(refreshAuth: true)
            return switched ? .switched : .accepted
        }
    }

    private func applyIdentity(_ userId: String, jwt: String?) -> MobileRecord? {
        guard var r = record else { return nil }
        if r.session?.matches(userId) != true {
            resetAuth()
            r.setSession(MobileSession(userId: userId))
            if !r.wipe && r.inFlight?.operation != .logout { cancelFlight() }
        }
        r.failures[.intent] = nil
        r.failures[.link] = nil
        // A setter can synchronously finish a provider request and start a link.
        // Publish the session to the writer first; don't overwrite its evidence.
        record = r
        if let jwt, let session = r.session, !supplyJWT(jwt, for: session) { return nil }
        return record
    }

    func setJWT(_ jwt: String, userId: String) {
        guard JWTCache.valid(jwt) else { return }
        input { engine in
            guard let session = engine.record?.session, session.matches(userId) else { return }
            _ = engine.supplyJWT(jwt, for: session)
        }
    }

    private func supplyJWT(_ jwt: String, for session: MobileSession) -> Bool {
        cache.set(jwt, userId: session.userId, sessionId: session.id)
        guard cache.current(userId: session.userId, sessionId: session.id) == jwt else { return false }
        refreshed = false
        record?.authBlock = nil
        upgradeIfNeeded(jwt)
        return true
    }

    private func upgradeIfNeeded(_ jwt: String) {
        // A hold detaches the profile. Off mode can accept even a valid JWT
        // unverified, so never start another hold for a token already sent.
        guard record?.confirmed?.verified == false, !triedLinkJWTs.contains(mobileHash(Data(jwt.utf8))) else { return }
        refreshed = false
        record?.link = nil
    }

    // Only an explicit identify may ask for a new JWT on an existing link.
    private func checkForUpgrade(_ session: MobileSession, delegate: HightouchPushAuthDelegate) {
        guard authRequest == nil else { return }
        let id = mobileID()
        authRequest = id
        cache.token(userId: session.userId, sessionId: session.id, explicit: nil,
                    delegate: delegate, reason: .initial, refreshCached: true) { [weak self] jwt in
            guard let self, self.authRequest == id, self.record?.session?.id == session.id else { return }
            self.authRequest = nil
            if let jwt, self.host.gate().open { self.upgradeIfNeeded(jwt) }
            if self.record?.confirmed != nil { return self.settle(.reusedLink) }
            if self.persist() { self.queue.async { self.drive() } }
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
            self.write(.link, jwt: jwt)
        }
    }

    func rejectLink(_ error: HightouchPushJWTError) {
        guard let session = record?.session else { return }
        record?.authBlock = error
        guard !refreshed else {
            settle(.authenticationFailed(error))
            notifyAuth(session.userId, error, .link, .rejected)
            return
        }
        refreshed = true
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
            refreshed = true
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
        let operation: HightouchPushAuthNotice.Operation
        let disposition: HightouchPushAuthNotice.Disposition
    }

    func notifyAuth(_ user: String, _ error: HightouchPushJWTError, _ operation: HightouchPushAuthNotice.Operation,
                    _ disposition: HightouchPushAuthNotice.Disposition) {
        let session = record?.session?.id
        let generation = record?.generation
        guard host.delegate() != nil else { return }
        let notice = AuthNotice(session: session, generation: generation, userHash: mobileHash(Data(user.utf8)),
                                error: error, operation: operation, disposition: disposition)
        let failure = HightouchPushAuthNotice(userId: user, error: error, operation: operation,
                                             disposition: disposition, deviceIsLinkPending: record?.intent != nil)
        DispatchQueue.main.async { [weak self, host, epoch] in
            let gate = host.gate()
            guard let self, let delegate = host.delegate(), gate.enabled, operation != .link || gate.collection else { return }
            let view = self.view
            guard view.epoch == epoch, view.record?.generation == generation,
                  view.record?.session?.id == session, self.notified.insert(notice).inserted else { return }
            delegate.hightouchPush(didReceiveAuthenticationNotice: failure)
        }
    }
}
