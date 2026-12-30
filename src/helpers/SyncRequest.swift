import Foundation

/// What `sync` should look at, as JSON on stdin. The app decides the order and the budget; the helper
/// spends it in one process, so a pass costs one Keychain read and one connection.
struct SyncRequest: Decodable, Sendable {
    struct Room: Decodable, Sendable {
        var id: String
        var after: String  // the newest message already known
        var active: String  // Google's lastActiveTime when it was last read, or empty
    }
    struct Thread: Decodable, Sendable {
        var room: String
        var id: String
        var after: String
    }

    /// Messages up to here are old news. Empty on the first run, which sets the clock without reading history.
    var epoch = ""
    /// Every known conversation, most important first. At most `take` of them are read.
    var rooms: [Room] = []
    var take = 0
    /// Followed threads in the same way. Google needs none: its rooms include the replies.
    var threads: [Thread] = []
    var takeThreads = 0
    /// Slack only: look for new direct messages.
    var discover = false
    /// Search for mentions and direct messages on Slack, or unread messages on Google Chat.
    var hints = false

    private enum Key: CodingKey { case epoch, rooms, take, threads, takeThreads, discover, hints }

    init() {}
    /// Whatever the app leaves out keeps its default. A value of the wrong type is still an error.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        epoch = try values.decodeIfPresent(String.self, forKey: .epoch) ?? epoch
        rooms = try values.decodeIfPresent([Room].self, forKey: .rooms) ?? rooms
        take = try values.decodeIfPresent(Int.self, forKey: .take) ?? take
        threads = try values.decodeIfPresent([Thread].self, forKey: .threads) ?? threads
        takeThreads = try values.decodeIfPresent(Int.self, forKey: .takeThreads) ?? takeThreads
        discover = try values.decodeIfPresent(Bool.self, forKey: .discover) ?? discover
        hints = try values.decodeIfPresent(Bool.self, forKey: .hints) ?? hints
    }

    static let bytes = 1024 * 1024
    static let entries = 2_000

    static func read(_ input: FileHandle = .standardInput) -> SyncRequest? {
        // A single pipe read can end in the middle of the list of rooms.
        var data = Data()
        do {
            while let chunk = try input.read(upToCount: min(65_536, bytes + 1 - data.count)), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= bytes else { return nil }
            }
            return try JSONDecoder().decode(SyncRequest.self, from: data)
        } catch {
            return nil
        }
    }

    func isValid(room: (String) -> Bool, thread: (String, String) -> Bool, time: (String) -> Bool) -> Bool {
        rooms.count <= Self.entries && threads.count <= Self.entries
            && (0...20).contains(take) && (0...20).contains(takeThreads) && (epoch.isEmpty || time(epoch))
            && rooms.allSatisfy { room($0.id) && time($0.after) }
            && threads.allSatisfy { room($0.room) && thread($0.room, $0.id) && time($0.after) }
    }
}

/// The messages after a cursor in one conversation or thread, oldest first. An empty page still says
/// that it was checked.
struct SyncPage: Encodable, Sendable {
    var room: String
    var thread = ""
    var messages: [Message] = []
    var more = false  // some messages after the cursor are missing
    var gone = false  // no longer accessible
    var active: String?  // Google's lastActiveTime, to pass back next time
}

/// The Date header of an HTTP response.
func serverDate(_ header: String?) -> Date? {
    guard let header else { return nil }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(identifier: "GMT")
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return format.date(from: header)
}
