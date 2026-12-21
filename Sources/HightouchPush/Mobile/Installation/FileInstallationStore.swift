#if !canImport(Security)
import Foundation
import Glibc

/// Linux only. Publish a fully written, owner-only file in one filesystem operation.
struct FileInstallationStore: InstallationStoring {
    private let directory: URL?

    init(directory: URL? = nil) {
        self.directory = directory
    }

    private func location(_ key: String) throws -> URL {
        guard !key.isEmpty, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw InstallationStoreError.corrupt
        }
        let manager = FileManager.default
        let root = try directory ?? manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
            .appendingPathComponent("Hightouch/Installations", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & mode_t(Glibc.S_IFMT) == mode_t(Glibc.S_IFDIR),
              info.st_mode & 0o777 == 0o700 else {
            throw InstallationStoreError.inaccessible
        }
        return root.appendingPathComponent("\(key).json")
    }

    func read(_ key: String) throws -> InstallationCredential? {
        let file = try location(key)
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd == -1 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw InstallationStoreError.inaccessible }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & mode_t(Glibc.S_IFMT) == mode_t(Glibc.S_IFREG),
              info.st_mode & 0o777 == 0o600 else {
            throw InstallationStoreError.inaccessible
        }
        guard info.st_size <= 4096, let data = try handle.readToEnd() else {
            throw InstallationStoreError.corrupt
        }
        return try InstallationCredential.decodeStored(data)
    }

    func add(_ credential: InstallationCredential, for key: String) throws {
        try write(credential, to: location(key), replacing: false)
    }

    func update(_ credential: InstallationCredential, for key: String) throws {
        guard try read(key) != nil else { throw InstallationStoreError.notFound }
        try write(credential, to: location(key), replacing: true)
    }

    private func write(_ credential: InstallationCredential, to file: URL, replacing: Bool) throws {
        let temp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw InstallationStoreError.inaccessible }
        defer { unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: JSONEncoder().encode(credential))
        try handle.synchronize()
        try handle.close()
        if replacing {
            guard rename(temp.path, file.path) == 0 else { throw InstallationStoreError.inaccessible }
        } else {
            // link, unlike rename, cannot overwrite an item that appeared after the read.
            guard link(temp.path, file.path) == 0 else {
                throw errno == EEXIST ? InstallationStoreError.duplicate : .inaccessible
            }
        }
    }

    func delete(_ key: String) throws {
        let file = try location(key)
        guard unlink(file.path) == 0 else {
            throw errno == ENOENT ? InstallationStoreError.notFound : .inaccessible
        }
    }
}
#endif
