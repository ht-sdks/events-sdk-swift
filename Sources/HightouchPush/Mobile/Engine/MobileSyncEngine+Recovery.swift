import Foundation

extension MobileSyncEngine {
    func handleError(_ code: String, status: Int, after: TimeInterval?, op: MobileOperation,
                     attempt: MobileAttempt?, jwt: String?) {
        guard let r = record else { return }
        if status == 429 || status == 503 {
            if op != .state { record?.attempts[op]?.phase = .ready }
            if op == .state { countFailedProbe(attempt, code: code) }
            return backoff(op, after: after)
        }
        if code == "unsupported_region" || code == "mobile_not_enabled" {
            report(code)
            if op != .state { record?.attempts[op]?.phase = .ready }
            configurationBlock = code == "unsupported_region" ? .distantFuture : runtime.now().addingTimeInterval(60)
            if r.wipe != nil || r.logout != nil || (op == .state && r.stateProbe == .unsubscribe) {
                backoff(op, after: 60)
            }
            settle(.deferred(code))
            return
        }
        if let wipe = r.wipe, code == "installation_invalid" || code == "device_occupied" {
            // A state probe cannot prove a wipe or prevent a late registration.
            // Leave the conflict phase and recheck with DELETE, never register.
            if op == .state || code == "device_occupied" {
                record?.attempts[.wipe] = nil
            }
            if let deadline = wipe.recheckAfter, deadline > runtime.now() {
                return backoff(.wipe, after: deadline.timeIntervalSince(runtime.now()))
            }
            if code == "device_occupied" { return backoff(.wipe) }
            return finishWipe(.noServerRecord)
        }
        if op == .state && r.state == .unconfirmed && (code == "installation_invalid" || code == "device_occupied") {
            record?.logout?.probe = false
            record?.stateProbe = nil
            if attempt?.conflict == "device_occupied" || code == "device_occupied" {
                replaceCollision()
            } else if attempt?.phase == .conflict {
                record?.attempts[.register] = nil
            } else {
                record?.attempts[.register]?.phase = .ready
            }
            return
        }
        if code == "installation_invalid" {
            if r.state == .unconfirmed && op == .register { return replaceCollision() }
            return invalidate(.invalidCredential)
        }
        if op == .state {
            countFailedProbe(attempt, code: code)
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
            return rejectLink(error, key: attempt.key)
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

    func countFailedProbe(_ attempt: MobileAttempt?, code: String) {
        guard let attempt, attempt.phase == .conflict,
              attempt.operation != .wipe, attempt.operation != .logout else { return }
        countConflict(attempt, code: code)
    }

    func countConflict(_ attempt: MobileAttempt, code: String, limit: Int = 3) {
        record?.conflicts[attempt.fingerprint, default: 0] += 1
        if (record?.conflicts[attempt.fingerprint] ?? 0) >= limit {
            if attempt.operation == .wipe && record?.wipe?.decommission == true && code == "stale_link" {
                // A region switch has no host-side retry button. Throttle
                // repeated races, but keep probing until the DELETE succeeds.
                report(code)
                return backoff(.wipe)
            }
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
        guard let old = record, old.wipe == nil, old.state == .unconfirmed else { return }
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
            resetAuth(clearCache: false)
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
        let dead = old.tombstone(status)
        record = dead
        // Commit the tombstone before deleting the credential. The resolver
        // finishes deletion on the next launch if interrupted between them.
        guard persist() else { return }
        do {
            if credential != nil { try runtime.credentials.delete(old.environment.key) }
            credential = nil
            requestedToken = false
            if wipe.decommission {
                if case .failed = status { notifyDeletion(status) }
                try finishDecommission(dead)
                wake()
            } else {
                notifyDeletion(status)
                drive()
            }
        } catch { storageUnavailable() }
    }
}
