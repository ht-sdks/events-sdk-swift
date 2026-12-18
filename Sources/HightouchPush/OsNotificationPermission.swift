import Foundation
#if os(iOS) || targetEnvironment(macCatalyst)
import UserNotifications
#endif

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

/// The completion may run on any queue.
protocol NotificationPermissionReading: Sendable {
    func read(completion: @escaping @Sendable (OsNotificationPermission?) -> Void)
}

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
    // Outside an app or extension, `current()` raises an Objective-C exception Swift can't catch.
    private static var isAppOrAppExtensionBundle: Bool {
        ["app", "appex"].contains(Bundle.main.bundleURL.pathExtension.lowercased())
    }
    #endif
}
