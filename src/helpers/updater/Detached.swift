import Foundation

/// Starts this same program again in a session of its own, so it can outlive Splack.
enum Detached {
    /// Returns the first line it prints. It inherits no other open files.
    static func firstLine(_ arguments: [String]) throws -> Data {
        let failure = UpdateFailure("Couldn’t start the installer.")
        guard let program = Processes.path(getpid()) else { throw failure }
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw failure }
        let reader = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
        var writer: FileHandle? = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, program, &actions, &attributes, &argv, environ) == 0 else { throw failure }
        writer = nil
        _ = writer

        var line = Data()
        while line.count < 65_536, let byte = try reader.read(upToCount: 1), !byte.isEmpty, byte != Data("\n".utf8) { line += byte }
        guard !line.isEmpty else { throw failure }
        return line
    }
}
