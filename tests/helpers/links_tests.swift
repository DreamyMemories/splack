// Offline tests for link previews. HTTP, the Keychain and the key prompt are stand-ins, so nothing here can
// reach GitHub, Linear or a saved key.
//
// Run with sh scripts/test-helpers.sh.

#if LINKS_TESTS
enum TestHooks {
    nonisolated(unsafe) static var protocols: [AnyClass] = []
    nonisolated(unsafe) static var keychain: [Service: String] = [:]
    nonisolated(unsafe) static var locked = false
    nonisolated(unsafe) static var typed: String?
}

final class Stub: URLProtocol, @unchecked Sendable {
    struct Call { var url: String; var authorization: String?; var headers: [String: String]; var body: String }
    typealias Answer = (status: Int, json: String, headers: [String: String])
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [Call] = []
    nonisolated(unsafe) private static var handler: (Call) -> Answer? = { _ in nil }

    static var calls: [Call] { lock.withLock { recorded } }
    /// Returning nil simulates a dropped connection.
    static func answer(_ new: @escaping (Call) -> Answer?) { lock.withLock { recorded = []; handler = new } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let call = Call(
            url: request.url!.absoluteString, authorization: request.value(forHTTPHeaderField: "Authorization"),
            headers: request.allHTTPHeaderFields ?? [:], body: String(decoding: body, as: UTF8.self))
        guard let answer = Self.lock.withLock({ Self.recorded.append(call); return Self.handler(call) }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!
        if (300..<400).contains(answer.status), let target = answer.headers["Location"].flatMap(URL.init) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

var failures = 0
func check(_ passed: Bool, _ name: @autoclosure () -> String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name())") }
}
func ok(_ json: String) -> Stub.Answer { (200, json, [:]) }

func links(_ arguments: String..., input: String = "") async -> Output {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("links-tests-\(UUID().uuidString)")
    try! Data(input.utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let descriptor = open(file.path, O_RDONLY)
    dup2(descriptor, 0)
    close(descriptor)
    return await run(arguments)
}

TestHooks.protocols = [Stub.self]
let githubToken = "github_pat_" + String(repeating: "a", count: 40)
let linearToken = "lin_api_" + String(repeating: "b", count: 40)
let pullLink = "https://github.com/Harbor/lens.kit/pull/128"
let linearLink = "https://linear.app/harbor/issue/eng-42/keep-the-lens"
let sha = String(repeating: "0a", count: 20)
// Decoys. The helper must never look at these.
setenv("GITHUB_TOKEN", "ghp_environmentenvironment", 1)
setenv("GH_TOKEN", "ghp_environmentenvironment", 1)
setenv("LINEAR_API_KEY", "lin_api_environmentenvironment", 1)

// MARK: Links

check(Link(pullLink) == .github(owner: "Harbor", repo: "lens.kit", number: 128, pull: true), "pull")
for tail in ["/files", "/commits/abc", "?w=1", "#discussion_r1", "/files?a=b#c", "/"] {
    check(Link(pullLink + tail) == Link(pullLink), "tail \(tail)")
}
check(Link("https://github.com/a/b/issues/7") == .github(owner: "a", repo: "b", number: 7, pull: false), "issue")
check(Link(linearLink) == .linear(workspace: "harbor", issue: "ENG-42"), "linear")
check(Link("https://linear.app/Harbor/issue/ENG-42") == Link(linearLink), "without a slug")
for bad in [
    "", "github.com/a/b/pull/1", "http://github.com/a/b/pull/1", "HTTPS://github.com/a/b/pull/1",
    "https://github.com.evil.example/a/b/pull/1", "https://github.com@evil.example/a/b/pull/1",
    "https://user@github.com/a/b/pull/1", "https://github.com:8443/a/b/pull/1", "https://www.github.com/a/b/pull/1",
    "https://api.github.com/a/b/pull/1", "https://gist.github.com/a/b/pull/1", "https://evil.example/https://github.com/a/b/pull/1",
    "https://github.com/a/b", "https://github.com/a/b/pull/", "https://github.com/a/b/pull/0", "https://github.com/a/b/pull/01",
    "https://github.com/a/b/pull/1a", "https://github.com/a/b/pull/-1", "https://github.com/a/b/pull/12345678901",
    "https://github.com/a/../pull/1", "https://github.com/a/./pull/1", "https://github.com/a/b%2F..%2Fc/pull/1",
    "https://github.com//b/pull/1", "https://github.com/-a/b/pull/1", "https://github.com/a/b/tree/1", "https://github.com/a/b?/pull/1",
    "https://github.com/a/b/pull/1\nhttps://github.com/a/b/pull/2", "https://github.com/a/b/pull/١",
    "https://linear.app/harbor/project/ENG-42", "https://linear.app/harbor/issue/42", "https://linear.app/harbor/issue/ENG-",
    "https://linear.app/harbor/issue/ENG-4-2", "https://linear.app/har\"bor/issue/ENG-4", "https://linear.app.evil.example/harbor/issue/ENG-4",
    "https://github.com/a/b/pull/1?" + String(repeating: "x", count: 2048),
] {
    check(Link(bad) == nil, "accepted \(bad.prefix(80))")
    Stub.answer { _ in ok("{}") }
    let output = await links("card", input: bad)
    check(output.error == "usage" && output.card == nil && Stub.calls.isEmpty, "requested \(bad.prefix(80))")
}
for arguments in [[], ["bogus"], ["card", pullLink], ["login"], ["login", "gitlab"], ["logout"], ["unlock", "linear", "x"]] {
    check((try? Command(arguments)) == nil, "accepted \(arguments)")
}

// MARK: GitHub

func pull(_ extra: String = #""state":"open","draft":false,"merged":false"#, title: String = "Keep the lens steady", sha: String = sha) -> String {
    #"{"number":128,"title":"\#(title)","user":{"login":"maya"},"head":{"ref":"steady-lens","sha":"\#(sha)"},"base":{"ref":"main","sha":"x"},\#(extra)}"#
}
func github(
    pull body: String = pull(), runs: Stub.Answer? = ok(#"{"total_count":1,"check_runs":[{"status":"completed","conclusion":"success"}]}"#),
    status: Stub.Answer? = ok(#"{"state":"pending","total_count":0}"#)
) -> (Stub.Call) -> Stub.Answer? {
    { call in
        if call.url.contains("/check-runs") { return runs }
        if call.url.contains("/status") { return status }
        return ok(body)
    }
}

Stub.answer(github())
var output = await links("card", input: pullLink + "/files?private=query\n")
check(output.error.isEmpty && !output.signed, "public without a key: \(output)")
check(output.card == Card(
    kind: "pull", key: "#128", place: "Harbor/lens.kit", title: "Keep the lens steady", status: "Open", tone: "open",
    person: "maya", branch: "steady-lens → main", checks: "passing"), "\(String(describing: output.card))")
check(Stub.calls.first?.url == "https://api.github.com/repos/Harbor/lens.kit/pulls/128", "only the parsed IDs are sent")
check(Set(Stub.calls.map(\.url)) == [
    "https://api.github.com/repos/Harbor/lens.kit/pulls/128",
    "https://api.github.com/repos/Harbor/lens.kit/commits/\(sha)/check-runs?filter=latest&per_page=100",
    "https://api.github.com/repos/Harbor/lens.kit/commits/\(sha)/status?per_page=1",
], "\(Stub.calls.map(\.url))")
check(Stub.calls.allSatisfy { $0.authorization == nil && $0.headers["X-GitHub-Api-Version"] == "2026-03-10" }, "environment keys are ignored")

TestHooks.keychain = [.github: githubToken, .linear: linearToken]
Stub.answer(github())
output = await links("card", input: pullLink)
check(output.signed && Stub.calls.count == 3 && Stub.calls.allSatisfy { $0.authorization == "Bearer " + githubToken }, "own key")

let run1 = #"{"status":"completed","conclusion":"success"}"#
for (runs, status, expected) in [
    (ok(#"{"total_count":0,"check_runs":[]}"#), ok(#"{"state":"pending","total_count":0}"#), ""),
    (ok(#"{"total_count":0,"check_runs":[]}"#), ok(#"{"state":"success","total_count":2}"#), "passing"),
    (ok(#"{"total_count":0,"check_runs":[]}"#), ok(#"{"state":"pending","total_count":2}"#), "pending"),
    (ok(#"{"total_count":2,"check_runs":[\#(run1),{"status":"in_progress","conclusion":null}]}"#), ok(#"{"state":"success","total_count":1}"#), "pending"),
    (ok(#"{"total_count":2,"check_runs":[{"status":"queued"},{"status":"completed","conclusion":"timed_out"}]}"#), ok(#"{"state":"success","total_count":1}"#), "failing"),
    (ok(#"{"total_count":2,"check_runs":[\#(run1),{"status":"completed","conclusion":"skipped"}]}"#), ok(#"{"state":"error","total_count":1}"#), "failing"),
    (ok(#"{"total_count":101,"check_runs":[\#(run1)]}"#), ok(#"{"state":"success","total_count":1}"#), ""),
    ((403, #"{"message":"Resource not accessible by personal access token"}"#, [:]), ok(#"{"state":"success","total_count":1}"#), ""),
    ((403, "{}", [:]), ok(#"{"state":"failure","total_count":1}"#), "failing"),
    (nil, nil, ""),
] as [(Stub.Answer?, Stub.Answer?, String)] {
    Stub.answer(github(runs: runs, status: status))
    output = await links("card", input: pullLink)
    check(output.error.isEmpty && output.card?.checks == expected, "checks \(expected): \(String(describing: output.card))")
}
for (extra, status, tone, calls) in [
    (#""state":"open","draft":true"#, "Draft", "idle", 3), (#""state":"closed","merged":true"#, "Merged", "done", 1),
    (#""state":"closed","merged":false"#, "Closed", "closed", 1),
] {
    Stub.answer(github(pull: pull(extra)))
    output = await links("card", input: pullLink)
    check(output.card?.status == status && output.card?.tone == tone && Stub.calls.count == calls, "\(status) \(Stub.calls.count)")
}
Stub.answer(github(pull: pull(sha: "../../user")))
output = await links("card", input: pullLink)
check(output.card?.checks == "" && Stub.calls.count == 1, "a bad commit ID is not put in an address")
Stub.answer(github(pull: pull(title: #"a\u202Eb\n\tc\u0000 👩‍💻 "# + String(repeating: "x", count: 900))))
output = await links("card", input: pullLink)
check(output.card?.title.hasPrefix("ab c 👩‍💻 x") == true && output.card?.title.count == 300, "\(output.card?.title.prefix(20) ?? "")")

let issueLink = "https://github.com/Harbor/lens.kit/issues/128"
for (extra, status) in [
    (#""state":"open""#, "Open"), (#""state":"closed","state_reason":"completed""#, "Closed"),
    (#""state":"closed","state_reason":"not_planned""#, "Not planned"), (#""state":"closed","state_reason":null"#, "Closed"),
] {
    Stub.answer { _ in ok(#"{"number":128,"title":"Blur","user":null,\#(extra)}"#) }
    output = await links("card", input: issueLink)
    check(output.card?.status == status && output.card?.kind == "issue" && output.card?.person == "" && Stub.calls.count == 1, status)
}
Stub.answer { call in
    call.url.contains("/issues/") ? ok(#"{"number":128,"title":"x","state":"open","pull_request":{"url":"y"}}"#) : github()(call)
}
output = await links("card", input: issueLink)
check(output.card?.kind == "pull" && output.card?.checks == "passing", "an issue address of a pull request")

let soon = String(Int(Date().timeIntervalSince1970) + 600)
for (answer, code, wait) in [
    ((401, "{}", [:]), "rejected", 0...0), ((404, "{}", [:]), "missing", 0...0), ((410, "{}", [:]), "missing", 0...0),
    ((403, "{}", [:]), "forbidden", 0...0), ((500, "{}", [:]), "service", 0...0), ((200, "<html>", [:]), "service", 0...0),
    ((200, #"{"number":9}"#, [:]), "service", 0...0),
    ((403, "{}", ["x-ratelimit-remaining": "0", "x-ratelimit-reset": soon]), "limited", 590...601),
    ((429, "{}", ["Retry-After": "30"]), "limited", 30...30), ((429, "{}", ["Retry-After": "999999"]), "limited", 3600...3600),
    ((403, #"{"message":"You have exceeded a secondary rate limit"}"#, [:]), "limited", 60...60), (nil, "network", 0...0),
] as [(Stub.Answer?, String, ClosedRange<Int>)] {
    Stub.answer { _ in answer }
    output = await links("card", input: pullLink)
    check(output.error == code && wait.contains(output.wait) && output.card == nil && Stub.calls.count == 1, "\(code): \(output)")
}
Stub.answer { call in
    call.url.hasPrefix("https://api.github.com/repos/") ? (301, "{}", ["Location": "https://evil.example/collect"]) : ok(pull())
}
output = await links("card", input: pullLink)
check(output.error == "moved" && Stub.calls.count == 1, "a redirect is not followed: \(Stub.calls.map(\.url))")
Stub.answer { _ in ok(String(repeating: " ", count: Limit.responseBytes + 1)) }
output = await links("card", input: pullLink)
check(output.error == "service", "an endless reply is dropped")

// MARK: Linear

func linear(_ issue: String, workspace: String = "harbor") -> (Stub.Call) -> Stub.Answer? {
    { call in
        call.body.contains("query Issue(") ? ok(#"{"data":{"organization":{"urlKey":"\#(workspace)"},"issue":\#(issue)}}"#)
            : ok(#"{"data":{"organization":{"urlKey":"\#(workspace)","previousUrlKeys":["old-harbor"]}}}"#)
    }
}
func issue(_ type: String = "started", priority: Int = 2, assignee: String = #"{"displayName":"jon"}"#, id: String = "ENG-42") -> String {
    #"{"identifier":"\#(id)","title":"Blur","priority":\#(priority),"priorityLabel":"High","state":{"name":"In Review","type":"\#(type)"},"assignee":\#(assignee)}"#
}
Stub.answer(linear(issue()))
output = await links("card", input: linearLink)
check(output.card == Card(
    kind: "issue", key: "ENG-42", place: "harbor", title: "Blur", status: "In Review", tone: "active", person: "jon", priority: "High"),
    "\(output)")
check(Stub.calls.count == 2 && Stub.calls.allSatisfy { $0.url == "https://api.linear.app/graphql" && $0.authorization == linearToken }, "Linear host")
check(!Stub.calls.contains { $0.body.contains("keep-the-lens") } && Stub.calls[1].body.contains(#""id":"ENG-42""#), "the title in the address stays here")
for (type, tone) in [("backlog", "idle"), ("unstarted", "open"), ("completed", "done"), ("canceled", "closed"), ("new kind", "idle")] {
    Stub.answer(linear(issue(type, priority: 0, assignee: "null")))
    output = await links("card", input: linearLink)
    check(output.card?.tone == tone && output.card?.priority == "" && output.card?.person == "", type)
}
Stub.answer(linear(issue(id: "OPS-7")))
output = await links("card", input: "https://linear.app/old-harbor/issue/ENG-42")
check(output.card?.key == "OPS-7", "a renamed workspace and a moved issue")
Stub.answer(linear(issue()))
output = await links("card", input: "https://linear.app/elsewhere/issue/ENG-42")
check(output.error == "workspace" && output.card == nil && Stub.calls.count == 1, "the same ID in another workspace: \(output)")
for (answer, code) in [
    ((200, #"{"data":null,"errors":[{"message":"Entity not found: Issue"}]}"#, [:]), "missing"),
    ((400, #"{"errors":[{"message":"x","extensions":{"code":"RATELIMITED"}}]}"#, [:]), "limited"),
    ((429, "", ["Retry-After": "12"]), "limited"), ((401, "{}", [:]), "rejected"),
    ((400, #"{"errors":[{"message":"x","extensions":{"code":"AUTHENTICATION_ERROR"}}]}"#, [:]), "rejected"),
    ((200, #"{"errors":[{"message":"odd"}]}"#, [:]), "service"), ((302, "", ["Location": "https://evil.example/"]), "moved"),
    (nil, "network"),
] as [(Stub.Answer?, String)] {
    Stub.answer { _ in answer }
    output = await links("card", input: linearLink)
    check(output.error == code && output.card == nil && Stub.calls.count == 1 && (code == "limited") == (output.wait > 0), "\(code): \(output)")
}

// MARK: Keys

TestHooks.keychain = [:]
Stub.answer { _ in ok("{}") }
output = await links("card", input: linearLink)
check(output.error == "connect" && !output.signed && Stub.calls.isEmpty, "Linear needs a key")
output = await links("login", "github")
check(output.error == "cancelled" && Stub.calls.isEmpty, "cancelled")
for (service, wrong) in [("github", linearToken), ("linear", githubToken), ("github", ""), ("github", githubToken + "\nX: y"), ("linear", "lin_api_x")] {
    TestHooks.typed = wrong
    output = await links("login", service)
    check(output.error == "token" && Stub.calls.isEmpty && TestHooks.keychain.isEmpty, "a wrong key is not sent anywhere")
}
TestHooks.keychain = [.github: "previous"]
TestHooks.typed = "  \(githubToken)\n"
Stub.answer { _ in (401, "{}", [:]) }
output = await links("login", "github")
check(output.error == "rejected" && TestHooks.keychain[.github] == "previous", "a refused key changes nothing")
Stub.answer { _ in ok(#"{"login":"maya"}"#) }
output = await links("login", "github")
check(output.signed && output.name == "maya" && TestHooks.keychain[.github] == githubToken, "\(output)")
check(Stub.calls.map(\.url) == ["https://api.github.com/user"] && Stub.calls[0].authorization == "Bearer " + githubToken, "verified once")
TestHooks.typed = linearToken
Stub.answer { _ in ok(#"{"data":{"viewer":{"displayName":"maya"},"organization":{"name":"Harbor","urlKey":"harbor"}}}"#) }
output = await links("login", "linear")
check(output.name == "maya, Harbor" && TestHooks.keychain[.linear] == linearToken, "\(output)")
let printed = String(decoding: try! JSONEncoder().encode(output), as: UTF8.self)
check(!printed.contains(linearToken), "the key is never printed")

TestHooks.locked = true
Stub.answer(github())
output = await links("card", input: pullLink)
check(output.error == "keychain" && output.signed && Stub.calls.isEmpty, "a locked key does not fall back to an anonymous request")
output = await links("unlock", "github")
check(output.error.isEmpty && output.signed && Stub.calls.isEmpty, "unlock")
TestHooks.locked = false
output = await links("logout", "github")
check(output.error.isEmpty && !output.signed && TestHooks.keychain == [.linear: linearToken], "logout removes one key")

let shortcuts = await MainActor.run {
    let prompt = TokenPrompt(.github)
    check(prompt.alert.accessoryView === prompt.field && prompt.alert.buttons.count == 2, "prompt")
    return TokenPrompt.menu().items[0].submenu?.items.map(\.keyEquivalent) ?? []
}
check(shortcuts.contains("v") && !shortcuts.contains("c"), "paste works and the key cannot be copied out")

print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
