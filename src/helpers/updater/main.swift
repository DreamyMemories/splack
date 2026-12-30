// Checks for, downloads and installs signed Splack updates. Run by src/updates.blood.
//
//     updater status | check | download | automatic | reveal | install SHA256
//
// It has no access to accounts, the Keychain or messages. See docs/UPDATES.md.
import Foundation

/// The app this program is inside, from the kernel and without links.
func enclosingApp() throws -> URL {
    let failure = UpdateFailure("Open Splack from Applications to check for updates.")
    guard let path = Processes.path(getpid()), let real = realpath(path, nil) else { throw failure }
    defer { free(real) }
    let program = URL(filePath: String(cString: real))
    let folder = program.deletingLastPathComponent()
    let app = folder.deletingLastPathComponent().deletingLastPathComponent()
    guard folder.path.hasSuffix(".app/Contents/MacOS"), app.pathExtension == "app" else { throw failure }
    return URL(filePath: app.path, directoryHint: .notDirectory)
}

/// False if nobody is listening any more.
func send(_ output: Output) -> Bool {
    guard let data = try? JSONEncoder().encode(output) else { return false }
    return (try? FileHandle.standardOutput.write(contentsOf: data + Data("\n".utf8))) != nil
}

signal(SIGPIPE, SIG_IGN)
umask(0o077)
let arguments = Array(CommandLine.arguments.dropFirst())
var app = URL(filePath: "/")
do {
    app = try enclosingApp()
    #if UPDATER_TESTS
    let updater = TestHooks.updater(app)
    #else
    let updater = Updater(app: app, keys: ReleaseKey.pinned, base: .applicationSupportDirectory)
    #endif
    do {
        switch arguments.first {
        case "status" where arguments.count == 1: _ = send(try updater.status())
        case "check" where arguments.count == 1: _ = send(try updater.check())
        case "download" where arguments.count == 1: _ = send(try updater.download())
        case "automatic" where arguments.count == 1: _ = send(try updater.automatic())
        case "reveal" where arguments.count == 1: _ = send(try updater.reveal())
        case "install" where arguments.count == 2:
            // The finisher must hear from the app itself, not from something that borrowed its helper.
            let line = try Detached.firstLine(["finish", String(getppid()), arguments[1]])
            try FileHandle.standardOutput.write(contentsOf: line + Data("\n".utf8))
        case "finish":
            guard arguments.count == 3, let pid = pid_t(arguments[1]) else { throw UpdateFailure("Open Splack to install this update.") }
            try updater.finish(for: pid, expected: arguments[2]) { output in
                let sent = send(output)
                // Nobody reads anything after the reply. Replace the descriptor instead of closing it,
                // so that no file opened later can become standard output.
                let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
                return null >= 0 && dup2(null, STDOUT_FILENO) >= 0 && close(null) == 0 && sent
            }
        default:
            throw UpdateFailure("usage: updater status | check | download | automatic | reveal | install SHA256")
        }
    } catch {
        _ = send(updater.failed(error))
        exit(arguments.first == "finish" ? 0 : 1)
    }
} catch {
    _ = send(Output(error: (error as? UpdateFailure)?.text ?? "", configured: false))
    exit(1)
}
