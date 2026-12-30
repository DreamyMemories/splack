import Foundation

/// Enough to show a confirmed send before the next history read. The original
/// text stays with the app's request; writes never echo it to the terminal.
struct Receipt: Encodable, Sendable {
    let room: String
    let ts: String
    let thread: String
    let user: String
    let date: String
    let time: String
    var created = ""
}

/// Use the same local timestamps for new posts and history pages.
struct Clock {
    private let printer = DateFormatter()
    private let dayPrinter = DateFormatter()

    init(zone: TimeZone = .current) {
        for (formatter, format) in [(printer, "HH:mm"), (dayPrinter, "yyyy-MM-dd")] {
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            formatter.timeZone = zone
        }
    }

    func read(_ date: Date) -> (date: String, time: String) {
        (dayPrinter.string(from: date), printer.string(from: date))
    }
}
