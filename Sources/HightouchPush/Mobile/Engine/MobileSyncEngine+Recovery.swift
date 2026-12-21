import Foundation

extension MobileSyncEngine {
    func handleError(_ code: String, status: Int, after: TimeInterval?, op: MobileOperation,
                     attempt: MobileAttempt?, jwt: String?) {
        guard let r = record else { return }
        if status == 429 || status == 503 {
            if op != .state { record?.attempts[op]?.phase = .ready }
            if op == .state, let attempt, attempt.phase == .conflict { countConflict(attempt, code: code) }
            return backoff(op, after: after)
        }
        if code == "unsupported_region" || code == "mobile_not_enabled" {
            report(code)
            if op != .state { record?.attempts[op]?.phase = .ready }
            configurationBlock = code == "unsupported_region" ? .distantFuture : runtime.now().addingTimeInterval(60)
            if r.wipe != nil || r.logout != nil { backoff(op, after: 60) }
            settle(.deferred(code))
            return
        }
        if op == .state && r.state == .unconfirmed && (code == "installation_invalid" || code == "device_occupied") {
            record?.logout?.probe = false
            record?.needsState = false
            if attempt?.conflict == "device_occupied" || code == "device_occupied" {
                replaceCollision()
            } else {
                record?.attempts[.register]?.phase = .ready
            }
            return
        }
        if code == "installation_invalid" {
            if r.wipe != nil {
                if let deadline = r.wipe?.recheckAfter, deadline > runtime.now() {
                    return backoff(.wipe, after: deadline.timeIntervalSince(runtime.now()))
                }
                return finishWipe(.noServerRecord)
            }
            if r.state == .unconfirmed && op == .register { return replaceCollision() }
            return invalidate(.invalidCredential)
        }
        if op == .state {
            if let attempt, attempt.phase == .conflict { countConflict(attempt, code: code) }
            report(code)
            return backoff(.state)
        }
        guard let attempt else { return }
        if op == .link, let error = HightouchPushJWTError(rawValue: code), let session = r.session {
            cache.reject(jwt, userId: session.userId, sessionId: session.id, error: error)
            if attempt.replayed {
                record?.attempts[.link]?.rejected = error
                return // The first write may already have committed. Probe again.
            }
            record?.attempts[.link]?.phase = .ready
            return rejectLink(error, jwt: jwt, key: attempt.key)
        }
        switch code {
        case "stale_link", "stale_token", "idempotency_conflict", "device_occupied":
            record?.attempts[op]?.phase = .conflict
            record?.attempts[op]?.conflict = code
            countConflict(attempt, code: code, limit: code == "idempotency_conflict" ? 2 : 3)
        case "token_occupied":
            record?.attempts[op] = nil
            countConflict(attempt, code: code)
            // Before the limit, require new OS evidence. At the limit retain
            // the launch marker so another callback cannot reset this budget.
            if record?.blocked[attempt.fingerprint] == nil && r.observed?.value == attempt.token {
                record?.observed?.launch = nil
                requestedToken = false
            }
            report(code)
        default:
            record?.attempts[op] = nil
            if status == 400, op == .register || op == .token,
               !r.omitMetadata.contains(attempt.fingerprint) {
                record?.omitMetadata.insert(attempt.fingerprint)
            } else { block(op, code: code, key: attempt.fingerprint) }
        }
    }

    func countConflict(_ attempt: MobileAttempt, code: String, limit: Int = 3) {
        record?.conflicts[attempt.fingerprint, default: 0] += 1
        if (record?.conflicts[attempt.fingerprint] ?? 0) >= limit {
            block(attempt.operation, code: code, key: attempt.fingerprint)
        }
    }

    func block(_ op: MobileOperation, code: String, key: String? = nil) {
        guard let current = record else { return }
        record?.blocked[key ?? scheduler.fingerprint(op, current)] = code
        record?.attempts[op] = nil
        if op == .wipe {
            record?.deletion = .failed(code)
            notifyDeletion(.failed(code))
        }
        report(code)
        settle(.deferred(code))
    }

    private func replaceCollision() {
        guard let old = record else { return }
        guard !old.collision else { return block(.register, code: "device_occupied") }
        do {
            let fresh = try InstallationCredential.mint()
            try runtime.credentials.update(fresh, for: old.environment.key)
            guard try runtime.credentials.read(old.environment.key) == fresh else {
                throw InstallationStoreError.verificationFailed
            }
            var next = MobileRecord(environment: old.environment, deviceId: fresh.deviceId, generation: fresh.generation)
            next.session = old.session
            next.legacy = old.legacy
            next.observed = old.observed
            next.floors = old.floors
            next.collision = true
            credential = fresh
            record = next
            resetAuth()
        } catch { storageUnavailable() }
    }

    func invalidate(_ reason: HightouchPushInstallationResetReason) {
        guard let old = record else { return }
        resetAuth()
        var dead = MobileRecord(environment: old.environment, deviceId: old.deviceId, generation: old.generation)
        dead.state = .invalidated
        dead.floors = old.floors
        dead.legacy = old.legacy
        record = dead
        requestedToken = false
        guard persist() else { return }
        do {
            if credential != nil { try runtime.credentials.delete(old.environment.key) }
            credential = nil
            DispatchQueue.main.async { [host] in host.delegate()?.hightouchPushDidResetInstallation(reason: reason) }
        } catch { storageUnavailable() }
    }

    func notifyDeletion(_ status: HightouchPushDataDeletionStatus) {
        DispatchQueue.main.async { [host] in host.delegate()?.hightouchPush(didUpdateDataDeletionStatus: status) }
    }

    func finishWipe(_ status: HightouchPushDataDeletionStatus) {
        guard let old = record, let wipe = old.wipe else { return }
        var dead = MobileRecord(environment: old.environment, deviceId: old.deviceId, generation: old.generation)
        dead.state = .revoked
        dead.session = wipe.queued
        dead.deletion = status
        dead.floors = old.floors
        record = dead
        // Commit the tombstone before deleting the credential. The resolver
        // finishes deletion on the next launch if interrupted between them.
        guard persist() else { return }
        do {
            if credential != nil { try runtime.credentials.delete(old.environment.key) }
            credential = nil
            requestedToken = false
            if wipe.decommission {
                try finishDecommission(dead)
                wake()
            } else {
                notifyDeletion(status)
                drive()
            }
        } catch { storageUnavailable() }
    }
}
