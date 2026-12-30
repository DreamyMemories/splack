import AppKit
import Darwin
import Synchronization

/// The kernel's view of running programs. Names and bundle identifiers can be chosen by anyone.
enum Processes {
    static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
    }

    static func running(where matches: (String) -> Bool) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(Int(max(0, count))).filter { $0 != getpid() && path($0).map(matches) == true }
    }
}

/// Registered while the process is known to be the right one, so a reused process ID cannot confuse it.
struct ExitWatch: ~Copyable {
    private let queue: Int32

    init?(_ pid: pid_t) {
        queue = kqueue()
        guard queue >= 0 else { return nil }
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: NOTE_EXIT, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { return nil }
    }

    deinit { if queue >= 0 { close(queue) } }

    /// False if the process is still running after `seconds`.
    borrowing func wait(_ seconds: Int) -> Bool {
        var event = kevent()
        let deadline = Date.now.addingTimeInterval(TimeInterval(seconds))
        while true {
            let left = max(0, deadline.timeIntervalSinceNow)
            var time = timespec(tv_sec: Int(left), tv_nsec: Int((left - left.rounded(.down)) * 1e9))
            let count = kevent(queue, nil, 0, &event, 1, &time)
            if count > 0 { return event.fflags & NOTE_EXIT != 0 }
            if count == 0 || errno != EINTR { return false }
        }
    }
}

/// How the installer opens an app. Tests replace it, so they never register anything with macOS.
struct Launcher: Sendable {
    var open: @Sendable (URL) -> pid_t?
    var isRunning: @Sendable (pid_t) -> Bool

    /// The ordinary way to open an app, with every check macOS makes for one.
    static let workspace = Launcher(open: { app in
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        let opened = DispatchSemaphore(value: 0)
        let refused = Mutex(false)
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            refused.withLock { $0 = error != nil }
            opened.signal()
        }
        // The reply comes when the app checks in, or once it has exited. One that hangs sends none.
        _ = opened.wait(timeout: .now() + 60)
        if refused.withLock({ $0 }) { return nil }
        // Ask the kernel which program is running. The reply has -1 for an app that already exited.
        let program = app.appending(path: "Contents/MacOS/Splack").path
        for _ in 0..<10 {
            if let pid = Processes.running(where: { $0 == program }).first { return pid }
            usleep(100_000)
        }
        return nil
    }, isRunning: { $0 > 1 && (kill($0, 0) == 0 || errno == EPERM) })
}
