import CryptoKit
import Foundation

/// A release ZIP. Check its digest first: nothing here runs on bytes that a maintainer did not sign.
enum Archive {
    static let maxFiles = 2_000
    static let maxUnpacked = 300 * 1024 * 1024
    private static let unsafe = UpdateFailure("The update’s archive isn’t safe to open, so Splack didn’t use it.")

    static func digest(_ url: URL) throws -> (size: Int, sha256: String) {
        let (handle, size) = try Store.openFile(url)
        guard size <= Manifest.maxArchive else { throw unsafe }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return (size, hash.finalize().hex)
    }

    static func check(_ url: URL, _ manifest: Manifest) throws {
        let found = try digest(url)
        guard found == (manifest.size, manifest.sha256) else {
            throw UpdateFailure("The download doesn’t match the signed update, so Splack didn’t use it.")
        }
    }

    /// Read the central directory before anything is written. Every entry must be a plain file or
    /// folder inside Splack.app, with bounded totals. ZIP64 and archive comments are not needed.
    static func inspect(_ url: URL) throws {
        let (handle, size) = try Store.openFile(url)
        guard size >= 22, size <= Manifest.maxArchive else { throw unsafe }
        try handle.seek(toOffset: UInt64(size - 22))
        guard let tail = try handle.read(upToCount: 22), tail.count == 22, tail.number(0, 4) == 0x0605_4b50,
              tail.number(4, 4) == 0, tail.number(8, 2) == tail.number(10, 2), tail.number(20, 2) == 0 else { throw unsafe }
        let (count, length, start) = (tail.number(10, 2), tail.number(12, 4), tail.number(16, 4))
        guard (1...maxFiles).contains(count), start + length == size - 22 else { throw unsafe }
        try handle.seek(toOffset: UInt64(start))
        guard let directory = try handle.read(upToCount: length), directory.count == length else { throw unsafe }

        var (at, total, names) = (0, 0, Set<String>())
        for _ in 0..<count {
            guard at + 46 <= length, directory.number(at, 4) == 0x0201_4b50 else { throw unsafe }
            let nameLength = directory.number(at + 28, 2)
            let next = at + 46 + nameLength + directory.number(at + 30, 2) + directory.number(at + 32, 2)
            guard next <= length, directory.number(at + 8, 2) & 1 == 0,  // not encrypted
                  let name = String(data: directory.subdata(in: at + 46..<at + 46 + nameLength), encoding: .utf8),
                  safe(name), names.insert(name.lowercased()).inserted else { throw unsafe }
            let mode = mode_t(directory.number(at + 40, 2)) & S_IFMT
            guard mode == (name.hasSuffix("/") ? S_IFDIR : S_IFREG) else { throw unsafe }
            total += directory.number(at + 24, 4)
            guard total <= maxUnpacked else { throw unsafe }
            at = next
        }
        guard at == length else { throw unsafe }
    }

    private static func safe(_ name: String) -> Bool {
        guard name.hasPrefix("Splack.app/"), name.utf8.count <= 1_024,
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0 == "\\" || $0.value == 127 }) else { return false }
        let path = name.hasSuffix("/") ? name.dropLast() : name[...]
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Apple's own tool unpacks into an empty private folder. It keeps any quarantine attribute.
    static func unpack(_ url: URL, into folder: URL) throws -> URL {
        try inspect(url)
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", url.path, folder.path]
        ditto.environment = [:]
        ditto.standardInput = FileHandle.nullDevice
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        do { try ditto.run() } catch { throw UpdateFailure("Couldn’t unpack the update.") }
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw UpdateFailure("Couldn’t unpack the update. Check that this Mac has enough free space.") }
        guard try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Splack.app"] else { throw unsafe }
        let app = folder.appending(path: "Splack.app", directoryHint: .isDirectory)
        try checkTree(app)
        return app
    }

    /// Trust what is on disk over what the archive said about itself.
    private static func checkTree(_ root: URL) throws {
        var (count, total, pending) = (0, 0, [root.path])
        while let path = pending.popLast() {
            var info = stat()
            count += 1
            guard count <= maxFiles, lstat(path, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & (S_ISUID | S_ISGID | S_IWGRP | S_IWOTH) == 0 else { throw unsafe }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: pending += try FileManager.default.contentsOfDirectory(atPath: path).map { "\(path)/\($0)" }
            case S_IFREG where info.st_nlink == 1:
                total += Int(info.st_size)
                guard total <= maxUnpacked else { throw unsafe }
            default: throw unsafe
            }
        }
    }
}

private extension Data {
    /// A little-endian number. The caller has checked the bounds.
    func number(_ at: Int, _ bytes: Int) -> Int {
        (0..<bytes).reduce(0) { $0 | Int(self[startIndex + at + $1]) << ($1 * 8) }
    }
}
