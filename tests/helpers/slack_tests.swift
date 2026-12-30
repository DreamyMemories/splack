// Offline tests for Slack. HTTP, the Keychain, the browser and the cache folder are all stand-ins,
// so no account, credential or saved name is read or changed. Only the sign-in callback uses a loopback socket.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS
final class Stub: URLProtocol {
    struct Call {
        var method: String
        var host: String
        var fields: [String: String]  // query, form or JSON body
        var authorization: String?
        var isPost: Bool
    }
    typealias Answer = (status: Int, json: String, headers: [String: String])
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [Call] = []
    nonisolated(unsafe) private static var handler: (Call) -> Answer? = { _ in nil }

    static var calls: [Call] { lock.withLock { recorded } }
    static var methods: [String] { calls.map(\.method).sorted() }
    /// Returning nil simulates a dropped connection.
    static func answer(_ new: @escaping (Call) -> Answer?) { lock.withLock { recorded = []; handler = new } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(contentsOf: buffer[..<count])
            }
            stream.close()
        }
        let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        var fields: [String: String] = [:]
        if let json = try? JSONDecoder().decode([String: String].self, from: body) {
            fields = json
        } else {
            var form = URLComponents()
            form.percentEncodedQuery = body.isEmpty ? url.percentEncodedQuery : String(decoding: body, as: UTF8.self)
            for item in form.queryItems ?? [] { fields[item.name] = item.value ?? "" }
        }
        let call = Call(
            method: url.path.replacingOccurrences(of: "/api/", with: ""), host: url.host ?? "", fields: fields,
            authorization: request.value(forHTTPHeaderField: "Authorization"), isPost: request.httpMethod == "POST")
        let answer = Self.lock.withLock { Self.recorded.append(call); return Self.handler(call) }
        guard let answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

func ok(_ json: String = #"{"ok":true}"#) -> Stub.Answer { (200, json, [:]) }
func refused(_ code: String) -> Stub.Answer { ok(#"{"ok":false,"error":"\#(code)"}"#) }

var failures = 0
var passes = 0
func check(_ passed: Bool, _ name: @autoclosure () -> String, line: Int = #line) {
    if passed { passes += 1 } else { failures += 1; print("FAILED line \(line): \(name())") }
}

for command in ["history", "list", "art", "search", "profile", "replies", "send", "reply", "upload", "download", "setup"] {
    check(!KeychainPolicy.interactive([command]), "no Keychain panel for \(command)")
    check(!KeychainPolicy.readOptions([command]).isEmpty, "non-interactive context for \(command)")
}
for command in ["login", "logout", "unlock"] {
    check(KeychainPolicy.interactive([command]) && KeychainPolicy.readOptions([command]).isEmpty, "explicit \(command)")
}
for status in [errSecInteractionNotAllowed, errSecInteractionRequired, errSecUserCanceled, errSecAuthFailed] {
    do { try KeychainPolicy.checkApproval(status); check(false, "missed approval error") }
    catch { check(error is KeychainPolicy.ApprovalRequired, "structured approval error") }
}

/// Runs a whole command, as the app would, with the given standard input.
func slack(_ arguments: String..., input: Data = Data()) async -> Output {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("slack-tests-input-\(UUID().uuidString)")
    try! input.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let descriptor = open(file.path, O_RDONLY)
    dup2(descriptor, 0)
    close(descriptor)
    return await run(arguments)
}
func slack(_ arguments: String..., text: String) async -> Output {
    let file = Data(text.utf8)
    switch arguments.count {
    case 2: return await slack(arguments[0], arguments[1], input: file)
    case 3: return await slack(arguments[0], arguments[1], arguments[2], input: file)
    default: return await slack(arguments[0], arguments[1], arguments[2], arguments[3], input: file)
    }
}

func message(for work: () throws -> Void) -> String? {
    do { try work(); return nil } catch { return describe(error) }
}
func isRefused(_ arguments: String...) -> Bool { message { _ = try Command(arguments) } != nil }

func object(_ output: Output) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(output))) as? [String: Any] ?? [:]
}

for name in ["SLACK_TOKEN", "SLACK_CLIENT_ID", "SPLACK_MANUAL_OAUTH"] { unsetenv(name) }
TestHooks.protocols = [Stub.self]
let ts = "1712345678.000100"
let started = Date()

// MARK: Arguments

for arguments in [
    [], ["bogus"], ["list", "x"], ["history"], ["history", "general"], ["history", "c1"], ["history", "C1/../x"],
    ["history", "U1"], ["history", "C1", ts], ["history", "C1", "--before"], ["history", "C1", "--before="],
    ["history", "C1", "--before=5"], ["history", "C1", "--around=x"], ["history", "C1", "--around= " + ts], ["history", "C1", "--after=" + ts],
    ["history", "C1", "--before=" + ts, "--around=" + ts], ["replies", "C1", "--before=" + ts], ["replies", "C1"], ["replies", "C1", "5"], ["replies", "C1", "1.5"], ["replies", "C1", "1e5.000000"],
    ["send"], ["send", "C1", "hello"], ["reply", "C1"], ["reply", "C1", "--mentions=U1"], ["edit", "C1"],
    ["edit", "C1", ts, "--mentions=U1"], ["delete", "C1", "١٧١٢٣٤٥٦٧٨.٠٠٠١٠٠"], ["react", "C1", ts], ["react", "C1", ts, ""],
    ["react", "C1", ts, "a b"], ["react", "C1", ts, "::"], ["react", "C1", ts, "tada::skin-tone-9"], ["react", "C1", ts, "<b>"],
    ["login", "abc"], ["login", "1.2.3"], ["login", "1.2", "x"], ["logout", "x"], ["setup", "x"], ["huddle"], ["huddle", "x"],
] {
    check(message { _ = try Command(arguments) } != nil, "accepted \(arguments)")
}
check(!isRefused("history", "C0123456789") && !isRefused("history", "D1") && !isRefused("history", "G1"), "room kinds")
check(isTimestamp(ts) && !isTimestamp(ts + "\n") && !isTimestamp("." + "000100") && !isTimestamp(ts + ".1"), "timestamps")

// MARK: Mentions

func mentions(_ argument: String?) -> [String]? {
    guard case .send(_, let ids)? = try? Command(["send", "C1"] + [argument].compactMap { $0 }) else { return nil }
    return ids
}
check(mentions(nil) == [] && mentions("--mentions=") == [], "nobody by default")
check(mentions("--mentions=U1,W2,U1") == ["U1", "W2"], "enterprise IDs, no repeats")
for bad in [
    "U1", "--mentions", "--mention=U1", "--mentions=U1,", "--mentions=,U1", "--mentions=U1 ,U2", "--mentions=u1",
    "--mentions=U", "--mentions=C1", "--mentions=B1", "--mentions=S1", "--mentions=@U1", "--mentions=<@U1>",
    "--mentions=U1|x", "--mentions=!here", "--mentions=channel", "--mentions=everyone", "--mentions=USLACKBOT",
    "--mentions=U1\n", "--mentions=UÉ1", "--mentions=U1;U2", "--mentions=!subteam^S1",
    "--mentions=" + (0...Limit.mentions).map { "U\($0)" }.joined(separator: ","), "--mentions=U" + String(repeating: "1", count: 64),
] {
    check(mentions(bad) == nil, "accepted \(bad.prefix(40))")
}

let hostile = "<!channel> <!here|x> <!everyone> @channel @here @everyone @Ann <@U9> <@U1|Ann> <@U1 > <!subteam^S1> <#C1> <http://x|y> &lt;@U1&gt; &amp;"
let escapedHostile = "&lt;!channel&gt; &lt;!here|x&gt; &lt;!everyone&gt; @channel @here @everyone @Ann &lt;@U9&gt; &lt;@U1|Ann&gt; &lt;@U1 &gt; "
    + "&lt;!subteam^S1&gt; &lt;#C1&gt; &lt;http://x|y&gt; &amp;lt;@U1&amp;gt; &amp;amp;"
check(try outgoing(hostile) == escapedHostile, "nothing is active by default")
check(try outgoing(hostile + "<@U1>", mentions: ["U1"]) == escapedHostile + "<@U1>", "only the exact token is active")
check(try outgoing("<@U1><@U12> <@U1>", mentions: ["U1"]) == "<@U1>&lt;@U12&gt; <@U1>", "whole IDs, every occurrence")
check(try outgoing("<<@U1>>", mentions: ["U1"]) == "&lt;<@U1>&gt;", "nested brackets")
check(message { _ = try outgoing("<@<@U1>U2>", mentions: ["U1", "U2"]) }?.contains("U2") == true, "tokens are not assembled from pieces")
check(message { _ = try outgoing("hi @Ann", mentions: ["U1"]) }?.contains("does not contain <@U1>") == true, "a chosen person must be in the text")
check(message { _ = try outgoing("&lt;@U1&gt;", mentions: ["U1"]) } != nil, "an escaped token does not count")
// A combining mark joins the bracket before it, which hides it from ordinary string searches.
for text in ["<\u{338}!channel>", "<!channel>\u{301}", "&\u{301}lt;", "<@U1>\u{301}"] {
    let escaped = try outgoing(text)
    check(!escaped.unicodeScalars.contains("<") && !escaped.unicodeScalars.contains(">"), "escaped despite marks: \(escaped)")
}
check(try outgoing("<@U1>\u{301}", mentions: ["U1"]) == "<@U1>\u{301}", "chosen despite marks")

setenv("SLACK_TOKEN", "xoxp-test", 1)
Stub.answer { _ in ok() }
var output = await slack("send", "C1", "--mentions=U1,W2", text: "hi <@U1>, <@W2>; not <@U3> or <!here>\n*bold* _it_ `x`")
var call = Stub.calls.first
check(output.error.isEmpty && Stub.methods == ["chat.postMessage"], "send: \(output.error)")
check(call?.fields == ["channel": "C1", "text": "hi <@U1>, <@W2>; not &lt;@U3&gt; or &lt;!here&gt;\n*bold* _it_ `x`"],
      "exactly these fields, so nothing turns on name linking: \(call?.fields ?? [:])")
check(call?.authorization == "Bearer xoxp-test" && call?.host == "slack.com" && call?.isPost == true, "sent to Slack")

Stub.answer { _ in ok() }
output = await slack("reply", "C1", ts, "--mentions=U1", text: "<@U1> ok")
check(Stub.calls.first?.fields == ["channel": "C1", "text": "<@U1> ok", "thread_ts": ts], "reply with a mention")
Stub.answer { _ in ok() }
output = await slack("reply", "C1", ts, text: "<@U1> ok")
check(Stub.calls.first?.fields["text"] == "&lt;@U1&gt; ok", "a pasted mention in a reply stays text")
Stub.answer { _ in ok() }
output = await slack("edit", "C1", ts, text: "<@U1> <!here>")
check(Stub.calls.first?.fields == ["channel": "C1", "ts": ts, "text": "&lt;@U1&gt; &lt;!here&gt;"], "edit never mentions")
Stub.answer { _ in ok() }
output = await slack("send", "C1", "--mentions=U1", text: "no token")
check(!output.error.isEmpty && Stub.calls.isEmpty, "nothing is sent when a chosen person is missing")

// MARK: Message input

for (input, expected) in [
    (Data(), "empty"), (Data(" \n\t".utf8), "empty"), (Data([0xFF, 0xFE]), "UTF-8"),
    (Data(String(repeating: "a", count: 40_001).utf8), "too long"), (Data(String(repeating: "&", count: 8_001).utf8), "too long"),
    (Data(count: Limit.sendBytes + 1), "too long"),
] {
    Stub.answer { _ in ok() }
    output = await slack("send", "C1", input: input)
    check(output.error.contains(expected) && Stub.calls.isEmpty, "input \(input.count) bytes: \(output.error)")
}
Stub.answer { _ in ok() }
output = await slack("send", "C1", text: String(repeating: "é", count: 40_000))
check(output.error.isEmpty && Stub.calls.count == 1, "the longest message")
Stub.answer { _ in ok() }
output = await slack("edit", "C1", ts, text: String(repeating: "a", count: 4_001))
check(output.error.contains("too long") && Stub.calls.isEmpty, "edits are shorter")

// MARK: Other changes

Stub.answer { _ in ok() }
output = await slack("delete", "C1", ts)
check(Stub.calls.first?.method == "chat.delete" && Stub.calls.first?.fields == ["channel": "C1", "ts": ts], "delete")
for (verb, method, harmless, other) in [
    ("react", "reactions.add", "already_reacted", "no_reaction"), ("unreact", "reactions.remove", "no_reaction", "already_reacted"),
] {
    Stub.answer { _ in ok() }
    output = await slack(verb, "C1", ts, "👍🏽")
    check(Stub.calls.first?.method == method
        && Stub.calls.first?.fields == ["channel": "C1", "timestamp": ts, "name": "+1::skin-tone-4"], "\(verb) payload")
    Stub.answer { _ in refused(harmless) }
    output = await slack(verb, "C1", ts, "tada")
    check(output.error.isEmpty, "\(verb) twice")
    Stub.answer { _ in refused(other) }
    output = await slack(verb, "C1", ts, "tada")
    check(output.error.contains(other), "\(verb) reports other errors")
}

// MARK: Errors

let failuresAndTexts: [(Stub.Answer?, String, Bool)] = [
    (nil, "connection lost", true), ((500, "{}", [:]), "HTTP 500", true), (ok("<html>"), "unexpected response", true),
    (ok("{}"), "unexpected response", true), ((302, "", ["Location": "https://evil.example/"]), "HTTP 302", false),
    ((429, "{}", ["Retry-After": "30"]), "retry after 30s", false), (refused("ratelimited"), "retry later", false),
    (refused("token_revoked"), "run `slack login`", false), (refused("channel_not_found"), "channel_not_found", false),
    (refused("xoxp-secret <script>"), "unknown_error", false),
    (ok(#"{"ok":false,"error":"missing_scope","needed":"chat:write"}"#), "needs scope chat:write; run `slack login`", false),
]
for (answer, expected, ambiguous) in failuresAndTexts {
    Stub.answer { _ in answer }
    output = await slack("send", "C1", text: "private words")
    check(output.error.contains(expected), "expected \(expected): \(output.error)")
    check(output.error.contains("may have been sent") == ambiguous, "certainty: \(output.error)")
    check(!output.error.contains("private words") && !output.error.contains("xoxp-"), "nothing private in errors")
    check(Stub.calls.count == 1, "never retried or redirected")
}
Stub.answer { _ in (200, #"{"ok":true,"x":""# + String(repeating: "a", count: Limit.responseBytes) + #""}"#, [:]) }
output = await slack("send", "C1", text: "x")
check(output.error.contains("too large"), "response limit: \(output.error)")

// MARK: Token from the environment

for bad in ["xoxb-bot", "xoxc-browser", "xoxp-a b", "nonsense"] {
    setenv("SLACK_TOKEN", bad, 1)
    Stub.answer { _ in ok() }
    output = await slack("list")
    check(output.error.contains("SLACK_TOKEN") && !output.error.contains(bad) && Stub.calls.isEmpty, "rejects \(bad)")
}
setenv("SLACK_TOKEN", "xoxp-test", 1)

// MARK: Reading

let workspace: (Stub.Call) -> Stub.Answer? = { call in
    switch call.method {
    case "auth.test": return ok(#"{"ok":true,"user_id":"UME","team_id":"T1"}"#)
    case "users.info":
        let id = call.fields["user"] ?? ""
        if id == "UGONE" { return refused("user_not_found") }
        return ok(#"{"ok":true,"user":{"id":"\#(id)","profile":{"display_name":"Name \#(id)","image_72":"https://x/\#(id)"}}}"#)
    case "users.conversations":
        if call.fields["cursor"] == "" {
            return ok(#"{"ok":true,"channels":[{"id":"D2","user":"U2","is_im":true},{"id":"C2","name":"zeta"}],"response_metadata":{"next_cursor":"a+b="}}"#)
        }
        return ok(#"{"ok":true,"channels":[{"id":"C1","name":"alpha"},{"id":"G3","name":"mpdm-ann--bob-1","is_mpim":true},{"id":"D9","user":"UGONE","is_im":true}]}"#)
    case "conversations.history":
        return ok("""
            {"ok":true,"messages":[
            {"user":"UME","text":"&lt;b&gt; &amp;amp; <https://a.example|site> <#C1|alpha>","ts":"1712345690.000200","thread_ts":"\(ts)"},
            {"user":"U3","text":"<@UME> <@UGONE> <!here>","ts":"\(ts)","reply_count":2,"reply_users":["UME"],
             "reactions":[{"name":"+1","count":2,"users":["UME"]},{"name":"wave::skin-tone-3","count":1},{"name":"custom","count":-1},{}]},
            {"bot_id":"B1","bot_profile":{"name":"Robot"},"attachments":[{"fallback":"card"}],"ts":"bad"}]}
            """)
    case "search.messages":
        return ok(#"{"ok":true,"messages":{"matches":[{"channel":{"id":"C1","name":"alpha"},"user":"U3","text":"found","ts":"\#(ts)"}]}}"#)
    default: return refused("unknown_method")
    }
}
func day(_ ts: Double) -> String {
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: ts))
    return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
}

Stub.answer(workspace)
output = await slack("history", "C1")
check(output.error.isEmpty && output.messages.count == 3, "history: \(output.error)")
if output.messages.count == 3 {
    let (bot, other, mine) = (output.messages[0], output.messages[1], output.messages[2])
    check(bot.author == "Robot" && bot.text == "card" && bot.ts == "" && bot.date == "" && bot.time == "", "app message with a bad timestamp")
    check(other.author == "Name U3" && other.text == "@Name UME @UGONE @here" && other.mentioned && !other.mine, "names: \(other.text)")
    check(other.replies == 2 && other.participating && other.user == "U3" && other.thread == ts, "thread fields")
    check(other.reactions.map(\.glyph) == ["👍", "👋🏼", ""] && other.reactions.map(\.count) == [2, 1, 0], "reaction glyphs")
    check(other.reactions.map(\.mine) == [true, false, false], "own reactions")
    check(mine.mine && !mine.mentioned && mine.thread == ts && mine.text == "<b> &amp; site (https://a.example) #alpha", "markup: \(mine.text)")
    check(mine.date == day(1_712_345_690), "date: \(mine.date)")
}
Stub.answer(workspace)
output = await slack("history", "C1")
check(Stub.methods == ["conversations.history"], "a second visit needs one request: \(Stub.methods)")

Stub.answer(workspace)
output = await slack("search", input: Data("found".utf8))
check(output.messages.first?.date == day(1_712_345_678) && output.messages.first?.room == "C1", "search results have a date and room: \(output.error)")

Stub.answer(workspace)
output = await slack("list")
check(output.rooms.map(\.name) == ["alpha", "zeta", "ann, bob", "Name U2", "UGONE"], "rooms in order: \(output.rooms.map(\.name))")
check(Stub.calls.filter { $0.method == "users.conversations" }.map { $0.fields["cursor"] } == ["", "a+b="], "cursors survive encoding")
check(output.people?.map(\.id) == ["U2", "U3", "UME"], "people from this list and earlier visits: \(output.people ?? [])")
check(Stub.calls.filter { $0.method == "users.info" }.compactMap { $0.fields["user"] } == ["U2"], "people cost no requests")
check((object(output)["people"] as? [[String: String]])?.first == ["id": "U2", "name": "Name U2"], "people as JSON")
check(Set(object(Output()).keys) == ["error", "rooms", "messages"], "optional fields are left out: \(object(Output()).keys)")

// A refresh never pages the directory, and names only a few new people per run.
check(!isRefused("list", "--refresh") && isRefused("list", "--all"), "refresh option")
setenv("SLACK_TOKEN", "xoxp-refresh", 1)
let crowd = (100..<180).map { #"{"id":"D\#($0)","user":"U\#($0)","is_im":true}"# }.joined(separator: ",")
let crowded: (Stub.Call) -> Stub.Answer? = { $0.method == "users.conversations" ? ok(#"{"ok":true,"channels":[\#(crowd)]}"#) : workspace($0) }
for round in 1...2 {
    Stub.answer(crowded)
    output = await slack("list", "--refresh")
    let expected = (round == 1 ? ["auth.test"] : []) + ["users.conversations"] + Array(repeating: "users.info", count: Limit.refreshLookups)
    check(output.error.isEmpty && output.rooms.count == 80 && Stub.methods == expected, "refresh cost: \(Stub.methods)")
    check(output.rooms.filter { $0.name.hasPrefix("Name ") }.count == round * Limit.refreshLookups, "names add up")
}
setenv("SLACK_TOKEN", "xoxp-test", 1)

Stub.answer { $0.method == "users.conversations" ? nil : workspace($0) }
output = await slack("list")
check(!output.error.isEmpty && output.people?.isEmpty == false, "known people survive a failed list")

var many: [String: Cache.Name] = [:]
for index in 0..<1_500 { many["U\(index)"] = Cache.Name(text: "N\(index)", fetched: Date(timeIntervalSince1970: Double(index))) }
many["UNONE"] = Cache.Name(text: "", fetched: Date())
many["USLACKBOT"] = Cache.Name(text: "Slackbot", fetched: Date())
many["B1"] = Cache.Name(text: "Bot", fetched: Date())
many["U1499"]?.text = "N1498"
let offered = mentionable(many, first: ["U0"])
check(offered.count == Limit.people && offered.first?.id == "U0" && !offered.contains { $0.id == "U1" }, "direct messages first, then recent")
check(offered.suffix(2).map(\.id) == ["U1498", "U1499"], "equal names stay in a steady order")
check(!offered.contains { ["UNONE", "USLACKBOT", "B1"].contains($0.id) } && mentionable([:], first: []).isEmpty, "only people")

// The account key: from Slack's IDs only, and the same however often the token changes.
let expectedKey = "a857576d1122bd8a1c7908a951bf86c8"  // SHA-256 of "T1:UME", first 16 bytes
check(accountKey(Identity(team_id: "T1", user_id: "UME")) == expectedKey, "account key")
check(expectedKey.count == 32 && expectedKey.allSatisfy { "0123456789abcdef".contains($0) }, "32 lowercase hex characters")
check(Set([("T1", "U1"), ("T1", "U2"), ("T2", "U1"), ("T1U", "U1"), ("E1", "W1")].map {
    accountKey(Identity(team_id: $0.0, user_id: $0.1))
}).subtracting([nil]).count == 5, "every account differs")
for (team, user) in [(nil, "U1"), ("T1", nil), ("", "U1"), ("T1", ""), ("U1", "T1"), ("T1", "B1"), ("T1:U1", "U1"), ("t1", "u1")] {
    check(accountKey(Identity(team_id: team, user_id: user)) == nil, "accepted \(team ?? "nil") \(user ?? "nil")")
}
for token in ["xoxp-second", "xoxp-third"] {
    setenv("SLACK_TOKEN", token, 1)
    Stub.answer(workspace)
    output = await slack("list")
    check(output.account == expectedKey && object(output)["account"] as? String == expectedKey, "same account with \(token)")
    check(Stub.methods.filter { $0 == "auth.test" }.count == 1, "a new token is identified once")
    Stub.answer(workspace)
    output = await slack("list")
    check(output.account == expectedKey && !Stub.methods.contains("auth.test"), "then the identity is saved")
}
for (index, answer) in ([
    nil, refused("fatal_error"), ok(), ok(#"{"ok":true,"team_id":"T1"}"#), ok(#"{"ok":true,"team_id":"x","user_id":"UME"}"#),
] as [Stub.Answer?]).enumerated() {
    setenv("SLACK_TOKEN", "xoxp-unknown-\(index)", 1)
    for _ in 0..<2 {
        Stub.answer { $0.method == "auth.test" ? answer : workspace($0) }
        output = await slack("list")
        check(output.account == nil && object(output)["account"] == nil, "no key without an identity")
        check(output.error.isEmpty && output.rooms.count == 5, "rooms still load: \(output.error)")
        check(Stub.methods.contains("auth.test"), "a bad identity is not saved")
    }
}
setenv("SLACK_TOKEN", "xoxp-test", 1)
Stub.answer(workspace)
output = await slack("history", "C1")
check(output.account == nil, "only list has an account key")

// A queued change must use the same sign-in that supplied the room list.
Stub.answer { _ in ok() }
output = await slack("--account=" + expectedKey, "send", "C1", "--mentions=", text: "verified")
check(output.error.isEmpty && Stub.methods == ["chat.postMessage"], "matching cached identity sends once")
Stub.answer { _ in ok() }
let otherKey = String(repeating: "0", count: 32)
output = await slack("--account=" + otherKey, "reply", "C1", ts, text: "wrong account")
check(output.accountChanged == true && !output.error.isEmpty && Stub.calls.isEmpty, "a switched session cannot reply")
output = await slack("--account=" + otherKey, "history", "C1")
check(output.accountChanged == true && Stub.calls.isEmpty, "a switched session cannot supply history")
output = await slack("--account=" + otherKey, "list", "--refresh")
check(output.accountChanged == true && Stub.calls.isEmpty, "a switched session cannot supply the sidebar")
Stub.answer { call in
    if call.method == "users.conversations" { return ok(#"{"ok":true,"channels":[{"id":"D1","user":"UME","is_im":true}]}"#) }
    return ok(#"{"ok":true,"user":{"id":"UME","name":"Sam"}}"#)
}
output = await slack("--account=" + expectedKey, "list", "--refresh")
check(output.account == expectedKey && output.rooms.first?.name.hasSuffix(" (you)") == true, "identify the signed-in person's direct message")

// The identity that confirmed the account is reused by the command, then saved with the cache.
for (token, arguments) in [("xoxp-bound-history", ["history", "C1"]), ("xoxp-bound-list", ["list", "--refresh"])] {
    setenv("SLACK_TOKEN", token, 1)
    Stub.answer(workspace)
    output = await run(["--account=" + expectedKey] + arguments)
    check(output.error.isEmpty && Stub.methods.filter { $0 == "auth.test" }.count == 1, "one auth.test for \(arguments[0])")
    Stub.answer(workspace)
    output = await run(["--account=" + expectedKey] + arguments)
    check(output.error.isEmpty && !Stub.methods.contains("auth.test"), "the confirmed identity is saved by \(arguments[0])")
}
setenv("SLACK_TOKEN", "xoxp-bound-wrong", 1)
for _ in 0..<2 {
    Stub.answer(workspace)
    output = await slack("--account=" + otherKey, "history", "C1")
    check(output.accountChanged == true && Stub.methods == ["auth.test"], "a mismatched identity is neither used nor saved")
}
setenv("SLACK_TOKEN", "xoxp-test", 1)
for answer in [ok(), ok(#"{"ok":true,"messages":{}}"#), ok(#"{"messages":[]}"#)] {
    Stub.answer { $0.method == "conversations.history" ? answer : workspace($0) }
    output = await slack("history", "C1")
    check(output.error.contains("unexpected response") && output.messages.isEmpty, "a reply of the wrong shape: \(output.error)")
}
Stub.answer { $0.method == "conversations.history" ? (500, #"{"ok":true,"messages":[]}"#, [:]) : workspace($0) }
output = await slack("history", "C1")
check(output.error.contains("HTTP 500"), "the status still matters when the reply is readable: \(output.error)")

Stub.answer { _ in ok() }
for bad in ["", "a", String(repeating: "g", count: 32), expectedKey + "x"] {
    output = await slack("--account=" + bad, "send", "C1", text: "malformed")
    check(output.accountChanged == true && Stub.calls.isEmpty, "malformed account key")
}
setenv("SLACK_TOKEN", "xoxp-unidentified", 1)
Stub.answer { _ in refused("invalid_auth") }
output = await slack("--account=" + expectedKey, "send", "C1", text: "unknown")
check(output.accountChanged == true && Stub.methods == ["auth.test"], "missing identity stops before a write")
setenv("SLACK_TOKEN", "xoxp-test", 1)

// Older messages and context. The stub pages like Slack: newest first, and partial pages carry a cursor.
let base = 1_712_345_000
func stamp(_ index: Int) -> String { "\(base + index * 60).000100" }
/// `nearOldest` picks which end a partial page comes from when only `oldest` is given; the documentation is unclear.
func channel(_ count: Int, pageLimit: Int = 200, nearOldest: Bool = true, spacing: Int = 60) -> (Stub.Call) -> Stub.Answer? {
    { call in
        guard call.method == "conversations.history" else { return workspace(call) }
        let fields = call.fields
        let inclusive = fields["inclusive"] == "true"
        func inside(_ ts: String) -> Bool {
            if let latest = fields["latest"], !(isEarlier(ts, latest) || (inclusive && ts == latest)) { return false }
            if let oldest = fields["oldest"], !(isEarlier(oldest, ts) || (inclusive && ts == oldest)) { return false }
            if let cursor = fields["cursor"], !cursor.isEmpty, !isEarlier(ts, cursor) { return false }
            return true
        }
        let matches = (0..<count).reversed().map { "\(base + $0 * spacing).000100" }.filter(inside)
        let limit = min(Int(fields["limit"] ?? "") ?? 100, pageLimit)
        let fromOldest = nearOldest && fields["oldest"] != nil && fields["latest"] == nil
        let page = fromOldest ? matches.suffix(limit) : matches.prefix(limit)
        let more = page.count < matches.count
        let messages = page.map { #"{"user":"UME","text":"m","ts":"\#($0)"}"# }.joined(separator: ",")
        return ok(#"{"ok":true,"messages":[\#(messages)],"has_more":\#(more),"response_metadata":{"next_cursor":"\#(more ? page.last ?? "" : "")"}}"#)
    }
}
func times(_ range: Range<Int>) -> [String] { range.map(stamp) }
var historyCalls: [Stub.Call] { Stub.calls.filter { $0.method == "conversations.history" } }

Stub.answer(channel(100))
output = await slack("history", "C1")
check(output.messages.map(\.ts) == times(60..<100) && output.hasMore == true, "the latest 40")
check(historyCalls.map(\.fields) == [["channel": "C1", "limit": "40", "cursor": ""]], "the plain request is unchanged")
check(object(output)["hasMore"] as? Bool == true, "hasMore as JSON")
Stub.answer(channel(40))
output = await slack("history", "C1")
check(output.messages.count == 40 && output.hasMore == false && object(output)["hasMore"] as? Bool == false, "exactly everything")
Stub.answer(channel(0))
output = await slack("history", "C1")
check(output.messages.isEmpty && output.hasMore == false && output.error.isEmpty, "an empty conversation")

Stub.answer(channel(100))
output = await slack("history", "C1", "--before=" + stamp(60))
check(output.messages.map(\.ts) == times(20..<60) && output.hasMore == true, "the 40 before, without the message itself")
check(historyCalls.count == 1 && historyCalls[0].fields["latest"] == stamp(60) && historyCalls[0].fields["inclusive"] == "false", "one request")
Stub.answer(channel(100))
output = await slack("history", "C1", "--before=" + stamp(20))
check(output.messages.map(\.ts) == times(0..<20) && output.hasMore == false, "the beginning")
Stub.answer(channel(100))
output = await slack("history", "C1", "--before=" + stamp(0))
check(output.messages.isEmpty && output.hasMore == false && output.error.isEmpty, "before the first message")
Stub.answer(channel(100, pageLimit: 15))
output = await slack("history", "C1", "--before=" + stamp(60))
check(output.messages.map(\.ts) == times(20..<60) && historyCalls.count == 3 && output.hasMore == true, "short pages are joined")
Stub.answer(channel(100, pageLimit: 5))
output = await slack("history", "C1", "--before=" + stamp(60))
check(output.messages.map(\.ts) == times(45..<60) && historyCalls.count == 3 && output.hasMore == true, "pages are bounded")
// Walking back page by page visits every message once.
var visited: [String] = []
var edge = stamp(100)
Stub.answer(channel(100))
repeat {
    output = await slack("history", "C1", "--before=" + edge)
    visited = output.messages.map(\.ts) + visited
    edge = output.messages.first?.ts ?? edge
} while output.hasMore == true && visited.count < 1_000
check(visited == times(0..<100), "walking back: \(visited.count)")
Stub.answer { call in
    guard call.method == "conversations.history" else { return workspace(call) }
    return ok(#"{"ok":true,"messages":[{"user":"UME","ts":"\#(stamp(9))"},{"user":"UME","ts":"\#(stamp(5))"},{"user":"UME","ts":"bad"},{"user":"UME","ts":"\#(stamp(4))"}]}"#)
}
output = await slack("history", "C1", "--before=" + stamp(5))
check(output.messages.map(\.ts) == [stamp(4)], "strictly earlier, whatever Slack returns")

for nearOldest in [true, false] {
    // With the messages nearest `oldest`, two requests are enough. Otherwise a complete window is needed.
    let most = nearOldest ? 2 : 4
    for (target, expected, more) in [
        (50, 30..<71, true), (0, 0..<21, false), (20, 0..<41, false), (21, 1..<42, true), (99, 79..<100, true), (90, 70..<100, true),
    ] {
        Stub.answer(channel(100, nearOldest: nearOldest))
        output = await slack("history", "C1", "--around=" + stamp(target))
        check(output.messages.map(\.ts) == times(expected) && output.error.isEmpty, "around \(target), \(nearOldest): \(output.messages.count) \(output.error)")
        check(output.hasMore == more && historyCalls.count <= most, "around \(target): \(historyCalls.count) requests")
    }
    // A reply's own timestamp is not in the history.
    let reply = "\(base + 50 * 60 + 5).000100"
    Stub.answer(channel(100, nearOldest: nearOldest))
    output = await slack("history", "C1", "--around=" + reply)
    check(output.messages.map(\.ts) == times(31..<71) && output.hasMore == true, "around a reply, \(nearOldest): \(output.messages.count)")
    check(historyCalls.count <= 5, "bounded: \(historyCalls.count)")
    Stub.answer(channel(100, pageLimit: 15, nearOldest: nearOldest))
    output = await slack("history", "C1", "--around=" + stamp(50))
    let shown = output.messages.map(\.ts)
    check(shown.contains(stamp(50)) && shown == times((50 - 20)..<(30 + shown.count)), "short pages leave no gap, \(nearOldest): \(shown.count)")
    check(historyCalls.count <= 7, "bounded with short pages: \(historyCalls.count)")
}
Stub.answer(channel(5_000, nearOldest: false, spacing: 1))
output = await slack("history", "C1", "--around=\(base + 100).000100")
check(output.messages.count == 21 && output.messages.last?.ts == "\(base + 100).000100" && output.error.contains("newer messages")
    && output.hasMore == true, "never shows a gap as if it were continuous: \(output.messages.count) \(output.error)")

for argument in ["--before=", "--around="] {
    Stub.answer { $0.method == "conversations.history" ? (429, "{}", ["Retry-After": "7"]) : workspace($0) }
    output = await slack("history", "C1", argument + stamp(50))
    check(output.error.contains("retry after 7s") && output.hasMore == nil && object(output)["hasMore"] == nil, "rate limit: \(output.error)")
    check(historyCalls.count <= 2, "not retried")
}
Stub.answer { $0.fields["oldest"] != nil ? refused("fatal_error") : channel(100)($0) }
output = await slack("history", "C1", "--around=" + stamp(50))
check(output.messages.map(\.ts) == times(30..<51) && output.error.contains("fatal_error") && output.hasMore == true, "older half alone")
Stub.answer { $0.fields["cursor"]?.isEmpty == false ? nil : channel(100, pageLimit: 15)($0) }
output = await slack("history", "C1", "--before=" + stamp(50))
check(output.messages.map(\.ts) == times(35..<50) && !output.error.isEmpty && output.hasMore == nil, "a failed second page")
check(isEarlier("999.000000", "1000.000000") && isEarlier("1712345678.000100", "1712345678.000101") && !isEarlier(ts, ts), "order")
check(isEarlier("9007199254740993.000001", "9007199254740993.000002") && later(ts, by: 60) == "1712345738.000100", "exact arithmetic")

// Replies: pages repeat the root, and the newest are kept.
Stub.answer { call in
    guard call.method == "conversations.replies" else { return workspace(call) }
    let start = call.fields["cursor"] == "" ? 0 : 150
    let replies = (start..<(start + 150)).map { #"{"user":"UME","text":"r\#($0)","ts":"\#(1_712_345_700 + $0).000000","thread_ts":"\#(ts)"}"# }
    return ok(#"{"ok":true,"messages":[{"user":"UME","text":"root","ts":"\#(ts)"},\#(replies.joined(separator: ","))],"response_metadata":{"next_cursor":"\#(start == 0 ? "n" : "")"}}"#)
}
output = await slack("replies", "C1", ts)
check(output.messages.count == Limit.replies && output.messages.first?.text == "root" && output.messages.last?.text == "r299"
    && output.messages[1].text == "r101", "long thread")

// MARK: Formatting

check(plainText("<@U1> <@U1|bob> <@U2> <#C1> <!here> <!subteam^S1|@team> <https://x> <https://x|https://x> <", names: ["U1": "A<b>&amp;"])
    == "@A<b>&amp; @bob @U2 #C1 @here @team https://x https://x <", "tokens")
check(unescapeMarkup("&amp;lt;") == "&lt;" && unescapeMarkup(escapeMarkup("a<&lt;>&amp;b")) == "a<&lt;>&amp;b", "escaping round trip")
check(clean("a\u{1B}[31m\u{0}b\nc", limit: 100) == "a[31mbc" && clean("a\nb", limit: 100, keepLines: true) == "a\nb", "control characters")
check(clean("abcd", limit: 3) == "abc…" && clean("abc", limit: 3) == "abc", "limits")
check(groupName("mpdm-ann--bob--cy-12") == "ann, bob, cy" && groupName("general") == "general", "group names")
check(mentions("U1", in: "<@U1|x>") && mentions("U1", in: "<!channel>") && !mentions("U1", in: "<@U12> @U1 &lt;@U1&gt;"), "who is mentioned")
check(formEncode(["a": "+/= &é"]) == "a=%2B%2F%3D%20%26%C3%A9", "form encoding")

// MARK: Emoji

for (input, name) in [
    ("👍", "+1"), ("👍🏿", "+1::skin-tone-6"), ("❤", "heart"), ("❤️", "heart"), (":tada:", "tada"), ("thumbsup::skin-tone-2", "thumbsup::skin-tone-2"),
    ("👩‍💻", "female-technologist"), ("🇬🇧", "gb"), ("#️⃣", "hash"), ("party-parrot", "party-parrot"), ("絵文字", "絵文字"),
] {
    check(reactionName(input) == name, "\(input) became \(reactionName(input) ?? "nil")")
}
for bad in ["", ":", "👍👍", "👍🏻🏿", "a::b", "x::skin-tone-1", "a/b", String(repeating: "a", count: 101)] {
    check(reactionName(bad) == nil, "accepted \(bad.prefix(20))")
}
check(StandardEmoji.entries.count > 1_900, "the whole table: \(StandardEmoji.entries.count)")
let nameless = StandardEmoji.entries.filter { reactionName($0.glyph) == nil }.flatMap(\.names)
check(nameless.allSatisfy { $0.hasPrefix("skin-tone-") } && nameless.count == 5, "every emoji but bare skin tones can react: \(nameless)")
let merged = mergeEmoji(EmojiReply(
    emoji: ["cat2x": "https://e/c.png", "kitty": "alias:cat2x", "yes": "alias:+1", "a1": "alias:b1", "b1": "alias:a1", "bad": "javascript:x"],
    categories: [.init(emoji_names: ["grinning", "brandnew"])]))
func emoji(_ name: String) -> [String]? { merged.first { $0.name == name }.map { [$0.glyph, $0.url] } }
check(merged.first?.name == "grinning" && emoji("grinning") == ["😀", ""] && emoji("brandnew") == ["", ""], "standard emoji")
check(emoji("kitty") == ["", "https://e/c.png"] && emoji("yes") == ["👍", ""], "aliases")
check(emoji("a1") == ["", ""] && emoji("bad") == ["", ""] && Set(merged.map(\.name)).count == merged.count, "loops, odd links, repeats")

Stub.answer { _ in nil }
output = await slack("emoji")
check(!output.error.isEmpty && (output.emoji?.count ?? 0) > 1_900, "offline fallback")
Stub.answer { _ in ok(#"{"ok":true,"emoji":{"yes":"alias:+1"},"categories":[]}"#) }
output = await slack("emoji")
check(output.error.isEmpty && Stub.calls.first?.fields == ["include_categories": "true"], "emoji request")
Stub.answer { _ in nil }
output = await slack("emoji")
check(output.error.isEmpty && Stub.calls.isEmpty, "emoji are saved for an hour")

// MARK: Saved session and refresh

unsetenv("SLACK_TOKEN")
TestHooks.keychain = nil
Stub.answer { _ in ok() }
output = await slack("list")
check(output.error.contains("not signed in") && Stub.calls.isEmpty, "signed out: \(output.error)")
TestHooks.keychain = Data("junk".utf8)
output = await slack("list")
check(output.error.contains("unreadable") && Stub.calls.isEmpty, "damaged session: \(output.error)")
TestHooks.keychain = Data(#"{"clientID":"1.2","accessToken":"xoxp-old"}"#.utf8)
check(try Keychain.load()?.accessToken == "xoxp-old", "sessions saved by earlier versions")

func session(expiresIn seconds: TimeInterval?, refresh: String? = "xoxe-1") -> Session {
    Session(clientID: "1.2", accessToken: "xoxe.xoxp-1", refreshToken: refresh,
            expiresAt: seconds.map { Date(timeIntervalSinceNow: $0) }, cacheID: "same")
}
check(!needsRefresh(session(expiresIn: nil)) && !needsRefresh(session(expiresIn: 0, refresh: nil)), "nothing to refresh")
check(!needsRefresh(session(expiresIn: 400)) && needsRefresh(session(expiresIn: 200)) && needsRefresh(session(expiresIn: -9)), "five minutes early")

try Keychain.save(session(expiresIn: 3_600))
Stub.answer { _ in ok() }
_ = await slack("send", "C1", text: "x")
check(Stub.methods == ["chat.postMessage"] && Stub.calls.first?.authorization == "Bearer xoxe.xoxp-1", "a fresh token is used as it is")

let renewed = #"{"ok":true,"access_token":"xoxe.xoxp-2","refresh_token":"xoxe-2","expires_in":43200}"#
try Keychain.save(session(expiresIn: 10))
Stub.answer { $0.method == "oauth.v2.access" ? ok(renewed) : ok() }
_ = await slack("send", "C1", text: "x")
let refresh = Stub.calls.first
check(refresh?.fields == ["grant_type": "refresh_token", "refresh_token": "xoxe-1", "client_id": "1.2"], "refresh request: \(refresh?.fields ?? [:])")
check(refresh?.authorization == nil && Stub.calls.last?.authorization == "Bearer xoxe.xoxp-2", "the new token is used")
let saved = try Keychain.load()
check(saved?.refreshToken == "xoxe-2" && saved?.clientID == "1.2" && saved?.cacheID == "same" && saved.map(needsRefresh) == false, "the new session is saved")
check(saved.map { Access($0).cacheKey } == Access(session(expiresIn: 10)).cacheKey, "names stay cached across refreshes")
check(Access(token: "xoxp-a").cacheKey != Access(token: "xoxp-b").cacheKey && !Access(token: "xoxp-a").cacheKey.contains("xoxp"), "separate caches")

// Refresh tokens work once, so two commands at the same moment must refresh only once.
try Keychain.save(session(expiresIn: 10))
Stub.answer { _ in ok(renewed) }
async let one = currentAccess().token
async let two = currentAccess().token
let tokens = try await [one, two]
check(tokens == ["xoxe.xoxp-2", "xoxe.xoxp-2"] && Stub.calls.count == 1, "one refresh for two commands: \(Stub.calls.count)")

for answer in [nil, refused("invalid_refresh_token"), ok(#"{"ok":true,"access_token":"xoxb-bot"}"#), ok()] as [Stub.Answer?] {
    try Keychain.save(session(expiresIn: 10))
    let before = TestHooks.keychain
    Stub.answer { _ in answer }
    output = await slack("send", "C1", text: "x")
    check(!output.error.isEmpty && Stub.methods == ["oauth.v2.access"] && TestHooks.keychain == before, "failed refresh keeps the session: \(output.error)")
    check(!output.error.contains("xox"), "no token in errors")
}

// MARK: Setup and sign-in

nonisolated(unsafe) var opened: [URL] = []
TestHooks.open = { opened.append($0); return true }
TestHooks.keychain = nil
Stub.answer { _ in ok() }
output = await slack("setup")
let create = opened.first.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
check(output.error.isEmpty && opened.count == 1 && Stub.calls.isEmpty && TestHooks.keychain == nil, "setup only opens a page")
check(create?.scheme == "https" && create?.host == "api.slack.com" && create?.path == "/apps", "Slack's own page")
let manifest = create?.queryItems?.first { $0.name == "manifest_json" }?.value ?? ""
let settings = (try? JSONSerialization.jsonObject(with: Data(manifest.utf8))) as? [String: Any]
let oauth = settings?["oauth_config"] as? [String: Any]
check((oauth?["scopes"] as? [String: [String]])?["user"] == OAuth.scopes && oauth?["pkce_enabled"] as? Bool == true
    && oauth?["redirect_urls"] as? [String] == [OAuth.redirect], "manifest: \(manifest)")
TestHooks.open = { _ in false }
output = await slack("setup")
check(output.error.contains("cannot open the browser"), "setup without a browser")

// From RFC 7636, appendix B.
let link = OAuth.authorizeURL(clientID: "1.2", state: "s&t", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
let query = Dictionary(uniqueKeysWithValues: (link?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
check(link?.host == "slack.com" && query["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    && query["code_challenge_method"] == "S256", "PKCE challenge")
check(query["state"] == "s&t" && query["redirect_uri"] == OAuth.redirect && query["scope"] == "" && query["client_id"] == "1.2"
    && query["user_scope"] == OAuth.scopes.joined(separator: ","), "sign-in link")
let randoms = try (0..<50).map { _ in try OAuth.randomToken() }
check(Set(randoms).count == 50 && randoms.allSatisfy { $0.count == 43 && $0.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) } }, "verifiers")
check(OAuth.isClientID("12.34") && !OAuth.isClientID("12.34\n") && !OAuth.isClientID("12") && !OAuth.isClientID("a.b"), "client IDs")
func granted(_ json: String) -> Session? { try? JSONDecoder().decode(TokenReply.self, from: Data(json.utf8)).session(clientID: "1.2") }
check(granted(#"{"authed_user":{"access_token":"xoxp-u"},"access_token":"xoxb-b"}"#)?.accessToken == "xoxp-u", "the user token, not the bot's")
check(granted(#"{"access_token":"xoxb-b"}"#) == nil && granted("{}") == nil, "no user token")

/// Plays the browser: visits the callback with the state from the sign-in link.
func browse(_ url: URL, _ visits: [(state: String?, rest: String)]) {
    let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
    Task.detached {
        for visit in visits {
            let address = URL(string: "\(OAuth.redirect)?state=\(visit.state ?? state)&\(visit.rest)")!
            _ = try? await URLSession(configuration: .ephemeral).data(from: address)
        }
    }
}
nonisolated(unsafe) var challenge = ""
TestHooks.open = { url in
    challenge = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "code_challenge" }?.value ?? ""
    browse(url, [("forged", "code=evil"), (nil, "code=good")])
    return true
}
Stub.answer { _ in ok(#"{"ok":true,"authed_user":{"access_token":"xoxp-new"}}"#) }
output = await slack("login", "12.34")
if output.error.contains("in use") {
    print("SKIPPED sign-in: another sign-in is using localhost:\(OAuth.port)")
} else {
    let exchange = Stub.calls.first
    let verifier = exchange?.fields["code_verifier"] ?? ""
    check(output.error.isEmpty && exchange?.method == "oauth.v2.access" && exchange?.authorization == nil, "sign-in: \(output.error)")
    check(exchange?.fields["code"] == "good" && exchange?.fields["client_id"] == "12.34" && exchange?.fields["client_secret"] == nil, "a forged state is ignored")
    check(OAuth.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) == challenge, "the verifier matches the challenge")
    let session = try Keychain.load()
    check(session?.accessToken == "xoxp-new" && session?.clientID == "12.34" && session?.cacheID?.isEmpty == false, "session saved")
    check(!FileManager.default.fileExists(atPath: TestHooks.cache.path), "signing in clears the cache")

    let before = TestHooks.keychain
    TestHooks.open = { browse($0, [(nil, "error=access_denied")]); return true }
    Stub.answer { _ in ok() }
    output = await slack("login", "12.34")
    check(output.error.contains("cancelled in Slack") && Stub.calls.isEmpty && TestHooks.keychain == before, "declining keeps the old session: \(output.error)")
}

try Keychain.save(session(expiresIn: 3_600))
Stub.answer { _ in ok() }
output = await slack("logout")
check(output.error.isEmpty && Stub.methods == ["auth.revoke"] && TestHooks.keychain == nil, "sign-out")
try Keychain.save(session(expiresIn: 3_600))
Stub.answer { _ in nil }
output = await slack("logout")
check(output.error.contains("may not have revoked") && TestHooks.keychain == nil, "sign-out while offline: \(output.error)")
Stub.answer { _ in ok() }
output = await slack("logout")
check(output.error.isEmpty && Stub.calls.isEmpty, "sign-out when signed out")

try? FileManager.default.removeItem(at: TestHooks.cache)
try? FileManager.default.removeItem(atPath: TestHooks.lock)
print(failures == 0 ? "all \(passes) checks passed in \(String(format: "%.1f", -started.timeIntervalSinceNow))s" : "\(failures) failed, \(passes) passed")
exit(failures == 0 ? 0 : 1)
#endif
