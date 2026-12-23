import Foundation

struct MobileHost {
    var gate: () -> MobileGate
    var delegate: () -> HightouchPushAuthDelegate? = { nil }
    var installationObserver: () -> HightouchPushInstallationObserver? = { nil }
    var cachedToken: () -> String? = { nil }
    var requestToken: () -> Void = {}
    var identityChanged: () -> Void = {}
    var report: @MainActor (String) -> Void = { _ in }
    var interval = HightouchPushConfig.defaultTokenUploadInterval
}

struct MobileRuntime {
    var records = MobileRecordStore()
    var credentials: InstallationStoring = DefaultInstallationStore()
    var client: MobileSending = MobileAPIClient()
    var launch = mobileID()
    var now: () -> Date = Date.init
    var metadata: () -> DeviceMetadata = DeviceMetadata.current
    var jitter: () -> Double = { .random(in: 0.5...1) }
    var delay: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: DispatchWorkItem(block: work))
    }
}

/// The queue is the sole writer. Only an immutable copy crosses the getter
/// lock, never a Keychain/file operation, callback or network request.
final class MobileSyncEngine: @unchecked Sendable {
    struct View {
        var record: MobileRecord?
        var unavailable: HightouchPushUnavailableReason?
        var legacy = false
        var epoch = 0
        var deletionFailure: HightouchPushDataDeletionStatus?

        var deviceId: String? {
            guard unavailable == nil, let record, !record.retired else { return nil }
            return record.deviceId
        }
    }
    typealias Completion = (HightouchPushIdentifyResult) -> Void
    let queue = DispatchQueue(label: "com.hightouch.push.mobile")
    let runtime: MobileRuntime
    var host: MobileHost
    var target: MobileEnvironment?
    var epoch = 0
    var record: MobileRecord?
    var credential: InstallationCredential?
    var unavailable: HightouchPushUnavailableReason?
    private var decommissionFailure: HightouchPushDataDeletionStatus?
    var legacy = false
    var dirty = false
    var initialized = false
    var deferredInputs = [(MobileSyncEngine) -> Void]()
    private var pendingSafety: MobileOperation?
    var waiters = [Completion]()
    var task: MobileCancellable?
    var flight: String?
    var flightConsent: ((MobileResponse) -> Void)?
    var timer: String?
    var authRequest: String?
    var triedLinkJWTs = Set<String>()
    var refreshed = false
    var retryKey: String?
    var recoveredSession: String?
    // Reserve a notification only when the main-queue delivery passes its fence.
    @MainActor var notified = Set<AuthNotice>()
    private var reported = Set<String>()
    var retries = [MobileOperation: Int]()
    var parked = Set<MobileOperation>()
    var configurationBlocked = false
    var requestedToken = false
    var blockedProbe = false
    var pendingConsent = [ConsentWork]()
    var consentEpoch = 0
    let consent = ConsentCoordinator()
    lazy var cache = JWTCache(queue: queue, now: runtime.now)
    private let lock = NSLock()
    private var published = View()

    init(runtime: MobileRuntime = MobileRuntime(), host: MobileHost) {
        self.runtime = runtime
        self.host = host
    }

    var view: View {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    func publish() {
        dispatchPrecondition(condition: .onQueue(queue))
        let changing = record?.environment.key != target?.key
        let copy = View(record: changing ? nil : record, unavailable: unavailable ?? (changing ? .deletionPending : nil),
                        legacy: legacy, epoch: epoch, deletionFailure: decommissionFailure)
        lock.lock()
        published = copy
        lock.unlock()
    }

    func report(_ code: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard reported.insert(code).inserted else { return }
        DispatchQueue.main.async { [report = host.report] in report(code) }
    }

    func configure(_ environment: MobileEnvironment?, host: MobileHost) {
        queue.sync {
            epoch += 1
            let changed = target?.key != environment?.key
            resetAuth(clearCache: changed)
            cancelFlight()
            if changed {
                deferredInputs.removeAll()
                pendingSafety = nil // decommission supersedes either safety intent
                configurationBlocked = false
                blockedProbe = false
            }
            self.host = host
            target = environment
            legacy = false
            initialized = false
            wake()
        }
    }

    func stop() {
        queue.sync {
            epoch += 1
            resetAuth()
            cancelFlight()
            initialized = false
            unavailable = .invalidConfiguration
            timer = nil
            publish()
        }
    }

    func trigger(refreshAuth: Bool = true) {
        queue.sync {
            requestedToken = false
            wake(refreshAuth: refreshAuth)
        }
    }

    /// A Keychain reset can occur without a process restart. Never rely on
    /// the in-memory secret once its persistent counterpart disappears.
    func verifyCredential() -> Bool {
        guard let credential, let r = record else { return false }
        do {
            let stored = try runtime.credentials.read(r.environment.key)
            if stored == credential { return true }
            if stored == nil {
                self.credential = nil
                cancelFlight()
                if r.wipe {
                    finishWipe(.failed("credential_lost"))
                } else {
                    invalidate(.credentialLost)
                    drive()
                }
                return false
            }
        } catch {
            // Not readable is different from missing; retain the obligation.
        }
        storageUnavailable()
        return false
    }

    func wake(refreshAuth: Bool = false, resetRetries: Bool = true, driveAfter: Bool = true) {
        dispatchPrecondition(condition: .onQueue(queue))
        if resetRetries {
            parked.removeAll()
            retries.removeAll()
        }
        if !initialized || unavailable == .credentialStorage {
            do {
                if dirty, var record {
                    // Never replace a saved wipe with an earlier dirty logout on retry.
                    if let pendingSafety, record.environment == target { record.applySafety(pendingSafety) }
                    try runtime.records.save(record)
                    dirty = false
                }
                try bootstrap()
                initialized = true
                unavailable = nil
            } catch {
                storageUnavailable()
                return
            }
        }
        if legacy { publish(); return }
        // bootstrap() already committed its record. Only newly applied inputs
        // need another synchronous replacement before driving the scheduler.
        if record?.environment == target && (pendingSafety != nil || !deferredInputs.isEmpty) {
            if let safety = pendingSafety {
                record?.applySafety(safety)
                pendingSafety = nil
            }
            let pending = deferredInputs
            deferredInputs.removeAll()
            for input in pending { input(self) }
            guard persist() else { return }
        } else {
            publish()
        }
        guard driveAfter else { return }
        if record?.authBlock != nil { recoverAuthBlock(explicit: refreshAuth) }
        drive()
    }

    private func bootstrap() throws {
        let store = runtime.records
        retryKey = nil
        let old = try store.restore(target, credentials: runtime.credentials)
        guard let environment = old?.environment ?? target else {
            record = nil
            credential = nil
            legacy = true
            return
        }
        let leaving = environment != target
        let resolver = InstallationResolver(store: runtime.credentials)
        let result = try resolver.resolve(environment: environment, deviceId: old?.deviceId,
                                          retired: old?.retired == true)
        record = old
        credential = nil
        switch result {
        case .existing(let current): credential = current
        case .created(let new, _):
            record = MobileRecord(environment: environment, deviceId: new.deviceId)
            credential = new
        case .missing:
            let deletion = leaving || old?.wipe == true || pendingSafety == .wipe
            pendingSafety = nil
            if deletion {
                record?.state = .revoked
                record?.wipe = false
                record?.deletion = .failed("credential_lost")
                notifyDeletion(.failed("credential_lost"))
            } else {
                record?.state = .invalidated
                DispatchQueue.main.async { [host] in host.installationObserver()?.hightouchPushDidResetInstallation(reason: .credentialLost) }
            }
            record?.setSession(nil)
            record?.observed = nil
            record?.snapshot = nil
            record?.inFlight = nil
            resetAuth()
        case .retired: break
        }
        guard var current = record else { throw CocoaError(.fileReadCorruptFile) }
        if leaving && !current.retired { current.beginWipe() }
        if !leaving && !current.retired && !current.wipe {
            if let token = host.cachedToken(), current.observed?.launch != runtime.launch {
                current.observed = .init(value: token)
            }
            if current.failures.values.contains(where: { $0.blocked != nil }) && !blockedProbe && current.stateProbe == nil {
                current.stateProbe = .ordinary
                blockedProbe = true
            }
        }
        record = current
        try store.save(current)
        try store.clearSafetyFiles()
        if leaving && current.retired { try finishDecommission(current) }
    }

    func finishDecommission(_ previous: MobileRecord) throws {
        if case .failed = previous.deletion { decommissionFailure = previous.deletion }
        try runtime.records.remove()
        requestedToken = false
        configurationBlocked = false
        try bootstrap()
    }

    @discardableResult func persist() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let record else { publish(); return false }
        do {
            try runtime.records.save(record)
            dirty = false
            publish()
            return true
        } catch {
            dirty = true
            storageUnavailable()
            return false
        }
    }

    func storageUnavailable() {
        unavailable = .credentialStorage
        settle(.unavailable(.credentialStorage))
        resetAuth()
        cancelFlight()
        publish()
        report("credential_storage")
    }

    /// Locked-device inputs are held in order until both stores can be read.
    func input(resetRetries: Bool = true, _ work: @escaping (MobileSyncEngine) -> Void) {
        queue.sync {
            deferredInputs.append(work)
            wake(resetRetries: resetRetries)
        }
    }

    func observe(_ value: String, fromOS: Bool) {
        guard !value.isEmpty else { return }
        input(resetRetries: fromOS) { engine in
            guard var r = engine.record, !r.wipe else { return }
            if r.retired {
                guard fromOS && engine.host.gate().open else { return }
                do {
                    let resolver = InstallationResolver(store: engine.runtime.credentials)
                    guard case let .created(new, _) = try resolver.resolve(
                        environment: r.environment, deviceId: nil, retired: false
                    ) else { throw CocoaError(.fileWriteUnknown) }
                    engine.credential = new
                    var fresh = MobileRecord(environment: r.environment, deviceId: new.deviceId)
                    fresh.session = r.session
                    fresh.deletion = r.deletion
                    fresh.floors = r.floors
                    r = fresh
                } catch { engine.storageUnavailable(); return }
            }
            if fromOS {
                r.observed = .init(value: value, launch: engine.runtime.launch)
                for op in [MobileOperation.token, .register] {
                    guard let failure = r.failures[op], let code = failure.blocked else { continue }
                    if MobileFailureCode(rawValue: code) != .tokenOccupied || engine.record?.observed?.launch != engine.runtime.launch ||
                        failure.input != engine.scheduler.fingerprint(op, r) { r.failures[op] = nil }
                }
            } else if r.observed?.launch != engine.runtime.launch {
                r.observed = .init(value: value)
            }
            engine.record = r
        }
    }

    func logout(wipe: Bool = false) {
        queue.sync {
            resetAuth()
            cancelFlight()
            deferredInputs.removeAll() // release any JWT supplied while locked
            let safety: MobileOperation = wipe || pendingSafety == .wipe ? .wipe : .logout
            pendingSafety = safety
            wake()
            if unavailable == .credentialStorage && (dirty || pendingSafety != nil) {
                do { try runtime.records.preserveSafety(safety) }
                catch { report("safety_storage") }
            }
        }
    }

    func cancelFlight() {
        flight = nil
        timer = nil
        if let task { DispatchQueue.global().async { task.cancel() } }
        task = nil
        let completion = flightConsent
        flightConsent = nil
        completion?(.ambiguous)
    }

    func resetAuth(clearCache: Bool = true) {
        authRequest = nil
        if clearCache {
            triedLinkJWTs.removeAll()
            refreshed = false
            recoveredSession = nil
        }
        consentEpoch += 1
        consent.invalidate()
        pendingConsent.removeAll()
        cache.reset(keepingTokens: !clearCache)
        settle(.superseded)
    }

    func settle(_ result: HightouchPushIdentifyResult) {
        let pending = waiters
        waiters.removeAll()
        DispatchQueue.global().async { pending.forEach { $0(result) } }
    }
}
