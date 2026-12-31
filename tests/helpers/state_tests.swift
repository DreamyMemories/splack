// Offline tests for saved drafts and history, run once for each helper. The Keychain, HTTP and the
// Application Support folder are all stand-ins, so no account or saved file is read or changed.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS || GOOGLE_TESTS
import os

/// Answers every request with one fixed reply, and counts them.
final class Stub: URLProtocol {
    nonisolated(unsafe) static var calls = 0
    nonisolated(unsafe) static var json = #"{"ok":true}"#
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.calls += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name)") }
}

#if SLACK_TESTS
unsetenv("SLACK_TOKEN")
/// `known` is whether Slack has confirmed the account for this sign-in.
func signIn(_ user: String, known: Bool = true, expired: Bool = false) -> Session {
    Session(
        clientID: "1.2", accessToken: "xoxe.xoxp-secret", refreshToken: "xoxe-secret",
        expiresAt: Date(timeIntervalSinceNow: expired ? -9 : 3_600), cacheID: UUID().uuidString,
        account: known ? key(user) : nil)
}
func key(_ user: String) -> String { accountKey(Identity(team_id: "T1", user_id: "U\(user)"))! }
let refreshReply = #"{"ok":true,"access_token":"xoxe.xoxp-2","refresh_token":"xoxe-2","expires_in":43200}"#
func refreshNow() async throws { _ = try await currentAccess() }
#else
func signIn(_ user: String, known: Bool = true, expired: Bool = false) -> Session {
    Session(
        client: Installed(client_id: "id", client_secret: "secret"), me: "users/\(user)", accessToken: "secret-a",
        refreshToken: "secret-r", expiresAt: Date(timeIntervalSinceNow: expired ? -9 : 3_600), readState: true)
}
func key(_ user: String) -> String { accountKey("users/\(user)")! }
let refreshReply = #"{"access_token":"new","expires_in":3600}"#
func refreshNow() async throws { _ = try await currentSession() }
#endif

let files = FileManager.default
let support = TestHooks.support
let folder = support.appendingPathComponent("Splack/\(SavedState.provider)")
let draftsFile = folder.appendingPathComponent("drafts")
let historyFile = folder.appendingPathComponent("history")
try files.createDirectory(at: support, withIntermediateDirectories: true)
TestHooks.protocols = [Stub.self]

func helper(_ user: String, _ arguments: String..., input: Data = Data()) async -> Output {
    let file = support.appendingPathComponent("input")
    try! input.write(to: file)
    let descriptor = open(file.path, O_RDONLY)
    dup2(descriptor, 0)
    close(descriptor)
    return await run(["--account=" + key(user)] + arguments)
}
func revision(_ output: Output, _ kind: String) -> String? { kind == "drafts" ? output.draftsRevision : output.historyRevision }
func save(_ user: String, _ kind: String, _ text: String, over expected: String) async -> Output {
    await helper(user, "state-save", kind, "--if-current=" + expected, input: Data(text.utf8))
}
/// Saves over whatever is there now, as a lone window would.
func save(_ user: String, _ kind: String, _ text: String) async -> String {
    let current = revision(await helper(user, "state-load"), kind) ?? "empty"
    return await save(user, kind, text, over: current).error
}
func isEmpty(_ output: Output) -> Bool {
    output.error.isEmpty && output.savedDrafts == nil && output.savedHistory == nil
        && output.draftsRevision == "empty" && output.historyRevision == "empty"
}
func names() -> [String] { ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func mode(_ url: URL) -> Int? { try? files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
func secret() -> Data? { (try? Keychain.load())?.state?.secret }

// Arguments and signed-out use
for arguments in [["state-load"], ["state-clear"], ["state-save", "drafts", "--if-current=empty"]] {
    let output = await run(arguments)
    check(output.error.contains("usage"), "an account is required for \(arguments)")
}
for arguments in [["state-load", "x"], ["state-save"], ["state-save", "drafts"], ["state-save", "../drafts", "--if-current=empty"],
                  ["state-save", "drafts", "--if-current="], ["state-save", "drafts", "--if-current=" + String(repeating: "A", count: 64)], ["state-x"]] {
    check(await run(["--account=" + key("1")] + arguments).error.contains("usage"), "accepted \(arguments)")
    check(!KeychainPolicy.interactive(arguments), "no Keychain panel for \(arguments)")
}
check(await helper("1", "state-load").error.contains("not signed in"), "load when signed out")
check(await save("1", "drafts", "{}").contains("not signed in"), "save when signed out")
check(!files.fileExists(atPath: folder.path), "nothing is created when signed out")

// Round trip, even with an expired token
try Keychain.save(signIn("1", expired: true))
let old = TestHooks.keychain
check(isEmpty(await helper("1", "state-load")), "nothing saved yet")
check(TestHooks.keychain == old && !files.fileExists(atPath: folder.path), "loading changes nothing")
let drafts = "{ \"room\" : \"private plaintext 漢字 👩‍👩‍👧 \\n \\u0000\" }\n"
check(await save("1", "drafts", drafts).isEmpty, "save drafts")
let firstSecret = secret()
check(firstSecret?.count == 32, "a key in the Keychain")
check(await save("1", "history", #"{"h":1}"#).isEmpty && secret() == firstSecret, "one key for both")
var output = await helper("1", "state-load")
check(output.error.isEmpty && output.savedDrafts == drafts && output.savedHistory == #"{"h":1}"#, "round trip: \(output.error)")
let encoded = String(decoding: try JSONEncoder().encode(Output()), as: UTF8.self)
check(!encoded.contains("saved"), "other commands leave the fields out")
let printed = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
check(!printed.contains(firstSecret!.base64EncodedString()) && !printed.contains("secret"), "no key or token in the output")
check(Stub.calls == 0, "no network")

// On disk
let sealed = try Data(contentsOf: draftsFile)
for text in ["private plaintext", "secret", key("1")] {
    check(sealed.range(of: Data(text.utf8)) == nil, "\(text) is not readable on disk")
}
check(sealed.range(of: firstSecret!) == nil, "the key is not on disk")
check(mode(folder) == 0o700 && mode(folder.deletingLastPathComponent()) == 0o700, "private folders")
check(mode(draftsFile) == 0o600 && mode(historyFile) == 0o600 && names() == ["drafts", "history"], "private files: \(names())")
check(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "not backed up")
let history = try Data(contentsOf: historyFile)
check(await save("1", "drafts", drafts).isEmpty, "save again")
check(try Data(contentsOf: draftsFile) != sealed && Data(contentsOf: historyFile) == history, "a new nonce, and only one file changes")

// Bad input keeps what was saved
for (kind, limit) in [("drafts", 2 << 20), ("history", 8 << 20)] {
    let full = #"{"a":""# + String(repeating: "x", count: limit - 8) + #""}"#
    check(full.utf8.count == limit, "size of the test document")
    check(await save("1", kind, full + " ").contains("too large"), "\(kind) over the limit")
    output = await helper("1", "state-load")
    check((kind == "drafts" ? output.savedDrafts : output.savedHistory) != full, "nothing is truncated")
    check(await save("1", kind, full).isEmpty, "\(kind) at the limit")
    output = await helper("1", "state-load")
    check((kind == "drafts" ? output.savedDrafts : output.savedHistory) == full, "\(kind) at the limit comes back")
}
check(await save("1", "drafts", drafts).isEmpty, "a smaller document again")
for bad in ["", "[]", "1", "{", "{}{}"] { check(await save("1", "drafts", bad).contains("JSON object"), "accepted \(bad)") }
for bad in [Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D]), "{}".data(using: .utf16LittleEndian)!] {
    check(await helper("1", "state-save", "drafts", "--if-current=empty", input: bad).error.contains("UTF-8"), "accepted another encoding")
}
check(await helper("1", "state-load").savedDrafts == drafts, "refused input changes nothing")

// Another account
output = await helper("2", "state-load")
check(output.accountChanged == true && output.savedDrafts == nil, "another account cannot load")
output = await helper("2", "state-clear")
check(output.accountChanged == true && names().count == 2, "another account cannot clear")
output = await save("2", "drafts", "{}", over: "empty")
check(output.accountChanged == true, "another account cannot save")
check(await helper("1", "state-load").savedDrafts == drafts, "the owner still can")

// Moved, damaged and linked files. One bad file does not hide the other.
check(await save("1", "history", #"{"h":2}"#).isEmpty, "save history")
let good = try Data(contentsOf: draftsFile)
var flipped = good
flipped[flipped.count / 2] ^= 1
for (bad, name) in [(try Data(contentsOf: historyFile), "swapped"), (flipped, "changed"), (good.dropLast(), "cut short"),
                    (Data(), "empty"), (Data(count: (2 << 20) + 29), "oversized")] {
    try bad.write(to: draftsFile)
    output = await helper("1", "state-load")
    check(output.error.isEmpty && output.draftsRevision == "invalid" && output.savedDrafts == nil
        && output.savedHistory == #"{"h":2}"# && output.historyRevision?.count == 64, "\(name): \(output.error)")
    for expected in ["empty", "invalid", hash(good), hash(bad)] {
        output = await save("1", "drafts", "{}", over: expected)
        check(output.stateConflict == true && !output.error.isEmpty && output.draftsRevision == nil, "\(name) is not replaced")
    }
    check(try Data(contentsOf: draftsFile) == bad, "\(name) is kept")
    check(await save("1", "history", #"{"h":2}"#).isEmpty, "history still saves")
}
try good.write(to: draftsFile)
let goodHistory = try Data(contentsOf: historyFile)
try flipped.write(to: historyFile)
output = await helper("1", "state-load")
check(output.error.isEmpty && output.savedDrafts == drafts && output.savedHistory == nil && output.historyRevision == "invalid", "damaged history")
try goodHistory.write(to: historyFile)

// Two windows. Only the first to save wins, and the other must load again.
let start = await helper("1", "state-load").draftsRevision!
check(start == hash(good), "the revision is a hash of the encrypted file")
var winner = await save("1", "drafts", #"{"w":1}"#, over: start)
check(winner.error.isEmpty && winner.stateConflict == nil && winner.draftsRevision?.count == 64 && winner.draftsRevision != start
    && winner.historyRevision == nil && winner.savedDrafts == nil, "the first window saves")
let retry = await save("1", "drafts", #"{"w":1}"#, over: start)
check(retry.error.isEmpty && retry.draftsRevision == winner.draftsRevision, "retry after a lost acknowledgement keeps the new revision")
for expected in [start, "empty"] {
    output = await save("1", "drafts", #"{"w":2}"#, over: expected)
    check(output.stateConflict == true && output.error.contains("another window"), "a stale window is refused")
    check(output.savedDrafts == #"{"w":1}"# && output.draftsRevision == winner.draftsRevision && output.savedHistory == nil,
          "a stale window gets the authenticated drafts and revision to merge")
}
output = await helper("1", "state-load")
check(output.savedDrafts == #"{"w":1}"# && output.draftsRevision == winner.draftsRevision, "the first window's drafts remain")
winner = await save("1", "drafts", #"{"w":1}"#, over: winner.draftsRevision!)
check(winner.error.isEmpty && winner.draftsRevision != output.draftsRevision, "the returned revision is good for the next save, even of the same text")

// At the same moment. Each save locks its own descriptor, so threads exclude each other as processes do.
let request = try AccountCommand(["--account=" + key("1"), "state-save"])
let expected = winner.draftsRevision!
let tally = OSAllocatedUnfairLock(initialState: (saved: [String](), conflicts: 0))
DispatchQueue.concurrentPerform(iterations: 16) { index in
    let result = try? SavedState.save(Data(#"{"race":\#(index)}"#.utf8), .drafts, ifCurrent: expected, request)
    tally.withLock {
        if result?.error.isEmpty == true, let revision = result?.draftsRevision { $0.saved.append(revision) }
        if result?.stateConflict == true { $0.conflicts += 1 }
    }
}
let (won, conflicts) = tally.withLock { $0 }
check(won.count == 1 && conflicts == 15, "one of 16 simultaneous saves wins: \(won.count), \(conflicts)")
output = await helper("1", "state-load")
check(output.draftsRevision == won.first && output.savedDrafts?.contains("race") == true, "and it is the one saved")

let outside = support.appendingPathComponent("outside")
try good.write(to: outside)
try files.removeItem(at: draftsFile)
try files.linkItem(at: outside, to: draftsFile)
check(await helper("1", "state-load").draftsRevision == "invalid", "a file with another hard link is refused")
try files.removeItem(at: draftsFile)
try files.createSymbolicLink(at: draftsFile, withDestinationURL: outside)
check(await helper("1", "state-load").savedDrafts == nil, "links are not read")
check(await save("1", "drafts", #"{"d":1}"#, over: "invalid").stateConflict == true, "links are not replaced")
output = await helper("1", "state-clear")
check(output.error.isEmpty && names().isEmpty, "clearing is the way out of damage")
check(try Data(contentsOf: outside) == good, "and leaves a link's target alone")
check(await save("1", "drafts", #"{"d":1}"#, over: "empty").error.isEmpty, "saving works again")
check(await save("1", "history", #"{"h":2}"#, over: "empty").error.isEmpty, "saving works again")

let moved = support.appendingPathComponent("moved")
try files.moveItem(at: folder, to: moved)
try files.createSymbolicLink(at: folder, withDestinationURL: moved)
for arguments in [["state-load"], ["state-clear"]] {
    check(await run(["--account=" + key("1")] + arguments).error.contains("folder"), "a linked folder is refused")
}
check(await save("1", "drafts", "{}", over: "empty").error.contains("folder"), "a linked folder is not written to")
try files.removeItem(at: folder)
try files.moveItem(at: moved, to: folder)

// The same key under another account's name: only the scope can stop this
let first = try Keychain.load()!
var other = signIn("2")
other.state = SavedState.Key(account: key("2"), secret: first.state!.secret)
try Keychain.save(other)
output = await helper("2", "state-load")
check(output.draftsRevision == "invalid" && output.historyRevision == "invalid" && output.savedDrafts == nil && output.savedHistory == nil, "files are tied to an account")
try Keychain.save(first)

// Token refresh and signing in again
var stale = first
stale.expiresAt = Date(timeIntervalSinceNow: -9)
try Keychain.save(stale)
Stub.json = refreshReply
try await refreshNow()
check(Stub.calls == 1 && secret() == firstSecret, "the key survives a token refresh")
check(await helper("1", "state-load").savedDrafts == #"{"d":1}"#, "load after a token refresh")

func replaceSignIn(_ session: Session) throws {
    try SavedState.saveSignIn(session, in: SignInSlot(reconnect: nil, newSlot: false))
}

// Even a plain login may only replace the sign-in it saw before opening the browser.
let unchanged = TestHooks.keychain
check((try? SignInSlot(reconnect: nil, newSlot: true)) == nil, "an occupied slot is refused before the browser")
TestHooks.keychain = nil
let empty = try SignInSlot(reconnect: nil, newSlot: true)
let startedEmpty = try SignInSlot(reconnect: nil, newSlot: false)
try Keychain.save(signIn("2"))
let startedElsewhere = try SignInSlot(reconnect: nil, newSlot: false)
TestHooks.keychain = unchanged
for (slot, advice) in [(empty, "Another sign-in"), (startedEmpty, "Another sign-in"), (startedElsewhere, "Nothing was replaced")] {
    do {
        try SavedState.saveSignIn(signIn("2"), in: slot)
        check(false, "a late sign-in replaced another session")
    } catch let failure as SavedState.Failure {
        check(failure.text.contains(advice) && TestHooks.keychain == unchanged, "the first session stays")
    }
    check(await helper("1", "state-load").savedDrafts == #"{"d":1}"#, "the first window's draft still opens")
}

try replaceSignIn(signIn("1"))
check(await helper("1", "state-load").savedDrafts == #"{"d":1}"#, "signing in to the same account keeps drafts")
TestHooks.keychain = try JSONEncoder().encode(["state": first.state!])
try replaceSignIn(signIn("1"))
check(await helper("1", "state-load").savedDrafts == #"{"d":1}"#, "a valid key survives a damaged token and reconnect")

#if SLACK_TESTS
let uncached = signIn("1")
try replaceSignIn(uncached)
Stub.json = #"{"ok":false,"error":"invalid_auth"}"#
output = await run(["list"])
check(output.error.contains("invalid_auth") && output.accountChanged == nil, "auth failure with an empty identity cache: \(output.error)")
// Right after signing in, or after an update, the session does not say whose it is. The cache is not
// trusted for that. `list` asks Slack once and keeps the answer in the Keychain.
var fresh = signIn("1", known: false)
try replaceSignIn(fresh)
var cached = Access(fresh).cache
cached.remember(Identity(team_id: "T1", user_id: "U1"))
cached.save()
output = await helper("1", "state-load")
check(output.accountChanged == true && output.savedDrafts == nil, "a cached identity does not open drafts")
check(await save("1", "drafts", "{}", over: "empty").accountChanged == true, "or save them")
Stub.json = "{}"
_ = await run(["list"])
check(try Keychain.load()?.account == nil, "an unhelpful answer confirms nothing")
Stub.json = #"{"ok":true,"team_id":"T1","user_id":"U1","channels":[],"members":[]}"#
output = await run(["--account=" + key("1"), "list", "--refresh"])
check(output.error.isEmpty && output.account == key("1") && secret() == firstSecret, "list confirms the account: \(output.error)")
output = await helper("1", "state-load")
check(output.savedDrafts == #"{"d":1}"# && output.savedHistory == #"{"h":2}"#, "the same account keeps its drafts")
Stub.calls = 0
_ = await run(["list"])
check(Stub.calls == 1, "it is asked only once: \(Stub.calls)")

// A forged cache, for a session that belongs to someone else
fresh = signIn("2", known: false)
try replaceSignIn(fresh)
cached = Access(fresh).cache
cached.remember(Identity(team_id: "T1", user_id: "U1"))
cached.save()
Stub.json = #"{"ok":true,"team_id":"T1","user_id":"U2","channels":[],"members":[]}"#
output = await run(["--account=" + key("1"), "list", "--refresh"])
check(output.accountChanged == true && secret() == nil && names().isEmpty, "another account's key and files are dropped")
check(await helper("1", "state-load").accountChanged == true, "the previous account is gone")
check(isEmpty(await helper("2", "state-load")), "the new one starts empty")
check(await save("2", "drafts", #"{"d":2}"#).isEmpty && secret() != firstSecret, "with a new key")

// Signing in again while Slack is answering
let slow = Access(signIn("1", known: false))
let late = try? await confirmAccount(slow, client: Client(token: "xoxp-x"))
check(late == nil, "a replaced sign-in cannot start a request")
check(try Keychain.load()?.account == key("2") && names() == ["drafts"], "an answer about an earlier sign-in is ignored")

// Even after migration, a cached identity can never override the Keychain session.
cached.remember(Identity(team_id: "T1", user_id: "U1"))
cached.save()
Stub.calls = 0
check(await helper("1", "history", "C1").accountChanged == true && Stub.calls == 0, "reject stale identity before a network request")
output = await run(["list"])
check(output.account == key("2"), "the roster repairs an inconsistent cached identity")

setenv("SLACK_TOKEN", "xoxp-env", 1)
for arguments in [["state-load"], ["state-clear"]] {
    output = await run(["--account=" + key("2")] + arguments)
    check(output.error.contains("SLACK_TOKEN") && output.savedDrafts == nil, "off with SLACK_TOKEN")
}
check(await save("2", "drafts", "{}", over: "empty").error.contains("SLACK_TOKEN"), "not saved with SLACK_TOKEN")
unsetenv("SLACK_TOKEN")
check(await helper("2", "state-load").savedDrafts == #"{"d":2}"#, "SLACK_TOKEN left the files alone")
#endif

// A different account, clearing and signing out
#if GOOGLE_TESTS
try Keychain.save(signIn("2"))
Stub.calls = 0
for stale in [["history", "spaces/A"], ["replies", "spaces/A", "spaces/A/threads/T"], ["list", "--refresh"], ["list"],
              ["download", "spaces/A/messages/M/attachments/F"]] {
    let refused = await run(["--account=" + key("1")] + stale)
    check(refused.accountChanged == true && Stub.calls == 0, "stale Google \(stale[0]) refused before HTTP")
}
#endif
try Keychain.save(first)
check(await helper("1", "state-clear").error.isEmpty, "start again")
check(await save("1", "drafts", #"{"d":3}"#).isEmpty, "save before switching")
try replaceSignIn(signIn("2"))
check(names().isEmpty && secret() == nil, "switching accounts removes everything")
check(isEmpty(await helper("2", "state-load")), "the new account starts empty")

check(await save("2", "drafts", "{}").isEmpty, "save before clearing")
check(await save("2", "history", "{}").isEmpty, "save before clearing")
try Data().write(to: folder.appendingPathComponent(".drafts.new"))
check(await helper("2", "state-clear").error.isEmpty && names().isEmpty, "clear")
check(await helper("2", "state-clear").error.isEmpty, "clear twice")
check(isEmpty(await helper("2", "state-load")), "and it is empty")

check(await save("2", "drafts", "{}").isEmpty, "save before signing out")
let left = try Data(contentsOf: draftsFile)
Stub.json = #"{"ok":true}"#
output = await run(["logout"])
check(output.error.isEmpty && TestHooks.keychain == nil && names().isEmpty, "signing out removes everything")
try Keychain.save(signIn("2"))
try left.write(to: draftsFile)
check(isEmpty(await helper("2", "state-load")), "a file from before signing out stays closed")
check(await save("2", "history", "{}").isEmpty && names() == ["history"], "and goes away with the next save")
TestHooks.keychain = Data("junk".utf8)
try replaceSignIn(signIn("2"))
check(try Keychain.load()?.account == key("2") && names().isEmpty, "reconnect replaces an undecodable session")

try? files.removeItem(at: support)
try? files.removeItem(atPath: support.path + ".lock")
#if SLACK_TESTS
Cache.removeAll()
try? files.removeItem(atPath: TestHooks.lock)
#endif
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
