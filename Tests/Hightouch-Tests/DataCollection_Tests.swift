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
    }
}

private final class RecordingHTTPClient: HTTPClient {
    var uploadedBatches: [[[String: Any]]] = []

    override func startBatchUpload(
        writeKey: String,
        batch: URL,
        completion: @escaping (_ result: Result<Bool, Error>) -> Void
    ) -> URLSessionDataTask? {
        if let data = try? Data(contentsOf: batch),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let events = json["batch"] as? [[String: Any]] {
            uploadedBatches.append(events)
        }
        completion(.success(true))
        return nil
    }
}
