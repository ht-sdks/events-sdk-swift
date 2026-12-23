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
    var timer: String?
    var authRequest: String?
    var triedLinkJWTs = Set<String>()
    var refreshed = false
    var retryKey: String?
    var recoveredSession: String?
    private var reported = Set<String>()
    var retries = [MobileOperation: Int]()
    var parked = Set<MobileOperation>()
    var configurationBlocked = false
    var requestedToken = false
    var blockedProbe = false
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
}
