// Drafts and history that the app keeps between launches, encrypted with a key that lives only in the
// Keychain session. Compiled into both helpers, and shares their Session, Keychain and Output.
// Nothing here uses the network, so an expired access token does not matter.
import CryptoKit
import Foundation

private let savedDecoder = JSONDecoder()

enum SavedState {
    struct Failure: Error { var text: String }

    enum Kind: String, CaseIterable, Sendable {
        case drafts, history

        var maxBytes: Int {
            switch self {
            case .drafts: 2 * 1024 * 1024
            case .history: 8 * 1024 * 1024
            }
        }
    }

    /// Stored inside the Keychain session, so signing out destroys it.
    struct Key: Codable, Sendable {
        var account: String
        var secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// Read just the key when replacing a session with damaged token data.
    private struct Previous: Decodable { var state: Key? }

    /// One saved file. Its revision is a hash of the encrypted file, so it changes with every save.
    enum Item {
        case missing, damaged, saved(String, revision: String)

        var revision: String {
            switch self {
            case .missing: "empty"
            case .damaged: "invalid"
            case .saved(_, let revision): revision
            }
        }
    }

    enum Command {
        case load, save(Kind, ifCurrent: String), clear

        /// Nil for every other command.
        init?(_ request: AccountCommand) throws {
            guard let verb = request.arguments.first, verb.hasPrefix("state-") else { return nil }
            let kind = request.arguments.dropFirst().first.flatMap(Kind.init)
            switch (verb, request.arguments.count, kind) {
            case _ where request.account == nil: throw Self.usage
            case ("state-load", 1, _): self = .load
            case ("state-clear", 1, _): self = .clear
            case ("state-save", 3, let kind?):
                let option = "--if-current="
                guard request.arguments[2].hasPrefix(option) else { throw Self.usage }
                let revision = String(request.arguments[2].dropFirst(option.count))
                guard ["empty", "invalid"].contains(revision) || revision.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else {
                    throw Self.usage
                }
                self = .save(kind, ifCurrent: revision)
            default: throw Self.usage
            }
        }

        private static let usage = Failure(
            text: "usage: --account=KEY state-load | state-save drafts|history --if-current=REVISION | state-clear")
    }

    // MARK: Commands

    static func run(_ command: Command, _ request: AccountCommand) throws -> Output {
        var output = Output()
        switch command {
        case .load:
            let items = try current(request).key.flatMap { _ in
                try withDirectory(create: false) { directory in
                    guard let key = try current(request).key else { throw AccountCommand.Changed() }
                    return Kind.allCases.map { item($0, key, in: directory) }
                }
            }
            for (index, kind) in Kind.allCases.enumerated() { output.set(items?[index] ?? .missing, kind) }
        case .save(let kind, let expected):
            return try save(try readDocument(kind), kind, ifCurrent: expected, request)
        case .clear:
            let lock = try lockSession()
            defer { close(lock) }
            _ = try current(request)
            try removeFiles()
        }
        return output
    }

    /// Checks and replaces under one lock, so of several windows that loaded the same revision only one saves.
    static func save(_ document: Data, _ kind: Kind, ifCurrent expected: String, _ request: AccountCommand) throws -> Output {
        if try current(request).key == nil { try prepareKey(request) }
        var output = Output()
        try withDirectory(create: true) { directory in
            // Look again under this lock: signing out removes the key before the files.
            guard let key = try current(request).key else { throw AccountCommand.Changed() }
            let old = item(kind, key, in: directory)
            if case .damaged = old {
                output.error = "saved \(kind.rawValue) cannot be read, so nothing was replaced"  // only `state-clear` gives up on it
            } else if old.revision != expected {
                // A worker can time out after the rename. Acknowledge the exact bytes
                // on retry without ever overwriting a different document.
                if case .saved(let text, let revision) = old, document.elementsEqual(text.utf8) {
                    output.setRevision(revision, kind)
                    return
                }
                // Let the app reconcile edits to different conversations using
                // the authenticated drafts and their current revision.
                if kind == .drafts, case .saved = old { output.set(old, kind) }
                output.error = "saved \(kind.rawValue) changed in another window"
            }
            guard output.error.isEmpty else {
                output.stateConflict = true
                return
            }
            let data = try seal(document, kind, key)
            try write(data, kind, in: directory)
            output.setRevision(revision(of: data), kind)
        }
        return output
    }

    /// Call with the session locked. The key survives signing in to the same account again, and is dropped
    /// for a different one. Until the new session has an account, nothing can use the key.
    static func saveSignIn(_ new: Session, in slot: SignInSlot) throws {
        try slot.check(granted: new.account)
        var session = new
        // Propagate actual Keychain failures, including a denied approval. A
        // successful OAuth flow can replace malformed session data, though.
        let data = try Keychain.read()
        try slot.checkSlot(data)
        if let data,
           let key = (try? savedDecoder.decode(Previous.self, from: data))?.state,
           key.secret.count == 32, session.account == nil || session.account == key.account {
            session.state = key
        }
        try Keychain.save(session)
        if session.state == nil { forget() }
    }

    /// After the key is gone. The files are unreadable by then, so failing to remove them is harmless.
    static func forget() { try? removeFiles() }

    // MARK: Account and key

    /// The key is nil until this account first saves something.
    private static func current(_ request: AccountCommand) throws -> (session: Session, key: Key?) {
        guard request.account != nil else { throw AccountCommand.Changed() }
        guard let session = try Keychain.load() else { throw Failure(text: "not signed in") }
        try request.check(session.account)
        guard let key = session.state else { return (session, nil) }
        guard key.account == session.account, key.secret.count == 32 else {
            throw Failure(text: "cannot read the saved state key")
        }
        return (session, key)
    }

    private static func prepareKey(_ request: AccountCommand) throws {
        let lock = try lockSession()  // a token refresh also rewrites the session
        defer { close(lock) }
        var (session, key) = try current(request)
        guard key == nil, let account = session.account else { return }
        try removeFiles()  // they belong to a lost key
        session.state = Key(account: account)
        try Keychain.save(session)
    }

    // MARK: Encryption

    /// Ties a file to its provider, slot, account and kind, so it is useless anywhere else.
    private static func scope(_ kind: Kind, _ key: Key) -> Data {
        Data("splack-state-1/\(folder)/\(key.account)/\(kind.rawValue)".utf8)
    }

    private static func seal(_ document: Data, _ kind: Kind, _ key: Key) throws -> Data {
        let box = try AES.GCM.seal(document, using: SymmetricKey(data: key.secret), authenticating: scope(kind, key))
        guard let data = box.combined else { throw Failure(text: "cannot encrypt saved \(kind.rawValue)") }
        return data
    }

    private static func item(_ kind: Kind, _ key: Key, in directory: Int32) -> Item {
        do {
            guard let data = try read(kind, in: directory) else { return .missing }
            let document = try AES.GCM.open(
                AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: key.secret), authenticating: scope(kind, key))
            guard let text = String(data: document, encoding: .utf8) else { return .damaged }
            return .saved(text, revision: revision(of: data))
        } catch {
            return .damaged
        }
    }

    private static func revision(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func readDocument(_ kind: Kind) throws -> Data {
        var data = Data()
        do {
            while data.count <= kind.maxBytes,
                  let chunk = try FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
                data.append(chunk)
            }
        } catch {
            throw Failure(text: "cannot read \(kind.rawValue) from stdin")
        }
        guard data.count <= kind.maxBytes else { throw Failure(text: "\(kind.rawValue) too large to save") }
        // JSONSerialization would also take UTF-16, which is full of zero bytes.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw Failure(text: "\(kind.rawValue) must be a JSON object in UTF-8")
        }
        return data
    }

    // MARK: Files

    #if SLACK_TESTS || GOOGLE_TESTS
    private static var base: URL { TestHooks.support }
    #else
    private static let base = URL.applicationSupportDirectory
    #endif

    /// "slack", or "slack-2" for a second sign-in.
    private static var folder: String { AccountSlot.name(provider) }

    /// Opens and locks Splack/<folder> without following links. Returns nil if it does not exist.
    /// No network request is ever made under this lock, so saving while quitting does not wait for one.
    private static func withDirectory<Value>(create: Bool, _ body: (Int32) throws -> Value) throws -> Value? {
        let failure = Failure(text: "cannot open the saved state folder")
        var directory = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failure }
        defer { close(directory) }
        for name in ["Splack", folder] {
            if create, mkdirat(directory, name, 0o700) != 0, errno != EEXIST { throw failure }
            let next = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT { return nil }
            guard next >= 0 else { throw failure }
            close(directory)
            directory = next
        }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), fchmod(directory, 0o700) == 0 else { throw failure }
        while flock(directory, LOCK_EX) != 0 {
            guard errno == EINTR else { throw failure }
        }
        if create {
            var url = base.appending(path: "Splack/\(folder)", directoryHint: .isDirectory)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            do { try url.setResourceValues(values) } catch { throw failure }
        }
        return try body(directory)
    }

    private static func read(_ kind: Kind, in directory: Int32) throws -> Data? {
        let descriptor = openat(directory, kind.rawValue, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(descriptor) }
        var info = stat()
        let limit = kind.maxBytes + 28  // nonce and tag
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try FileHandle(fileDescriptor: descriptor).read(upToCount: limit) ?? Data()
    }

    /// The old file stays until the new one is complete.
    private static func write(_ data: Data, _ kind: Kind, in directory: Int32) throws {
        let failure = Failure(text: "cannot save \(kind.rawValue) on this Mac")
        let temporary = temporaryName(kind)
        _ = unlinkat(directory, temporary, 0)  // from a run that was interrupted
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure }
        defer { close(descriptor) }
        do {
            try FileHandle(fileDescriptor: descriptor).write(contentsOf: data)
            guard fsync(descriptor) == 0, renameat(directory, temporary, directory, kind.rawValue) == 0 else { throw failure }
        } catch {
            _ = unlinkat(directory, temporary, 0)
            throw failure
        }
        _ = fsync(directory)
    }

    private static func removeFiles() throws {
        _ = try withDirectory(create: false) { directory in
            var failed = false
            for name in Kind.allCases.flatMap({ [$0.rawValue, temporaryName($0)] })
            where unlinkat(directory, name, 0) != 0 && errno != ENOENT { failed = true }
            if failed { throw Failure(text: "cannot remove saved drafts and history") }
        }
    }

    private static func temporaryName(_ kind: Kind) -> String { ".\(kind.rawValue).new" }
}

private extension Output {
    mutating func set(_ item: SavedState.Item, _ kind: SavedState.Kind) {
        setRevision(item.revision, kind)
        guard case .saved(let text, _) = item else { return }
        switch kind {
        case .drafts: savedDrafts = text
        case .history: savedHistory = text
        }
    }

    mutating func setRevision(_ revision: String, _ kind: SavedState.Kind) {
        switch kind {
        case .drafts: draftsRevision = revision
        case .history: historyRevision = revision
        }
    }
}
