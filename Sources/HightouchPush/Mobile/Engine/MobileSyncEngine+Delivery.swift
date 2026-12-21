import Foundation

extension MobileSyncEngine {
    var scheduler: MobileScheduler {
        let now = runtime.now()
        return MobileScheduler(now: now, launch: runtime.launch, gate: host.gate(),
                               metadata: runtime.metadata(), interval: host.interval, parked: parked,
                               configurationBlocked: configurationBlock.map { $0 > now } ?? false)
    }

    func drive() {
        guard initialized, unavailable == nil, flight == nil, var r = record else { return }
        if let deadline = configurationBlock, deadline <= runtime.now() { configurationBlock = nil }
        let plan = scheduler
        if plan.gate.enabled, var legacy = r.legacy, !legacy.sent, r.state == .confirmed || r.wipe != nil {
            if legacy.token == nil, let token = r.observed, token.hash == r.acknowledged?.hash {
                legacy.token = token.value
            }
            legacy.sent = true
            r.legacy = .init(deviceId: legacy.deviceId, token: nil, sent: true)
            record = r
            guard persist() else { return }
            DispatchQueue.main.async { [host, legacy, environment = r.environment] in
                host.cleanup(environment, legacy)
            }
        }
        if plan.gate.open && !r.retired && r.wipe == nil && !requestedToken &&
            (r.snapshot.map { $0.providerStatus != "active" } == true ||
             (r.observed?.launch != runtime.launch && (r.observed == nil || r.observed?.hash != r.acknowledged?.hash))) {
            requestedToken = true
            DispatchQueue.main.async { [weak self, host, epoch, generation = r.generation] in
                guard let view = self?.view, view.epoch == epoch, view.unavailable == nil,
                      let live = view.record, live.generation == generation, !live.retired,
                      live.wipe == nil, host.gate().open else { return }
                host.requestToken()
            }
        }
        let next = plan.next(r)
        // Resolve evidence before another write can alter the snapshot.
        if !next.isProbe && r.wipe == nil && r.logout == nil && !pendingConsent.isEmpty {
            return driveConsent()
        }
        switch next {
        case .idle:
            if authRequest == nil { settle(.deferred("pending")) }
            scheduleTimer()
        case .finishLogout:
            record?.logout = nil
            record?.attempts[.logout] = nil
            if persist() { drive() }
        case .finishWipe:
            finishWipe(.confirmed)
        case .probe(let op):
            var fields: [String: Any] = ["deviceId": r.deviceId]
            if let op { fields["requestId"] = r.attempts[op]?.key }
            guard let request = try? MobileRequest(operation: .state, fields: fields) else {
                return storageUnavailable()
            }
            transmit(request, jwt: nil, action: next) { [weak self] response in
                self?.receive(response, operation: op, probe: true, jwt: nil)
            }
        case .write(.link):
            prepareLink()
        case .write(let operation):
            write(operation, jwt: nil)
        }
    }

    func write(_ operation: MobileOperation, jwt: String?) {
        guard var r = record else { return }
        let plan = scheduler
        guard plan.next(r) == .write(operation) else { return drive() }
        do {
            let attempt = try plan.attempt(operation, r)
            r.attempts[operation] = attempt
            if operation == .intent { r.outstandingIntents[attempt.key] = attempt.expectedVersion }
            if operation == .register { r.lastRegistrationSend = attempt.lastSent }
            record = r
            guard persist() else { return }
            transmit(attempt.request, jwt: jwt, action: .write(operation)) { [weak self] response in
                self?.receive(response, operation: operation, probe: false, jwt: jwt)
            }
        } catch {
            block(operation, code: "invalid_request")
            if persist() { drive() }
        }
    }

    /// Reserve the slot on the writer, then hand off to the transport. A queued
    /// send invalidated by a newer input is treated like a cancelled send.
    func transmit(_ request: MobileRequest, jwt: String?, action: MobileScheduler.Action?,
                  completion: @escaping (MobileResponse) -> Void) {
        guard let credential, let r = record else { return storageUnavailable() }
        let id = mobileID()
        flight = id
        let revision = r.revision
        let observed = r.observed?.hash
        let generation = r.generation
        let environment = r.environment
        let safety = r.logout != nil || r.wipe != nil || (action == .probe(nil) && r.stateProbe == .unsubscribe)
        let ordinary = action != nil && !safety
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let allowed = self.queue.sync { () -> Bool in
                guard self.flight == id, let live = self.record, self.verifyCredential() else { return false }
                let gate = self.host.gate()
                if action == nil, let rejection = self.consentRejection(request, gate: gate) {
                    self.flight = nil
                    self.flightConsent = nil
                    completion(rejection)
                    return false
                }
                guard live.generation == generation, live.environment.key == environment.key,
                      gate.enabled, (!ordinary || (gate.open && live.revision == revision && live.observed?.hash == observed)) else {
                    self.flight = nil
                    self.flightConsent = nil
                    if action == nil { completion(.failure(code: "superseded", status: 400, retryAfter: nil)) }
                    self.drive()
                    return false
                }
                return true
            }
            guard allowed else { return }
            let task = self.runtime.client.send(request, environment: environment, credential: credential, jwt: jwt) {
                [weak self] response in
                guard let self else { return }
                self.queue.async {
                    guard self.flight == id, self.record?.generation == generation else { return }
                    self.flight = nil
                    self.task = nil
                    self.flightConsent = nil
                    completion(response)
                }
            }
            self.queue.async {
                if self.flight == id { self.task = task }
                else { DispatchQueue.global().async { task.cancel() } }
            }
        }
    }

    func receive(_ response: MobileResponse, operation: MobileOperation?, probe: Bool, jwt: String?) {
        guard let r = record else { return }
        let actual: MobileOperation = probe ? .state : (operation ?? .state)
        let attempt = operation.flatMap { r.attempts[$0] }
        switch response {
        case .ambiguous:
            backoff(actual)
            if probe { countFailedProbe(attempt, code: "probe_failed") }
        case .failure(let code, let status, let retryAfter):
            handleError(code, status: status, after: retryAfter, op: actual, attempt: attempt, jwt: jwt)
        case .success(let envelope):
            if actual == .wipe { return finishWipe(.confirmed) }
            guard let snapshot = envelope.snapshot, snapshot.deviceId == r.deviceId else {
                backoff(actual)
                if persist() { scheduleTimer() }
                return
            }
            record?.applySnapshot(snapshot)
            if probe {
                record?.stateProbe = nil
                record?.logout?.probe = false
                if r.stateProbe == .ordinary && blockedProbe && r.snapshot != record?.snapshot {
                    for key in r.blocked.keys { record?.conflicts[key] = nil }
                    record?.blocked.removeAll()
                }
            }
            if let attempt {
                resolve(attempt, envelope: envelope, probe: probe)
            }
        }
        guard unavailable == nil, persist() else { return }
        if operation == .link, case .success(let envelope) = response,
           let link = record?.confirmed, link.key == attempt?.key, let session = record?.session {
            let warning = envelope.warning.flatMap(HightouchPushJWTError.init(rawValue:))
            if let warning { notifyAuth(session.userId, warning, .link, .acceptedWithWarning) }
            settle(.linked(verified: link.verified, warning: warning))
        }
        if (record?.acknowledged != nil && r.acknowledged != record?.acknowledged) ||
            (record?.link != nil && r.link?.key != record?.link?.key) {
            DispatchQueue.main.async { [host] in host.identityChanged() }
        }
        drive()
    }

    private func resolve(_ attempt: MobileAttempt, envelope: MobileEnvelope, probe: Bool) {
        guard let current = record, let snapshot = current.snapshot else { return }
        let operation = attempt.operation
        if probe && attempt.phase == .conflict && operation != .register {
            record?.attempts[operation] = nil
            return
        }
        switch AttemptResolver.resolve(attempt, snapshot: snapshot, receipt: envelope.receipt) {
        case .complete:
            retries[operation] = nil
            record?.completeAttempt(attempt, now: runtime.now(), receipt: envelope.receipt)
        case .replay:
            record?.attempts[operation]?.phase = .ready
            if let rejected = attempt.rejected, attempt.sessionId == current.session?.id {
                record?.attempts[operation]?.rejected = nil
                rejectLink(rejected, key: attempt.key)
            } else if !probe {
                record?.attempts[operation]?.phase = .uncertain
                backoff(operation)
            }
        case .replace:
            record?.attempts[operation] = nil
            if operation == .link { record?.intent = nil }
        }
    }

    func scheduleTimer() {
        guard host.gate().enabled, let record else { return }
        let now = runtime.now()
        var deadlines = record.floors.values.filter { $0 > now }
        if let date = configurationBlock, date > now, date != .distantFuture { deadlines.append(date) }
        guard let date = deadlines.min() else { return }
        let id = mobileID()
        timer = id
        runtime.delay(date.timeIntervalSince(now)) { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.timer == id else { return }
                self.timer = nil
                self.drive()
            }
        }
    }

    func backoff(_ op: MobileOperation, after: TimeInterval? = nil, pool: MobilePool? = nil) {
        retries[op, default: 0] += 1
        let count = retries[op] ?? 1
        let safety = record?.logout != nil || record?.wipe != nil
        let delay = RetryPolicy.delay(count, safety: safety, jitter: runtime.jitter(), retryAfter: after)
        let bucket = pool ?? .pool(op)
        let floor = max(record?.floors[bucket] ?? .distantPast, runtime.now().addingTimeInterval(delay))
        record?.floors[bucket] = floor
        if !safety && count >= 8 { parked.insert(op) }
        settle(.deferred("retry"))
    }
}
