// Offline tests for Slack. HTTP, the Keychain, the browser and the cache folder are all stand-ins,
// so no account, credential or saved name is read or changed. Only the sign-in callback uses a loopback socket.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS
final class Stub: URLProtocol, @unchecked Sendable {
    struct Call {
        var method: String
        var host: String
        var fields: [String: String]  // query, form or JSON body
        var broadcast: Bool?
        var authorization: String?
        var isPost: Bool
    }
    typealias Answer = (status: Int, json: String, headers: [String: String])
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [Call] = []
    nonisolated(unsafe) private static var handler: (Call) -> Answer? = { _ in nil }
    nonisolated(unsafe) private static var waiting = 0
    nonisolated(unsafe) private static var most = 0
    /// Seconds before the answer arrives. Zero answers at once.
    nonisolated(unsafe) static var latency: (Call) -> TimeInterval = { _ in 0 }

    /// The most delayed requests that were open together.
    static var peak: Int { lock.withLock { most } }
    static var calls: [Call] { lock.withLock { recorded } }
    static var methods: [String] { calls.map(\.method).sorted() }
    /// Returning nil simulates a dropped connection.
    /// Each scenario starts without the pauses that an earlier one left on disk, unless it is about them.
    static func answer(keepingPauses: Bool = false, _ new: @escaping (Call) -> Answer?) {
        if !keepingPauses {
            try? FileManager.default.removeItem(at: TestHooks.quota)
            let files = (try? FileManager.default.contentsOfDirectory(at: TestHooks.folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasSuffix(".pause.json") { try? FileManager.default.removeItem(at: file) }
        }
        lock.withLock { recorded = []; most = 0; handler = new }
    }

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
        var broadcast: Bool?
        if var json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let flag = json.removeValue(forKey: "reply_broadcast") {
                broadcast = try? JSONDecoder().decode(Bool.self, from: JSONSerialization.data(withJSONObject: flag, options: .fragmentsAllowed))
            }
            fields = json as? [String: String] ?? [:]
        } else {
            var form = URLComponents()
            form.percentEncodedQuery = body.isEmpty ? url.percentEncodedQuery : String(decoding: body, as: UTF8.self)
            for item in form.queryItems ?? [] { fields[item.name] = item.value ?? "" }
        }
        let call = Call(
            method: url.path.replacingOccurrences(of: "/api/", with: ""), host: url.host ?? "", fields: fields,
            broadcast: broadcast, authorization: request.value(forHTTPHeaderField: "Authorization"), isPost: request.httpMethod == "POST")
        let answer = Self.lock.withLock { Self.recorded.append(call); return Self.handler(call) }
        let delay = Self.latency(call)
        guard delay > 0 else { return respond(answer) }
        Self.lock.withLock { Self.waiting += 1; Self.most = max(Self.most, Self.waiting) }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            Self.lock.withLock { Self.waiting -= 1 }
            self.respond(answer)
        }
    }
    private func respond(_ answer: Answer?) {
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

for command in ["history", "list", "art", "presence", "thumbnail", "search", "profile", "replies", "send", "reply", "upload", "download", "setup"] {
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
    case 4: return await slack(arguments[0], arguments[1], arguments[2], arguments[3], input: file)
    default: return await slack(arguments[0], arguments[1], arguments[2], arguments[3], arguments[4], input: file)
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
    ["send", "C1", "--broadcast"], ["reply", "C1", ts, "--broadcast", "--broadcast"],
    ["reply", "C1", ts, "--mentions=U1", "--other"], ["reply", "C1", ts, "--broadcast=true"],
    ["edit", "C1", ts, "--mentions=U1"], ["delete", "C1", "١٧١٢٣٤٥٦٧٨.٠٠٠١٠٠"], ["react", "C1", ts], ["react", "C1", ts, ""],
    ["react", "C1", ts, "a b"], ["react", "C1", ts, "::"], ["react", "C1", ts, "tada::skin-tone-9"], ["react", "C1", ts, "<b>"],
    ["login", "abc"], ["login", "1.2.3"], ["login", "1.2", "x"], ["logout", "x"],
    ["login", "--team=T1"], ["login", "--team=T1", "1.2"], ["login", "1.2", "T1"], ["login", "1.2", "--team"], ["login", "1.2", "--team="],
    ["login", "1.2", "--team=T"], ["login", "1.2", "--team=E1"], ["login", "1.2", "--team=t1"], ["login", "1.2", "--team=T1a"],
    ["login", "1.2", "--team= T1"], ["login", "1.2", "--team=T1\n"], ["login", "1.2", "--team=T1&scope=x"], ["login", "1.2", "--team=TÉ1"],
    ["login", "1.2", "--team=T١"], ["login", "1.2", "--team=T-1"], ["login", "1.2", "--team=T1,T2"], ["login", "1.2", "--Team=T1"],
    ["login", "1.2", "--team=T" + String(repeating: "1", count: 64)], ["login", "1.2", "--team=T1", "--team=T1"], ["login", "x", "--team=T1"],
    ["list", "--team=T1"], ["setup", "--team=T1"], ["setup", "x"], ["huddle"], ["huddle", "x"],
] {
    check(message { _ = try Command(arguments) } != nil, "accepted \(arguments)")
}
for team in ["T1", "TEXAMPLE1", "T0123456789", "T" + String(repeating: "Z", count: 63)] {
    guard case .login("1.2", team: team, newSlot: true)? = try? Command(["login", "1.2", "--team=" + team]) else { check(false, "refused \(team)"); continue }
}
if case .login(nil, team: nil, newSlot: false)? = try? Command(["login"]),
   case .login("1.2", team: nil, newSlot: false)? = try? Command(["login", "1.2"]),
   case .login("1.2", team: nil, newSlot: true)? = try? Command(["login", "1.2", "--new"]) {} else {
    check(false, "a plain login expects no workspace")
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
check(output.sent == nil, "success without receipt still succeeds")
let markdown = "## Changes\n\n1. **Deploy**\n2. ~~Wait~~\n\n```sh\necho ':wave: & ready'\n```\n\n```\n| A   | B   |\n| --- | --- |\n| Red |  42 |\n```"
Stub.answer { _ in ok() }
output = await slack("reply", "C1", ts, text: markdown)
check(output.error.isEmpty && Stub.calls.first?.fields == ["channel": "C1", "thread_ts": ts, "markdown_text": markdown],
      "a formatted reply uses only markdown_text and keeps literal code, tables and ampersands")
check(Stub.calls.first?.broadcast == nil, "an ordinary reply stays in the thread")
for room in ["C1", "D1", "G1"] {
    Stub.answer { _ in ok() }
    output = await slack("reply", room, ts, "--broadcast", text: markdown)
    check(output.error.isEmpty && Stub.methods == ["chat.postMessage"] && Stub.calls.first?.broadcast == true &&
          Stub.calls.first?.fields == ["channel": room, "thread_ts": ts, "markdown_text": markdown],
          "one broadcast reply, with the original thread and formatting")
}
Stub.answer { _ in ok() }
output = await slack("reply", "D1", ts, "--mentions=U1", "--broadcast", text: "<@U1> and <@U2>")
check(output.error.isEmpty && Stub.methods == ["chat.postMessage"] && Stub.calls.first?.broadcast == true &&
      Stub.calls.first?.fields["text"] == "<@U1> and &lt;@U2&gt;", "broadcast respects selected mentions")
Stub.answer { _ in ok() }
output = await slack("share", "C1", ts, "--files=" + String(repeating: "a", count: 32), "--broadcast", text: "caption")
check(output.error.contains("only be sent to the thread") && Stub.calls.isEmpty, "a file share cannot also broadcast")
for (source, expected) in [
    ("# Changelog\n**Status** <@U2>", "# Changelog\n*Status* &lt;@U2&gt;"),
    ("**Status** @here <!channel> `<@U1>`", "*Status* @here &lt;!channel&gt; `&lt;@U1&gt;`"),
    ("**Test** &lt;!here&gt;", "*Test* &amp;lt;!here&amp;gt;"),
    ("**Test** &#60;!here&#62;", "*Test* &amp;#60;!here&amp;#62;"),
    ("**Test** <\u{301}!here>", "*Test* &lt;\u{301}!here&gt;"),
    ("# Raw table\nA|B\n---|---\nx|y", "# Raw table\nA|B\n---|---\nx|y"),
    ("@me ~~gone~~ `**literal**` https://example.org/**path**", "@me ~gone~ `**literal**` https://example.org/**path**"),
] {
    Stub.answer { _ in ok() }
    output = await slack("send", "C1", text: source)
    check(output.error.isEmpty && Stub.calls.first?.fields == ["channel": "C1", "text": expected], "safe Chat syntax for \(source)")
}
Stub.answer { _ in ok() }
output = await slack("send", "C1", "--mentions=U1", text: "**Review** <@U1> `**keep**`")
check(output.error.isEmpty && Stub.calls.first?.fields == ["channel": "C1", "text": "*Review* <@U1> `**keep**`"],
      "selected people stay on the checked markup path")
for count in [12_000, 12_001] {
    let source = "# " + String(repeating: "🍐", count: count - 2)
    let body = slackPost(channel: "C1", thread: nil, text: source)
    check(count == 12_000 ? body.markdown_text == source && body.text == nil : body.text == source && body.markdown_text == nil,
          "Slack Markdown scalar limit \(count)")
}
check(ChatFormatting.display("*Ready* `*literal*` **also**\n* item\n2 * 3 * 4\n```\n*raw*\n```") ==
      "**Ready** `*literal*` **also**\n* item\n2 * 3 * 4\n```\n*raw*\n```", "display Slack bold without changing math, lists or code")
check(ChatFormatting.hasBarePipe("A | B") && !ChatFormatting.hasBarePipe("`c | d`")
      && !ChatFormatting.hasBarePipe("```\nA | B\n```") && ChatFormatting.hasBarePipe("`c`\nA | B"),
      "bare pipes outside code only")
check(ChatFormatting.mapProse("a `b` c\n```\nd\n``") { $0.uppercased() } == "A `b` C\n```\nd\n``",
      "unclosed fences stay literal")
check(ChatFormatting.chat("see https://example.org/**x** and **bold** `**code**`") ==
      "see https://example.org/**x** and *bold* `**code**`", "chat conversion keeps URLs and code")
Stub.answer { _ in ok(#"{"ok":true,"channel":"C1","ts":"1712345690.000200","message":{"user":"UME","text":"private"}}"#) }
output = await slack("send", "C1", text: "private")
check(output.sent?.ts == "1712345690.000200" && output.sent?.thread == output.sent?.ts && output.sent?.room == "C1",
      "a post receipt identifies the new thread")
check(output.sent?.user == "UME" && output.sent?.time.count == 5 && output.sent?.date == day(1_712_345_690), "same local time as history")
check(!String(describing: object(output)).contains("private") && Stub.methods == ["chat.postMessage"], "receipt contains no message text or extra read")
Stub.answer { _ in ok(#"{"ok":true,"channel":"C1","ts":"1712345690.000200","message":{"thread_ts":"\#(ts)"}}"#) }
output = await slack("reply", "C1", ts, text: "private")
check(output.sent?.thread == ts && output.sent?.ts != ts && output.error.isEmpty, "thread receipt")
for response in [#"{"ok":true,"channel":"C2","ts":"1712345690.000200"}"#,
                 #"{"ok":true,"channel":"C1","ts":"1712345690.000200","message":{"thread_ts":"1.000000"}}"#,
                 #"{"ok":true,"channel":"C1","ts":"bad"}"#, #"{"ok":true,"ts":false}"#] {
    Stub.answer { _ in ok(response) }
    output = await slack("reply", "C1", ts, text: "sent")
    check(output.error.isEmpty && output.sent == nil && Stub.calls.count == 1, "ignore unusable metadata without resending")
}

Stub.answer { call in
    guard call.method == "users.getPresence" else { return nil }
    switch call.fields["user"] {
    case "U1": return ok(#"{"ok":true,"presence":"active"}"#)
    case "W2": return ok(#"{"ok":true,"presence":"away"}"#)
    case "U3": return ok(#"{"ok":true,"presence":"other"}"#)
    default: return (429, "{}", ["Retry-After": "123"])
    }
}
for invalid in ["", "C1", "U1,,U2", "U1,U2,U3,U4,U5,U6", "U1&x="] {
    let refused = await slack("presence", invalid)
    check(!refused.error.isEmpty && Stub.calls.isEmpty, "invalid presence input")
}
let presentUsers = await slack("presence", "U1,U1,W2,U3,U4")
check(Stub.calls.count == 4 && Stub.calls.allSatisfy { !$0.isPost && $0.authorization == "Bearer xoxp-test" }, "deduplicated presence reads")
check(presentUsers.presence?.map { $0.id + $0.state }.sorted() == ["U1active", "W2away"], "only known presence")
check(presentUsers.error.contains("retry after 123s"), "partial presence retains the cooldown")
Stub.answer { _ in ok(#"{"ok":true,"profile":{"display_name":"Ann"}}"#) }
let savedPresence = await slack("profile", "U1", "--no-presence")
check(savedPresence.profile?.name == "Ann" && Stub.methods == ["users.profile.get"], "opening a profile during a cooldown")
Stub.answer { _ in ok(#"{"ok":true,"emoji":{"hello_local":"alias:wave"}}"#) }
let alias = await slack("art", input: Data(#"{"emoji":["hello_local"]}"#.utf8))
check(alias.art?.first?.glyph == "👋" && Stub.methods == ["emoji.list"], "resolves a workspace alias without the picker")
Cache.removeAll()

Stub.answer { _ in ok() }
output = await slack("reply", "C1", ts, "--mentions=U1", text: "<@U1> ok")
check(Stub.calls.first?.fields == ["channel": "C1", "text": "<@U1> ok", "thread_ts": ts], "reply with a mention")
Stub.answer { _ in ok() }
output = await slack("reply", "C1", ts, text: "<@U1> ok")
check(Stub.calls.first?.fields["text"] == "&lt;@U1&gt; ok", "a pasted mention in a reply stays text")
Stub.answer { _ in ok() }
output = await slack("edit", "C1", ts, text: "<@U1> <!here>")
check(Stub.calls.first?.fields == ["channel": "C1", "ts": ts, "text": "&lt;@U1&gt; &lt;!here&gt;"], "edit never mentions")

// MARK: Links in edits

for raw in ["<https://a.example>", "<https://a.example/?a=1&amp;b=2|site>", "<http://a.example|a.example>", "<mailto:a@b.example|a@b.example>",
            "<#C1>", "<#C1|>", "<#C1|alpha>", "<#G1|alpha>", "<https://a.example|@channel>"] {
    check(isLink(raw), "kept: \(raw)")
}
for raw in ["", "<>", "<@U1>", "<@U1|Ann>", "<!here>", "<!channel|x>", "<!everyone>", "<!subteam^S1|@eng>", "<!date^1^{date}|x>", "<#U1>",
            "<# C1>", "<|https://a.example>", "< https://a.example>", "<javascript:x|y>", "https://a.example", "<https://a.example><@U1>",
            "<https://a.example|<!here>>", "<https://a.example>\u{301}", "<\u{338}https://a.example>", "<https://a.example\n|x>", "x<#C1>"] {
    check(!isLink(raw), "never raw: \(raw)")
    let part = String(decoding: try JSONEncoder().encode([["text": "a", "raw": ""], ["text": "", "raw": raw]]), as: UTF8.self)
    Stub.answer { _ in ok() }
    output = await slack("edit", "C1", ts, "--parts", text: part)
    if !raw.isEmpty { check(output.error.contains("only keep links") && Stub.calls.isEmpty, "refused before sending: \(raw)") }
}
Stub.answer { _ in ok() }
output = await slack("edit", "C1", ts, "--parts", text:
    ##"[{"text":"<@U1> <!here> <#C2|x> & see ","raw":""},{"text":"","raw":"<https://a.example/?a=1&amp;b=2|site>"},{"text":"<","raw":""},{"text":"","raw":"<#C1|alpha>"},{"text":">","raw":""}]"##)
check(output.error.isEmpty && Stub.calls.first?.fields == ["channel": "C1", "ts": ts, "text":
    "&lt;@U1&gt; &lt;!here&gt; &lt;#C2|x&gt; &amp; see <https://a.example/?a=1&amp;b=2|site>&lt;<#C1|alpha>&gt;"], "only links are markup")
for bad in ["", "hello", "{}", "[]", #"[{"text":" ","raw":""}]"#, ##"[{"text":"x","raw":"<#C1>"}]"##,
            #"[{"text":"\#(String(repeating: "a", count: 4_001))","raw":""}]"#] {
    Stub.answer { _ in ok() }
    output = await slack("edit", "C1", ts, "--parts", text: bad)
    check(!output.error.isEmpty && Stub.calls.isEmpty, "bad parts: \(bad.prefix(20))")
}

func raw(_ json: String) -> RawMessage { try! JSONDecoder().decode(RawMessage.self, from: Data(json.utf8)) }
func edits(_ json: String, _ names: [String: String] = [:]) -> (shown: String, links: [Link], loss: String?) {
    let message = raw(json)
    let shown = body(of: message, names: names)
    let result = editing(message, shown: shown, names: names)
    for link in result.links {
        check(Array(shown.utf8.dropFirst(link.at).prefix(link.text.utf8.count)) == Array(link.text.utf8), "offset of \(link.raw)")
    }
    return (shown, result.links, result.loss)
}
var edited = edits(#"{"text":"é &lt;b&gt;\u0007 <@U1> <https://a.example/?a&amp;b|A &amp; B>, <#C1|alpha> <https://b.example>"}"#, ["U1": "Zoë <x>"])
check(edited.shown == "é <b> @Zoë <x> A & B (https://a.example/?a&b), #alpha https://b.example" && edited.loss == nil, "shown: \(edited)")
check(edited.links.map(\.raw) == ["<https://a.example/?a&amp;b|A &amp; B>", "<#C1|alpha>", "<https://b.example>"], "the original markup")
edited = edits(#"{"text":"<#C1|a> <#C2|a> <#C3|b>"}"#)
check(edited.links.map(\.raw) == ["<#C3|b>"] && edited.loss == "flattens", "channels that look alike are not guessed")
check(edits(#"{"text":"<!date^1^{date}|1 Jan>"}"#).loss == "flattens" && edits(#"{"text":"<@U1> <!here> <!subteam^S1|@eng>"}"#).loss == nil, "dates")
let rich = #"{"text":"a","blocks":[{"type":"rich_text","elements":[{"type":"%","elements":[{"type":"text","text":"a","style":{"bold":true}}]}]}]}"#
check(edits(rich.replacingOccurrences(of: "%", with: "rich_text_section")).loss == nil, "ordinary messages edit as before")
check(edits(rich.replacingOccurrences(of: "%", with: "rich_text_list")).loss == "flattens", "lists")
for blocked in [#"{"text":"a","blocks":[{"type":"section","text":{"type":"mrkdwn","text":"a"}}]}"#, #"{"text":"a","blocks":[{"type":"image"}]}"#,
                #"{"text":"a","blocks":[7,{"elements":"x"}]}"#, #"{"text":"","attachments":[{"fallback":"card"}]}"#, #"{"attachments":[{"text":"card"}]}"#] {
    check(edits(blocked).loss == "blocked", "blocked: \(blocked)")
}
check(edits(#"{"text":"see","attachments":[{"fallback":"preview"}]}"#).loss == nil, "Slack keeps previews")

// MARK: Blocks and forwarded messages

let fromMarkdown = raw(#"""
    {"text":"Try this 1. *Bold* and `peek`\n2. More\n```| A   |\n| --- |\n| 42  |```\n```let label = \":wave: &amp; test\"```",
     "blocks":[{"type":"header","text":{"type":"plain_text","text":"Try this"}},
     {"type":"rich_text","elements":[{"type":"rich_text_list","style":"ordered","elements":[
        {"type":"rich_text_section","elements":[{"type":"text","text":"Bold","style":{"bold":true}},{"type":"text","text":" and "},{"type":"text","text":"peek","style":{"code":true}}]},
        {"type":"rich_text_section","elements":[{"type":"text","text":"More"}]}]},
        {"type":"rich_text_section","elements":[{"type":"text","text":"\n"}]},
        {"type":"rich_text_preformatted","elements":[{"type":"text","text":"| A   |\n| --- |\n| 42  |"}]},
        {"type":"rich_text_section","elements":[]},
        {"type":"rich_text_preformatted","elements":[{"type":"text","text":"let label = \":wave: & test\""}]}]}]}
    """#)
let flattened = body(of: fromMarkdown, names: [:])
check(slackDisplay(fromMarkdown, text: flattened, names: [:]) ==
      "## Try this\n\n1. **Bold** and `peek`\n2. More\n\n```\n| A   |\n| --- |\n| 42  |\n```\n\n```\nlet label = \":wave: & test\"\n```",
      "Slack rich blocks recover paragraphs and literal code around an aligned table")
check(flattened.hasPrefix("Try this 1. *Bold*") && editing(fromMarkdown, shown: flattened, names: [:]).loss == "blocked",
      "a formatted header cannot change copy or edit safety")
check(slackDisplay(fromMarkdown, text: "Different *body*", names: [:]) == "Different **body**",
      "a distinct fallback is not overwritten with partial blocks")
check(slackCode("```\n*a*\n```", block: true) == "````\n```\n*a*\n```\n````" &&
      slackCode("`x`", block: false) == "`` `x` ``", "backticks inside code stay literal")

func shows(_ json: String, _ expected: String, _ names: [String: String] = [:], line: Int = #line) {
    let result = edits(json, names)
    check(result.shown == expected, "shown: \(result.shown)", line: line)
    check(result.loss == "blocked" && result.links.isEmpty, "display-only text cannot be edited: \(result.loss ?? "nil")", line: line)
}
let card = ##"""
    {"text":"%","blocks":[
    {"type":"header","text":{"type":"plain_text","text":"Build &amp; test <@U1>"}},{"type":"divider"},
    {"type":"section","text":{"type":"mrkdwn","text":"By <@U1> in <#C1|alpha>: <https://a.example|log>"},
     "fields":[{"type":"mrkdwn","text":"Env\nprod"},{"type":"mrkdwn","text":"Env\nprod"},{"type":"plain_text","text":"OK"},{"type":"plain_text","text":"OK"},
      {"type":"mrkdwn","text":"By <@U1> in <#C1|alpha>: <https://a.example|log>"}],
     "accessory":{"type":"button","text":{"type":"plain_text","text":"Open"}}},
    {"type":"context","elements":[{"type":"image","image_url":"https://a.example/i.png","alt_text":"bot"},{"type":"mrkdwn","text":"&lt;v2&gt;"}]},
    {"type":"actions","elements":[{"type":"button","text":{"type":"plain_text","text":"Approve"}}]},
    {"type":"image","alt_text":"graph","title":{"type":"plain_text","text":"Load"}},{"type":"image","alt_text":"graph"},
    {"type":"markdown","text":"**a** < b > c"},
    7,{"type":"section","text":7,"fields":{}},{"type":"new","elements":"x"}]}
    """##
let cardText = "Build & test <@U1>\nBy @Ann in #alpha: log (https://a.example)\nEnv\nprod\nOK\nOK\nbot <v2>\n[image: Load]\n[image: graph]\n**a** < b > c"
for text in ["", " ", "This content can't be displayed."] {
    shows(card.replacingOccurrences(of: "%", with: text), cardText, ["U1": "Ann"])
}
check(edits(card.replacingOccurrences(of: "%", with: "Build passed")).shown == "Build passed", "blocks do not repeat Slack's own text")
shows(##"""
    {"blocks":[{"type":"rich_text","elements":[
    {"type":"rich_text_section","elements":[{"type":"text","text":"a &amp; <b> "},{"type":"text","text":"x","style":{"code":true}},{"type":"user","user_id":"U1"},
     {"type":"text","text":" "},{"type":"user","user_id":"U2"},{"type":"text","text":" "},{"type":"usergroup","usergroup_id":"S1"},{"type":"channel","channel_id":"C1"},
     {"type":"broadcast","range":"here"},{"type":"emoji","name":"tada"},{"type":"link","url":"https://a.example","text":"site"},{"type":"link","url":"https://b.example"},
     {"type":"date","timestamp":1,"format":"{date}","fallback":" 1 Jan"},{"type":"odd"},{"type":"text","text":"\n"}]},
    {"type":"rich_text_list","style":"ordered","offset":2,"elements":[{"type":"rich_text_section","elements":[{"type":"text","text":"three"}]},{"type":"rich_text_section","elements":[{"type":"text","text":"four"}]}]},
    {"type":"rich_text_list","style":"bullet","indent":1,"elements":[{"type":"rich_text_section","elements":[{"type":"text","text":"in"}]}]},
    {"type":"rich_text_quote","elements":[{"type":"text","text":"q\nr"}]},{"type":"rich_text_preformatted","elements":[{"type":"text","text":"let a"}]}]}]}
    """##, "a &amp; <b> `x`@Zoë <x> @U2 @subteam^S1#C1@here:tada:site (https://a.example)https://b.example 1 Jan\n3. three\n4. four\n    • in\n> q\n> r\n```let a```",
    ["U1": "Zoë <x>"])
shows(#"{"blocks":[{"type":"rich_text","elements":[{"type":"rich_text_list","style":"ordered","offset":9223372036854775807,"indent":-5,"elements":[{"type":"x"}]}]}]}"#,
      "1000001. ")
check(edits(#"{"text":"This content can't be displayed.","blocks":[{"type":"rich_text","elements":[{"type":"rich_text_section","elements":[{"type":"text","text":"This content can't be displayed."}]}]}]}"#).loss == nil,
      "someone may type the notice")
shows(#"{"text":"","blocks":[{"type":"actions"}]}"#, "")

let share = #"{"is_share":true,"is_msg_unfurl":true,"author_name":"Jane &amp; Co","text":"quoted <@U1> <https://a.example>","fallback":"[1 Jan] Jane: quoted","from_url":"https://x.slack.com/p1","message_blocks":[{"message":{"blocks":[{"type":"rich_text","elements":[{"type":"rich_text_section","elements":[{"type":"text","text":"quoted"}]}]}]}}]}"#
let forwarded = "Forwarded from Jane & Co:\nquoted @Ann https://a.example"
shows(#"{"text":"look <https://b.example>","attachments":[\#(share),\#(share)]}"#, "look https://b.example\n" + forwarded, ["U1": "Ann"])
shows(#"{"text":"","attachments":[\#(share)]}"#, forwarded, ["U1": "Ann"])
shows(#"{"text":"look","attachments":[\#(share.replacingOccurrences(of: #""text":"quoted <@U1> <https://a.example>","#, with: ""))]}"#,
      "look\nForwarded from Jane & Co:\nquoted")
shows(#"{"text":"look","attachments":[{"is_share":true,"text":7,"fallback":"[1 Jan] Jane: photo"}]}"#, "look\n[1 Jan] Jane: photo")
shows(#"{"text":"look","attachments":[{"is_share":true,"text":"words"}]}"#, "look\nForwarded message:\nwords")
for preview in [#"{"text":"page","from_url":"https://a.example"}"#, #"{"is_msg_unfurl":true,"author_name":"Jane","text":"linked"}"#] {
    let result = edits(#"{"text":"see <https://a.example>","attachments":[\#(preview)]}"#)
    check(result.shown == "see https://a.example" && result.loss == nil && result.links.count == 1, "previews are left out: \(result)")
    shows(#"{"blocks":[{"type":"markdown","text":"post"}],"attachments":[\#(preview),{"text":"detail"},{"fallback":"post"}]}"#, "post\ndetail")
}
shows(#"{"attachments":[{"fallback":"no preview","blocks":[{"type":"section","text":{"type":"mrkdwn","text":"inside"}}]}]}"#, "inside")
shows(#"{"text":"see","files":[{"id":"F1","name":"plan","is_external":true}]}"#, "see\n[file: plan]")
shows(#"{"files":[{"id":"F1","mode":"tombstone"}]}"#, "[File deleted]")
shows(#"{"text":"see","files":[{"id":"F1","mode":"hidden_by_limit","name":"old.txt"},{"id":"F2","mode":"tombstone"}]}"#, "see\n[File unavailable]\n[File deleted]")
let long = edits(#"{"text":"\#(String(repeating: "a", count: Limit.textCharacters))","attachments":[\#(share)]}"#)
check(long.shown.count == Limit.textCharacters + 1 && long.shown.hasSuffix("…") && long.loss == "blocked", "the limit covers quotes too")

// Groups: Slack's label if there is one, otherwise the ID as it is. Neither says who is in the group.
check(plainText("<!subteam^S1|@eng> <!subteam^S1|eng> <!subteam^S1> <!here|here>", names: ["S1": "wrong"]) == "@eng @eng @subteam^S1 here", "group labels")
check(edits(#"{"text":"<!subteam^S1|eng>"}"#).loss == nil && !mentions("UME", in: "<!subteam^S1|@UME> <!subteam^UME>"), "a group is not me")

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
    let code: ErrorCode? = expected.contains("needs scope") ? .permissionMissing : expected.contains("slack login") ? .signedOut : nil
    check(output.errorCode == code, "code for \(output.error)")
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
    check(mine.links?.map(\.raw) == ["<https://a.example|site>", "<#C1|alpha>"] && mine.editing == nil, "own links can be kept")
    check(other.links == nil && other.editing == nil, "nothing extra for other people's messages")
}
Stub.answer(workspace)
output = await slack("history", "C1")
check(Stub.methods == ["conversations.history"], "a second visit needs one request: \(Stub.methods)")

// Names in blocks and forwarded messages come from the cache alone, and quoting me does not mention me.
Stub.answer { call in
    guard call.method == "conversations.history" else { return workspace(call) }
    return ok("""
        {"ok":true,"messages":[
        {"user":"UME","text":"fyi","ts":"\(ts)","reply_count":3,"edited":{"user":"UME","ts":"\(ts)"},
         "attachments":[{"is_share":true,"author_name":"Jane","text":"<@UME> <@UNEW> <!channel>"}]},
        {"user":"U3","text":"<!subteam^S1|@eng>","ts":"\(ts)","edited":{}},{"user":"U3","text":"b","ts":"\(ts)","edited":false},
        {"user":"U3","text":"c","ts":"\(ts)","edited":null},{"user":"U3","text":"d","ts":"\(ts)"}]}
        """)
}
output = await slack("history", "C1")
check(output.error.isEmpty && Stub.methods == ["conversations.history"], "no extra requests: \(Stub.methods) \(output.error)")
check(output.messages.last?.text == "fyi\nForwarded from Jane:\n@Name UME @UNEW @channel", "quoted names: \(output.messages.last?.text ?? "")")
check(output.messages.last?.editing == "blocked" && output.messages.last?.replies == 3, "own forwarded message")
check(output.messages.count == 5 && output.messages.allSatisfy { !$0.mentioned }, "neither a quote nor a group mentions me")
let editedFlags = (object(output)["messages"] as? [[String: Any]])?.map { $0["edited"] as? Bool }
check(editedFlags == [nil, nil, nil, nil, true], "edited only when Slack says so: \(editedFlags ?? [])")
check((object(output)["messages"] as? [[String: Any]])?.first?.keys.contains("edited") == false, "otherwise left out")

Stub.answer { call in
    guard call.method == "conversations.history" else { return workspace(call) }
    return ok(#"""
        {"ok":true,"messages":[
        {"blocks":[{"type":"section","text":{"type":"mrkdwn","text":"Please check <@UME>."}}]},
        {"text":"Build","blocks":[{"type":"section","fields":[{"type":"mrkdwn","text":"<!channel>"}]}]},
        {"blocks":[{"type":"rich_text","elements":[{"type":"rich_text_list","elements":[{"type":"rich_text_section","elements":[{"type":"user","user_id":"UME"}]}]}]}]},
        {"blocks":[{"type":"rich_text","elements":[{"type":"rich_text_section","elements":[{"type":"broadcast","range":"here"}]}]}]},
        {"blocks":[{"type":"rich_text","elements":[{"type":"rich_text_preformatted","elements":[{"type":"user","user_id":"UME"}]}]}]},
        {"blocks":[{"type":"rich_text","elements":[{"type":"rich_text_section","elements":[{"type":"user","user_id":"UME2"},{"type":"usergroup","usergroup_id":"S1","name":"UME"},{"type":"text","text":"@UME"}]}]}]},
        {"blocks":[{"type":"context","elements":[{"type":"plain_text","text":"<@UME>"},{"type":"mrkdwn","text":"`<@UME>`"}]}]},
        {"text":"```<!channel>```","attachments":[{"is_share":true,"blocks":[{"type":"section","text":{"type":"mrkdwn","text":"<@UME>"}}]}]}]}
        """#)
}
output = await slack("history", "C1")
check(output.messages.map(\.mentioned) == [false, false, false, false, true, true, true, true], "mentions in message blocks")
check(output.messages.map(\.personal) == [nil, nil, nil, nil, nil, true, nil, true], "a broadcast in a block is not personal")
check((object(output)["messages"] as? [[String: Any]])?.last?["personal"] as? Bool == true, "the app is told")
check(Stub.methods == ["conversations.history"], "block mentions require no lookups")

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

// When a direct message was last active, only if Slack happens to say so.
for (text, expected) in [
    ("1712345678.000100", 1_712_345_678_000_100), ("1712345678.999999", 1_712_345_678_999_999), ("0.000001", 1),
    ("9007199254.740993", 9_007_199_254_740_993), ("18446744073709.551615", UInt64.max), ("18446744073709.551616", nil),
    ("9999999999999999.999999", nil), ("0.000000", nil), ("", nil), ("1712345678", nil), ("1712345678.0001", nil),
    ("1712345678.0001000", nil), ("-1.000000", nil), ("+1.000000", nil), ("1e9.000000", nil), ("1.000000 ", nil), ("١.000000", nil),
] as [(String, UInt64?)] {
    check(microseconds(text) == expected, "microseconds of \(text): \(String(describing: microseconds(text)))")
}
do {
    let shapes: [(String, UInt64?)] = [
        (#""latest":{"ts":"\#(ts)","text":"private words","user":"U2"}"#, 1_712_345_678_000_100), (#""latest":null"#, nil),
        (#""latest":"\#(ts)""#, nil), (#""latest":[{"ts":"\#(ts)"}]"#, nil), (#""latest":{}"#, nil), (#""latest":false"#, nil),
        (#""latest":{"ts":null}"#, nil), (#""latest":{"ts":1712345678.0001}"#, nil), (#""latest":{"ts":"soon"}"#, nil),
        (#""latest":{"ts":"9999999999999999.000000"}"#, nil),
        (#""created":1712345678,"updated":1712345678000,"last_read":"\#(ts)""#, nil),
    ]
    let direct = shapes.enumerated().map { #"{"id":"D\#($0)","user":"U2","is_im":true,\#($1.0)}"# }
    let others = [#"{"id":"C1","name":"alpha","latest":{"ts":"\#(ts)"}}"#, #"{"id":"G3","name":"mpdm-ann--bob-1","is_mpim":true,"latest":{"ts":"\#(ts)"}}"#]
    Stub.answer { call in
        call.method == "users.conversations" ? ok(#"{"ok":true,"channels":[\#((direct + others).joined(separator: ","))]}"#) : workspace(call)
    }
    output = await slack("list", "--resume")
    check(output.error.isEmpty && output.rooms.count == shapes.count + 2 && Stub.methods == ["users.conversations"], "no shape costs the list: \(output.error) \(Stub.methods)")
    for (index, shape) in shapes.enumerated() {
        check(output.rooms.first { $0.id == "D\(index)" }?.recent == shape.1, "recent from \(shape.0)")
    }
    check(output.rooms.filter { !$0.id.hasPrefix("D") }.allSatisfy { $0.recent == nil }, "only one-to-one conversations")
    let json = String(decoding: (try? JSONEncoder().encode(output)) ?? Data(), as: UTF8.self)
    check(json.contains(#""recent":1712345678000100"#) && json.components(separatedBy: #""recent""#).count == 2, "a whole number, or left out")
    check(!json.contains("private words"), "the latest message itself is dropped")
}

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
// Resuming keeps names for a week, and still finds every missing one.
check(!isRefused("list", "--resume") && isRefused("list", ""), "resume option")
do {
    let people = (100..<140).map { "U\($0)" }
    let direct = people.map { #"{"id":"D\#($0)","user":"\#($0)","is_im":true}"# }.joined(separator: ",")
    func names(_ days: Double, _ mode: ListMode, missing: Int = 0) async -> Output {
        let old = Cache.Name(text: "Old", fetched: Date(timeIntervalSinceNow: -days * Cache.day))
        let saved = Cache.People(
            identity: Identity(team_id: "T1", user_id: "UME"),
            names: Dictionary(uniqueKeysWithValues: people.dropFirst(missing).map { ($0, old) }))
        let key = "resume-\(UUID().uuidString)"
        try? JSONEncoder().encode(saved).write(to: TestHooks.cache.appendingPathComponent("\(key).people.json"))
        Stub.answer { $0.method == "users.conversations" ? ok(#"{"ok":true,"channels":[\#(direct)]}"#) : workspace($0) }
        return await list(mode, client: Client(token: "xoxp-resume"), cache: Cache(key: key))
    }
    output = await names(3, .resume)
    check(Stub.methods == ["users.conversations"] && output.rooms.allSatisfy { $0.name == "Old" }, "resume cost: \(Stub.methods)")
    output = await names(3, .resume, missing: 30)
    check(Stub.calls.count == 31 && output.rooms.filter { $0.name.hasPrefix("Name ") }.count == 30, "missing names: \(Stub.calls.count)")
    for (days, mode) in [(3, .full), (8, .resume)] as [(Double, ListMode)] {
        output = await names(days, mode)
        check(output.rooms.allSatisfy { $0.name.hasPrefix("Name ") }, "names are looked up again after \(days) days: \(mode)")
    }
}
setenv("SLACK_TOKEN", "xoxp-test", 1)

do {
    let key = "noop-\(UUID().uuidString)"
    let file = TestHooks.folder.appendingPathComponent("\(key).people.json")
    try? FileManager.default.createDirectory(at: TestHooks.folder, withIntermediateDirectories: true)
    try! JSONEncoder().encode(Cache.People()).write(to: file)
    let before = try! FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as! Date
    try await Task.sleep(for: .milliseconds(50))
    let cache = Cache(key: key)
    cache.save()
    let after = try! FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as! Date
    check(before == after, "an unchanged cache does not rewrite its file")
    try? FileManager.default.removeItem(at: file)
}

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
check(output.account == nil && output.readRoom == nil, "unbound history stays compatible")

// A queued change must use the same sign-in that supplied the room list.
Stub.answer { _ in ok() }
output = await slack("--account=" + expectedKey, "send", "C1", "--mentions=", text: "verified")
check(output.error.isEmpty && Stub.methods == ["chat.postMessage"], "matching cached identity sends once")
Stub.answer { _ in ok() }
let otherKey = String(repeating: "0", count: 32)
output = await slack("--account=" + otherKey, "reply", "C1", ts, text: "wrong account")
check(output.accountChanged == true && !output.error.isEmpty && Stub.calls.isEmpty, "a switched session cannot reply")
output = await slack("--account=" + otherKey, "history", "C1")
check(output.accountChanged == true && output.readRoom == nil && output.account == nil && Stub.calls.isEmpty, "a switched session cannot supply history")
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
    check(output.account == expectedKey && output.readRoom == (arguments[0] == "history" ? "C1" : nil), "the bound read identifies the account and conversation")
    Stub.answer(workspace)
    output = await run(["--account=" + expectedKey] + arguments)
    check(output.error.isEmpty && !Stub.methods.contains("auth.test"), "the confirmed identity is saved by \(arguments[0])")
}
Stub.answer { call in
    if call.method == "conversations.replies" { return ok(#"{"ok":true,"messages":[{"ts":"\#(ts)","text":"root"}]}"#) }
    return workspace(call)
}
output = await slack("--account=" + expectedKey, "replies", "C123", ts)
check(output.error.isEmpty && output.account == expectedKey && output.readRoom == "C123" && output.messages.first?.ts == ts, "bound replies identify their account and conversation")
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

// Names are looked up side by side, up to a limit, and once each. A rate limit stops the rest.
do {
    let count = 30
    let crowd: (Stub.Call) -> Stub.Answer? = { call in
        guard call.method == "conversations.history" else { return workspace(call) }
        return ok(#"{"ok":true,"messages":["# + (0..<count).map { #"{"user":"UX\#($0)","text":"m","ts":"\#(ts)"}"# }.joined(separator: ",") + "]}")
    }
    Stub.latency = { $0.method == "users.info" ? 0.1 : 0 }
    setenv("SLACK_TOKEN", "xoxp-crowd-limited", 1)
    Stub.answer { $0.method == "users.info" ? (429, "{}", ["Retry-After": "9"]) : crowd($0) }
    output = await slack("history", "C1")
    check(output.messages.count == count && output.messages.allSatisfy { $0.author.hasPrefix("UX") } && output.error.isEmpty, "messages without names: \(output.error)")
    check(output.limits == [MethodLimit(method: "users.info", retryAfter: 9)], "the limited method is named: \(output.limits ?? [])")
    check(Stub.methods.filter { $0 == "users.info" }.count == Limit.concurrentLookups, "nothing starts after a rate limit: \(Stub.methods.count)")
    setenv("SLACK_TOKEN", "xoxp-crowd", 1)
    Stub.answer(crowd)
    output = await slack("history", "C1")
    let asked = Stub.calls.filter { $0.method == "users.info" }.compactMap { $0.fields["user"] }
    check(asked.count == count && Set(asked).count == count && Stub.peak == Limit.concurrentLookups, "bounded, once each: \(asked.count), \(Stub.peak)")
    check(output.error.isEmpty && output.messages.map(\.author) == (0..<count).reversed().map { "Name UX\($0)" }, "every author is named")
    Stub.latency = { _ in 0 }
    setenv("SLACK_TOKEN", "xoxp-test", 1)
}

// A limit holds for its own method, in every later command of the same sign-in, and for nothing else.
do {
    let calls = { (method: String) in Stub.calls.filter { $0.method == method }.count }
    let busy: (Stub.Call) -> Stub.Answer? = { call in
        switch call.method {
        case "conversations.history", "conversations.replies": return ok(#"{"ok":true,"messages":[{"user":"UX1","text":"m","ts":"\#(ts)"}]}"#)
        case "users.info": return (429, "{}", ["Retry-After": "40"])
        default: return workspace(call)
        }
    }
    setenv("SLACK_TOKEN", "xoxp-paused", 1)
    Stub.answer(busy)
    output = await slack("history", "C1")
    check(calls("users.info") == 1 && output.error.isEmpty && output.messages.map(\.author) == ["UX1"], "limited once")
    for arguments in [["history", "C1"], ["history", "C1", "--before=9999999999.000000"], ["history", "C1", "--around=\(ts)"], ["replies", "C1", ts]] {
        Stub.answer(keepingPauses: true, busy)
        output = await run(arguments)
        check(calls("users.info") == 0 && calls("conversations.history") + calls("conversations.replies") > 0, "\(arguments): only names wait: \(Stub.methods)")
        check(output.error.isEmpty && output.messages.count == 1 && output.limits?.map(\.method) == ["users.info"], "\(arguments): \(output)")
        check((1...40).contains(output.limits?.first?.retryAfter ?? 0), "the rest of the wait")
    }
    // Another sign-in has its own quota.
    setenv("SLACK_TOKEN", "xoxp-unpaused", 1)
    Stub.answer(keepingPauses: true, busy)
    _ = await slack("history", "C1")
    check(calls("users.info") == 1, "accounts are independent")

    // A real limit on messages is an error, also in the next command, which does not ask.
    setenv("SLACK_TOKEN", "xoxp-paused", 1)
    Stub.answer { $0.method == "conversations.history" ? (429, "{}", ["Retry-After": "40"]) : busy($0) }
    output = await slack("history", "C1")
    check(output.error == "rate limited by Slack (conversations.history); retry after 40s" && output.limits?.map(\.method) == ["conversations.history"], "history: \(output.error)")
    Stub.answer(keepingPauses: true, busy)
    output = await slack("history", "C2")
    check(output.error.hasPrefix("rate limited by Slack (conversations.history)") && calls("conversations.history") == 0, "no request during a limit: \(output.error)")
    output = await slack("replies", "C1", ts)
    check(output.error.isEmpty && output.messages.count == 1, "threads go on: \(output.error)")

    // An old pause, one from a clock that was set back, and an unreadable one hold nothing up.
    let key = Access(token: "xoxp-paused").cacheKey
    let file = TestHooks.folder.appendingPathComponent("\(key).conversations.history.pause.json")
    let now = Date().timeIntervalSinceReferenceDate
    for text in ["{\"from\":\(now - 60),\"until\":\(now - 1)}", "{\"from\":\(now + 3_600),\"until\":\(now + 3_700)}",
                 "{\"from\":\(now),\"until\":1e100}", "junk"] {
        try! Data(text.utf8).write(to: file)
        Stub.answer(keepingPauses: true, busy)
        output = await slack("history", "C1")
        check(output.error.isEmpty && calls("conversations.history") == 1, "\(text): \(output.error)")
    }
    Stub.answer { $0.method == "conversations.history" ? (429, "{}", ["Retry-After": "-1"]) : busy($0) }
    output = await slack("history", "C1")
    check(output.error.contains("retry later") && output.limits == [MethodLimit(method: "conversations.history", retryAfter: nil)], "a negative delay cannot reach the app")
    // A shorter wait never replaces a longer one, and Slack need not say how long.
    let cooldowns = Cooldowns(key: "pauses")
    cooldowns.start("m.one", seconds: 50)
    cooldowns.start("m.one", seconds: 5)
    cooldowns.start("m.two", seconds: nil)
    cooldowns.start("chat.postMessage", seconds: 50)
    check((49...50).contains(cooldowns.remaining("m.one") ?? 0) && cooldowns.remaining("m.two") == nil, "longest wait")
    check(cooldowns.remaining("chat.postMessage") == nil && Cooldowns(key: "other").remaining("m.one") == nil, "messages are always tried")
    // A refused message says nothing about the next one.
    Stub.answer { _ in (429, "{}", ["Retry-After": "40"]) }
    _ = await slack("send", "C1", text: "x")
    Stub.answer(keepingPauses: true) { _ in ok() }
    output = await slack("send", "C2", text: "x")
    check(output.error.isEmpty && Stub.methods == ["chat.postMessage"], "a send is never refused here")
    setenv("SLACK_TOKEN", "xoxp-test", 1)
}

// A list that is too long for the app is not a failure, but older callers must still see that it is incomplete.
do {
    setenv("SLACK_TOKEN", "xoxp-long", 1)
    let long: (Stub.Call) -> Stub.Answer? = { call in
        guard call.method == "users.conversations" else { return workspace(call) }
        let page = Int(call.fields["cursor"] ?? "") ?? 0
        let rooms = (0..<200).map { #"{"id":"C\#(page * 200 + $0)","name":"room"}"# }.joined(separator: ",")
        return ok(#"{"ok":true,"channels":[\#(rooms)],"response_metadata":{"next_cursor":"\#(page + 1)"}}"#)
    }
    for arguments in [["list"], ["list", "--refresh"], ["list", "--resume"]] {
        Stub.answer(long)
        output = await run(arguments)
        check(output.roomsTruncated == true && output.rooms.count == Limit.rooms && output.error == "room list truncated at 1000", "\(arguments): \(output.error)")
        check(output.account != nil && output.limits == nil && Stub.calls.filter { $0.method == "users.conversations" }.count == 5, "five full pages")
    }
    // A list that Slack cut off in the middle is a failure.
    Stub.answer { $0.method == "users.conversations" && $0.fields["cursor"] == "3" ? (429, "{}", ["Retry-After": "20"]) : long($0) }
    output = await slack("list", "--refresh")
    check(output.roomsTruncated == nil && output.rooms.count == 600 && output.error.hasPrefix("rate limited by Slack (users.conversations)"), "interrupted: \(output.error)")
    check(object(output)["roomsTruncated"] == nil, "left out unless true")
    for other in ["C1", "invalid"] {
        Stub.answer { call in
            call.method == "users.conversations" ? ok(#"{"ok":true,"channels":[{"id":"C1","name":"first"},{"id":"\#(other)","name":"other"}]}"#) : workspace(call)
        }
        output = await slack("list")
        check(output.rooms.map(\.id) == ["C1"] && !output.error.isEmpty, "a repeated or malformed room makes the list incomplete")
    }
    // Without names the rooms are still complete. A plain list is also read by people and agents, who need them.
    setenv("SLACK_TOKEN", "xoxp-nameless", 1)
    for (arguments, silent) in [(["list", "--refresh"], true), (["list", "--resume"], true), (["list"], false)] {
        Stub.answer { $0.method == "users.info" ? (429, "{}", ["Retry-After": "20"]) : workspace($0) }
        output = await run(arguments)
        check(output.error.isEmpty == silent && output.rooms.count == 5 && output.limits?.map(\.method) == ["users.info"], "\(arguments): \(output.error)")
    }
    setenv("SLACK_TOKEN", "xoxp-test", 1)
}

// An ended sign-in is reported over any earlier problem in the same read. Other problems keep their order.
do {
    let posts = #""messages":[{"user":"UX1","text":"m","ts":"\#(ts)"}]"#
    let limited: Stub.Answer = (429, "{}", ["Retry-After": "20"])
    /// The second page of history is limited, a thread never ends, and `info` and `me` answer for names and identity.
    func cutShort(info: Stub.Answer?, me: Stub.Answer? = nil) -> (Stub.Call) -> Stub.Answer? {
        { call in
            switch call.method {
            case "conversations.history" where call.fields["cursor"] == "2": return limited
            case "conversations.history", "conversations.replies":
                return ok(#"{"ok":true,\#(posts),"response_metadata":{"next_cursor":"2"}}"#)
            case "users.info": return info
            case "auth.test": return me ?? workspace(call)
            default: return workspace(call)
            }
        }
    }
    setenv("SLACK_TOKEN", "xoxp-ended-history", 1)
    Stub.answer(cutShort(info: refused("token_revoked")))
    output = await slack("--account=" + expectedKey, "history", "C1")
    check(output.errorCode == .signedOut && output.error.contains("(users.info): token_revoked"), "over a limited page: \(output.error)")
    check(output.limits == [MethodLimit(method: "conversations.history", retryAfter: 20)], "the limit is still noted: \(output.limits ?? [])")
    check(output.account == expectedKey && output.readRoom == "C1" && output.messages.count == 1, "the rest of the answer is unchanged")
    check(Stub.methods == ["auth.test", "conversations.history", "conversations.history", "users.info"], "no more requests: \(Stub.methods)")

    Stub.answer(cutShort(info: refused("account_inactive")))
    output = await slack("replies", "C1", ts)
    check(output.errorCode == .signedOut && output.error.contains("account_inactive"), "over a long thread: \(output.error)")

    // With a valid sign-in, the first problem and what was read both stay.
    for info in [refused("missing_scope"), limited, (500, "", [:])] as [Stub.Answer] {
        Stub.answer(cutShort(info: info))
        output = await slack("history", "C1")
        check(output.error.hasPrefix("rate limited by Slack (conversations.history)") && output.errorCode == nil, "history first: \(output.error)")
        check(output.messages.count == 1 && output.limits?.contains { $0.method == "conversations.history" } == true, "a partial history")
        Stub.answer(cutShort(info: info))
        output = await slack("replies", "C1", ts)
        check(output.hasMore == true && !output.error.isEmpty && output.errorCode == nil && output.messages.count == 1, "a partial thread: \(output.error)")
    }

    setenv("SLACK_TOKEN", "xoxp-ended-identity", 1)
    Stub.answer(cutShort(info: limited, me: refused("invalid_auth")))
    output = await slack("history", "C1")
    check(output.errorCode == .signedOut && output.error.contains("(auth.test): invalid_auth"), "from the identity: \(output.error)")
    check(output.limits?.map(\.method) == ["conversations.history", "users.info"], "both limits: \(output.limits ?? [])")

    // Lookups that were already running still count, whichever answers first.
    setenv("SLACK_TOKEN", "xoxp-ended-crowd", 1)
    let crowd = (10..<40).map { #"{"user":"UX\#($0)","text":"m","ts":"\#(ts)"}"# }.joined(separator: ",")
    for first in ["UX10", "UX11"] {
        Stub.latency = { $0.method != "users.info" ? 0 : $0.fields["user"] == first ? 0.1 : 0.3 }
        Stub.answer { call in
            switch (call.method, call.fields["user"]) {
            case ("conversations.history", _): return ok(#"{"ok":true,"messages":[\#(crowd)]}"#)
            case ("users.info", "UX10"): return refused("ratelimited")
            case ("users.info", "UX11"): return refused("token_revoked")
            case ("users.info", _): return refused("user_not_found")
            default: return workspace(call)
            }
        }
        output = await slack("history", "C1")
        check(output.errorCode == .signedOut && output.messages.count == 30, "\(first) first: \(output.error)")
        check(output.limits == [MethodLimit(method: "users.info", retryAfter: nil)], "the limit is still noted: \(output.limits ?? [])")
        check(Stub.calls.filter { $0.method == "users.info" }.count == Limit.concurrentLookups, "nothing starts after \(first)")
        // The people who were not found are saved as nameless, so start over.
        setenv("SLACK_TOKEN", "xoxp-ended-crowd-2", 1)
    }
    Stub.latency = { _ in 0 }

    // Lists: too long, cut off by a limit, or complete.
    func rooms(stopAt last: String?, info: Stub.Answer?, me: Stub.Answer? = nil) -> (Stub.Call) -> Stub.Answer? {
        { call in
            switch call.method {
            case "users.info": return info
            case "auth.test": return me ?? workspace(call)
            case "users.conversations":
                let cursor = call.fields["cursor"] ?? ""
                if !cursor.isEmpty, cursor == last { return limited }
                let page = Int(cursor) ?? 0
                let direct = page == 0 ? [#"{"id":"D1","user":"UX1","is_im":true}"#] : []
                let channels = (direct.count..<200).map { #"{"id":"C\#(page * 200 + $0)","name":"room"}"# }
                return ok(#"{"ok":true,"channels":[\#((direct + channels).joined(separator: ","))],"response_metadata":{"next_cursor":"\#(page + 1)"}}"#)
            default: return workspace(call)
            }
        }
    }
    setenv("SLACK_TOKEN", "xoxp-ended-list", 1)
    for arguments in [["list"], ["list", "--refresh"], ["list", "--resume"]] {
        Stub.answer(rooms(stopAt: nil, info: refused("token_revoked")))
        output = await run(arguments)
        check(output.errorCode == .signedOut && output.roomsTruncated == nil, "\(arguments), too long: \(output.error)")
        Stub.answer(rooms(stopAt: "1", info: refused("token_revoked")))
        output = await run(arguments)
        check(output.errorCode == .signedOut && output.limits == [MethodLimit(method: "users.conversations", retryAfter: 20)], "\(arguments), cut off: \(output.error)")
        Stub.answer(rooms(stopAt: nil, info: limited))
        output = await run(arguments)
        check(output.roomsTruncated == true && output.error == "room list truncated at 1000" && output.errorCode == nil, "\(arguments), still signed in: \(output.error)")
        check(output.rooms.count == Limit.rooms && output.limits?.map(\.method) == ["users.info"], "\(arguments), rooms and the limit stay")
    }
    setenv("SLACK_TOKEN", "xoxp-ended-list-identity", 1)
    Stub.answer(rooms(stopAt: nil, info: limited, me: refused("invalid_auth")))
    output = await slack("list")
    check(output.errorCode == .signedOut && output.roomsTruncated == nil && output.account == nil, "a long list, from the identity: \(output.error)")
    Stub.answer { $0.method == "auth.test" ? refused("invalid_auth") : workspace($0) }
    output = await slack("list")
    check(output.errorCode == .signedOut && output.rooms.count == 5, "even when every room arrived: \(output.error)")
    setenv("SLACK_TOKEN", "xoxp-test", 1)
}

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
    guard call.method == "conversations.history" else { return workspace(call) }
    return ok(#"{"ok":true,"messages":[{"user":"UME","text":"shared reply","ts":"1712345680.000200","subtype":"thread_broadcast","thread_ts":"\#(ts)"},{"user":"UME","text":"root","ts":"\#(ts)","reply_count":1}]}"#)
}
output = await slack("history", "C1")
check(output.messages.map(\.broadcast) == [nil, true] && output.messages.last?.notice == nil &&
      output.messages.last?.thread == ts, "a broadcast links to the parent and remains a real message")
Stub.answer { call in
    guard call.method == "conversations.replies" else { return workspace(call) }
    let start = call.fields["cursor"] == "" ? 0 : 150
    let replies = (start..<(start + 150)).map { #"{"user":"UME","text":"r\#($0)","ts":"\#(1_712_345_700 + $0).000000","thread_ts":"\#(ts)"}"# }
    return ok(#"{"ok":true,"messages":[{"user":"UME","text":"root","ts":"\#(ts)"},\#(replies.joined(separator: ","))],"response_metadata":{"next_cursor":"\#(start == 0 ? "n" : "")"}}"#)
}
output = await slack("replies", "C1", ts)
check(output.messages.count == Limit.replies && output.messages.first?.text == "root" && output.messages.last?.text == "r299"
    && output.messages[1].text == "r101", "long thread")
Stub.answer { call in
    guard call.method == "conversations.replies" else { return workspace(call) }
    return ok(#"{"ok":true,"messages":[{"text":"root","ts":"\#(ts)"}],"has_more":true}"#)
}
output = await slack("replies", "C1", ts)
check(output.error.contains("newest replies") && output.messages.map(\.text) == ["root"], "a missing cursor leaves the thread incomplete")

// A limited read can resume on a later pass without re-reading the first five pages.
do {
    func replyTime(_ index: Int) -> String { "\(1_712_345_700 + index).000000" }
    let page: (Stub.Call) -> Stub.Answer? = { call in
        guard call.method == "conversations.replies" else { return workspace(call) }
        let start = Int(call.fields["cursor"] ?? "") ?? (call.fields["oldest"] == nil ? 0 : 999)
        let end = min(start + 200, 1_009)
        let rows = (start..<end).map { #"{"user":"UME","text":"r\#($0)","ts":"\#(replyTime($0))","thread_ts":"\#(ts)"}"# }
        let cursor = end == 1_009 ? "" : String(end)
        return ok(#"{"ok":true,"messages":[{"text":"root","ts":"\#(ts)"},\#(rows.joined(separator: ","))],"response_metadata":{"next_cursor":"\#(cursor)"}}"#)
    }
    Stub.answer(page)
    output = await slack("replies", "C1", ts)
    check(output.hasMore == true && output.messages.last?.text == "r999" && output.messages.count == Limit.replies,
          "the next read can resume at the newest available reply")
    check(Stub.calls.filter { $0.method == "conversations.replies" }.count == Limit.replyPages, "a bounded first pass")
    Stub.answer(page)
    output = await slack("replies", "C1", ts, "--from=" + replyTime(999))
    let query = Stub.calls.first { $0.method == "conversations.replies" }?.fields
    check(query?["inclusive"] == "true" && query?["oldest"] == replyTime(999) && query?["cursor"] == "", "use an inclusive time range")
    check(output.error.isEmpty && output.hasMore == nil && output.messages.map(\.text) == ["root"] + (999..<1_009).map { "r\($0)" },
          "a short final page reaches the newest reply")
    Stub.answer { call in
        if call.method == "conversations.replies" && call.fields["cursor"] == "200" { return (429, "{}", ["Retry-After": "90"]) }
        return page(call)
    }
    output = await slack("replies", "C1", ts)
    check(output.hasMore == true && output.error.contains("retry after 90s") && output.messages.last?.text == "r199", "keep progress and the quota")
    for option in ["--from=", "--from=\(ts)", "--from=0.000001", "--from=invalid", "--other=1.000000"] {
        Stub.answer(page)
        output = await slack("replies", "C1", ts, option)
        check(!output.error.isEmpty && Stub.calls.isEmpty, "invalid thread starting point rejected locally")
    }
}

// MARK: Sync

setenv("SLACK_TOKEN", "xoxp-sync", 1)
func syncRun(_ json: String) async -> Output { await slack("sync", input: Data(json.utf8)) }
let syncMe = #"{"ok":true,"team_id":"T1","user_id":"U1"}"#
func syncAnswer(_ messages: String, more: Bool = false) -> Stub.Answer { ok(#"{"ok":true,"messages":[\#(messages)],"has_more":\#(more)}"#) }

// A workspace plan travels over a pipe. Its size can exceed the pipe buffer.
do {
    let rooms = (0..<1_000).map { #"{"id":"C\#($0)","after":"1712404801.000000","active":""}"# }.joined(separator: ",")
    let data = Data(#"{"rooms":[\#(rooms)],"take":8}"#.utf8)
    let pipe = Pipe()
    let writer = pipe.fileHandleForWriting
    Thread.detachNewThread {
        defer { try? writer.close() }
        for offset in stride(from: 0, to: data.count, by: 2048) {
            try? writer.write(contentsOf: data[offset..<min(offset + 2048, data.count)])
        }
    }
    let plan = SyncRequest.read(pipe.fileHandleForReading)
    try? pipe.fileHandleForReading.close()
    check(plan?.take == 8 && plan?.rooms.last?.id == "C999", "sync reads the entire pipe")
    let tooLarge = await syncRun("{}" + String(repeating: " ", count: SyncRequest.bytes))
    check(!tooLarge.error.isEmpty, "sync bounds the entire plan")
}

for bad in ["", "{", #"{"epoch":"x"}"#, #"{"epoch":"","rooms":[{"id":"C1&x","after":"1.000000","active":""}]}"#,
            #"{"take":21}"#, #"{"rooms":[{"id":"C1","after":"","active":""}]}"#,
            #"{"threads":[{"room":"C1","id":"5","after":"1.000000"}]}"#] {
    Stub.answer { _ in ok() }
    let refusal = await syncRun(bad)
    check(!refusal.error.isEmpty && Stub.calls.isEmpty, "refuses the plan \(bad)")
}

// Even at the roster limit, the first reads can include older gaps for the same conversations.
do {
    var plan = SyncRequest()
    func valid() -> Bool {
        plan.isValid(room: { isSlackID($0, kinds: "CDG") }, thread: { isTimestamp($1) }, time: isTimestamp, gap: isEarlier)
    }
    plan.take = 1
    plan.rooms = (0..<SyncRequest.entries).map { .init(id: "C\($0)", after: "400.000000", active: "") }
    check(valid(), "all the known Slack conversations fit")
    let gap = SyncRequest.Room(id: "C1", after: "100.000000", active: "", before: "300.000000")
    plan.rooms.insert(gap, at: 0)
    check(valid(), "a scheduled gap fits beside a full roster")
    plan.rooms.append(gap)
    check(!valid(), "no extra room for unscheduled gaps")
    plan.rooms.removeLast()
    plan.rooms[0].before = nil
    check(!valid(), "an ordinary conversation cannot use the extra space")
    plan.take = -1
    check(!valid(), "reject negative take before slicing")
}

// The first run reads nothing: it only learns from Slack what time it is.
Stub.answer { _ in (200, syncMe, ["Date": "Sat, 06 Apr 2024 12:00:01 GMT"]) }
output = await syncRun(#"{"epoch":"","rooms":[{"id":"C1","after":"1.000000","active":""}],"take":5}"#)
check(output.clock == "1712404801.000000" && output.pages == nil && Stub.methods == ["auth.test"], "baseline: \(output)")

Stub.answer { call in
    switch call.method {
    case "auth.test": return ok(syncMe)
    case "users.info": return ok(#"{"ok":true,"user":{"id":"\#(call.fields["user"]!)","name":"Ana"}}"#)
    case "users.conversations":
        return ok(#"{"ok":true,"channels":[{"id":"D1","user":"U2","is_im":true},{"id":"D9","user":"U3","is_im":true}]}"#)
    case "search.messages" where call.fields["query"] == "to:me": return ok(#"{"ok":true,"messages":{"matches":[]}}"#)
    case "search.messages":
        return ok("""
            {"ok":true,"messages":{"matches":[
            {"channel":{"id":"C7"},"ts":"300.000000","user":"U2","text":"not shown"},
            {"channel":{"id":"C8"},"ts":"300.000000","user":"U2","text":"x","permalink":"https://x.slack.com/archives/C8/p1?thread_ts=50.000000"},
            {"channel":{"id":"C9"},"ts":"300.000000","user":"U2","text":"already read"},
            {"channel":{"id":"C6"},"ts":"300.000000","user":"U2","text":"not a member"},
            {"channel":{"id":"C5"},"ts":"300.000000","user":"U1","text":"mine"},
            {"channel":{"id":"C5"},"ts":"90.000000","user":"U2","text":"before the epoch"}]}}
            """)
    case "conversations.history" where call.fields["channel"] == "C2": return refused("not_in_channel")
    case "conversations.history":
        return syncAnswer(#"{"ts":"300.000000","user":"U2","text":"new"},{"ts":"299.000000","user":"U2","text":"joined","subtype":"channel_join"},{"ts":"200.000000","user":"U2","text":"old"}"#)
    case "conversations.replies":
        return syncAnswer(#"{"ts":"\#(call.fields["ts"]!)","thread_ts":"\#(call.fields["ts"]!)","user":"U1","text":"root","reply_count":2},{"ts":"310.000000","thread_ts":"\#(call.fields["ts"]!)","user":"U2","text":"<@U1> hi"}"#, more: true)
    default: return refused("unexpected")
    }
}
output = await syncRun("""
    {"epoch":"100.000000","take":2,"takeThreads":1,"discover":true,"hints":true,"rooms":[
    {"id":"C1","after":"200.000000","active":""},{"id":"C2","after":"100.000000","active":""},{"id":"D1","after":"100.000000","active":""},
    {"id":"C5","after":"100.000000","active":""},{"id":"C7","after":"100.000000","active":""},{"id":"C8","after":"100.000000","active":""},
    {"id":"C9","after":"300.000000","active":""}],
    "threads":[{"room":"C1","id":"40.000000","after":"250.000000"},{"room":"C1","id":"41.000000","after":"250.000000"}]}
    """)
let syncOrder = (output.pages ?? []).map { "\($0.room)/\($0.thread)" }
check(output.error.isEmpty && syncOrder == ["D9/", "C1/", "C2/", "C7/", "C1/40.000000", "C8/50.000000"], "what is read, in order: \(syncOrder) \(output.error)")
check(output.rooms.map(\.id) == ["D9"] && output.rooms.first?.name == "Ana" && output.rooms.first?.dm == true, "a new direct message is introduced")
if let pages = output.pages, pages.count == 6 {
    check(pages[1].messages.map(\.ts) == ["299.000000", "300.000000"], "only what follows the cursor, oldest first")
    check(pages[1].messages.map(\.notice) == [true, nil], "joining is not a message")
    check(pages[2].gone && pages[2].messages.isEmpty && !pages[1].gone, "a lost channel does not stop the others")
    check(pages[4].more && pages[4].messages.map(\.ts) == ["40.000000", "310.000000"] && pages[4].messages[0].replies == 2, "a thread")
    check(pages[4].messages[1].mentioned && !pages[1].messages.contains { $0.text == "not shown" }, "search results are never shown")
}
check(Stub.calls.first { $0.method == "conversations.history" && $0.fields["channel"] == "C1" }?.fields["oldest"] == "200.000000", "incremental")
check(Stub.methods.filter { $0 == "search.messages" }.count == 2 && Stub.calls.allSatisfy { $0.host == "slack.com" }, "two searches")

// A long gap is read backwards over several passes. The conversation itself goes on from its own time.
do {
    Stub.answer { call in
        guard call.method == "conversations.history" else { return ok(syncMe) }
        let from = Int(call.fields["oldest"]?.prefix { $0 != "." } ?? "") ?? 0
        let to = Int(call.fields["latest"]?.prefix { $0 != "." } ?? "") ?? 451
        let range = Array((from + 1)..<max(from + 1, to))
        let rows = range.suffix(SyncLimit.messages).reversed().map { #"{"ts":"\#($0).000000","user":"U1","text":"m"}"# }
        return syncAnswer(rows.joined(separator: ","), more: range.count > SyncLimit.messages)
    }
    func gapPass(_ after: String, _ before: String) async -> SyncPage? {
        await syncRun(#"{"epoch":"200.000000","take":1,"rooms":[{"id":"C1","after":"\#(after)","active":"","before":"\#(before)"}]}"#).pages?.first
    }
    var end = ""
    var found: [String] = []
    for (index, left) in [true, true, false].enumerated() {
        let page = await gapPass("200.000000", end)
        check(page?.more == left && page?.before == (end.isEmpty ? nil : end), "gap before \(end): \(String(describing: page?.more))")
        check(Stub.calls.filter { $0.method == "conversations.history" }.count == index + 1, "one read a pass")
        found = (page?.messages.map(\.ts) ?? []) + found
        end = page?.messages.first?.ts ?? end
    }
    check(found == (201...450).map { "\($0).000000" }, "every message once: \(found.count)")
    Stub.answer { _ in ok() }
    // A gap ends after it starts.
    for bad in ["x", "9.999999", "10.000000"] {
        let badEnd = await syncRun(#"{"epoch":"1.000000","rooms":[{"id":"C1","after":"10.000000","active":"","before":"\#(bad)"}]}"#)
        check(!badEnd.error.isEmpty && Stub.calls.isEmpty, "refuses the end \(bad)")
    }
    // Search still gets the newest messages read when only the gap has its turn.
    Stub.answer { call in
        switch call.method {
        case "auth.test": return ok(syncMe)
        case "search.messages": return ok(#"{"ok":true,"messages":{"matches":[{"channel":{"id":"C1"},"ts":"900.000000","user":"U2","text":"x"}]}}"#)
        default: return syncAnswer("")
        }
    }
    let both = await syncRun(#"{"epoch":"100.000000","take":1,"historyReads":4,"hints":true,"rooms":[{"id":"C1","after":"100.000000","active":"","before":"300.000000"},{"id":"C1","after":"500.000000","active":""}]}"#)
    check(both.pages?.map(\.before) == ["300.000000", nil], "the gap and the conversation")
    check(Stub.calls.filter { $0.method == "conversations.history" }.map { $0.fields["oldest"] } == ["100.000000", "500.000000"], "each from its own time")
}

// A quota ends that kind of read, keeps what arrived and leaves the other method alone.
Stub.answer { call in
    if call.method == "conversations.history" {
        return call.fields["channel"] == "C1" ? syncAnswer(#"{"ts":"300.000000","user":"U1","text":"a"}"#) : (429, "", ["Retry-After": "33"])
    }
    return call.method == "conversations.replies" ? syncAnswer("") : ok(syncMe)
}
let three = #""rooms":[{"id":"C1","after":"1.000000","active":""},{"id":"C2","after":"1.000000","active":""},{"id":"C3","after":"1.000000","active":""}],"threads":[{"room":"C1","id":"4.000000","after":"1.000000"}]"#
output = await syncRun(#"{"epoch":"1.000000","take":3,"takeThreads":1,\#(three)}"#)
check(output.error.contains("conversations.history); retry after 33s") && output.pages?.map(\.room) == ["C1", "C1"], "quota: \(output.error)")
check(Stub.calls.filter { $0.method == "conversations.history" }.count == 2, "nothing after a refusal")
Stub.answer(keepingPauses: true) { $0.method == "conversations.replies" ? syncAnswer("") : ok(syncMe) }
output = await syncRun(#"{"epoch":"1.000000","take":3,"takeThreads":1,\#(three)}"#)
check(output.error.hasPrefix("rate limited by Slack (conversations.history)") && Stub.methods == ["conversations.replies"], "the next pass waits too: \(Stub.methods)")

// Every limited method is reported, and one on messages is the error whatever was limited before it.
Stub.answer { call in
    switch call.method {
    case "auth.test": return ok(syncMe)
    case "users.conversations": return (429, "", ["Retry-After": "11"])
    case "conversations.history": return call.fields["channel"] == "C1" ? syncAnswer(#"{"ts":"300.000000","user":"U7","text":"a"}"#) : (429, "", ["Retry-After": "22"])
    case "conversations.replies": return (429, "", ["Retry-After": "33"])
    default: return (429, "", ["Retry-After": "44"])
    }
}
output = await syncRun(#"{"epoch":"1.000000","take":3,"takeThreads":1,"discover":true,"hints":true,\#(three)}"#)
check(output.error == "rate limited by Slack (conversations.history); retry after 22s" && output.hintsFailed == true, "the error: \(output.error)")
check(output.limits == [
    MethodLimit(method: "conversations.history", retryAfter: 22), MethodLimit(method: "conversations.replies", retryAfter: 33),
    MethodLimit(method: "search.messages", retryAfter: 44), MethodLimit(method: "users.conversations", retryAfter: 11),
    MethodLimit(method: "users.info", retryAfter: 44),
], "all limits: \(output.limits ?? [])")
check(output.pages?.first?.messages.map(\.author) == ["U7"], "what arrived is kept, without a name")

// An interrupted list of conversations still brings what it found. Whatever else is wrong decides the rest of the pass.
do {
    setenv("SLACK_TOKEN", "xoxp-interrupted", 1)
    let count = { (method: String) in Stub.calls.filter { $0.method == method }.count }
    func pass(_ second: Stub.Answer?) async -> Output {
        Stub.answer { call in
            switch call.method {
            case "auth.test": return ok(syncMe)
            case "users.info": return ok(#"{"ok":true,"user":{"id":"\#(call.fields["user"]!)","name":"Ana"}}"#)
            case "users.conversations" where call.fields["cursor"] == "":
                return ok(#"{"ok":true,"channels":[{"id":"D90","user":"U90","is_im":true},{"id":"C1","name":"known"}],"response_metadata":{"next_cursor":"2"}}"#)
            case "users.conversations": return second
            default: return second == nil ? nil : syncAnswer(#"{"ts":"300.000000","user":"U90","text":"hello"}"#)
            }
        }
        return await syncRun(#"{"epoch":"100.000000","take":1,"historyReads":8,"takeThreads":1,"discover":true,\#(three.replacingOccurrences(of: "\"1.000000\"", with: "\"100.000000\""))}"#)
    }
    // Offline first, while nobody's name is known yet.
    output = await pass(nil)
    check(output.rooms.map(\.id) == ["D90"] && output.rooms.first?.name == "U90" && output.error.hasPrefix("network error"), "offline on page two: \(output)")
    check(count("users.info") == 0 && count("conversations.history") == 1 && count("conversations.replies") == 0, "no more requests than before: \(Stub.methods)")
    output = await pass((429, "", ["Retry-After": "11"]))
    check(output.rooms.map(\.id) == ["D90"] && output.rooms.first?.name == "Ana" && output.rooms.first?.user == "U90", "found before the limit: \(output.rooms)")
    check(output.pages?.map { "\($0.room)/\($0.thread)" } == ["D90/", "C1/", "C1/4.000000"] && output.pages?.first?.messages.map(\.text) == ["hello"], "and read at once")
    check(output.error == "rate limited by Slack (users.conversations); retry after 11s", "still reported: \(output.error)")
    check(output.limits == [MethodLimit(method: "users.conversations", retryAfter: 11)], "for its own method")
    output = await pass(refused("token_revoked"))
    check(output.errorCode == .signedOut && output.rooms.isEmpty && output.pages == nil && count("conversations.history") == 0, "signed out ends the pass: \(output)")

    // A limit on the list must not hide that messages cannot be read, and is reported all the same.
    for (history, error) in [(nil, "network error (conversations.history)"), ((500, "", [:]), "Slack returned HTTP 500 (conversations.history)")] as [(Stub.Answer?, String)] {
        Stub.answer { call in
            switch call.method {
            case "auth.test": return ok(syncMe)
            case "users.conversations": return (429, "", ["Retry-After": "11"])
            default: return history
            }
        }
        output = await syncRun(#"{"epoch":"1.000000","take":3,"takeThreads":1,"discover":true,\#(three)}"#)
        check(output.error.hasPrefix(error) && output.limits == [MethodLimit(method: "users.conversations", retryAfter: 11)], "\(error): \(output.error)")
        check(count("conversations.history") == 1 && count("conversations.replies") == 0, "one attempt: \(Stub.methods)")
    }
    // One on messages stays the error, also when threads then fail for another reason.
    Stub.answer { $0.method == "auth.test" ? ok(syncMe) : $0.method == "conversations.history" ? (429, "", ["Retry-After": "22"]) : nil }
    output = await syncRun(#"{"epoch":"1.000000","take":3,"takeThreads":1,\#(three)}"#)
    check(output.error == "rate limited by Slack (conversations.history); retry after 22s" && count("conversations.replies") == 1, "messages first: \(output.error)")
    setenv("SLACK_TOKEN", "xoxp-test", 1)
}

// Only `skipThreads` holds every thread. No planned ones can also mean that none is known yet.
do {
    func pass(_ plan: String, threads: String = "") async -> [String] {
        Stub.answer { call in
            switch call.method {
            case "auth.test": return ok(syncMe)
            case "search.messages" where call.fields["query"] == "to:me": return ok(#"{"ok":true,"messages":{"matches":[]}}"#)
            case "search.messages":
                let hits = (1...5).map { #"{"channel":{"id":"C1"},"ts":"30\#($0).000000","user":"U2","text":"x","permalink":"https://x.slack.com/archives/C1/p1?thread_ts=5\#($0).000000"}"# }
                    + [#"{"channel":{"id":"C3"},"ts":"300.000000","user":"U2","text":"x"}"#]
                return ok(#"{"ok":true,"messages":{"matches":[\#(hits.joined(separator: ","))]}}"#)
            default: return syncAnswer("")
            }
        }
        let rooms = (1...3).map { #"{"id":"C\#($0)","after":"100.000000","active":""}"# }.joined(separator: ",")
        output = await syncRun(#"{"epoch":"100.000000","take":1,"historyReads":8,"hints":true,\#(plan)"rooms":[\#(rooms)],"threads":[\#(threads)]}"#)
        return (output.pages ?? []).map { "\($0.room)/\($0.thread)" }
    }
    let known = #"{"room":"C2","id":"40.000000","after":"100.000000"}"#
    let hinted = ["C1/", "C1/51.000000", "C1/52.000000", "C1/53.000000", "C1/54.000000"]
    var read = await pass("")
    check(read == hinted, "no known threads, no field, as an older app sends: \(read)")
    read = await pass(#""takeThreads":0,"skipThreads":false,"#, threads: known)
    check(read == hinted, "no hold: \(read)")
    for plan in [#""skipThreads":true,"#, #""takeThreads":3,"skipThreads":true,"#] {
        read = await pass(plan, threads: known)
        check(read == ["C1/", "C3/"] && !Stub.methods.contains("conversations.replies"), "held, and its places go to rooms: \(read)")
        check(output.error.isEmpty && output.hintsFailed == nil && output.limits == nil, "holding is no failure: \(output.error)")
    }
    Stub.answer { _ in ok() }
    output = await syncRun(#"{"skipThreads":1}"#)
    check(!output.error.isEmpty && Stub.calls.isEmpty, "only true or false")
}

// Oversized responses shrink the page size instead of failing, and one room never starves the rest.
do {
    let huge = String(repeating: " ", count: Limit.responseBytes + 1)
    // History shrinks and keeps the smaller size for its following pages.
    Stub.answer { call in
        guard call.method == "conversations.history" else { return workspace(call) }
        if call.fields["limit"] == "40" { return ok(#"{"ok":true,"messages":[],"padding":"\#(huge)"}"#) }
        let page = call.fields["cursor"] == "" ? 0 : 1
        let rows = ((page * 20)..<((page + 1) * 20)).reversed().map {
            #"{"user":"UME","text":"m\#($0)","ts":"\#(base + $0 * 60).000100"}"#
        }.joined(separator: ",")
        return ok(#"{"ok":true,"messages":[\#(rows)],"has_more":\#(page == 0),"response_metadata":{"next_cursor":"\#(page == 0 ? "next" : "")"}}"#)
    }
    output = await slack("history", "C1")
    let historyLimits = historyCalls.map { $0.fields["limit"] }
    check(historyLimits == ["40", "20", "20"] && output.messages.count == 40 && output.error.isEmpty,
          "history shrinks and keeps the smaller size: \(historyLimits) \(output.error)")

    // Replies shrinks and keeps the smaller size too.
    Stub.answer { call in
        guard call.method == "conversations.replies" else { return workspace(call) }
        if call.fields["limit"] == "200" { return ok(#"{"ok":true,"messages":[],"padding":"\#(huge)"}"#) }
        let more = call.fields["cursor"] == ""
        let rows = #"{"user":"UME","text":"root","ts":"\#(ts)","thread_ts":"\#(ts)"}"#
            + (more ? "," + #"{"user":"UME","text":"r","ts":"1712345701.000000","thread_ts":"\#(ts)"}"# : "")
        return ok(#"{"ok":true,"messages":[\#(rows)],"response_metadata":{"next_cursor":"\#(more ? "n" : "")"}}"#)
    }
    output = await slack("replies", "C1", ts)
    let replyLimits = Stub.calls.filter { $0.method == "conversations.replies" }.map { $0.fields["limit"] }
    check(replyLimits == ["200", "100", "100"] && output.error.isEmpty && output.messages.count == 2,
          "replies shrink and keep the smaller size: \(replyLimits) \(output.error)")

    // A room too large at every size keeps an empty partial page; the next rooms are still read.
    Stub.answer { call in
        switch call.method {
        case "auth.test": return ok(syncMe)
        case "conversations.history" where call.fields["channel"] == "C1":
            return ok(#"{"ok":true,"messages":[],"padding":"\#(huge)"}"#)
        case "conversations.history" where call.fields["channel"] == "C2" && call.fields["limit"] == "100":
            return ok(#"{"ok":true,"messages":[],"padding":"\#(huge)"}"#)
        case "conversations.history":
            return syncAnswer(#"{"ts":"300.000000","user":"U2","text":"\#(call.fields["channel"]!)"}"#)
        default: return refused("unexpected")
        }
    }
    output = await syncRun(#"{"epoch":"100.000000","take":3,"rooms":[{"id":"C1","after":"100.000000","active":""},{"id":"C2","after":"100.000000","active":""},{"id":"C3","after":"100.000000","active":""}]}"#)
    let read = Stub.calls.filter { $0.method == "conversations.history" }
    check(output.error.contains("too large") && output.pages?.map(\.room) == ["C1", "C2", "C3"],
          "one oversized room does not stop the pass: \(output.error) \(output.pages?.map(\.room) ?? [])")
    check(output.pages?.first?.more == true && output.pages?.first?.messages.isEmpty == true, "it keeps its place for the next pass")
    check(read.filter { $0.fields["channel"] == "C1" }.map { $0.fields["limit"] } == ["100", "50", "20"], "every size tried for the failed room")
    check(read.filter { $0.fields["channel"] == "C2" }.map { $0.fields["limit"] } == ["100", "50"], "a smaller size succeeds for the next room")
    check(output.pages?.last?.messages.map(\.text) == ["C3"], "the last room is still read")
}

// Without the directory a few people are looked up one by one, never the whole crowd.
do {
    let count = { (method: String) in Stub.calls.filter { $0.method == method }.count }
    let people = (100..<160).map { "U\($0)" }
    func crowd(_ firstPage: [String]) -> (Stub.Call) -> Stub.Answer? {
        { call in
            switch call.method {
            case "users.list" where call.fields["cursor"] == "" && !firstPage.isEmpty:
                let members = firstPage.map { #"{"id":"\#($0)","name":"Name \#($0)"}"# }.joined(separator: ",")
                return ok(#"{"ok":true,"members":[\#(members)],"response_metadata":{"next_cursor":"2"}}"#)
            case "users.list": return (429, "", ["Retry-After": "20"])
            case "users.conversations": return ok(#"{"ok":true,"channels":[\#(people.map { #"{"id":"D\#($0)","user":"\#($0)","is_im":true}"# }.joined(separator: ","))]}"#)
            case "conversations.history":
                return ok(#"{"ok":true,"messages":[{"user":"U100","text":"\#(people.map { "<@\($0)>" }.joined(separator: " "))","ts":"\#(ts)"}]}"#)
            default: return workspace(call)
            }
        }
    }
    setenv("SLACK_TOKEN", "xoxp-directory-1", 1)
    Stub.answer(crowd([]))
    output = await slack("history", "C1")
    check(count("users.list") == 1 && count("users.info") == Limit.refreshLookups, "a few lookups: \(Stub.methods.count)")
    check(output.messages.map(\.author) == ["Name U100"] && output.messages.first?.text.hasSuffix("@U159") == true, "names for some, IDs for the rest")
    check(output.error.isEmpty && output.limits?.map(\.method) == ["users.list"], "messages are not held up: \(output.error)")
    for (token, page, lookups, complete) in [("xoxp-directory-2", [], Limit.refreshLookups, false), ("xoxp-directory-3", Array(people.dropLast(5)), 5, true)] as [(String, [String], Int, Bool)] {
        setenv("SLACK_TOKEN", token, 1)
        Stub.answer(crowd(page))
        output = await slack("list")
        check(count("users.info") == lookups && output.limits?.map(\.method) == ["users.list"], "\(token): \(count("users.info"))")
        check(output.error.isEmpty == complete && output.rooms.count == people.count, "a plain list says when names are missing: \(output.error)")
    }
    // Any other failure of the directory still ends it at once.
    setenv("SLACK_TOKEN", "xoxp-directory-4", 1)
    Stub.answer { $0.method == "users.list" ? (500, "", [:]) : crowd([])($0) }
    output = await slack("history", "C1")
    check(count("users.info") == 0, "not after an outage: \(count("users.info"))")
    setenv("SLACK_TOKEN", "xoxp-test", 1)
}

// Several helpers write the same cache at once. Every open descriptor has its own lock, as in separate processes.
do {
    func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: TestHooks.folder.path)) ?? []).sorted() }
    func hold() -> Int32 {
        let descriptor = open(TestHooks.folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        check(flock(descriptor, LOCK_EX) == 0, "holds the cache")
        return descriptor
    }
    Cache.removeAll()
    var shortened = 0
    for round in 0..<100 {
        DispatchQueue.concurrentPerform(iterations: 4) { Cooldowns(key: "race\(round)").start("m.one", seconds: [500, 5, 60, 20][$0]) }
        if (Cooldowns(key: "race\(round)").remaining("m.one") ?? 0) < 490 { shortened += 1 }
    }
    check(shortened == 0, "the longest wait wins: \(shortened) of 100 lost")
    var lost = 0
    for round in 0..<50 {
        DispatchQueue.concurrentPerform(iterations: 4) { index in
            var cache = Cache(key: "race\(round)")
            cache.remember("U\(index)", "N\(index)", photo: "")
            if index == 0 { cache.remember(Identity(team_id: "T1", user_id: "UME")) }
            cache.save()
        }
        let saved = Cache(key: "race\(round)").people
        if saved.names.count != 4 || saved.identity?.user_id != "UME" { lost += 1 }
    }
    check(lost == 0, "everyone's names and the identity stay: \(lost) of 50 lost")
    check(files().count == 150 && files().allSatisfy { $0.hasSuffix(".pause.json") || $0.hasSuffix(".people.json") }, "no lock or temporary files: \(files().count)")
    let mode = (try? FileManager.default.attributesOfItem(atPath: TestHooks.folder.appendingPathComponent("race0.people.json").path))?[.posixPermissions] as? Int
    check(mode == 0o600, "private: \(mode ?? -1)")
    var oldName = Cache(key: "rename")
    oldName.remember("U1", "Ada", photo: "")
    var newName = Cache(key: "rename")
    newName.remember("U1", "Grace", photo: "")
    newName.save()
    oldName.save()
    check(Cache(key: "rename").people.names["U1"]?.text == "Grace", "a slower helper cannot overwrite a newer name")

    // A short wait is waited for. One that does not end costs a note, never the command.
    var held = hold()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [held] in close(held) }
    Cooldowns(key: "waits").start("m.one", seconds: 50)
    check(Cooldowns(key: "waits").remaining("m.one") != nil, "waits for the other helper")
    held = hold()
    var began = Date()
    Cooldowns(key: "waits").start("m.two", seconds: 50)
    var took = -began.timeIntervalSinceNow
    check(Cooldowns(key: "waits").remaining("m.two") == nil && took >= CacheFolder.lockWait && took < CacheFolder.lockWait + 2, "gives up: \(took)")
    check(Cooldowns(key: "waits").remaining("m.one") != nil, "reading needs no lock")
    // Signing out holds the session while it removes the cache, and must finish whoever holds that.
    let session = try lockSession()
    began = Date()
    Cache.removeAll()
    took = -began.timeIntervalSinceNow
    check(files().isEmpty && took < CacheFolder.lockWait + 2, "removed anyway: \(took)")
    // The lock on the removed folder is worth nothing. A new folder has its own.
    began = Date()
    Cooldowns(key: "after").start("m.one", seconds: 50)
    check(Cooldowns(key: "after").remaining("m.one") != nil && -began.timeIntervalSinceNow < 1, "a cache never waits for the session")
    close(held)
    close(session)

    // What an interrupted write left is replaced, and a link is never followed.
    let outside = TestHooks.cache.appendingPathExtension("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let target = outside.appendingPathComponent("target")
    let pause = TestHooks.folder.appendingPathComponent("after.m.one.pause.json")
    try FileManager.default.createSymbolicLink(at: TestHooks.folder.appendingPathComponent("other.m.one.pause.json"), withDestinationURL: pause)
    check(Cooldowns(key: "other").remaining("m.one") == nil, "a linked pause from another sign-in is ignored")
    for name in [".cache.new", "link.m.one.pause.json"] {
        try Data("mine".utf8).write(to: target)
        try? FileManager.default.createSymbolicLink(at: TestHooks.folder.appendingPathComponent(name), withDestinationURL: target)
    }
    Cooldowns(key: "link").start("m.one", seconds: 50)
    check((try? String(contentsOf: target, encoding: .utf8)) == "mine" && Cooldowns(key: "link").remaining("m.one") != nil && !files().contains(".cache.new"), "linked files: \(files())")
    Cache.removeAll()
    try FileManager.default.createSymbolicLink(at: TestHooks.folder, withDestinationURL: outside)
    Cooldowns(key: "link").start("m.two", seconds: 50)
    check((try? FileManager.default.contentsOfDirectory(atPath: outside.path)) == ["target"], "a linked folder")
    Cache.removeAll()
    check(FileManager.default.fileExists(atPath: target.path), "removes the link, not what it points to")
    try? FileManager.default.removeItem(at: outside)
}

// New conversations and search results share the pass with the ones whose turn it is.
do {
    func pass(_ reads: Int, take: Int, new: Int = 0, hits: [String] = [], known: Int = 20) async -> (rooms: [String], output: Output) {
        Stub.answer { call in
            switch call.method {
            case "auth.test": return ok(syncMe)
            case "users.conversations": return ok(#"{"ok":true,"channels":[\#((0..<new).map { #"{"id":"G\#($0)","name":"mpdm-a--b-1","is_mpim":true}"# }.joined(separator: ","))]}"#)
            case "search.messages":
                let found = call.fields["query"] == "to:me" ? [] : hits.map { #"{"channel":{"id":"\#($0)"},"ts":"300.000000","user":"U2","text":"x"}"# }
                return ok(#"{"ok":true,"messages":{"matches":[\#(found.joined(separator: ","))]}}"#)
            default: return syncAnswer("")
            }
        }
        let rooms = (0..<known).map { #"{"id":"C\#($0)","after":"100.000000","active":""}"# }.joined(separator: ",")
        let output = await syncRun(#"{"epoch":"100.000000","take":\#(take),"historyReads":\#(reads),"discover":true,"hints":true,"rooms":[\#(rooms)]}"#)
        return (Stub.calls.filter { $0.method == "conversations.history" }.compactMap { $0.fields["channel"] }, output)
    }
    var result = await pass(8, take: 8, new: 10, hits: ["C12", "C13"])
    check(result.rooms == ["G3", "G2", "G1", "G0", "C0", "C1", "C2", "C3"], "half for new ones: \(result.rooms)")
    check(result.output.rooms.count == 10, "the others are introduced and get their turn")
    result = await pass(8, take: 8, new: 1, hits: ["C5", "C12", "C13", "C14", "C15"])
    check(result.rooms == ["G0", "C0", "C1", "C2", "C5", "C12", "C13", "C14"], "a result whose turn it is keeps its place: \(result.rooms)")
    result = await pass(8, take: 2, new: 1, hits: ["C12"])
    check(result.rooms == ["G0", "C0", "C1", "C12"], "free places cost nobody a turn: \(result.rooms)")
    result = await pass(1, take: 1, hits: ["C12", "C13"])
    check(result.rooms == ["C12"], "at the slowest, a mention goes first: \(result.rooms)")
    result = await pass(0, take: 2, new: 10, hits: ["C12"])
    check(result.rooms.count == 13, "without a budget nothing changes: \(result.rooms)")
    // The app holds as many conversations as it can.
    result = await pass(8, take: 8, new: 10, known: Limit.rooms)
    check(result.rooms == (0..<8).map { "C\($0)" } && result.output.rooms.isEmpty && !Stub.methods.contains("users.conversations"), "a full list: \(result.rooms)")
    result = await pass(8, take: 8, new: 10, known: Limit.rooms - 2)
    check(result.output.rooms.map(\.id) == ["G0", "G1"] && result.rooms.count == 8, "room for two: \(result.rooms)")
    Stub.answer { call in
        switch call.method {
        case "auth.test": return ok(syncMe)
        case "users.conversations" where call.fields["cursor"] == "":
            return ok(#"{"ok":true,"channels":[{"id":"D1","is_im":true}],"response_metadata":{"next_cursor":"2"}}"#)
        case "users.conversations":
            return ok(#"{"ok":true,"channels":[{"id":"D1","is_im":true},{"id":"D2","is_im":true}]}"#)
        default: return syncAnswer("")
        }
    }
    let overlap = await syncRun(#"{"epoch":"100.000000","historyReads":4,"discover":true}"#)
    check(overlap.rooms.map(\.id) == ["D1", "D2"] && overlap.pages?.map(\.room) == ["D2", "D1"], "overlapping list pages spend one read per DM")
}
Stub.answer { $0.method == "auth.test" ? ok(syncMe) : nil }
output = await syncRun(#"{"epoch":"1.000000","take":3,"takeThreads":1,\#(three)}"#)
check(output.error.hasPrefix("network error") && Stub.calls.filter { $0.method.hasPrefix("conversations") }.count == 1, "offline costs one attempt")
Stub.answer { $0.method == "search.messages" ? refused("missing_scope") : $0.method == "auth.test" ? ok(syncMe) : syncAnswer("") }
output = await syncRun(#"{"epoch":"1.000000","take":1,"hints":true,\#(three)}"#)
check(output.error.isEmpty && output.hintsFailed == true && output.pages?.count == 1, "search is optional")
check(output.dmRecent == nil && object(output)["dmRecent"] == nil, "no search, no times")

// Search also says when known direct messages were last active. That changes nothing about what is read.
do {
    func hit(_ room: String, _ ts: String, user: String = "U2", more: String = "") -> String {
        #"{"channel":{"id":"\#(room)"},"ts":"\#(ts)","user":"\#(user)","text":"private words"\#(more)}"#
    }
    func searched(_ toMe: [String], mentions: [String] = [], gone: String = "") -> (Stub.Call) -> Stub.Answer? {
        { call in
            switch call.method {
            case "auth.test": return ok(syncMe)
            case "users.conversations":
                return ok(#"{"ok":true,"channels":[{"id":"D8","user":"U2","is_im":true,"latest":{"ts":"400.000001"}}]}"#)
            case "users.info": return ok(#"{"ok":true,"user":{"id":"U2","name":"Ana"}}"#)
            case "search.messages":
                let hits = call.fields["query"] == "to:me" ? toMe : mentions
                return ok(#"{"ok":true,"messages":{"matches":[\#(hits.joined(separator: ","))]}}"#)
            case "conversations.history": return call.fields["channel"] == gone ? refused("channel_not_found") : syncAnswer("")
            default: return refused("unexpected")
            }
        }
    }
    func plan(_ ids: [String], take: Int = 1, more: String = "") -> String {
        let rooms = ids.map { #"{"id":"\#($0)","after":"100.000000","active":""}"# }.joined(separator: ",")
        return #"{"epoch":"100.000000","take":\#(take),"hints":true,"rooms":[\#(rooms)]\#(more)}"#
    }
    func times(_ output: Output) -> [String] { (output.dmRecent ?? []).map { "\($0.room)=\($0.recent)" } }

    // All older than the epoch or the cursor, so no conversation is read because of them.
    let cold = [
        hit("D1", "90.000001"), hit("D1", "90.000002"), hit("D1", "80.000000"), hit("D3", "70.000000", user: "U1"),
        hit("D4", "60.000000", more: #","thread_ts":"50.000000""#), hit("D4", "55.000000", more: #","thread_ts":"55.000000""#),
        hit("D5", "95.000000", more: #","permalink":"https://x.slack.com/archives/D5/p1?thread_ts=50.000000""#),
        hit("D7", "95.000000"), hit("C1", "95.000000"), hit("G1", "95.000000"), hit("D1&x", "95.000000"), hit("d1", "95.000000"),
        hit("D6", "bad"), hit("D6", "0.000000"), hit("D6", "9999999999999999.000000", user: "U1"),
        #"{"ts":"95.000000","user":"U2"}"#, #"{"channel":{},"ts":"95.000000"}"#, #"{"channel":{"id":"D6"}}"#,
    ]
    let known = ["C2", "D1", "D2", "D3", "D4", "D5", "D6", "C1", "G1"]
    Stub.answer(searched(cold, mentions: [hit("D1", "90.000003")]))
    output = await syncRun(plan(known))
    check(times(output) == ["D5=95000000", "D1=90000003", "D3=70000000", "D4=60000000"], "newest of each known direct message, replies at their own time: \(times(output))")
    check(output.error.isEmpty && output.hintsFailed == nil && output.rooms.isEmpty && output.messages.isEmpty, "nothing else is reported: \(output)")
    check(output.pages?.map(\.room) == ["C2"], "no page for a conversation that was not read")
    check(Stub.methods == ["conversations.history", "search.messages", "search.messages"], "no extra requests: \(Stub.methods)")
    let json = String(decoding: (try? JSONEncoder().encode(output)) ?? Data(), as: UTF8.self)
    check(json.contains(#""recent":90000003"#) && !json.contains("private words"), "times only: \(json)")
    check(Set((object(output)["pages"] as? [[String: Any]])?.first?.keys.map { $0 } ?? []) == ["room", "thread", "messages", "more", "gone"], "pages keep their shape")

    // Your own message moves the conversation, but is still no reason to read it.
    Stub.answer(searched([hit("D1", "300.000000", user: "U1")]))
    output = await syncRun(plan(["C2", "D1"]))
    check(times(output) == ["D1=300000000"] && output.pages?.map(\.room) == ["C2"], "own message: \(times(output))")

    // Your own reply does too, and does not get its thread read. Someone else's is read as before.
    for (user, read) in [("U1", ["C2/"]), ("U2", ["C2/", "D1/50.000000"])] {
        Stub.answer { call in
            call.method == "conversations.replies" ? syncAnswer("")
                : searched([hit("D1", "300.000000", user: user, more: #","thread_ts":"50.000000""#), hit("D1", "200.000000", user: "U1")])(call)
        }
        output = await syncRun(plan(["C2", "D1"]))
        check(times(output) == ["D1=300000000"] && output.pages?.map { "\($0.room)/\($0.thread)" } == read, "reply by \(user): \(output)")
    }

    // The same reads as before, however many conversations search names.
    let busy = (1...6).map { "D\($0)" }
    Stub.answer(searched(busy.map { hit($0, "300.000000") }))
    output = await syncRun(plan(["C2"] + busy))
    check(output.pages?.map(\.room) == ["C2", "D1", "D2", "D3", "D4"] && times(output) == busy.map { "\($0)=300000000" }, "read budget: \(times(output))")

    // A conversation that turns out to be lost has no time. A new one brings its own from the list.
    Stub.answer(searched([hit("D1", "300.000000"), hit("D2", "90.000000"), hit("D8", "300.000000")], gone: "D1"))
    output = await syncRun(plan(["D1", "D2"], more: #","discover":true"#))
    check(output.pages?.first { $0.room == "D1" }?.gone == true && times(output) == ["D2=90000000"], "lost: \(times(output))")
    check(output.rooms.map(\.id) == ["D8"] && output.rooms.first?.recent == 400_000_001, "new conversation")

    // Without search in the plan there is nothing to say, and an empty answer is left out.
    Stub.answer(searched([hit("D1", "90.000000")]))
    output = await syncRun(#"{"epoch":"100.000000","take":1,\#(three)}"#)
    check(output.dmRecent == nil && !Stub.methods.contains("search.messages"), "only when search was going to run")
    Stub.answer(searched([hit("D7", "90.000000")]))
    output = await syncRun(plan(["C2", "D1"]))
    check(object(output)["dmRecent"] == nil && output.hintsFailed == nil, "nothing known, nothing sent")
}
check(!KeychainPolicy.interactive(["sync"]) && !KeychainPolicy.interactive(["--account=\(String(repeating: "a", count: 32))", "sync"]), "never asks for access")
Stub.answer { _ in ok(syncMe) }
output = await slack("--account=" + String(repeating: "a", count: 32), "sync", text: #"{"epoch":"1.000000","take":1,\#(three)}"#)
check(output.accountChanged == true && !Stub.methods.contains { $0.hasPrefix("conversations") }, "bound to the account")
setenv("SLACK_TOKEN", "xoxp-test", 1)

// MARK: Formatting

check(plainText("<@U1> <@U1|bob> <@U2> <#C1> <!here> <!subteam^S1|@team> <https://x> <https://x|https://x> <", names: ["U1": "A<b>&amp;"])
    == "@A<b>&amp; @bob @U2 #C1 @here @team https://x https://x <", "tokens")
check(unescapeMarkup("&amp;lt;") == "&lt;" && unescapeMarkup(escapeMarkup("a<&lt;>&amp;b")) == "a<&lt;>&amp;b", "escaping round trip")
check(clean("a\u{1B}[31m\u{0}b\nc", limit: 100) == "a[31mbc" && clean("a\nb", limit: 100, keepLines: true) == "a\nb", "control characters")
check(clean("abcd", limit: 3) == "abc…" && clean("abc", limit: 3) == "abc", "limits")
check(groupName("mpdm-ann--bob--cy-12") == "ann, bob, cy" && groupName("general") == "general", "group names")
check(mentions("U1", in: "<@U1|x>") && mentions("U1", in: "<!channel>") && !mentions("U1", in: "<@U12> @U1 &lt;@U1&gt;"), "who is mentioned")
check(["<@U1|x>", "<!here> <@U1>"].allSatisfy { mentions("U1", in: $0, personal: true) }
    && !["<!channel>", "<!here|here>", "<!everyone>", "<@U12>", "`<@U1>` <!here>"].contains { mentions("U1", in: $0, personal: true) }, "who is mentioned by name")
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

// MARK: Quotas and single reads

do {
    /// Signs in to a slot as the app would leave it: an account in the session, and the identity and names in the cache.
    func signIn(
        _ slot: Int = 1, client: String = "11.22", team: String = "T1", user: String = "U1", cached: Identity? = nil,
        known: Bool = true, confirmed: Bool = true, expires: TimeInterval? = nil
    ) throws -> String {
        let identity = Identity(team_id: team, user_id: user, team: "Harbor")
        let key = accountKey(identity)!
        try AccountSlot.$number.withValue(slot) {
            let session = Session(
                clientID: client, accessToken: "xoxp-quota-\(slot)", refreshToken: expires == nil ? nil : "xoxe-1",
                expiresAt: expires.map { Date(timeIntervalSinceNow: $0) }, cacheID: "quota-\(slot)", account: confirmed ? key : nil)
            try Keychain.save(session)
            // U3's name is long out of date, and nobody has looked up U9.
            let names = [
                "U1": Cache.Name(text: "Me", fetched: Date()), "U2": Cache.Name(text: "Ana", fetched: Date()),
                "U3": Cache.Name(text: "Bo", fetched: Date(timeIntervalSinceNow: -90 * Cache.day)),
            ]
            try FileManager.default.createDirectory(at: TestHooks.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(Cache.People(identity: known ? cached ?? identity : nil, names: names))
                .write(to: TestHooks.folder.appendingPathComponent("\(Access(session).cacheKey).people.json"))
        }
        return "--account=" + key
    }
    func rows(_ range: ClosedRange<Int>, user: String = "U2") -> String {
        range.reversed().map { #"{"ts":"\#($0).000000","user":"\#(user)","text":"m"}"# }.joined(separator: ",")
    }
    func spent(_ output: Output) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: (output.attempts ?? []).map { ($0.method, $0.count) })
    }
    /// What the stub saw, which `attempts` must always match.
    func sent() -> [String: Int] { Dictionary(grouping: Stub.calls, by: \.method).mapValues(\.count) }
    func fast(_ account: String, _ json: String, slot: Int = 1) async -> Output {
        let input = Data(json.utf8)
        return slot == 1 ? await slack(account, "sync", input: input) : await slack("--slot=slack:\(slot)", account, "sync", input: input)
    }
    let roomPlan = #"{"fast":true,"epoch":"100.000000","take":1,"historyReads":1,"rooms":[{"id":"C1","after":"200.000000","active":""}]}"#
    let threadPlan = #"{"fast":true,"epoch":"100.000000","takeThreads":1,"threads":[{"room":"C1","id":"50.000000","after":"200.000000"}]}"#
    let limited: Stub.Answer = (429, "", ["Retry-After": "40"])

    // One request, from the cursor, with saved names only.
    var me = try signIn()
    Stub.answer { _ in
        syncAnswer(#"{"ts":"303.000000","user":"U9","text":"<@U3>"},{"ts":"302.000000","user":"U3","text":"b"},{"ts":"301.000000","user":"U2","text":"a"},"# + rows(181...200), more: true)
    }
    output = await fast(me, roomPlan)
    check(Stub.calls.count == 1 && Stub.calls.first?.fields == ["channel": "C1", "oldest": "200.000000", "limit": "100"], "one incremental request: \(Stub.methods)")
    check(output.pages?.count == 1 && output.pages?.first?.messages.map(\.ts) == ["301.000000", "302.000000", "303.000000"], "what follows the cursor: \(output.error)")
    check(output.pages?.first?.messages.map(\.author) == ["Ana", "Bo", "U9"] && output.pages?.first?.messages.last?.text == "@Bo", "saved names, however old, or IDs")
    check(output.pages?.first?.more == true && output.pages?.first?.before == nil && output.pages?.first?.room == "C1", "a partial page says so")
    check("--account=" + (output.account ?? "") == me && output.slackTeam == "T1" && output.slackClient == "11.22", "bound to the sign-in and its quota")
    check(output.slackEligible == nil && output.fastUnavailable == nil, "a fast read is no evidence")
    let wire = object(output)
    check((wire["attempts"] as? [[String: Any]])?.first?["method"] as? String == "conversations.history"
        && (wire["attempts"] as? [[String: Any]])?.first?["count"] as? Int == 1, "attempts as JSON: \(wire["attempts"] ?? "none")")

    Stub.answer { _ in syncAnswer(#"{"ts":"50.000000","user":"U2","text":"root","reply_count":2},"# + rows(201...202)) }
    output = await fast(me, threadPlan)
    check(Stub.methods == ["conversations.replies"] && Stub.calls.first?.fields == ["channel": "C1", "ts": "50.000000", "oldest": "200.000000", "limit": "100"], "one thread request: \(Stub.methods)")
    check(output.pages?.first?.thread == "50.000000" && output.pages?.first?.messages.map(\.ts) == ["50.000000", "201.000000", "202.000000"], "the thread, without its room")
    check(spent(output) == ["conversations.replies": 1], "counted under its own method")

    // A failure leaves no page that could move a cursor or open a gap, and still counts.
    for (answer, error) in [
        (nil, "network error"), ((500, "", [:]), "HTTP 500"), (limited, "rate limited by Slack (conversations.history)"),
        (refused("not_in_channel"), "not_in_channel"), (ok(#"{"ok":true}"#), "unexpected response"),
    ] as [(Stub.Answer?, String)] {
        Stub.answer { _ in answer }
        output = await fast(me, roomPlan)
        check(output.error.contains(error) && output.pages == nil && spent(output) == ["conversations.history": 1], "\(error): \(output.error)")
    }

    // Anything but one read from a known message is refused before the network.
    for bad in [
        #""take":1"#, #""take":1,"rooms":[]"#, #""takeThreads":1"#,
        #""take":1,"rooms":[{"id":"C1","after":"0.000000","active":""}]"#,
        #""take":0,"rooms":[{"id":"C1","after":"200.000000","active":""}]"#,
        #""take":1,"historyReads":2,"rooms":[{"id":"C1","after":"200.000000","active":""}]"#,
        #""take":1,"hints":true,"rooms":[{"id":"C1","after":"200.000000","active":""}]"#,
        #""take":1,"discover":true,"rooms":[{"id":"C1","after":"200.000000","active":""}]"#,
        #""take":1,"rooms":[{"id":"C1","after":"200.000000","active":"","before":"300.000000"}]"#,
        #""take":1,"rooms":[{"id":"C1","after":"200.000000","active":""},{"id":"C2","after":"200.000000","active":""}]"#,
        #""take":1,"takeThreads":1,"rooms":[{"id":"C1","after":"200.000000","active":""}],"threads":[{"room":"C1","id":"50.000000","after":"200.000000"}]"#,
        #""takeThreads":1,"skipThreads":true,"threads":[{"room":"C1","id":"50.000000","after":"200.000000"}]"#,
    ] {
        Stub.answer { _ in syncAnswer("") }
        output = await fast(me, #"{"fast":true,"epoch":"100.000000",\#(bad)}"#)
        check(!output.error.isEmpty && Stub.calls.isEmpty && output.attempts == nil, "refuses \(bad)")
    }

    // Without everything it needs, a fast read asks nothing and leaves the work to ordinary sync.
    for (name, prepare) in [
        ("no saved identity", { try signIn(known: false) }), ("someone else's identity", { try signIn(cached: Identity(team_id: "T2", user_id: "U1")) }),
        ("an unconfirmed session", { try signIn(confirmed: false) }), ("an expiring token", { try signIn(expires: 10) }),
        ("a damaged Client ID", { try signIn(client: "x") }),
    ] as [(String, () throws -> String)] {
        me = try prepare()
        Stub.answer { _ in syncAnswer("") }
        output = await fast(me, roomPlan)
        check(output.fastUnavailable == true && output.error.isEmpty && output.pages == nil && Stub.calls.isEmpty, "\(name): \(output.error) \(Stub.methods)")
    }
    me = try signIn()
    setenv("SLACK_TOKEN", "xoxp-terminal", 1)
    output = await fast(me, roomPlan)
    check(output.fastUnavailable == true && Stub.calls.isEmpty, "SLACK_TOKEN does not say whose quota it uses")
    unsetenv("SLACK_TOKEN")
    output = await fast("--account=" + String(repeating: "a", count: 32), roomPlan)
    check(output.accountChanged == true && Stub.calls.isEmpty && output.slackTeam == nil, "another account's read")

    // Evidence for fast reads: one raw page of more than 15, from an ordinary read, for a confirmed pair.
    func history(_ answer: @escaping (Stub.Call) -> Stub.Answer?) async -> Output {
        Stub.answer(answer)
        return await slack(me, "history", "C1")
    }
    func paged(_ first: String, _ second: Stub.Answer) -> (Stub.Call) -> Stub.Answer? {
        { $0.fields["cursor"] == "2" ? second : ok(#"{"ok":true,"messages":[\#(first)],"response_metadata":{"next_cursor":"2"}}"#) }
    }
    output = await history { _ in syncAnswer(rows(201...215)) }
    check(output.slackEligible == nil && output.messages.count == 15 && object(output)["slackEligible"] == nil, "15 is what a restricted app gets")
    output = await history(paged(rows(209...216), syncAnswer(rows(201...208))))
    check(output.slackEligible == nil && output.messages.count == 16 && spent(output) == ["conversations.history": 2], "two pages of eight prove nothing")
    output = await history { _ in syncAnswer(rows(201...216)) }
    check(output.slackEligible == true && output.slackTeam == "T1" && output.slackClient == "11.22" && Stub.calls.count == 1, "one page of 16, without a probe")
    output = await history(paged(rows(201...216), limited))
    check(output.slackEligible == true && !output.error.isEmpty && spent(output) == ["conversations.history": 2], "a later page does not take it back")
    output = await history { _ in (500, #"{"ok":true,"messages":[\#(rows(201...216))]}"#, [:]) }
    check(output.slackEligible == nil, "only a successful page")
    Stub.answer { _ in syncAnswer(rows(201...216)) }
    output = await slack(me, "replies", "C1", "201.000000")
    check(output.slackEligible == true && spent(output) == ["conversations.replies": 1], "replies count too")
    let ordinary = roomPlan.replacingOccurrences(of: #""fast":true,"#, with: "")
    Stub.answer { _ in syncAnswer(rows(101...116)) }
    output = await fast(me, ordinary)
    check(output.slackEligible == true && output.pages?.first?.messages.isEmpty == true, "counted before old messages are dropped")
    setenv("SLACK_TOKEN", "xoxp-quota", 1)
    Stub.answer { $0.method == "auth.test" ? ok(syncMe) : syncAnswer(rows(201...216)) }
    output = await slack("history", "C1")
    check(output.messages.count == 16 && output.slackEligible == nil && output.slackTeam == nil && output.slackClient == nil, "no pair, no evidence")
    check(spent(output) == sent() && spent(output)["auth.test"] == 1 && spent(output)["users.info"] == 1, "the attempts still count: \(spent(output))")
    unsetenv("SLACK_TOKEN")
    _ = try signIn(confirmed: false)
    Stub.answer { $0.method == "auth.test" ? ok(syncMe) : syncAnswer(rows(201...216)) }
    output = await slack(me, "history", "C1")
    check(output.slackEligible == true && output.slackTeam == "T1" && spent(output) == ["auth.test": 1, "conversations.history": 1], "confirmed by this very command")
    me = try signIn()

    // Every request counts: names, other features, writes and refused ones. What a hold stopped was never sent.
    output = await history { $0.method == "users.info" ? limited : syncAnswer(rows(201...201, user: "U9")) }
    check(spent(output) == ["conversations.history": 1, "users.info": 1] && spent(output) == sent() && output.limits?.map(\.method) == ["users.info"], "a refused name: \(spent(output))")
    Stub.answer(keepingPauses: true) { _ in syncAnswer(rows(201...201, user: "U9")) }
    output = await slack(me, "history", "C1")
    check(output.error.isEmpty && spent(output) == ["conversations.history": 1] && spent(output) == sent(), "messages go on while names wait: \(spent(output))")
    Stub.answer(keepingPauses: true) { _ in syncAnswer("") }
    output = await fast(me, roomPlan)
    check(Stub.calls.isEmpty && output.attempts == nil && output.pages == nil && output.limits?.map(\.method) == ["users.info"], "any hold ends the burst: \(output.error)")
    check(output.error.hasPrefix("rate limited by Slack (users.info); retry after"), "and says which: \(output.error)")
    Stub.answer { $0.method == "search.messages" ? ok(#"{"ok":true,"messages":{"matches":[]}}"#) : ok() }
    output = await slack(me, "search", input: Data("x".utf8))
    check(spent(output) == ["search.messages": 1] && output.slackTeam == "T1", "search: \(spent(output))")
    Stub.answer { _ in nil }
    output = await slack(me, "send", "C1", text: "x")
    check(spent(output) == ["chat.postMessage": 1] && !output.error.isEmpty, "an uncertain send is one attempt")
    _ = try signIn(expires: 10)
    Stub.answer { $0.method == "oauth.v2.access" ? ok(renewed) : syncAnswer("") }
    output = await slack(me, "history", "C1")
    check(spent(output) == ["oauth.v2.access": 1, "conversations.history": 1], "a token refresh: \(spent(output))")
    me = try signIn()

    // Sign-ins to the same app and workspace wait together. Changing either ID makes it another quota.
    let teammate = try signIn(2, user: "U2")
    let otherTeam = try signIn(3, team: "T2")
    let otherApp = try signIn(4, client: "33.44")
    _ = await history { _ in limited }
    for (slot, account, held) in [(2, teammate, true), (3, otherTeam, false), (4, otherApp, false)] {
        for plan in [roomPlan, threadPlan] {
            Stub.answer(keepingPauses: true) { _ in syncAnswer("") }
            output = await fast(account, plan, slot: slot)
            check(Stub.calls.isEmpty == held && output.error.isEmpty != held, "a fast read in slot \(slot): \(output.error)")
        }
        Stub.answer(keepingPauses: true) { _ in syncAnswer("") }
        output = await slack("--slot=slack:\(slot)", account, "history", "C1")
        check(Stub.calls.isEmpty == held && output.error.hasPrefix("rate limited by Slack (conversations.history)") == held, "an ordinary read in slot \(slot): \(output.error)")
        check(!held || (1...40).contains(output.limits?.first?.retryAfter ?? 0), "the rest of the wait")
        output = await slack("--slot=slack:\(slot)", account, "replies", "C1", ts)
        check(output.error.isEmpty && spent(output) == ["conversations.replies": 1], "threads have their own quota in slot \(slot): \(output.error)")
    }
    // Signing out of one account does not shorten the other's wait.
    Stub.answer(keepingPauses: true) { _ in ok() }
    _ = await slack("logout")
    Stub.answer(keepingPauses: true) { _ in syncAnswer("") }
    output = await fast(teammate, roomPlan, slot: 2)
    check(Stub.calls.isEmpty && !output.error.isEmpty, "still held after the first sign-out")
    me = try signIn()
    // A wait noted before the workspace was known, as by earlier versions
    Stub.answer { _ in syncAnswer("") }
    let earlier = try Keychain.load()!
    Cooldowns(key: Access(earlier).cacheKey).start("conversations.replies", seconds: 30)
    output = await fast(me, roomPlan)
    check(Stub.calls.isEmpty && output.limits?.map(\.method) == ["conversations.replies"], "an earlier wait still holds: \(output.error)")

    // All pairs share one small file. Writing drops the waits that are over, and never one that still counts.
    do {
        let file = TestHooks.quota.appendingPathComponent(Cooldowns.sharedFile)
        let own = { (key: String) in TestHooks.folder.appendingPathComponent("\(key).users.info.pause.json") }
        func saved() -> [String: [String: Double]] {
            (try? JSONDecoder().decode([String: [String: Double]].self, from: Data(contentsOf: file))) ?? [:]
        }
        func put(_ holds: [String: [String: Double]]) throws {
            try FileManager.default.createDirectory(at: TestHooks.quota, withIntermediateDirectories: true)
            try JSONEncoder().encode(holds).write(to: file)
        }
        func hold(_ from: Double, _ until: Double) -> [String: Double] {
            let now = Date().timeIntervalSinceReferenceDate
            return ["from": now + from, "until": now + until]
        }
        func many(_ count: Int, _ from: Double, _ until: Double) -> [String: [String: Double]] {
            Dictionary(uniqueKeysWithValues: (0..<count).map { ("pair\($0).users.info", hold(from, until)) })
        }
        Stub.answer { _ in syncAnswer("") }

        // Signed-out pairs leave nothing behind for long.
        try put(many(1_000, -60, -1).merging([
            "live.users.info": hold(-10, 300), "corrected.users.info": hold(5, 300),
            "ahead.users.info": hold(90_000, 90_060), "endless.users.info": hold(-10, 1e9),
        ]) { first, _ in first })
        Cooldowns(key: "a", shared: "new").start("users.info", seconds: 50)
        check(Set(saved().keys) == ["live.users.info", "corrected.users.info", "new.users.info"], "only what can still count: \(saved().count)")
        check((try? FileManager.default.contentsOfDirectory(atPath: TestHooks.quota.path)) == [Cooldowns.sharedFile], "one file")
        check((299...300).contains(Cooldowns(key: "b", shared: "live").remaining("users.info") ?? 0), "another pair's wait is unchanged")
        check(Cooldowns(key: "b", shared: "new").active.map(\.method) == ["users.info"] && Cooldowns(key: "b", shared: "ne").active.isEmpty, "whole keys only")
        check(!FileManager.default.fileExists(atPath: own("a").path), "a shared wait needs no file of its own")
        Cooldowns(key: "b", shared: "new").start("users.info", seconds: 5)
        check((40...50).contains(Cooldowns(key: "a", shared: "new").remaining("users.info") ?? 0), "a shorter wait changes nothing")

        Cooldowns(key: "old").start("users.info", seconds: 90)
        Cooldowns(key: "old", shared: "new").start("users.info", seconds: 70)
        check((60...70).contains(Cooldowns(key: "a", shared: "new").remaining("users.info") ?? 0) && (80...90).contains(Cooldowns(key: "old", shared: "new").remaining("users.info") ?? 0), "an earlier wait of one sign-in does not keep a new one from the others")

        // A full file keeps every live wait. The new one still holds its own sign-in.
        try put(many(Cooldowns.sharedHolds, -10, 300))
        let full = saved()
        Cooldowns(key: "late", shared: "late").start("users.info", seconds: 50)
        check(saved() == full, "nothing live is evicted")
        check((48...50).contains(Cooldowns(key: "late", shared: "late").remaining("users.info") ?? 0) && FileManager.default.fileExists(atPath: own("late").path), "the new wait is not lost")
        check(Cooldowns(key: "late", shared: "late").active.map(\.method) == ["users.info"], "and ends a burst")
        Cooldowns(key: "a", shared: "pair7").start("users.info", seconds: 900)
        check(saved().count == Cooldowns.sharedHolds && (Cooldowns(key: "b", shared: "pair7").remaining("users.info") ?? 0) > 890, "a known wait can grow in a full file")
        try put(many(Cooldowns.sharedHolds, -60, -1))
        Cooldowns(key: "a", shared: "room").start("users.info", seconds: 50)
        check(Set(saved().keys) == ["room.users.info"], "room again once they are over")

        // A damaged file is replaced. Helpers that write at once lose nothing.
        try Data("junk".utf8).write(to: file)
        check(Cooldowns(key: "a", shared: "x").remaining("users.info") == nil, "junk holds nothing")
        DispatchQueue.concurrentPerform(iterations: 16) { index in
            Cooldowns(key: "writer\(index)", shared: "pair\(index % 4)").start("users.info", seconds: [500, 5, 60, 20][index / 4])
        }
        check(saved().count == 4 && (0..<4).allSatisfy { (Cooldowns(key: "b", shared: "pair\($0)").remaining("users.info") ?? 0) > 490 }, "the longest wait of each pair: \(saved())")

        // If the shared file cannot be written, the sign-in remembers the wait itself.
        let held = open(TestHooks.quota.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        check(flock(held, LOCK_EX) == 0, "holds the shared folder")
        Cooldowns(key: "blocked", shared: "blocked").start("users.info", seconds: 50)
        close(held)
        check(saved()["blocked.users.info"] == nil && (Cooldowns(key: "blocked", shared: "blocked").remaining("users.info") ?? 0) > 40, "kept for this sign-in")
    }

    // The most a hint pass can cost, by method. Four hints at most add a read, shared by rooms and threads.
    func pass(rooms hinted: [Int], threads: Int = 0, plan: String) async -> [String: Int] {
        let hits = hinted.map { #"{"channel":{"id":"C\#($0)"},"ts":"300.000000","user":"U2","text":"x"}"# }
            + (0..<threads).map { #"{"channel":{"id":"C1"},"ts":"300.000000","user":"U2","text":"x","permalink":"https://x.slack.com/archives/C1/p1?thread_ts=6\#($0).000000"}"# }
        Stub.answer { call in
            guard call.method == "search.messages" else { return syncAnswer("") }
            return ok(#"{"ok":true,"messages":{"matches":[\#(call.fields["query"] == "to:me" ? "" : hits.joined(separator: ","))]}}"#)
        }
        let rooms = (0..<20).map { #"{"id":"C\#($0)","after":"100.000000","active":""}"# }.joined(separator: ",")
        let known = (0..<3).map { #"{"room":"C1","id":"4\#($0).000000","after":"100.000000"}"# }.joined(separator: ",")
        output = await slack(me, "sync", input: Data(#"{"epoch":"100.000000","hints":true,\#(plan),"rooms":[\#(rooms)],"threads":[\#(known)]}"#.utf8))
        check(output.error.isEmpty && spent(output) == sent(), "attempts match the requests: \(spent(output)) \(sent())")
        return spent(output)
    }
    func cost(_ history: Int, _ replies: Int) -> [String: Int] {
        ["conversations.history": history, "conversations.replies": replies, "search.messages": 2].filter { $0.value > 0 }
    }
    var used = await pass(rooms: [], threads: 6, plan: #""take":8,"historyReads":8,"takeThreads":3"#)
    check(used == cost(8, 7), "a full pass: \(used)")
    used = await pass(rooms: [10, 11, 12, 13, 14], plan: #""take":8,"historyReads":8"#)
    check(used == cost(8, 0), "room hints share the cap: \(used)")
    used = await pass(rooms: [10, 11, 12, 13, 14], plan: #""take":8"#)
    check(used == cost(12, 0), "without a cap they come on top: \(used)")
    used = await pass(rooms: [10, 11], threads: 6, plan: #""take":2,"historyReads":8,"takeThreads":1"#)
    check(used == cost(4, 3), "rooms and threads share four hints: \(used)")
    used = await pass(rooms: [], threads: 6, plan: #""take":8,"historyReads":8,"takeThreads":0"#)
    check(used == cost(8, 4), "hints read threads when none was planned: \(used)")
    used = await pass(rooms: [10, 11], threads: 6, plan: #""take":2,"historyReads":8,"takeThreads":3,"skipThreads":true"#)
    check(used == cost(4, 0), "skipping threads leaves both searches for rooms: \(used)")
    Stub.answer { $0.method == "search.messages" ? refused("missing_scope") : syncAnswer("") }
    output = await slack(me, "sync", input: Data(#"{"epoch":"100.000000","hints":true,"take":1,"rooms":[{"id":"C1","after":"100.000000","active":""}]}"#.utf8))
    check(output.hintsFailed == true && spent(output) == ["conversations.history": 1, "search.messages": 1], "a failed search is not repeated, and counts: \(spent(output))")

    Stub.answer { _ in ok() }
    for slot in 2...4 {
        AccountSlot.$number.withValue(slot) {
            try? FileManager.default.removeItem(at: TestHooks.folder)
            try? FileManager.default.removeItem(atPath: AccountSlot.name(TestHooks.lock))
        }
    }
    TestHooks.keychains = [:]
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
check(query["team"] == nil, "no workspace hint unless asked")
let hinted = OAuth.authorizeURL(clientID: "1.2", team: "TEXAMPLE1", state: "s&t", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
check(hinted?.queryItems == (link?.queryItems ?? []) + [URLQueryItem(name: "team", value: "TEXAMPLE1")], "the hint changes nothing else")
let randoms = try (0..<50).map { _ in try OAuth.randomToken() }
check(Set(randoms).count == 50 && randoms.allSatisfy { $0.count == 43 && $0.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) } }, "verifiers")
check(OAuth.isClientID("12.34") && !OAuth.isClientID("12.34\n") && !OAuth.isClientID("12") && !OAuth.isClientID("a.b"), "client IDs")
func granted(_ json: String) -> Session? { try? JSONDecoder().decode(TokenReply.self, from: Data(json.utf8)).session(clientID: "1.2") }
check(granted(#"{"authed_user":{"access_token":"xoxp-u"},"access_token":"xoxb-b"}"#)?.accessToken == "xoxp-u", "the user token, not the bot's")
for team in ["null", "7", #""T1""#, "[]", "{}", #"{"id":7}"#] {
    check(granted(#"{"team":\#(team),"authed_user":{"access_token":"xoxp-u"}}"#)?.accessToken == "xoxp-u", "an unexpected team is only checked when expected: \(team)")
}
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
    check(output.error == "sign-in cancelled in Slack" && output.errorCode == .signInDenied, "a refusal in the browser may be a pending approval")
    let line = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
    check(line.contains(#""errorCode":"sign_in_denied""#), "the code is in the output")
    check(!String(decoding: try JSONEncoder().encode(Output(error: "x")), as: UTF8.self).contains("errorCode"), "no code, no field")
}

// MARK: Sign-in from a setup message

func signedIn(_ team: String, token: String = "xoxp-invited") -> Stub.Answer {
    ok(#"{"ok":true,"team":\#(team),"authed_user":{"id":"UPRIVATE","access_token":"\#(token)"}}"#)
}
/// The identity, rooms and saved drafts that a failed sign-in must leave alone.
func contents(_ folder: URL) -> [String: Data] {
    let names = FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []
    return Dictionary(uniqueKeysWithValues: names.compactMap { name in
        (try? Data(contentsOf: folder.appendingPathComponent(name))).map { (name, $0) }
    })
}
func roster(_ team: String, _ user: String, name: String = "Harbor") -> (Stub.Call) -> Stub.Answer? {
    { $0.method == "auth.test" ? ok(#"{"ok":true,"team_id":"\#(team)","user_id":"\#(user)","team":"\#(name)"}"#) : ok(#"{"ok":true,"channels":[]}"#) }
}
func revealing(_ output: Output) -> Bool {
    let text = String(decoding: (try? JSONEncoder().encode(output)) ?? Data(), as: UTF8.self)
    return ["xox", "UONE", "UTWO", "UPRIVATE", "cacheID"].contains { text.contains($0) }
}
do {
    try FileManager.default.createDirectory(at: TestHooks.support, withIntermediateDirectories: true)
    TestHooks.keychains = [:]
    try? FileManager.default.removeItem(at: TestHooks.cache)

    // A session that does not say whose it is yet: `list` asks once, and that is enough to describe it.
    try Keychain.save(Session(clientID: "11.22", accessToken: "xoxp-one", cacheID: "one"))
    Stub.answer(roster("TONE1", "UONE"))
    output = await slack("list")
    check(output.slackTeam == "TONE1" && output.slackClient == "11.22" && Stub.methods == ["auth.test", "users.conversations"], "confirmed by this list: \(Stub.methods)")
    let one = output.account ?? ""
    Stub.answer(roster("TONE1", "UONE"))
    output = await slack("--account=" + one, "list", "--refresh")
    check(object(output)["slackTeam"] as? String == "TONE1" && object(output)["slackClient"] as? String == "11.22", "then from the saved confirmation")
    check(Stub.methods == ["users.conversations"] && !revealing(output), "without asking again, or naming the person")
    output = await slack("--account=" + one, "history", "C1")
    check(output.slackTeam == "TONE1" && output.slackClient == "11.22" && !revealing(output), "a read names the quota it used")
    let drafts = await slack("--account=" + one, "state-save", "drafts", "--if-current=empty", text: "{}")
    check(drafts.error.isEmpty, "drafts to protect: \(drafts.error)")

    let keychain = TestHooks.keychains
    let cache = contents(TestHooks.cache)
    let support = contents(TestHooks.support)
    check(!cache.isEmpty && !support.isEmpty, "something to protect")
    func unchanged() -> Bool {
        TestHooks.keychains == keychain && contents(TestHooks.cache) == cache && contents(TestHooks.support) == support
    }

    opened = []
    TestHooks.open = { opened.append($0); browse($0, [(nil, "code=good")]); return true }
    for bad in ["--team=E1", "--team=", "--team=T1&x=1", "TONE1"] {
        Stub.answer { _ in signedIn(#"{"id":"TONE1"}"#) }
        output = await slack("login", "12.34", bad)
        check(!output.error.isEmpty && opened.isEmpty && Stub.calls.isEmpty && unchanged(), "stopped before the browser: \(bad)")
    }

    // A probe, because another sign-in on this Mac may hold the port.
    var portIsFree = true
    do { _ = try CallbackServer() } catch { portIsFree = false }
    if !portIsFree {
        print("SKIPPED setup message sign-in: another sign-in is using localhost:\(OAuth.port)")
    } else {
        // In a free slot, because an occupied one is refused before the browser
        for (team, advice) in [
            (#"{"id":"TTWO2","name":"Other"}"#, "different Slack workspace"), (#"{"id":"TONE12"}"#, "different Slack workspace"),
            ("null", "didn’t say which"), ("{}", "didn’t say which"), (#""TONE1""#, "didn’t say which"), (#"{"id":7}"#, "didn’t say which"),
            (#"{"id":""}"#, "didn’t say which"), (#"{"id":"tone1"}"#, "didn’t say which"), (#"{"id":"EORG1"}"#, "didn’t say which"),
            (#"{"id":"TONE1\n"}"#, "didn’t say which"),
        ] {
            Stub.answer { _ in signedIn(team) }
            output = await slack("--slot=slack:3", "login", "12.34", "--team=TONE1")
            check(output.error.contains(advice) && output.error.contains("Try again"), "advice for \(team): \(output.error)")
            check(Stub.methods == ["oauth.v2.access"] && unchanged(), "nothing saved, cleared or revoked for \(team)")
            check(!["xox", "TTWO2", "Other", "TONE1", "UPRIVATE"].contains { output.error.contains($0) }, "no details from the reply: \(output.error)")
        }
        Stub.answer { _ in ok(#"{"ok":true,"authed_user":{"access_token":"xoxp-invited"}}"#) }
        output = await slack("--slot=slack:3", "login", "12.34", "--team=TONE1")
        check(output.error.contains("didn’t say which") && unchanged(), "no team at all: \(output.error)")
        Stub.answer { _ in signedIn(#"{"id":"TONE1"}"#, token: "xoxb-bot") }
        output = await slack("--slot=slack:3", "login", "12.34", "--team=TONE1")
        check(output.error.contains("user token") && unchanged(), "the right workspace still needs a user token")

        TestHooks.open = { browse($0, [(nil, "error=access_denied")]); return true }
        Stub.answer { _ in ok() }
        output = await slack("--slot=slack:3", "login", "12.34", "--team=TONE1")
        check(!output.error.isEmpty && Stub.calls.isEmpty && unchanged(), "declining an invite changes nothing: \(output.error)")

        // A second workspace, in its own slot.
        opened = []
        TestHooks.open = { opened.append($0); browse($0, [(nil, "code=good")]); return true }
        Stub.answer { _ in signedIn(#"{"id":"TTWO2","name":"Other"}"#, token: "xoxp-two") }
        output = await slack("--slot=slack:2", "login", "33.44", "--team=TTWO2")
        check(Stub.methods == ["oauth.v2.access"] && Stub.calls.first?.fields["client_id"] == "33.44", "the invited client")
        check(output.error.isEmpty, "invited: \(output.error)")
        let occupied = TestHooks.keychains
        // The other window finishes while this browser is open.
        TestHooks.keychains[2] = nil
        Stub.answer { _ in
            TestHooks.keychains[2] = occupied[2]
            return signedIn(#"{"id":"TTWO2","name":"Other"}"#)
        }
        output = await slack("--slot=slack:2", "login", "33.44", "--team=TTWO2")
        check(output.error.contains("Add Slack workspace") && TestHooks.keychains == occupied, "an invitation cannot overwrite a late sign-in: \(output.error)")
        check(Stub.methods == ["oauth.v2.access"], "the refused grant isn't revoked")
        let links = opened.map { url in
            Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        }
        check(links.count == 2 && links.allSatisfy { $0["team"] == "TTWO2" && $0["client_id"] == "33.44" && $0["code_challenge_method"] == "S256" }, "the hint reaches Slack")
        check(Set(links.map { $0["code_challenge"] }).count == 2 && Set(links.map { $0["state"] }).count == 2, "every attempt is fresh")
        check(TestHooks.keychains[1] == keychain[1] && contents(TestHooks.cache) == cache && contents(TestHooks.support) == support, "the first account is untouched")
        // Saved before the browser opens: no browser and no request
        opened = []
        Stub.answer { _ in nil }
        for option in ["--team=TTWO2", "--new"] {
            output = await slack("--slot=slack:2", "login", "55.66", option)
            check(output.error.contains("Add Slack workspace") && opened.isEmpty && Stub.calls.isEmpty, "an occupied slot is refused: \(output.error)")
            check(TestHooks.keychains == occupied && !revealing(output), "and keeps its sign-in")
        }

        // A late sign-in is also safe from an invitation without a workspace, and from a plain login.
        for fresh in [false, true] {
            TestHooks.keychains[2] = nil
            Stub.answer { _ in
                TestHooks.keychains[2] = occupied[2]
                return signedIn(#"{"id":"TTHREE3"}"#)
            }
            if fresh { output = await slack("--slot=slack:2", "login", "55.66", "--new") }
            else { output = await slack("--slot=slack:2", "login", "55.66") }
            check(output.error.contains("Another sign-in") && TestHooks.keychains == occupied && !revealing(output), "the other window's session stays")
            check(Stub.methods == ["oauth.v2.access"], "the refused grant isn't revoked")
        }

        Stub.answer(roster("TTWO2", "UTWO", name: "Other"))
        output = await slack("--slot=slack:2", "list")
        check(output.slackTeam == "TTWO2" && output.slackClient == "33.44" && output.accountName == "Other" && !revealing(output), "the second account describes itself")
        check(Stub.calls.allSatisfy { $0.authorization == "Bearer xoxp-two" }, "with its own token")
        Stub.answer(roster("TONE1", "UONE"))
        output = await slack("list", "--refresh")
        check(output.slackTeam == "TONE1" && output.slackClient == "11.22", "and the first still describes the first")

        // Signing in again to one account, while the browser offers them all
        let sessions = TestHooks.keychains
        let known = contents(TestHooks.cache)
        let state = contents(TestHooks.support)
        let first = try Keychain.load()!
        let again = "--reconnect=" + one
        check(first.account == one && first.state != nil && !known.isEmpty && !state.isEmpty, "something to protect")
        func kept() -> Bool { TestHooks.keychains == sessions && contents(TestHooks.cache) == known && contents(TestHooks.support) == state }
        func identity(_ team: String, _ user: String) -> Stub.Answer { ok(#"{"ok":true,"team_id":"\#(team)","user_id":"\#(user)","team":"Harbor"}"#) }
        /// `meanwhile` happens after Slack named the account and before anything is saved.
        func attempt(_ named: Stub.Answer?, meanwhile: @escaping () -> Void = {}) async -> Output {
            Stub.answer {
                if $0.method == "oauth.v2.access" { return signedIn(#"{"id":"TONE1"}"#, token: "xoxp-again") }
                meanwhile()
                return named
            }
            let output = await slack(again, "login", "11.22")
            check(Stub.calls.map(\.method) == ["oauth.v2.access", "auth.test"] && Stub.calls.last?.authorization == "Bearer xoxp-again", "asks with the new token, and revokes nothing: \(Stub.methods)")
            check(!revealing(output) && !["TONE1", "TTWO2", one].contains { output.error.contains($0) }, "nothing private: \(output.error)")
            return output
        }
        let limited: Stub.Answer = (429, "", ["Retry-After": "30"])
        for (named, advice) in [
            (identity("TONE1", "UTWO"), "different account"), (identity("TTWO2", "UONE"), "different account"),
            (ok(), "couldn’t confirm"), (ok(#"{"ok":true,"team_id":"TONE1"}"#), "couldn’t confirm"), (identity("tone1", "UONE"), "couldn’t confirm"),
            (refused("invalid_auth"), "couldn’t confirm"), (limited, "couldn’t confirm"), ((500, "", [:]), "couldn’t confirm"), (nil, "couldn’t confirm"),
        ] as [(Stub.Answer?, String)] {
            output = await attempt(named)
            check(output.error.contains(advice) && output.accountChanged == nil && output.errorCode == nil, "advice: \(output.error)")
            check(kept(), "session, key, cache and drafts stay after: \(advice)")
        }
        Stub.answer { _ in signedIn(#"{"id":"TONE1"}"#, token: "xoxb-bot") }
        output = await slack(again, "login", "11.22")
        check(output.error.contains("user token") && Stub.methods == ["oauth.v2.access"] && kept(), "no user token: \(output.error)")
        output = await slack("--account=" + one, "state-load")
        check(output.savedDrafts == "{}", "the drafts still open: \(output.error)")

        // The cache may name someone else, but only Slack's answer counts.
        output = await attempt(identity("TONE1", "UONE"))
        let new = try Keychain.load()
        check(output.error.isEmpty && new?.accessToken == "xoxp-again" && new?.account == one && new?.state?.secret == first.state?.secret, "the same account: \(output.error)")
        check(new?.cacheID != first.cacheID && contents(TestHooks.support) == state && TestHooks.keychains[2] == sessions[2], "keeps its drafts, and the other slot")
        output = await slack("--account=" + one, "state-load")
        check(output.savedDrafts == "{}", "and can read them: \(output.error)")
        func restore() throws {
            TestHooks.keychains = sessions
            for (name, data) in state { try data.write(to: TestHooks.support.appendingPathComponent(name)) }
            for (name, data) in known {
                try FileManager.default.createDirectory(at: TestHooks.cache, withIntermediateDirectories: true)
                try data.write(to: TestHooks.cache.appendingPathComponent(name))
            }
        }

        // Changes by another window while the browser is open
        func encoded(_ change: (inout Session) -> Void) throws -> Data {
            var session = first
            change(&session)
            return try JSONEncoder().encode(session)
        }
        let two = accountKey(Identity(team_id: "TTWO2", user_id: "UTWO"))!
        let refreshed = try encoded { $0.accessToken = "xoxp-newer" }
        let other = try encoded { $0.account = two; $0.state = nil; $0.cacheID = "two" }
        let unknown = try encoded { $0.account = nil; $0.cacheID = "unknown" }  // a plain login keeps the key until it is confirmed
        let foreign = try encoded { $0.account = nil; $0.state?.account = two }
        let key = String(decoding: try JSONEncoder().encode(first.state), as: UTF8.self)
        let damaged = Data(#"{"accessToken":7,"state":\#(key)}"#.utf8)
        let theirs = Data(#"{"account":"\#(two)","accessToken":7}"#.utf8)
        for (now, allowed) in [(refreshed, true), (damaged, true), (Data("junk".utf8), true), (nil, true), (other, false), (unknown, false), (foreign, false), (theirs, false)] as [(Data?, Bool)] {
            try restore()
            output = await attempt(identity("TONE1", "UONE")) { TestHooks.keychains[1] = now }
            let name = now == refreshed ? "refreshed" : now == damaged ? "damaged" : now == other ? "other" : now == unknown ? "unknown" : now == foreign ? "foreign" : now == theirs ? "theirs" : "junk or signed out"
            check(output.error.isEmpty == allowed, "meanwhile \(name): \(output.error)")
            if allowed {
                check(try Keychain.load()?.accessToken == "xoxp-again", "recovers from \(name)")
                if now == refreshed || now == damaged { check(try Keychain.load()?.state?.secret == first.state?.secret && contents(TestHooks.support) == state, "with its drafts: \(name)") }
            } else {
                check(output.error.contains("Another sign-in") && TestHooks.keychains[1] == now && contents(TestHooks.support) == state && contents(TestHooks.cache) == known, "leaves \(name) alone")
            }
        }
        // Already someone else's: no browser and no request
        for now in [other, foreign, theirs] {
            try restore()
            TestHooks.keychains[1] = now
            opened = []
            Stub.answer { _ in nil }
            output = await slack(again, "login", "11.22")
            check(output.error.contains("Another sign-in") && opened.isEmpty && Stub.calls.isEmpty && TestHooks.keychains[1] == now && !revealing(output), "occupied: \(output.error)")
        }
        // An unnamed session that was there from the start, from an earlier version, can be replaced.
        try restore()
        TestHooks.keychains[1] = unknown
        output = await attempt(identity("TONE1", "UONE")) { TestHooks.keychains[1] = try? encoded { $0.account = nil; $0.cacheID = "unknown"; $0.accessToken = "xoxp-newer" } }
        check(try output.error.isEmpty && Keychain.load()?.state?.secret == first.state?.secret, "an unnamed session is recovered, also after a refresh: \(output.error)")
        try restore()
    }

    // The Client ID survives a token refresh, and never comes without a confirmed account.
    var expired = try Keychain.load()!
    expired.refreshToken = "xoxe-1"
    expired.expiresAt = Date(timeIntervalSinceNow: 10)
    try Keychain.save(expired)
    Stub.answer { $0.method == "oauth.v2.access" ? ok(renewed) : roster("TONE1", "UONE")($0) }
    output = await slack("list", "--refresh")
    check(output.slackTeam == "TONE1" && output.slackClient == "11.22" && Stub.methods.contains("oauth.v2.access"), "after a refresh")
    for answer in [ok(), refused("fatal_error"), nil] as [Stub.Answer?] {
        try Keychain.save(Session(clientID: "11.22", accessToken: "xoxp-unknown", cacheID: "unknown"))
        Stub.answer { $0.method == "auth.test" ? answer : ok(#"{"ok":true,"channels":[]}"#) }
        output = await slack("list")
        check(object(output)["slackTeam"] == nil && object(output)["slackClient"] == nil, "nothing about an unconfirmed session")
    }
    try Keychain.save(Session(clientID: "not an ID", accessToken: "xoxp-odd", cacheID: "odd"))
    Stub.answer(roster("TONE1", "UONE"))
    output = await slack("list")
    check(output.slackTeam == "TONE1" && object(output)["slackClient"] == nil, "a damaged Client ID is left out")
    try Keychain.save(Session(clientID: "11.22", accessToken: "xoxp-org", cacheID: "org"))
    Stub.answer(roster("EORG1", "UONE"))
    output = await slack("list")
    check(output.account != nil && object(output)["slackTeam"] == nil && object(output)["slackClient"] == nil, "an organization is not a workspace")

    // A token from a terminal does not say which app it came from, even beside a saved session.
    try Keychain.save(Session(clientID: "11.22", accessToken: "xoxp-one", cacheID: "one", account: one))
    setenv("SLACK_TOKEN", "xoxp-terminal", 1)
    for arguments in [["list"], ["--account=" + one, "list", "--refresh"]] {
        Stub.answer(roster("TONE1", "UONE"))
        output = await run(arguments)
        check(output.slackTeam == "TONE1" && object(output)["slackClient"] == nil && !revealing(output), "no Client ID for SLACK_TOKEN")
    }
    unsetenv("SLACK_TOKEN")

    TestHooks.keychains = [:]
    AccountSlot.$number.withValue(2) {
        try? FileManager.default.removeItem(at: TestHooks.folder)
        try? FileManager.default.removeItem(atPath: AccountSlot.name(TestHooks.lock))
    }
    try? FileManager.default.removeItem(at: TestHooks.support)
}

do {
    _ = try CallbackServer().waitForCode(state: "s", timeout: 0)
    check(false, "a sign-in runs out of time")
} catch {
    let late = Output(failure: error)
    check(late.error == "sign-in timed out; run `slack login` to try again" && late.errorCode == .signInTimeout, "timeout: \(late.error)")
}
let closed = Output(failure: SlackError.usage("sign-in cancelled"))
check(closed.errorCode == nil, "closing the dialog is only a cancellation")
TestHooks.keychain = nil
output = await slack("list")
check(output.error == "not signed in; run `slack login`" && output.errorCode == .signedOut, "signed out: \(output.error)")
TestHooks.keychain = Data("{".utf8)
output = await slack("unlock")
check(output.error.contains("unreadable; run `slack logout`") && output.errorCode == .signedOut, "unreadable: \(output.error)")

try Keychain.save(session(expiresIn: 3_600))
Stub.answer { $0.method == "conversations.history" ? refused("missing_scope") : ok(syncMe) }
output = await slack("history", "C1")
check(output.error.contains("missing_scope") && output.errorCode == .permissionMissing, "history without a permission: \(output.error)")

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
try? FileManager.default.removeItem(at: TestHooks.quota)
try? FileManager.default.removeItem(atPath: TestHooks.lock)
print(failures == 0 ? "all \(passes) checks passed in \(String(format: "%.1f", -started.timeIntervalSinceNow))s" : "\(failures) failed, \(passes) passed")
exit(failures == 0 ? 0 : 1)
#endif
