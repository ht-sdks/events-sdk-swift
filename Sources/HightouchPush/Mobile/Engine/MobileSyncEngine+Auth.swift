import Foundation

extension MobileSyncEngine {
    func identify(_ userId: String, jwt: String? = nil, completion: Completion? = nil) {
        guard validMobileUser(userId) else { return completion?(.unavailable(.invalidUserId)) ?? () }
        if let jwt, !JWTCache.valid(jwt) { return completion?(.authenticationFailed(.invalid)) ?? () }
        queue.sync {
            if !initialized || unavailable != nil { wake() }
            guard var r = record, unavailable == nil, r.wipe?.decommission != true else {
                completion?(.unavailable(unavailable ?? .deletionPending))
                return
            }
            if r.desired?.matches(userId) != true {
                resetAuth()
                r.revision += 1
                let fresh = MobileSession(userId: userId)
                if r.wipe != nil { r.wipe?.queued = fresh }
                else { r.session = fresh }
                r.link = nil
                r.intent = nil
                r.authBlock = nil
                // Never continue a superseded link. A pending intent remains
                // evidence until a probe or a newer intent supersedes it.
                r.attempts[.link] = nil
                if r.attempts[.intent]?.phase == .ready { r.attempts[.intent] = nil }
                if flight != nil && r.wipe == nil && r.logout == nil { cancelFlight() }
            }
            guard let session = r.desired else { return }
            if let jwt {
                cache.set(jwt, userId: userId, sessionId: session.id)
                guard cache.current(userId: userId, sessionId: session.id) == jwt else {
                    completion?(.authenticationFailed(.subjectMismatch))
                    return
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
            if let completion { waiters.append(completion) }
            guard persist() else { return }
            if let link = r.confirmed { settle(.linked(verified: link.verified)) }
            else if r.wipe != nil { settle(.deferred("wipe_pending")) }
            else if r.state != .confirmed { settle(.registrationRequired) }
            else if !host.gate().open { settle(.deferred("collection_disabled")) }
            wake()
        }
    }

    func setJWT(_ jwt: String, userId: String) {
        guard JWTCache.valid(jwt) else { return }
        input { engine in
            guard let session = engine.record?.desired, session.matches(userId) else { return }
            engine.cache.set(jwt, userId: userId, sessionId: session.id)
            if engine.cache.current(userId: userId, sessionId: session.id) == jwt { engine.record?.authBlock = nil }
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

    func rejectLink(_ error: HightouchPushJWTError, jwt: String?, key: String) {
        guard let session = record?.session else { return }
        record?.authBlock = error
        guard authRequests.insert(key).inserted else {
            settle(.authenticationFailed(error))
            notifyAuth(session.userId, error, .link, .rejected)
            return
        }
        refreshBlock(session, error: error)
    }

    func recoverAuthBlock() {
        guard authRequest == nil, host.gate().open, let r = record, let session = r.session,
              let error = r.authBlock else { return }
        if error == .missing && authRequests.insert("launch:" + session.id).inserted {
            record?.authBlock = nil
            persist()
            return
        }
        refreshBlock(session, error: error)
    }

    private func refreshBlock(_ session: MobileSession, error: HightouchPushJWTError) {
        let id = mobileID()
        authRequest = id
        _ = authRequests.insert("launch:" + session.id)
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

    func notifyAuth(_ user: String, _ error: HightouchPushJWTError, _ operation: HightouchPushAuthFailure.Operation,
                    _ disposition: HightouchPushAuthFailure.Disposition) {
        let session = record?.session?.id
        let generation = record?.generation
        let key = (session ?? "") + mobileHash(Data(user.utf8)) + error.rawValue
        guard host.delegate() != nil, notified.insert(key).inserted else { return }
        let failure = HightouchPushAuthFailure(userId: user, error: error, operation: operation,
                                             disposition: disposition, deviceIsLinkPending: record?.intent != nil)
        DispatchQueue.main.async { [weak self, host, epoch] in
            guard let view = self?.view, view.epoch == epoch, view.record?.generation == generation,
                  view.record?.session?.id == session, host.gate().open else { return }
            host.delegate()?.hightouchPush(didFailAuthentication: failure)
        }
    }
}
