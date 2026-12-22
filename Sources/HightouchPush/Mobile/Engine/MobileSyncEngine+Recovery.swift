import Foundation

extension MobileSyncEngine {
    func handleError(_ code: String, status: Int, after: TimeInterval?, op: MobileOperation, jwt: String?, retry: Bool) {
        guard let r = record else { return }
        let key = scheduler.fingerprint(op, r)
        let uncertainSignIn = retry && op == .register && r.inFlight?.sessionId != nil
        if code == "unsupported_region" || code == "mobile_not_enabled" {
            report(code)
            // A push app's registration method is immutable. Only outstanding
            // cleanup can justify a retry without a new launch or environment.
            configurationBlocked = true
            if r.wipe || r.unlinking || r.stateProbe == .unsubscribe {
                backoff(uncertainSignIn ? .state : op, after: max(60, after ?? 0))
            }
            if op == .logout { retryKey = r.inFlight?.key }
            else if op != .state && op != .wipe && !uncertainSignIn { record?.inFlight = nil }
            return
        }
        if uncertainSignIn && status != 409 {
            // Refusing this replay doesn't establish that the original sign-in failed.
            return backoff(.state, after: after)
        }
        if status == 429 || status == 503 {
            // A verifier outage doesn't consume the token or guest-read budget.
            if op != .state && op != .wipe && op != .logout && !retry { record?.inFlight = nil }
            if op == .logout { retryKey = r.inFlight?.key }
            return backoff(op, after: after, pool: code == "verification_unavailable" && op == .link ? .verification : nil)
        }
        if r.wipe && (code == "installation_invalid" || code == "device_occupied") {
            record?.stateProbe = nil
            if r.snapshot == nil, let sent = r.registrationSent {
                let remaining = sent.addingTimeInterval(600).timeIntervalSince(runtime.now())
                if remaining > 0 { return backoff(.wipe, after: remaining) }
            }
            if code == "device_occupied" { return backoff(.wipe) }
            return finishWipe(.noServerRecord)
        }
        if op == .state {
            if r.snapshot == nil && (code == "installation_invalid" || code == "device_occupied") {
                record?.stateProbe = nil
                if r.stateProbe == .collision || code == "device_occupied" { return replaceCollision() }
                if let write = r.inFlight, write.operation == .register {
                    // A 401 can precede commit. Never forget the registration's
                    // intent or claim its address on the strength of a cache.
                    if !(0..<600).contains(runtime.now().timeIntervalSince(write.at)) && !scheduler.canRepeat(write, r) {
                        record?.inFlight = nil
                    } else {
                        retryKey = write.key
                        if !scheduler.canRepeat(write, r) && (r.unlinking || r.observed?.launch == runtime.launch) {
                            backoff(.state)
                        }
                    }
                }
                return
            }
            if code == "installation_invalid" { return invalidate(.invalidCredential) }
            report(code)
            return backoff(.state, after: after)
        }
        if code == "installation_invalid" {
            return op == .register ? replaceCollision() : invalidate(.invalidCredential)
        }
        if op == .link, let error = HightouchPushJWTError(rawValue: code), let session = r.session {
            cache.reject(jwt, userId: session.userId, sessionId: session.id, error: error)
            if retry {
                // JWT checks precede receipt lookup; confirm the original link first.
                record?.authBlock = error
            } else {
                record?.inFlight = nil
                rejectLink(error)
            }
            return
        }
        record?.inFlight = nil
        if status == 409 {
            // A stale guest cancellation means the hold may have won. Keep
            // the read eligible even when collection is off.
            record?.stateProbe = op == .logout ? .recovery : code == "device_occupied" ? .collision : .conflict
            let count = (r.failures[op].flatMap { $0.input == key ? $0.conflicts : nil } ?? 0) + 1
            record?.failures[op] = .init(input: key, conflicts: count)
            if code == "token_occupied" {
                if count < 3 { record?.observed?.launch = nil; requestedToken = false }
                report(code)
            }
            if count >= (code == "idempotency_conflict" ? 2 : 3) {
                if r.unlinking || r.wipe { backoff(.state) }
                else { return block(op, code) }
            }
        } else if status == 400, op == .register || op == .token, r.omitMetadata != key {
            record?.omitMetadata = key
        } else {
            block(op, code)
        }
    }

    func block(_ op: MobileOperation, _ code: String) {
        guard let r = record else { return }
        record?.failures[op] = .init(input: scheduler.fingerprint(op, r),
                                     conflicts: r.failures[op]?.conflicts ?? 0, blocked: code)
        if op == .wipe {
            record?.deletion = .failed(code)
            notifyDeletion(.failed(code))
        }
        report(code)
        settle(.deferred(code))
    }

    private func replaceCollision() {
        guard let old = record, !old.wipe, old.state == .unconfirmed else { return }
        if old.collision {
            record?.inFlight = nil
            return block(.register, "device_occupied")
        }
        do {
            let resolver = InstallationResolver(store: runtime.credentials)
            guard case let .created(fresh, _) = try resolver.resolve(
                environment: old.environment, deviceId: nil, generation: nil, retired: false
            ) else { throw InstallationStoreError.verificationFailed }
            var next = MobileRecord(environment: old.environment, deviceId: fresh.deviceId, generation: fresh.generation)
            next.session = old.session
            next.observed = old.observed
            next.floors = old.floors
            next.collision = true
            credential = fresh
            record = next
            resetAuth(clearCache: false)
        } catch { storageUnavailable() }
    }

    func invalidate(_ reason: HightouchPushInstallationResetReason) {
        resetAuth()
        retire(.invalidated, deletion: .notRequested)
        DispatchQueue.main.async { [host] in host.delegate()?.hightouchPushDidResetInstallation(reason: reason) }
    }

    func notifyDeletion(_ status: HightouchPushDataDeletionStatus) {
        DispatchQueue.main.async { [host] in host.delegate()?.hightouchPush(didUpdateDataDeletionStatus: status) }
    }

    func finishWipe(_ status: HightouchPushDataDeletionStatus) {
        retire(.revoked, deletion: status)
    }

    // Persist retirement before deleting the secret. A crash between them
    // leaves an unambiguous instruction for InstallationResolver on launch.
    private func retire(_ state: MobileRecord.State, deletion: HightouchPushDataDeletionStatus) {
        guard let old = record else { return }
        var dead = MobileRecord(environment: old.environment, deviceId: old.deviceId, generation: old.generation)
        dead.state = state
        dead.deletion = deletion
        dead.session = old.wipe ? old.session : nil
        dead.floors = old.floors
        record = dead
        guard persist() else { return }
        do {
            if credential != nil { try runtime.credentials.delete(old.environment.key) }
            credential = nil
            requestedToken = false
            if target != old.environment {
                if case .failed = deletion { notifyDeletion(deletion) }
                try finishDecommission(dead)
                wake()
            } else if old.wipe { notifyDeletion(deletion) }
        } catch { storageUnavailable() }
    }
}
