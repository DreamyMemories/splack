import Foundation

extension Launcher {
    /// Starts the program itself, so LaunchServices never hears about a test app.
    static let direct = Launcher(open: { app in
        let program = app.appending(path: "Contents/MacOS/Splack").path
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(program), nil]
        defer { free(argv[0]) }
        var pid: pid_t = 0
        return posix_spawn(&pid, program, nil, nil, &argv, environ) == 0 ? pid : nil
    }, isRunning: { waitpid($0, nil, WNOHANG) == 0 })
}
