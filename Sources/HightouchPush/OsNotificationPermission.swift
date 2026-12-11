import Foundation
#if os(iOS) || targetEnvironment(macCatalyst)
import UserNotifications
#endif

/// The OS notification permission stamped on `registered` and `disabled` push token events. This
/// file is the only place that defines the wire values and maps the OS state to them.
enum OsNotificationPermission: String, CaseIterable, Sendable {
    case authorized
    case provisional
    case ephemeral
    case denied
    case notDetermined = "not_determined"

    static let property = "os_notification_permission"
}

#if os(iOS) || targetEnvironment(macCatalyst)
extension OsNotificationPermission {
    /// Maps Apple's status one to one. `nil` for a case this SDK build does not know, so the event
    /// omits the property rather than guessing.
    init?(_ status: UNAuthorizationStatus) {
        switch status {
        case .authorized: self = .authorized
        case .provisional: self = .provisional
        case .denied: self = .denied
        case .notDetermined: self = .notDetermined
        default:
            if #available(iOS 14.0, macCatalyst 14.0, *), status == .ephemeral {
                self = .ephemeral
            } else {
                return nil
            }
        }
    }
}
#endif

/// May complete on any queue; `HightouchPush` moves the result to the main queue.
protocol NotificationPermissionReading: Sendable {
    func read(completion: @escaping @Sendable (OsNotificationPermission?) -> Void)
}

/// Reads `UNNotificationSettings.authorizationStatus` and completes on the main queue. Completes
/// with `nil` at once on platforms without notification permission, and outside an app or app
/// extension bundle.
struct SystemNotificationPermissionReader: NotificationPermissionReading {
    func read(completion: @escaping @Sendable (OsNotificationPermission?) -> Void) {
        #if os(iOS) || targetEnvironment(macCatalyst)
        guard Self.isAppOrAppExtensionBundle else {
            completion(nil)
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let permission = OsNotificationPermission(settings.authorizationStatus)
            DispatchQueue.main.async { completion(permission) }
        }
        #else
        completion(nil)
        #endif
    }

    #if os(iOS) || targetEnvironment(macCatalyst)
    /// `UNUserNotificationCenter.current()` raises an Objective-C exception, which Swift cannot
    /// catch, when the main bundle is not an app or app extension, as in an SPM test runner.
    private static var isAppOrAppExtensionBundle: Bool {
        ["app", "appex"].contains(Bundle.main.bundleURL.pathExtension.lowercased())
    }
    #endif
}
