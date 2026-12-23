import Foundation
import Hightouch
import HightouchPush

// Compile only: a host application sees neither SPI nor @testable declarations.
private struct Traits: Codable {
    let name: String
}

private func configure(appId: String, configuration: Configuration, analytics: Analytics) {
    let _: (String) -> HightouchPushConfig = HightouchPushConfig.init
    let _: (String) -> HightouchPushConfig = HightouchPushConfig.init(appId:)
    let _: [HightouchPushConfig] = [appId].map(HightouchPushConfig.init(appId:))
    let _: [HightouchPushConfig] = [appId].map(HightouchPushConfig.init)

    var config = HightouchPushConfig(appId: appId)
    config.urlDelegate = nil
    config.customActionDelegate = nil
    config.silentPushDelegate = nil
    config.autoClearBadgeOnForeground = true
    config.allowedProtocols = ["example"]
    config.tokenUploadInterval = HightouchPushConfig.defaultTokenUploadInterval
    config.messages = HightouchMessagesConfig()
    HightouchPush.initialize(configuration: configuration, config: config)
    HightouchPush.initialize(analytics: analytics, config: config)
}

private func lifecycle(userId: String, token: Data, traits: [String: Any]?) {
    HightouchPush.register(token: token)
    HightouchPush.refreshNotificationPermission()
    HightouchPush.refreshNotificationPermission(completion: {})
    HightouchPush.identify(userId: userId)
    HightouchPush.identify(userId: userId, traits: traits)
    HightouchPush.identify(userId: userId, traits: ["name": "Alice", "age": 42])
    HightouchPush.identify(userId: userId, traits: nil)
    HightouchPush.identify(userId: userId, traits: Traits(name: "Alice"))
    HightouchPush.identify(userId: userId, traits: nil as Traits?)
    let _: String? = HightouchPush.userId
    let _: String = HightouchPush.anonymousId
    HightouchPush.setDataCollectionEnabled(HightouchPush.isDataCollectionEnabled)
    HightouchPush.logout()
    HightouchPush.wipeData()
}

@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
private func identifyFromAsyncCode(userId: String) async {
    HightouchPush.identify(userId: userId)
}

// Exercise the opt-in API without changing any of the legacy call sites above.
@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
private func mobileSignIn(appId: String, analytics: Analytics, userId: String, jwt: String) async {
    let config = HightouchPushConfig(appId: appId, mobileRegion: .awsUsEast1)
    HightouchPush.initialize(analytics: analytics, config: config)
    let result = await HightouchPush.identify(userId: userId, jwt: jwt)
    if result == .reusedLink {
        let _: HightouchPushLinkState = HightouchPush.linkState
    }
}

@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
private func saveChoices(profileId: String, topicId: String, jwt: String, external: String) async {
    if case .loaded(let displayed) = await HightouchPush.getGuestSubscription(topicId: topicId) {
        _ = await HightouchPush.updateGuestSubscription(displayed.choice, status: .unsubscribed)
    }
    if case .prepared(let choice) = await HightouchPush.prepareSubscriptionUpdate(
        profileId: profileId, topicId: topicId, jwt: jwt
    ) {
        _ = await HightouchPush.updateSubscription(choice, status: .subscribed, jwt: jwt)
    }
    let imported = HightouchPushSubscriptionChoice(profileId: profileId, topicId: topicId, externalVersion: external)
    _ = await HightouchPush.updateSubscription(imported, status: .unsubscribed, jwt: jwt)
}
