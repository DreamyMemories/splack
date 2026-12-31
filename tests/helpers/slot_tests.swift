// Offline tests for several sign-ins per provider, run once for each helper. The Keychain, HTTP and
// every folder are stand-ins, so no account or saved file is read or changed.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS || GOOGLE_TESTS
/// Answers with one fixed reply and remembers which token each request carried.
final class Stub: URLProtocol {
    nonisolated(unsafe) static var tokens: [String] = []
    nonisolated(unsafe) static var paths: [String] = []
    nonisolated(unsafe) static var json = "{}"
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.tokens.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        Self.paths.append(request.url!.path)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    static func reset(_ json: String) { tokens = []; paths = []; self.json = json }
}

var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name)") }
}

let provider = SavedState.provider
let second = "--slot=\(provider):2"
let third = "--slot=\(provider):3"

#if SLACK_TESTS
unsetenv("SLACK_TOKEN")
func signIn(_ user: String, token: String, expired: Bool = false) -> Session {
    Session(
        clientID: "1.\(user)", accessToken: "xoxp-\(token)", refreshToken: "xoxe-\(token)",
        expiresAt: Date(timeIntervalSinceNow: expired ? -9 : 3_600), cacheID: "id-\(token)", account: key(user))
}
func key(_ user: String) -> String { accountKey(Identity(team_id: "T\(user)", user_id: "U\(user)"))! }
func bearer(_ token: String) -> String { "Bearer xoxp-\(token)" }
let room = "C1"
let refreshed = #"{"ok":true,"access_token":"xoxp-new","refresh_token":"xoxe-new","expires_in":43200}"#
let empty = #"{"ok":true,"messages":[],"channels":[],"team_id":"T1","user_id":"U1","team":"Acme"}"#
let service = "splack.slack-cli"
#else
func signIn(_ user: String, token: String, expired: Bool = false) -> Session {
    Session(
        client: Installed(client_id: "id", client_secret: "secret"), me: "users/\(user)", accessToken: token,
        refreshToken: "r-\(token)", expiresAt: Date(timeIntervalSinceNow: expired ? -9 : 3_600), readState: true)
}
func key(_ user: String) -> String { accountKey("users/\(user)")! }
func bearer(_ token: String) -> String { "Bearer \(token)" }
let room = "spaces/A"
let refreshed = #"{"access_token":"new","expires_in":3600}"#
let empty = "{}"
let service = "splack.google-cli"
#endif

let files = FileManager.default
let support = TestHooks.support
try files.createDirectory(at: support, withIntermediateDirectories: true)
TestHooks.protocols = [Stub.self]
func folder(_ name: String) -> URL { support.appendingPathComponent("Splack/\(name)") }
func names(_ name: String) -> [String] { ((try? files.contentsOfDirectory(atPath: folder(name).path)) ?? []).sorted() }
func session(_ slot: Int) -> Session? { TestHooks.keychains[slot].flatMap { try? JSONDecoder().decode(Session.self, from: $0) } }
func put(_ slot: Int, _ session: Session) throws { try AccountSlot.$number.withValue(slot) { try Keychain.save(session) } }

func helper(_ arguments: [String], input: String = "") async -> Output {
    let file = support.appendingPathComponent("input")
    try! Data(input.utf8).write(to: file)
    let descriptor = open(file.path, O_RDONLY)
    dup2(descriptor, 0)
    close(descriptor)
    return await run(arguments)
}
func save(_ slot: [String], _ user: String, _ text: String, over revision: String = "empty") async -> Output {
    await helper(slot + ["--account=" + key(user), "state-save", "drafts", "--if-current=" + revision], input: text)
}
func load(_ slot: [String], _ user: String) async -> Output { await helper(slot + ["--account=" + key(user), "state-load"]) }

// Names. The first slot must keep every name that earlier versions used.
check(Keychain.service == service && AccountSlot.name("x") == "x", "the first slot has the original names")
for slot in 2...AccountSlot.limit {
    AccountSlot.$number.withValue(slot) { check(Keychain.service == "\(service)-\(slot)", "slot \(slot) has its own Keychain item") }
}

// Arguments
for bad in ["--slot=", "--slot=2", "--slot=\(provider)", "--slot=\(provider):1", "--slot=\(provider):0", "--slot=\(provider):02", "--slot=\(provider):+2",
            "--slot=\(provider):9", "--slot=\(provider):2 ", "--slot=\(provider):2/..", "--slot=../\(provider):2", "--slot=\(provider):٢",
            "--slot=\(provider == "slack" ? "google" : "slack"):2"] {
    let output = await run([bad, "logout"])
    check(output.error == AccountSlot.Invalid.message, "accepted \(bad)")
}
check(await run([second]).error == AccountSlot.Invalid.message, "a slot alone is not a command")
check(await run([second, second, "list"]).error.contains("usage"), "one slot at most")
check(await run(["--account=" + key("1"), second, "list"]).error.contains("usage"), "the slot comes first")
check(await run([second, "list"]).error.contains("not signed in"), "an empty slot is signed out")
for (arguments, asks) in [(["unlock"], true), (["login"], true), (["logout"], true), (["forget"], false), (["list"], false), (["state-load"], false)] {
    let split = try AccountSlot.split([second] + arguments, provider: provider)
    check(split.number == 2 && split.arguments == arguments, "splits \(arguments)")
    check(KeychainPolicy.interactive(split.arguments) == asks, "Keychain policy of \(arguments) in a second slot")
}

// Signing in again names the account it is for, and may ask for the Keychain as any sign-in does.
let again = "--reconnect=" + key("1")
for slot in [[], [second]] {
    for login in [["login"], ["login", "1.2"], ["login", "--config-stdin"], ["login", "--client-id-stdin"]] {
        let request = try AccountCommand([again.uppercased().replacingOccurrences(of: "--RECONNECT", with: "--reconnect")] + login)
        check(request.reconnect == key("1") && request.account == nil && request.arguments == login, "reconnects with \(login)")
        let arguments = AccountSlot.processArguments(slot + [again] + login, provider: provider)
        check(arguments == login && KeychainPolicy.interactive(arguments), "Keychain policy of a reconnect: \(slot + login)")
    }
}
check(try AccountCommand(["login"]).reconnect == nil && AccountCommand(["--account=" + key("1"), "list"]).reconnect == nil, "only when asked")
check(!KeychainPolicy.interactive(AccountSlot.processArguments([second, "--account=" + key("1"), "list"], provider: provider)), "reads stay silent")
let mine = "--account=" + key("1")
let malformed: [String] = ["--reconnect=", "--reconnect", "--reconnect=" + String(key("1").dropLast()), again + "0", again + " ",
                           "--reconnect=" + String(repeating: "g", count: 32), "--reconnect=" + String(repeating: "٢", count: 16)]
let misplaced: [[String]] = [
    [again], [again, "logout"], [again, "forget"], [again, "unlock"], [again, "setup"], [again, "list"], [again, "history", room], [again, "state-load"],
    [again, again, "login"], [again, mine, "login"], [mine, again, "login"], [mine, "login"],
    [again, second, "login"], [again, "login", again], ["login", again], ["login", "1.2", again],
    [again, "login", "1.2", "--new"], [again, "login", "1.2", "--team=T1"], [again, "login", "--team=T1"], [again, "login", "--new"], [again, "login", "1.2", "--team"],
]
for bad in misplaced + malformed.map({ [$0, "login"] }) {
    for slot in [[], [second]] {
        let output = await run(slot + bad)
        check(!output.error.isEmpty && !output.error.contains(key("1")), "accepted \(slot + bad)")
        if bad[0].hasPrefix("--") {
            check(!KeychainPolicy.interactive(AccountSlot.processArguments(slot + bad, provider: provider)), "a refused command is silent: \(bad)")
        }
    }
}
check(Stub.paths.isEmpty && TestHooks.keychains.isEmpty, "none of that did anything")

// The same room in two accounts goes out with each account's own token.
try put(1, signIn("1", token: "one"))
try put(2, signIn("2", token: "two"))
for (slot, user, token) in [([], "1", "one"), ([second], "2", "two")] as [([String], String, String)] {
    Stub.reset(empty)
    _ = await run(slot + ["--account=" + key(user), "history", room])
    check(!Stub.tokens.isEmpty && Stub.tokens.allSatisfy { $0 == bearer(token) || $0.isEmpty }, "tokens of \(token): \(Stub.tokens)")
}
Stub.reset(empty)
for (slot, user) in [([], "2"), ([second], "1"), ([third], "1")] as [([String], String)] {
    let output = await run(slot + ["--account=" + key(user), "history", room])
    check(!output.error.isEmpty && Stub.paths.isEmpty, "slot \(slot) refuses account \(user)")
}

// Drafts and their revisions
var first = await save([], "1", #"{"d":"one"}"#)
var other = await save([second], "2", #"{"d":"two"}"#)
check(first.error.isEmpty && other.error.isEmpty && first.draftsRevision != other.draftsRevision, "both save: \(first.error)\(other.error)")
check(names(provider) == ["drafts"] && names("\(provider)-2") == ["drafts"], "in separate folders")
check(session(1)?.state?.secret != session(2)?.state?.secret, "with separate keys")
check(await load([], "1").savedDrafts == #"{"d":"one"}"#, "the first drafts")
check(await load([second], "2").savedDrafts == #"{"d":"two"}"#, "the second drafts")
check(await save([second], "2", "{}", over: first.draftsRevision!).stateConflict == true, "revisions do not carry over")
check(await load([second], "1").accountChanged == true, "nor do accounts")

// A file copied between slots stays closed, even for the same account and key.
try put(3, session(1)!)
try files.createDirectory(at: folder("\(provider)-3"), withIntermediateDirectories: true)
try files.copyItem(at: folder(provider).appendingPathComponent("drafts"), to: folder("\(provider)-3").appendingPathComponent("drafts"))
let copied = await load([third], "1")
check(copied.draftsRevision == "invalid" && copied.savedDrafts == nil, "files are tied to a slot")

// Dropping a duplicate sign-in never revokes the grant it shares, and leaves the other slots alone.
Stub.reset(#"{"ok":true}"#)
var output = await run([third, "forget"])
check(output.error.isEmpty && Stub.paths.isEmpty && session(3) == nil && names("\(provider)-3").isEmpty, "forget is local: \(Stub.paths)")
check(session(1) != nil && session(2) != nil && names(provider) == ["drafts"], "the original is untouched")
check(await run([third, "forget"]).error.isEmpty, "forgetting nothing is fine")
check(await run(["--account=" + key("1"), "forget"]).accountChanged == true && session(1) != nil, "forget takes no account")

// Token refresh
var stale = session(2)!
stale.expiresAt = Date(timeIntervalSinceNow: -9)
try put(2, stale)
let before = TestHooks.keychains[1]
Stub.reset(refreshed)
_ = await run([second, "--account=" + key("2"), "history", room])
check(session(2)?.accessToken != stale.accessToken && session(2)?.state?.secret == stale.state?.secret, "the second session refreshes and keeps its key")
check(TestHooks.keychains[1] == before, "the first is not rewritten")
check(await load([second], "2").savedDrafts == #"{"d":"two"}"#, "and its drafts still open")

// Caches
#if SLACK_TESTS
Stub.reset(empty)
output = await run(["list"])
check(output.accountName == "Acme" && output.account == key("1"), "the workspace has a name: \(output.accountName ?? "none")")
AccountSlot.$number.withValue(2) {
    var cache = Cache(key: "k")
    cache.remember("U5", "Second", photo: "")
    cache.save()
    check(Cache(key: "k").people.names["U5"]?.text == "Second", "a cache in the second slot")
    check(ArtStore().directory.path.contains("-2/art"), "pictures too")
}
check(Cache(key: "k").people.names.isEmpty, "is not read from the first")
let unnamed = "legacy"
var legacy = Cache(key: unnamed)
legacy.remember(Identity(team_id: "T1", user_id: "U1"))
legacy.save()
Stub.reset(empty)
output = await list(.resume, client: Client(token: "xoxp-x"), cache: Cache(key: unnamed))
check(output.account == key("1") && Stub.paths == ["/api/users.conversations"], "a saved place does not wait for the name")
output = await list(.refresh, client: Client(token: "xoxp-x"), cache: Cache(key: unnamed))
check(output.accountName == "Acme" && Stub.paths.filter { $0.hasSuffix("auth.test") }.count == 1, "an old cache learns it later")
output = await list(.refresh, client: Client(token: "xoxp-x"), cache: Cache(key: unnamed))
check(output.accountName == "Acme" && Stub.paths.filter { $0.hasSuffix("auth.test") }.count == 1, "once")

// A token from a terminal belongs to the first slot only.
setenv("SLACK_TOKEN", "xoxp-terminal", 1)
Stub.reset(empty)
_ = await run([second, "--account=" + key("2"), "history", room])
check(!Stub.tokens.contains(bearer("terminal")), "SLACK_TOKEN stays out of the second slot")
check(await load([second], "2").savedDrafts == #"{"d":"two"}"#, "and does not stop its drafts")
unsetenv("SLACK_TOKEN")
#else
AccountSlot.$number.withValue(2) {
    var cache = Cache(account: "users/2")
    cache.users["users/2"] = "Second"
    cache.save()
    check(Cache.load(account: "users/2").users.count == 1, "a cache in the second slot")
}
check(Cache.load(account: "users/2").users.isEmpty, "is not read from the first")
Stub.reset(#"{"spaces":[]}"#)
output = await run([second, "list"])
check(output.accountName == "Second", "someone's name is the fallback: \(output.accountName ?? "none")")
var named = session(2)!
named.domain = "acme.example"
try put(2, named)
check(await run([second, "list"]).accountName == "acme.example", "the organization tells accounts apart")
#endif

// Signing out of one leaves the other signed in, with its files and cache.
Stub.reset(#"{"ok":true}"#)
output = await run([second, "logout"])
check(output.error.isEmpty && session(2) == nil && names("\(provider)-2").isEmpty && !Stub.paths.isEmpty, "the second signs out: \(output.error)")
check(await load([], "1").savedDrafts == #"{"d":"one"}"#, "the first keeps its drafts")
try put(2, signIn("2", token: "two"))
other = await save([second], "2", #"{"d":"again"}"#)
check(other.error.isEmpty, "the slot can be used again")
_ = await run(["logout"])
check(session(1) == nil && names(provider).isEmpty, "the first signs out")
check(await load([second], "2").savedDrafts == #"{"d":"again"}"#, "the second keeps its drafts")

for path in [support.path, support.path + ".lock"] + (2...3).map({ "\(support.path)-\($0).lock" }) { try? files.removeItem(atPath: path) }
#if SLACK_TESTS
for slot in 1...3 {
    AccountSlot.$number.withValue(slot) {
        Cache.removeAll()
        try? files.removeItem(atPath: AccountSlot.name(TestHooks.lock))
    }
}
#endif
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
