import CryptoKit
import Foundation

/// `~/Library/Application Support/Splack/updates`, readable only by this user.
struct Store: Sendable {
    /// Released when the last reference goes away, including when the process dies.
    final class Lock: Sendable {
        fileprivate let descriptor: Int32
        fileprivate init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }
    }

    static let failure = UpdateFailure("Couldn’t open Splack’s update folder on this Mac.")
    let folder: URL

    /// Every component below `base` must be a real directory that this user owns.
    init(base: URL) throws {
        var directory = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw Self.failure }
        defer { close(directory) }
        for name in ["Splack", "updates"] {
            if mkdirat(directory, name, 0o700) != 0, errno != EEXIST { throw Self.failure }
            let next = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Self.failure }
            close(directory)
            directory = next
            var info = stat()
            guard fstat(directory, &info) == 0, info.st_uid == geteuid(), fchmod(directory, 0o700) == 0 else { throw Self.failure }
        }
        // Resolve links above the folder once, so later comparisons use the kernel's own paths.
        guard let real = realpath(base.appending(path: "Splack/updates").path, nil) else { throw Self.failure }
        defer { free(real) }
        var url = URL(filePath: String(cString: real), directoryHint: .isDirectory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        folder = url
    }

    func path(_ name: String) -> URL { folder.appending(path: name) }

    /// One operation at a time, across every running copy of Splack.
    func lock(waiting seconds: TimeInterval = 0) throws -> Lock {
        let descriptor = open(path("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failure }
        let lock = Lock(descriptor)
        let deadline = Date.now.addingTimeInterval(seconds)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw Self.failure }
            guard Date.now < deadline else { throw UpdateFailure("Another copy of Splack is updating. Try again in a moment.") }
            usleep(50_000)
        }
        return lock
    }

    func newFolder(_ kind: String) throws -> URL {
        let url = path("\(kind)-\(UUID().uuidString)")
        guard mkdir(url.path, 0o700) == 0 else { throw Self.failure }
        return url
    }

    func read(_ name: String, limit: Int = SignedManifest.maxBytes) -> Data? {
        guard let (handle, size) = try? Self.openFile(path(name)), size <= limit else { return nil }
        return try? handle.readToEnd() ?? Data()
    }

    /// The old file stays until the new one is complete.
    func write(_ data: Data, _ name: String) throws {
        let temporary = path(".\(name).\(UUID().uuidString)")
        let handle = try Self.createFile(temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard rename(temporary.path, path(name).path) == 0 else { throw Self.failure }
        } catch {
            unlink(temporary.path)
            throw Self.failure
        }
    }

    func remove(_ name: String) { try? FileManager.default.removeItem(at: path(name)) }

    func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    static func createFile(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Only a regular file with a single name. A link could change after it was checked.
    static func openFile(_ url: URL) throws -> (handle: FileHandle, size: Int) {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw failure }
        return (handle, Int(info.st_size))
    }
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
