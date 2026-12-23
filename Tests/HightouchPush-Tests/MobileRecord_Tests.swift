import Foundation
import XCTest
@testable import HightouchPush

final class MobileRecord_Tests: XCTestCase {
    private let f = MobileStateFixture()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(mobileID())
    private var file: URL { directory.appendingPathComponent("mobile-index.json") }
    private var store: MobileRecordStore { MobileRecordStore(directory: { [directory] in directory }) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private enum Crash: Error { case interrupted }

    /// Run the same transition twice. Before rename a new reader must see the exact old bytes
    /// (or no file); after rename even a thrown error must leave the new state recoverable.
    private func commitAndReopen(_ record: MobileRecord) throws -> MobileRecord {
        let old = try FileManager.default.fileExists(atPath: file.path) ? Data(contentsOf: file) : nil
        for afterRename in [false, true] {
            var writer = store
            writer.boundary = { committed in
                if committed == afterRename { throw Crash.interrupted }
            }
            XCTAssertThrowsError(try writer.save(record)) { XCTAssertTrue($0 is Crash) }
            if !afterRename {
                if let old {
                    XCTAssertEqual(try Data(contentsOf: file), old)
                } else {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                }
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(files.contains { $0.hasPrefix(".mobile-") })
        }
        let recovered = try XCTUnwrap(store.load())
        XCTAssertEqual(recovered.deviceId, record.deviceId)
        XCTAssertEqual(recovered.session?.id, record.session?.id)
        XCTAssertEqual(recovered.snapshot, record.snapshot)
        XCTAssertEqual(recovered.inFlight?.key, record.inFlight?.key)
        return recovered
    }

    func testLegacyInstallationFailuresStayBlockedAcrossUpgradeAndReopen() throws {
        let marker = mobileID()
        let plan = f.scheduler()
        var record = f.pending
        record.inFlight = try plan.request(.link, record).1
        record.floors[.hold] = f.now.addingTimeInterval(30)
        for op in [MobileOperation.state, .logout, .wipe] {
            let old = op.rawValue + ":" + mobileHash(Data(marker.utf8))
            record.failures[op] = .init(input: old, conflicts: 2, blocked: "invalid_request")
        }
        let linkInput = plan.fingerprint(.link, record)
        record.failures[.link] = .init(input: linkInput, conflicts: 1)
        try store.save(record)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["generation"] = marker
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        for _ in 0..<2 {
            let loaded = try XCTUnwrap(store.load())
            XCTAssertEqual(loaded.deviceId, record.deviceId)
            XCTAssertEqual(loaded.inFlight?.key, record.inFlight?.key)
            XCTAssertEqual(loaded.floors, record.floors)
            XCTAssertEqual(loaded.failures[.link]?.input, linkInput)
            XCTAssertEqual(plan.next(loaded), .idle)
            for op in [MobileOperation.state, .logout, .wipe] {
                XCTAssertEqual(loaded.failures[op]?.input, plan.fingerprint(op, loaded))
                XCTAssertEqual(loaded.failures[op]?.conflicts, 2)
                XCTAssertEqual(loaded.failures[op]?.blocked, "invalid_request")
            }
            try store.save(loaded)
        }
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertNil(saved["generation"])
    }

    func testOneAtomicFileExcludesBackupsAndReopensAcrossWrites() throws {
        XCTAssertNil(try store.load())
        var state = try commitAndReopen(f.pending)
        state.inFlight = try f.scheduler().request(.link, state).1
        state.floors[.hold] = f.now.addingTimeInterval(30)
        let reopened = try commitAndReopen(state)
        XCTAssertEqual(reopened.floors, state.floors)
        XCTAssertEqual(f.scheduler().next(reopened), .probe)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.lastPathComponent])
        let bytes = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(bytes.contains("body"))
        XCTAssertFalse(bytes.contains("attempts"))
        for url in [file] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            #if !os(Linux)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            #endif
            #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
            #endif
        }
        try store.remove()
        try store.remove()
        XCTAssertNil(try store.load())
    }

    func testFailedProtectionNeverPublishesStagedBytes() throws {
        var denied = store
        denied.protect = { url in
            XCTAssertNotEqual(url, self.file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            throw CocoaError(.fileWriteNoPermission)
        }
        denied.boundary = { _ in XCTFail("Protection must succeed before commit") }
        XCTAssertThrowsError(try denied.save(f.first))
        XCTAssertNil(try store.load())
        try store.save(f.guest)
        let old = try Data(contentsOf: file)
        XCTAssertThrowsError(try denied.save(f.pending))
        XCTAssertEqual(try Data(contentsOf: file), old)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.lastPathComponent])
    }

    func testUnavailableBeforeUnlockIsNotTreatedAsAnEmptyStore() throws {
        try store.save(f.pending)
        var locked = true
        let reader = MobileRecordStore { [directory] in
            if locked { throw CocoaError(.fileReadNoPermission) }
            return directory
        }
        XCTAssertThrowsError(try reader.load())
        XCTAssertThrowsError(try reader.save(f.first))
        locked = false
        XCTAssertEqual(try reader.load()?.intent?.key, f.intent)
    }

    func testUnknownFieldsIgnoredAndOldSnapshotsNeverReplaceNewerOnes() throws {
        try store.save(f.pending)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["futureField"] = true
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        var recovered = try XCTUnwrap(store.load())
        recovered.accept(f.snapshot(seq: 1), receipt: nil, now: f.now)
        XCTAssertEqual(recovered.intent?.key, f.intent)
        recovered.accept(f.snapshot(seq: 3, device: mobileID()), receipt: nil, now: f.now)
        XCTAssertEqual(recovered.intent?.key, f.intent)
        recovered.accept(f.snapshot(seq: 3), receipt: nil, now: f.now)
        XCTAssertNil(recovered.intent)
        XCTAssertNil(recovered.guestVersion)
        recovered.setSession(nil)
        XCTAssertNotNil(recovered.guestVersion)
    }

    func testGuestAndReusedIdentityAreByteExact() {
        XCTAssertFalse(MobileSession(userId: "é").matches("e\u{301}"))
        var state = f.pending
        state.setSession(nil)
        XCTAssertTrue(state.unlinking)
        XCTAssertNil(state.guestVersion)
        XCTAssertNil(state.intent)
        state.beginWipe()
        XCTAssertTrue(state.wipe)
        XCTAssertNil(state.observed)
        XCTAssertNil(state.acknowledged)
    }
}
