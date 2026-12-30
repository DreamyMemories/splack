import Foundation

/// Replaces the app after it has quit.
///
/// The new app is unpacked, checked and ready before Splack is told to quit. The replacement is one
/// atomic exchange, so there is a complete app at the original path at every moment, and the
/// previous version stays intact until the new one reports that it has started.
struct Installer: Sendable {
    /// Matches one exchange with the app that was put in place by it.
    struct Pending: Codable, Equatable {
        var app: String
        var version: String
        var build: Int
        var token: String

        func matches(_ bundle: AppBundle) -> Bool {
            app == bundle.url.path && version == bundle.version && build == bundle.build
        }
    }

    static let pendingName = "pending.json"
    static let startedName = "started"
    static let restartName = ".restart"

    let app: URL
    let store: Store
    let launcher: Launcher
    var quitSeconds = 90
    var startSeconds = 30

    // MARK: Before anything changes

    /// Why this copy cannot be replaced, or nil. Splack never asks for more permissions to get around it.
    func blocked() -> String? {
        let parent = app.deletingLastPathComponent()
        var (volume, info, folder, updates) = (statfs(), stat(), stat(), stat())
        if app.path.contains("/AppTranslocation/") {
            return "macOS is running Splack from a temporary copy. Move Splack to Applications and reopen it."
        }
        guard lstat(app.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, statfs(app.path, &volume) == 0,
              stat(parent.path, &folder) == 0, stat(store.folder.path, &updates) == 0 else {
            return "Splack was moved or renamed while it was open. Reopen it and try again."
        }
        if volume.f_flags & UInt32(MNT_RDONLY) != 0 {
            return "Splack is on a read-only disk. Drag it to Applications and reopen it."
        }
        if info.st_dev != updates.st_dev || folder.st_dev != updates.st_dev {
            return "Splack is on a different disk from your home folder. Replace it by hand."
        }
        let locked = UInt32(UF_IMMUTABLE | UF_APPEND) | UInt32(SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED)
        if info.st_uid != geteuid() || access(app.path, W_OK) != 0 || access(parent.path, W_OK) != 0 || info.st_flags & locked != 0 {
            return "This Mac account can’t replace Splack in its current folder."
        }
        return nil
    }

    /// The main program of this copy. Every window opened with `open -n` is one of these.
    private var program: String { app.appending(path: "Contents/MacOS/Splack").path }

    func others(than pid: pid_t) -> [pid_t] { Processes.running { $0 == program }.filter { $0 != pid } }

    func owns(_ pid: pid_t) -> Bool { pid > 1 && Processes.path(pid) == program }

    // MARK: Installing

    /// Runs in its own process. `ready` tells Splack to quit; if it cannot be told, nothing happens.
    func run(for pid: pid_t, _ manifest: Manifest, archive: URL, ready: (String) -> Bool) throws -> String {
        guard owns(pid), let watch = ExitWatch(pid) else { throw UpdateFailure("Open Splack to install this update.") }
        if let reason = blocked() { throw UpdateFailure(reason) }
        guard others(than: pid).isEmpty else { throw UpdateFailure("Another copy of Splack is open. Quit it, then try again.") }
        let current = try AppBundle(app)
        guard manifest.isNewer(than: current.version, build: current.build) else { throw UpdateFailure("Splack is already up to date.") }

        let folder = try store.newFolder("install")
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: folder) } }
        try Archive.check(archive, manifest)
        let staged = try Archive.unpack(archive, into: folder)
        try AppBundle.verify(staged, manifest)
        let original = identity(app)

        // Splack checks for unsaved work once more after we finish unpacking. A
        // crash, ordinary quit or a reply typed during this step isn't consent.
        let restart = UUID().uuidString
        defer { store.remove(Self.restartName) }
        guard ready(restart) else { throw UpdateFailure("Splack closed before the update was ready. Nothing changed.") }
        let cancelled = Data("cancel:\(restart)".utf8)
        var quit = false
        for _ in 0..<quitSeconds {
            if watch.wait(1) { quit = true; break }
            if store.read(Self.restartName) == cancelled { return "Restart cancelled. Nothing changed." }
        }
        guard quit else { return "Splack didn’t quit in time, so the update wasn’t installed." }
        guard store.read(Self.restartName) == Data(restart.utf8) else { return "Restart wasn’t confirmed. Nothing changed." }

        // From here on Splack is closed, so every path has to end with a running app.
        let pending = Pending(app: app.path, version: manifest.version, build: manifest.build, token: UUID().uuidString)
        do {
            try waitForHelpers()
            if let reason = blocked() { throw UpdateFailure(reason) }
            guard original != nil, identity(app) == original else { throw UpdateFailure("Splack was moved or replaced while it was closing.") }
            store.remove(Self.startedName)
            try store.write(JSONEncoder().encode(pending), Self.pendingName)
            try exchange(staged)
        } catch {
            store.remove(Self.pendingName)
            _ = launcher.open(app)
            return "The update wasn’t installed. " + ((error as? UpdateFailure)?.text ?? "Your previous version is unchanged.")
        }

        if (try? AppBundle.verify(app, manifest)) != nil, let started = launcher.open(app) {
            switch waitForStart(started, pending) {
            case .reported:
                store.remove(Self.pendingName)
                store.remove(Self.startedName)
                return "Updated to Splack \(manifest.version)."
            case .silent:
                // It may be slow, or macOS may be asking about it. Its first report removes the old version.
                keep = true
                return "Splack \(manifest.version) is installed. The previous version is kept until it opens."
            case .exited: break
            }
        }

        do { try exchange(staged) } catch {
            // Leave the previous version where it can be found. No cleanup touches this name.
            keep = true
            let saved = store.path("Previous Splack \(current.version) \(pending.token.prefix(8))")
            _ = rename(folder.path, saved.path)
            return "Splack \(manifest.version) didn’t start and couldn’t be replaced. The previous version is in Splack’s update folder."
        }
        store.remove(Self.pendingName)
        _ = launcher.open(app)
        return "Splack \(manifest.version) couldn’t start, so Splack \(current.version) was put back."
    }

    /// The quitting app stops its helpers. Give the last one a moment.
    private func waitForHelpers() throws {
        let folder = app.appending(path: "Contents/MacOS").path + "/"
        for _ in 0..<100 {
            if Processes.running(where: { $0.hasPrefix(folder) }).isEmpty { return }
            usleep(100_000)
        }
        throw UpdateFailure("Another copy of Splack is open. Quit it, then try again.")
    }

    private func exchange(_ staged: URL) throws {
        guard renamex_np(staged.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateFailure("macOS didn’t allow Splack to replace itself. Replace it by hand.")
        }
    }

    private enum Start { case reported, silent, exited }

    /// Only an app that is no longer running is replaced again.
    private func waitForStart(_ pid: pid_t, _ pending: Pending) -> Start {
        let deadline = Date.now.addingTimeInterval(TimeInterval(startSeconds))
        while Date.now < deadline {
            let running = launcher.isRunning(pid)
            if store.read(Self.startedName) == Data(pending.token.utf8) { return .reported }
            if !running { return .exited }
            usleep(100_000)
        }
        return .silent
    }

    private func identity(_ url: URL) -> [UInt64]? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino]
    }

    /// Called by every launch. Only the app that was just put in place can answer for it.
    static func reportStart(_ app: AppBundle, _ store: Store) {
        guard let pending = pending(store), pending.matches(app) else { return }
        try? store.write(Data(pending.token.utf8), startedName)
    }

    /// Whether a previous version is still waiting for a different app to open.
    static func isUnconfirmed(besides app: AppBundle, _ store: Store) -> Bool {
        guard let pending = pending(store), !pending.matches(app) else { return false }
        return (try? AppBundle(URL(filePath: pending.app))).map(pending.matches) ?? false
    }

    private static func pending(_ store: Store) -> Pending? {
        store.read(pendingName).flatMap { try? JSONDecoder().decode(Pending.self, from: $0) }
    }
}
