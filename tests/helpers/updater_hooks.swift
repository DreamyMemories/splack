// Compiled into the test copy of the updater only. The real one has no way to change its key or folder.
#if UPDATER_TESTS
import Foundation

enum TestHooks {
    static func updater(_ app: URL) -> Updater {
        let fixture = URL(filePath: ProcessInfo.processInfo.environment["SPLACK_FIXTURE"]!)
        let key = try! String(contentsOf: fixture.appending(path: "key"), encoding: .utf8)
        var updater = Updater(app: app, keys: [key], base: fixture.appending(path: "support"))
        updater.launcher = .direct
        return updater
    }
}
#endif
