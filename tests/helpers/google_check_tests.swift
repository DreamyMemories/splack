// Offline tests for `google check`. HTTP and the Keychain are stand-ins, so no account is read or changed.
//
// Run with sh scripts/test-helpers.sh.

#if GOOGLE_TESTS
final class Stub: URLProtocol, @unchecked Sendable {
    struct Call { var url: URLComponents; var method: String; var authorization: String?; var body: String }
    typealias Answer = (status: Int, json: String)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [Call] = []
    nonisolated(unsafe) private static var token: Answer?
    nonisolated(unsafe) private static var spaces: Answer?

    static var calls: [Call] { lock.withLock { recorded } }
    /// nil drops the connection.
    static func answer(token: Answer?, spaces: Answer?) {
        lock.withLock { recorded = []; self.token = token; self.spaces = spaces }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let call = Call(
            url: URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!, method: request.httpMethod!,
            authorization: request.value(forHTTPHeaderField: "Authorization"), body: String(decoding: body, as: UTF8.self))
        let answer = Self.lock.withLock {
            Self.recorded.append(call)
            return call.url.host == "oauth2.googleapis.com" ? Self.token : Self.spaces
        }
        guard let answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name)") }
}
func key(_ user: String) -> String { accountKey("users/\(user)")! }
func put(_ slot: Int, _ user: String, _ token: String) throws {
    let session = Session(
        client: Installed(client_id: "client-\(user)", client_secret: "secret-\(user)"), me: "users/\(user)", accessToken: token,
        refreshToken: "refresh-\(token)", expiresAt: Date(timeIntervalSinceNow: 3_600), readState: true,
        domain: "private.example", state: SavedState.Key(account: key(user)))
    TestHooks.keychains[slot] = try JSONEncoder().encode(session)
}
func saved(_ slot: Int) -> Session? { TestHooks.keychains[slot].flatMap { try? JSONDecoder().decode(Session.self, from: $0) } }
func line(_ output: Output) throws -> String { String(decoding: try encode(output), as: UTF8.self) }

try FileManager.default.createDirectory(at: TestHooks.support, withIntermediateDirectories: true)
TestHooks.protocols = [Stub.self]
let second = "--slot=google:2"
let renewed: Stub.Answer = (200, #"{"access_token":"new","expires_in":3600}"#)
let empty: Stub.Answer = (200, "{}")

// The clicked slot is used with its own client and token, and the other one is left alone.
for (slot, prefix, user) in [(1, [], "1"), (2, [second], "2")] as [(Int, [String], String)] {
    try put(1, "1", "one")
    try put(2, "2", "two")
    let before = TestHooks.keychains
    Stub.answer(token: renewed, spaces: (200, #"{"spaces":[{"spaceType":"SPACE","name":"spaces/PRIVATE","displayName":"Private"}]}"#))
    let output = await run(prefix + ["--account=" + key(user), "check"])
    check(output.error.isEmpty && output.check == "ok" && output.account == key(user), "slot \(slot): \(output.error)")
    let calls = Stub.calls
    check(calls.map(\.method) == ["POST", "GET"] && calls.map(\.url.path) == ["/token", "/v1/spaces"], "one refresh and one read: \(calls.map(\.url.path))")
    check(calls[0].body.contains("client_id=client-\(user)&") && calls[0].body.contains("grant_type=refresh_token")
        && calls[0].authorization == nil, "the slot's own client")
    let query = Dictionary(uniqueKeysWithValues: (calls[1].url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    check(query == ["pageSize": "1", "fields": "spaces(spaceType)"] && calls[1].authorization == "Bearer new", "query \(query)")
    let old = try JSONDecoder().decode(Session.self, from: before[slot]!)
    check(saved(slot)?.accessToken == "new" && saved(slot)?.refreshToken == old.refreshToken && saved(slot)?.client == old.client
        && saved(slot)?.me == old.me && saved(slot)?.state?.secret == old.state?.secret, "only the access token is new")
    check(TestHooks.keychains[3 - slot] == before[3 - slot], "the other slot is untouched")
    let object = try JSONSerialization.jsonObject(with: encode(output)) as! [String: Any]
    check(Set(object.keys) == ["account", "check", "error", "messages", "rooms"] && (object["rooms"] as! [Any]).isEmpty
        && (object["messages"] as! [Any]).isEmpty, "envelope \(object.keys.sorted())")
    let text = try line(output)
    check(!text.contains("PRIVATE") && !text.contains("Private") && !text.contains("private.example"), "no names or IDs: \(text)")
}

// No conversations is a good answer.
for json in ["{}", #"{"spaces":[]}"#, #"{"spaces":[{}]}"#] {
    try put(1, "1", "one")
    Stub.answer(token: renewed, spaces: (200, json))
    let output = await run(["--account=" + key("1"), "check"])
    check(output.check == "ok" && output.error.isEmpty, "a short list \(json)")
}

// The pinned account is confirmed before anything is sent.
try put(1, "1", "one")
try put(2, "2", "two")
var before = TestHooks.keychains
for arguments in [["check"], [second, "check"], ["--account=" + key("2"), "check"], [second, "--account=" + key("1"), "check"]] {
    Stub.answer(token: renewed, spaces: empty)
    let output = await run(arguments)
    check(output.accountChanged == true && output.check == nil && Stub.calls.isEmpty && TestHooks.keychains == before, "another account is refused")
}
for arguments in [["check", "x"], ["check", "--refresh"]] {
    Stub.answer(token: renewed, spaces: empty)
    let output = await run(arguments)
    check(output.error.contains("usage") && Stub.calls.isEmpty, "check takes no arguments")
}
check(!KeychainPolicy.interactive(["check"]), "check never opens a Keychain prompt")

// Failures. Every answer repeats a secret where Google puts its own words, and none of it comes out.
let secret = "ya29.SECRET"
func oauth(_ code: String, _ description: String = "SECRET") -> String { #"{"error":"\#(code)","error_description":"\#(description)"}"# }
func chat(_ status: String, _ reason: String? = nil) -> String {
    let details = reason.map { #","details":[{"reason":"\#($0)","domain":"SECRET"}]"# } ?? ""
    return #"{"error":{"code":403,"message":"SECRET","status":"\#(status)"\#(details)}}"#
}
let refusals: [(Stub.Answer?, String)] = [
    ((400, oauth("invalid_grant")), "signed_out"),
    ((401, oauth("invalid_client")), "client_refused"),
    ((401, oauth("deleted_client")), "client_refused"),
    ((400, oauth("invalid_request", "client_secret is missing.")), "client_refused"),
    ((400, oauth("client_user_mismatch")), "client_user_mismatch"),
    ((400, oauth("admin_policy_enforced")), "admin_policy"),
    ((403, oauth("org_internal")), "org_internal"),
    ((400, oauth("org_internal")), "org_internal"),
    ((403, oauth("access_denied")), "access_denied"),
    ((400, oauth("access_denied")), "access_denied"),
    ((404, chat("NOT_FOUND")), "failed"),  // only the list says anything about Chat
    ((400, oauth(secret)), "failed"),
    ((429, "SECRET"), "rate_limited"),
    ((503, "SECRET"), "unavailable"),
    ((200, #"{"access_token":""}"#), "bad_response"),
    ((200, "{}"), "bad_response"),
    ((200, oauth("SECRET")), "bad_response"),
    ((200, "<html>SECRET</html>"), "bad_response"),
    (nil, "network"),
]
for (answer, expected) in refusals {
    try put(1, "1", "one")
    before = TestHooks.keychains
    Stub.answer(token: answer, spaces: empty)
    let output = await run(["--account=" + key("1"), "check"])
    let text = try line(output)
    check(output.check == expected && output.error == "connection check failed: \(expected)" && output.account == key("1"), "\(expected): \(text)")
    check(!text.contains("SECRET") && !text.contains("refresh-"), "nothing from Google: \(text)")
    check(Stub.calls.count == 1 && TestHooks.keychains == before, "a refused refresh leaves the session as it was")
}
let problems: [(Stub.Answer?, String)] = [
    ((403, chat("PERMISSION_DENIED", "SERVICE_DISABLED")), "service_disabled"),
    ((403, chat("PERMISSION_DENIED", "ACCESS_TOKEN_SCOPE_INSUFFICIENT")), "missing_scope"),
    ((403, chat("PERMISSION_DENIED")), "denied"),
    ((403, chat("PERMISSION_DENIED", secret)), "denied"),
    ((403, "SECRET"), "denied"),
    ((401, chat("UNAUTHENTICATED")), "signed_out"),
    ((429, chat("RESOURCE_EXHAUSTED")), "rate_limited"),
    ((500, chat("INTERNAL")), "unavailable"),
    ((404, chat("NOT_FOUND")), "chat_not_found"),
    ((404, chat("NOT_FOUND", secret)), "chat_not_found"),
    ((404, chat("NOT_FOUND", "SERVICE_DISABLED")), "service_disabled"),
    ((404, "SECRET"), "failed"),  // not in Google's own form
    ((400, chat("org_internal")), "failed"),  // OAuth's words mean nothing here
    ((400, chat("access_denied")), "failed"),
    ((302, "SECRET"), "failed"),
    ((200, "<html>SECRET</html>"), "bad_response"),
    ((200, ""), "bad_response"),
    ((200, "null"), "bad_response"),
    ((200, "[]"), "bad_response"),
    ((200, chat("PERMISSION_DENIED")), "bad_response"),
    ((200, oauth("SECRET")), "bad_response"),
    ((200, #"{"spaces":[],"error":"SECRET"}"#), "bad_response"),
    ((200, #"{"SECRET":"SECRET"}"#), "bad_response"),
    ((200, #"{"spaces":null}"#), "bad_response"),
    ((200, #"{"spaces":"SECRET"}"#), "bad_response"),
    ((200, #"{"spaces":["SECRET"]}"#), "bad_response"),
    (nil, "network"),
]
for (answer, expected) in problems {
    try put(1, "1", "one")
    Stub.answer(token: renewed, spaces: answer)
    let output = await run(["--account=" + key("1"), "check"])
    let text = try line(output)
    check(output.check == expected && output.error == "connection check failed: \(expected)" && output.account == key("1")
        && !text.contains("SECRET"), "\(expected): \(text)")
    check(Stub.calls.count == 2 && saved(1)?.accessToken == "new" && saved(1)?.refreshToken == "refresh-one", "the refreshed session is kept, and nothing is retried")
}

// Without a session, or with one that cannot be read, nothing is sent or removed.
TestHooks.keychains = [2: Data("SECRET".utf8)]
before = TestHooks.keychains
for (arguments, expected) in [(["--account=" + key("1"), "check"], "signed_out"), ([second, "--account=" + key("2"), "check"], "signed_out")] {
    Stub.answer(token: renewed, spaces: empty)
    let output = await run(arguments)
    check(output.check == expected && Stub.calls.isEmpty && TestHooks.keychains == before, "\(expected): \(output.error)")
}

// The names and read positions that Splack remembers are not touched.
let files = (try? FileManager.default.subpathsOfDirectory(atPath: TestHooks.support.path)) ?? []
check(files.isEmpty, "no cache is written: \(files)")

for path in [TestHooks.support.path, TestHooks.support.path + ".lock", TestHooks.support.path + "-2.lock"] {
    try? FileManager.default.removeItem(atPath: path)
}
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
