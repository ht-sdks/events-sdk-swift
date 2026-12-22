import Foundation
import Hightouch

public extension HightouchMessages {

    /// Records a message impression. Call when the message is actually visible, not when it's fetched.
    /// `attributionId` defaults to the cached message's own value; pass one to override it.
    static func trackImpression(messageId: String, attributionId: String? = nil) {
        trackLifecycleEvent(
            providerEventType: CepEventTracking.messageDisplayed,
            messageId: messageId,
            attributionId: attributionId
        )
    }

    /// Records a click. The host performs whatever the tap does; `identifier` names what was
    /// tapped and defaults to `"default"`, as a push body tap does. `attributionId` defaults to the
    /// cached message's own value; pass one to override it.
    static func trackClick(messageId: String, identifier: String? = nil, attributionId: String? = nil) {
        trackLifecycleEvent(
            providerEventType: CepEventTracking.messageClicked,
            messageId: messageId,
            attributionId: attributionId,
            extraProperties: ["action": ["identifier": identifier ?? "default"]]
        )
    }

    /// Records that the user dismissed a message, then removes it from local storage. A later sync
    /// won't bring it back. `attributionId` defaults to the cached message's own value; pass one to
    /// override it.
    static func trackDismissed(messageId: String, attributionId: String? = nil) {
        trackLifecycleEvent(
            providerEventType: CepEventTracking.messageDismissed,
            messageId: messageId,
            attributionId: attributionId
        )
        #if canImport(CoreData) && (os(iOS) || os(macOS) || targetEnvironment(macCatalyst))
        removeDismissed(messageId: messageId)
        #endif
    }
}

extension HightouchMessages {
    /// Test seam.
    static func messageContextForTesting(messageId: String) -> [String: Any] {
        messageContext(forMessageId: messageId)
    }
}

// MARK: - Test seam

extension HightouchMessages {
    /// Test seam: overrides `canTrack`. Needed because `HightouchPush` has no reset, so once any test
    /// initializes it, `isInitialized` stays true for the rest of the process.
    static var isPushInitializedOverrideForTesting: Bool?
}

// MARK: - Analytics

private extension HightouchMessages {

    /// `HightouchPush.analytics` traps in DEBUG before `HightouchPush.initialize()`, and a message can
    /// be tapped before it runs.
    static var canTrack: Bool {
        isPushInitializedOverrideForTesting ?? HightouchPush.isInitialized
    }

    static func messageContext(forMessageId messageId: String) -> [String: Any] {
        messageContext(of: message(withId: messageId))
    }

    static func messageContext(of message: HightouchMessage?) -> [String: Any] {
        message?.raw["messageContext"]?.dictionaryValue ?? [:]
    }

    static func trackLifecycleEvent(
        providerEventType: String,
        messageId: String,
        attributionId explicitAttributionId: String?,
        extraProperties: [String: Any] = [:]
    ) {
        guard canTrack else { return }

        let cached = message(withId: messageId)
        var context = messageContext(of: cached)

        var properties = extraProperties
        properties["provider_event_type"] = providerEventType
        properties["message_id"] = messageId
        if let attributionId = nonEmpty(explicitAttributionId) ?? cached?.attributionId {
            properties["attribution_id"] = attributionId
            // The warehouse snake-cases echoed context keys, so a context `attributionId` would
            // collide with the `attribution_id` property.
            context["attributionId"] = nil
        }

        CepEventTracking.track(
            name: CepEventTracking.engagementEvents,
            properties: properties,
            messageContext: context,
            channel: .inApp
        )
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value = value, !value.isEmpty else { return nil }
        return value
    }
}
