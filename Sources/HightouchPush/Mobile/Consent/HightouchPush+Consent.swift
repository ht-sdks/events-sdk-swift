struct ConsentRequest {
    let operation: MobileOperation
    let pkid: String?
    let topicId: String
    let status: HightouchPushSubscriptionStatus?
    let version: HightouchPushConsentVersion?
    let jwt: String?
    var intentOnly = false
}

@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
public extension HightouchPush {
    /// Read a profile's preference. A full read requires a verified JWT.
    static func getSubscription(
        pkid: String, topicId: String, jwt: String? = nil
    ) async -> HightouchPushSubscriptionResult {
        await performConsent(ConsentRequest(operation: .profileRead, pkid: pkid, topicId: topicId,
                                            status: nil, version: nil, jwt: jwt))
    }

    /// Obtain a version without reading the preference, before offering a blind change.
    static func prepareSubscriptionUpdate(
        pkid: String, topicId: String, jwt: String? = nil
    ) async -> HightouchPushSubscriptionResult {
        await performConsent(ConsentRequest(operation: .profileRead, pkid: pkid, topicId: topicId,
                                            status: nil, version: nil, jwt: jwt, intentOnly: true))
    }

    /// Use the version displayed to the user, or the one prepared for a blind change.
    static func updateSubscription(
        pkid: String, topicId: String, status: HightouchPushSubscriptionStatus,
        version: HightouchPushConsentVersion?, jwt: String? = nil
    ) async -> HightouchPushSubscriptionResult {
        await performConsent(ConsentRequest(operation: .profileWrite, pkid: pkid, topicId: topicId,
                                            status: status, version: version, jwt: jwt))
    }

    /// Read the preference for this installation's current guest session.
    static func getGuestSubscription(topicId: String) async -> HightouchPushSubscriptionResult {
        await performConsent(ConsentRequest(operation: .guestRead, pkid: nil, topicId: topicId,
                                            status: nil, version: nil, jwt: nil))
    }

    /// Save a guest choice using the version from the guest preference displayed.
    static func updateGuestSubscription(
        topicId: String, status: HightouchPushSubscriptionStatus, version: HightouchPushConsentVersion?
    ) async -> HightouchPushSubscriptionResult {
        await performConsent(ConsentRequest(operation: .guestWrite, pkid: nil, topicId: topicId,
                                            status: status, version: version, jwt: nil))
    }

    private static func performConsent(_ request: ConsentRequest) async -> HightouchPushSubscriptionResult {
        await withCheckedContinuation { continuation in
            submitConsent(request) { continuation.resume(returning: $0) }
        }
    }
}
