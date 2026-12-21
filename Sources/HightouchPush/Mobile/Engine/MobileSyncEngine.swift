import Foundation

struct MobileHost {
    var gate: () -> MobileGate
    var delegate: () -> HightouchPushAuthDelegate? = { nil }
    var analyticsUser: () -> String? = { nil }
    var cachedToken: () -> String? = { nil }
    var requestToken: () -> Void = {}
    var identityChanged: () -> Void = {}
    var cleanup: (MobileEnvironment, MobileRecord.Legacy) -> Void = { _, _ in }
    var report: (String) -> Void = { _ in }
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
    var authRequests = Set<String>()
    var tried = Set<String>()
    var notified = Set<String>()
    var reported = Set<String>()
    var retries = [MobileOperation: Int]()
    var parked = Set<MobileOperation>()
    var configurationBlock: Date?
    var requestedToken = false
    var blockedProbe = false
    var pendingConsent = [ConsentWork]()
    var consentEpoch = 0
    let consent = ConsentCoordinator()
    lazy var cache = JWTCache(queue: queue)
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
        let changing = record?.environment.key != target?.key
        let copy = View(record: changing ? nil : record, unavailable: unavailable ?? (changing ? .deletionPending : nil),
                        legacy: legacy, epoch: epoch)
        lock.lock()
        published = copy
        lock.unlock()
    }

    func report(_ code: String) {
        guard reported.insert(code).inserted else { return }
        DispatchQueue.main.async { [host] in host.report(code) }
    }

    func configure(_ environment: MobileEnvironment?, host: MobileHost) {
        queue.sync {
            epoch += 1
            let changed = target?.key != environment?.key
            cancelFlight()
            resetAuth(clearCache: changed)
            if changed {
                deferredInputs.removeAll()
                pendingSafety = nil // decommission supersedes either safety intent
                configurationBlock = nil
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
            cancelFlight()
            resetAuth()
            initialized = false
            unavailable = .invalidConfiguration
            timer = nil
            publish()
        }
    }

    func trigger() {
        queue.sync {
            requestedToken = false
            wake()
        }
    }

    /// A Keychain reset can occur without a process restart. Never rely on
    /// the in-memory secret once its persistent counterpart disappears.
    func verifyCredential() -> Bool {
        guard let credential, let r = record else { return false }
        do {
            let stored = try runtime.credentials.read(r.environment.key)
            if stored == credential { return true }
            if stored == nil && r.wipe == nil {
                self.credential = nil
                cancelFlight()
                invalidate(.credentialLost)
                drive()
                return false
            }
            if r.wipe != nil {
                record?.deletion = .failed("credential_lost")
                if persist() { notifyDeletion(.failed("credential_lost")) }
            }
        } catch {
            // Not readable is different from missing; retain the obligation.
        }
        storageUnavailable()
        return false
    }

    func wake() {
        parked.removeAll()
        retries.removeAll()
        if let date = configurationBlock, date <= runtime.now() { configurationBlock = nil }
        if !initialized || unavailable == .credentialStorage {
            do {
                if dirty, let record { try runtime.records.save(record); dirty = false }
                try bootstrap()
                initialized = true
                unavailable = nil
            } catch {
                storageUnavailable()
                return
            }
        }
        if legacy { publish(); return }
        if record?.wipe?.decommission != true {
            if let safety = pendingSafety, let current = record {
                if safety == .wipe { record?.beginWipe(decommission: false) }
                else { record?.beginLogout() }
                let key = scheduler.fingerprint(safety, current)
                record?.blocked[key] = nil
                record?.conflicts[key] = nil
                pendingSafety = nil
            }
            let pending = deferredInputs
            deferredInputs.removeAll()
            for input in pending { input(self) }
        }
        guard persist() else { return }
        if record?.authBlock != nil { recoverAuthBlock() }
        drive()
    }

    private func bootstrap() throws {
        let store = runtime.records
        var index = try store.index()
        guard let environment = index.active ?? target else {
            record = nil
            credential = nil
            legacy = true
            return
        }
        let old = try store.load(environment)
        let leaving = environment.key != target?.key
        if leaving && old == nil {
            // The index may have survived an interrupted local cleanup.
            if try runtime.credentials.read(environment.key) != nil {
                throw CocoaError(.fileReadCorruptFile)
            }
            index.active = nil
            try store.save(index)
            try bootstrap()
            return
        }
        let migration = !index.migrated && old == nil ? try store.legacyID() : nil
        let resolver = InstallationResolver(store: runtime.credentials)
        let result = try resolver.resolve(environment: environment, deviceId: old?.deviceId,
                                          generation: old?.generation, retired: old?.retired == true)
        record = old
        credential = nil
        switch result {
        case .existing(let current):
            credential = current
        case .created(let new, let reinstalled):
            var fresh = MobileRecord(environment: environment, deviceId: new.deviceId, generation: new.generation)
            if !reinstalled, let migration {
                fresh.legacy = .init(deviceId: migration, token: host.cachedToken())
                if let user = host.analyticsUser(), validMobileUser(user) {
                    fresh.session = MobileSession(userId: user, origin: .migratedFromLegacy)
                }
            }
            record = fresh
            credential = new
        case .missing:
            if old?.wipe != nil || leaving {
                record?.deletion = .failed("credential_lost")
                if let record { try store.save(record) }
                throw CocoaError(.fileReadNoPermission)
            }
            invalidate(.credentialLost)
        case .retired: break
        }
        guard var current = record else { throw CocoaError(.fileReadCorruptFile) }
        if leaving && !current.retired { current.beginWipe(decommission: true) }
        if !leaving && !current.retired && current.wipe == nil {
            if let token = host.cachedToken(), current.observed?.launch != runtime.launch {
                current.observed = .init(value: token)
            }
            let user = host.analyticsUser()
            if old != nil, current.session.map({ Data($0.userId.utf8) }) != user.map({ Data($0.utf8) }) {
                print("[HightouchPush] Analytics and push identities differ; retaining the push session.")
            }
            if !current.blocked.isEmpty && !blockedProbe {
                if current.stateProbe == nil { current.stateProbe = .ordinary }
                blockedProbe = true
            }
        }
        record = current
        try store.save(current)
        if index.active == nil || !index.migrated {
            index.active = environment
            index.migrated = true
            try store.save(index)
        }
        if leaving && current.retired { try finishDecommission(current) }
    }

    func finishDecommission(_ previous: MobileRecord) throws {
        try runtime.records.remove(previous.environment)
        try runtime.records.save(MobileIndex(active: nil, migrated: true))
        record = nil
        credential = nil
        requestedToken = false
        initialized = false
        try bootstrap()
        initialized = true
    }

    @discardableResult func persist() -> Bool {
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
    func input(_ work: @escaping (MobileSyncEngine) -> Void) {
        queue.sync {
            deferredInputs.append(work)
            wake()
        }
    }

    func observe(_ value: String, fromOS: Bool) {
        guard !value.isEmpty else { return }
        input { engine in
            guard var r = engine.record, r.wipe == nil else { return }
            if r.retired {
                guard fromOS && engine.host.gate().open else { return }
                do {
                    let resolver = InstallationResolver(store: engine.runtime.credentials)
                    guard case let .created(new, _) = try resolver.resolve(
                        environment: r.environment, deviceId: nil, generation: nil, retired: false
                    ) else { throw CocoaError(.fileWriteUnknown) }
                    engine.credential = new
                    var fresh = MobileRecord(environment: r.environment, deviceId: new.deviceId, generation: new.generation)
                    fresh.session = r.session
                    fresh.deletion = r.deletion
                    fresh.floors = r.floors
                    r = fresh
                } catch { engine.storageUnavailable(); return }
            }
            if fromOS {
                r.observed = .init(value: value, launch: engine.runtime.launch)
                for op in [MobileOperation.token, .register] {
                    let key = engine.scheduler.fingerprint(op, r)
                    if r.blocked[key] != "token_occupied" || engine.record?.observed?.launch != engine.runtime.launch {
                        r.blocked[key] = nil
                        if r.conflicts[key, default: 0] >= 3 { r.conflicts[key] = nil }
                    }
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
            if pendingSafety != .wipe { pendingSafety = wipe ? .wipe : .logout }
            wake()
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
        if clearCache { authRequests.removeAll() }
        consentEpoch += 1
        consent.invalidate()
        pendingConsent.removeAll()
        if clearCache { tried.removeAll() }
        cache.reset(keepingTokens: !clearCache)
        settle(.superseded)
    }

    func settle(_ result: HightouchPushIdentifyResult) {
        let pending = waiters
        waiters.removeAll()
        DispatchQueue.global().async { pending.forEach { $0(result) } }
    }
}
