import XCTest
#if os(Linux)
import FoundationNetworking
#endif
@testable @_spi(HightouchInternal) import Hightouch

final class DataCollection_Tests: XCTestCase {

    private var createdAnalytics: [Analytics] = []

    override func tearDown() {
        // The stored choice lives in UserDefaults, so it would leak into the next run.
        for analytics in createdAnalytics {
            analytics.storage.hardReset(doYouKnowHowToUseThis: true)
        }
        createdAnalytics = []
        super.tearDown()
    }

    /// A second call within one test stands in for an app restart: same write key, same storage.
    private func makeAnalytics(enabledByDefault: Bool = true) -> (Analytics, OutputReaderPlugin) {
        let configuration = Configuration(writeKey: "\(name)-data-collection")
            .trackApplicationLifecycleEvents(false)
            .dataCollectionEnabledByDefault(enabledByDefault)
        let analytics = Analytics(configuration: configuration)
        let output = OutputReaderPlugin()
        analytics.add(plugin: output)
        waitUntilStarted(analytics: analytics)
        createdAnalytics.append(analytics)
        return (analytics, output)
    }

    private func trackNames(_ output: OutputReaderPlugin) -> [String] {
        output.events.compactMap { ($0 as? TrackEvent)?.event }
    }

    func testCollectionIsOnByDefaultAndEventsAreProcessed() {
        let (analytics, output) = makeAnalytics()

        analytics.track(name: "collected")

        XCTAssertTrue(analytics.dataCollectionEnabled)
        XCTAssertEqual(trackNames(output), ["collected"])
    }

    func testDefaultOfOffDropsEveryEventTypeFromConstruction() {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)

        analytics.track(name: "dropped")
        analytics.identify(userId: "user-1")
        analytics.screen(title: "Home")

        XCTAssertFalse(analytics.dataCollectionEnabled)
        XCTAssertNil(output.lastEvent)
    }

    func testDecisionIsMadeWhenTheEventIsTracked() {
        let (analytics, output) = makeAnalytics()

        analytics.track(name: "before off")
        analytics.dataCollectionEnabled = false
        analytics.track(name: "while off")
        analytics.dataCollectionEnabled = true
        analytics.track(name: "after on")

        XCTAssertEqual(trackNames(output), ["before off", "after on"])
    }

    func testReplayedRawEventsAreDroppedWhileOff() {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)

        analytics.process(event: TrackEvent(event: "replayed", properties: nil))

        XCTAssertTrue(output.events.isEmpty)
    }

    func testUserIdentifiedWhileOffIsOnEventsAfterTurningOn() {
        let (analytics, output) = makeAnalytics()
        analytics.identify(userId: "user-1")

        analytics.dataCollectionEnabled = false
        analytics.identify(userId: "user-2")
        XCTAssertEqual(analytics.userId, "user-2")
        analytics.dataCollectionEnabled = true
        analytics.track(name: "after on")

        let tracked = output.events.compactMap { $0 as? TrackEvent }
        XCTAssertEqual(tracked.count, 1)
        XCTAssertEqual(tracked.first?.userId, "user-2")
    }

    func testStoredOffChoiceWinsOverDefaultOfOnAfterRestart() {
        let (first, _) = makeAnalytics()
        first.dataCollectionEnabled = false

        let (restarted, output) = makeAnalytics(enabledByDefault: true)
        restarted.track(name: "dropped")

        XCTAssertFalse(restarted.dataCollectionEnabled)
        XCTAssertTrue(output.events.isEmpty)
    }

    func testStoredOnChoiceWinsOverDefaultOfOffAfterRestart() {
        let (first, _) = makeAnalytics(enabledByDefault: false)
        first.dataCollectionEnabled = true

        let (restarted, output) = makeAnalytics(enabledByDefault: false)
        restarted.track(name: "collected")

        XCTAssertTrue(restarted.dataCollectionEnabled)
        XCTAssertEqual(trackNames(output), ["collected"])
    }

    func testKillSwitchStillDropsEventsWhileCollectionIsOn() {
        let (analytics, output) = makeAnalytics()

        analytics.enabled = false
        analytics.track(name: "dropped")

        XCTAssertTrue(output.events.isEmpty)
    }

    func testEventsTrackedBeforeTurningOffRemainQueuedForUpload() {
        let (analytics, _) = makeAnalytics()

        analytics.track(name: "before off")
        analytics.dataCollectionEnabled = false
        analytics.track(name: "while off")

        XCTAssertTrue(analytics.hasUnsentEvents)
    }

    func testUnflushedEventTrackedBeforeOptOutUploadsAfterRestart() throws {
        let writeKey = "\(name)-restart-upload"
        let first = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(first)
        waitUntilStarted(analytics: first)

        first.track(name: "before restart")
        first.dataCollectionEnabled = false

        let restarted = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(restarted)
        waitUntilStarted(analytics: restarted)
        XCTAssertFalse(restarted.dataCollectionEnabled)

        let destination = try XCTUnwrap(restarted.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: restarted)
        destination.httpClient = client

        restarted.flush()

        let uploadedEventNames = client.uploadedBatches
            .flatMap { $0 }
            .compactMap { $0["event"] as? String }
        XCTAssertEqual(uploadedEventNames, ["before restart"])
        XCTAssertFalse(restarted.hasUnsentEvents)

        restarted.flush()
        XCTAssertEqual(client.uploadedBatches.count, 1, "second flush must not re-upload or duplicate")
    }

    func testMixedFinishedTempAndUnfinishedBatchUploadAfterRestartWhileCollectionIsOff() throws {
        let writeKey = "\(name)-mixed-restart-\(UUID().uuidString)"
        let first = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(first)
        waitUntilStarted(analytics: first)

        let firstDest = try XCTUnwrap(first.find(pluginType: SegmentDestination.self))
        firstDest.httpClient = RecordingHTTPClient(analytics: first, failStatusCode: 500)

        first.track(name: "finished-batch-event")
        first.flush() // Finalizes 0-hightouch-events.temp; 500 leaves it on disk.

        first.track(name: "unfinished-batch-event") // Stays in unfinished 1-hightouch-events.
        first.dataCollectionEnabled = false

        let restarted = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(restarted)
        waitUntilStarted(analytics: restarted)
        XCTAssertFalse(restarted.dataCollectionEnabled)

        let restartedDest = try XCTUnwrap(restarted.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: restarted)
        restartedDest.httpClient = client

        restarted.flush()

        let uploadedEventNames = Set(
            client.uploadedBatches
                .flatMap { $0 }
                .compactMap { $0["event"] as? String }
        )
        XCTAssertEqual(uploadedEventNames, ["finished-batch-event", "unfinished-batch-event"])
        XCTAssertTrue(client.invalidJSONPayloads.isEmpty)
        XCTAssertFalse(restarted.hasUnsentEvents)

        let batchesAfterFirstFlush = client.uploadedBatches.count
        restarted.flush()
        XCTAssertEqual(client.uploadedBatches.count, batchesAfterFirstFlush)
    }

    func testEmptyOrHeaderOnlyUnfinishedFileCleanedUpThenSubsequentWriteProducesValidJSON() throws {
        for contents in ["", "{ \"batch\": ["] {
            let writeKey = "\(name)-crash-empty-\(UUID().uuidString)"
            let seed = Analytics(
                configuration: Configuration(writeKey: writeKey)
                    .trackApplicationLifecycleEvents(false)
                    .flushPolicies([])
            )
            createdAnalytics.append(seed)
            waitUntilStarted(analytics: seed)

            seed.track(name: "seed")
            let seedFiles: [URL] = try XCTUnwrap(seed.storage.read(.events))
            let directory = try XCTUnwrap(seedFiles.first).deletingLastPathComponent()
            seed.storage.hardReset(doYouKnowHowToUseThis: true)
            seed.dataCollectionEnabled = false

            let unfinished = directory.appendingPathComponent("0-hightouch-events")
            try Data(contents.utf8).write(to: unfinished)

            let restarted = Analytics(
                configuration: Configuration(writeKey: writeKey)
                    .trackApplicationLifecycleEvents(false)
                    .flushPolicies([])
            )
            createdAnalytics.append(restarted)
            waitUntilStarted(analytics: restarted)
            XCTAssertFalse(restarted.dataCollectionEnabled)

            let dest = try XCTUnwrap(restarted.find(pluginType: SegmentDestination.self))
            let client = RecordingHTTPClient(analytics: restarted)
            dest.httpClient = client

            restarted.flush()
            XCTAssertTrue(client.uploadedBatches.isEmpty, "empty/header-only file must not upload an empty batch")
            XCTAssertFalse(FileManager.default.fileExists(atPath: unfinished.path))

            restarted.dataCollectionEnabled = true
            restarted.track(name: "after-recovery")
            restarted.flush()

            XCTAssertTrue(client.invalidJSONPayloads.isEmpty)
            let uploadedEventNames = client.uploadedBatches
                .flatMap { $0 }
                .compactMap { $0["event"] as? String }
            XCTAssertEqual(uploadedEventNames, ["after-recovery"])
        }
    }

    func testEnabledKillSwitchSuppressesUploadWhileCollectionOffAndReEnablingUploadsPendingFiles() throws {
        let writeKey = "\(name)-kill-switch-upload-\(UUID().uuidString)"
        let first = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(first)
        waitUntilStarted(analytics: first)

        let firstDest = try XCTUnwrap(first.find(pluginType: SegmentDestination.self))
        firstDest.httpClient = RecordingHTTPClient(analytics: first, failStatusCode: 500)
        first.track(name: "pending-finished")
        first.flush()
        first.track(name: "pending-unfinished")
        first.dataCollectionEnabled = false

        let restarted = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(restarted)
        waitUntilStarted(analytics: restarted)
        XCTAssertFalse(restarted.dataCollectionEnabled)

        let restartedDest = try XCTUnwrap(restarted.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: restarted)
        restartedDest.httpClient = client

        restarted.enabled = false
        restarted.flush()
        XCTAssertTrue(client.uploadedBatches.isEmpty, "enabled == false must suppress uploads even for pending files")

        restarted.enabled = true
        restarted.flush()

        let uploadedEventNames = Set(
            client.uploadedBatches
                .flatMap { $0 }
                .compactMap { $0["event"] as? String }
        )
        XCTAssertEqual(uploadedEventNames, ["pending-finished", "pending-unfinished"])
        XCTAssertTrue(client.invalidJSONPayloads.isEmpty)
        XCTAssertFalse(restarted.hasUnsentEvents)
    }

    func testTogglingDataCollectionTrueFalseTrueAcrossRestartsPersistsChoiceAndProducesValidJSON() throws {
        let writeKey = "\(name)-toggle-restarts-\(UUID().uuidString)"

        // Launch 1: default true -> track -> opt out.
        let launch1 = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .dataCollectionEnabledByDefault(true)
                .flushPolicies([])
        )
        createdAnalytics.append(launch1)
        waitUntilStarted(analytics: launch1)
        launch1.track(name: "launch-1-event")
        launch1.dataCollectionEnabled = false

        // Launch 2: default true, but stored false wins; opt back in after verifying drops.
        let launch2 = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .dataCollectionEnabledByDefault(true)
                .flushPolicies([])
        )
        createdAnalytics.append(launch2)
        waitUntilStarted(analytics: launch2)
        XCTAssertFalse(launch2.dataCollectionEnabled)
        launch2.track(name: "dropped-on-launch-2")
        launch2.dataCollectionEnabled = true
        launch2.track(name: "launch-2-after-opt-in")

        // Launch 3: default false, but stored true wins; writes produce valid JSON.
        let launch3 = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .dataCollectionEnabledByDefault(false)
                .flushPolicies([])
        )
        createdAnalytics.append(launch3)
        waitUntilStarted(analytics: launch3)
        XCTAssertTrue(launch3.dataCollectionEnabled)

        let dest = try XCTUnwrap(launch3.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: launch3)
        dest.httpClient = client

        launch3.track(name: "launch-3-event")
        launch3.flush()

        XCTAssertTrue(client.invalidJSONPayloads.isEmpty)
        let uploadedEventNames = client.uploadedBatches
            .flatMap { $0 }
            .compactMap { $0["event"] as? String }
        XCTAssertEqual(uploadedEventNames, ["launch-1-event", "launch-2-after-opt-in", "launch-3-event"])
    }

    func testIdentifyWhileOptedOutBeforeAndAfterStartupUpdatesLocalStateWithoutEmitting() throws {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)
        let startupQueue = try XCTUnwrap(analytics.find(pluginType: StartupQueue.self))
        let system: System = try XCTUnwrap(analytics.store.currentState())

        // Before startup finishes while opted out.
        startupQueue.running = false
        analytics.identify(userId: "user-before-startup", traits: ["plan": "pro"])
        XCTAssertEqual(analytics.userId, "user-before-startup")
        XCTAssertEqual(analytics.traits()?["plan"] as? String, "pro")
        startupQueue.runningUpdate(state: system)
        XCTAssertTrue(output.events.isEmpty)

        // After startup while still opted out.
        analytics.identify(userId: "user-after-startup", traits: ["plan": "enterprise"])
        XCTAssertEqual(analytics.userId, "user-after-startup")
        XCTAssertEqual(analytics.traits()?["plan"] as? String, "enterprise")
        XCTAssertTrue(output.events.isEmpty)

        // Opt back in -> subsequent track carries updated userId.
        analytics.dataCollectionEnabled = true
        analytics.track(name: "post-opt-in")

        let tracks = output.events.compactMap { $0 as? TrackEvent }
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks.first?.userId, "user-after-startup")
    }

    func testEventHeldAtStartupIsDroppedWhenCollectionGoesOffBeforeStartupFinishes() throws {
        let (analytics, output) = makeAnalytics()
        let startupQueue = try XCTUnwrap(analytics.find(pluginType: StartupQueue.self))
        let system: System = try XCTUnwrap(analytics.store.currentState())

        startupQueue.running = false
        analytics.track(name: "held at startup")
        analytics.dataCollectionEnabled = false

        startupQueue.runningUpdate(state: system)

        XCTAssertTrue(output.events.isEmpty)
    }

    func testConcurrentTrackIdentifyResetDataCollectionToggleAndFlushProduceValidJSON() throws {
        let writeKey = "\(name)-stress-\(UUID().uuidString)"
        let analytics = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .flushPolicies([])
        )
        createdAnalytics.append(analytics)
        waitUntilStarted(analytics: analytics)

        let dest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        dest.httpClient = client

        let group = DispatchGroup()
        let queues = (0..<4).map { DispatchQueue(label: "stress.\($0)", attributes: .concurrent) }

        for worker in 0..<4 {
            group.enter()
            queues[worker].async {
                for i in 0..<40 {
                    switch (worker + i) % 5 {
                    case 0:
                        analytics.track(name: "stress-\(worker)-\(i)", properties: ["index": i])
                    case 1:
                        analytics.identify(userId: "user-\(worker)-\(i)")
                    case 2:
                        analytics.dataCollectionEnabled = (i % 2 == 0)
                    case 3:
                        analytics.flush()
                    default:
                        analytics.reset()
                    }
                }
                group.leave()
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
        analytics.flush()

        XCTAssertTrue(client.invalidJSONPayloads.isEmpty, "concurrent operations must never corrupt batch JSON: \(client.invalidJSONPayloads)")
        let persistedChoice: Bool? = analytics.storage.read(.dataCollectionEnabled)
        XCTAssertEqual(
            persistedChoice,
            analytics.dataCollectionEnabled,
            "in-memory and persisted dataCollectionEnabled must stay in sync under concurrent writes"
        )
    }

    func testPublicTrackWithDeletionPayloadIsDroppedWhileOff() {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)

        analytics.track(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )

        XCTAssertTrue(output.events.isEmpty)
    }

    func testPublicProcessDropsBypassMarkedEventWhileOff() {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)
        var event = TrackEvent(event: "bypass", properties: nil)
        event.bypassDataCollection = true

        analytics.process(event: event)

        XCTAssertTrue(output.events.isEmpty)
    }

    func testTrackBypassingDataCollectionIsDeliveredWhileOffAndNotEncodedOnWire() throws {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)

        analytics.track(name: "dropped")
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )

        let tracks = output.events.compactMap { $0 as? TrackEvent }
        XCTAssertEqual(tracks.count, 1)
        let delivered = try XCTUnwrap(tracks.first)
        XCTAssertEqual(delivered.event, "CEP Push Token Events")
        XCTAssertEqual(delivered.properties?.dictionaryValue?["provider_event_type"] as? String, "deleted")
        XCTAssertEqual(delivered.integrations?.dictionaryValue?["All"] as? Bool, false)
        XCTAssertEqual(delivered.integrations?.dictionaryValue?["Segment.io"] as? Bool, true)

        let encoded = try JSONEncoder().encode(delivered)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(jsonObject["bypassDataCollection"])
        XCTAssertNil(jsonObject["_bypassDataCollection"])
    }

    func testTrackBypassingDataCollectionWhileOffSkipsThirdPartyDestinations() throws {
        let (analytics, _) = makeAnalytics()
        let thirdParty = RecordingThirdPartyDestination()
        analytics.add(plugin: thirdParty)
        analytics.manuallyEnableDestination(plugin: thirdParty)

        let segmentDest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        segmentDest.httpClient = client

        analytics.track(name: "while on")
        XCTAssertEqual(thirdParty.receivedEventNames, ["while on"])

        analytics.dataCollectionEnabled = false
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )
        analytics.flush()

        XCTAssertEqual(thirdParty.receivedEventNames, ["while on"], "third-party destinations must not receive bypass events while off")
        let uploadedEventNames = client.uploadedBatches
            .flatMap { $0 }
            .compactMap { $0["event"] as? String }
        XCTAssertEqual(uploadedEventNames, ["while on", "CEP Push Token Events"])
    }

    func testTrackBypassingDataCollectionHeldAtStartupIsDeliveredAndFlushedWithCollectionOff() throws {
        let (analytics, output) = makeAnalytics(enabledByDefault: false)
        let startupQueue = try XCTUnwrap(analytics.find(pluginType: StartupQueue.self))
        let system: System = try XCTUnwrap(analytics.store.currentState())
        let thirdParty = RecordingThirdPartyDestination()
        analytics.add(plugin: thirdParty)
        analytics.manuallyEnableDestination(plugin: thirdParty)
        let segmentDest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        segmentDest.httpClient = client

        startupQueue.running = false
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )
        XCTAssertTrue(output.events.isEmpty)
        XCTAssertTrue(client.uploadedBatches.isEmpty)

        startupQueue.runningUpdate(state: system)

        XCTAssertEqual(trackNames(output), ["CEP Push Token Events"])
        XCTAssertTrue(thirdParty.receivedEventNames.isEmpty)
        let uploadedEventNames = client.uploadedBatches
            .flatMap { $0 }
            .compactMap { $0["event"] as? String }
        XCTAssertEqual(uploadedEventNames, ["CEP Push Token Events"])
    }

    func testUnflushedBypassEventUploadsAfterRestartWhileCollectionIsOff() throws {
        let writeKey = "\(name)-restart-bypass-\(UUID().uuidString)"
        let first = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .dataCollectionEnabledByDefault(false)
                .flushPolicies([])
        )
        createdAnalytics.append(first)
        waitUntilStarted(analytics: first)

        first.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )

        let restarted = Analytics(
            configuration: Configuration(writeKey: writeKey)
                .trackApplicationLifecycleEvents(false)
                .dataCollectionEnabledByDefault(false)
                .flushPolicies([])
        )
        createdAnalytics.append(restarted)
        waitUntilStarted(analytics: restarted)

        let destination = try XCTUnwrap(restarted.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: restarted)
        destination.httpClient = client

        restarted.flush()

        let uploadedEventNames = client.uploadedBatches
            .flatMap { $0 }
            .compactMap { $0["event"] as? String }
        XCTAssertEqual(uploadedEventNames, ["CEP Push Token Events"])
        XCTAssertFalse(restarted.hasUnsentEvents)

        restarted.flush()
        XCTAssertEqual(client.uploadedBatches.count, 1)
    }

    func testKillSwitchDropsBypassDataCollectionEvent() {
        let (analytics, output) = makeAnalytics()

        analytics.enabled = false
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )

        XCTAssertTrue(output.events.isEmpty)
    }

    func testTrackEventInitExistingPreservesBypassDataCollection() {
        var original = TrackEvent(event: "bypass", properties: nil)
        original.bypassDataCollection = true

        let copy = TrackEvent(existing: original)

        XCTAssertTrue(copy.bypassDataCollection)
    }

    func testTrackBypassingDataCollectionWhileOnStillRestrictsToSegmentDestination() throws {
        let (analytics, _) = makeAnalytics(enabledByDefault: true)
        let thirdParty = RecordingThirdPartyDestination()
        let plainDestPlugin = RecordingNonDestinationProtocolDestinationPlugin()
        analytics.add(plugin: thirdParty)
        analytics.add(plugin: plainDestPlugin)
        analytics.manuallyEnableDestination(plugin: thirdParty)

        let segmentDest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        segmentDest.httpClient = client

        analytics.track(name: "normal-while-on")
        XCTAssertEqual(thirdParty.receivedEventNames, ["normal-while-on"])
        XCTAssertEqual(plainDestPlugin.receivedEventNames, ["normal-while-on"])

        // Even while dataCollectionEnabled == true, bypass events must stay SegmentDestination-only.
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )
        analytics.flush()

        XCTAssertEqual(thirdParty.receivedEventNames, ["normal-while-on"])
        XCTAssertEqual(plainDestPlugin.receivedEventNames, ["normal-while-on"])

        let uploaded = client.uploadedBatches.flatMap { $0 }
        let deleted = try XCTUnwrap(uploaded.first { ($0["event"] as? String) == "CEP Push Token Events" })
        let integrations = try XCTUnwrap(deleted["integrations"] as? [String: Any])
        XCTAssertEqual(integrations["All"] as? Bool, false)
        XCTAssertEqual(integrations["Segment.io"] as? Bool, true)
        XCTAssertNil(deleted["bypassDataCollection"])
        XCTAssertNil(deleted["_bypassDataCollection"])
    }

    func testBypassEventQueuedAtStartupStillSkipsThirdPartyWhenOptedBackInBeforeStartup() throws {
        let (analytics, _) = makeAnalytics(enabledByDefault: true)
        let startupQueue = try XCTUnwrap(analytics.find(pluginType: StartupQueue.self))
        let system: System = try XCTUnwrap(analytics.store.currentState())
        let thirdParty = RecordingThirdPartyDestination()
        analytics.add(plugin: thirdParty)
        analytics.manuallyEnableDestination(plugin: thirdParty)

        let segmentDest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        segmentDest.httpClient = client

        startupQueue.running = false
        analytics.dataCollectionEnabled = false
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )
        // Re-opt-in before StartupQueue drains.
        analytics.dataCollectionEnabled = true

        startupQueue.runningUpdate(state: system)

        XCTAssertTrue(thirdParty.receivedEventNames.isEmpty, "replayed bypass event must never leak to third-party destinations even if opted back in before startup")
        let uploaded = client.uploadedBatches.flatMap { $0 }
        XCTAssertEqual(uploaded.compactMap { $0["event"] as? String }, ["CEP Push Token Events"])
        let integrations = try XCTUnwrap(uploaded.first?["integrations"] as? [String: Any])
        XCTAssertEqual(integrations["All"] as? Bool, false)
        XCTAssertEqual(integrations["Segment.io"] as? Bool, true)
    }

    func testBeforeAndEnrichmentPluginsCloningWithTrackEventExistingPreserveBypassAndOmitFromWire() throws {
        let (analytics, _) = makeAnalytics(enabledByDefault: false)
        let thirdParty = RecordingThirdPartyDestination()
        analytics.add(plugin: thirdParty)
        analytics.manuallyEnableDestination(plugin: thirdParty)
        analytics.add(plugin: CloningTrackPlugin(type: .before, tagKey: "cloned_before"))
        analytics.add(plugin: CloningTrackPlugin(type: .enrichment, tagKey: "cloned_enrichment"))

        let segmentDest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        segmentDest.httpClient = client

        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )
        analytics.flush()

        XCTAssertTrue(thirdParty.receivedEventNames.isEmpty)
        XCTAssertTrue(client.invalidJSONPayloads.isEmpty)
        let uploaded = client.uploadedBatches.flatMap { $0 }
        XCTAssertEqual(uploaded.count, 1)
        let payload = try XCTUnwrap(uploaded.first)
        XCTAssertEqual(payload["event"] as? String, "CEP Push Token Events")
        let props = try XCTUnwrap(payload["properties"] as? [String: Any])
        XCTAssertEqual(props["provider_event_type"] as? String, "deleted")
        XCTAssertEqual(props["cloned_before"] as? Bool, true)
        XCTAssertEqual(props["cloned_enrichment"] as? Bool, true)
        let integrations = try XCTUnwrap(payload["integrations"] as? [String: Any])
        XCTAssertEqual(integrations["All"] as? Bool, false)
        XCTAssertEqual(integrations["Segment.io"] as? Bool, true)
        XCTAssertNil(payload["bypassDataCollection"])
        XCTAssertNil(payload["_bypassDataCollection"])
    }

    func testMixedStartupQueueEventsWithOptOutDeliverOnlyBypassEvent() throws {
        let (analytics, output) = makeAnalytics(enabledByDefault: true)
        let startupQueue = try XCTUnwrap(analytics.find(pluginType: StartupQueue.self))
        let system: System = try XCTUnwrap(analytics.store.currentState())
        let thirdParty = RecordingThirdPartyDestination()
        analytics.add(plugin: thirdParty)
        analytics.manuallyEnableDestination(plugin: thirdParty)

        let segmentDest = try XCTUnwrap(analytics.find(pluginType: SegmentDestination.self))
        let client = RecordingHTTPClient(analytics: analytics)
        segmentDest.httpClient = client

        startupQueue.running = false
        analytics.track(name: "queued-track-1")
        analytics.identify(userId: "queued-user")
        analytics.dataCollectionEnabled = false
        analytics.trackBypassingDataCollection(
            name: "CEP Push Token Events",
            properties: ["provider_event_type": "deleted"]
        )
        analytics.track(name: "queued-track-2-dropped")

        startupQueue.runningUpdate(state: system)

        XCTAssertEqual(output.events.count, 1)
        XCTAssertEqual(trackNames(output), ["CEP Push Token Events"])
        XCTAssertTrue(thirdParty.receivedEventNames.isEmpty)
        let uploadedNames = client.uploadedBatches
            .flatMap { $0 }
            .compactMap { $0["event"] as? String }
        XCTAssertEqual(uploadedNames, ["CEP Push Token Events"])
    }
}

private final class CloningTrackPlugin: EventPlugin {
    let type: PluginType
    weak var analytics: Analytics?
    private let tagKey: String

    init(type: PluginType, tagKey: String) {
        self.type = type
        self.tagKey = tagKey
    }

    func track(event: TrackEvent) -> TrackEvent? {
        var copy = TrackEvent(existing: event)
        var props = copy.properties?.dictionaryValue ?? [:]
        props[tagKey] = true
        copy.properties = try? JSON(props)
        return copy
    }
}

private final class RecordingNonDestinationProtocolDestinationPlugin: EventPlugin {
    let type = PluginType.destination
    weak var analytics: Analytics?
    var receivedEventNames: [String] = []

    func track(event: TrackEvent) -> TrackEvent? {
        receivedEventNames.append(event.event)
        return event
    }
}

private final class RecordingThirdPartyDestination: DestinationPlugin {
    let type = PluginType.destination
    let key = "ThirdPartyDestination"
    let timeline = Timeline()
    weak var analytics: Analytics?
    var receivedEventNames: [String] = []

    func track(event: TrackEvent) -> TrackEvent? {
        // Deliberately ignores event.integrations["All"] == false to verify Timeline gating.
        receivedEventNames.append(event.event)
        return event
    }
}

private final class RecordingHTTPClient: HTTPClient {
    private let lock = NSLock()
    private let failStatusCode: Int?
    private var _uploadedBatches: [[[String: Any]]] = []
    private var _invalidJSONPayloads: [String] = []

    var uploadedBatches: [[[String: Any]]] {
        lock.lock(); defer { lock.unlock() }
        return _uploadedBatches
    }

    var invalidJSONPayloads: [String] {
        lock.lock(); defer { lock.unlock() }
        return _invalidJSONPayloads
    }

    init(analytics: Analytics, failStatusCode: Int? = nil) {
        self.failStatusCode = failStatusCode
        super.init(analytics: analytics)
    }

    override func startBatchUpload(
        writeKey: String,
        batch: URL,
        completion: @escaping (_ result: Result<Bool, Error>) -> Void
    ) -> URLSessionDataTask? {
        if let code = failStatusCode {
            completion(.failure(HTTPClientErrors.statusCode(code: code)))
            return nil
        }
        if let data = try? Data(contentsOf: batch) {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let events = json["batch"] as? [[String: Any]] {
                lock.lock()
                _uploadedBatches.append(events)
                lock.unlock()
            } else {
                let text = String(data: data, encoding: .utf8) ?? "<non-utf8 \(data.count) bytes>"
                lock.lock()
                _invalidJSONPayloads.append(text)
                lock.unlock()
            }
        }
        completion(.success(true))
        return nil
    }
}
