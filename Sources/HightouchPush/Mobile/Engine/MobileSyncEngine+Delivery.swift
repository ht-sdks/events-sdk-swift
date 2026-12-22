import Foundation

extension MobileSyncEngine {
    var scheduler: MobileScheduler {
        let now = runtime.now()
        return MobileScheduler(now: now, launch: runtime.launch, gate: host.gate(), metadata: runtime.metadata(),
                               interval: host.interval, parked: parked, configurationBlocked: configurationBlocked,
                               retryKey: retryKey)
    }

    func drive() {
        guard initialized, unavailable == nil, flight == nil, let r = record else { return }
        let plan = scheduler
        if plan.gate.open, !r.retired, !r.wipe, !requestedToken,
           r.snapshot.map({ $0.providerStatus != "active" }) == true ||
           (r.observed?.launch != runtime.launch && (r.observed == nil || r.observed?.hash != r.acknowledged?.hash)) {
            requestedToken = true
            DispatchQueue.main.async { [weak self, host, epoch] in
                guard let view = self?.view, view.epoch == epoch, view.unavailable == nil,
                      let live = view.record, live.generation == r.generation, !live.retired,
                      !live.wipe, host.gate().open else { return }
                host.requestToken()
            }
        }
        let action = plan.next(r)
        if action != .probe && !r.wipe && !r.unlinking && !pendingConsent.isEmpty { return driveConsent() }
        switch action {
        case .idle:
            if authRequest == nil { settle(.deferred("pending")) }
            scheduleTimer()
        case .finishWipe: finishWipe(.confirmed)
        case .probe: write(.state, jwt: nil)
        case .write(.link): prepareLink()
        case .write(let op): write(op, jwt: nil)
        }
    }

    func write(_ op: MobileOperation, jwt: String?) {
        guard let r = record else { return }
        let plan = scheduler
        guard plan.next(r) == (op == .state ? .probe : .write(op)) else { return drive() }
        let request: MobileRequest
        do {
            if op == .state {
                var fields: [String: Any] = ["deviceId": r.deviceId]
                fields["requestId"] = r.inFlight?.key
                request = try MobileRequest(operation: .state, fields: fields)
            } else {
                let (wire, write) = try plan.request(op, r)
                request = wire
                record?.inFlight = write
                retryKey = nil
                if op == .register { record?.registrationSent = plan.now }
                guard persist() else { return }
            }
        } catch {
            block(op, "invalid_request")
            if persist() { scheduleTimer() }
            return
        }
        let retry = request.key != nil && request.key == r.inFlight?.key
        transmit(request, jwt: jwt) { [weak self] response in
            self?.receive(response, op: op, jwt: jwt, retry: retry)
        }
    }

    // Reserve, check and start on the writer. URLSession does all I/O
    // asynchronously. A cancelled task can still commit but cannot call back
    // into the next session: only the owner of this slot may finish it.
    func transmit(_ request: MobileRequest, jwt: String?, consent: ((MobileResponse) -> Void)? = nil,
                  completion: @escaping (MobileResponse) -> Void) {
        guard let credential, let r = record, verifyCredential() else { return }
        // Until credential preflight succeeds there is no possibly committed consent write.
        flightConsent = consent
        let gate = host.gate()
        if flightConsent != nil {
            if let rejection = consentRejection(request, gate: gate) {
                flightConsent = nil
                completion(rejection)
                return
            }
        } else if !gate.enabled || (!gate.collection && !r.wipe && !r.unlinking && r.stateProbe != .unsubscribe) {
            return drive()
        }
        let id = mobileID()
        flight = id
        if request.operation == .link, let jwt { triedLinkJWTs.insert(mobileHash(Data(jwt.utf8))) }
        task = runtime.client.send(request, environment: r.environment, credential: credential, jwt: jwt) { [weak self] result in
            self?.queue.async { [weak self] in
                guard let self, self.flight == id else { return }
                self.flight = nil
                self.task = nil
                self.flightConsent = nil
                completion(result)
            }
        }
    }

    private func receive(_ response: MobileResponse, op: MobileOperation, jwt: String?, retry: Bool) {
        guard let before = record else { return }
        switch response {
        case .ambiguous:
            // Only DELETE can recover a revocation receipt. All other writes
            // leave their evidence intact for the next state read.
            backoff(op == .wipe ? .wipe : .state)
        case .failure(let code, let status, let after):
            handleError(code, status: status, after: after, op: op, jwt: jwt, retry: retry)
        case .success(let envelope):
            if op == .wipe { return finishWipe(.confirmed) }
            guard let snapshot = envelope.snapshot, snapshot.deviceId == before.deviceId,
                  snapshot.stateSeq >= (before.snapshot?.stateSeq ?? 0) else {
                backoff(.state)
                if persist() { scheduleTimer() }
                return
            }
            retries[op] = nil
            var current = before
            current.accept(snapshot, receipt: envelope.receipt, now: runtime.now())
            current.stateProbe = nil
            current.inFlight = nil
            if before.stateProbe == .ordinary && before.snapshot != current.snapshot {
                current.failures.removeAll()
            }
            if let write = before.inFlight {
                let unmatched = op == .state && envelope.receipt != write.key &&
                    snapshot.linkVersion == before.snapshot?.linkVersion
                // The read may have beaten a hold. On a guest snapshot only a
                // matching no-op cancellation receipt fences a late hold.
                if unmatched && (write.operation == .intent || write.operation == .logout ||
                    (write.operation == .link && current.intent != nil && current.authBlock == nil)) {
                    current.inFlight = write
                    retryKey = write.key
                } else if op != .state || envelope.receipt == write.key {
                    current.failures[write.operation] = nil
                }
            }
            record = current
            guard persist() else { return }
            if let link = current.confirmed, link.key != before.confirmed?.key, let session = current.session {
                let warning = envelope.warning.flatMap(HightouchPushJWTError.init(rawValue:))
                if let warning { notifyAuth(session.userId, warning, .link, .acceptedWithWarning) }
                settle(.linked(verified: link.verified, warning: warning))
            } else if before.inFlight?.operation == .link, let error = current.authBlock {
                rejectLink(error)
            }
            if (current.acknowledged != nil && current.acknowledged != before.acknowledged) ||
                (current.confirmed != nil && current.confirmed?.key != before.confirmed?.key) {
                DispatchQueue.main.async { [host] in host.identityChanged() }
            }
            return drive()
        }
        if unavailable == nil && persist() { drive() }
    }

    func scheduleTimer() {
        guard host.gate().enabled, let record else { return }
        let now = runtime.now()
        // Persist the cap once. Merely limiting the timer would re-arm it
        // every day after a large backwards clock adjustment.
        let ceiling = now.addingTimeInterval(RetryPolicy.maxFloorDelay)
        if record.floors.values.contains(where: { $0 > ceiling }) {
            self.record?.floors = record.floors.mapValues { min($0, ceiling) }
            guard persist() else { return }
        }
        let next = record.floors.values.filter { $0 > now }.min()
        let delay = RetryPolicy.remaining(until: next, now: now)
        guard delay > 0 else { return }
        let id = mobileID()
        timer = id
        runtime.delay(delay) { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.timer == id else { return }
                self.timer = nil
                self.drive()
            }
        }
    }

    func backoff(_ op: MobileOperation, after: TimeInterval? = nil, pool: MobilePool? = nil) {
        retries[op, default: 0] += 1
        let count = retries[op] ?? 1
        let safety = record?.unlinking == true || record?.wipe == true
        let delay = RetryPolicy.delay(count, safety: safety, jitter: runtime.jitter(), retryAfter: after)
        let bucket = pool ?? .pool(op)
        let floor = max(record?.floors[bucket] ?? .distantPast, runtime.now().addingTimeInterval(delay))
        record?.floors[bucket] = floor
        if !safety && count >= 8 { parked.insert(op) }
        settle(.deferred("retry"))
    }
}
