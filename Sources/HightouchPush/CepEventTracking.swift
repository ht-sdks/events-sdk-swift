import Foundation
@_spi(HightouchInternal) import Hightouch

/// Shared CEP event constants and track helper.
enum CepEventTracking {

    static let pushTokenEvents = "CEP Push Token Events"
    static let engagementEvents = "CEP Engagement Events"

    /// The channel an event belongs to. Sent as `channel_type`; also selects `_ht_cep_source`.
    enum Channel: String {
        case push
        case inApp = "in_app"

        var source: String {
            switch self {
            case .push:  return "push_sdk"
            case .inApp: return "in_app_sdk"
            }
        }
    }

    /// Provider event type values (lowercase, single verb). The
    /// category-vs-subtype split happens at the track-event-name layer
    /// (CepEventTracking.pushTokenEvents), so the value here doesn't
    /// need to repeat "Push Token".
    static let tokenRegistered = "registered"
    static let tokenDisabled = "disabled"
    static let tokenDeleted = "deleted"
    /// Canonical event type value sent on the wire.
    static let pushOpened = "opened"
    static let pushDelivered = "delivered"

    // In-app events share `engagementEvents` with push; `channel_type` distinguishes them.
    static let messageDisplayed = "displayed"
    /// Deliberately not `opened`, which for push means the notification opened the app.
    static let messageClicked = "clicked"
    static let messageDismissed = "dismissed"

    /// Properties attached to every CEP event.
    static func baseProperties(channel: Channel = .push) -> [String: Any] {
        var properties: [String: Any] = [
            "channel_type": channel.rawValue,
            "_ht_cep_source": channel.source,
            "app_id": HightouchPush.appId,
        ]
        if let deviceId = HightouchPush.deviceId {
            properties["device_id"] = deviceId
        }
        return properties
    }

    /// Track a CEP event with base properties merged in.
    static func track(
        name: String,
        properties: [String: Any] = [:],
        messageContext: [String: Any] = [:],
        channel: Channel = .push
    ) {
        let merged = mergedProperties(properties: properties, messageContext: messageContext, channel: channel)
        HightouchPush.analytics.track(name: name, properties: merged)
    }

    /// Track a CEP event that bypasses `dataCollectionEnabled` (used only by `wipeData()`).
    static func trackBypassingDataCollection(
        name: String,
        properties: [String: Any] = [:],
        messageContext: [String: Any] = [:],
        channel: Channel = .push
    ) {
        let merged = mergedProperties(properties: properties, messageContext: messageContext, channel: channel)
        HightouchPush.analytics.trackBypassingDataCollection(name: name, properties: merged)
    }

    /// The only Mobile-mode lifecycle event. Use the retiring environment and
    /// original legacy ID, even if the facade has since been reconfigured.
    static func retireLegacy(analytics: Analytics, environment: MobileEnvironment, legacy: MobileRecord.Legacy) {
        var properties: [String: Any] = [
            "channel_type": Channel.push.rawValue, "_ht_cep_source": Channel.push.source,
            "app_id": legacy.appId ?? environment.appId, "device_id": legacy.deviceId, "platform": "ios",
            "provider_event_type": tokenDeleted
        ]
        properties["token"] = legacy.token
        analytics.trackBypassingDataCollection(name: pushTokenEvents, properties: properties)
        analytics.flush()
    }

    /// Precedence (highest wins): `baseProperties` > `properties` > `messageContext`.
    /// `messageContext` is the opaque bag delivered inside the push payload; it fills in
    /// keys that neither the system nor the caller set, and can never stomp on them.
    static func mergedProperties(
        properties: [String: Any],
        messageContext: [String: Any],
        channel: Channel = .push
    ) -> [String: Any] {
        var merged = messageContext
        for (key, value) in properties { merged[key] = value }
        for (key, value) in baseProperties(channel: channel) { merged[key] = value }
        return merged
    }
}
