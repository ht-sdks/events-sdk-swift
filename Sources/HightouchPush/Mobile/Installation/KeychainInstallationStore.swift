#if canImport(Security)
import Foundation
import Security

struct KeychainInstallationStore: InstallationStoring {
    static func query(_ key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.hightouch.push.installation",
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
        #if os(macOS) || targetEnvironment(macCatalyst)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    static func attributes(_ credential: InstallationCredential) throws -> [String: Any] {
        [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(credential)
        ]
    }

    static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw InstallationStoreError.notFound
        case errSecDuplicateItem: throw InstallationStoreError.duplicate
        case errSecDecode: throw InstallationStoreError.corrupt
        default: throw InstallationStoreError.inaccessible
        }
    }

    func read(_ key: String) throws -> InstallationCredential? {
        var query = Self.query(key)
        query[kSecReturnData as String] = true
        // Password data is requested for one service/account, never as a bulk query.
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data else { throw InstallationStoreError.corrupt }
        return try InstallationCredential.decodeStored(data)
    }

    func add(_ credential: InstallationCredential, for key: String) throws {
        let item = Self.query(key).merging(try Self.attributes(credential)) { _, new in new }
        try Self.check(SecItemAdd(item as CFDictionary, nil))
    }

    func update(_ credential: InstallationCredential, for key: String) throws {
        let attributes = try Self.attributes(credential)
        try Self.check(SecItemUpdate(Self.query(key) as CFDictionary, attributes as CFDictionary))
    }

    func delete(_ key: String) throws {
        try Self.check(SecItemDelete(Self.query(key) as CFDictionary))
    }
}
#endif
