import CryptoKit
import Foundation

/// The reply to one command, read by src/updates.blood.
struct Output: Codable, Equatable {
    var error = ""
    /// Whether this build has a release key. Without one it never uses the network.
    var configured = true
    var current = ""
    /// A newer signed release, and whether its archive is downloaded and checked.
    var version = ""
    var build = 0
    var changes: [ReleaseChange] = []
    var ready = false
    /// Identifies the exact download offered for Install & Restart.
    var sha256 = ""
    /// The signed release was read and is not newer than this build.
    var latest = false
    /// Why Splack can’t replace this copy of itself.
    var blocked = ""
    /// What the last installation did.
    var outcome = ""
    var checked = ""
    /// The installer is waiting for Splack to quit.
    var leaving = false
    var restart = ""
}

struct Updater: Sendable {
    /// Kept between launches. None of it is trusted: the signed files are checked at each use.
    private struct Saved: Codable {
        var checked: Date?
        var outcome: String?
        var envelope: Data?
    }

    static let readyName = "ready.json"
    static let checkInterval: TimeInterval = 24 * 60 * 60

    let app: URL
    let keys: [String]
    let base: URL
    var launcher = Launcher.workspace
    var configuration = Transfer.configuration
    var now: @Sendable () -> Date = { .now }

    // MARK: Commands

    func status() throws -> Output {
        let (bundle, store) = try open()
        Installer.reportStart(bundle, store)
        // While an installer or a download is active, its files are not leftovers.
        if let lock = try? store.lock() { withExtendedLifetime(lock) { clean(store, bundle) } }
        return output(bundle, store)
    }

    func check() throws -> Output {
        let (bundle, store) = try open()
        let lock = try store.lock(waiting: 5)
        defer { withExtendedLifetime(lock) {} }
        return try report(fetch(store).manifest, bundle, store, ready: staged(store, bundle))
    }

    func download() throws -> Output { try download(automatic: false) }

    /// At most once a day, however often Splack is opened.
    func automatic() throws -> Output { try download(automatic: true) }

    private func download(automatic: Bool) throws -> Output {
        let (bundle, store) = try open()
        let lock = try store.lock(waiting: 5)
        defer { withExtendedLifetime(lock) {} }
        if automatic, let last = saved(store).checked, (0..<Self.checkInterval).contains(now().timeIntervalSince(last)) {
            return output(bundle, store)
        }
        let (manifest, envelope) = try fetch(store)
        var ready = staged(store, bundle)
        // A cached GitHub response can be newer than the running app but older
        // than the verified download. Only move forward, including within a version.
        if manifest.runsHere, manifest.isNewer(than: ready?.version ?? bundle.version, build: ready?.build ?? bundle.build) {
            try stage(manifest, envelope, store)
            ready = staged(store, bundle)
        }
        return try report(manifest, bundle, store, ready: ready)
    }

    func reveal() throws -> Output {
        let (bundle, store) = try open()
        guard let manifest = staged(store, bundle) else { throw UpdateFailure("Download the update first.") }
        let finder = Process()
        finder.executableURL = URL(filePath: "/usr/bin/open")
        finder.arguments = ["-R", store.path(manifest.archiveName).path]
        finder.standardInput = FileHandle.nullDevice
        finder.standardOutput = FileHandle.nullDevice
        finder.standardError = FileHandle.nullDevice
        guard (try? finder.run()) != nil else { throw UpdateFailure("Couldn’t open Finder.") }
        finder.waitUntilExit()
        return output(bundle, store)
    }

    /// The part of an installation that outlives Splack.
    func finish(for pid: pid_t, expected: String, reply: (Output) -> Bool) throws {
        let (bundle, store) = try open()
        let lock = try store.lock(waiting: 5)
        defer { withExtendedLifetime(lock) {} }
        guard let manifest = staged(store, bundle) else { throw UpdateFailure("Download the update again before installing it.") }
        guard manifest.sha256 == expected else {
            throw UpdateFailure("The downloaded update changed. Review it before installing.")
        }
        setOutcome(nil, store)
        var output = output(bundle, store, ready: manifest)
        output.leaving = true
        let result = try installer(store).run(for: pid, manifest, archive: store.path(manifest.archiveName)) { restart in
            output.restart = restart
            return reply(output)
        }
        setOutcome(result, store)
    }

    // MARK: Steps

    private func open() throws -> (AppBundle, Store) {
        _ = try SignedManifest.publicKeys(keys)
        return (try AppBundle(app), try Store(base: base))
    }

    private func installer(_ store: Store) -> Installer { Installer(app: app, store: store, launcher: launcher) }

    private func fetch(_ store: Store) throws -> (manifest: Manifest, envelope: Data) {
        var envelope = Data()
        try Transfer.get(GitHub.latest, limit: SignedManifest.maxBytes, configuration) { envelope.append($0) }
        let manifest = try SignedManifest.open(envelope, keys: keys)
        var state = saved(store)
        state.checked = now()
        state.envelope = envelope
        save(state, store)
        return (manifest, envelope)
    }

    private func stage(_ manifest: Manifest, _ envelope: Data, _ store: Store) throws {
        let folder = try store.newFolder("download")
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appending(path: manifest.archiveName)
        let file = try Store.createFile(archive)
        try Transfer.get(GitHub.archive(manifest), limit: manifest.size, configuration) { try file.write(contentsOf: $0) }
        try file.close()
        try Archive.check(archive, manifest)
        // Unpack a trial copy now, so "ready" means that installing it can work.
        let trial = folder.appending(path: "trial")
        guard mkdir(trial.path, 0o700) == 0 else { throw Store.failure }
        try AppBundle.verify(Archive.unpack(archive, into: trial), manifest)

        guard rename(archive.path, store.path(manifest.archiveName).path) == 0 else { throw Store.failure }
        try store.write(envelope, Self.readyName)
        clean(store, try AppBundle(app))
    }

    /// The downloaded update, checked again from the signature down.
    private func staged(_ store: Store, _ bundle: AppBundle) -> Manifest? {
        guard let envelope = store.read(Self.readyName), let manifest = try? SignedManifest.open(envelope, keys: keys),
              manifest.isNewer(than: bundle.version, build: bundle.build), manifest.runsHere,
              (try? Archive.check(store.path(manifest.archiveName), manifest)) != nil else { return nil }
        return manifest
    }

    /// Call with the store locked.
    private func clean(_ store: Store, _ bundle: AppBundle) {
        let archive = staged(store, bundle)?.archiveName
        if archive == nil { store.remove(Self.readyName) }
        let kept = Installer.isUnconfirmed(besides: bundle, store)
        for name in store.names() {
            let leftover = name.hasPrefix("download-") || name.hasPrefix(".")
            let old = name.hasPrefix("Splack-") && name.hasSuffix(".zip") && name != archive
            let installation = name.hasPrefix("install-") || name == Installer.pendingName || name == Installer.startedName
            if installation ? !kept : leftover || old { store.remove(name) }
        }
    }

    // MARK: Replies

    private func report(_ manifest: Manifest, _ bundle: AppBundle, _ store: Store, ready: Manifest?) throws -> Output {
        var result = output(bundle, store, ready: ready)
        if let ready, !manifest.isNewer(than: ready.version, build: ready.build) { return result }
        guard manifest.isNewer(than: bundle.version, build: bundle.build) else {
            // An older reply from GitHub does not take back an update that is already here.
            result.latest = !result.ready
            return result
        }
        guard manifest.runsHere else {
            throw UpdateFailure("Splack \(manifest.version) needs macOS \(manifest.minimumSystem) or later.")
        }
        result.version = manifest.version
        result.build = manifest.build
        result.changes = manifest.changes ?? []
        result.ready = false
        result.sha256 = ""
        return result
    }

    private func output(_ bundle: AppBundle, _ store: Store) -> Output {
        let ready = staged(store, bundle)
        // A manual check may be newer than the download. Apply the same ordering
        // offline after verifying the signature. Only a staged archive can be installed.
        let state = saved(store)
        if let envelope = state.envelope,
           let known = try? SignedManifest.open(envelope, keys: keys),
           var available = try? report(known, bundle, store, ready: ready) {
            // Older signed notes are still useful. Only a recent, successful
            // check can show the green checkmark after a relaunch.
            if available.latest {
                available.latest = state.checked.map { (0..<Self.checkInterval).contains(now().timeIntervalSince($0)) } ?? false
            }
            return available
        }
        return output(bundle, store, ready: ready)
    }

    private func output(_ bundle: AppBundle, _ store: Store, ready: Manifest?) -> Output {
        let state = saved(store)
        var result = Output(current: bundle.version, version: ready?.version ?? "", build: ready?.build ?? 0,
                            changes: ready?.changes ?? [], ready: ready != nil, sha256: ready?.sha256 ?? "")
        result.blocked = installer(store).blocked() ?? ""
        result.outcome = state.outcome ?? ""
        result.checked = state.checked.map(Self.describe) ?? ""
        return result
    }

    func failed(_ error: any Error) -> Output {
        var result = Output()
        if let bundle = try? AppBundle(app) { result.current = bundle.version }
        if (try? SignedManifest.publicKeys(keys)) == nil { result.configured = false }
        else if let (bundle, store) = try? open() { result = output(bundle, store) }
        result.latest = false
        result.error = (error as? UpdateFailure)?.text ?? "The update couldn’t be completed. Try again later."
        return result
    }

    private static func describe(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    private func saved(_ store: Store) -> Saved {
        // JSON adds base64 overhead to the signed envelope.
        store.read("state.json", limit: 2 * SignedManifest.maxBytes).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    private func save(_ state: Saved, _ store: Store) {
        if let data = try? JSONEncoder().encode(state) { try? store.write(data, "state.json") }
    }

    private func setOutcome(_ text: String?, _ store: Store) {
        var state = saved(store)
        state.outcome = text
        save(state, store)
    }
}
