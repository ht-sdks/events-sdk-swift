import XCTest
@testable import HightouchPush

final class InstallationResolver_Tests: XCTestCase {
    private let environment = try! MobileEnvironment(appId: UUID().uuidString, region: .awsUsEast1)
    private let store = InMemoryInstallationStore()

    func testFirstLaunchThenNormalLaunch() throws {
        let resolver = InstallationResolver(store: store)
        let result = try resolver.resolve(environment: environment, deviceId: nil, generation: nil, retired: false)
        guard case let .created(credential, false) = result else { return XCTFail("Expected a first install") }
        XCTAssertEqual(try store.read(environment.key), credential)
        let restored = try InstallationResolver(store: store).resolve(environment: environment,
            deviceId: credential.deviceId, generation: credential.generation, retired: false)
        XCTAssertEqual(restored, .existing(credential))
        let other = try MobileEnvironment(appId: environment.appId, region: .awsUsEast2)
        let independent = try resolver.resolve(environment: other, deviceId: nil, generation: nil, retired: false)
        guard case let .created(otherCredential, false) = independent else { return XCTFail("Expected isolation") }
        XCTAssertNotEqual(otherCredential.deviceId, credential.deviceId)
        XCTAssertEqual(try store.read(environment.key), credential)
    }

    func testCrashBeforeRecordOrMismatchedMarkerRotatesWholeCredential() throws {
        let orphan = try InstallationCredential.mint()
        let markers: [(String?, String?)] = [
            (nil, nil),
            (UUID().uuidString, orphan.generation),
            (orphan.deviceId, UUID().uuidString)
        ]
        for (id, generation) in markers {
            let store = InMemoryInstallationStore()
            try store.add(orphan, for: environment.key)
            let result = try InstallationResolver(store: store).resolve(environment: environment,
                deviceId: id, generation: generation, retired: false)
            guard case let .created(fresh, true) = result else { return XCTFail("Expected reinstall") }
            XCTAssertNotEqual(fresh.deviceId, orphan.deviceId)
            XCTAssertNotEqual(fresh.generation, orphan.generation)
            XCTAssertTrue(fresh.secret != orphan.secret)
            XCTAssertEqual(try store.read(environment.key), fresh)
        }
    }

    func testMissingCredentialWithMarkerNeverReenrolls() throws {
        let resolver = InstallationResolver(store: store)
        for retired in [false, true] {
            let result = try resolver.resolve(environment: environment, deviceId: UUID().uuidString,
                generation: UUID().uuidString, retired: retired)
            XCTAssertEqual(result, retired ? .retired : .missing)
            XCTAssertNil(try store.read(environment.key))
        }
    }

    func testTombstoneCleansUpOnlyMatchingGenerationAndNeverMints() throws {
        let resolver = InstallationResolver(store: store)
        let item = try InstallationCredential.mint()
        try store.add(item, for: environment.key)
        XCTAssertEqual(try resolver.resolve(environment: environment, deviceId: item.deviceId,
            generation: UUID().uuidString, retired: true), .retired)
        XCTAssertEqual(try store.read(environment.key), item)
        XCTAssertEqual(try resolver.resolve(environment: environment, deviceId: UUID().uuidString,
            generation: item.generation, retired: true), .retired)
        XCTAssertEqual(try store.read(environment.key), item)
        for _ in 0..<2 {
            XCTAssertEqual(try resolver.resolve(environment: environment, deviceId: item.deviceId,
                generation: item.generation, retired: true), .retired)
            XCTAssertNil(try store.read(environment.key))
        }
        XCTAssertEqual(try resolver.resolve(environment: environment, deviceId: nil,
            generation: nil, retired: true), .retired)
        XCTAssertNil(try store.read(environment.key))
    }

    func testStoreErrorsStopResolutionAtTheFailingOperation() throws {
        let old = try InstallationCredential.mint()
        let cases: [(InstallationCredential?, Bool, [ScriptedStore.Operation])] = [
            (nil, false, [.read]),
            (old, false, [.read]),
            (old, true, [.read]),
            (nil, false, [.read, .add]),
            (old, false, [.read, .update]),
            (old, true, [.read, .delete]),
            (nil, false, [.read, .add, .verify]),
            (old, false, [.read, .update, .verify])
        ]
        for (item, retired, operations) in cases {
            for failure: InstallationStoreError in [.inaccessible, .duplicate, .corrupt, .notFound] {
                let store = ScriptedStore()
                store.item = item
                store.failure = (operations.last!, failure)
                let resolver = InstallationResolver(store: store)
                XCTAssertThrowsError(try resolver.resolve(environment: environment,
                    deviceId: retired ? old.deviceId : nil, generation: retired ? old.generation : nil,
                    retired: retired)) {
                    XCTAssertEqual($0 as? InstallationStoreError, failure)
                }
                XCTAssertEqual(store.operations, operations)
                if operations.last != .verify { XCTAssertEqual(store.item, item) }
            }
        }
    }

    func testSuccessfulWriteWithAbsentOrDifferentReadBackFailsClosed() throws {
        let old = try InstallationCredential.mint()
        for item in [nil, old] {
            let store = ScriptedStore()
            store.item = item
            store.ignoreWrites = true
            let resolver = InstallationResolver(store: store)
            XCTAssertThrowsError(try resolver.resolve(environment: environment,
                deviceId: nil, generation: nil, retired: false)) {
                XCTAssertEqual($0 as? InstallationStoreError, .verificationFailed)
            }
            XCTAssertEqual(store.operations, [.read, item == nil ? .add : .update, .verify])
        }
    }
}

private final class ScriptedStore: InstallationStoring {
    enum Operation { case read, add, update, delete, verify }
    var operations: [Operation] = []
    var failure: (Operation, InstallationStoreError)?
    var item: InstallationCredential?
    var ignoreWrites = false

    private func record(_ operation: Operation) throws {
        operations.append(operation)
        if let failure, failure.0 == operation { throw failure.1 }
    }

    func read(_ key: String) throws -> InstallationCredential? {
        try record(operations.isEmpty ? .read : .verify)
        return item
    }

    func add(_ credential: InstallationCredential, for key: String) throws {
        try record(.add)
        if !ignoreWrites { item = credential }
    }

    func update(_ credential: InstallationCredential, for key: String) throws {
        try record(.update)
        if !ignoreWrites { item = credential }
    }

    func delete(_ key: String) throws {
        try record(.delete)
        item = nil
    }
}
