import Foundation
@_spi(HightouchInternal) import Hightouch
#if os(iOS) || targetEnvironment(macCatalyst)
import UIKit
#endif

/// Captured by the analytics plugin. Never look up a different installation
/// just because a different Analytics instance was initialized later.
struct MobileBinding {
    let engine: MobileSyncEngine?
    let reason: HightouchPushUnavailableReason?
    let key: String?

    var mobile: Bool { reason != nil || engine?.view.legacy == false }
    var failure: HightouchPushUnavailableReason {
        reason ?? engine?.view.unavailable ?? .mobileAPINotConfigured
    }
    var record: MobileRecord? {
        guard let view = engine?.view, view.record?.environment.key == key else { return nil }
        return view.record
    }
    var deviceId: String? {
        guard let view = engine?.view, view.record?.environment.key == key else { return nil }
        return view.deviceId
    }
}

extension HightouchPush {
    private static let bindingLock = NSLock()
    private static var binding = MobileBinding(engine: nil, reason: nil, key: nil)
    static var mobile: MobileBinding {
        bindingLock.lock()
        defer { bindingLock.unlock() }
        return binding
    }
    static var testingRuntime: MobileRuntime? {
        didSet {
            mobile.engine?.stop()
            bindingLock.lock()
            binding = MobileBinding(engine: nil, reason: nil, key: nil)
            bindingLock.unlock()
        }
    }
    private static let legacyNotice: Void = {
        print("[HightouchPush] Push delivery on current backends requires mobileRegion.")
    }()

    static func configureMobile(analytics: Analytics, config: HightouchPushConfig,
                                bundlePath: String = Bundle.main.bundlePath) -> MobileBinding {
        let old = mobile.engine
        let next: MobileBinding
        #if os(iOS) || targetEnvironment(macCatalyst)
        let supported = true
        #else
        let supported = testingRuntime != nil
        #endif
        if bundlePath.hasSuffix(".appex") || !supported {
            old?.stop()
            next = MobileBinding(engine: nil, reason: config.mobileRegion == nil && config.overrideURL == nil
                                 ? nil : .unsupportedPlatform, key: nil)
        } else {
            do {
                if config.mobileRegion == nil && config.overrideURL != nil { throw MobileEnvironment.ValidationError.invalidBaseURL }
                let env = try config.mobileRegion.map {
                    try MobileEnvironment(appId: config.appId, region: $0, override: config.overrideURL)
                }
                let host = MobileHost(
                    gate: { MobileGate(enabled: analytics.enabled, collection: analytics.dataCollectionEnabled) },
                    appId: config.appId,
                    delegate: { config.authDelegate }, analyticsUser: { analytics.userId },
                    cachedToken: { HightouchPush.deviceTokenHex },
                    requestToken: { requestMobileToken() },
                    identityChanged: { HightouchMessages.identityDidChange() },
                    cleanup: { environment, legacy in
                        CepEventTracking.retireLegacy(analytics: analytics, environment: environment, legacy: legacy)
                    },
                    report: { code in analytics.reportInternalError(MobileError(code: code)) },
                    interval: config.tokenUploadInterval
                )
                let engine = old ?? MobileSyncEngine(runtime: testingRuntime ?? MobileRuntime(), host: host)
                engine.configure(env, host: host)
                next = MobileBinding(engine: engine, reason: nil, key: env?.key)
            } catch {
                old?.stop()
                next = MobileBinding(engine: nil, reason: .invalidConfiguration, key: nil)
                if mobile.reason != .invalidConfiguration {
                    analytics.reportInternalError(MobileError(code: "invalid_configuration"))
                }
            }
        }
        if !next.mobile { _ = legacyNotice }
        bindingLock.lock()
        binding = next
        bindingLock.unlock()
        return next
    }

    private struct MobileError: LocalizedError {
        let code: String
        var errorDescription: String? { "Hightouch Mobile API: \(code)" }
    }

    static func requestMobileToken() {
        #if os(iOS) || targetEnvironment(macCatalyst)
        guard Bundle.main.bundleURL.pathExtension == "app", testingRuntime == nil else { return }
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    static func inboxFence(userId: String, token: String) -> String? {
        let binding = mobile
        guard binding.reason == nil else { return nil }
        guard let view = binding.engine?.view, !view.legacy else { return "legacy" }
        guard view.unavailable == nil, let record = view.record, record.environment.key == binding.key else { return nil }
        return record.inboxFence(userId: userId, token: token)
    }

    static func submitConsent(_ request: ConsentRequest, completion: @escaping (HightouchPushSubscriptionResult) -> Void) {
        let binding = mobile
        guard binding.mobile, let engine = binding.engine else { return completion(.unavailable(binding.failure)) }
        engine.submit(request, completion: completion)
    }

    /// Supplies a replacement token only for this exact local sign-in.
    public static func setJWT(_ jwt: String, forUserId userId: String) {
        if mobile.mobile { mobile.engine?.setJWT(jwt, userId: userId) }
    }

    public static var linkState: HightouchPushLinkState {
        let binding = mobile
        let view = binding.engine?.view
        guard view?.unavailable == nil, let record = view?.record, record.environment.key == binding.key else {
            return .unavailable(binding.reason ?? view?.unavailable ?? .mobileAPINotConfigured)
        }
        return record.linkState
    }

    public static var dataDeletionStatus: HightouchPushDataDeletionStatus {
        let binding = mobile
        let view = binding.engine?.view
        if let record = view?.record, record.environment.key == binding.key, record.deletion != .notRequested {
            return record.deletion
        }
        if let failure = view?.deletionFailure { return failure }
        if let record = view?.record, record.environment.key == binding.key { return record.deletion }
        return .unavailable(binding.reason ?? view?.unavailable ?? .mobileAPINotConfigured)
    }

    @_spi(HightouchInternal) public static var mobileDiagnostics: [String: String] {
        guard let r = mobile.record else { return ["unavailable": mobile.failure.rawValue] }
        var result = ["environment": r.environment.key, "baseURL": r.environment.baseURL.absoluteString,
                      "deviceId": r.deviceId, "generation": r.generation, "installation": r.state.rawValue,
                      "logout": String(r.logout != nil), "wipe": String(r.wipe != nil),
                      "blocked": String(describing: r.blocked), "retryFloors": String(describing: r.floors),
                      "observedSuffix": String(r.observed?.value.suffix(4) ?? ""), "confirmedSuffix": r.acknowledged?.suffix ?? ""]
        if let s = r.snapshot {
            result["linkState"] = s.linkState
            result["linkVersion"] = String(s.linkVersion)
            result["tokenVersion"] = String(s.tokenVersion)
            result["stateSeq"] = String(s.stateSeq)
            result["providerStatus"] = s.providerStatus
            if let paused = s.guestPaused { result["guestPaused"] = String(paused) }
            result["linkVerified"] = String(s.linkVerified)
        }
        return result
    }
}

@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
public extension HightouchPush {
    @discardableResult
    static func identify(userId: String, jwt: String?) async -> HightouchPushIdentifyResult {
        await identifyAsync(userId, jwt: jwt) { analytics.identify(userId: userId) }
    }

    @discardableResult
    static func identify(userId: String, traits: [String: Any]?, jwt: String?) async -> HightouchPushIdentifyResult {
        await identifyAsync(userId, jwt: jwt) { analytics.identify(userId: userId, traits: traits) }
    }

    @discardableResult
    static func identify<T: Codable>(userId: String, traits: T?, jwt: String?) async -> HightouchPushIdentifyResult {
        await identifyAsync(userId, jwt: jwt) { analytics.identify(userId: userId, traits: traits) }
    }

    private static func identifyAsync(_ user: String, jwt: String?, emit: () -> Void) async -> HightouchPushIdentifyResult {
        guard mobile.mobile, mobile.engine != nil else { return .unavailable(mobile.failure) }
        return await withCheckedContinuation { continuation in
            performIdentify(userId: user, jwt: jwt, completion: { continuation.resume(returning: $0) }, emit: emit)
        }
    }
}
