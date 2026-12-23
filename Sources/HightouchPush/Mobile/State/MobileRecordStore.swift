import Foundation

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

    // Replacing the pre-release index makes the cutover to one file atomic.
    func save(_ value: MobileRecord) throws {
        let file = try path("index")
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

    // If staging a replacement fails, rename the already protected record in place.
    // Its name records the command without allocating another copy or losing the
    // installation and any evidence we need to cancel a pending registration.
    func preserveSafety(_ operation: MobileOperation) throws {
        let root = try directory()
        let index = root.appendingPathComponent("mobile-index.json")
        let logout = root.appendingPathComponent("mobile-logout.json")
        let wipe = root.appendingPathComponent("mobile-wipe.json")
        let destination = operation == .wipe ? wipe : logout
        if rename(index.path, destination.path) == 0 { return }
        guard errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        // Repeated calls can promote a logout to a wipe, never downgrade a wipe.
        if operation == .wipe, rename(logout.path, wipe.path) == 0 { return }
        if access(wipe.path, F_OK) == 0 || (operation == .logout && access(logout.path, F_OK) == 0) { return }
        throw CocoaError(.fileWriteUnknown)
    }

    // A successful replacement wins even if the process exited before cleanup.
    func clearSafetyFiles() throws {
        let root = try directory()
        for operation in [MobileOperation.wipe, .logout] {
            let file = root.appendingPathComponent("mobile-\(operation.rawValue).json")
            if unlink(file.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func readIndex() throws -> (Data, MobileOperation?)? {
        let root = try directory()
        for operation in [nil, MobileOperation.wipe, .logout] {
            let file = root.appendingPathComponent("mobile-\(operation?.rawValue ?? "index").json")
            do { return (try Data(contentsOf: file), operation) }
            catch CocoaError.fileReadNoSuchFile { continue }
        }
        return nil
    }

    func load() throws -> MobileRecord? {
        guard let (data, safety) = try readIndex() else { return nil }
        let decoder = JSONDecoder()
        var record = try decoder.decode(MobileRecord.self, from: data)
        // Older builds keyed these failures by a second installation UUID.
        // Keep matching blocks and conflict counts without reviving stale inputs.
        struct LegacyMarker: Decodable { let generation: String }
        if !record.failures.isEmpty, let old = try? decoder.decode(LegacyMarker.self, from: data) {
            for op in [MobileOperation.state, .logout, .wipe] {
                guard let failure = record.failures[op],
                      failure.input == MobileScheduler.fingerprint(op, input: old.generation) else { continue }
                record.failures[op] = .init(input: MobileScheduler.fingerprint(op, input: record.deviceId),
                                            conflicts: failure.conflicts, blocked: failure.blocked)
            }
        }
        if let safety { record.applySafety(safety) }
        return record
    }

    /// Only malformed bytes enter recovery. A locked file or Keychain is not
    /// permission to replace the installation or forget a pending deletion.
    func restore(_ target: MobileEnvironment?, credentials: InstallationStoring) throws -> MobileRecord? {
        do {
            let record = try load()
            // A previous migration may have stopped just after the atomic rename.
            if let record { try? FileManager.default.removeItem(at: path(record.environment.key)) }
            return record
        }
        catch is DecodingError, is MobileEnvironment.ValidationError {
            struct Header: Decodable { var active: MobileEnvironment?; var environment: MobileEnvironment? }
            guard let (data, safety) = try readIndex() else { return nil }
            let header = try? JSONDecoder().decode(Header.self, from: data)
            guard let env = header?.active ?? header?.environment ?? target,
                  let credential = try credentials.read(env.key) else { return nil }
            var guest = MobileRecord(environment: env, deviceId: credential.deviceId)
            // An old credential may already have registered. Decommissioning
            // before the first read must still revoke it.
            guest.registrationSent = Date()
            guest.stateProbe = .recovery
            if safety == .wipe { guest.beginWipe() }
            var source = data
            if header?.active != nil {
                do { source = try Data(contentsOf: path(env.key)) }
                catch CocoaError.fileReadNoSuchFile { return guest }
            }
            if let fields = try? JSONSerialization.jsonObject(with: source) as? [String: Any],
               fields["wipe"] is [String: Any] || fields["wipe"] as? Bool == true ||
                (fields["deletion"] as? [String: Any])?["pending"] != nil {
                guest.beginWipe()
            }
            if header?.active != nil {
                try save(guest)
                try? FileManager.default.removeItem(at: path(env.key))
            }
            return guest
        }
    }

    func remove() throws {
        do { try FileManager.default.removeItem(at: path("index")) }
        catch CocoaError.fileNoSuchFile { }
    }
}
