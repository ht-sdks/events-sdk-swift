import Foundation
@_spi(HightouchInternal) import Hightouch

#if os(iOS) || targetEnvironment(macCatalyst)
import UIKit
#endif

public final class HightouchPush {
    private init() {}

    private static let apnsTokenKey = "com.hightouch.push.apnsToken"
    private static let lastTokenUploadAtKey = "com.hightouch.push.lastTokenUploadAt"
    private static let osNotificationPermissionKey = "com.hightouch.push.osNotificationPermission"
    private static let lastReportedOsNotificationPermissionKey = "com.hightouch.push.lastReportedOsNotificationPermission"

    static var notificationPermissionReader: NotificationPermissionReading = SystemNotificationPermissionReader()
    private static var permissionReadID = 0
    private static var lastAppliedPermissionReadID = 0
    private static var lastRegistrationReadID = 0

    // NOTE: Thread safety — these static vars are not synchronized. In practice, identify(),
    // logout(), and register() are called from single callsites (login button, logout button,
    // OS callback), so concurrent access is unlikely. If this becomes an issue, wrap state
    // mutations in a serial DispatchQueue. @Atomic alone is insufficient because identify()
    // does a compound read-check-write on _currentUserId.
    private static var _analytics: Analytics?
    private static var _config: HightouchPushConfig?
    static var urlDelegate: (any HightouchURLDelegate)? { _config?.urlDelegate }
    static var customActionDelegate: (any HightouchCustomActionDelegate)? { _config?.customActionDelegate }
    static var silentPushDelegate: (any HightouchSilentPushDelegate)? { _config?.silentPushDelegate }
    static var allowedProtocols: [String] { _config?.allowedProtocols ?? [] }
    static var appId: String { _config?.appId ?? "" }

    /// This install's device ID, or `nil` while the stored one cannot be read. Unlike the user and
    /// the token, `identify` and `logout` do not change it.
    static var deviceId: String? {
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return nil }
        let binding = mobile
        return binding.mobile ? binding.deviceId : deviceIdStore.getOrCreate()
    }
    static var deviceIdStore: DeviceIdStore = .shared
    static var tokenUploadInterval: TimeInterval {
        _config?.tokenUploadInterval ?? HightouchPushConfig.defaultTokenUploadInterval
    }
    // Locked, unlike the rest: the messages sync coordinator reads it (via `deviceTokenHex`) on a
    // background queue while `register(token:)` writes it on main.
    private static let apnsTokenLock = NSLock()
    private static var _apnsTokenStorage: Data?
    private static var _apnsToken: Data? {
        get {
            apnsTokenLock.lock()
            defer { apnsTokenLock.unlock() }
            return _apnsTokenStorage
        }
        set {
            apnsTokenLock.lock()
            defer { apnsTokenLock.unlock() }
            _apnsTokenStorage = newValue
        }
    }
    private static var _currentUserId: String?
    #if os(iOS) || targetEnvironment(macCatalyst)
    private static var foregroundHeartbeatObserverToken: NSObjectProtocol?
    #endif

    /// Set by `identify(...)` so the next `register` re-uploads even within the heartbeat interval
    /// (a login must re-associate the token). Cleared by that `register(token:)`.
    private static var _forceUploadNextRegister = false

    static var analytics: Analytics {
        if let a = _analytics {
            return a
        }
        assertionFailure("[HightouchPush] Call initialize() before using the SDK.")
        return Analytics(configuration: Configuration(writeKey: "uninitialized"))
    }

    /// Lets entry points bail out instead of hitting the `analytics` assertion before initialize().
    static var isInitialized: Bool { _analytics != nil }

    /// Canonical form of a URL scheme: lowercased (schemes are case-insensitive per RFC 3986)
    /// and stripped of surrounding whitespace.
    static func normalizeScheme(_ scheme: String) -> String {
        scheme.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Whether the SDK may open a URL with the given scheme. "https" is always allowed; any other
    /// scheme must appear in `allowedProtocols`. Self-contained (normalizes both sides) so the
    /// allow decision is unit-testable without the iOS notification flow.
    static func isSchemeAllowed(_ scheme: String, allowedProtocols: [String]) -> Bool {
        let normalized = normalizeScheme(scheme)
        if normalized == "https" { return true }
        return allowedProtocols.contains { normalizeScheme($0) == normalized }
    }

    /// Returns a copy of the push config with `allowedProtocols` canonicalized to lowercased,
    /// trimmed scheme names, and `tokenUploadInterval` clamped to its minimum. Applied when the
    /// config enters the SDK so every reader sees clean data.
    private static func normalizeConfig(_ config: HightouchPushConfig) -> HightouchPushConfig {
        var normalized = config
        normalized.allowedProtocols = config.allowedProtocols.map(normalizeScheme)
        normalized.tokenUploadInterval = clampTokenUploadInterval(config.tokenUploadInterval)
        return normalized
    }

    /// Clamps a configured interval up to `HightouchPushConfig.minTokenUploadInterval`.
    static func clampTokenUploadInterval(_ interval: TimeInterval) -> TimeInterval {
        return max(interval, HightouchPushConfig.minTokenUploadInterval)
    }

    /// Initialize with an analytics `Configuration`. HightouchPush builds and owns the
    /// underlying `Analytics` instance from it.
    ///
    /// Use this if you are not already using Hightouch Analytics. Because you supply the full
    /// `Configuration`, every analytics option is set exactly as in the base SDK — including
    /// the region endpoints required for non-default workspaces:
    ///
    ///     let configuration = Configuration(writeKey: "WRITE_KEY")
    ///         .apiHost("ap-south-1.hightouch-events.com/v1")
    ///     HightouchPush.initialize(
    ///         configuration: configuration,
    ///         config: HightouchPushConfig(appId: "APP_ID")
    ///     )
    public static func initialize(
        configuration: Configuration,
        config: HightouchPushConfig
    ) {
        initInternal(analytics: Analytics(configuration: configuration), config: config)
    }

    /// Initialize with an existing Analytics instance.
    ///
    /// Use this if you already use Hightouch Analytics and want push on top.
    /// All events go through the provided instance — no second pipeline is created.
    ///
    /// Analytics+Push customers should use HightouchPush.identify() instead of
    /// analytics.identify() directly — see identify() for why.
    public static func initialize(
        analytics: Analytics,
        config: HightouchPushConfig
    ) {
        initInternal(analytics: analytics, config: config)
    }

    private static func initInternal(analytics: Analytics, config: HightouchPushConfig) {
        _analytics = analytics
        _config = normalizeConfig(config)
        _apnsToken = UserDefaults.standard.data(forKey: apnsTokenKey)
        let binding = configureMobile(analytics: analytics, config: normalizeConfig(config))
        _currentUserId = binding.key == nil ? analytics.userId : nil
        // Arm the device-token plugin from the cache so events fired before the OS
        // re-delivers the token (e.g. a cold-start notification-tap open) still carry it.
        if let token = _apnsToken {
            analytics.setDeviceToken(hexEncode(token))
        }
        if binding.mobile && analytics.find(pluginType: DeviceToken.self) == nil {
            analytics.add(plugin: DeviceToken())
        }
        let plugin = analytics.find(pluginType: DeviceIdPlugin.self) ?? DeviceIdPlugin()
        let selected = binding.key != nil || binding.reason != nil
        plugin.bind(redactToken: { [weak engine = binding.engine] in selected || engine?.view.legacy == false }) {
            [deviceIdStore, weak engine = binding.engine, key = binding.key] in
            guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return nil }
            if selected || engine?.view.legacy == false {
                guard let key, let view = engine?.view, view.record?.environment.key == key else { return nil }
                return view.deviceId
            }
            return deviceIdStore.getOrCreate()
        }
        if plugin.analytics == nil { analytics.add(plugin: plugin) }
        configureBadgeFeatures(config: config)
        configureForegroundHeartbeat()
        // Late initialization misses the current session's didBecomeActive notification.
        refreshNotificationPermissionReportingUpload(reportChanges: applicationIsActive()) { _ in }
        if let messagesConfig = config.messages {
            HightouchMessages.initialize(analytics: analytics, config: messagesConfig)
        }
    }

    /// Hex-encode an APNs token (core's `Data.hexString` is module-internal).
    static func hexEncode(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    static var deviceTokenHex: String? { _apnsToken.map(hexEncode) }
}

extension HightouchPush {

    /// Call from application(_:didRegisterForRemoteNotificationsWithDeviceToken:).
    ///
    /// The developer wires this up once. The SDK calls
    /// UIApplication.shared.registerForRemoteNotifications() internally on identify(), so this
    /// callback fires automatically on every login — no manual call needed on login.
    ///
    /// What this does:
    /// 1. Stores the token and calls analytics.setDeviceToken(_:) on every call, so events stay
    ///    tagged via context.device.token.
    /// 2. Tracks a `registered` event when the token or notification permission changes, or the
    ///    heartbeat interval elapses. `identify(...)` forces registration on login.
    /// 3. After that login re-association, flushes it and syncs messages for the new user, whose
    ///    inbox the gateway can't serve until the token is linked.
    public static func register(token: Data) {
        let previousToken = _apnsToken
        _apnsToken = token
        UserDefaults.standard.set(token, forKey: apnsTokenKey)

        #if os(iOS) || targetEnvironment(macCatalyst)
        analytics.registeredForRemoteNotifications(deviceToken: token)
        #else
        analytics.setDeviceToken(hexEncode(token))
        #endif

        let forceUpload = !mobile.mobile && _forceUploadNextRegister
        _forceUploadNextRegister = false
        let uploaded = uploadTokenIfNeeded(token, tokenChanged: previousToken != token, forceUpload: forceUpload, fromOS: true)
        if uploaded && forceUpload {
            analytics.flush()
            HightouchMessages.identityDidChange()
        }
    }

    private static func uploadTokenIfNeeded(_ token: Data, tokenChanged: Bool, forceUpload: Bool = false, fromOS: Bool = false) -> Bool {
        let binding = mobile
        if binding.mobile {
            binding.engine?.observe(hexEncode(token), fromOS: fromOS)
            return false
        }
        let permission = cachedNotificationPermission
        let lastReportedPermission = UserDefaults.standard.string(forKey: lastReportedOsNotificationPermissionKey)
        let now = Date().timeIntervalSince1970
        let lastUploadedAt = UserDefaults.standard.double(forKey: lastTokenUploadAtKey)
        let shouldUpload = forceUpload || shouldUploadToken(
            tokenChanged: tokenChanged,
            permissionChanged: permission.map { $0.rawValue != lastReportedPermission } ?? false,
            lastUploadedAt: lastUploadedAt,
            now: now,
            interval: tokenUploadInterval
        )
        guard shouldUpload else { return false }
        // The event would be dropped, so don't record an upload. Turning collection on registers
        // the token again.
        guard analytics.enabled, analytics.dataCollectionEnabled else { return false }

        UserDefaults.standard.set(now, forKey: lastTokenUploadAtKey)
        var properties: [String: Any] = [
            "provider_event_type": CepEventTracking.tokenRegistered,
            "token": hexEncode(token),
            "platform": "ios",
        ]
        if let permission {
            properties[OsNotificationPermission.property] = permission.rawValue
        }
        CepEventTracking.track(name: CepEventTracking.pushTokenEvents, properties: properties)
        // Storing nil ensures the next known permission counts as a change.
        storeNotificationPermission(permission, forKey: lastReportedOsNotificationPermissionKey)

        return true
    }

    // A missing lastUploadedAt reads as zero, so the first registration is always due.
    static func shouldUploadToken(
        tokenChanged: Bool,
        permissionChanged: Bool,
        lastUploadedAt: TimeInterval,
        now: TimeInterval,
        interval: TimeInterval
    ) -> Bool {
        return tokenChanged || permissionChanged || (now - lastUploadedAt) >= interval
    }
}

extension HightouchPush {

    // The APNs callback and logout can't wait for an asynchronous permission read.
    static var cachedNotificationPermission: OsNotificationPermission? {
        UserDefaults.standard.string(forKey: osNotificationPermissionKey)
            .flatMap(OsNotificationPermission.init(rawValue:))
    }

    private static func storeNotificationPermission(_ permission: OsNotificationPermission?, forKey key: String) {
        if let permission {
            UserDefaults.standard.set(permission.rawValue, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static var applicationIsActive: () -> Bool = {
        #if os(iOS) || targetEnvironment(macCatalyst)
        Thread.isMainThread && UIApplication.shared.applicationState == .active
        #else
        false
        #endif
    }

    private static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async { work() }
        }
    }

    /// Call after `requestAuthorization` to report a change without waiting for the next
    /// app activation or silent push.
    ///
    /// Safe to call from any thread. Before `initialize()`, only the completion runs.
    /// Without an APNs token, the SDK caches the permission for the first registration.
    /// `completion` runs on the main queue and doesn't wait for network delivery.
    public static func refreshNotificationPermission(completion: (() -> Void)? = nil) {
        refreshNotificationPermissionReportingUpload { _ in completion?() }
    }

    static func refreshNotificationPermissionReportingUpload(
        reportChanges: Bool = true,
        timeout: TimeInterval? = nil,
        isInitialized: @escaping @autoclosure () -> Bool = HightouchPush.isInitialized,
        completion: @escaping (_ uploaded: Bool) -> Void
    ) {
        onMain {
            guard isInitialized() else {
                completion(false)
                return
            }
            permissionReadID += 1
            let readID = permissionReadID
            let registrationAtStart = lastRegistrationReadID
            // A background wake must also flush a registration queued by an overlapping refresh.
            var pending: (() -> Void)? = { completion(lastRegistrationReadID != registrationAtStart) }
            let takeCompletion = {
                defer { pending = nil }
                return pending
            }
            if let timeout {
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                    takeCompletion()?()
                }
            }
            notificationPermissionReader.read { permission in
                onMain {
                    guard let finish = takeCompletion() else { return }
                    if readID > lastAppliedPermissionReadID {
                        lastAppliedPermissionReadID = readID
                        storeNotificationPermission(permission, forKey: osNotificationPermissionKey)
                        if reportChanges, let token = _apnsToken, uploadTokenIfNeeded(token, tokenChanged: false) {
                            lastRegistrationReadID = readID
                        }
                    }
                    finish()
                }
            }
        }
    }

    // Leave room for the command handler's 20-second deadline within iOS's background budget.
    static func refreshNotificationPermissionOnPushWake(
        flushUpload: Bool,
        timeout: TimeInterval = 1,
        then next: @escaping () -> Void
    ) {
        refreshNotificationPermissionReportingUpload(timeout: timeout) { uploaded in
            let finish = {
                // SegmentDestination skips overlapping flushes, so command pushes flush both events together.
                if uploaded, flushUpload, !applicationIsActive() {
                    analytics.flush()
                }
                next()
            }
            // Analytics enqueues startup replay on main before initialization returns.
            if uploaded, analytics.find(pluginType: StartupQueue.self)?.running == false {
                DispatchQueue.main.async(execute: finish)
            } else {
                finish()
            }
        }
    }

    static func resetForcedUploadForTesting() {
        _forceUploadNextRegister = false
    }
}

extension HightouchPush {

    /// Identify the current user.
    ///
    /// This is NOT the same as calling analytics.identify() directly. Beyond identifying the
    /// user, it handles two push-specific responsibilities:
    ///
    /// 1. TOKEN RE-REGISTRATION — calls UIApplication.shared.registerForRemoteNotifications()
    ///    internally. This causes iOS to re-fire didRegisterForRemoteNotificationsWithDeviceToken,
    ///    which the developer has already wired to HightouchPush.register(token:). The result is
    ///    a fresh track("CEP Push Token Events") event with provider_event_type "registered"
    ///    carrying the new userId — without the
    ///    developer needing to do anything extra on login.
    ///
    /// 2. USER-SWITCH — if a DIFFERENT user was previously identified, calls logout() first
    ///    to cleanly disassociate the old user's token before identifying the new one.
    ///    This means analytics.reset() IS called on user-switch, generating a new anonymousId.
    ///    The anonymousId instability across user-switches is a known open question.
    ///
    ///   No previous user  →  registerForRemoteNotifications()
    ///                        analytics.identify(newUserId)
    ///
    ///   Same user again   →  registerForRemoteNotifications()
    ///                        analytics.identify(userId)
    ///
    ///   Different user    →  logout()                            (disassociate + reset)
    ///                        registerForRemoteNotifications()
    ///                        analytics.identify(newUserId)
    ///
    /// Analytics+Push customers must use HightouchPush.identify() instead of
    /// analytics.identify() directly, so that neither of the above steps is skipped.
    public static func identify(userId: String) {
        performIdentify(userId: userId) {
            analytics.identify(userId: userId)
        }
    }

    /// Identify the current user and record traits. Mirrors `Analytics.identify(userId:traits:)`.
    public static func identify(userId: String, traits: [String: Any]? = nil) {
        performIdentify(userId: userId) {
            analytics.identify(userId: userId, traits: traits)
        }
    }

    /// Identify the current user and record typed (Codable) traits.
    /// Mirrors `Analytics.identify(userId:traits:)`.
    public static func identify<T: Codable>(userId: String, traits: T?) {
        performIdentify(userId: userId) {
            analytics.identify(userId: userId, traits: traits)
        }
    }

    /// Shared push-specific identify behavior — user-switch logout and APNs token
    /// re-registration — followed by the supplied analytics identify call.
    static func performIdentify(userId: String, jwt: String? = nil, completion: MobileSyncEngine.Completion? = nil,
                                emit: () -> Void) {
        let binding = mobile
        if binding.mobile || completion != nil {
            guard let engine = binding.engine, binding.mobile else {
                completion?(.unavailable(binding.failure))
                return
            }
            guard validMobileUser(userId) else { completion?(.unavailable(.invalidUserId)); return }
            if let jwt, !JWTCache.valid(jwt) { completion?(.authenticationFailed(.invalid)); return }
            if binding.record?.desired?.matches(userId) == false { analytics.reset() }
            emit()
            engine.identify(userId, jwt: jwt, completion: completion)
            DispatchQueue.main.async { requestMobileToken() }
            return
        }
        if let current = _currentUserId, current != userId {
            logout()
        }

        _currentUserId = userId

        #if os(iOS) || targetEnvironment(macCatalyst)
        // The OS re-fires didRegister (→ register) with the same token; force that upload past the
        // heartbeat dedup so the token is re-associated with the new user. That `register` also
        // starts the messages sync, which needs the association.
        _forceUploadNextRegister = true
        DispatchQueue.main.async {
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif

        emit()

        #if !(os(iOS) || targetEnvironment(macCatalyst))
        HightouchMessages.identityDidChange()
        #endif
    }

    /// The userId of the currently identified user. Nil if no user is identified.
    public static var userId: String? {
        let binding = mobile
        return binding.mobile ? binding.record?.desired?.userId : _currentUserId
    }

    /// The stable anonymous ID for this device. Generated on first launch, persists across sessions.
    ///
    /// NOTE: analytics.reset() (called by logout()) generates a new anonymousId, breaking stable
    /// device identity across logouts. This is a known open question — see the design doc.
    public static var anonymousId: String {
        return analytics.anonymousId
    }
}

extension HightouchPush {

    /// Log out the current user.
    ///
    /// 1. Fires track("CEP Push Token Events") with provider_event_type "disabled" so the
    ///    token is disassociated from the current user.
    /// 2. Calls analytics.reset(), which clears userId and generates a new anonymousId.
    ///
    /// Called both explicitly by the developer and internally by identify() on user-switch.
    public static func logout() {
        let binding = mobile
        if binding.mobile {
            let signedIn = binding.record?.desired != nil
            binding.engine?.logout()
            if signedIn { resetLocalUser() }
            return
        }
        guard _currentUserId != nil else { return }

        if let token = _apnsToken {
            var properties: [String: Any] = [
                "provider_event_type": CepEventTracking.tokenDisabled,
                "token": hexEncode(token),
                "userId": _currentUserId as Any,
            ]
            if let permission = cachedNotificationPermission {
                properties[OsNotificationPermission.property] = permission.rawValue
            }
            CepEventTracking.track(name: CepEventTracking.pushTokenEvents, properties: properties)
        }

        resetLocalUser()
    }

    private static func resetLocalUser() {
        // No messages sync: the new anonymous id's inbox is always empty.
        _currentUserId = nil
        analytics.reset()
    }
}

extension HightouchPush {

    /// Whether the SDK collects data. See `setDataCollectionEnabled(_:)`.
    public static var isDataCollectionEnabled: Bool {
        guard isInitialized else {
            assertionFailure("[HightouchPush] Call initialize() before using the SDK.")
            return false
        }
        return analytics.dataCollectionEnabled
    }

    /// Turn data collection on or off, typically from a consent prompt. The choice is stored on
    /// the device and wins over `Configuration.dataCollectionEnabledByDefault(_:)` on every later
    /// launch. Calling it again with the same value does nothing, so it is safe to call on every
    /// launch with the current consent answer.
    ///
    /// While off, Mobile API logout, cancellation, wipe and unsubscribe remain available.
    /// Ordinary events are suppressed and embedded messages are not fetched. Events tracked
    /// before the switch still upload. `identify`, `logout` and the APNs token are still recorded
    /// locally, and the user and anonymous id are kept.
    ///
    /// Turning it on registers the APNs token again, for the current user if one is identified.
    ///
    /// Turning it off does not remove the push registration Hightouch already holds for this device;
    /// call `wipeData()` to ask Hightouch to delete it.
    public static func setDataCollectionEnabled(_ enabled: Bool) {
        guard isInitialized else {
            assertionFailure("[HightouchPush] Call initialize() before using the SDK.")
            return
        }
        let wasEnabled = analytics.dataCollectionEnabled
        analytics.dataCollectionEnabled = enabled
        let binding = mobile
        if binding.mobile {
            binding.engine?.trigger()
            return
        }
        guard enabled, !wasEnabled else { return }
        // Registrations, identifies and logouts made while off were dropped, so send the current
        // state rather than waiting for the heartbeat. The forced register also flushes and syncs
        // messages.
        guard let token = _apnsToken else { return }
        _forceUploadNextRegister = true
        register(token: token)
    }
}

extension HightouchPush {

    /// Stop collecting data, ask Hightouch to delete this device's record, and log the user out.
    /// Use it when the user asks for their data to be removed. To only pause collection and keep
    /// the user, call `setDataCollectionEnabled(false)` instead.
    ///
    /// 1. Turns data collection off and stores that choice, as `setDataCollectionEnabled(false)` does.
    /// 2. Sends track("CEP Push Token Events") with provider_event_type "deleted" for the current
    ///    user, so Hightouch deletes its record of this device.
    /// 3. Logs out locally like `logout()`, without sending a "disabled" event: clears the user id
    ///    and generates a new anonymousId.
    ///
    /// To resume, call `setDataCollectionEnabled(true)` and then `identify`.
    ///
    /// It does not delete events already delivered to your warehouse or the messages cached on
    /// this device. A new Mobile installation gets a new ID; legacy mode keeps its ID.
    public static func wipeData() {
        guard isInitialized else {
            assertionFailure("[HightouchPush] Call initialize() before using the SDK.")
            return
        }
        analytics.dataCollectionEnabled = false
        let binding = mobile
        if binding.mobile { binding.engine?.logout(wipe: true) }
        else { sendDeletion() }
        resetLocalUser()
        UserDefaults.standard.removeObject(forKey: lastTokenUploadAtKey)
        UserDefaults.standard.removeObject(forKey: lastReportedOsNotificationPermissionKey)
    }

    private static func sendDeletion() {
        guard analytics.enabled else { return }

        let deviceId = HightouchPush.deviceId
        let token = _apnsToken
        guard deviceId != nil || token != nil else { return }

        var properties: [String: Any] = [
            "provider_event_type": CepEventTracking.tokenDeleted,
            "platform": "ios",
        ]
        if let token {
            properties["token"] = hexEncode(token)
        }
        if let userId = _currentUserId {
            properties["userId"] = userId
        }
        CepEventTracking.trackBypassingDataCollection(name: CepEventTracking.pushTokenEvents, properties: properties)
        analytics.flush()
    }
}

extension HightouchPush {

    #if os(iOS) || targetEnvironment(macCatalyst)
    /// Whether the app-foreground token-upload heartbeat observer is registered.
    static var isForegroundHeartbeatObserverRegistered: Bool {
        foregroundHeartbeatObserverToken != nil
    }

    // iOS also posts didBecomeActive when the system permission alert closes.
    static func configureForegroundHeartbeat() {
        guard foregroundHeartbeatObserverToken == nil else { return }
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in
            if mobile.mobile { mobile.engine?.trigger() }
        }
        foregroundHeartbeatObserverToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            HightouchPush.handleForegroundHeartbeat()
        }
    }

    static func handleForegroundHeartbeat() {
        if mobile.mobile { mobile.engine?.trigger() }
        refreshNotificationPermission()
    }
    #else
    static func configureForegroundHeartbeat() {}
    #endif
}
