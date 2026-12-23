import XCTest
@testable import HightouchPush
#if canImport(Security)
import Security
#endif

final class InstallationStore_Tests: XCTestCase {
    private let key = "17cce0930c417de07be7fb67881c1459"

    func testFreshCredentialRoundTripAndRedaction() throws {
        let first = try InstallationCredential.mint()
        let second = try InstallationCredential.mint()
        XCTAssertNotEqual(first.deviceId, second.deviceId)
        XCTAssertTrue(first.secret != second.secret)
        let id = try XCTUnwrap(UUID(uuidString: first.deviceId))
        XCTAssertEqual(id.uuidString.lowercased(), first.deviceId)
        XCTAssertEqual(id.uuid.6 >> 4, 4)
        XCTAssertEqual(id.uuid.8 >> 6, 2)
        XCTAssertEqual(first.secret.utf8.count, 43)
        XCTAssertFalse(first.secret.contains(where: { "+/=".contains($0) }))
        let base64 = first.secret.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        XCTAssertEqual(Data(base64Encoded: base64)?.count, 32)
        XCTAssertEqual(first.v, 1)
        XCTAssertEqual(try InstallationCredential.decodeStored(JSONEncoder().encode(first)), first)
        XCTAssertFalse(String(describing: first).contains(first.secret))
        XCTAssertFalse(String(reflecting: InstallationResolution.existing(first)).contains(first.secret))
    }

    func testPreviousCredentialDecodesWithoutReissuingOrWritingTheExtraMarker() throws {
        let credential = try InstallationCredential.mint()
        let data = try JSONEncoder().encode(credential)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["generation"])
        fields["generation"] = UUID().uuidString.lowercased()
        XCTAssertEqual(try InstallationCredential.decodeStored(JSONSerialization.data(withJSONObject: fields)), credential)
    }

    func testCorruptOrNoncanonicalCredentialsAreNeverTreatedAsMissing() throws {
        let valid = try JSONEncoder().encode(InstallationCredential.mint())
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        let invalidValues: [(String, Any)] = [
            ("v", 2), ("deviceId", "bad"),
            ("deviceId", "123E4567-E89B-42D3-A456-426614174000"),
            ("deviceId", "123e4567-e89b-12d3-a456-426614174000"),
            ("deviceId", "123e4567-e89b-42d3-0456-426614174000"),
            ("secret", String(repeating: "A", count: 42)),
            ("secret", String(repeating: "A", count: 43) + "="),
            ("secret", String(repeating: "A", count: 42) + "B"), // non-zero padding bits
            ("secret", String(repeating: "/", count: 42) + "8"),
            ("createdAt", "bad")
        ]
        var invalidData = [Data(), Data("invalid json".utf8)]
        for (name, value) in invalidValues {
            var modified = fields
            modified[name] = value
            invalidData.append(try JSONSerialization.data(withJSONObject: modified))
            modified[name] = nil
            invalidData.append(try JSONSerialization.data(withJSONObject: modified))
        }
        for data in invalidData {
            XCTAssertThrowsError(try InstallationCredential.decodeStored(data)) {
                XCTAssertEqual($0 as? InstallationStoreError, .corrupt)
            }
        }
    }

    private func checkStore(_ store: InstallationStoring) throws {
        let original = try InstallationCredential.mint()
        let replacement = try InstallationCredential.mint()
        let otherKey = String(repeating: "b", count: 32)
        XCTAssertNil(try store.read(key))
        XCTAssertThrowsError(try store.update(original, for: key)) {
            XCTAssertEqual($0 as? InstallationStoreError, .notFound)
        }
        try store.add(original, for: key)
        try store.add(original, for: otherKey)
        XCTAssertThrowsError(try store.add(replacement, for: key)) {
            XCTAssertEqual($0 as? InstallationStoreError, .duplicate)
        }
        XCTAssertEqual(try store.read(key), original)
        try store.update(replacement, for: key)
        XCTAssertEqual(try store.read(key), replacement)
        try store.delete(key)
        XCTAssertNil(try store.read(key))
        XCTAssertThrowsError(try store.delete(key)) {
            XCTAssertEqual($0 as? InstallationStoreError, .notFound)
        }
        XCTAssertEqual(try store.read(otherKey), original)
    }

    func testInMemoryStore() throws {
        try checkStore(InMemoryInstallationStore())
    }

    #if canImport(Security)
    func testKeychainItemAndStatusMappingWithoutEntitlements() throws {
        let query = KeychainInstallationStore.query(key)
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "com.hightouch.push.installation")
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, key)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertNil(query[kSecAttrAccessGroup as String])
        #if os(macOS) || targetEnvironment(macCatalyst)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        #endif
        let credential = try InstallationCredential.mint()
        let attributes = try KeychainInstallationStore.attributes(credential)
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let data = try XCTUnwrap(attributes[kSecValueData as String] as? Data)
        XCTAssertEqual(try InstallationCredential.decodeStored(data), credential)
        XCTAssertNoThrow(try KeychainInstallationStore.check(errSecSuccess))
        let failures: [(OSStatus, InstallationStoreError)] = [
            (errSecItemNotFound, .notFound), (errSecDuplicateItem, .duplicate),
            (errSecDecode, .corrupt), (errSecInteractionNotAllowed, .inaccessible),
            (errSecMissingEntitlement, .inaccessible), (errSecNotAvailable, .inaccessible)
        ]
        for (status, error) in failures {
            XCTAssertThrowsError(try KeychainInstallationStore.check(status)) {
                XCTAssertEqual($0 as? InstallationStoreError, error)
            }
        }
    }
    #else
    func testUnsupportedPlatformHasNoFileFallback() throws {
        let store = DefaultInstallationStore()
        let credential = try InstallationCredential.mint()
        XCTAssertThrowsError(try store.read(key))
        XCTAssertThrowsError(try store.add(credential, for: key))
        XCTAssertThrowsError(try store.update(credential, for: key))
        XCTAssertThrowsError(try store.delete(key))
    }
    #endif
}

final class InMemoryInstallationStore: InstallationStoring {
    private var items: [String: InstallationCredential] = [:]
    private let lock = NSLock()
    var onRead: (() -> Void)?

    func read(_ key: String) throws -> InstallationCredential? {
        onRead?()
        return lock.withLock { items[key] }
    }

    func add(_ credential: InstallationCredential, for key: String) throws {
        try lock.withLock {
            guard items[key] == nil else { throw InstallationStoreError.duplicate }
            items[key] = credential
        }
    }

    func update(_ credential: InstallationCredential, for key: String) throws {
        try lock.withLock {
            guard items[key] != nil else { throw InstallationStoreError.notFound }
            items[key] = credential
        }
    }

    func delete(_ key: String) throws {
        try lock.withLock {
            guard items.removeValue(forKey: key) != nil else { throw InstallationStoreError.notFound }
        }
    }
}
