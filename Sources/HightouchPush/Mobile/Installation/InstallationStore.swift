import Foundation

enum InstallationStoreError: Error, Equatable {
    case notFound, inaccessible, corrupt, duplicate, randomGenerationFailed, verificationFailed
}

protocol InstallationStoring {
    /// Only a definite not-found returns nil. An unreadable item must never look like first launch.
    func read(_ key: String) throws -> InstallationCredential?
    func add(_ credential: InstallationCredential, for key: String) throws
    func update(_ credential: InstallationCredential, for key: String) throws
    func delete(_ key: String) throws
}

#if canImport(Security)
typealias DefaultInstallationStore = KeychainInstallationStore
#else
typealias DefaultInstallationStore = FileInstallationStore
#endif

enum InstallationResolution: Equatable {
    case existing(InstallationCredential)
    case created(InstallationCredential, reinstalled: Bool)
    case missing
    case retired
}

/// Called under the same writer lock as the record. Only a matching container marker
/// proves that a surviving Keychain item belongs to the current install.
struct InstallationResolver {
    let store: InstallationStoring

    func resolve(environment: MobileEnvironment, deviceId: String?, generation: String?,
                 retired: Bool) throws -> InstallationResolution {
        let key = environment.key
        let stored = try store.read(key)
        if let stored, stored.deviceId == deviceId, stored.generation == generation {
            if retired {
                try store.delete(key)
                return .retired
            }
            return .existing(stored)
        }
        if retired { return .retired }
        if stored == nil && (deviceId != nil || generation != nil) { return .missing }

        let fresh = try InstallationCredential.mint()
        if stored != nil {
            // Replace the entire orphan atomically. A delete/add gap could lose the only
            // evidence of reinstall and incorrectly allow a legacy session seed on restart.
            try store.update(fresh, for: key)
        } else {
            try store.add(fresh, for: key)
        }
        guard try store.read(key) == fresh else {
            throw InstallationStoreError.verificationFailed
        }
        return .created(fresh, reinstalled: stored != nil)
    }
}

/// Injectable for tests. Never used as a fallback for an inaccessible persistent store.
final class InMemoryInstallationStore: InstallationStoring {
    private var items: [String: InstallationCredential] = [:]
    private let lock = NSLock()

    func read(_ key: String) throws -> InstallationCredential? {
        lock.withLock { items[key] }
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
