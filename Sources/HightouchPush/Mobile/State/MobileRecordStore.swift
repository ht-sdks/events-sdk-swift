import Foundation

struct MobileIndex: Codable {
    // Only one active environment. Advance this pointer *after* revocation.
    var active: MobileEnvironment?
    var migrated = false
}

/// Serialized by the owning engine. Stage protection and backup exclusion before
/// rename so a crash cannot expose an unprotected replacement.
struct MobileRecordStore {
    let directory: () throws -> URL
    var protect: (URL) throws -> Void = MobileRecordStore.exclude
    var boundary: (Bool) throws -> Void = { _ in }

    init(directory: @escaping () throws -> URL = MessageStoreLocation.hightouchDirectory) {
        self.directory = directory
    }

    private static func exclude(_ url: URL) throws {
        #if !os(Linux)
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
        file.removeAllCachedResourceValues()
        guard try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        else { throw CocoaError(.fileWriteNoPermission) }
        #endif
    }

    private func path(_ key: String) throws -> URL {
        try directory().appendingPathComponent("mobile-\(key).json")
    }

    private func load<T: Decodable>(_ key: String) throws -> T? {
        let file = try path(key)
        do { return try JSONDecoder().decode(T.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func write<T: Encodable>(_ value: T, key: String) throws {
        let file = try path(key)
        let stage = file.deletingLastPathComponent().appendingPathComponent(".mobile-\(mobileID())")
        let data = try JSONEncoder().encode(value)
        defer { try? FileManager.default.removeItem(at: stage) }
        #if os(iOS) || targetEnvironment(macCatalyst)
        try data.write(to: stage, options: .completeFileProtectionUntilFirstUserAuthentication)
        #else
        try data.write(to: stage)
        #endif
        try protect(stage)
        let handle = try FileHandle(forWritingTo: stage)
        if #available(iOS 13.4, macOS 10.15.4, macCatalyst 13.4, tvOS 13.4, watchOS 6.2, *) {
            try handle.synchronize()
            try handle.close()
        } else {
            defer { handle.closeFile() }
            guard fsync(handle.fileDescriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try boundary(false)
        guard rename(stage.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try boundary(true)
    }

    func index() throws -> MobileIndex { try load("index") ?? MobileIndex() }
    func save(_ index: MobileIndex) throws { try write(index, key: "index") }
    func save(_ record: MobileRecord) throws { try write(record, key: record.environment.key) }
    func load(_ environment: MobileEnvironment) throws -> MobileRecord? {
        guard let record: MobileRecord = try load(environment.key) else { return nil }
        guard record.environment == environment,
              record.attempts.allSatisfy({ operation, attempt in
                  attempt.operation == operation && attempt.request.key != nil && attempt.generation == record.generation
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return record
    }

    func remove(_ environment: MobileEnvironment) throws {
        do { try FileManager.default.removeItem(at: path(environment.key)) }
        catch CocoaError.fileNoSuchFile { }
    }

    func legacyID() throws -> String? {
        do {
            let url = try directory().appendingPathComponent("device-id")
            let id = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            return UUID(uuidString: id) == nil ? nil : id
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }
}
