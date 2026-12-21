import XCTest
@testable import HightouchPush
@testable import Hightouch

final class HightouchPush_Tests: XCTestCase {

    // MARK: - CepEventTracking.mergedProperties
    //
    // Precedence (highest wins): baseProperties > properties > messageContext.
    // baseProperties is whatever `CepEventTracking.baseProperties()` returns at
    // call time — these tests don't hard-code its keys, they read from it.

    func testMergeIncludesCallerProperties() {
        let merged = CepEventTracking.mergedProperties(
            properties: [
                "provider_event_type": CepEventTracking.pushOpened,
                "action": ["identifier": "default"],
            ],
            messageContext: [:]
        )

        XCTAssertEqual(merged["provider_event_type"] as? String, CepEventTracking.pushOpened)
        XCTAssertEqual((merged["action"] as? [String: String])?["identifier"], "default")
    }

    func testMergeLiftsMessageContextKeysToTopLevel() {
        let merged = CepEventTracking.mergedProperties(
            properties: [:],
            messageContext: [
                "messageId": "msg-1",
                "executionId": "exec-1",
                "sendId": "send-1",
                "parentModelPk": "pk-42",
                "hashedParentModelPk": "hashed-pk-42",
                "campaignId": "camp-1",
                "campaignRunId": "run-1",
            ]
        )

        // Each tracking field should be at the top level, not nested under
        // `_ht_message_context` (the legacy shape).
        XCTAssertNil(merged["_ht_message_context"])
        XCTAssertEqual(merged["messageId"] as? String, "msg-1")
        XCTAssertEqual(merged["executionId"] as? String, "exec-1")
        XCTAssertEqual(merged["sendId"] as? String, "send-1")
        XCTAssertEqual(merged["parentModelPk"] as? String, "pk-42")
        XCTAssertEqual(merged["hashedParentModelPk"] as? String, "hashed-pk-42")
        XCTAssertEqual(merged["campaignId"] as? String, "camp-1")
        XCTAssertEqual(merged["campaignRunId"] as? String, "run-1")
    }

    func testMergeAutoPicksUpNewMessageContextFields() {
        // If the push payload gains a new tracking field tomorrow, the SDK should
        // pick it up without code changes — the merge is generic over keys.
        let merged = CepEventTracking.mergedProperties(
            properties: [:],
            messageContext: ["futureField": "future-value"]
        )

        XCTAssertEqual(merged["futureField"] as? String, "future-value")
    }

    func testCallerPropertiesWinOverMessageContext() {
        // If messageContext happens to contain a key the caller also set, the
        // caller's value wins. Prevents a buggy/malicious payload from
        // impersonating fields like provider_event_type.
        let merged = CepEventTracking.mergedProperties(
            properties: [
                "provider_event_type": CepEventTracking.pushOpened,
                "action": ["identifier": "default"],
            ],
            messageContext: [
                "provider_event_type": "Fake Event",
                "action": ["identifier": "hijacked"],
                "messageId": "msg-1",
            ]
        )

        XCTAssertEqual(merged["provider_event_type"] as? String, CepEventTracking.pushOpened)
        XCTAssertEqual((merged["action"] as? [String: String])?["identifier"], "default")
        // Non-colliding keys still merge through.
        XCTAssertEqual(merged["messageId"] as? String, "msg-1")
    }

    func testBasePropertiesWinOverMessageContext() {
        // messageContext must not be able to stomp on system base properties.
        let baseKeys = CepEventTracking.baseProperties().keys
        var hijackContext: [String: Any] = ["messageId": "msg-1"]
        for key in baseKeys { hijackContext[key] = "hijacked-\(key)" }

        let merged = CepEventTracking.mergedProperties(
            properties: [:],
            messageContext: hijackContext
        )

        for (key, baseValue) in CepEventTracking.baseProperties() {
            XCTAssertEqual(
                String(describing: merged[key] ?? ""),
                String(describing: baseValue),
                "messageContext stomped on base property \(key)"
            )
        }
        XCTAssertEqual(merged["messageId"] as? String, "msg-1")
    }

    func testBasePropertiesWinOverCallerProperties() {
        // Symmetric to the above: even the caller can't override base.
        let baseKeys = CepEventTracking.baseProperties().keys
        var hijackProperties: [String: Any] = [:]
        for key in baseKeys { hijackProperties[key] = "hijacked-\(key)" }

        let merged = CepEventTracking.mergedProperties(
            properties: hijackProperties,
            messageContext: [:]
        )

        for (key, baseValue) in CepEventTracking.baseProperties() {
            XCTAssertEqual(
                String(describing: merged[key] ?? ""),
                String(describing: baseValue),
                "caller properties stomped on base property \(key)"
            )
        }
    }

    func testMergeWithEmptyMessageContextOnlyHasBaseAndCallerKeys() {
        let merged = CepEventTracking.mergedProperties(
            properties: ["provider_event_type": CepEventTracking.pushOpened],
            messageContext: [:]
        )

        XCTAssertNil(merged["messageId"])
        XCTAssertNil(merged["sendId"])
        XCTAssertNil(merged["_ht_message_context"])
    }

    // MARK: - CepEventTracking.baseProperties(channel:)

    func testBasePropertiesDefaultsToPushChannel() {
        let base = CepEventTracking.baseProperties()

        XCTAssertEqual(base["channel_type"] as? String, "push")
        XCTAssertEqual(base["_ht_cep_source"] as? String, "push_sdk")
    }

    func testBasePropertiesForInAppChannel() {
        let base = CepEventTracking.baseProperties(channel: .inApp)

        XCTAssertEqual(base["channel_type"] as? String, "in_app")
        XCTAssertEqual(base["_ht_cep_source"] as? String, "in_app_sdk")
    }

    func testBasePropertiesWinOverMessageContextForInAppChannel() {
        let baseKeys = CepEventTracking.baseProperties(channel: .inApp).keys
        var hijackContext: [String: Any] = ["messageId": "msg-1"]
        for key in baseKeys { hijackContext[key] = "hijacked-\(key)" }

        let merged = CepEventTracking.mergedProperties(
            properties: [:],
            messageContext: hijackContext,
            channel: .inApp
        )

        for (key, baseValue) in CepEventTracking.baseProperties(channel: .inApp) {
            XCTAssertEqual(
                String(describing: merged[key] ?? ""),
                String(describing: baseValue),
                "messageContext stomped on in_app base property \(key)"
            )
        }
        XCTAssertEqual(merged["messageId"] as? String, "msg-1")
    }

    func testNewProviderEventTypeConstants() {
        XCTAssertEqual(CepEventTracking.pushDelivered, "delivered")
        XCTAssertEqual(CepEventTracking.messageDisplayed, "displayed")
        XCTAssertEqual(CepEventTracking.messageClicked, "clicked")
        XCTAssertEqual(CepEventTracking.messageDismissed, "dismissed")
        XCTAssertEqual(CepEventTracking.messageConsumed, "consumed")
    }

    // MARK: - HightouchPush.isSchemeAllowed

    func testHttpsIsAlwaysAllowedRegardlessOfCaseAndList() {
        XCTAssertTrue(HightouchPush.isSchemeAllowed("https", allowedProtocols: []))
        XCTAssertTrue(HightouchPush.isSchemeAllowed("HTTPS", allowedProtocols: []))
    }

    func testAllowedProtocolMatchesIgnoringCase() {
        // The deep-link scheme arrives lowercased from URL.scheme; a developer who configured
        // it with different casing should still match.
        XCTAssertTrue(HightouchPush.isSchemeAllowed("myapp", allowedProtocols: ["MyApp"]))
        XCTAssertTrue(HightouchPush.isSchemeAllowed("MyApp", allowedProtocols: ["myapp"]))
    }

    func testAllowedProtocolMatchesIgnoringSurroundingWhitespace() {
        XCTAssertTrue(HightouchPush.isSchemeAllowed("myapp", allowedProtocols: ["  myapp  "]))
    }

    func testSchemeNotInListIsDisallowed() {
        XCTAssertFalse(HightouchPush.isSchemeAllowed("tel", allowedProtocols: ["myapp"]))
        XCTAssertFalse(HightouchPush.isSchemeAllowed("myapp", allowedProtocols: []))
    }

    func testNormalizeSchemeLowercasesAndTrims() {
        XCTAssertEqual(HightouchPush.normalizeScheme("  MyApp  "), "myapp")
    }

    // MARK: - HightouchPush.shouldUploadToken (register dedupe + heartbeat decision)

    private let interval: TimeInterval = 24 * 60 * 60

    func testShouldUploadWhenTokenChangedEvenWithinInterval() {
        XCTAssertTrue(HightouchPush.shouldUploadToken(
            tokenChanged: true,
            permissionChanged: false,
            lastUploadedAt: 1_000,
            now: 1_000,
            interval: interval
        ))
    }

    func testShouldNotUploadWhenTokenUnchangedWithinInterval() {
        let now = interval * 10
        XCTAssertFalse(HightouchPush.shouldUploadToken(
            tokenChanged: false,
            permissionChanged: false,
            lastUploadedAt: now - (interval - 1),
            now: now,
            interval: interval
        ))
    }

    func testShouldUploadWhenOnlyPermissionChangedWithinInterval() {
        let now = interval * 10
        XCTAssertTrue(HightouchPush.shouldUploadToken(
            tokenChanged: false,
            permissionChanged: true,
            lastUploadedAt: now - 1,
            now: now,
            interval: interval
        ))
    }

    func testShouldUploadWhenTokenUnchangedButIntervalElapsed() {
        let now = interval * 10
        XCTAssertTrue(HightouchPush.shouldUploadToken(
            tokenChanged: false,
            permissionChanged: false,
            lastUploadedAt: now - interval,
            now: now,
            interval: interval
        ))
    }

    func testShouldUploadWhenNeverUploadedBefore() {
        // lastUploadedAt == 0 (the UserDefaults default) always uploads because a real epoch `now`
        // dwarfs any interval.
        XCTAssertTrue(HightouchPush.shouldUploadToken(
            tokenChanged: false,
            permissionChanged: false,
            lastUploadedAt: 0,
            now: Date().timeIntervalSince1970,
            interval: interval
        ))
    }

    // MARK: - HightouchPush.clampTokenUploadInterval

    func testClampRaisesSubMinimumIntervalToMinimum() {
        XCTAssertEqual(
            HightouchPush.clampTokenUploadInterval(5 * 60),
            HightouchPushConfig.minTokenUploadInterval
        )
    }

    func testClampPreservesIntervalAtOrAboveMinimum() {
        let sevenDays: TimeInterval = 7 * 24 * 60 * 60
        XCTAssertEqual(HightouchPush.clampTokenUploadInterval(sevenDays), sevenDays)
    }

    func testDefaultIntervalIsAboveMinimum() {
        XCTAssertGreaterThanOrEqual(
            HightouchPushConfig.defaultTokenUploadInterval,
            HightouchPushConfig.minTokenUploadInterval
        )
    }

    // MARK: - HightouchPush.hexEncode

    func testHexEncode() {
        XCTAssertEqual(HightouchPush.hexEncode(Data([0xde, 0xad, 0xbe, 0xef])), "deadbeef")
        XCTAssertEqual(HightouchPush.hexEncode(Data([0x00, 0x0f])), "000f")
        XCTAssertEqual(HightouchPush.hexEncode(Data()), "")
    }

    // MARK: - Foreground heartbeat observer (iOS only)

    #if os(iOS) || targetEnvironment(macCatalyst)
    func testInitializeRegistersForegroundHeartbeatObserver() {
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "test-heartbeat-observer"),
            config: HightouchPushConfig(appId: "test-heartbeat-observer")
        )

        XCTAssertTrue(HightouchPush.isForegroundHeartbeatObserverRegistered)
    }

    func testForegroundHeartbeatObserverRegistrationIsIdempotent() {
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "test-heartbeat-idempotent-1"),
            config: HightouchPushConfig(appId: "test-heartbeat-idempotent")
        )
        HightouchPush.initialize(
            configuration: Configuration(writeKey: "test-heartbeat-idempotent-2"),
            config: HightouchPushConfig(appId: "test-heartbeat-idempotent")
        )

        XCTAssertTrue(HightouchPush.isForegroundHeartbeatObserverRegistered)
    }
    #endif
}
