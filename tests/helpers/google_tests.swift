// Offline tests for Google Chat. HTTP is stubbed; only the sign-in callback uses a loopback socket.
// They never touch the Keychain, the real cache, google.json, a browser or the network.
//
// Run with sh scripts/test-helpers.sh.

#if GOOGLE_TESTS
final class Stub: URLProtocol, @unchecked Sendable {
    struct Call {
        var url: URLComponents; var method: String; var body: Data; var authorization: String?; var type: String?
    }
    typealias Answer = (status: Int, json: String)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [Call] = []
    nonisolated(unsafe) private static var handler: (Call) -> Answer? = { _ in nil }
    nonisolated(unsafe) private static var finished: [String] = []
    /// Seconds before the answer arrives. Zero answers at once.
    nonisolated(unsafe) static var latency: (Call) -> TimeInterval = { _ in 0 }

    /// Further headers of every answer.
    nonisolated(unsafe) static var headers: [String: String] = [:]

    /// Paths in the order they were answered, with "?more" after later pages.
    static var answered: [String] { lock.withLock { finished } }
    static var calls: [Call] { lock.withLock { recorded } }
    /// Answered message reads. Like `callNumber`, for use inside a handler.
    static var answeredMessages: Int { finished.count { $0.hasSuffix("/messages") } }
    /// For use inside a handler, where the lock is already held.
    static var callNumber: Int { recorded.count }
    /// Returning nil simulates a dropped connection.
    static func answer(_ new: @escaping (Call) -> Answer?) { lock.withLock { recorded = []; finished = []; handler = new } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let call = Call(
            url: URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!, method: request.httpMethod!,
            body: body, authorization: request.value(forHTTPHeaderField: "Authorization"),
            type: request.value(forHTTPHeaderField: "Content-Type"))
        let answer = Self.lock.withLock { Self.recorded.append(call); return Self.handler(call) }
        let delay = Self.latency(call)
        guard delay > 0 else { return respond(call, answer) }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.respond(call, answer) }
    }
    private func respond(_ call: Call, _ answer: Answer?) {
        Self.lock.withLock { Self.finished.append(call.url.path + (call.query("pageToken") == nil ? "" : "?more")) }
        guard let answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil,
            headerFields: ["Content-Type": answer.json.hasPrefix("<") ? "text/html" : "application/octet-stream"].merging(Self.headers) { $1 })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let payload = answer.json.hasPrefix("base64:") ? Data(base64Encoded: String(answer.json.dropFirst(7)))! : Data(answer.json.utf8)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension Stub.Call {
    func query(_ name: String) -> String? { url.queryItems?.first { $0.name == name }?.value }
    var json: NSDictionary { (try? JSONSerialization.jsonObject(with: body)) as? NSDictionary ?? [:] }
}

nonisolated(unsafe) var failures = 0
func check(_ condition: Bool, _ what: String, line: Int = #line) {
    if !condition { failures += 1; print("FAIL (test line \(line)): \(what)") }
}
func error(_ body: () throws -> Void) -> String {
    do { try body(); return "" } catch { return describe(error) }
}

let me = "users/1"
let api = Client(token: "secret-token", protocols: [Stub.self])
func message(_ id: String, _ thread: String, from: String = "2", reply: Bool = false, extra: String = "") -> String {
    """
    {"name":"spaces/A/messages/\(id)","sender":{"name":"users/\(from)","displayName":"User \(from)","type":"HUMAN"},
    "createTime":"2026-01-02T09:05:06.123456Z","text":"text \(id)","thread":{"name":"spaces/A/threads/\(thread)"}
    \(reply ? ",\"threadReply\":true" : "")\(extra)}
    """
}

// Arguments
for good in [["reply", "spaces/A", "spaces/A/threads/T.1"], ["replies", "spaces/A", "spaces/A/threads/T"],
             ["edit", "spaces/A", "spaces/A/messages/M.M"], ["delete", "spaces/A", "spaces/A/messages/M.M"],
             ["upload", "spaces/A"], ["upload", "spaces/A", "spaces/A/threads/T"],
             ["download", "spaces/A/messages/M.M/attachments/AAT=="],
             ["preview", "spaces/A/messages/M.M/attachments/AAT=="],
             ["react", "spaces/A", "spaces/A/messages/M", "👍🏽"], ["unreact", "spaces/A", "spaces/A/messages/M", ":cat-jam:"]] {
    check((try? Command(good)) != nil, "accepts \(good)")
}
for bad in [["history", "spaces/A/../B"], ["history", "spaces/A?x"], ["replies", "spaces/A", "spaces/B/threads/T"],
            ["reply", "spaces/A"], ["replies", "spaces/A", "spaces/A/threads/T OR x"], ["huddle", "spaces/A"], [],
            ["upload", "spaces/A", "spaces/B/threads/T"], ["download", "spaces/A/messages/M"], ["download", "/etc/passwd"],
            ["download", "spaces/A/messages/../attachments/F"], ["download", "spaces/A/messages/M/attachments/a/b"],
            ["preview", "spaces/A/messages/../attachments/F"], ["preview", "https://untrusted.example"],
            ["edit", "spaces/A", "spaces/B/messages/M"], ["delete", "spaces/A", "spaces/A/messages/M/../N"],
            ["delete", "spaces/A", "spaces/A/threads/T"], ["react", "spaces/A", "spaces/A/messages/M", "a b"],
            ["react", "spaces/A", "spaces/A/messages/M", "👍👎"], ["react", "spaces/A", "spaces/A/messages/M", ""]] {
    check((try? Command(bad)) == nil, "rejects \(bad)")
}
check(parseEmoji("thumbsup")?.unicode == "👍" && parseEmoji(":+1:")?.unicode == "👍", "shortcodes")
check(parseEmoji("❤")?.key == parseEmoji("heart")?.key, "variation selectors do not matter")
for emoji in ["👩‍👩‍👧", "🇬🇧", "1️⃣", "🥳"] { check(parseEmoji(emoji)?.unicode == emoji, "emoji \(emoji)") }
check(parseEmoji("cat")?.customEmoji?.emojiName == "cat" && parseEmoji("é") == nil && parseEmoji("7") == nil, "names")

for good in ["spaces/A", "spaces/az_AZ-09", "spaces/" + String(repeating: "a", count: 128)] {
    check(isSpace(good), "space ID \(good)")
}
for bad in ["", "spaces", "spaces/", "Spaces/A", "xspaces/A", "spaces/A/", "spaces/A/B", "spaces/..", "spaces/A?x", "spaces/A\n",
            "spaces/é", "spaces/A\u{301}", "spaces/\u{212A}", "spaces/A@", "spaces/[", "spaces/`", "spaces/{", "spaces/:",
            "spaces/" + String(repeating: "a", count: 129)] {
    check(!isSpace(bad), "not a space ID \(bad)")
}

// List: names, ordering, group chats, pagination, cache
var cache = Cache(account: me)
Stub.answer { call in
    switch call.url.path {
    case "/v1/spaces" where call.query("pageToken") == nil:
        return (200, #"{"spaces":[{"name":"spaces/Z","spaceType":"SPACE","displayName":"zoo"},{"name":"spaces/D","spaceType":"DIRECT_MESSAGE"},{"name":"spaces/X","spaceType":"DIRECT_MESSAGE"}],"nextPageToken":"p+2"}"#)
    case "/v1/spaces":
        return (200, #"{"spaces":[{"name":"spaces/G","spaceType":"GROUP_CHAT"},{"name":"spaces/N","spaceType":"GROUP_CHAT","displayName":"Lunch"},{"name":"spaces/S","spaceType":"SPACE","displayName":"alpha"}]}"#)
    case "/v1/spaces/D/members":
        return (200, #"{"memberships":[{"member":{"name":"users/1","displayName":"Me","type":"HUMAN"}},{"member":{"name":"users/2","displayName":"Bea","type":"HUMAN"}}]}"#)
    case "/v1/spaces/G/members":
        return (200, #"{"memberships":[{"member":{"name":"users/3","displayName":"Cy"}},{"member":{"name":"users/1"}},{"member":{"name":"users/2","displayName":"Bea"}},{"member":{"name":"users/9","type":"HUMAN"}}]}"#)
    default:
        return (403, #"{"error":{"code":403,"message":"private detail","status":"PERMISSION_DENIED"}}"#)
    }
}
var result = await list(me: me, unread: false, client: api, cache: &cache)
check(result.account?.count == 32 && result.account?.allSatisfy(\.isHexDigit) == true, "stable account preference key")
if let key = result.account {
    let request = try AccountCommand(["--account=" + key, "send", "spaces/A", "--mentions="])
    check(request.arguments == ["send", "spaces/A", "--mentions="], "account binding keeps the mention policy")
    try request.check(accountKey(me))
    let refresh = try AccountCommand(["--account=" + key, "list", "--refresh"])
    check(refresh.account == key && refresh.arguments == ["list", "--refresh"], "refresh stays tied to the open account")
    for other in ["users/2", "users/", "", "users/me"] {
        do {
            try request.check(accountKey(other))
            check(false, "a changed or unconfirmed Google identity cannot send")
        } catch is AccountCommand.Changed {}
    }
    check(try AccountCommand(["--account=" + key, "list"]).account == key, "so is the full list that follows a resumed one")
    check((try? AccountCommand(["--account=" + key, "list", "--resume"])) == nil, "resuming finds out whose account it is")
    for command in ["unlock", "login", "logout", "setup"] {
        check((try? AccountCommand(["--account=" + key, command])) == nil, "account flag excluded on \(command)")
    }
}
check(result.error.isEmpty, "list error: \(result.error)")
check(result.rooms.map(\.name) == ["alpha", "zoo", "Bea", "Bea, Cy, +1", "Direct message", "Lunch"], "names \(result.rooms.map(\.name))")
check(result.rooms.map(\.dm) == [false, false, true, true, true, true], "spaces are not dm, group chats are")
check(result.rooms.map(\.group) == [false, false, false, true, false, true], "group chats")
check(result.rooms.map(\.user) == ["", "", "users/2", "", "", ""], "the other person, only in one-to-one messages")
check(otherPerson([User(name: me), User(name: "users/8", type: "BOT")], me: me).isEmpty, "Chat apps are not people")
check(Stub.calls.contains { $0.query("pageToken") == "p+2" }, "page token survives encoding")
check(Stub.calls.allSatisfy { $0.authorization == "Bearer secret-token" }, "bearer token")
check(Stub.calls.count == 5, "one lookup per unnamed conversation")
_ = await list(me: me, unread: false, client: api, cache: &cache)
check(Stub.calls.count == 5 + 3, "cached names are not looked up again")  // two pages, and spaces/X
cache.rooms["spaces/D"]!.at = .distantPast
Stub.answer { $0.url.path == "/v1/spaces" ? (200, #"{"spaces":[{"name":"spaces/D","spaceType":"DIRECT_MESSAGE"}]}"#) : nil }
result = await list(me: me, unread: false, client: api, cache: &cache)
check(result.rooms.first?.name == "Bea" && result.error.contains("connection lost"), "stale name kept on failure")
check(roomName([User(name: me, displayName: "Me")], me: me, cache: cache) == "Me (you)", "notes to self")
for other in ["spaces/A", "invalid"] {
    Stub.answer { _ in (200, #"{"spaces":[{"name":"spaces/A","spaceType":"SPACE"},{"name":"\#(other)"}]}"#) }
    let partial = await list(me: me, client: api, cache: &cache)
    check(partial.rooms.map(\.id) == ["spaces/A"] && !partial.error.isEmpty, "a repeated or malformed space makes the list incomplete")
}
for last in [#"{"error":"unexpected"}"#, #"{"spaces":null}"#, #"{"spaces":[],"nextPageToken":null}"#] {
    Stub.answer { call in
        (200, call.query("pageToken") == nil ? #"{"spaces":[{"name":"spaces/A"}],"nextPageToken":"n"}"# : last)
    }
    let partial = await list(me: me, client: api, cache: &cache)
    check(partial.rooms.map(\.id) == ["spaces/A"] && partial.error.contains("unexpected response") && Stub.calls.count == 2,
          "a malformed second page is not a complete conversation list")
}
Stub.answer { _ in (200, #"{"spaces":[{"name":"spaces/A","spaceType":"SPACE"}],"nextPageToken":"loop"}"#) }
result = await list(me: me, client: api, cache: &cache)
check(result.rooms.map(\.id) == ["spaces/A"] && result.roomsTruncated == true && !result.error.isEmpty && Stub.calls.count == 2,
      "a repeated page token ends the list and keeps the usable rooms once")

// Unread
func space(_ id: String, _ active: String) -> String {
    #"{"name":"spaces/\#(id)","spaceType":"SPACE","displayName":"\#(id)","lastActiveTime":"2026-01-02T\#(active)Z"}"#
}
var activity = ["R": "09:00:00.5", "N": "09:00:00.5", "O": "09:00:01", "T": "09:00:01", "M": "09:00:01", "V": "09:00:01"]
var lastRead = "09:00:00.500123"
let unreadServer: (Stub.Call) -> Stub.Answer? = { call in
    let path = call.url.path
    if path == "/v1/spaces" { return (200, #"{"spaces":["# + activity.map { space($0.key, $0.value) }.joined(separator: ",") + "]}") }
    if path == "/v1/users/me/spaces/N/spaceReadState" { return (200, "{}") }
    if path == "/v1/users/me/spaces/V/spaceReadState" { return (403, #"{"error":{"status":"PERMISSION_DENIED"}}"#) }
    if path.hasSuffix("/spaceReadState") { return (200, #"{"lastReadTime":"2026-01-02T\#(lastRead)Z"}"#) }
    let toMe = #","annotations":[{"userMention":{"user":{"name":"users/1"}}}]"#
    switch path {
    case "/v1/spaces/N/messages": return (200, #"{"messages":[{"sender":{"name":"users/2"}}]}"#)
    case "/v1/spaces/O/messages": return (200, #"{"messages":[{"sender":{"name":"users/1"}}]}"#)
    case "/v1/spaces/T/messages": return (200, #"{"messages":[{"sender":{"name":"users/2"},"threadReply":true}]}"#)
    default: return (200, #"{"messages":[{"sender":{"name":"users/2"},"threadReply":true\#(toMe)}]}"#)
    }
}
@MainActor func unreadRooms() async -> Set<String> {
    var local = cache
    let output = await list(me: me, client: api, cache: &local)
    cache = local
    check(output.error.isEmpty, "unread error: \(output.error)")
    return Set(output.rooms.filter(\.unread).map(\.name))
}
Stub.answer(unreadServer)
var unreadNames = await unreadRooms()
check(unreadNames == ["N", "M"], "unread: never read, and mentioned in a thread; not read, own, thread or unavailable: \(unreadNames)")
check(Stub.calls.count == 1 + 6 + 4, "read state for each, messages only past the read position")
check(Stub.calls.contains { $0.query("filter") == #"createTime > "2026-01-02T09:00:00.500123Z""# }, "unread filter")
Stub.answer(unreadServer)
unreadNames = await unreadRooms()
check(unreadNames == ["N", "M"] && Stub.calls.count == 1 + 2, "only unread conversations are checked again")
lastRead = "09:00:01"
activity["R"] = "09:00:02"
Stub.answer(unreadServer)
unreadNames = await unreadRooms()
check(unreadNames == ["N", "R"], "reading clears unread, activity sets it: \(unreadNames)")
Stub.answer(unreadServer)
result = await list(me: me, unread: false, client: api, cache: &cache)
check(Stub.calls.count == 1 && !result.rooms.contains(where: \.unread), "no lookups without the permission")

// Refresh: few lookups, and rooms that stay unread never keep new activity waiting
check((try? Command(["list", "--refresh"])) != nil && (try? Command(["list", "--all"])) == nil, "refresh option")
do {
    let old = (0..<150).map { (name: "O\($0)", active: "10:00:00") }, new = (0..<40).map { (name: "W\($0)", active: "09:30:00") }
    let direct = (0..<25).map { #"{"name":"spaces/D\#($0)","spaceType":"DIRECT_MESSAGE"}"# }
    var local = Cache(account: me)
    for room in old {
        local.unread["spaces/" + room.name] = Cache.Unread(active: "2026-01-02T10:00:00.000", read: "2026-01-02T09:00:00.000", unread: true)
    }
    Stub.answer { call in
        if call.url.path == "/v1/spaces" { return (200, #"{"spaces":["# + ((old + new).map { space($0.name, $0.active) } + direct).joined(separator: ",") + "]}") }
        if call.url.path.hasSuffix("/spaceReadState") { return (200, #"{"lastReadTime":"2026-01-02T09:00:00Z"}"#) }
        return (200, "{}")
    }
    let output = await list(me: me, .refresh, client: api, cache: &local)
    let states = Stub.calls.filter { $0.url.path.hasSuffix("/spaceReadState") }.map(\.url.path)
    check(states.count == Limit.refreshUnreadLookups && states.allSatisfy { $0.contains("/W") }, "new activity first: \(states.count)")
    check(Stub.calls.count == 1 + Limit.refreshMemberLookups + 2 * Limit.refreshUnreadLookups, "refresh cost: \(Stub.calls.count)")
    check(output.error.isEmpty && output.rooms.filter(\.unread).count == old.count, "unchecked rooms keep their state")
    check(output.rooms.first { $0.id == "spaces/W0" }?.active == "2026-01-02T09:30:00.000", "activity is reported")
    _ = await list(me: me, .refresh, client: api, cache: &local)
    check(new.allSatisfy { local.unread["spaces/" + $0.name] != nil }, "the rest follow next time")
}

// Resume: the rooms and any unknown names are fetched, and the rest is remembered
check((try? Command(["list", "--resume"])) != nil && (try? Command(["list", ""])) == nil, "resume option")
do {
    var local = Cache(account: me)
    local.unread["spaces/A"] = Cache.Unread(active: "2026-01-02T09:00:00.000", read: "", unread: true)
    local.unread["spaces/GONE"] = local.unread["spaces/A"]
    local.rooms["spaces/OLD"] = Cache.Entry(name: "Old name", user: "users/2", at: .distantPast)
    local.rooms["spaces/GONE"] = Cache.Entry(name: "Left", user: "users/3", at: Date())
    let direct = (["OLD"] + (0..<25).map { "D\($0)" }).map { #"{"name":"spaces/\#($0)","spaceType":"DIRECT_MESSAGE"}"# }
    let server: (Stub.Call) -> Stub.Answer? = { call in
        if call.url.path == "/v1/spaces" { return (200, #"{"spaces":["# + ([space("A", "10:00:00"), space("B", "10:00:00")] + direct).joined(separator: ",") + "]}") }
        if call.url.path.hasSuffix("/members") { return (200, #"{"memberships":[{"member":{"name":"users/2","displayName":"Bea"}}]}"#) }
        return (200, call.url.path.hasSuffix("/messages") ? #"{"messages":[{"sender":{"name":"users/2"}}]}"# : "{}")
    }
    Stub.answer(server)
    var output = await list(me: me, .resume, client: api, cache: &local)
    check(Stub.calls.count == 1 + 25 && Stub.calls.allSatisfy { !$0.url.path.hasSuffix("/spaceReadState") }, "resume cost: \(Stub.calls.count)")
    check(output.rooms.filter(\.unread).map(\.id) == ["spaces/A"], "remembered unread states")
    check(!output.rooms.contains { $0.id == "spaces/GONE" }, "a remembered room is never shown without access")
    check(output.rooms.first { $0.id == "spaces/OLD" }?.name == "Old name" && output.rooms.filter { $0.name == "Bea" }.count == 25, "every unknown name is found")
    Stub.answer(server)
    output = await list(me: me, client: api, cache: &local)
    check(output.rooms.filter(\.unread).map(\.id) == ["spaces/A", "spaces/B"] && !output.rooms.contains { $0.name == "Old name" }, "the full list catches up")
    Stub.answer { _ in nil }
    output = await list(me: me, .resume, client: api, cache: &local)
    check(output.rooms.isEmpty && !output.error.isEmpty, "nothing is shown without an answer")
}

// History: replies are folded into exact counts across pages
let rich = #","annotations":[{"type":"USER_MENTION","userMention":{"user":{"name":"users/1"}}}],"emojiReactionSummaries":[{"emoji":{"unicode":"👍"},"reactionCount":2},{"emoji":{"unicode":"🥳"},"reactionCount":1},{"emoji":{"customEmoji":{"emojiName":":cat:"}},"reactionCount":3}],"attachment":[{"contentName":"a.pdf"}]"#
let everyone = #","annotations":[{"userMention":{"user":{"name":"users/all"}}}]"#
let historyServer: (Stub.Call) -> Stub.Answer? = { call in
    if call.url.path == "/v1/spaces/A/messages/1/reactions" {
        return (200, #"{"reactions":[{"name":"spaces/A/messages/1/reactions/r","emoji":{"unicode":"👍"}},{"emoji":{"customEmoji":{"emojiName":":cat:"}}}]}"#)
    }
    return call.query("pageToken") == nil
        ? (200, #"{"messages":["# + [message("4", "T", reply: true), message("3", "U", from: "1", extra: everyone), message("2", "T", reply: true)].joined(separator: ",") + #"],"nextPageToken":"n"}"#)
        : (200, #"{"messages":["# + message("1", "T", extra: rich) + "]}")
}
Stub.answer(historyServer)
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.messages.map(\.ts) == ["spaces/A/messages/1", "spaces/A/messages/3"], "top level only, oldest first")
let first = result.messages[0]
check(first.created == "2026-01-02T09:05:06.123", "the message keeps the timestamp used to order threads")
check(first.replies == 2 && result.messages[1].replies == 0, "reply counts")
check(first.thread == "spaces/A/threads/T" && first.author == "User 2" && !first.mine && first.mentioned && first.personal == true, "message fields")
check(result.messages[1].mine && !result.messages[1].mentioned && result.messages[1].personal == nil, "own messages never mention me")
check(first.reactions.map(\.name) == ["thumbsup", "🥳", "cat"] && first.reactions.map(\.count) == [2, 1, 3], "reactions")
check(first.reactions.map(\.glyph) == ["👍", "🥳", ""] && first.reactions.map(\.mine) == [true, false, true], "own reactions")
check(Stub.calls.last?.query("filter") == #"user.name = "users/1""#, "reaction filter")
check(first.user == "users/2" && first.participating && result.messages[1].participating, "user and participation")
Stub.answer(historyServer)
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(Stub.calls.count == 2 && result.messages[0].reactions[0].mine, "own reactions are cached until they change")
check(first.text == "text 1\n[file: a.pdf]", "attachment text")
check(Stub.calls[0].query("orderBy") == "createTime DESC" && Stub.calls[0].query("filter") == nil, "history query")
check(cache.users["users/2"] == "User 2", "sender names are cached")
let keys = try JSONSerialization.jsonObject(with: encode(result)) as! [String: Any]
check(Set(keys.keys) == ["error", "rooms", "messages", "active", "googleReplies"] && result.active == "2026-01-02T09:05:06.123", "envelope")
check(Set((keys["messages"] as! [[String: Any]])[0].keys)
    == ["ts", "created", "createTime", "thread", "author", "time", "text", "reactions", "replies", "mine", "mentioned", "user", "participating", "date", "files", "personal"], "message keys")

// "@all" mentions you, but not by name.
do {
    let me1 = #"{"userMention":{"user":{"name":"users/1"}}}"#
    let all = #"{"userMention":{"user":{"name":"users/all"}}}"#
    let bea = #"{"userMention":{"user":{"name":"users/12"}}}"#
    let raw = [all, me1, all + "," + me1, bea].enumerated().map { message("P\($0.offset)", "P\($0.offset)", extra: #","annotations":[\#($0.element)]"#) }
    let decoded = try JSONDecoder().decode([RawMessage].self, from: Data(("[" + raw.joined(separator: ",") + "]").utf8))
    let shown = render(decoded, threads: [:], me: me, cache: &cache)
    check(shown.map(\.mentioned) == [true, true, true, false] && shown.map(\.personal) == [nil, true, true, nil], "a mention of everyone is not personal")
}

// Older roots can have replies newer than the boundary, even on another API page.
do {
    let stamp = "2026-01-02T09:05:06.123456789Z"
    let rows = (1...81).reversed().map { message("\($0)", "T\($0)").replacingOccurrences(of: "123456Z", with: "123456789Z") }
    let recent = message("R", "T41", from: "1", reply: true).replacingOccurrences(of: "09:05:", with: "10:05:")
    let server: (Stub.Call) -> Stub.Answer? = { call in
        let first = call.query("pageToken") == nil
        let items = first ? [recent] + rows.prefix(40) : [recent] + rows.dropFirst(40)
        return (200, #"{"messages":["# + items.joined(separator: ",") + (first ? #"],"nextPageToken":"more"}"# : "]}"))
    }
    var local = Cache(account: me)
    Stub.answer(server)
    var page = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(page.messages.count == 40 && page.hasMore == true && page.messages.first?.createTime == stamp, "exact history cursor")
    for start in [2, 1] {
        let first = page.messages[0]
        let command = try Command(["history", "spaces/A", "--before=\(first.createTime!),\(first.ts)"])
        page = try await perform(command, text: "", me: me, unread: false, client: api, cache: &local)
        check(page.error.isEmpty && page.messages.map(\.ts) == (start...(start == 2 ? 41 : 1)).map { "spaces/A/messages/\($0)" },
              "equal timestamps keep every root in order")
        check((page.hasMore == true) == (start == 2) && page.active == "2026-01-02T10:05:06.123", "more and latest activity")
        if start == 2 {
            check(page.messages.last?.replies == 1 && page.messages.last?.participating == true, "newer reply counted once")
        }
    }
    let id = "spaces/A/messages/42"
    for bad in [stamp, "\(stamp),spaces/B/messages/42", "\(stamp),\(id)/x", "\(stamp) OR x,\(id)",
                "2026-01-02T09:05:06.1234567890Z,\(id)", "2026-13-02T09:05:06Z,\(id)"] {
        check((try? Command(["history", "spaces/A", "--before=" + bad])) == nil, "bad cursor \(bad)")
    }
    let stale = await history(room: "spaces/A", before: "2026-01-02T09:05:06.123Z,\(id)", me: me, client: api, cache: &local)
    check(!stale.error.isEmpty && stale.messages.isEmpty, "rounded or changed boundary never joins another page")
    Stub.answer { call in call.query("pageToken") == nil ? server(call) : (429, "{}") }
    let failed = await history(room: "spaces/A", before: "\(stamp),\(id)", me: me, client: api, cache: &local)
    check(failed.error.hasPrefix("rate limited") && failed.messages.isEmpty, "failed page can be retried")
    Stub.answer { _ in (200, #"{"nextPageToken":"more"}"#) }
    let bounded = await history(room: "spaces/A", before: "\(stamp),\(id)", me: me, client: api, cache: &local)
    check(Stub.calls.count == Limit.messagePages && !bounded.error.isEmpty && bounded.messages.isEmpty, "bounded scan")
}

// The newest replies come along with the threads they belong to, without any further request.
do {
    func at(_ minute: Int, _ thread: String, reply: Bool = true, text: String = "", extra: String = "") -> String {
        let row = message("\(minute)", thread, reply: reply, extra: extra)
            .replacingOccurrences(of: "09:05:", with: String(format: "%02d:%02d:", 10 + minute / 60, minute % 60))
        return text.isEmpty ? row : row.replacingOccurrences(of: "text \(minute)", with: text)
    }
    func serve(_ first: [String], _ second: [String]? = nil) {
        Stub.answer { call in
            guard call.url.path == "/v1/spaces/A/messages" else { return (500, "{}") }
            let rows = call.query("pageToken") == nil ? first : second ?? []
            return (200, #"{"messages":["# + rows.joined(separator: ",") + (call.query("pageToken") == nil && second != nil ? #"],"nextPageToken":"n"}"# : "]}"))
        }
    }
    func ids(_ output: Output) -> [String] { (output.googleReplies ?? []).map { String($0.ts.dropFirst("spaces/A/messages/".count)) } }
    var local = Cache(account: me)

    // Nobody here takes part. T has six replies over two pages; GONE's first message is out of reach.
    let file = #","lastUpdateTime":"2026-01-02T12:00:00Z","attachment":[{"name":"spaces/A/messages/59/attachments/F","contentName":"a.png","contentType":"image/png","source":"UPLOADED_CONTENT","attachmentDataRef":{"resourceName":"r"}},{"name":"spaces/A/messages/58/attachments/F","contentName":"b.png","source":"UPLOADED_CONTENT","attachmentDataRef":{"resourceName":"r"}}],"emojiReactionSummaries":[{"emoji":{"unicode":"👍"},"reactionCount":1}]"#
    serve([at(59, "T", extra: file), at(58, "U"), at(57, "GONE"), at(56, "T"), at(55, "T")],
          [at(55, "T"), at(54, "T"), at(53, "T"), at(52, "T"), at(3, "V", reply: false), at(2, "U", reply: false), at(1, "T", reply: false)])
    var output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(Stub.calls.count == 2 && output.error.isEmpty, "no requests for replies or their reactions")
    check(ids(output) == ["54", "55", "56", "58", "59"], "the last four of a thread, oldest first, only under returned messages")
    check(output.messages.map(\.replies) == [6, 1, 0] && output.messages.allSatisfy { !$0.participating }, "counts and participation are unchanged")
    let last = output.googleReplies!.last!
    check(last.reply == true && last.edited == true && last.author == "User 2" && last.thread == "spaces/A/threads/T"
        && last.replies == 0 && !last.participating && last.created == "2026-01-02T10:59:06.123", "whole identity and state")
    check(last.files.map(\.id) == ["spaces/A/messages/59/attachments/F"], "only the reply's own files")
    check(output.active == "2026-01-02T10:59:06.123", "activity still includes replies")
    let direct = await { () -> [Message] in
        Stub.answer { _ in (200, #"{"messages":["# + at(56, "T") + "]}") }
        return await replies(room: "spaces/A", thread: "spaces/A/threads/T", me: me, client: api, cache: &local).messages
    }()
    check(try encode(Output(messages: direct)) == encode(Output(messages: output.googleReplies!.filter { $0.ts.hasSuffix("/56") })),
          "the same reply that `replies` returns")

    // At most 24, the newest ones.
    let roots = (1...8).reversed().map { at($0, "T\($0)", reply: false) }
    serve((10..<50).reversed().map { at($0, "T\($0 % 8 + 1)") } + roots)
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(ids(output) == (26..<50).map(String.init), "at most 24 replies")

    // Long replies are left out whole, and nothing older of that thread stands in for them.
    let long = String(repeating: "x", count: 7_900)
    serve((25..<32).reversed().map { at($0, $0 > 27 ? "T1" : "T2", text: long) }
        + [at(24, "T3", text: long), at(23, "T3"), at(22, "T4")] + roots)
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    let size = (output.googleReplies ?? []).reduce(0) { $0 + (try! JSONEncoder().encode($1).count) }
    check(size <= Limit.recentRepliesBytes && ids(output) == (["22"] + (25..<32).map(String.init))
        && output.googleReplies!.dropFirst().allSatisfy { $0.text == long }, "whole replies within the byte limit")

    // Not with older pages, without replies, or from another space.
    serve([at(9, "T1")] + roots)
    output = await history(room: "spaces/A", before: "2026-01-02T10:08:06.123456Z,spaces/A/messages/8", me: me, client: api, cache: &local)
    check(output.error.isEmpty && output.messages.count == 7 && output.googleReplies == nil, "older pages carry none")
    serve(roots)
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(output.googleReplies == nil, "no replies, no key")
    for foreign in [at(9, "T1").replacingOccurrences(of: "spaces/A/messages", with: "spaces/B/messages"),
                    at(9, "T1").replacingOccurrences(of: "spaces/A/threads", with: "spaces/B/threads")] {
        serve([foreign] + roots)
        output = await history(room: "spaces/A", me: me, client: api, cache: &local)
        check(!output.error.isEmpty && output.googleReplies == nil, "a foreign reply rejects the page")
    }
}

// Reactions on the first page are looked up while later pages load. The requests and the result stay the same.
do {
    let page = "/v1/spaces/A/messages", more = page + "?more"
    func reacted(_ id: Int, _ thread: String = "T") -> String {
        message("\(id)", thread, extra: #","emojiReactionSummaries":[{"emoji":{"unicode":"👍"},"reactionCount":1}]"#)
    }
    /// The first page has messages 100, 99 and so on; the second has 50 and 49.
    func server(_ count: Int, second: Stub.Answer? = (200, #"{"messages":[\#(reacted(50)),\#(reacted(49))]}"#), reactions: Stub.Answer = (200, #"{"reactions":[{"emoji":{"unicode":"👍"}}]}"#)) -> (Stub.Call) -> Stub.Answer? {
        { call in
            if call.url.path.hasSuffix("/reactions") { return reactions }
            guard call.query("pageToken") == nil else { return second }
            return (200, #"{"messages":["# + (0..<count).map { reacted(100 - $0) }.joined(separator: ",") + #"],"nextPageToken":"n"}"#)
        }
    }
    func lookups() -> [String] { Stub.calls.map(\.url.path).filter { $0.hasSuffix("/reactions") } }
    func names(_ ids: some Sequence<Int>) -> Set<String> { Set(ids.map { "\(page)/\($0)/reactions" }) }
    Stub.latency = { $0.query("pageToken") == nil ? 0 : 0.3 }

    var local = Cache(account: me)
    Stub.answer(server(3))
    var output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(Stub.answered.firstIndex(of: more) == 4, "the first page's reactions do not wait for the second: \(Stub.answered)")
    check(Set(lookups()) == names([100, 99, 98, 50, 49]) && lookups().count == 5 && Stub.calls.count == 7, "each message once: \(lookups())")
    check(output.error.isEmpty && output.messages.count == 5 && output.messages.allSatisfy { $0.reactions.first?.mine == true }, "own reactions from both pages")

    local = Cache(account: me)
    Stub.answer(server(12))
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(Set(lookups()) == names(91...100) && lookups().count == Limit.reactionLookups, "still the ten newest: \(lookups())")
    check(Stub.answered.firstIndex(of: more) == 1 + Limit.earlyReactionLookups, "few enough beside the pages: \(Stub.answered)")
    check(output.messages.filter { $0.reactions.first?.mine == true }.count == Limit.reactionLookups, "the rest follow on a later run")

    local = Cache(account: me)
    Stub.answer(server(3, second: nil))
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(output.error.contains("connection lost") && output.messages.count == 3 && output.messages.allSatisfy { $0.reactions.first?.mine == true },
          "a failed second page keeps the first and its reactions")

    local = Cache(account: me)
    Stub.answer(server(3, reactions: (429, "{}")))
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(output.error.isEmpty && output.messages.count == 5 && local.reactions.isEmpty, "messages survive a rate limit on reactions")
    check(Set(lookups()) == names([100, 99, 98]) && lookups().count == 3, "and no lookups follow it: \(lookups())")
    Stub.latency = { _ in 0 }
    Stub.answer(server(3))
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(output.messages.count == 5 && lookups().isEmpty, "refreshing during a reactions limit reads only messages")
    local.reactionsAfter = .distantPast
    Stub.answer(server(3))
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(output.error.isEmpty && lookups().count == 5, "reactions return when the wait ends")
    for thread in [false, true] {
        local = Cache(account: me)
        Stub.answer(server(12, second: (429, "{}")))
        output = thread ? await replies(room: "spaces/A", thread: "spaces/A/threads/T", me: me, client: api, cache: &local)
            : await history(room: "spaces/A", me: me, client: api, cache: &local)
        check(output.error.hasPrefix("rate limited") && output.messages.count == 12 &&
            lookups().count <= (thread ? 0 : Limit.earlyReactionLookups), "a failed page starts no further reaction lookups")
    }
}

@MainActor func participation(_ replyFrom: String, _ extra: String = "") async -> [Bool] {
    Stub.answer { _ in (200, #"{"messages":["# + [message("2", "T", from: replyFrom, reply: true, extra: extra), message("1", "T", from: "3")].joined(separator: ",") + "]}") }
    var local = cache
    let output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    cache = local
    return output.messages.map(\.participating)
}
var took = await participation("1"); check(took == [true], "my reply")
took = await participation("2"); check(took == [false], "someone else's reply")
took = await participation("2", rich); check(took == [true], "mentioned in a reply")
took = await participation("2", everyone); check(took == [false], "@all does not make a thread mine")
let encoded = try encode(result)
check(encoded.firstIndex(of: 0x0A) == encoded.count - 1, "one line of output")

Stub.answer { _ in
    (200, #"{"messages":["# + message("1", "T", extra: #","lastUpdateTime":"2026-01-03T09:05:06Z""#) + "]}")
}
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.messages.first?.edited == true && first.edited == nil && Stub.calls[0].query("fields")?.contains("lastUpdateTime") == true,
      "only user-edited messages get an edited marker")

let styled = message("S", "SS", from: "1", extra: #","formattedText":"**text** [S](https://example.org)\n","attachment":[{"contentName":"guide.pdf"}]"#)
let internalUser = message("U", "UU", extra: #","formattedText":"<chat-user data-user=\"users/1234\">""#)
let same = message("P", "PP", from: "1", extra: #","formattedText":"text P\n""#)
Stub.answer { _ in (200, #"{"messages":["# + [styled, internalUser, same].joined(separator: ",") + "]}") }
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(Stub.calls[0].query("fields")?.contains("formattedText") == true && Stub.calls[0].query("markupSyntax") == "MARKUP_SYNTAX_MARKDOWN",
      "request the Markdown dialect explicitly")
check(result.messages.last?.text == "text S\n[file: guide.pdf]" &&
      result.messages.last?.formatted == "**text** [S](https://example.org)\n[file: guide.pdf]" &&
      result.messages.last?.editing == "flattens", "display styling and attachment, preserve edit text and warn about formatting loss")
check(result.messages.count == 3 && result.messages[1].formatted == nil && result.messages[1].text == "text U",
      "provider tags never replace readable names")
check(result.messages.first?.formatted == nil && result.messages.first?.editing == nil, "do not duplicate unstyled text")

Stub.answer { _ in (200, "{}") }
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.error.isEmpty && result.messages.isEmpty, "empty space")
Stub.answer { $0.query("pageToken") == nil ? (200, #"{"messages":["# + message("1", "T") + #"],"nextPageToken":"n"}"#) : nil }
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.messages.count == 1 && result.error == "network error (messages.list): connection lost", "partial data with error")

// Sync: one listing, then only the conversations that changed
func space(_ id: String, _ time: String, type: String = "SPACE") -> String {
    #"{"name":"spaces/\#(id)","spaceType":"\#(type)"\#(type == "SPACE" ? #","displayName":"\#(id)""# : ""),"lastActiveTime":"2026-01-02T\#(time)Z"}"#
}
func syncPlan(_ json: String) -> SyncRequest { try! JSONDecoder().decode(SyncRequest.self, from: Data(json.utf8)) }
func validPlan(_ plan: SyncRequest) -> Bool {
    plan.isValid(room: isSpace, thread: { isChild($1, "threads", of: $0) }, time: isGoogleTime, gap: { _, _ in false })
}
check((try? Command(["sync"])) != nil && (try? Command(["sync", "x"])) == nil, "sync takes no arguments")
check(!KeychainPolicy.interactive(["sync"]), "sync never asks for access")
for (bad, why) in [(#"{"epoch":"2026-01-02"}"#, "time"), (#"{"take":21}"#, "budget"),
                   (#"{"rooms":[{"id":"spaces/A","after":"2026-01-02T00:00:00Z","active":"","before":"2026-01-03T00:00:00Z"}]}"#, "gap, which only Slack has"),
                   (#"{"rooms":[{"id":"spaces/A","after":"2026-01-02T00:00:00Z\" OR x","active":""}]}"#, "injected filter")] {
    check(!validPlan(syncPlan(bad)), "refuses a bad \(why)")
}
check(precise("2026-01-02T09:00:00Z") < precise("2026-01-02T09:00:00.1Z") && precise("2026-01-02T09:00:00.1Z") == precise("2026-01-02T09:00:00.100Z"), "times compare as text")
var syncCache = Cache(account: me)
let spacesNow = [space("A", "09:00:00.500"), space("B", "09:10:00"), space("C", "08:00:00"), space("D", "09:20:00", type: "DIRECT_MESSAGE"),
                 space("E", "07:00:00"), space("F", "09:15:00")].joined(separator: ",")
Stub.answer { call in
    switch call.url.path {
    case "/v1/spaces": return (200, #"{"spaces":[\#(spacesNow)]}"#)
    case "/v1/spaces/D/members": return (200, #"{"memberships":[{"member":{"name":"users/1"}},{"member":{"name":"users/2","displayName":"Bea","type":"HUMAN"}}]}"#)
    case "/v1/spaces/F/messages": return (403, #"{"error":{"code":403,"status":"PERMISSION_DENIED"}}"#)
    case let path where path.hasSuffix("/messages"):
        let id = path.split(separator: "/")[2]
        return (200, #"{"messages":[\#((message("M1", "T") + "," + message("M2", "T", reply: true)).replacingOccurrences(of: "spaces/A/", with: "spaces/\(id)/"))]}"#)
    default: return (404, "{}")
    }
}
let baseline = await sync(SyncRequest(), me: me, readState: true, client: api, cache: &syncCache)
check(baseline.clock == "2026-01-02T09:20:00Z" && baseline.pages == nil && Stub.calls.count == 1, "the newest activity is where news begins")
let knownRooms = #""epoch":"2026-01-02T08:30:00Z","rooms":[{"id":"spaces/A","after":"2026-01-02T08:30:00Z","active":"2026-01-02T09:00:00.500Z"},{"id":"spaces/F","after":"2026-01-02T08:30:00Z","active":""},{"id":"spaces/B","after":"2026-01-02T09:05:00.25Z","active":"2026-01-02T09:05:00.25Z"},{"id":"spaces/C","after":"2026-01-02T08:30:00Z","active":""}]"#
check(validPlan(syncPlan("{\(knownRooms)}")), "a real plan")
Stub.answer { call in
    switch call.url.path {
    case "/v1/spaces": return (200, #"{"spaces":[\#(spacesNow)]}"#)
    case "/v1/spaces/D/members": return (200, #"{"memberships":[{"member":{"name":"users/1"}},{"member":{"name":"users/2","displayName":"Bea","type":"HUMAN"}}]}"#)
    case "/v1/spaces/F/messages": return (403, #"{"error":{"code":403,"status":"PERMISSION_DENIED"}}"#)
    case let path where path.hasSuffix("/messages"):
        let id = path.split(separator: "/")[2]
        return (200, #"{"messages":[\#((message("M1", "T") + "," + message("M2", "T", reply: true)).replacingOccurrences(of: "spaces/A/", with: "spaces/\(id)/"))]}"#)
    default: return (404, "{}")
    }
}
var synced = await sync(syncPlan(#"{\#(knownRooms),"take":5}"#), me: me, readState: true, client: api, cache: &syncCache)
check(synced.error.isEmpty && synced.pages?.map(\.room) == ["spaces/F", "spaces/D", "spaces/B"], "only what changed: \(synced.pages?.map(\.room) ?? []) \(synced.error)")
check(synced.pages?[0].gone == true && synced.pages?[2].active == "2026-01-02T09:10:00Z", "permission loss and the activity to remember")
check(synced.pages?[2].messages.map(\.reply) == [nil, true] && synced.pages?[2].messages.first?.ts == "spaces/B/messages/M1", "oldest first, replies marked")
check(synced.rooms.map(\.id) == ["spaces/D"] && synced.rooms.first?.name == "Bea" && synced.rooms.first?.user == "users/2", "a new direct message has its name")
check(Stub.calls.first { $0.url.path == "/v1/spaces/B/messages" }?.query("filter") == #"createTime > "2026-01-02T09:05:00.25Z""#, "incremental")
synced = await sync(syncPlan(#"{\#(knownRooms),"take":1}"#), me: me, readState: true, client: api, cache: &syncCache)
check(synced.hasMore == true && synced.pages?.count == 1, "the budget holds and the rest is announced")
Stub.answer { call in
    call.url.path == "/v1/spaces" ? (200, #"{"spaces":[\#(spacesNow)]}"#) : (429, #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}"#)
}
synced = await sync(syncPlan(#"{\#(knownRooms),"take":5}"#), me: me, readState: true, client: api, cache: &syncCache)
check(synced.error.hasPrefix("rate limited by Google (messages.list)") && Stub.calls.count == 1 + SyncLimit.spaces && synced.rooms.isEmpty, "a quota stops the pass: \(synced.error)")

// The four queries
for (root, after, filter, order) in [
    (nil, nil, nil, "createTime DESC"),
    ("spaces/A/threads/T", nil, "thread.name = spaces/A/threads/T", "createTime DESC"),
    (nil, "2026-01-02T09:05:00.25Z", #"createTime > "2026-01-02T09:05:00.25Z""#, "createTime ASC"),
    ("spaces/A/threads/T", "2026-01-02T09:05:00.25Z", #"createTime > "2026-01-02T09:05:00.25Z" AND thread.name = spaces/A/threads/T"#, "createTime ASC"),
] as [(String?, String?, String?, String)] {
    Stub.answer { _ in (200, "{}") }
    _ = try await conversationPage("spaces/A", thread: root, after: after, token: "", client: api)
    check(Stub.calls.count == 1 && Stub.calls[0].query("filter") == filter && Stub.calls[0].query("orderBy") == order, "query: \(Stub.calls[0].query("filter") ?? "none")")
}

// Fast: one request for one conversation or thread, whatever comes back
do {
    let after = "2026-01-02T09:05:00.123456789Z"
    let root = "spaces/A/threads/T"
    let roomPlan = #"{"fast":true,"take":1,"rooms":[{"id":"spaces/A","after":"\#(after)","active":""}]}"#
    let threadPlan = #"{"fast":true,"takeThreads":1,"threads":[{"room":"spaces/A","id":"\#(root)","after":"\#(after)"}]}"#
    check(validPlan(syncPlan(roomPlan)) && validPlan(syncPlan(threadPlan)), "real fast plans")
    let reacted = #","emojiReactionSummaries":[{"emoji":{"unicode":"👍"},"reactionCount":1}]"#
    func rows(_ ids: some Sequence<Int>, at time: String = "09:05:06.123456") -> String {
        ids.map { message("\($0)", "T", reply: true, extra: reacted).replacingOccurrences(of: "09:05:06.123456", with: time) }.joined(separator: ",")
    }
    func read(_ plan: String, _ answer: Stub.Answer?) async throws -> Output {
        var local = Cache(account: me)
        Stub.answer { _ in answer }
        return try await perform(.sync, text: "", plan: syncPlan(plan), me: me, unread: true, client: api, cache: &local)
    }
    for (plan, root, filter) in [(roomPlan, "", #"createTime > "\#(after)""#), (threadPlan, root, #"createTime > "\#(after)" AND thread.name = \#(root)"#)] {
        var output = try await read(plan, (200, #"{"messages":[\#(rows(1...2))]}"#))
        check(Stub.calls.map(\.url.path) == ["/v1/spaces/A/messages"] && Stub.calls[0].method == "GET", "one request and no lookups: \(Stub.calls.map(\.url.path))")
        check(Stub.calls[0].query("filter") == filter && Stub.calls[0].query("orderBy") == "createTime ASC" && Stub.calls[0].query("pageToken") == nil,
              "every fractional digit: \(Stub.calls[0].query("filter") ?? "")")
        check(output.error.isEmpty && output.pages?.count == 1, "one page: \(output.error)")
        if let page = output.pages?.first {
            check(page.room == "spaces/A" && page.thread == root && !page.more && page.active == nil, "its place")
            check(page.messages.map(\.ts) == ["spaces/A/messages/1", "spaces/A/messages/2"], "oldest first")
            check(page.messages.first?.createTime == "2026-01-02T09:05:06.123456Z", "the exact time")
        }
        check(output.account == accountKey(me) && output.rooms.isEmpty && output.clock == nil && output.googleUnread == nil && output.hintsFailed == nil, "nothing else")
        output = try await read(plan, (200, "{}"))
        check(output.error.isEmpty && output.pages?.first?.messages.isEmpty == true && output.pages?.first?.more == false, "nothing new")

        // More to read: whole times only, and the rest is for an ordinary pass
        output = try await read(plan, (200, #"{"messages":[\#(rows(1...2)),\#(rows(3...4, at: "09:05:07.5"))],"nextPageToken":"n"}"#))
        check(Stub.calls.count == 1 && output.error.isEmpty && output.pages?.first?.more == true
            && output.pages?.first?.messages.map(\.ts) == ["spaces/A/messages/1", "spaces/A/messages/2"], "a time that may go on is left out")
        for json in [#"{"messages":[\#(rows(1...2))],"nextPageToken":"n"}"#, #"{"nextPageToken":"n"}"#, #"{"messages":[\#(rows(1...150))]}"#] {
            output = try await read(plan, (200, json))
            check(Stub.calls.count == 1 && output.error.isEmpty && output.pages?.first?.more == true && output.pages?.first?.messages.isEmpty == true, "a tie moves no cursor")
        }

        // A failure is never repeated or widened, and has no page that could move a cursor
        let large = String(repeating: " ", count: Limit.responseBytes + 1)
        for answer: Stub.Answer? in [nil, (400, #"{"error":{"status":"INVALID_ARGUMENT"}}"#), (403, #"{"error":{"status":"PERMISSION_DENIED"}}"#),
                                     (404, #"{"error":{"status":"NOT_FOUND"}}"#), (429, "{}"), (500, "{}"), (503, "{}"), (200, "{"), (200, large)] {
            output = try await read(plan, answer)
            check(Stub.calls.count == 1 && !output.error.isEmpty && output.pages == nil, "fast \(answer?.status ?? 0): \(output.error)")
            if answer?.status == 429 { check(output.error.hasPrefix("rate limited by Google (messages.list)"), "the wait is passed on") }
        }
        output = try await read(plan, (401, "{}"))
        check(Stub.calls.count == 1 && output.errorCode == nil && !output.error.isEmpty && !output.error.contains("UNAUTHENTICATED"), "one refusal does not end the sign-in: \(output.error)")
    }
    for foreign in [message("1", "Other", reply: true), message("1", "T", reply: true).replacingOccurrences(of: "spaces/A", with: "spaces/B")] {
        let output = try await read(threadPlan, (200, #"{"messages":[\#(foreign)]}"#))
        check(!output.error.isEmpty && output.pages == nil && Stub.calls.count == 1, "another thread's reply is refused")
    }
    let item = #"{"id":"spaces/A","after":"\#(after)","active":""}"#
    let reply = #"{"room":"spaces/A","id":"\#(root)","after":"\#(after)"}"#
    for bad in [#"{"fast":true}"#, #"{"fast":true,"take":1}"#, #"{"fast":true,"rooms":[\#(item)]}"#, #"{"fast":true,"take":2,"rooms":[\#(item),\#(item)]}"#,
                #"{"fast":true,"take":1,"takeThreads":1,"rooms":[\#(item)],"threads":[\#(reply)]}"#] {
        let output = try await read(bad, (200, "{}"))
        check(Stub.calls.isEmpty && !output.error.isEmpty && output.pages == nil, "not one target: \(bad)")
    }
}

// Two conversations at a time, at most eight requests, and the plan's order
do {
    /// The conversations are R0, R1 and so on, all known and all changed.
    func rooms(_ count: Int) -> SyncRequest {
        let items = (0..<count).map { #"{"id":"spaces/R\#($0)","after":"2026-01-02T08:30:00Z","active":""}"# }
        return syncPlan(#"{"epoch":"2026-01-02T08:30:00Z","take":\#(count),"rooms":[\#(items.joined(separator: ","))]}"#)
    }
    func row(_ room: String, _ id: String) -> String { message(id, "T").replacingOccurrences(of: "spaces/A/", with: "spaces/\(room)/") }
    func page(_ room: String, _ ids: some Sequence<Int>, next: String? = nil) -> Stub.Answer {
        (200, #"{"messages":[\#(ids.map { row(room, "\($0)") }.joined(separator: ","))]\#(next.map { #","nextPageToken":"\#($0)""# } ?? "")}"#)
    }
    func run(_ count: Int, _ answer: @escaping (String, Stub.Call) -> Stub.Answer?) async -> Output {
        let listing = (0..<count).map { space("R\($0)", "09:00:00") }.joined(separator: ",")
        Stub.answer { call in
            call.url.path == "/v1/spaces" ? (200, #"{"spaces":[\#(listing)]}"#) : answer(String(call.url.path.split(separator: "/")[2]), call)
        }
        var local = Cache(account: me)
        return await sync(rooms(count), me: me, readState: true, client: api, cache: &local)
    }
    func reads(_ room: String? = nil) -> Int {
        Stub.calls.count { $0.url.path.hasSuffix("/messages") && (room == nil || $0.url.path == "/v1/spaces/\(room!)/messages") }
    }
    func names(_ output: Output) -> [String] { (output.pages ?? []).map { String($0.room.dropFirst("spaces/".count)) } }

    // The first answer comes last. While it is on its way, only one other request is.
    nonisolated(unsafe) var started = 0
    nonisolated(unsafe) var most = 0
    Stub.latency = { call in
        guard call.url.path.hasSuffix("/messages") else { return 0 }
        return call.url.path.contains("/R0/") ? 0.8 : 0.05
    }
    var output = await run(5) { room, _ in
        started += 1  // under the stub's lock
        most = max(most, started - Stub.answeredMessages)
        return room == "R2" ? (403, #"{"error":{"status":"PERMISSION_DENIED"}}"#) : page(room, 1...1)
    }
    check(most == SyncLimit.spaces && reads() == 5, "two at a time: \(most)")
    check(Stub.answered.last == "/v1/spaces/R0/messages" && names(output) == ["R0", "R1", "R2", "R3", "R4"], "in the plan's order: \(names(output))")
    check(output.error.isEmpty && output.pages?.map(\.gone) == [false, false, true, false, false], "only the unavailable one is gone: \(output.error)")
    Stub.latency = { _ in 0 }

    output = await run(12) { room, _ in page(room, 1...1) }
    check(reads() == SyncLimit.messageReads && output.pages?.count == 8 && output.hasMore == true && output.error.isEmpty, "eight requests: \(reads())")

    // A tie next to another conversation: both are read in the same pass
    output = await run(2) { room, call in
        guard room == "R0" else { return page(room, 1...1) }
        let start = call.query("pageToken").flatMap { Int($0) } ?? 1
        return page(room, start...start + 199, next: start < 801 ? "\(start + 200)" : nil)
    }
    check(names(output) == ["R0", "R0", "R0", "R0", "R0", "R1"] && reads("R0") == 5 && reads() == 6 && output.error.isEmpty, "a whole tie: \(names(output))")
    check(output.pages?.first { $0.room == "spaces/R1" }?.messages.count == 1 && output.hasMore == nil, "and its neighbor")

    // Two long ties do not fit. One is finished and the other left alone, with no page that could move its cursor.
    Stub.latency = { call in call.url.path.hasSuffix("/messages") ? 0.05 : 0 }
    output = await run(2) { room, call in
        let start = call.query("pageToken").flatMap { Int($0) } ?? 1
        return page(room, start...start + 199, next: start < 801 ? "\(start + 200)" : nil)
    }
    check(Set(names(output)).count == 1 && output.pages?.reduce(0) { $0 + $1.messages.count } == 1_000 && output.hasMore == true && output.error.isEmpty,
          "one tie finished, one deferred: \(names(output))")
    check(reads() == 6 && [reads("R0"), reads("R1")].sorted() == [1, 5], "no request without enough for the rest: \(reads())")
    Stub.latency = { _ in 0 }

    // Smaller repeats count as well
    let large = String(repeating: " ", count: Limit.responseBytes + 1)
    output = await run(6) { room, call in call.query("pageSize") == "200" ? (200, large) : page(room, 1...1) }
    check(reads() == SyncLimit.messageReads && (3...4).contains(output.pages?.count ?? 0) && output.hasMore == true && output.error.isEmpty, "repeats are in the eight: \(reads()) \(output.error)")

    // A failure starts nothing more, not even the next page of a conversation that is being read
    for failure: Stub.Answer? in [(429, "{}"), nil] {
        Stub.latency = { call in call.url.path.contains("/R0/") ? 0.3 : 0 }
        output = await run(6) { room, _ in room == "R0" ? page(room, 1...200, next: "201") : failure }
        check(reads() == 2 && output.pages?.isEmpty == true && !output.error.isEmpty && output.hasMore == true, "the pass stops: \(reads()) \(output.error)")
        output = await run(6) { room, _ in room == "R0" ? page(room, 1...2) : failure }
        check(reads() == 2 && names(output) == ["R0"] && output.pages?.first?.messages.count == 2 && !output.error.isEmpty, "what did arrive is kept: \(names(output))")
    }
    // So do a wait and access that ended for the whole account
    let scope = #"{"error":{"status":"PERMISSION_DENIED","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#
    Stub.headers = ["Retry-After": "30"]
    for failure: Stub.Answer in [(503, "{}"), (401, "{}"), (403, scope), (403, scope.replacingOccurrences(of: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", with: "SERVICE_DISABLED"))] {
        output = await run(6) { room, _ in room == "R0" ? page(room, 1...2) : failure }
        check(reads() == 2 && !output.error.isEmpty && output.partial == nil, "\(failure.status) stops the pass: \(reads()) \(output.error)")
    }
    Stub.headers = [:]
    Stub.latency = { _ in 0 }

    // What is wrong with one conversation leaves the others alone. N0, N1 and so on are new, the latest first.
    func mix(_ count: Int, new: Int, take: Int, _ answer: @escaping (String, Stub.Call) -> Stub.Answer?) async -> Output {
        let listing = ((0..<new).map { space("N\($0)", "09:\(59 - $0):00") } + (0..<count).map { space("R\($0)", "09:00:00") }).joined(separator: ",")
        Stub.answer { call in
            if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(listing)]}"#) }
            if call.url.path.hasSuffix("messages:search") { return (200, "{}") }
            return answer(String(call.url.path.split(separator: "/")[2]), call)
        }
        var plan = rooms(count)
        plan.take = take
        plan.hints = true
        var local = Cache(account: me)
        return await sync(plan, me: me, readState: true, client: api, cache: &local)
    }
    /// A time that never ends, however many pages are read.
    func endless(_ room: String, _ call: Stub.Call) -> Stub.Answer {
        let start = call.query("pageToken").flatMap { Int($0) } ?? 1
        return page(room, start...start + 199, next: "\(start + 200)")
    }
    for broken: Stub.Answer in [(200, "{"), (500, "{}"), (400, #"{"error":{"status":"INVALID_ARGUMENT"}}"#)] {
        output = await mix(3, new: 2, take: 8) { room, _ in room == "N0" ? broken : page(room, 1...1) }
        check(names(output) == ["R0", "R1", "N1", "R2"] && reads() == 5, "a broken new one, \(broken.status): \(names(output))")
        check(output.rooms.map(\.id) == ["spaces/N1"] && !output.error.isEmpty, "it is not introduced, and not passed over in silence: \(output.error)")
        check(output.googleUnread != nil && output.hintsFailed == nil, "the unread search still runs")
        check(output.partial == true && output.hasMore == nil, "only a part failed, and nothing else waits")
        output = await mix(3, new: 0, take: 8) { room, _ in room == "R0" ? broken : page(room, 1...1) }
        check(names(output) == ["R0", "R1", "R2"] && output.pages?.map(\.more) == [true, false, false]
            && output.pages?.first?.messages.isEmpty == true && !output.error.isEmpty && output.partial == true && output.hasMore == nil, "a broken known one, \(broken.status): \(names(output))")
    }
    output = await mix(3, new: 1, take: 8) { room, call in room == "N0" ? endless(room, call) : page(room, 1...1) }
    check(names(output) == ["R0", "R1", "R2"] && output.rooms.isEmpty && !output.error.isEmpty && reads() == SyncLimit.messageReads, "a new one with an endless tie: \(names(output)) \(reads())")
    output = await mix(3, new: 0, take: 8) { room, call in room == "R0" ? endless(room, call) : page(room, 1...1) }
    check(names(output) == ["R0", "R1", "R2"] && output.pages?.map(\.messages.count) == [0, 1, 1] && output.pages?.first?.more == true
        && !output.error.isEmpty, "a known one with an endless tie: \(names(output))")
    // However many new ones fail in every pass, known ones are read.
    for (take, expected) in [(1, ["R0"]), (2, ["R0"]), (4, ["R0", "R1"]), (8, ["R0", "R1", "R2", "R3"])] {
        output = await mix(5, new: 12, take: take) { room, _ in room.hasPrefix("N") ? (200, "{") : page(room, 1...1) }
        // A one-read budget goes entirely to the known space. No malformed response was requested.
        check(names(output) == expected && output.rooms.isEmpty && reads() == take && output.hasMore == true
            && output.partial == (take == 1 ? nil : true), "\(take) reads among broken new ones: \(names(output))")
    }
    // Once the known ones are read, only the broken ones are left. They bring no pass forward, however many there are.
    for take in [1, 2, 8] {
        output = await mix(0, new: 12, take: take) { _, _ in (200, "{") }
        check(output.partial == true && !output.error.isEmpty && output.hasMore == nil && output.pages?.isEmpty == true && reads() == take, "only broken new ones, \(take) reads")
        output = await mix(12, new: 0, take: take) { _, _ in (200, "{") }
        check(output.partial == true && output.hasMore == nil && output.pages?.count == take && output.pages?.allSatisfy(\.more) == true, "only broken known ones, \(take) reads")
    }
    // Losing access is settled by this pass, so the rest may follow soon. Without a failure nothing is partial.
    output = await mix(3, new: 0, take: 2) { room, _ in room == "R0" ? (403, #"{"error":{"status":"PERMISSION_DENIED"}}"#) : (200, "{") }
    check(output.partial == true && output.hasMore == true && output.pages?.first?.gone == true, "one gone, one broken: \(output.error)")
    output = await mix(3, new: 1, take: 2) { room, _ in page(room, 1...1) }
    check(output.error.isEmpty && output.partial == nil && output.hasMore == true, "an ordinary pass: \(output.error)")
    // A wait for names concerns the account, whatever else failed.
    Stub.answer { call in
        switch call.url.path {
        case "/v1/spaces": return (200, #"{"spaces":[\#(space("N0", "09:00:00")),\#(space("N1", "09:10:00", type: "DIRECT_MESSAGE"))]}"#)
        case "/v1/spaces/N0/messages": return (200, "{")
        case "/v1/spaces/N1/messages": return page("N1", 1...1)
        default: return (429, "{}")
        }
    }
    var nobody = Cache(account: me)
    output = await sync(syncPlan(#"{"epoch":"2026-01-02T08:30:00Z","take":8,"hints":true}"#), me: me, readState: true, client: api, cache: &nobody)
    check(output.error.hasPrefix("rate limited by Google (members.list)") && output.partial == nil && names(output) == ["N1"], "a wait is never partial: \(output.error)")
    // The failure that concerns everything is the one to report.
    Stub.latency = { call in call.url.path.contains("/R1/") ? 0.2 : 0 }
    output = await run(2) { room, _ in room == "R0" ? (200, "{") : nil }
    check(output.error.contains("connection lost") && names(output) == ["R0"] && output.partial == nil, "the connection comes first: \(output.error)")
    Stub.latency = { _ in 0 }
}

// Unread search: what Google itself lists as unread, whatever the read position of the conversation says
do {
    let spaces = [space("AAQAgroup-1", "17:20:00", type: "GROUP_CHAT"), space("AAQAspace_2", "17:00:00"), space("dm3", "16:00:00", type: "DIRECT_MESSAGE")]
    let listing = #"{"spaces":[\#(spaces.joined(separator: ","))]}"#
    func hit(_ room: String, _ id: String, from: String = "2", thread: String? = nil, time: String = "2026-01-02T14:33:07.123456Z", text: String = "ping", extra: String = "") -> String {
        let root = thread ?? "spaces/\(room)/threads/\(id.split(separator: ".").first ?? "")"
        return #"{"message":{"name":"spaces/\#(room)/messages/\#(id)","sender":{"name":"users/\#(from)","type":"HUMAN"},"createTime":"\#(time)","text":"\#(text)","thread":{"name":"\#(root)"}\#(extra)}}"#
    }
    func results(_ hits: [String], next: String = "") -> Stub.Answer {
        (200, #"{"results":[\#(hits.joined(separator: ","))]\#(next.isEmpty ? "" : #","nextPageToken":"\#(next)""#)}"#)
    }
    func searches() -> [Stub.Call] { Stub.calls.filter { $0.url.path.hasSuffix("messages:search") } }
    /// `pages` answers the searches in turn; nil is a dropped connection.
    func serve(_ pages: [Stub.Answer?], list: Stub.Answer? = nil, messages: Stub.Answer = (200, "{}")) {
        Stub.answer { call in
            if call.url.path == "/v1/spaces" { return list ?? (200, listing) }
            guard call.url.path == "/v1/spaces/-/messages:search" else { return messages }
            return pages[call.json["pageToken"] == nil ? 0 : 1]
        }
    }
    var local = Cache(account: me)
    local.users["users/2"] = "Bea"
    local.reactions["spaces/AAQAgroup-1/messages/T1x.R1y"] = Cache.Reactions(summary: "👍=1", mine: ["👍"], at: Date())
    let untouched = local
    let first = #"{"hints":true}"#
    // Everything in the plan is up to date, so only the listing and the search are asked for.
    let quiet = #"{"epoch":"2026-01-02T18:00:00Z","hints":true,"take":5}"#

    let mentioned = #","threadReply":true,"annotations":[{"userMention":{"user":{"name":"users/1"}}}]"#
    let reply = hit("AAQAgroup-1", "T1x.R1y", extra: #","threadReply":true"#)
    serve([results([
        reply, reply, hit("AAQAspace_2", "T2.R2", from: "3", text: String(repeating: "a", count: 900), extra: mentioned + #","attachment":[{"contentName":"a.pdf"}]"#),
        hit("dm3", "T3.T3", from: "1"), hit("dm3", "T4.T4", extra: #","attachment":[{"contentName":"b.pdf"}]"#), hit("left", "T5.T5"),
    ])])
    for (plan, why) in [(quiet, "a quiet pass"), (first, "the first pass")] {
        let output = await sync(syncPlan(plan), me: me, readState: true, client: api, cache: &local)
        let unread = output.googleUnread ?? []
        check(output.error.isEmpty && output.googleUnreadComplete == true && output.hintsFailed == nil, "\(why): complete, and a room not listed does not count")
        check(unread.map(\.post.ts) == ["spaces/AAQAgroup-1/messages/T1x.R1y", "spaces/AAQAspace_2/messages/T2.R2", "spaces/dm3/messages/T4.T4"],
              "\(why): once each, not my own: \(unread.map(\.post.ts))")
        check(unread.map(\.room) == ["spaces/AAQAgroup-1", "spaces/AAQAspace_2", "spaces/dm3"], "\(why): rooms")
        if let post = unread.first?.post {
            check(post.thread == "spaces/AAQAgroup-1/threads/T1x" && post.reply == true && !post.mentioned && post.personal == nil && !post.mine, "a group chat reply")
            check(post.createTime == "2026-01-02T14:33:07.123456Z" && post.created == "2026-01-02T14:33:07.123" && !post.time.isEmpty && !post.date.isEmpty, "its times")
            check(post.author == "Bea" && post.text == "ping" && post.reactions.isEmpty, "a remembered name labels it")
        }
        if unread.count == 3 {
            check(unread[1].post.mentioned && unread[1].post.personal == true && unread[1].post.reply == true && unread[1].post.text.count == SyncLimit.snippetCharacters + 1, "mention and snippet")
            check(unread[2].post.reply == nil && unread[2].post.text == "ping\n[file: b.pdf]" && unread[2].post.files.isEmpty, "a file is only named")
        }
        check(output.pages?.isEmpty ?? true && output.rooms.isEmpty && output.messages.isEmpty, "\(why): never news or history")
        check((output.clock != nil) == (plan == first), "\(why): the clock")
        check(local == untouched, "\(why): nothing found by search is remembered")
    }
    let calls = Stub.calls
    check(calls.map(\.url.path) == ["/v1/spaces", "/v1/spaces/-/messages:search", "/v1/spaces", "/v1/spaces/-/messages:search"], "two requests a pass: \(calls.map(\.url.path))")
    if let call = searches().first {
        check(call.method == "POST" && call.url.host == "chat.googleapis.com" && call.authorization == "Bearer secret-token", "authorized search")
        check(call.type?.hasPrefix("application/json") == true && call.json == ["filter": "is_unread()", "pageSize": 100], "search body \(call.json)")
        check(call.query("fields") == UnreadPage.fields && !UnreadPage.fields.contains("Reaction"), "only the fields it needs")
    }
    let sent = try JSONSerialization.jsonObject(with: encode(await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local))) as! [String: Any]
    check(Set(sent.keys) == ["error", "rooms", "messages", "account", "pages", "googleUnread", "googleUnreadComplete"], "envelope \(sent.keys.sorted())")
    check(((sent["googleUnread"] as? [[String: Any]])?.first).map { Set($0.keys) } == ["room", "post"], "entry keys")

    // Read since: an empty answer is a complete one
    for empty in ["{}", #"{"results":[]}"#] {
        serve([(200, empty)])
        let output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
        check(output.googleUnread?.isEmpty == true && output.googleUnreadComplete == true && output.hintsFailed == nil, "nothing is unread any more")
    }

    // Not asked, not permitted
    serve([results([reply])])
    var output = await sync(syncPlan(#"{"epoch":"2026-01-02T18:00:00Z"}"#), me: me, readState: true, client: api, cache: &local)
    check(searches().isEmpty && output.googleUnread == nil && output.googleUnreadComplete == nil && output.hintsFailed == nil, "only when asked")
    for plan in [quiet, first] {
        serve([results([reply])])
        output = try await perform(.sync, text: "", plan: syncPlan(plan), me: me, unread: false, client: api, cache: &local)
        check(searches().isEmpty && output.error.isEmpty && output.googleUnread == nil && output.googleUnreadComplete == nil && output.hintsFailed == true, "no search without the permission")
    }
    serve([results([reply])])
    output = try await perform(.sync, text: "", plan: syncPlan(quiet), me: me, unread: true, client: api, cache: &local)
    check(output.googleUnread?.count == 1, "the command passes the permission on")

    // A failed search leaves the rest of the pass alone, and is not repeated
    for answer: Stub.Answer? in [nil, (429, "{}"), (401, "{}"), (404, "<html>"), (500, "{}"), (200, "[]"), (200, #"{"results":7}"#),
                                 (200, #"{"results":null}"#), (200, #"{"error":{"status":"UNAVAILABLE"}}"#),
                                 (400, #"{"error":{"status":"INVALID_ARGUMENT","message":"private"}}"#),
                                 (403, #"{"error":{"status":"PERMISSION_DENIED","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#)] {
        serve([answer])
        output = await sync(syncPlan(first), me: me, readState: true, client: api, cache: &local)
        check(output.hintsFailed == true && output.error.isEmpty && output.googleUnread == nil && output.googleUnreadComplete == nil && output.clock != nil && searches().count == 1,
              "search refused: \(answer.map { "\($0.status) \($0.json)" } ?? "offline")")
    }

    // Two pages at most
    let second = hit("AAQAspace_2", "T6.R6")
    serve([results([reply], next: "p+2"), results([reply, second])])
    output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
    check(output.googleUnread?.count == 2 && output.googleUnreadComplete == true, "both pages, without repeats")
    check(searches().last?.json == ["filter": "is_unread()", "pageSize": 100, "pageToken": "p+2"], "the same search goes on")
    serve([results([reply], next: "p+2"), results([second], next: "p3")])
    output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
    check(output.googleUnread?.count == 2 && output.googleUnreadComplete == false && output.hintsFailed == nil && searches().count == 2, "more than two pages is not everything")
    for answer: Stub.Answer? in [nil, (429, "{}")] {
        serve([results([reply], next: "p+2"), answer])
        output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
        check(output.googleUnread?.count == 1 && output.googleUnreadComplete == false && output.hintsFailed == true && output.error.isEmpty, "a lost second page keeps the first")
    }
    serve([results((0..<150).map { hit("dm3", "T\($0).T\($0)") })])
    output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
    check(output.googleUnread?.count == 100 && output.googleUnreadComplete == false, "an oversized page is cut")

    // A result that cannot be placed is dropped, and the answer no longer claims to be everything
    for (bad, why) in [
        ("{}", "no message"), (#"{"message":{}}"#, "no name"), (hit("dm3", "../x"), "path"), (hit("dm3", "a/b"), "nested name"), (hit("-", "T.T").replacingOccurrences(of: "spaces/-/messages", with: "rooms/x/messages"), "not a space"),
        (hit("dm3", "T.R", thread: "spaces/AAQAspace_2/threads/T"), "another room's thread"), (hit("dm3", "T.R", thread: "spaces/dm3/messages/T"), "not a thread"),
        (hit("dm3", "T.R", from: "all"), "not a person"), (hit("dm3", "T.R", time: "yesterday"), "no time"), (hit("dm3", "T.R", time: "2026-13-02T14:33:07Z"), "impossible time"),
    ] {
        serve([results([bad, reply])])
        output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
        check(output.googleUnread?.map(\.post.ts) == ["spaces/AAQAgroup-1/messages/T1x.R1y"] && output.googleUnreadComplete == false && output.hintsFailed == nil, "dropped: \(why)")
    }

    // No search after a failure, and none that claims to cover rooms that were not listed
    serve([results([reply])], list: (429, "{}"))
    output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
    check(!output.error.isEmpty && searches().isEmpty && output.hintsFailed == nil, "no search after a failed listing")
    let behind = #"{"epoch":"2026-01-02T12:00:00Z","hints":true,"take":5,"rooms":[{"id":"spaces/AAQAspace_2","after":"2026-01-02T12:00:00Z","active":""}]}"#
    serve([results([reply])], messages: (429, "{}"))
    output = await sync(syncPlan(behind), me: me, readState: true, client: api, cache: &local)
    check(output.error.hasPrefix("rate limited") && searches().isEmpty && output.hintsFailed == nil && output.googleUnread == nil, "no search under a quota")
    serve([results([reply])])
    output = await sync(syncPlan(behind), me: me, readState: true, client: api, cache: &local)
    check(output.pages?.count == 3 && Stub.calls.last?.url.path == "/v1/spaces/-/messages:search" && output.googleUnread?.count == 1, "messages first, then the search")
    serve([results([reply])], list: (200, String(listing.dropLast()) + #","nextPageToken":"n"}"#))
    output = await sync(syncPlan(quiet), me: me, readState: true, client: api, cache: &local)
    check(output.googleUnread?.isEmpty == false && output.googleUnreadComplete == false, "a truncated room list is not everything")
}

// Replies
for bad in [#"{"messages":null}"#, #"{"error":{"status":"UNAVAILABLE"}}"#] {
    Stub.answer { _ in (200, bad) }
    let lost = await replies(room: "spaces/A", thread: "spaces/A/threads/T", me: me, client: api, cache: &cache)
    check(!lost.error.isEmpty && lost.messages.isEmpty, "a malformed thread is not an empty one")
}
Stub.answer { _ in (200, #"{"messages":["# + [message("2", "T", reply: true), message("1", "T")].joined(separator: ",") + "]}") }
result = await replies(room: "spaces/A", thread: "spaces/A/threads/T", me: me, client: api, cache: &cache)
check(result.messages.map(\.replies) == [1, 0] && result.messages[0].ts.hasSuffix("/1"), "root first")
check(Stub.calls[0].query("filter") == "thread.name = spaces/A/threads/T", "thread filter")

// Overlapping reply pages: message 1 is the root.
do {
    /// One page per item. `more` keeps repeating the last page and offering another.
    func serve(_ pages: [[Int]], more: Bool = false) {
        Stub.answer { call in
            if call.url.path.hasSuffix("/reactions") { return (200, #"{"reactions":[{"emoji":{"unicode":"👍"}}]}"#) }
            let index = call.query("pageToken").flatMap { Int($0) } ?? 0
            let rows = pages[min(index, pages.count - 1)].map { id in
                message("\(id)", "T", reply: id != 1, extra: id == 3 ? #","emojiReactionSummaries":[{"emoji":{"unicode":"👍"},"reactionCount":1}]"# : "")
            }
            let next = more || index + 1 < pages.count ? #","nextPageToken":"\#(index + 1)""# : ""
            return (200, #"{"messages":[\#(rows.joined(separator: ","))]\#(next)}"#)
        }
    }
    func read() async -> Output {
        var local = Cache(account: me)
        return await replies(room: "spaces/A", thread: "spaces/A/threads/T", me: me, client: api, cache: &local)
    }
    func names(_ ids: some Sequence<Int>) -> [String] { ids.map { "spaces/A/messages/\($0)" } }
    func pagesRead() -> Int { Stub.calls.filter { !$0.url.path.hasSuffix("/reactions") }.count }

    serve([[4, 3, 2], [3, 2, 1]])
    var output = await read()
    check(output.error.isEmpty && output.messages.map(\.ts) == names(1...4), "each reply once, in order: \(output.messages.map(\.ts))")
    check(output.messages.first?.replies == 3, "repeats are not counted as replies")
    check(pagesRead() == 2 && Stub.calls.count == 3, "one reaction lookup for a repeated message")

    serve([(101...200).reversed(), (11...110).reversed(), (1...20).reversed()])
    output = await read()
    check(output.error.isEmpty && output.messages.map(\.ts) == names(1...200), "repeats do not use up the cap: \(output.messages.count) \(output.error)")

    serve([(151...250).reversed(), (51...150).reversed(), (1...50).reversed()])
    output = await read()
    check(output.error == "thread truncated to the latest 200 messages" && output.messages.map(\.ts) == names(51...250), "still the latest 200")
    check(pagesRead() == 2, "a full thread stops at the cap")

    serve([[3, 2]], more: true)
    output = await read()
    check(output.error == "thread truncated to the latest 2 messages" && output.messages.map(\.ts) == names(2...3), "a missing root stays missing")
    check(pagesRead() == Limit.messagePages, "repeated pages stay within the page budget")
}

// Send and reply
let thread = "spaces/A/threads/T"
Stub.answer { _ in (200, #"{"name":"spaces/A/messages/9","thread":{"name":"spaces/A/threads/T"},"createTime":"2026-09-10T10:11:12.123456Z"}"#) }
result = await send(room: "spaces/A", text: "a & <b>", me: me, client: api)
check(result.error.isEmpty && Stub.calls[0].json == ["text": "a & <b>"], "send body")
check(result.sent?.ts == "spaces/A/messages/9" && result.sent?.room == "spaces/A" && result.sent?.user == me, "post receipt")
check(result.sent?.created == "2026-09-10T10:11:12.123" && result.sent?.time.count == 5 && result.sent?.date.count == 10, "receipt includes local and sortable time")
check(Stub.calls[0].method == "POST" && Stub.calls[0].query("messageReplyOption") == nil, "send starts a thread")
result = await send(room: "spaces/A", thread: thread, text: "hi", client: api)
check(result.error.isEmpty && Stub.calls[1].json == ["text": "hi", "thread": ["name": thread]], "reply body")
check(Stub.calls[1].query("messageReplyOption") == "REPLY_MESSAGE_OR_FAIL", "reply never falls back")
check(result.sent?.thread == thread && Stub.calls.count == 2, "reply receipt without a separate request")
result = await send(room: "spaces/A", thread: "spaces/A/threads/Other", text: "hi", client: api)
check(result.error.contains("do not resend") && result.sent == nil, "misplaced reply is reported")
for response in [#"{"name":"spaces/B/messages/9","thread":{"name":"spaces/A/threads/T"},"createTime":"2026-09-10T10:11:12Z"}"#,
                 #"{"name":"spaces/A/messages/9","thread":{"name":"spaces/B/threads/T"},"createTime":"2026-09-10T10:11:12Z"}"#,
                 #"{"name":"spaces/A/messages/9","thread":{"name":"spaces/A/threads/T"},"createTime":false}"#] {
    Stub.answer { _ in (200, response) }
    result = await send(room: "spaces/A", text: "hi", client: api)
    check(result.error.isEmpty && result.sent == nil && Stub.calls.count == 1, "ignore unusable metadata without resending")
}
Stub.answer { _ in Stub.callNumber == 1 ? nil : (200, #"{"name":"spaces/A/messages/9"}"#) }
result = await send(room: "spaces/A", text: "hi", client: api)
check(result.error.isEmpty && Stub.calls.count == 2, "one retry")
check(Stub.calls[0].query("requestId") == Stub.calls[1].query("requestId"), "retry reuses the request ID")
Stub.answer { _ in Stub.callNumber == 1 ? nil : (429, "{}") }
result = await send(room: "spaces/A", text: "hi", client: api)
check(result.error.contains("rate limited") && result.error.contains("may have been sent") && !result.error.contains("retry after"),
      "ambiguity survives the retry: \(result.error)")
Stub.answer { _ in (403, #"{"error":{"status":"PERMISSION_DENIED","message":"private detail","details":[{"reason":"SERVICE_DISABLED"}]}}"#) }
result = await send(room: "spaces/A", text: "hi", client: api)
check(Stub.calls.count == 1 && result.error.contains("enable the Google Chat API"), "no retry after a refusal")
check(!result.error.contains("private"), "server prose is not repeated")

@MainActor func attempt(_ command: [String], _ text: String = "") async -> String {
    var local = cache
    defer { cache = local }
    do {
        return try await perform(Command(command), text: text, me: me, unread: true, client: api, cache: &local).error
    } catch { return describe(error) }
}
let target = "spaces/A/messages/M.M"
Stub.answer { _ in (200, "{}") }
var failure = await attempt(["edit", "spaces/A", target], "new :tada:")
check(failure.isEmpty && Stub.calls.count == 1 && Stub.calls[0].method == "PATCH", "edit \(failure)")
check(Stub.calls[0].query("updateMask") == "text" && Stub.calls[0].json == ["text": "new 🎉"], "edit changes only the text")
Stub.answer { _ in (200, "{}") }
failure = await attempt(["delete", "spaces/A", target])
check(failure.isEmpty && Stub.calls[0].method == "DELETE" && Stub.calls[0].query("force") == "false", "delete spares replies")
check(Stub.calls[0].url.path == "/v1/" + target && Stub.calls.count == 1, "delete path")
Stub.answer { _ in (400, #"{"error":{"status":"FAILED_PRECONDITION"}}"#) }
failure = await attempt(["delete", "spaces/A", target])
check(failure.contains("replies cannot be deleted"), "delete hint")

Stub.answer { _ in (409, #"{"error":{"status":"ALREADY_EXISTS"}}"#) }
failure = await attempt(["react", "spaces/A", target, "thumbsup"])
check(failure.isEmpty && Stub.calls[0].json == ["emoji": ["unicode": "👍"]], "reacting twice succeeds")
Stub.answer { $0.method == "GET" ? (200, #"{"emojiReactionSummaries":[{"emoji":{"customEmoji":{"emojiName":":cat:","uid":"u1"}}}]}"#) : (200, "{}") }
failure = await attempt(["react", "spaces/A", target, "cat"])
check(failure.isEmpty && Stub.calls[1].json == ["emoji": ["customEmoji": ["uid": "u1"]]], "custom emoji by ID")
failure = await attempt(["react", "spaces/A", target, "dog"])
check(failure.contains("already on the message"), "unknown custom emoji")
let mineOnTarget = #"{"reactions":[{"name":"\#(target)/reactions/a","emoji":{"unicode":"❤"}},{"name":"\#(target)/reactions/b","emoji":{"unicode":"👍"}}]}"#
Stub.answer { $0.method == "GET" ? (200, mineOnTarget) : (200, "{}") }
failure = await attempt(["unreact", "spaces/A", target, "heart"])
check(failure.isEmpty && Stub.calls.map(\.method) == ["GET", "DELETE"], "unreact")
check(Stub.calls.last?.url.path == "/v1/\(target)/reactions/a", "removes only that reaction")
Stub.answer { _ in (200, "{}") }
failure = await attempt(["unreact", "spaces/A", target, "🥳"])
check(failure.isEmpty && Stub.calls.count == 1, "removing a missing reaction succeeds")

// Mentions
let people = [User(name: "users/2", displayName: "Bea Li"), User(name: "users/3", displayName: "Bea"),
              User(name: "users/4", displayName: "Sam"), User(name: "users/5", displayName: "sam")]
for (typed, sent) in [
    ("@Bea Li, hi", "<users/2>, hi"), ("(@bea)", "(<users/3>)"), ("@Beatrix", "@Beatrix"), ("@Sam", "@Sam"),
    ("x@Bea @Bea", "x@Bea <users/3>"), ("@all @allan", "<users/all> @allan"), ("`@all` @Bea", "`@all` <users/3>"),
    ("```\n@all\n``` it`s @Bea", "```\n@all\n``` it`s <users/3>"), ("@Bea@Bea Li", "<users/3>@Bea Li"), ("@", "@"),
] { check(resolveMentions(in: typed, members: people).text == sent, "mention \(typed) -> \(resolveMentions(in: typed, members: people).text)") }
let directory = #"{"memberships":[{"member":{"name":"users/2","displayName":"Bea Li"}}]}"#
Stub.answer { $0.method == "GET" ? (200, directory) : (200, #"{"name":"spaces/A/messages/9"}"#) }
failure = await attempt(["send", "spaces/A"], "hi @Bea Li")
check(failure.isEmpty && Stub.calls.last?.json == ["text": "hi <users/2>"], "mention is sent")
_ = await attempt(["send", "spaces/A"], "again @Bea Li")
_ = await attempt(["send", "spaces/A"], "mail a@b.com")
check(Stub.calls.filter { $0.method == "GET" }.count == 1, "members are looked up once")
Stub.answer { $0.method == "GET" ? nil : (200, "{}") }
failure = await attempt(["send", "spaces/A"], "hi @Nobody")
check(failure.contains("nothing was sent") && Stub.calls.allSatisfy { $0.method == "GET" }, "no silent loss of a mention")
failure = await attempt(["send", "spaces/A"], String(repeating: "🎉", count: 8_001))
check(failure == "message too long", "limit applies after expansion")

// Chosen mentions: parsing
func chosen(_ argument: String?) -> [String]?? {
    guard case .send(_, let ids)? = try? Command(["send", "spaces/A"] + [argument].compactMap { $0 }) else { return nil }
    return .some(ids)
}
check(chosen(nil) == .some(nil) && chosen("--mentions=") == .some([]), "no option is not the same as nobody")
check(chosen("--mentions=users/2,users/3,users/2") == .some(["users/2", "users/3"]), "chosen IDs, no repeats")
let fifty = (1...Limit.mentions).map { "users/\($0)" }.joined(separator: ",")
check(chosen("--mentions=" + fifty)??.count == 50 && chosen("--mentions=" + fifty + ",users/50")??.count == 50, "fifty people")
for bad in [
    "hello", "users/2", "--mentions", "--mention=users/2", "--Mentions=users/2", "--mentions= ", "--mentions=,",
    "--mentions=users/2,", "--mentions=,users/2", "--mentions=users/2, users/3", "--mentions=users/2 ", "--mentions=users/2\n",
    "--mentions=2", "--mentions=users/", "--mentions=users/all", "--mentions=users/app", "--mentions=users/a@b.com",
    "--mentions=users/2a", "--mentions=users/-2", "--mentions=users/٢", "--mentions=users/2\u{301}", "--mentions=Users/2",
    "--mentions=<users/2>", "--mentions=users/2/x", "--mentions=users/2;users/3", "--mentions=@Bea", "--mentions=\u{301}users/2",
    "--mentions=users/" + String(repeating: "1", count: 65), "--mentions=" + fifty + ",users/51",
] { check(chosen(bad) == nil, "accepted \(bad.prefix(40))") }
for bad in [
    ["send", "--mentions=", "spaces/A"], ["send", "spaces/A", "--mentions=", "--mentions="], ["reply", "spaces/A", "--mentions="],
    ["reply", "spaces/A", thread, "x"], ["edit", "spaces/A", target, "x"], ["edit", "spaces/A", "--mentions="],
    ["delete", "spaces/A", target, "--mentions="], ["history", "spaces/A", "--mentions="], ["upload", "spaces/A", "--mentions="],
] { check(error { _ = try Command(bad) } != "", "accepted \(bad)") }
check(error { _ = try Command(["edit", "spaces/A", target, "--mentions=users/2"]) }.contains("edit cannot mention"), "edits take nobody")

// Chosen mentions: sending
let chat = "MARKUP_SYNTAX_CHAT"
let namesakes = #"{"memberships":[{"member":{"name":"users/4","displayName":"Sam"}},{"member":{"name":"users/5","displayName":"Sam"}},{"member":{"name":"users/6"}}]}"#
func roomServer(_ members: String) -> (Stub.Call) -> Stub.Answer? {
    { $0.method == "GET" ? (200, members) : (200, #"{"name":"spaces/A/messages/9","thread":{"name":"spaces/A/threads/T"}}"#) }
}
Stub.answer(roomServer(namesakes))
let formatted = "<users/5>: *bold* _it_ `@Sam <b>` <https://x.example|link>\n> @Sam @all @Bea Li a@b.com <users/6><users/5> "
failure = await attempt(["send", "spaces/A", "--mentions=users/5,users/6"], formatted + ":tada:")
check(failure.isEmpty && Stub.calls.map(\.method) == ["GET", "POST"], "chosen send \(failure)")
check(Stub.calls[0].url.path == "/v1/spaces/A/members", "members of the same room")
check(Stub.calls.last?.json == ["text": formatted + "🎉", "markupSyntax": chat] as NSDictionary, "only emoji change, and only chosen people are active")
Stub.answer(roomServer(namesakes))
failure = await attempt(["reply", "spaces/A", thread, "--mentions=users/4"], "ok <users/4>")
check(failure.isEmpty && Stub.calls.last?.json == ["text": "ok <users/4>", "markupSyntax": chat, "thread": ["name": thread]], "chosen reply \(failure)")
check(Stub.calls.last?.query("messageReplyOption") == "REPLY_MESSAGE_OR_FAIL", "chosen reply never falls back")

// Nobody chosen: names stay text and nobody is looked up, even with an empty cache.
cache.rosters = [:]
let plain = "@all @Sam @Bea Li, users/2 </Users/me> a < b <customEmojis/:cat:>"
for command in [["send", "spaces/A"], ["reply", "spaces/A", thread], ["edit", "spaces/A", target]] {
    Stub.answer(roomServer(namesakes))
    failure = await attempt(command + ["--mentions="], plain + " :tada:")
    let json = Stub.calls.first?.json
    check(failure.isEmpty && Stub.calls.count == 1 && Stub.calls[0].method != "GET", "nobody chosen: \(command[0]) \(failure)")
    check(json?["text"] as? String == plain + " 🎉" && json?["markupSyntax"] as? String == chat, "names stay text: \(command[0])")
}
check(Stub.calls[0].query("updateMask") == "text", "Google refuses markupSyntax in the mask")

let markdown = "## Changes\n\n1. **Ready** :tada:\n2. `:tada:`\n\n```swift\n:heart: **test**\n```\n\n```\n| :joy: | 💡 |\n```"
for command in [["send", "spaces/A"], ["reply", "spaces/A", thread], ["edit", "spaces/A", target]] {
    Stub.answer(roomServer(namesakes))
    failure = await attempt(command + ["--mentions="], markdown)
    let json = Stub.calls.first?.json
    check(failure.isEmpty && Stub.calls.count == 1 && json?["markupSyntax"] as? String == "MARKUP_SYNTAX_MARKDOWN" &&
          json?["text"] as? String == markdown.replacingOccurrences(of: "Ready** :tada:", with: "Ready** 🎉"),
          "format \(command[0]) and leave inline code, fences and aligned tables alone: \(failure)")
}
check(Stub.calls[0].query("updateMask") == "text", "even Markdown edits change only the text")
Stub.answer(roomServer(namesakes))
failure = await attempt(["send", "spaces/A", "--mentions=users/4"], "**Review** <users/4> `**keep**`")
check(failure.isEmpty && Stub.calls.last?.json == ["text": "*Review* <users/4> `**keep**`", "markupSyntax": chat] as NSDictionary,
      "selected people stay in Chat syntax")
check(expandShortcodes("`x :wave:` :tada::heart: a:joy:b std::joy::x https://example.org/:heart: HTTP://e/:joy:") ==
      "`x :wave:` 🎉❤️ a:joy:b std::joy::x https://example.org/:heart: HTTP://e/:joy:", "adjacent, embedded and linked shortcodes")
for code in ["``:joy: ` :wave:``", "~~~~py\n~~~\n:wave:\n~~~~", "````\n```\n:joy:\n````", "```\n:wave:", "`:wave:"] {
    check(expandShortcodes(code) == code, "protect incomplete, nested and long code delimiters")
}

// Refused before any request
for (ids, text, reason) in [
    ("", "<users/2>", "not chosen"), ("", "<users/all>", "not chosen"), ("", "x `<users/all>`", "not chosen"),
    ("users/2", "<users/2> <users/3>", "not chosen"), ("users/2", "<users/2> <users/all>", "not chosen"),
    ("users/2", "<users/2> <users/22>", "not chosen"), ("users/2", "<users/2> <users/a@b.com>", "not chosen"),
    ("users/2", "<users/2> <Users/2>", "not chosen"), ("users/2", "<users/2> < users/2>", "not chosen"),
    ("users/2", "<users/2> <users/2 >", "not chosen"), ("users/2", "<users/2> <users/2|Bea>", "not chosen"),
    ("users/2", "<users/2> <users/", "not chosen"), ("users/2", "<users/2<users/2>", "not chosen"),
    ("", #"<chat-user data-user="users/all">"#, "not chosen"), ("", #"<CHAT-USER data-email="a@b.com"/>"#, "not chosen"),
    ("", "\u{600}<users/all>", "not chosen"), ("", "<users/all>\u{301}", "not chosen"), ("", "\r\n<users/all>", "not chosen"),
    ("", "<https://x.example|<users/all>>", "not chosen"),
    ("users/2", "hi @Bea Li", "does not contain <users/2>"), ("users/2,users/3", "<users/2>", "does not contain <users/3>"),
    ("users/2", "users/2", "does not contain"), ("users/2", "&lt;users/2&gt;", "does not contain"),
    ("users/2", "`<users/2>`", "backquotes"), ("users/2", "```\n<users/2>\n```", "backquotes"),
    ("users/2", "<users/2> `a <users/2>`", "backquotes"),
    ("users/2", "~~~\n<users/2>\n~~~", "code block"), ("users/2", "````\n```\n<users/2>\n````", "code block"),
] {
    Stub.answer(roomServer(directory))
    failure = await attempt(["send", "spaces/A", "--mentions=" + ids], text)
    check(failure.contains(reason) && failure.contains("nothing was sent") && Stub.calls.isEmpty, "\(ids) \(text): \(failure)")
    check(!failure.contains("a@b.com"), "errors do not repeat the message")
}
Stub.answer { _ in (200, "{}") }
failure = await attempt(["edit", "spaces/A", target, "--mentions="], "<users/2>")
check(failure.contains("not chosen") && Stub.calls.isEmpty, "a pasted mention in an edit is refused")
failure = await attempt(["send", "spaces/A", "--mentions="], String(repeating: "🎉", count: 8_001))
check(failure == "message too long" && Stub.calls.isEmpty, "limit applies to chosen mentions")

// Membership is checked in this room, now
cache.rosters["spaces/A"] = Cache.Roster(users: ["users/2"], at: Date())
Stub.answer(roomServer(namesakes))
failure = await attempt(["send", "spaces/A", "--mentions=users/4,users/2"], "<users/4> <users/2>")
check(failure.contains("users/2 was not found") && Stub.calls.map(\.method) == ["GET"], "somebody who left, despite the cache")
check(cache.rosters["spaces/A"]?.users == ["users/4", "users/5", "users/6"], "the fresh list is kept")
Stub.answer { call in
    if call.method != "GET" { return (200, #"{"name":"spaces/A/messages/9"}"#) }
    return call.query("pageToken") == nil ? (200, #"{"memberships":[],"nextPageToken":"n"}"#) : (200, directory)
}
failure = await attempt(["send", "spaces/A", "--mentions=users/2"], "<users/2>")
check(failure.isEmpty && Stub.calls.map(\.method) == ["GET", "GET", "POST"], "later member pages")
for status in [403, 404, 429, 500] {
    Stub.answer { $0.method == "GET" ? (status, "{}") : (200, "{}") }
    failure = await attempt(["send", "spaces/A", "--mentions=users/2"], "<users/2>")
    check(failure.contains("nothing was sent") && Stub.calls.allSatisfy { $0.method == "GET" }, "members refused with \(status): \(failure)")
}
Stub.answer { _ in nil }
failure = await attempt(["send", "spaces/A", "--mentions=users/2"], "<users/2>")
check(failure.contains("cannot look up mentions") && Stub.calls.allSatisfy { $0.method == "GET" }, "no connection, no message")

// Without the option nothing changes
Stub.answer(roomServer(directory))
failure = await attempt(["send", "spaces/A"], "<users/3> <users/all>")
check(failure.isEmpty && Stub.calls.count == 1 && Stub.calls[0].json == ["text": "<users/3> <users/all>"], "raw markup still passes without the option")

// Message input
func input(_ data: Data) throws -> String {
    let pipe = Pipe()
    DispatchQueue.global().async { try? pipe.fileHandleForWriting.write(contentsOf: data); try? pipe.fileHandleForWriting.close() }
    return try readMessage(from: pipe.fileHandleForReading)
}
check(try input(Data("hé :tada: :nope:\n".utf8)) == "hé :tada: :nope:\n", "stdin text")
check(expandShortcodes("hé :tada: :nope:") == "hé 🎉 :nope:", "shortcodes become emoji")
check(sortable("2026-01-02T09:05:06Z") < sortable("2026-01-02T09:05:06.1Z")
    && sortable("2026-01-02T09:05:06.123Z") == sortable("2026-01-02T09:05:06.123999Z"), "timestamps compare")
check(error { _ = try input(Data(" \n".utf8)) } == "message is empty", "empty message")
check(error { _ = try input(Data([0xFF, 0xFE])) }.contains("UTF-8"), "invalid UTF-8")
check(try input(Data(repeating: 97, count: 32_000)).count == 32_000, "largest message")
check(error { _ = try input(Data(repeating: 97, count: 32_001)) } == "message too long", "too long")

// Text helpers
let clock = Clock(zone: TimeZone(identifier: "UTC")!)
for stamp in ["2026-01-02T09:05:06Z", "2026-01-02T09:05:06.1Z", "2026-01-02T09:05:06.123456789Z", "2026-01-02T10:05:06.12+01:00"] {
    check(clock.read(stamp) == ("2026-01-02", "09:05"), "time \(stamp)")
}
check(Clock(zone: TimeZone(identifier: "Asia/Tokyo")!).read("2026-12-31T15:00:00Z") == ("2027-01-01", "00:00"), "local day")
check(clock.read(nil) == ("", "") && clock.read("nonsense") == ("", ""), "no time")
check(clean("a\u{1B}[31mb\nc", limit: 9) == "a[31mbc", "control characters")

// Client file
let folder = URL.temporaryDirectory.appending(path: "splack-google-tests-\(getpid())")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let file = folder.appending(path: "google.json")
func load(_ json: String) throws -> Installed { try Data(json.utf8).write(to: file); return try Installed.load(from: file) }
let installed = try load(#"{"installed":{"client_id":"12-ab.apps.googleusercontent.com","client_secret":"x","token_uri":"https://evil.example"}}"#)
check(installed == Installed(client_id: "12-ab.apps.googleusercontent.com", client_secret: "x"), "client file")
check(error { _ = try load(#"{"web":{"client_id":"1.apps.googleusercontent.com"}}"#) }.contains("Desktop app"), "web client")
check(error { _ = try load(#"{"installed":{"client_id":"nope"}}"#) }.contains("client ID"), "bad client ID")
check(error { _ = try load("[]") }.contains("not an OAuth client file"), "not a client file")
check(error { _ = try Installed.load(from: folder.appending(path: "none")) }.contains("GOOGLE.md"), "missing client file")

// Files on messages
let fileID = "spaces/A/messages/1/attachments/AAT=="
let stored = #"{"name":"\#(fileID)","contentName":"../pl\u202Ean.pdf","contentType":"application/pdf","source":"UPLOADED_CONTENT","attachmentDataRef":{"resourceName":"Ab+/c d?x=1#y"}}"#
let onDrive = #"{"name":"spaces/A/messages/1/attachments/D","contentName":"Notes","source":"DRIVE_FILE","driveDataRef":{"driveFileId":"d-1"}}"#
Stub.answer { _ in (200, #"{"messages":["# + message("1", "T", extra: #","attachment":[\#(stored),\#(onDrive)]"#) + "]}") }
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.messages[0].files.map(\.id) == [fileID], "only files that download can fetch")
check(result.messages[0].files[0].name == "-plan.pdf" && result.messages[0].files[0].size == 0, "file name and size")
check(result.messages[0].text == "text 1\n[file: Notes https://drive.google.com/open?id=d-1]", "Drive files stay in the text")
Stub.answer { _ in (200, #"{"messages":[{"name":"spaces/A/messages/1","attachment":[\#(stored)]}]}"#) }
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.messages[0].text.isEmpty && result.messages[0].files.count == 1, "a file alone has no text")
check(safeFileName(String(repeating: "a", count: 300) + ".pdf").count == 120 && safeFileName("...") == "Untitled", "file names")

// Download
let saved = folder.appending(path: "saved.pdf")
try Data("old".utf8).write(to: saved)
func fetch(_ id: String = fileID) async -> String {
    do {
        return try await download(id, client: { api }, choose: { name in
            check(name == "-plan.pdf", "suggested name")
            return saved
        }).error
    } catch { return describe(error) }
}
func content(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
func downloadServer(_ status: Int, _ body: String, _ file: String = stored) -> (Stub.Call) -> Stub.Answer? {
    { $0.url.path.hasPrefix("/v1/media/") ? (status, body) : (200, #"{"attachment":[\#(file)]}"#) }
}
let photoFile = stored.replacingOccurrences(of: "application/pdf", with: "image/png").replacingOccurrences(of: ".pdf", with: ".png")
let previewPNG = "base64:iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
Stub.answer { _ in (200, #"{"messages":[{"name":"spaces/A/messages/1","attachment":[\#(photoFile)]}]}"#) }
result = await history(room: "spaces/A", me: me, client: api, cache: &cache)
check(result.messages.first?.files.first?.image == true, "an uploaded picture can open in the viewer")
Stub.answer(downloadServer(200, previewPNG, photoFile))
let openedPhoto = try await previewFile(fileID, client: api)
check(openedPhoto.thumbnail?.hasPrefix("iVBOR") == true && openedPhoto.shots == nil && content(saved) == "old", "a preview is separate from downloads and drafts")
check(Stub.calls.count == 2 && Stub.calls.allSatisfy { $0.method == "GET" && $0.url.host == "chat.googleapis.com" && $0.authorization == "Bearer secret-token" } &&
      Stub.calls.last?.url.percentEncodedPath == "/v1/media/Ab%2B/c%20d%3Fx%3D1%23y", "the preview uses the same trusted media path")
for (status, body, file, count) in [(200, previewPNG, stored, 1), (200, previewPNG, onDrive, 1),
                                     (302, previewPNG, photoFile, 2), (200, "<html>", photoFile, 2), (200, "invalid", photoFile, 2)] {
    Stub.answer(downloadServer(status, body, file))
    let refusal = try? await previewFile(fileID, client: api)
    check(refusal == nil && Stub.calls.count == count && content(saved) == "old", "rejects redirects, malformed media and non-images")
}
Stub.answer(downloadServer(403, #"{"error":{"status":"PERMISSION_DENIED","message":"private detail"}}"#))
failure = await fetch()
check(failure == "Google error (media.download): PERMISSION_DENIED" && content(saved) == "old", "a failed download keeps the old file")
Stub.answer(downloadServer(200, "<html>sign in</html>"))
failure = await fetch()
check(failure.contains("web page") && content(saved) == "old", "a sign-in page is not saved")
Stub.answer(downloadServer(302, ""))
failure = await fetch()
check(failure.contains("HTTP 302") && content(saved) == "old", "redirects are refused")
Stub.answer(downloadServer(200, "new bytes"))
failure = await fetch()
check(failure.isEmpty && content(saved) == "new bytes", "download \(failure)")
check(Stub.calls[0].url.path == "/v1/spaces/A/messages/1", "looks up the message")
check(Stub.calls[1].url.percentEncodedPath == "/v1/media/Ab%2B/c%20d%3Fx%3D1%23y" && Stub.calls[1].query("alt") == "media", "media name is encoded")
check(Stub.calls[1].url.host == "chat.googleapis.com" && Stub.calls[1].authorization == "Bearer secret-token", "media host")
let quarantine = try saved.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
check(quarantine?[kLSQuarantineAgentNameKey as String] as? String == "Splack", "marked as downloaded")
Stub.answer(downloadServer(200, "x", onDrive))
failure = await fetch("spaces/A/messages/1/attachments/D")
check(failure.contains("Google Drive") && Stub.calls.count == 1, "Drive files are refused")
failure = await fetch()
check(failure.contains("no longer available"), "missing file")
for bad in ["", "a//b", "../x", "a/./b", String(repeating: "a", count: 5_000)] {
    check(Client.mediaPath(bad) == nil, "rejects media name \(bad.prefix(9))")
}

// Upload
let picture = folder.appending(path: "pic.png")
try Data([0, 1, 2, 13, 10, 255]).write(to: picture)
func share(_ url: URL, thread: String? = nil) async -> String {
    do { return try await upload(url, room: "spaces/A", thread: thread, client: { api }).error } catch { return describe(error) }
}
func leftovers() -> Int {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
    return names.count { $0.hasPrefix("splack-") && !$0.hasPrefix("splack-google-tests") }
}
let before = leftovers()
let uploadServer: (Stub.Call) -> Stub.Answer? = { call in
    call.url.path.hasPrefix("/upload/")
        ? (200, #"{"attachmentDataRef":{"attachmentUploadToken":"tok"}}"#)
        : (200, #"{"name":"spaces/A/messages/9","thread":{"name":"spaces/A/threads/T"}}"#)
}
Stub.answer(uploadServer)
failure = await share(picture, thread: "spaces/A/threads/T")
check(failure.isEmpty && Stub.calls.count == 2, "upload \(failure)")
let sentFile = Stub.calls[0]
check(sentFile.url.path == "/upload/v1/spaces/A/attachments:upload" && sentFile.query("uploadType") == "multipart", "upload URL")
let mark = sentFile.type?.components(separatedBy: "boundary=").last ?? ""
let expected = Data("--\(mark)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{\"filename\":\"pic.png\"}\r\n--\(mark)\r\nContent-Type: image/png\r\n\r\n".utf8)
    + Data([0, 1, 2, 13, 10, 255]) + Data("\r\n--\(mark)--\r\n".utf8)
check(sentFile.type?.hasPrefix("multipart/related; ") == true && sentFile.body == expected, "upload body")
check(Stub.calls[1].json == ["thread": ["name": "spaces/A/threads/T"], "attachment": [["attachmentDataRef": ["attachmentUploadToken": "tok"]]]], "message with a file")
Stub.answer { _ in (400, #"{"error":{"status":"INVALID_ARGUMENT"}}"#) }
failure = await share(picture)
check(failure == "Google error (media.upload): INVALID_ARGUMENT" && Stub.calls.count == 1, "nothing is posted after a failed upload")
Stub.answer { _ in (200, #"{"attachmentDataRef":{}}"#) }
failure = await share(picture)
check(failure.contains("unexpected response") && Stub.calls.count == 1, "an upload needs a reference")
let odd = folder.appending(path: "empty.txt")
try Data().write(to: odd)
Stub.answer(uploadServer)
failure = await share(odd); check(failure.contains("empty"), "empty file")
failure = await share(folder); check(failure.contains("not folders"), "folder")
let huge = folder.appending(path: "huge.bin")  // sparse, so it takes no space
FileManager.default.createFile(atPath: huge.path, contents: nil)
try FileHandle(forWritingTo: huge).truncate(atOffset: UInt64(Limit.uploadBytes) + 1)
failure = await share(huge); check(failure.contains("200 MB"), "file too large")
check(Stub.calls.isEmpty, "refused files are never sent")
var usage = rusage()
getrusage(RUSAGE_SELF, &usage)
check(usage.ru_maxrss < 150 * 1024 * 1024, "copying 200 MB stays in bounded memory: \(usage.ru_maxrss >> 20) MB")
check(leftovers() == before, "temporary files are removed")

// Multipart staging lives in a private folder, and stale or dead-helper leftovers are swept before a new upload.
do {
    let stagingPackage = try multipart(picture, name: "pic.png", boundary: "splack-" + UUID().uuidString)
    check(stagingPackage.deletingLastPathComponent().lastPathComponent == UploadStaging.folderName,
          "multipart stages in its own upload folder")
    try? FileManager.default.removeItem(at: stagingPackage)
    let root = folder.appending(path: "upload-staging")
    let staging = try UploadStaging.prepare(root: root)
    let permissions = try FileManager.default.attributesOfItem(atPath: staging.path)[.posixPermissions] as? Int
    check(permissions == 0o700, "upload staging is private: \(permissions ?? -1)")
    let stale = staging.appending(path: "legacy-stale")
    let crashed = staging.appending(path: "999999-1-1-dead")
    let live = staging.appending(path: UploadStaging.fileName())
    for item in [stale, crashed, live] { try Data("partial".utf8).write(to: item) }
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3 * 3600)], ofItemAtPath: stale.path)
    _ = try UploadStaging.prepare(root: root)
    check(!FileManager.default.fileExists(atPath: stale.path), "old upload staging files are swept")
    check(!FileManager.default.fileExists(atPath: crashed.path), "dead helper upload staging files are swept")
    check(FileManager.default.fileExists(atPath: live.path), "a live helper's upload staging file stays")
    try? FileManager.default.removeItem(at: root)
}

// Several attachments and a caption are one message.
let second = folder.appending(path: "src")
try Data("second".utf8).write(to: second)
@MainActor func shareBoth(_ caption: String = "", thread: String? = nil, mentions: [String]? = []) async -> String {
    var local = cache
    do {
        return try await shareFiles(
            [(picture, "a.png"), (second, "b.pdf")], room: "spaces/A", thread: thread, caption: caption, mentions: mentions,
            cache: &local, client: { api }).error
    } catch { return describe(error) }
}
let token: [String: Any] = ["attachmentDataRef": ["attachmentUploadToken": "tok"]]
Stub.answer(uploadServer)
failure = await shareBoth("two :tada:", thread: "spaces/A/threads/T")
check(failure.isEmpty && Stub.calls.map { $0.url.path } == ["/upload/v1/spaces/A/attachments:upload", "/upload/v1/spaces/A/attachments:upload", "/v1/spaces/A/messages"], "one message for two files \(failure)")
check(Stub.calls[1].body.range(of: Data("{\"filename\":\"b.pdf\"}\r\n".utf8)) != nil && Stub.calls[1].body.range(of: Data("application/pdf".utf8)) != nil, "the shown name and its type")
check(Stub.calls.last?.json == ["text": "two 🎉", "markupSyntax": chat, "thread": ["name": "spaces/A/threads/T"], "attachment": [token, token]] as NSDictionary, "caption and files together")
Stub.answer(uploadServer)
failure = await shareBoth()
check(failure.isEmpty && Stub.calls.last?.json == ["attachment": [token, token]] as NSDictionary, "no caption")
Stub.answer(roomServer(namesakes))
failure = await shareBoth("hi <users/77>", mentions: ["users/77"])
check(failure.contains("not found") && Stub.calls.allSatisfy { $0.method == "GET" }, "a stranger is refused before any file is sent")
Stub.answer { call in
    call.url.path.hasPrefix("/upload/") ? (200, #"{"attachmentDataRef":{"attachmentUploadToken":"tok"}}"#)
        : (200, #"{"name":"spaces/A/messages/9","thread":{"name":"spaces/A/threads/T"},"attachment":[{"name":"x"}]}"#)
}
failure = await shareBoth("x")
check(failure.hasPrefix("message sent, but") && failure.contains("1 of 2"), "a dropped attachment is reported: \(failure)")
Stub.answer { call in call.url.path.hasPrefix("/upload/") ? nil : (200, "{}") }
failure = await shareBoth("x")
check(!failure.contains("may have been") && Stub.calls.count == 1, "a failed upload posts nothing: \(failure)")
Stub.answer { call in call.url.path.hasPrefix("/upload/") ? (200, #"{"attachmentDataRef":{"attachmentUploadToken":"tok"}}"#) : nil }
failure = await shareBoth("x")
let attempts = Stub.calls.filter { $0.url.path.hasSuffix("/messages") }
check(failure.contains("may have been sent") && attempts.count == 2 && attempts[0].query("requestId") == attempts[1].query("requestId"), "a lost reply is retried once under the same ID: \(failure)")
check(leftovers() == before, "temporary files are removed after sharing")

// Cache file
let cacheFile = folder.appending(path: "new/names.json")
cache.save(to: cacheFile)
check(Cache.load(account: me, from: cacheFile).users == cache.users, "cache round trip")
check(Cache.load(account: "users/5", from: cacheFile).users.isEmpty, "another account's cache is ignored")
let mode = try FileManager.default.attributesOfItem(atPath: cacheFile.path)[.posixPermissions] as? Int
check(mode == 0o600, "cache is private")
do {
    let loaded = Cache.load(account: me, from: cacheFile)
    let before = try FileManager.default.attributesOfItem(atPath: cacheFile.path)[.modificationDate] as! Date
    try await Task.sleep(for: .milliseconds(50))
    var current = loaded
    if current != loaded { current.prune(); current.save(to: cacheFile) }
    let after = try FileManager.default.attributesOfItem(atPath: cacheFile.path)[.modificationDate] as! Date
    check(before == after, "an unchanged cache is not rewritten")
    current.holdReactions(.rateLimited(method: "reactions.list", retryAfter: 3600))
    current.save(to: cacheFile)
    var slow = loaded
    slow.holdReactions(.rateLimited(method: "reactions.list", retryAfter: 30))
    slow.save(to: cacheFile)
    let held = Cache.load(account: me, from: cacheFile)
    check((held.reactionsAfter?.timeIntervalSinceNow ?? 0) > 3500, "an older cache save preserves a longer reactions wait")
    check(Cache.load(account: "users/5", from: cacheFile).reactionsAfter == nil, "a wait only belongs to the signed-in account")
    let linked = folder.appending(path: "linked")
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: cacheFile.deletingLastPathComponent())
    let linkedFile = linked.appending(path: "names.json")
    check(Cache.load(account: me, from: linkedFile).users.isEmpty, "a linked cache folder is ignored")
    Cache.delete(linkedFile)
    check(FileManager.default.fileExists(atPath: cacheFile.path), "deleting a cache does not follow a linked folder")
    var large = Cache(account: me)
    for i in 0..<(Limit.cachedReactions + 5) {
        large.reactions["m\(i)"] = Cache.Reactions(
            summary: "\(i)", mine: [], at: Date(timeIntervalSince1970: Double(i)))
    }
    large.prune()
    check(large.reactions.count == Limit.cachedReactions && large.reactions["m0"] == nil
          && large.reactions["m\(Limit.cachedReactions + 4)"] != nil, "prune keeps the newest reactions")

    // Concurrent helpers save different fields without losing each other's work or overwriting newer entries.
    let mergeFile = folder.appending(path: "merged/cache.json")
    let old = Date(timeIntervalSince1970: 100)
    var base = Cache(account: me)
    base.users["users/1"] = "One"
    base.rooms["spaces/A"] = Cache.Entry(name: "Old", user: "", at: old)
    base.unread["spaces/A"] = Cache.Unread(active: "2026-01-02T09:00:00.000", read: "", unread: true)
    base.rosters["spaces/A"] = Cache.Roster(users: ["users/1"], at: old)
    base.reactions["m1"] = Cache.Reactions(summary: "👍", mine: [], at: old)
    base.holdReactions(.rateLimited(method: "reactions.list", retryAfter: 1800))
    base.save(to: mergeFile)
    var first = Cache.load(account: me, from: mergeFile)
    var second = Cache.load(account: me, from: mergeFile)
    first.users["users/2"] = "Two"
    first.rooms["spaces/A"] = Cache.Entry(name: "New", user: "", at: Date(timeIntervalSince1970: 200))
    first.unread["spaces/A"] = Cache.Unread(active: "2026-01-02T10:00:00.000", read: "", unread: true)
    first.rosters["spaces/B"] = Cache.Roster(users: ["users/2"], at: Date(timeIntervalSince1970: 200))
    first.reactions["m1"] = Cache.Reactions(summary: "🎉", mine: ["users/1"], at: Date(timeIntervalSince1970: 200))
    first.holdReactions(.rateLimited(method: "reactions.list", retryAfter: 3600))
    second.users["users/3"] = "Three"
    second.rooms["spaces/B"] = Cache.Entry(name: "Other", user: "users/3", at: Date(timeIntervalSince1970: 300))
    second.unread["spaces/B"] = Cache.Unread(active: "2026-01-02T09:30:00.000", read: "2026-01-02T09:10:00.000", unread: false)
    second.rosters["spaces/C"] = Cache.Roster(users: ["users/3"], at: Date(timeIntervalSince1970: 300))
    second.reactions["m2"] = Cache.Reactions(summary: "👀", mine: [], at: Date(timeIntervalSince1970: 150))
    first.save(to: mergeFile)
    second.save(to: mergeFile)
    let merged = Cache.load(account: me, from: mergeFile)
    check(merged.users == ["users/1": "One", "users/2": "Two", "users/3": "Three"], "concurrent names merge: \(merged.users)")
    check(merged.rooms["spaces/A"]?.name == "New" && merged.rooms["spaces/B"]?.name == "Other"
          && merged.rooms["spaces/A"]?.at == Date(timeIntervalSince1970: 200), "concurrent rooms merge by recency")
    check(merged.unread["spaces/A"]?.active == "2026-01-02T10:00:00.000" && merged.unread["spaces/B"]?.active == "2026-01-02T09:30:00.000",
          "concurrent unread states merge by recency")
    check(merged.rosters["spaces/B"]?.at == Date(timeIntervalSince1970: 200) && merged.rosters["spaces/C"]?.at == Date(timeIntervalSince1970: 300),
          "concurrent rosters merge")
    check(merged.reactions["m1"]?.summary == "🎉" && merged.reactions["m2"]?.summary == "👀", "concurrent reactions merge by recency")
    check((merged.reactionsAfter?.timeIntervalSinceNow ?? 0) > 3500, "the longer reactions wait survives a concurrent save")

    // Pruning also bounds rooms and unread states by recency.
    var bounded = Cache(account: me)
    for i in 0..<(Limit.cachedRooms + 4) {
        bounded.rooms["spaces/R\(i)"] = Cache.Entry(name: "R", user: "", at: Date(timeIntervalSince1970: Double(i)))
    }
    for i in 0..<(Limit.cachedUnread + 4) {
        let active = String(format: "2026-01-02T%02d:%02d:%02d.000", 8 + i / 3600, (i / 60) % 60, i % 60)
        bounded.unread["spaces/U\(i)"] = Cache.Unread(active: active, read: "", unread: true)
    }
    bounded.prune()
    check(bounded.rooms.count == Limit.cachedRooms && bounded.rooms["spaces/R0"] == nil
          && bounded.rooms["spaces/R\(Limit.cachedRooms + 3)"] != nil, "prune keeps the newest rooms")
    check(bounded.unread.count == Limit.cachedUnread && bounded.unread["spaces/U0"] == nil
          && bounded.unread["spaces/U\(Limit.cachedUnread + 3)"] != nil, "prune keeps the newest unread states")
}

// Resource identity must match before rendering, caching or looking up reactions.
do {
    var local = Cache(account: me)
    for foreign in [message("x", "U", extra: rich),
                    message("x", "T", extra: rich).replacingOccurrences(of: "spaces/A/messages", with: "spaces/B/messages")] {
        Stub.answer { _ in (200, #"{"messages":[\#(foreign)]}"#) }
        let page = await replies(room: "spaces/A", thread: thread, me: me, client: api, cache: &local)
        check(!page.error.isEmpty && page.messages.isEmpty && Stub.calls.count == 1 && local.users.isEmpty,
              "reject foreign thread results before enrichment")
    }
    Stub.answer { _ in (200, #"{"messages":[\#(message("x", "T").replacingOccurrences(of: "spaces/A", with: "spaces/B"))]}"#) }
    let page = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(!page.error.isEmpty && page.messages.isEmpty, "reject foreign history")
    Stub.answer { _ in (200, #"{"messages":[\#(message("2", "T", extra: #","attachment":[\#(stored)]"#))]}"#) }
    let attachments = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(attachments.messages.first?.files.isEmpty == true, "a different message's attachment is not downloadable")
}

// An observed change invalidates ownership even when a later count matches again.
do {
    var local = Cache(account: me)
    for phase in 0...2 {
        Stub.answer { call in
            if call.url.path.hasSuffix("/reactions") {
                return (200, phase == 0 ? #"{"reactions":[{"emoji":{"unicode":"👍"}}]}"# : "{}")
            }
            let row = message("m", "T", extra: phase == 1 ? "" : #","emojiReactionSummaries":[{"emoji":{"unicode":"👍"},"reactionCount":1}]"#)
            return (200, #"{"messages":[\#(row)]}"#)
        }
        let page = await history(room: "spaces/A", me: me, client: api, cache: &local)
        if phase == 2 {
            check(Stub.calls.count == 2 && page.messages.first?.reactions.first?.mine == false,
                  "someone else's new reaction is not the old one")
        }
    }
}

// The app pauses the account on UNAUTHENTICATED. A room-level denial is different.
for (status, payload, expected) in [
    (401, "{}", "UNAUTHENTICATED"),
    (403, #"{"error":{"status":"PERMISSION_DENIED","message":"private"}}"#, "PERMISSION_DENIED"),
    (403, #"{"error":{"status":"PERMISSION_DENIED","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#, "run `google login`"),
    (429, "{}", "rate limited"),
] {
    Stub.answer { _ in (status, payload) }
    let output = await history(room: "spaces/A", me: me, client: api, cache: &cache)
    check(output.error.contains(expected) && !output.error.contains("private") && Stub.calls.count == 1,
          "history refusal \(status): \(output.error)")
    let code: ErrorCode? = status == 401 ? .signedOut : expected.contains("google login") ? .permissionMissing : nil
    check(output.errorCode == code, "history code \(status)")
    let listed = await list(me: me, client: api, cache: &cache)
    check(listed.errorCode == code && listed.error.contains(expected), "list code \(status): \(listed.error)")
    // Finding out whom a message mentions fails before anything is sent. A plain denial only means unknown members.
    guard code != nil else { continue }
    var fresh = Cache(account: me)
    do {
        _ = try await roster(of: "spaces/A", client: api, cache: &fresh)
        check(false, "the lookup is refused")
    } catch {
        let refused = Output(failure: error)
        check(refused.error.hasPrefix("cannot look up mentions, so nothing was sent: ") && refused.errorCode == code, "mention code \(status)")
    }
}

// How long to wait, and whether it is a rate limit at all
do {
    /// The seconds in an error, or -1 when it names none.
    func wait(_ error: String) -> Int { error.firstMatch(of: #/retry after (\d+)s/#).flatMap { Int($0.1) } ?? -1 }
    func near(_ seconds: Int) -> ClosedRange<Int> { seconds + Limit.retryJitter.lowerBound...seconds + Limit.retryJitter.upperBound }
    func reasons(_ status: String, details: String = "", errors: String = "") -> String {
        #"{"error":{"code":403,"message":"private","status":"\#(status)","details":[\#(details)],"errors":[\#(errors)]}}"#
    }
    var local = Cache(account: me)
    func read(_ status: Int, _ json: String, _ headers: [String: String] = [:]) async -> String {
        Stub.headers = headers
        defer { Stub.headers = [:] }
        Stub.answer { _ in (status, json) }
        let output = await history(room: "spaces/A", me: me, client: api, cache: &local)
        check(Stub.calls.count == 1 && !output.error.contains("private"), "one request for \(status): \(output.error)")
        return output.error
    }
    for json in [reasons("RESOURCE_EXHAUSTED"), reasons("PERMISSION_DENIED", details: #"{},{"reason":"RATE_LIMIT_EXCEEDED"}"#),
                 reasons("PERMISSION_DENIED", errors: #"{"reason":"rateLimitExceeded"}"#),
                 #"{"error":{"code":403,"errors":[{"domain":"usageLimits","reason":"userRateLimitExceeded"}]}}"#] {
        let error = await read(403, json, ["Retry-After": "30"])
        check(error.hasPrefix("rate limited by Google (messages.list)") && near(30).contains(wait(error)), "403 limit: \(error)")
    }
    for json in [reasons("PERMISSION_DENIED"), reasons("PERMISSION_DENIED", details: #"{"reason":"SERVICE_DISABLED"}"#),
                 reasons("PERMISSION_DENIED", errors: #"{"reason":"quotaExceeded"}"#), reasons("PERMISSION_DENIED", errors: #"{"reason":7}"#),
                 #"{"error":{"status":"PERMISSION_DENIED","message":"rateLimitExceeded"}}"#, "<html>"] {
        let error = await read(403, json, ["Retry-After": "30"])
        check(!error.isEmpty && !error.contains("rate limited") && wait(error) == -1, "403 refusal: \(error)")
    }
    let date = "Wed, 30 Dec 2026 10:00:00 GMT"
    for (header, seconds) in [("90", 90), (" 0 ", 0), ("99999999999999999999", Limit.retrySeconds), ("-5", nil), ("+5", nil), ("1.5", nil), ("soon", nil), ("", nil),
                              ("Wed, 30 Dec 2026 10:02:00 GMT", 120), ("Wed, 30 Dec 2026 09:00:00 GMT", 0), ("Fri, 30 Dec 2050 10:00:00 GMT", Limit.retrySeconds)] as [(String, Int?)] {
        let headers = ["Retry-After": header, "Date": date]
        var error = await read(429, "{}", headers)
        check(error.hasPrefix("rate limited") && near(seconds ?? Limit.retryDefault).contains(wait(error)), "429 with \(header): \(error)")
        error = await read(503, #"{"error":{"status":"UNAVAILABLE"}}"#, headers)
        check(error.hasPrefix("Google error (messages.list): UNAVAILABLE") && (seconds.map { near($0).contains(wait(error)) } ?? (wait(error) == -1)), "503 with \(header): \(error)")
    }
    var error = await read(429, "{}")
    check(near(Limit.retryDefault).contains(wait(error)), "a minute unless told otherwise: \(error)")
    error = await read(503, "<html>", ["Retry-After": "30"])
    check(error.hasPrefix("Google returned HTTP 503 (messages.list)") && near(30).contains(wait(error)), "503 without a payload: \(error)")

    // A later refusal can ask for a longer wait than the first.
    let short = GoogleError.rateLimited(method: "members.list", retryAfter: 60)
    let long = GoogleError.unavailable(method: "messages.list", code: nil, retryAfter: 3600)
    let expired = GoogleError.api(method: "spaces.list", code: "UNAUTHENTICATED", reason: nil)
    for (one, two) in [(short, long), (long, short)] {
        let requests = await fanOut([one, two]) { problem -> Int in throw problem }
        check(requests.error?.delay == 3600 && GoogleError.combining(one, two)?.delay == 3600, "keep the longest of simultaneous waits")
        check(GoogleError.combining(one, expired)?.isSignedOut == true && GoogleError.combining(expired, two)?.isSignedOut == true, "an expired session stops the account")
    }

    let dm = space("A", "09:30:00", type: "DIRECT_MESSAGE")
    for status in [429, 503] {
        Stub.headers = ["Retry-After": "3600"]
        defer { Stub.headers = [:] }
        Stub.answer { call in
            if call.url.path == "/v1/spaces", call.query("pageToken") == nil {
                return (200, #"{"spaces":[\#(dm)],"nextPageToken":"another"}"#)
            }
            return (status, "{}")
        }
        var scratch = Cache(account: me)
        let partial = await list(me: me, client: api, cache: &scratch)
        check(near(3600).contains(wait(partial.error)) && partial.rooms.map(\.id) == ["spaces/A"] &&
            Stub.calls.count == 2, "a delayed second page keeps the first and starts no lookups")
        Stub.answer { call in
            if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(dm)]}"#) }
            if call.url.path.hasSuffix("/messages") { return (200, #"{"messages":[\#(message("1", "T"))]}"#) }
            return (status, "{}")
        }
        let pass = await sync(syncPlan(#"{"epoch":"2026-01-02T09:00:00Z","hints":true,"take":3}"#), me: me, readState: true, client: api, cache: &scratch)
        check(near(3600).contains(wait(pass.error)) && pass.pages?.first?.messages.count == 1 && pass.rooms.count == 1 &&
            Stub.calls.count == 3 && Stub.calls.last?.url.path.hasSuffix("/members") == true, "a delay on names keeps new rooms but defers the search")
        let search = await sync(syncPlan(#"{"epoch":"2026-01-02T10:00:00Z","hints":true}"#), me: me, readState: true, client: api, cache: &scratch)
        check(search.hintsFailed == true && near(3600).contains(search.hintsRetryAfter ?? -1) &&
            search.error.isEmpty && search.googleUnreadComplete == nil, "a delayed search holds only the next search")
    }

    // A limit on one conversation is not a loss of access to it.
    Stub.answer { call in call.url.path == "/v1/spaces" ? (200, #"{"spaces":[\#(spacesNow)]}"#) : (403, reasons("PERMISSION_DENIED", errors: #"{"reason":"rateLimitExceeded"}"#)) }
    let limited = await sync(syncPlan(#"{\#(knownRooms),"take":5}"#), me: me, readState: true, client: api, cache: &local)
    check(limited.error.hasPrefix("rate limited") && Stub.calls.count == 1 + SyncLimit.spaces && limited.pages?.isEmpty == true, "a 403 limit stops the pass: \(limited.error)")

    // A message Google may have accepted: no repeat before the wait is over, and no advice to send it again
    Stub.headers = ["Retry-After": "30"]
    for json in [#"{"error":{"status":"UNAVAILABLE"}}"#, ""] {
        Stub.answer { _ in (503, json) }
        let output = await send(room: "spaces/A", text: "hi", client: api)
        check(Stub.calls.count == 1 && output.error.contains("may have been sent") && !output.error.contains("rate limited") && wait(output.error) == -1, "503 on a send: \(output.error)")
    }
    Stub.answer { _ in (403, reasons("RESOURCE_EXHAUSTED")) }
    var output = await send(room: "spaces/A", text: "hi", client: api)
    check(Stub.calls.count == 1 && output.error.hasPrefix("rate limited") && near(30).contains(wait(output.error)) &&
          !output.error.contains("may have been sent"), "a limit posts nothing: \(output.error)")
    for command in [["edit", "spaces/A", target], ["delete", "spaces/A", target], ["react", "spaces/A", target, "👍"]] {
        Stub.answer { _ in (503, "{}") }
        failure = await attempt(command, "new")
        check(Stub.calls.count == 1 && failure.contains("HTTP 503"), "\(command[0]) is not repeated: \(failure)")
    }
    for headers in [[:], ["Retry-After": "0"], ["Retry-After": "Wed, 30 Dec 2026 09:59:00 GMT", "Date": date]] {
        Stub.headers = headers
        Stub.answer { _ in Stub.callNumber == 1 ? (503, "{}") : (200, #"{"name":"spaces/A/messages/9"}"#) }
        output = await send(room: "spaces/A", text: "hi", client: api)
        check(output.error.isEmpty && Stub.calls.count == 2 && Stub.calls[0].query("requestId") != nil &&
              Stub.calls[0].query("requestId") == Stub.calls[1].query("requestId"), "without a wait, the same request ID once more")
    }
    Stub.headers = [:]
    Stub.answer { _ in Stub.callNumber == 1 ? (503, "{}") : (429, "{}") }
    output = await send(room: "spaces/A", text: "hi", client: api)
    check(Stub.calls.count == 2 && wait(output.error) == -1 && output.error.contains("message may have been sent"),
          "a rate limit on the second attempt leaves the first unconfirmed: \(output.error)")
}

// Page sizes: each read has its own, and one that is too large for the response limit is read smaller
do {
    var local = Cache(account: me)
    func sizes() -> [String?] { Stub.calls.filter { $0.url.path.hasSuffix("/messages") }.map { $0.query("pageSize") } }
    func rows(_ ids: some Sequence<Int>, reply: Bool = false) -> String { ids.map { message("\($0)", "T", reply: reply) }.joined(separator: ",") }
    let huge = String(repeating: " ", count: Limit.responseBytes + 1)

    Stub.answer { call in (200, #"{"messages":[\#(message(call.query("pageToken") ?? "1", "T", reply: true))],"nextPageToken":"\#(Stub.callNumber + 1)"}"#) }
    _ = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(sizes() == Array(repeating: "100", count: Limit.messagePages), "history: \(sizes())")
    Stub.answer { call in (200, #"{"messages":[\#(message(call.query("pageToken") ?? "1", "T", reply: true))],"nextPageToken":"\#(Stub.callNumber + 1)"}"#) }
    _ = await replies(room: "spaces/A", thread: thread, me: me, client: api, cache: &local)
    check(sizes() == Array(repeating: "200", count: Limit.messagePages), "a thread: \(sizes())")
    Stub.answer { _ in (200, #"{"messages":[\#(rows((1...200).reversed(), reply: true))],"nextPageToken":"n"}"#) }
    var output = await replies(room: "spaces/A", thread: thread, me: me, client: api, cache: &local)
    check(sizes() == ["200"] && output.messages.count == Limit.threadMessages && output.error.contains("truncated"), "one request fills a thread")
    Stub.answer { call in
        if call.query("pageSize") == "200" { return (200, huge) }
        return call.query("pageToken") == nil ? (200, #"{"messages":[\#(message("2", "T", reply: true))],"nextPageToken":"n"}"#) : (200, #"{"messages":[\#(message("1", "T"))]}"#)
    }
    output = await replies(room: "spaces/A", thread: thread, me: me, client: api, cache: &local)
    check(sizes() == ["200", "100", "100"] && output.error.isEmpty && output.messages.count == 2, "a smaller size holds for every page: \(sizes()) \(output.error)")
    Stub.answer { _ in (200, huge) }
    output = await replies(room: "spaces/A", thread: thread, me: me, client: api, cache: &local)
    check(sizes() == ["200", "100", "50", "25"] && output.error.contains("too large"), "every smaller size is tried: \(sizes())")

    // History shrinks below the open-conversation page size, and keeps the smaller size for later pages.
    Stub.answer { call in
        let size = Int(call.query("pageSize") ?? "") ?? 0
        if size > 25 { return (200, huge) }
        let first = call.query("pageToken") == nil
        return first ? (200, #"{"messages":[\#(message("2", "T"))],"nextPageToken":"n"}"#)
            : (200, #"{"messages":[\#(message("1", "T"))]}"#)
    }
    output = await history(room: "spaces/A", me: me, client: api, cache: &local)
    check(sizes() == ["100", "50", "25", "25"] && output.error.isEmpty && output.messages.map(\.ts) == ["spaces/A/messages/1", "spaces/A/messages/2"],
          "history shrinks and keeps the smaller size: \(sizes()) \(output.error)")

    // Unread: one message behind more replies than the old page held
    let busy = Space(name: "spaces/A", spaceType: "SPACE", displayName: "a", lastActiveTime: "2026-01-02T10:00:00Z")
    func unread(_ page: @escaping (Int) -> String) async throws -> Bool {
        Stub.answer { call in
            call.url.path.hasSuffix("spaceReadState") ? (200, #"{"lastReadTime":"2026-01-02T08:00:00Z"}"#) : (200, page(Int(call.query("pageSize") ?? "") ?? 0))
        }
        return try await checkUnread(busy, known: nil, me: me, client: api).unread
    }
    let crowd = rows((2...151).reversed(), reply: true) + "," + message("1", "T")
    check(try await unread { _ in #"{"messages":[\#(crowd)]}"# } && sizes() == ["1000"], "found behind 150 replies: \(sizes())")
    check(try await unread { $0 == 1_000 ? huge : #"{"messages":[\#(message("1", "T"))]}"# } && sizes() == ["1000", "100"], "still checked when too large: \(sizes())")

    // Sync: never more than the app accepts, and the oldest of them, so that the next pass goes on from there
    let plan = syncPlan(#"{"epoch":"2026-01-02T08:30:00Z","take":1,"rooms":[{"id":"spaces/A","after":"2026-01-02T08:30:00Z","active":""}]}"#)
    // All of these have the same time, which no later pass could go on from. So they are read at once.
    for (count, lost, parts) in [(200, false, [200]), (201, false, [200, 1]), (650, false, [200, 200, 200, 50]), (650, true, []), (1_001, false, [0])] {
        Stub.answer { call in
            if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(space("A", "09:00:00"))]}"#) }
            let start = call.query("pageToken").flatMap { Int($0) } ?? 1
            if lost && start > 1 { return (429, "{}") }
            let end = min(start + 199, count)
            return (200, #"{"messages":[\#(rows(start...end))]\#(end < count ? #","nextPageToken":"\#(end + 1)""# : "")}"#)
        }
        let output = await sync(plan, me: me, readState: true, client: api, cache: &local)
        let pages = output.pages ?? []
        check(pages.map(\.messages.count) == parts && sizes().count <= 1 + SyncLimit.tiePages, "\(count) at one time: \(pages.map(\.messages.count))")
        check(pages.flatMap(\.messages).map(\.ts) == (0..<parts.reduce(0, +)).map { "spaces/A/messages/\($0 + 1)" }, "in order, none twice")
        check(pages.dropFirst().allSatisfy { $0.tied == true } && pages.first?.tied == nil && pages.dropLast().allSatisfy(\.more), "each goes on from the one before")
        // Too many, or a failure on the way, is never reported as everything.
        check(pages.last?.more != (count <= 1_000) && output.error.isEmpty == (count <= 1_000 && !lost), "\(count) messages, lost \(lost): \(output.error)")
    }
    // A server that ignores the size, with different times.
    let later = message("201", "T").replacingOccurrences(of: "09:05:06", with: "09:05:07")
    let last = message("200", "T").replacingOccurrences(of: "09:05:06", with: "09:05:07")
    Stub.answer { call in
        call.url.path == "/v1/spaces" ? (200, #"{"spaces":[\#(space("A", "09:00:00"))]}"#) : (200, #"{"messages":[\#([rows(1...199), last, later].joined(separator: ","))]}"#)
    }
    let long = await sync(plan, me: me, readState: true, client: api, cache: &local)
    check(long.pages?.map(\.messages.count) == [199] && long.pages?.first?.more == true && long.error.isEmpty, "the last time is left for the next pass")

    // An empty page can still have a next one. The cursor cannot move on from it, so that one is read at once.
    func listing(_ messages: String = "", next: String? = nil) -> Stub.Answer {
        (200, #"{"messages":[\#(messages)]\#(next.map { #","nextPageToken":"\#($0)""# } ?? "")}"#)
    }
    /// `answer` gets the number of the page: 1, and then whatever the page before it named as the next.
    func follow(_ plan: SyncRequest, _ answer: @escaping (Int) -> Stub.Answer) async -> Output {
        var cache = Cache(account: me)
        Stub.answer { call in
            if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(space("A", "09:00:00")),\#(space("B", "09:00:00"))]}"#) }
            return answer(call.query("pageToken").flatMap { Int($0) } ?? 1)
        }
        return await sync(plan, me: me, readState: true, client: api, cache: &cache)
    }
    let alone = syncPlan(#"{"epoch":"2026-01-02T08:30:00Z","take":1,"rooms":[{"id":"spaces/A","after":"2026-01-02T08:30:00Z","active":""},{"id":"spaces/B","after":"2026-01-02T09:00:00Z","active":""}]}"#)
    let crowded = rows(1...1_200)
    let mixed = [rows(1...199), last, later].joined(separator: ",")
    let cases: [(what: String, parts: [Int], more: Bool, fails: Bool, reads: Int, answer: (Int) -> Stub.Answer)] = [
        ("messages on the last page allowed", [2], false, false, 5, { $0 < 5 ? listing(next: "\($0 + 1)") : listing(rows(1...2)) }),
        ("a full page after an empty one", [199], true, false, 2, { $0 == 1 ? listing(next: "2") : listing([rows(1...199), last].joined(separator: ","), next: "3") }),
        ("nothing after all", [0], false, false, 3, { listing(next: $0 < 3 ? "\($0 + 1)" : nil) }),
        ("no end of empty pages", [0], true, true, 5, { listing(next: "\($0 + 1)") }),
        ("the same token again", [0], true, true, 2, { _ in listing(next: "2") }),
        ("a limit on the way", [], false, true, 2, { $0 == 1 ? listing(next: "2") : (429, "{}") }),
        ("a broken page on the way", [0], true, true, 2, { $0 == 1 ? listing(next: "2") : (200, "{") }),
        // Longer answers than asked for never become more pages than the requests allowed would have.
        // Nor are they cut inside one time, which would lose the rest of it.
        ("too many at one time", [0], true, true, 1, { _ in listing(crowded) }),
        ("too many after an empty page", [0], true, true, 2, { $0 == 1 ? listing(next: "2") : listing(crowded, next: "3") }),
        ("too many, at different times", [199], true, false, 2, { $0 == 1 ? listing(next: "2") : listing(mixed) }),
    ]
    for item in cases {
        let output = await follow(alone, item.answer)
        let pages = output.pages ?? []
        check(pages.map(\.messages.count) == item.parts && sizes() == Array(repeating: "200", count: item.reads), "\(item.what): \(pages.map(\.messages.count)), \(sizes().count) reads")
        check((pages.last?.more ?? false) == item.more && output.error.isEmpty != item.fails, "\(item.what): \(output.error)")
        check(pages.flatMap(\.messages).map(\.ts) == (0..<item.parts.reduce(0, +)).map { "spaces/A/messages/\($0 + 1)" }, "\(item.what): in order, none twice")
    }

    Stub.answer { call in
        if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(space("A", "09:00:00"))]}"#) }
        let two = message("1", "T") + "," + message("2", "T").replacingOccurrences(of: "09:05:06", with: "09:05:07")
        return (200, call.query("pageSize") == "200" ? huge : #"{"messages":[\#(two)],"nextPageToken":"n"}"#)
    }
    let synced = await sync(plan, me: me, readState: true, client: api, cache: &local)
    check(sizes() == ["200", "100"] && synced.error.isEmpty && synced.pages?.first?.messages.count == 1 && synced.pages?.first?.more == true, "sync reads less when too large: \(synced.error)")

    // A long gap takes several passes, and messages of the same time stay together.
    let times = (1...450).map { "2026-01-02T08:\(String(format: "%02d:%02d", 40 + $0 / 60, $0 % 60))Z" }
    let stamps = times.enumerated().map { $0.offset == 200 ? times[199] : $0.element }
    Stub.answer { call in
        if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(space("A", "09:00:00"))]}"#) }
        let after = call.query("filter")?.split(separator: "\"").last.map(String.init) ?? ""
        let left = stamps.indices.filter { stamps[$0] > after }
        let size = Int(call.query("pageSize") ?? "") ?? 0
        let found = left.prefix(size).map { message("\($0 + 1)", "T").replacingOccurrences(of: "2026-01-02T09:05:06.123456Z", with: stamps[$0]) }
        return (200, #"{"messages":[\#(found.joined(separator: ","))]\#(left.count > size ? #","nextPageToken":"n""# : "")}"#)
    }
    var cursor = "2026-01-02T08:30:00Z"
    var caught: [String] = []
    var lengths: [Int] = []
    for _ in 0..<3 {
        let next = syncPlan(#"{"epoch":"2026-01-02T08:30:00Z","take":1,"rooms":[{"id":"spaces/A","after":"\#(cursor)","active":"","before":""}]}"#)
        check(validPlan(next), "an empty end is none")
        let page = await sync(next, me: me, readState: true, client: api, cache: &local).pages?.first
        lengths.append(page?.messages.count ?? 0)
        caught += page?.messages.map(\.ts) ?? []
        cursor = page?.messages.last?.createTime ?? cursor
        check(page?.more == (lengths.count < 3) && sizes() == Array(repeating: "200", count: lengths.count), "one page a pass, \(lengths)")
    }
    check(Stub.calls.last?.query("orderBy") == "createTime ASC" && lengths == [199, 199, 52], "oldest first: \(lengths)")
    check(caught == (1...450).map { "spaces/A/messages/\($0)" }, "every message once, in order")
}

// OAuth
let authorize = URLComponents(url: OAuth.authorizeURL(
    clientID: "id", redirect: "http://127.0.0.1:5", state: "s", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")!,
    resolvingAgainstBaseURL: false)!
func parameter(_ name: String) -> String? { authorize.queryItems?.first { $0.name == name }?.value }
check(parameter("code_challenge") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "RFC 7636 example challenge")
check(parameter("scope") == (OAuth.scopes + [OAuth.readStateScope]).joined(separator: " ") && parameter("redirect_uri") == "http://127.0.0.1:5", "authorize URL")
func grant(scope: String, aud: String = installed.client_id, extra: String = "") throws -> Session {
    let claims = OAuth.base64URL(Data(#"{"sub":"77","aud":"\#(aud)"\#(extra)}"#.utf8))
    return try JSONDecoder().decode(TokenReply.self, from: Data(
        #"{"access_token":"a","refresh_token":"r","expires_in":3600,"scope":"\#(scope)","id_token":"h.\#(claims).s"}"#.utf8))
        .session(client: installed)
}
let session = try grant(scope: OAuth.scopes.joined(separator: " "))
check(session.me == "users/77" && !session.needsRefresh && !session.readState, "session without read state")
let full = try grant(scope: (OAuth.scopes + [OAuth.readStateScope]).joined(separator: " "))
check(full.readState, "session with read state")
let hosted = try grant(scope: OAuth.scopes.joined(separator: " "), extra: #","hd":"acme.example\nx""#)
check(session.domain == nil && hosted.domain?.hasPrefix("acme.example") == true && hosted.domain?.contains("\n") == false, "the organization is optional and one line")
let kept = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
check(kept.domain == nil && kept.me == session.me, "sessions saved without an organization still open")
check(error { _ = try grant(scope: "openid") }.contains("chat.messages"), "missing permissions")
do { _ = try grant(scope: "openid") } catch { check(errorCodeOf(error) == .permissionMissing, "missing permissions have a code") }
do { _ = try CallbackServer().waitForCode(state: "s", timeout: 0); check(false, "a sign-in runs out of time") } catch {
    let late = Output(failure: error)
    check(late.error == "sign-in timed out; run `google login` to try again" && late.errorCode == .signInTimeout, "timeout: \(late.error)")
}
check(error { _ = try grant(scope: OAuth.scopes.joined(separator: " "), aud: "other") }.contains("identify"), "wrong audience")

let anonymous = Client(token: nil, protocols: [Stub.self])
Stub.answer { _ in (200, #"{"access_token":"new","expires_in":3600}"#) }
let refreshed = try await refresh(session, client: anonymous)
check(refreshed.accessToken == "new" && refreshed.refreshToken == "r" && refreshed.me == "users/77", "refresh")
check(Stub.calls[0].url.host == "oauth2.googleapis.com" && Stub.calls[0].authorization == nil, "token endpoint")
check(String(decoding: Stub.calls[0].body, as: UTF8.self).contains("grant_type=refresh_token&refresh_token=r"), "refresh body")
Stub.answer { _ in (400, #"{"error":"invalid_grant","error_description":"private detail"}"#) }
do { _ = try await refresh(session, client: anonymous); check(false, "expired grant") }
catch { check(describe(error) == "Google error (token): invalid_grant; run `google login`", describe(error)) }

// Loopback callback: stray and forged requests are ignored, the real one wins
let server = try CallbackServer()
let base = server.redirect
let visits = Task.detached { () -> [Int] in
    var statuses: [Int] = []
    for path in ["/favicon.ico", "/start", "/?state=forged&code=bad", "/?state=good&code=4%2Fabc&scope=x"] {
        let (_, response) = try await URLSession.shared.data(from: URL(string: base + path)!)
        statuses.append((response as! HTTPURLResponse).statusCode)
    }
    return statuses
}
let code = try server.waitForCode(state: "good", timeout: 10)
check(code == "4/abc", "authorization code")
let statuses = try await visits.value
check(statuses == [404, 404, 400, 200], "callback statuses \(statuses)")

// Manual sign-in: the same handler, plus /start
final class Stay: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
check(!OAuth.isManual, "manual sign-in is off by default")
setenv("SPLACK_MANUAL_OAUTH", "1", 1)
check(OAuth.isManual, "manual sign-in is on")
for round in 1...2 {  // the second round reuses the fixed port at once
    let manual = try CallbackServer(port: OAuth.manualPort)
    check(manual.redirect == "http://127.0.0.1:47825", "fixed address")
    check(error { _ = try CallbackServer(port: OAuth.manualPort) }.contains("in use"), "one manual sign-in at a time")
    let link = OAuth.authorizeURL(clientID: "id", redirect: manual.redirect, state: "st", verifier: "very-secret-verifier")!
    manual.start = link
    let visit = Task.detached { () -> (Int, String?) in
        let (_, first) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:47825/start")!, delegate: Stay())
        _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:47825/?state=st&code=c")!)
        let response = first as! HTTPURLResponse
        return (response.statusCode, response.value(forHTTPHeaderField: "Location"))
    }
    let received = try manual.waitForCode(state: "st", timeout: 10)
    let (status, location) = try await visit.value
    check(received == "c" && status == 302 && location == link.absoluteString, "manual round \(round): \(status)")
    check(location?.contains("very-secret-verifier") == false && location?.contains("client_secret") == false, "nothing secret in the link")
}

// Refusals in the callback: known policies in plain words, and never the raw values
for (query, expected) in [
    ("error=access_denied", "sign-in cancelled in Google"),
    ("error=admin_policy_enforced&error_description=private-detail", "administrator"),
    ("error=org_internal", "its own organization"),
    ("error=private-detail", "Google did not approve the sign-in"),
    ("scope=private-detail", "Google did not approve the sign-in"),
] {
    let server = try CallbackServer()
    let address = URL(string: server.redirect + "/?state=s&" + query)!
    let visit = Task.detached { String(decoding: try await URLSession.shared.data(from: address).0, as: UTF8.self) }
    let refusal = error { _ = try server.waitForCode(state: "s", timeout: 10) }
    let page = try await visit.value
    check(refusal.contains(expected) && !refusal.contains("private-detail") && !page.contains("private-detail"), "refusal \(query): \(refusal)")
}

// Sign-in with only a client ID. Manual sign-in is still on here, so no browser can open.
TestHooks.protocols = [Stub.self]
try FileManager.default.createDirectory(at: TestHooks.support, withIntermediateDirectories: true)
@MainActor func command(_ arguments: [String], stdin: Data) async throws -> Output {
    let source = folder.appending(path: "stdin")
    try stdin.write(to: source)
    let descriptor = open(source.path, O_RDONLY)
    dup2(descriptor, 0)
    close(descriptor)
    return await run(arguments)
}
/// Sends the input in two pieces. With `failing`, the read after them fails instead of reaching the end.
@MainActor func command(_ arguments: [String], pieces: (Data, Data), failing: Bool = false) async throws -> Output {
    let pipe = Pipe()
    let writer = pipe.fileHandleForWriting
    try writer.write(contentsOf: pieces.0)
    if failing {
        try writer.write(contentsOf: pieces.1)
        // An open pipe with nothing left in it reports EAGAIN.
        _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK)
    } else {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            try? writer.write(contentsOf: pieces.1)
            try? writer.close()
        }
    }
    dup2(pipe.fileHandleForReading.fileDescriptor, 0)
    let output = await run(arguments)
    withExtendedLifetime(pipe) {}
    return output
}
struct Visit: Sendable { var authorize: URLComponents; var link: String }
/// Plays the browser: follows /start, then returns to Splack with Google's answer.
func approve(_ answer: String = "code=code-1") async throws -> Visit {
    let start = URL(string: "http://127.0.0.1:\(OAuth.manualPort)/start")!
    for _ in 0..<200 {
        guard let (_, response) = try? await URLSession.shared.data(from: start, delegate: Stay()),
              let link = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
              let authorize = URLComponents(string: link) else {
            try await Task.sleep(for: .milliseconds(25))
            continue
        }
        let state = authorize.queryItems?.first { $0.name == "state" }?.value ?? ""
        _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(OAuth.manualPort)/?state=\(state)&\(answer)")!)
        return Visit(authorize: authorize, link: link)
    }
    throw URLError(.cannotConnectToHost)
}
func form(_ call: Stub.Call) -> [String: String] {
    var parts = URLComponents()
    parts.percentEncodedQuery = String(decoding: call.body, as: UTF8.self)
    return Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
}
func tokens(_ audience: String, sub: String = "77") -> String {
    let claims = OAuth.base64URL(Data(#"{"sub":"\#(sub)","aud":"\#(audience)"}"#.utf8))
    return #"{"access_token":"a2","refresh_token":"r2","expires_in":3600,"scope":"\#(OAuth.scopes.joined(separator: " "))","id_token":"h.\#(claims).s"}"#
}
func savedSession(_ slot: Int) throws -> Session? {
    try TestHooks.keychains[slot].map { try JSONDecoder().decode(Session.self, from: $0) }
}

let suffix = ".apps.googleusercontent.com"
let publicID = "123-Team_x" + suffix
let byID = ["login", "--client-id-stdin"]
for id in [publicID, "a" + suffix, String(repeating: "a", count: 200) + suffix] {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: Data(id.utf8.prefix(3)))
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {  // the rest arrives in a second piece
        try? pipe.fileHandleForWriting.write(contentsOf: Data(id.utf8.dropFirst(3)))
        try? pipe.fileHandleForWriting.close()
    }
    let read = try Installed.readID(from: pipe.fileHandleForReading)
    check(read == Installed(client_id: id, client_secret: nil), "client ID of \(id.count) characters")
}

let configured = try JSONSerialization.data(withJSONObject: ["installed": ["client_id": installed.client_id, "client_secret": "x"]])
try configured.write(to: file)

// The sign-in port is taken, so anything that got past validation would report that instead.
TestHooks.keychains = [:]
Stub.answer { _ in nil }
do {
    let blocker = try CallbackServer(port: OAuth.manualPort)
    let accepted = try await command(byID, stdin: Data(publicID.utf8))
    check(accepted.error.contains("in use"), "a valid ID goes on to sign in: \(accepted.error)")
    let texts: [String] = [
        "", suffix, "\n", publicID + "\n", publicID + "\r\n", " " + publicID, publicID + " ", publicID + "\0", "12 3\(suffix)",
        "1.2" + suffix, "a/b" + suffix, publicID + ".", publicID + ".evil.example", publicID + publicID, publicID + "\n" + publicID,
        "1xappsxgoogleusercontentxcom", "123.APPS.GOOGLEUSERCONTENT.COM", "https://" + publicID, publicID + "?x=1", publicID + "&scope=x",
        #"{"installed":{"client_id":"\#(publicID)"}}"#, "/tmp/client.json", "\u{212A}" + suffix, "e\u{301}" + suffix, "１" + suffix,
        String(repeating: "a", count: 201) + suffix, String(repeating: "a", count: 100_000),
    ]
    var rejected: [Data] = texts.map { Data($0.utf8) }
    rejected.append(Data([0xFF]) + Data(publicID.utf8))
    rejected.append(publicID.data(using: .utf16)!)
    for (index, bytes) in rejected.enumerated() {
        let output = try await command(byID, stdin: bytes)
        check(output.error == "the Google client ID is not valid; it must end in .apps.googleusercontent.com", "rejected ID \(index): \(output.error)")
        check(output.clientRefused == nil, "Google did not refuse ID \(index)")
    }
    // A path is refused in the same way, before anything is opened
    for text in ["", "relative.json", file.path + "\n", file.path + "\0", "/" + String(repeating: "a", count: 8_192) + ".json"] {
        let output = try await command(["login", "--config-stdin"], stdin: Data(text.utf8))
        check(output.error == "Choose the desktop client JSON file downloaded from Google Cloud.", "rejected path: \(output.error)")
    }
    // A complete value is not enough when reading then fails
    for (arguments, text) in [(byID, publicID), (["login", "--config-stdin"], file.path)] {
        let bytes = Data(text.utf8)
        let output = try await command(arguments, pieces: (bytes, Data()), failing: true)
        check(output.error == "cannot read the sign-in details from stdin" && output.clientRefused == nil, "failed read: \(output.error)")
        let split = try await command(arguments, pieces: (bytes.prefix(5), bytes.dropFirst(5)))
        check(split.error.contains("in use"), "input in pieces goes on to sign in: \(split.error)")
        let trailing = try await command(arguments, pieces: (bytes, Data("\n".utf8)))
        check(!trailing.error.isEmpty && !trailing.error.contains("in use"), "a late newline is refused: \(trailing.error)")
    }
    for arguments in [byID + [publicID], byID + ["--config-stdin"], ["login", "--client-id-stdin=" + publicID], ["login", publicID], ["--slot=slack:2"] + byID] {
        let output = try await command(arguments, stdin: Data(publicID.utf8))
        check(!output.error.isEmpty && !output.error.contains("in use") && !output.error.contains(publicID), "arguments \(arguments.count): \(output.error)")
    }
    check(Stub.calls.isEmpty && TestHooks.keychains.isEmpty, "nothing is sent or saved for a refused ID")
    withExtendedLifetime(blocker) {}
}

// The first slot has a session from a client file; the second one signs in again by ID alone.
let older = Data(#"{"client":{"client_id":"\#(installed.client_id)","client_secret":"x"},"me":"users/9","accessToken":"old","refreshToken":"r1","expiresAt":0,"readState":true}"#.utf8)
var previous = try JSONDecoder().decode(Session.self, from: older)
previous.me = "users/77"
previous.state = SavedState.Key(account: previous.account!)
TestHooks.keychains = [1: older, 2: try JSONEncoder().encode(previous)]
Stub.answer { _ in (200, tokens(publicID)) }
async let approval = approve()
let signIn = try await command(["--slot=google:2"] + byID, stdin: Data(publicID.utf8))
let visited = try await approval
check(signIn.error.isEmpty && signIn.clientRefused == nil && Stub.calls.count == 1, "sign-in by ID: \(signIn.error)")
func asked(_ name: String) -> String? { visited.authorize.queryItems?.first { $0.name == name }?.value }
let exchange = form(Stub.calls[0])
check(visited.authorize.host == "accounts.google.com" && asked("client_id") == publicID && asked("code_challenge_method") == "S256"
    && asked("scope") == parameter("scope") && !visited.link.contains("client_secret"), "the link names the client, and holds no secret")
check(Set(exchange.keys) == ["client_id", "grant_type", "code", "code_verifier", "redirect_uri"], "exchange fields: \(exchange.keys.sorted())")
check(exchange["client_id"] == publicID && exchange["code"] == "code-1" && exchange["grant_type"] == "authorization_code"
    && exchange["redirect_uri"] == asked("redirect_uri"), "exchange values")
check(OAuth.base64URL(Data(SHA256.hash(data: Data((exchange["code_verifier"] ?? "").utf8)))) == asked("code_challenge"), "the verifier matches the challenge")
let renewed = try savedSession(2)
check(renewed?.client == Installed(client_id: publicID, client_secret: nil) && renewed?.refreshToken == "r2", "the session keeps the ID alone")
check(renewed?.state?.secret == previous.state?.secret && renewed?.state != nil, "the same account keeps its saved data")
check(TestHooks.keychains[1] == older, "the first slot is untouched")

// Refresh: without a secret for the new session, and with it for the older one
for (slot, client, secret) in [(2, publicID, nil), (1, installed.client_id, "x")] as [(Int, String, String?)] {
    var expired = try savedSession(slot)!
    expired.expiresAt = .distantPast
    TestHooks.keychains[slot] = try JSONEncoder().encode(expired)
    Stub.answer { _ in (200, #"{"access_token":"fresh","expires_in":3600}"#) }
    let fresh = try await AccountSlot.$number.withValue(slot) { try await currentSession() }
    let fields = form(Stub.calls[0])
    check(Stub.calls.count == 1 && fields["client_id"] == client && fields["client_secret"] == secret
        && fields["refresh_token"] == expired.refreshToken && fields.count == (secret == nil ? 3 : 4), "refresh in slot \(slot)")
    let kept = try savedSession(slot)
    check(fresh.accessToken == "fresh" && kept?.accessToken == "fresh" && kept?.client == expired.client && kept?.me == expired.me, "slot \(slot) keeps its client")
}

// The selected client file still sends its secret, and keeps Google's own error code
let byFile = ["--slot=google:3", "login", "--config-stdin"]
Stub.answer { _ in (200, tokens(installed.client_id)) }
async let fileApproval = approve()
let fileSignIn = try await command(byFile + ["--new"], stdin: Data(file.path.utf8))
_ = try await fileApproval
check(fileSignIn.error.isEmpty && Stub.calls.count == 1 && form(Stub.calls[0])["client_secret"] == "x", "sign-in by file: \(fileSignIn.error)")
check(try savedSession(3)?.client == installed, "the session keeps the file's client")

// A refused client: one request, no saved change, and advice only where there was no file
let sessions = TestHooks.keychains
let advice = "Google couldn’t use this client ID alone. Choose the desktop client JSON file from Google Cloud."
let refusals: [([String], String, Int, String, String)] = [
    (byID, publicID, 401, #"{"error":"invalid_client","error_description":"private-detail"}"#, advice),
    (byID, publicID, 400, #"{"error":"unauthorized_client","error_description":"private-detail"}"#, advice),
    (byID, publicID, 400, #"{"error":"invalid_request","error_description":"client_secret is missing."}"#, advice),
    (byID, publicID, 400, #"{"error":"invalid_request","error_description":"private-detail"}"#, "Google error (token): invalid_request"),
    (byID, publicID, 400, #"{"error":"invalid_grant","error_description":"private-detail"}"#, "invalid_grant"),
    (byID, publicID, 200, tokens("other" + suffix), "Google did not identify the account"),
    (byFile, file.path, 400, #"{"error":"invalid_request","error_description":"client_secret is missing."}"#, "Google error (token): invalid_request"),
    (byFile, file.path, 401, #"{"error":"invalid_client","error_description":"private-detail"}"#, "Google error (token): invalid_client"),
]
for (arguments, stdin, status, body, expected) in refusals {
    Stub.answer { _ in (status, body) }
    async let visit = approve()
    let output = try await command(arguments, stdin: Data(stdin.utf8))
    _ = try await visit
    check(output.error.contains(expected) && !output.error.contains("private-detail") && !output.error.contains(publicID), "refused client: \(output.error)")
    check(Stub.calls.count == 1 && TestHooks.keychains == sessions, "a refusal is not retried and changes no session")
    let refused = expected == advice
    let line = String(decoding: try encode(output), as: UTF8.self)
    check(output.clientRefused == (refused ? true : nil) && (output.error == advice) == refused, "only a refused ID is marked: \(output.error)")
    check(line.contains(#""clientRefused":true"#) == refused && line.contains("clientRefused") == refused && !line.contains("private-detail"), "output line")
}
for (answer, expected) in [("error=admin_policy_enforced", "administrator"), ("error=org_internal", "its own organization"), ("error=access_denied", "cancelled")] {
    Stub.answer { _ in nil }
    async let visit = approve(answer + "&error_description=private-detail")
    let output = try await command(byID, stdin: Data(publicID.utf8))
    _ = try await visit
    check(output.error.contains(expected) && output.errorCode == nil && output.clientRefused == nil && !output.error.contains("private-detail"), "policy: \(output.error)")
    check(Stub.calls.isEmpty && TestHooks.keychains == sessions, "a policy refusal sends and saves nothing")
}

// Signing in again to one account, while the browser offers them all
do {
    let mine = accountKey("users/77")!
    let slot = "--slot=google:2"
    let reconnect = [slot, "--reconnect=" + mine] + byID
    func session(_ me: String, _ token: String) -> Session {
        Session(client: Installed(client_id: publicID, client_secret: nil), me: me, accessToken: token, refreshToken: "r-" + token,
                expiresAt: .distantPast, readState: true)
    }
    func files() -> [String: Data] {
        let names = FileManager.default.enumerator(atPath: TestHooks.support.path)?.compactMap { $0 as? String } ?? []
        return Dictionary(uniqueKeysWithValues: names.compactMap { name in
            (try? Data(contentsOf: TestHooks.support.appending(path: name))).map { (name, $0) }
        })
    }
    func quiet(_ output: Output) throws -> Bool {
        let line = String(decoding: try encode(output), as: UTF8.self)
        return !["users/", "77", "88", mine, accountKey("users/88")!, publicID, "a2", "r2", "r-", "private-detail"].contains { line.contains($0) }
    }
    /// Signs in as `sub`. `meanwhile` happens after Google answered and before anything is saved.
    @MainActor func attempt(_ reply: Stub.Answer?, meanwhile: @escaping @Sendable () -> Void = {}) async throws -> Output {
        Stub.answer { _ in meanwhile(); return reply }
        async let visit = approve()
        let output = try await command(reconnect, stdin: Data(publicID.utf8))
        _ = try await visit
        check(Stub.calls.count == 1 && Stub.calls[0].url.path.hasSuffix("/token"), "only the exchange, and no revocation")
        return output
    }
    TestHooks.keychains = [1: older, 2: try JSONEncoder().encode(session("users/77", "one"))]
    let drafts = try await command([slot, "--account=" + mine, "state-save", "drafts", "--if-current=empty"], stdin: Data(#"{"d":1}"#.utf8))
    AccountSlot.$number.withValue(2) {
        var cache = Cache(account: "users/77")
        cache.users["users/77"] = "Me"
        cache.save()
    }
    let keychains = TestHooks.keychains
    let saved = files()
    let first = try savedSession(2)!
    check(drafts.error.isEmpty && first.state != nil && saved.count >= 2, "something to protect: \(saved.keys.sorted())")
    @MainActor func reopened() async throws -> String? { try await command([slot, "--account=" + mine, "state-load"], stdin: Data()).savedDrafts }

    let failures: [(Stub.Answer?, String)] = [
        ((200, tokens(publicID, sub: "88")), "different account"), ((200, tokens(publicID, sub: "me")), "did not identify"),
        ((200, tokens("other", sub: "77")), "did not identify"), ((200, #"{"access_token":"a2"}"#), "did not grant"),
        ((400, #"{"error":"invalid_grant","error_description":"private-detail"}"#), "invalid_grant"), (nil, "network error"),
    ]
    for (reply, expected) in failures {
        let output = try await attempt(reply)
        check(output.error.contains(expected) && output.accountChanged == nil, "reconnect refused: \(output.error)")
        check(try quiet(output), "nothing private in \(output.error)")
        check(TestHooks.keychains == keychains && files() == saved, "session, key, cache and drafts stay after \(expected)")
    }
    check(try await reopened() == #"{"d":1}"#, "the drafts still open")

    // A new sign-in must leave the session and drafts another window saved while
    // the form or browser was open. A plain CLI login also checks for a late arrival.
    for option in [["--new"], []] {
        TestHooks.keychains[2] = nil
        Stub.answer { _ in
            TestHooks.keychains[2] = keychains[2]
            return (200, tokens(publicID, sub: "88"))
        }
        async let visit = approve()
        let result = try await command([slot] + byID + option, stdin: Data(publicID.utf8))
        _ = try await visit
        check(try result.error.contains("Another sign-in") && quiet(result), "a concurrent sign-in is protected")
        check(Stub.calls.count == 1 && TestHooks.keychains == keychains && files() == saved, "no change or revocation")
        check(try await reopened() == #"{"d":1}"#, "the other window can still read its draft")
    }
    // Saved before the browser opens: no browser and no request
    for (arguments, input) in [(byID, publicID), (["login", "--config-stdin"], file.path)] {
        Stub.answer { _ in nil }
        let result = try await command([slot] + arguments + ["--new"], stdin: Data(input.utf8))
        check(try result.error.contains("Add Google account") && quiet(result), "an occupied slot is refused: \(result.error)")
        check(Stub.calls.isEmpty && TestHooks.keychains == keychains && files() == saved, "nothing is sent or changed")
    }

    var output = try await attempt((200, tokens(publicID)))
    check(try output.error.isEmpty && savedSession(2)?.refreshToken == "r2" && savedSession(2)?.state?.secret == first.state?.secret, "the same account: \(output.error)")
    check(files() == saved && TestHooks.keychains[1] == older, "keeps its files, and the other slot")
    check(try await reopened() == #"{"d":1}"#, "and can read them")

    // Changes by another window while the browser is open
    let refreshed = try { var new = first; new.accessToken = "newer"; new.refreshToken = "r-newer"; return try JSONEncoder().encode(new) }()
    let other = try JSONEncoder().encode(session("users/88", "other"))
    let unknown = try JSONEncoder().encode(session("users/x", "unknown"))
    let damaged = Data(#"{"me":"users/77","accessToken":7,"state":\#(String(decoding: try JSONEncoder().encode(first.state), as: UTF8.self))}"#.utf8)
    let theirs = Data(#"{"me":"users/88","accessToken":7}"#.utf8)
    for (now, allowed) in [(refreshed, true), (damaged, true), (Data("junk".utf8), true), (nil, true), (other, false), (unknown, false), (theirs, false)] as [(Data?, Bool)] {
        TestHooks.keychains = keychains
        output = try await attempt((200, tokens(publicID))) { TestHooks.keychains[2] = now }
        let name = now.map { String(decoding: $0.prefix(24), as: UTF8.self) } ?? "signed out"
        check(try output.error.isEmpty == allowed && quiet(output), "meanwhile \(name): \(output.error)")
        if allowed {
            check(try savedSession(2)?.refreshToken == "r2", "recovers from \(name)")
            if now == refreshed || now == damaged { check(try await reopened() == #"{"d":1}"#, "with its drafts: \(name)") }
        } else {
            check(output.error.contains("Another sign-in") && TestHooks.keychains[2] == now, "leaves \(name) alone")
        }
        for (name, data) in saved where !allowed { check(files()[name] == data, "and \(name)") }
        for (name, data) in saved { try data.write(to: TestHooks.support.appending(path: name)) }
    }
    // Already someone else's: no browser and no request
    for now in [other, theirs] {
        TestHooks.keychains[2] = now
        Stub.answer { _ in nil }
        output = try await command(reconnect, stdin: Data(publicID.utf8))
        check(output.error.contains("Another sign-in") && Stub.calls.isEmpty && TestHooks.keychains[2] == now && files() == saved, "occupied: \(output.error)")
    }
    // An unnamed session that was there from the start can be replaced.
    TestHooks.keychains[2] = unknown
    output = try await attempt((200, tokens(publicID)))
    check(try output.error.isEmpty && savedSession(2)?.me == "users/77", "an unnamed session is recovered: \(output.error)")
}

// Google can refuse a token that should still be good. A read then refreshes it once and repeats only what was refused.
do {
    let slot = "--slot=google:2"
    let mine = "--account=" + accountKey("users/77")!
    let read = [slot, mine, "history", "spaces/A"]
    let messages = "/v1/spaces/A/messages"
    let denied: Stub.Answer = (401, #"{"error":{"status":"UNAUTHENTICATED","message":"private-detail"}}"#)
    let page: Stub.Answer = (200, #"{"messages":[\#(message("1", "T"))]}"#)
    var start = Session(
        client: Installed(client_id: publicID, client_secret: nil), me: "users/77", accessToken: "a1", refreshToken: "r1",
        expiresAt: Date(timeIntervalSinceNow: 3_600), readState: true, domain: "acme.example")
    start.state = SavedState.Key(account: start.account!)
    let saved = try JSONEncoder().encode(start)
    func changed(_ edit: (inout Session) -> Void) throws -> Data {
        var copy = start
        edit(&copy)
        return try JSONEncoder().encode(copy)
    }
    func renewal(sub: String = "77", audience: String = publicID, token: String = "a2", extra: String = "") -> Stub.Answer {
        let claims = OAuth.base64URL(Data(#"{"sub":"\#(sub)","aud":"\#(audience)"}"#.utf8))
        return (200, #"{"access_token":"\#(token)","expires_in":3600,"id_token":"h.\#(claims).s"\#(extra)}"#)
    }
    /// `chat` answers what has the new token. The old one is refused, unless `accepts` says otherwise.
    func serve(
        _ token: Stub.Answer?, accepts: @escaping (Stub.Call) -> Bool = { _ in false }, chat: @escaping (Stub.Call) -> Stub.Answer?
    ) {
        TestHooks.keychains = [1: older, 2: saved]
        Stub.answer { call in
            if call.url.host == "oauth2.googleapis.com" { return token }
            return call.authorization == "Bearer a2" || accepts(call) ? chat(call) : denied
        }
    }
    func paths() -> [String] { Stub.calls.map(\.url.path) }
    func refreshes() -> Int { paths().filter { $0 == "/token" }.count }

    // One conversation
    for extra in ["", #","scope":"\#((OAuth.scopes + [OAuth.readStateScope]).joined(separator: " "))""#] {
        serve(renewal(extra: extra)) { _ in page }
        let output = await run(read)
        let calls = Stub.calls
        check(output.error.isEmpty && output.errorCode == nil && output.messages.count == 1, "recovers: \(output.error)")
        check(paths() == [messages, "/token", messages] && calls.first?.url == calls.last?.url && calls.last?.method == "GET"
            && calls.last?.authorization == "Bearer a2", "the same request again: \(paths())")
        check(form(calls[1])["refresh_token"] == "r1" && form(calls[1])["client_id"] == publicID && calls[1].authorization == nil, "its own grant")
        let now = try savedSession(2)
        check(now?.accessToken == "a2" && now?.isSameSignIn(as: start) == true, "only the token is new")
        check(now?.domain == start.domain && now?.state?.secret == start.state?.secret, "the organization and the key to the drafts stay")
        check(TestHooks.keychains[1] == older, "the other slot is untouched")
    }
    serve(renewal(extra: #","refresh_token":"r9""#)) { _ in page }
    _ = await run(read)
    check(try savedSession(2)?.refreshToken == "r9", "a new refresh token is kept")

    // The first page is not read again
    serve(renewal(), accepts: { $0.query("pageToken") == nil }) { call in
        call.query("pageToken") == nil ? (200, #"{"messages":[\#(message("2", "T"))],"nextPageToken":"n"}"#) : page
    }
    var output = await run(read)
    check(output.error.isEmpty && output.messages.map(\.ts) == ["spaces/A/messages/1", "spaces/A/messages/2"], "both pages: \(output.error)")
    check(Stub.calls.map { $0.query("pageToken") ?? "" } == ["", "n", "", "n"], "only the second page is repeated: \(paths())")
    serve(renewal()) { _ in page }
    output = await run([slot, mine, "replies", "spaces/A", "spaces/A/threads/T"])
    check(output.error.isEmpty && output.messages.count == 1 && paths() == [messages, "/token", messages], "a thread: \(output.error)")

    // Lookups that are refused together share one refresh
    let rooms = (1...6).map { #"{"name":"spaces/Z\#($0)","spaceType":"DIRECT_MESSAGE","lastActiveTime":"2026-01-02T09:00:00Z"}"# }
    serve(renewal(), accepts: { $0.url.path == "/v1/spaces" }) { call in
        if call.url.path == "/v1/spaces" { return (200, #"{"spaces":[\#(rooms.joined(separator: ","))]}"#) }
        return (200, call.url.path.hasSuffix("spaceReadState") ? #"{"lastReadTime":"2026-01-02T10:00:00Z"}"# : "{}")
    }
    output = await run([slot, "list"])
    let lookups = Dictionary(grouping: Stub.calls.filter { !["/v1/spaces", "/token"].contains($0.url.path) }, by: \.url.path)
    check(output.error.isEmpty && output.signInSeen == nil && output.rooms.count == 6, "the list recovers: \(output.error)")
    check(refreshes() == 1 && paths().filter { $0 == "/v1/spaces" }.count == 1, "one refresh, and one list")
    check(lookups.count == 12 && lookups.values.allSatisfy { calls in
        calls.count <= 2 && calls.filter { $0.authorization == "Bearer a2" }.count == 1
    }, "every lookup is answered once: \(lookups.mapValues(\.count))")

    // Sync goes on with the new token. Its search is a POST, which is never repeated and never starts a refresh.
    let plan = Data(#"{"hints":true}"#.utf8)
    serve(renewal()) { $0.method == "GET" ? (200, #"{"spaces":[]}"#) : (200, #"{"results":[]}"#) }
    output = try await command([slot, mine, "sync"], stdin: plan)
    check(output.error.isEmpty && output.hintsFailed == nil && output.googleUnreadComplete == true
        && paths() == ["/v1/spaces", "/token", "/v1/spaces", "/v1/spaces/-/messages:search"], "sync: \(output.error) \(paths())")
    serve(renewal(), accepts: { $0.method == "GET" }) { _ in (200, #"{"spaces":[]}"#) }
    output = try await command([slot, mine, "sync"], stdin: plan)
    check(output.error.isEmpty && output.hintsFailed == true && Stub.calls.count == 2 && refreshes() == 0
        && TestHooks.keychains[2] == saved, "a refused search is left alone: \(paths())")

    // A fast read uses the saved session as it is: one request with a good token, and none at all without one
    let quick = Data(#"{"fast":true,"take":1,"rooms":[{"id":"spaces/A","after":"2026-01-02T09:05:00.25Z","active":""}]}"#.utf8)
    serve(renewal(), accepts: { _ in true }) { _ in page }
    output = try await command([slot, mine, "sync"], stdin: quick)
    check(output.error.isEmpty && output.fastUnavailable == nil && output.pages?.first?.messages.count == 1 && paths() == [messages], "fast: \(output.error) \(paths())")
    serve(renewal()) { _ in page }
    output = try await command([slot, mine, "sync"], stdin: quick)
    check(!output.error.isEmpty && output.errorCode == nil && output.pages == nil && paths() == [messages]
        && TestHooks.keychains[2] == saved, "a refused fast read renews nothing: \(output.error) \(paths())")
    let unready: [(String, Data?)] = [
        ("expired", try changed { $0.expiresAt = .distantPast }), ("about to expire", try changed { $0.expiresAt = Date(timeIntervalSinceNow: 200) }),
        ("signed out", nil), ("damaged", Data("junk".utf8)),
    ]
    for (name, now) in unready {
        serve(renewal()) { _ in page }
        TestHooks.keychains[2] = now
        output = try await command([slot, mine, "sync"], stdin: quick)
        check(output.fastUnavailable == true && output.error.isEmpty && output.errorCode == nil && output.pages == nil, "fast, \(name): \(output.error)")
        check(Stub.calls.isEmpty && TestHooks.keychains == [1: older, 2: now].compactMapValues(\.self), "fast, \(name): no request and nothing saved")
    }
    for expiry in [Date(timeIntervalSinceNow: 3_600), .distantPast] {
        serve(renewal()) { _ in page }
        TestHooks.keychains[2] = try changed { $0.me = "users/88"; $0.expiresAt = expiry }
        output = try await command([slot, mine, "sync"], stdin: quick)
        check(output.accountChanged == true && output.fastUnavailable == nil && Stub.calls.isEmpty, "fast never reads as someone else: \(output.error)")
    }

    // A picture, whose message was already found
    serve(renewal(), accepts: { !$0.url.path.hasPrefix("/v1/media/") }, chat: downloadServer(200, previewPNG, photoFile))
    output = await run([slot, mine, "preview", fileID])
    check(output.error.isEmpty && output.thumbnail != nil && Stub.calls.count == 4 && refreshes() == 1
        && paths().filter { $0.hasPrefix("/v1/media/") }.count == 2, "a picture: \(output.error)")

    // Still refused: once is enough, also when more lookups follow
    serve(renewal()) { _ in denied }
    output = await run(read)
    check(output.error == "Google error (messages.list): UNAUTHENTICATED; run `google login`" && output.errorCode == .signedOut
        && paths() == [messages, "/token", messages], "one attempt: \(output.error)")
    check(try savedSession(2)?.accessToken == "a2", "the refreshed session stays")
    serve(renewal()) { _ in denied }
    output = await run([slot, "list"])
    check(output.errorCode == .signedOut && Stub.calls.count == 3
        && output.signInSeen.flatMap { SeenSession(text: $0) }?.matches(TestHooks.keychains[2]!) == true, "names the session it saved")
    serve(renewal(), accepts: { $0.url.path == "/v1/spaces" }) { call in
        call.url.path == "/v1/spaces" ? (200, #"{"spaces":[\#(rooms.joined(separator: ",").replacingOccurrences(of: "/Z", with: "/Y"))]}"#) : denied
    }
    output = await run([slot, mine, "list"])
    check(output.errorCode == .signedOut && output.rooms.count == 6 && refreshes() == 1, "one refresh for a whole command")
    // What the repeated request says is about the good token
    serve(renewal()) { _ in (429, "{}") }
    output = await run(read)
    check(output.error.hasPrefix("rate limited by Google (messages.list)") && output.errorCode == nil && Stub.calls.count == 3, "a later limit: \(output.error)")

    // The refresh fails, or does not say that it is for the same person and permissions
    let narrow = #","scope":"\#(OAuth.scopes.joined(separator: " "))""#
    let refusals: [(String, Stub.Answer?)] = [
        ("dropped", nil), ("revoked", (400, #"{"error":"invalid_grant","error_description":"private-detail"}"#)), ("limited", (429, "{}")),
        ("down", (503, "")), ("redirected", (302, "")), ("no token", (200, "{}")), ("no identity", (200, #"{"access_token":"a2","expires_in":3600}"#)),
        ("someone else", renewal(sub: "88")), ("another client", renewal(audience: "other" + suffix)), ("nobody", renewal(sub: "me")),
        ("fewer permissions", renewal(extra: narrow)), ("no permissions", renewal(extra: #","scope":"openid""#)),
    ]
    for (name, answer) in refusals {
        serve(answer) { _ in page }
        output = await run(read)
        check(output.error == "Google error (messages.list): UNAUTHENTICATED; run `google login`" && output.errorCode == .signedOut, "\(name): \(output.error)")
        check(paths() == [messages, "/token"] && TestHooks.keychains == [1: older, 2: saved], "\(name): not repeated or saved")
    }
    serve(renewal(token: "a1")) { _ in page }
    _ = await run(read)
    check(paths() == [messages, "/token"], "the refused token is not tried again")

    // Another window changed the session while Google was answering
    let changes: [(String, Data?, Bool)] = [
        ("refreshed", try changed { $0.accessToken = "a2" }, true), ("signed out", nil, false), ("damaged", Data("junk".utf8), false),
        ("other account", try changed { $0.me = "users/88"; $0.accessToken = "a2" }, false),
        ("other sign-in", try changed { $0.refreshToken = "r8"; $0.accessToken = "a2" }, false),
        ("other client", try changed { $0.client.client_id = "other" + suffix; $0.accessToken = "a2" }, false),
        ("other permissions", try changed { $0.readState = false; $0.accessToken = "a2" }, false),
    ]
    for (name, now, works) in changes {
        TestHooks.keychains = [1: older, 2: saved]
        Stub.answer { call in
            guard call.authorization != "Bearer a2" else { return page }
            TestHooks.keychains[2] = now
            return denied
        }
        output = await run(read)
        check(output.error.isEmpty == works && output.errorCode == (works ? nil : .signedOut), "\(name): \(output.error)")
        check(paths() == (works ? [messages, messages] : [messages]) && TestHooks.keychains == [1: older, 2: now].compactMapValues(\.self),
              "\(name): no refresh, and nothing overwritten: \(paths())")
    }
    // Another process is still refreshing it: wait for the lock, then use that token
    let newer = try changed { $0.accessToken = "a2" }
    let lock = try AccountSlot.$number.withValue(2) { try lockSession() }
    TestHooks.keychains = [1: older, 2: saved]
    Stub.answer { call in
        guard call.authorization != "Bearer a2" else { return page }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            TestHooks.keychains[2] = newer
            close(lock)
        }
        return denied
    }
    output = await run(read)
    check(output.error.isEmpty && paths() == [messages, messages] && TestHooks.keychains[2] == newer, "a competing refresh is shared: \(output.error)")
    // A session that does not say whose it is
    let unnamed = try changed { $0.me = "users/x" }
    TestHooks.keychains = [2: unnamed]
    Stub.answer { _ in denied }
    output = await run([slot, "history", "spaces/A"])
    check(output.errorCode == .signedOut && Stub.calls.count == 1 && TestHooks.keychains[2] == unnamed, "nobody to confirm")

    // Only a 401 counts
    for status in [302, 400, 403, 404, 429, 500, 503] {
        serve(renewal(), accepts: { _ in true }) { _ in (status, #"{"error":{"status":"OTHER"}}"#) }
        output = await run(read)
        check(!output.error.isEmpty && Stub.calls.count == 1 && TestHooks.keychains[2] == saved, "HTTP \(status) is not repeated: \(output.error)")
    }
    serve(renewal(), accepts: { _ in true }) { _ in nil }
    output = await run(read)
    check(output.error.contains("network error") && Stub.calls.count == 1, "a dropped connection is not repeated")

    // Commands that change something stop at the first refusal, including the lookups they begin with
    for arguments in [["send", "spaces/A"], ["send", "spaces/A", "--mentions=users/2"], ["reply", "spaces/A", "spaces/A/threads/T"],
                      ["edit", "spaces/A", target], ["delete", "spaces/A", target], ["react", "spaces/A", target, "👍"],
                      ["react", "spaces/A", target, ":our-own:"], ["unreact", "spaces/A", target, "👍"], ["download", fileID]] {
        serve(renewal()) { _ in (200, "{}") }
        let text = arguments.last?.hasPrefix("--mentions=") == true ? "hi <users/2>" : "hi"
        output = try await command([slot, mine] + arguments, stdin: Data(text.utf8))
        check(output.errorCode == .signedOut && Stub.calls.count == 1 && refreshes() == 0 && TestHooks.keychains[2] == saved,
              "\(arguments[0]) is not repeated: \(output.error) \(paths())")
    }
    // The same for a file, once the transfer itself is refused
    TestHooks.keychains = [2: saved]
    Stub.answer { _ in denied }
    do {
        _ = try await upload(file, room: "spaces/A", thread: nil, client: { Client(token: "a1") })
        check(false, "a refused upload")
    } catch {
        check(errorCodeOf(error) == .signedOut && Stub.calls.count == 1 && TestHooks.keychains[2] == saved, "an upload is not repeated")
    }
}
TestHooks.keychains = [:]
AccountSlot.$number.withValue(2) { Cache.delete() }
try? FileManager.default.removeItem(at: TestHooks.support)
for slot in 1...3 { try? FileManager.default.removeItem(atPath: AccountSlot.$number.withValue(slot) { AccountSlot.name(TestHooks.support.path) } + ".lock") }

try? FileManager.default.removeItem(at: folder)
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
