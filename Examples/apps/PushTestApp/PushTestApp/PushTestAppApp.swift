import SwiftUI
import Hightouch
@_spi(HightouchInternal) import HightouchPush

@main
struct PushTestAppApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            LoginView()
                .environmentObject(appDelegate.session)
        }
    }
}

/// Receives silent-push custom data and logs it for the in-app "Push data" view.
/// TestSession retains this delegate because the SDK config holds it weakly.
final class SilentPushHandler: HightouchSilentPushDelegate {
    func receive(customData: [String: String]) async {
        SilentPushStore.shared.append(source: .silent, customData: customData)
    }
}

/// TestSession retains this delegate because the SDK config holds it weakly.
final class MessagesHandler: HightouchMessagesDelegate {
    func hightouchMessagesDidChange(_ change: HightouchMessagesChange) {
        print("[PushTestApp] Messages changed — inserted: \(change.insertedIds), updated: \(change.updatedIds), removed: \(change.removedIds)")
        print("[PushTestApp] Cached messages now: \(HightouchMessages.messageCount(matching: HightouchMessageQuery()))")
    }
}

@MainActor
final class TestSession: ObservableObject {
    private let silentPushHandler = SilentPushHandler()
    private let messagesHandler = MessagesHandler()
    private var login: Task<Void, Never>?
    private var analytics: Analytics?
    @Published var analyticsEnabled = true {
        didSet { analytics?.enabled = analyticsEnabled }
    }
    @Published private(set) var config: PushTestAppConfig?
    @Published private(set) var identifyResult = ""
    @Published private(set) var identifying = false
    @Published var apnsStatus = "Waiting for OS callback"
    // QA: allow explicit sign-in before the first registration, even if the SDK asks iOS early.
    private var holdAPNs = ProcessInfo.processInfo.environment["PUSH_TEST_MANUAL_APNS"] == "1"

    func initialize(_ settings: PushTestAppConfig) {
        guard settings.validationError == nil else { return }
        cancelLogin()
        var pushConfig: HightouchPushConfig
        switch settings.region {
        case .unsupported: return
        case .legacy: pushConfig = HightouchPushConfig(appId: settings.appId)
        case .mobile(let region):
            pushConfig = HightouchPushConfig(appId: settings.appId, mobileRegion: region)
            if !settings.mobileHost.isEmpty {
                guard let url = URL(string: "https://\(settings.mobileHost)/v1/mobile") else { return }
                pushConfig.mobileBaseURLOverride = url
            }
        }
        pushConfig.silentPushDelegate = silentPushHandler
        pushConfig.autoClearBadgeOnForeground = settings.autoClearBadge

        var messagesConfig = HightouchMessagesConfig()
        messagesConfig.delegate = messagesHandler
        messagesConfig.messagesHost = settings.messagesHost.isEmpty ? nil : settings.messagesHost
        pushConfig.messages = messagesConfig

        let analyticsConfig = Configuration(writeKey: settings.writeKey)
            .trackApplicationLifecycleEvents(true)
        if !settings.apiHost.isEmpty {
            analyticsConfig.apiHost(settings.apiHost)
        }
        let client = Analytics(configuration: analyticsConfig)
        if !analyticsEnabled { client.enabled = false }
        analytics = client
        HightouchPush.initialize(analytics: client, config: pushConfig)
        config = settings
        // Only resume a Mobile session. Never infer sign-in from legacy Analytics.
        if case .mobile = settings.region, let pkid = HightouchPush.userId, HightouchPush.isDataCollectionEnabled {
            identify(pkid, restoring: true)
        }

        apnsStatus = holdAPNs ? "Waiting for manual APNs request" : "Waiting for OS callback"
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .badge, .sound]
        ) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, !self.holdAPNs else { return }
                self.requestAPNs()
            }
        }
    }

    func requestAPNs() {
        holdAPNs = false
        apnsStatus = "Waiting for OS callback"
        UIApplication.shared.registerForRemoteNotifications()
    }

    func receivedAPNs(_ token: Data) {
        guard config != nil, !holdAPNs else { return }
        HightouchPush.register(token: token)
        apnsStatus = "Received OS callback"
    }

    func identify(_ userId: String, restoring: Bool = false) {
        guard let config else { return }
        cancelLogin()
        if config.region == .legacy {
            HightouchPush.identify(userId: userId)
            identifyResult = "Legacy identify (no server acknowledgement)"
            return
        }
        identifying = true
        login = Task {
            defer { if !Task.isCancelled { identifying = false } }
            do {
                let token = try await TestToken.fetch(userId: userId, config: config)
                guard !Task.isCancelled else { return }
                let pkid = token?.pkid ?? userId
                if restoring && (HightouchPush.userId?.utf8.elementsEqual(pkid.utf8) != true) {
                    identifyResult = "Re-identification skipped: profile changed."
                    return
                }
                let result = await HightouchPush.identify(userId: pkid, jwt: token?.jwt)
                guard !Task.isCancelled else { return }
                switch result {
                case .reusedLink:
                    identifyResult = "reusedLink: existing link retained. No new JWT verified."
                default:
                    identifyResult = String(describing: result)
                }
            } catch {
                guard !Task.isCancelled else { return }
                identifyResult = "Test token request failed. Check the JWT host, TLS and user ID."
            }
        }
    }

    func cancelLogin() {
        login?.cancel()
        login = nil
        identifying = false
        identifyResult = ""
    }
}

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let session = TestSession()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UserDefaults.standard.removeObject(forKey: "ht_apns_token_hex") // Old test app cache.
        session.initialize(PushTestAppConfig())
        return true
    }

    // MARK: - APNs Token

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        session.receivedAPNs(deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        session.apnsStatus = "Registration failed: \(error.localizedDescription)"
    }

    // MARK: - Background/Silent Push

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        HightouchAppIntegration.application(
            application, didReceiveRemoteNotification: userInfo, fetchCompletionHandler: completionHandler
        )
    }

    // MARK: - Foreground Notification Presentation

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    // MARK: - Notification Response (tap)

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Read the tapped push's custom data and log it alongside silent deliveries.
        if let customData = HightouchAppIntegration.customData(from: response), !customData.isEmpty {
            SilentPushStore.shared.append(source: .tap, customData: customData)
        }

        HightouchAppIntegration.userNotificationCenter(
            center, didReceive: response, withCompletionHandler: completionHandler
        )
    }
}
