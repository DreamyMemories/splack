import Foundation

/// Private, replaceable JSON files. A miss costs a lookup, never a sign-in or a draft.
struct CacheFolder {
    let directory: URL
    static let lockWait: TimeInterval = 2
    private static let temporary = ".cache.new"
    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    private func openFolder() -> Int32? {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid() else { close(folder); return nil }
        return folder
    }

    func read<Value: Decodable>(_ file: String) -> Value? {
        guard let folder = openFolder() else { return nil }
        defer { close(folder) }
        return read(file, in: folder)
    }

    /// Read the same file we checked, even if another process just replaced it.
    private func read<Value: Decodable>(_ file: String, in folder: Int32) -> Value? {
        let descriptor = openat(folder, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size > 0, info.st_size <= Limit.cacheBytes,
              let data = try? FileHandle(fileDescriptor: descriptor).read(upToCount: Int(info.st_size)),
              data.count == info.st_size else { return nil }
        return try? Self.decoder.decode(Value.self, from: data)
    }

    /// Only decode the fields the writer needs. Under the lock, don't use the network,
    /// the session or another cache file. Returning nil leaves the file alone.
    func update<Old: Decodable, New: Encodable>(_ file: String, _ change: (Old?) -> New?) {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let folder = lock() else { return }
        defer { close(folder) }
        guard let value = change(read(file, in: folder)), let data = try? Self.encoder.encode(value),
              data.count <= Limit.cacheBytes else { return }
        let temporary = Self.temporary
        _ = unlinkat(folder, temporary, 0)  // from an interrupted write
        let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        // Readers need no lock: they see the old file or the new one, never a part.
        guard (try? FileHandle(fileDescriptor: descriptor).write(contentsOf: data)) != nil,
              renameat(folder, temporary, folder, file) == 0 else {
            _ = unlinkat(folder, temporary, 0)
            return
        }
    }

    /// Signing out must not depend on another helper. Remove the file or folder even if the wait expires.
    func remove(_ file: String? = nil) {
        let held = lock() ?? openFolder()
        defer { if let held { close(held) } }
        if let file {
            if let held { _ = unlinkat(held, file, 0) }
        } else { try? FileManager.default.removeItem(at: directory) }
    }

    /// Lock the folder itself, so there's no lock file to follow or to leave behind.
    /// Signing out comes here with the session locked, so never lock the session under this lock.
    private func lock() -> Int32? {
        let deadline = DispatchTime.now() + Self.lockWait
        repeat {
            guard let folder = openFolder() else { return nil }
            if flock(folder, LOCK_EX | LOCK_NB) == 0 {
                // Signing out may have removed the folder meanwhile. Its lock protects nothing then.
                var mine = stat(), current = stat()
                if fstat(folder, &mine) == 0, lstat(directory.path, &current) == 0,
                   current.st_ino == mine.st_ino, current.st_dev == mine.st_dev {
                    return folder
                }
            } else if errno != EWOULDBLOCK && errno != EINTR {
                close(folder)
                return nil
            }
            close(folder)
            usleep(2_000)
        } while DispatchTime.now() < deadline
        return nil
    }
}
