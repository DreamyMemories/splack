// Offline tests for Slack features. HTTP is stubbed, and files go to a temporary folder.
// They never touch the Keychain, the real cache, a token, a panel or the network.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS
import ImageIO
import UniformTypeIdentifiers

final class Stub: URLProtocol {
    typealias Answer = (status: Int, body: Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    nonisolated(unsafe) private static var handler: (URL) -> Answer? = { _ in nil }

    static var calls: [URLRequest] { lock.withLock { recorded } }
    /// Returning nil simulates a dropped connection.
    static func answer(_ new: @escaping (URL) -> Answer?) { lock.withLock { recorded = []; handler = new } }

    /// URLSession hands over bodies as streams, which can be read only once.
    private static func withBody(_ request: URLRequest) -> URLRequest {
        guard let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            body.append(contentsOf: buffer[..<count])
        }
        var copy = request
        copy.httpBody = body
        return copy
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let call = Self.withBody(request)
        let answer = Self.lock.withLock { Self.recorded.append(call); return Self.handler(request.url!) }
        guard let answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name)") }
}

func sample(_ width: Int, _ height: Int, type: UTType = .png) -> Data {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, context.makeImage()!, nil)
    CGImageDestinationFinalize(output)
    return data as Data
}

func decode(_ data: Data?) -> NSBitmapImageRep? { data.flatMap { NSBitmapImageRep(data: $0) } }

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("slack-tests-\(UUID().uuidString)")
let configuration = URLSessionConfiguration.ephemeral
configuration.protocolClasses = [Stub.self]
var store = ArtStore(directory: folder.appendingPathComponent("art"), session: URLSession(configuration: configuration))
func files() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? [] }
func emoji(_ name: String) -> Picture {
    Picture(link: "https://emoji.slack-edge.com/T1/\(name)/1.png", pixels: 72, isPhoto: false)
}

// Trust
for link in [
    "http://emoji.slack-edge.com/a", "https://emoji.slack-edge.com.evil.example/a", "https://evil-emoji.slack-edge.com/a",
    "https://u:p@emoji.slack-edge.com/a", "https://emoji.slack-edge.com:8443/a", "https://evil.example/emoji.slack-edge.com",
    "https://files.slack.com/a", "file:///etc/hosts", "",
] {
    check(SlackHost.trusted(link, in: SlackHost.emoji) == nil, "untrusted: \(link)")
}
check(SlackHost.trusted("https://EMOJI.slack-edge.com/a", in: SlackHost.emoji) != nil, "hosts ignore case")
let wrapped = "https://secure.gravatar.com/avatar/abc?s=72&d="
for link in [wrapped + "https%3A%2F%2Fevil.example%2Fa", wrapped + "http://a.slack-edge.com/a",
             "https://evil.example/?d=https://a.slack-edge.com/a", wrapped + "https://a.slack-edge.com@evil.example/a",
             wrapped + "https://a.slack-edge.com:80/a", wrapped + "https://a.slack-edge.com.evil.example/a"] {
    check(SlackHost.photo(link) == nil, "untrusted photo fallback: \(link)")
}
let fallback = Picture(link: wrapped + "https%3A%2F%2Fa.slack-edge.com%2Fdefault.png", pixels: 72, isPhoto: true)
Stub.answer { _ in (200, sample(128, 128)) }
guard case .found = await store.image(fallback) else { fatalError("missing Slack default") }
check(Stub.calls.map { $0.url?.absoluteString } == ["https://a.slack-edge.com/default.png"], "contact only Slack")
check(Stub.calls.first?.value(forHTTPHeaderField: "Authorization") == nil, "no token for defaults")

// File names
check(safeFileName("../a/b:c.txt") == "-a-b-c.txt", "separators: \(safeFileName("../a/b:c.txt"))")
check(safeFileName("photo\u{202E}gnp.app") == "photognp.app", "direction marks")
check(safeFileName("...", nil, "title") == "title" && safeFileName(nil) == "Untitled", "fallbacks")
for name in [String(repeating: "a", count: 500), String(repeating: "漢", count: 500), String(repeating: "👩‍👩‍👧‍👦", count: 90)] {
    let short = safeFileName(name + ".pdf")
    check(short.utf8.count <= 240 && short.count <= 120 && short.hasSuffix(".pdf"), "long name: \(short.utf8.count) bytes")
}

// Files in messages
let listed = try JSONDecoder().decode([SlackFile].self, from: Data("""
    [{"id":"F1","name":"a.txt","size":5},{"id":"F2","mode":"external"},{"id":"F3","mode":"tombstone"},
     {"id":"F4","name":["odd"],"size":-1},{"id":"../F5"},7]
    """.utf8))
check(slackFileInfo(listed).map(\.id) == ["F1", "F4"] && slackFileInfo(nil).isEmpty, "only files that can be downloaded")

// Drawing
for type in [UTType.png, .jpeg, .gif] {
    let image = decode(squarePNG(sample(300, 100, type: type), emoji("a")))
    check(image?.pixelsWide == 72 && image?.pixelsHigh == 72, "wide \(type) becomes square")
    check(image?.colorAt(x: 36, y: 2)?.alphaComponent == 0, "emoji keep their shape")
    check(image?.colorAt(x: 36, y: 36)?.alphaComponent == 1, "emoji are centered")
}
let face = decode(squarePNG(sample(300, 100), Picture(link: "", pixels: 72, isPhoto: true)))
check(face?.pixelsWide == 72 && face?.colorAt(x: 1, y: 1)?.alphaComponent == 1, "photos fill the square")
check(decode(squarePNG(sample(20, 16), emoji("a")))?.pixelsWide == 20, "small images are not enlarged")
check(decode(squarePNG(sample(2_000, 1), emoji("a")))?.pixelsHigh == 72, "extreme shapes")
check(squarePNG(sample(8, 8, type: .tiff), emoji("a")) == nil, "other formats are refused")
check(squarePNG(sample(8, 8).prefix(20), emoji("a")) == nil && squarePNG(Data(), emoji("a")) == nil, "damaged images")

// Caching
Stub.answer { _ in (200, sample(128, 128)) }
let first = await store.image(emoji("a"))
guard case .found(let path) = first else { fatalError("no image") }
check(decode(try? Data(contentsOf: URL(fileURLWithPath: path)))?.pixelsWide == 72, "saved as a 72 pixel PNG")
let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
check(mode == 0o600, "private file")
check(Stub.calls.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil }, "no credentials")
check(await store.image(emoji("a")) == first && Stub.calls.count == 1, "the second request uses the saved file")
try Data("broken".utf8).write(to: URL(fileURLWithPath: path))
check(await store.image(emoji("a")) == first && Stub.calls.count == 2, "replace a corrupted entry")

for status in [302, 403, 404] {
    Stub.answer { _ in (status, Data()) }
    let results = (await store.image(emoji("gone\(status)")), await store.image(emoji("gone\(status)")))
    check(results == (.missing, .missing) && Stub.calls.count == 1, "\(status) is remembered")
}
Stub.answer { _ in (200, Data(count: FeatureLimit.imageBytes + 1)) }
check(await store.image(emoji("huge")) == .missing, "oversized images are refused")
Stub.answer { _ in (503, Data()) }
let busy = (await store.image(emoji("busy")), await store.image(emoji("busy")))
check(busy == (.later, .later) && Stub.calls.count == 1, "a busy server is left alone for a while")

Stub.answer { _ in nil }
let offline = await store.images(Set((0..<40).map { emoji("offline\($0)") }))
check(Stub.calls.count < 15 && offline.values.allSatisfy { $0 == .later }, "gives up when offline: \(Stub.calls.count)")
Stub.answer { _ in (200, sample(80, 80)) }
let afterOutage = await store.images(Set(offline.keys).union([emoji("new"), emoji("a")]))
check(Stub.calls.count == 1 && afterOutage[emoji("a")] == first && afterOutage.count == offline.count + 2,
      "old failures do not count towards the new outage limit or conceal a cache hit")

// Limits
store.block("past", for: -5)
check(store.wait("past") == nil && store.wait("never") == nil, "expired markers")
store.block("future", for: 90_000)
check(store.wait("future") == nil, "a marker from a wrong clock is ignored")
Stub.answer { _ in (200, sample(128, 128)) }
store.maxFiles = 10
for index in 0..<30 { _ = await store.image(emoji("many\(index)")) }
try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -9_000)], ofItemAtPath: path)
store.prune(keeping: [path])
check(files().count == 8, "file limit: \(files().count)")
check(FileManager.default.fileExists(atPath: path), "images just returned are kept")
store.maxBytes = 1
store.prune()
check(!files().contains { $0.hasSuffix(".png") }, "byte limit")

// Uploads: the whole path except the panel, with a stand-in for the Keychain
unsetenv("SLACK_TOKEN")
TestHooks.protocols = [Stub.self]
let bytes = Data("hello \0 bytes".utf8)
let document = folder.appendingPathComponent("plan & notes.txt")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
try bytes.write(to: document)
let threadID = "1712345678.000100"
let ann = accountKey(Identity(team_id: "T1", user_id: "UANN"))!
let bob = accountKey(Identity(team_id: "T1", user_id: "UBOB"))!

/// Tokens name their owner, so the stand-in for auth.test can tell who is asking.
func signIn(_ token: String, id: String?, account: String?, expiresIn seconds: TimeInterval = 3_600) {
    try! Keychain.save(Session(
        clientID: "1.2", accessToken: "xoxe.xoxp-" + token, refreshToken: "xoxe-" + token,
        expiresAt: Date(timeIntervalSinceNow: seconds), cacheID: id, account: account))
}
/// The same sign-in, about to expire, as it is after a long wait.
func expire() {
    var session = try! Keychain.load()!
    session.expiresAt = Date(timeIntervalSinceNow: 60)
    try! Keychain.save(session)
}
func method(_ request: URLRequest) -> String { request.url!.lastPathComponent }
func token(_ request: URLRequest) -> String? {
    request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer xoxe.xoxp-", with: "")
}
func form(_ request: URLRequest?) -> [String: String] {
    var parts = URLComponents()
    parts.percentEncodedQuery = String(decoding: request?.httpBody ?? Data(), as: UTF8.self)
    return Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}
var sent: [String] { Stub.calls.map(method) }
func call(_ name: String) -> URLRequest? { Stub.calls.first { method($0) == name } }

let ticketStep = "files.getUploadURLExternal", bytesStep = "ticket", shareStep = "files.completeUploadExternal"
let steps = [ticketStep, bytesStep, shareStep]
let refreshed = #"{"ok":true,"access_token":"xoxe.xoxp-ann-new","refresh_token":"xoxe-new","expires_in":43200}"#
/// `during` runs while the bytes are sent. `replacing` overrides the answer of one step.
func serve(as user: String = "UANN", during: @escaping () -> Void = {}, replacing: [String: Stub.Answer?] = [:]) {
    Stub.answer { url in
        let name = url.lastPathComponent
        if name == bytesStep { during() }
        if let other = replacing[name] { return other }
        let json = switch name {
        case "auth.test": #"{"ok":true,"team_id":"T1","user_id":"\#(user)"}"#
        case "oauth.v2.access": refreshed
        case ticketStep: #"{"ok":true,"upload_url":"https://files.slack.com/upload/v1/ticket","file_id":"F1"}"#
        case bytesStep: "OK"
        case shareStep: #"{"ok":true}"#
        default: #"{"ok":false,"error":"unexpected"}"#
        }
        return (200, Data(json.utf8))
    }
}
/// Reports errors like `run`. `choosing` happens while the panel would be open.
func upload(to thread: String? = threadID, account: String? = nil, choosing: () throws -> Void = {}) async -> Output {
    Cache.removeAll()
    do {
        let command = try AccountCommand((account.map { ["--account=" + $0] } ?? []) + ["upload", "C1"] + (thread.map { [$0] } ?? []))
        return try await upload(room: "C1", thread: thread, command: command) { try choosing(); return document }
    } catch is AccountCommand.Changed {
        return Output(accountChanged: true)
    } catch {
        return Output(error: describe(error))
    }
}

for thread in [threadID, nil] {
    signIn("ann", id: "one", account: ann)
    serve()
    let result = await upload(to: thread)
    check(result.error.isEmpty && result.accountChanged == nil && sent == steps, "three requests and no more: \(sent) \(result.error)")
    check(form(call(ticketStep)) == ["filename": "plan & notes.txt", "length": String(bytes.count)], "ticket: \(form(call(ticketStep)))")
    check(call(bytesStep)?.httpBody == bytes && call(bytesStep)?.httpMethod == "POST", "the file as it is")
    check(call(bytesStep).map { token($0) == nil } == true, "no token with the bytes")
    var share = form(call(shareStep))
    let shared = try JSONDecoder().decode([[String: String]].self, from: Data((share.removeValue(forKey: "files") ?? "").utf8))
    check(shared == [["id": "F1", "title": "plan & notes.txt"]], "the uploaded file is shared: \(shared)")
    check(share == (thread.map { ["channel_id": "C1", "thread_ts": $0] } ?? ["channel_id": "C1"]), "destination: \(share)")
}

// With and without --account
for account in [ann, nil] {
    let name = account == nil ? "standalone" : "app"
    signIn("ann", id: "one", account: nil)
    serve()
    var result = await upload(account: account)
    check(result.error.isEmpty && sent == ["auth.test"] + steps, "\(name): one check of an unconfirmed sign-in: \(sent)")
    check(try Keychain.load()?.account == ann, "\(name): the confirmed account is kept")

    signIn("ann", id: "one", account: ann)
    serve()
    result = await upload(account: account, choosing: expire)
    check(result.error.isEmpty && sent.filter { $0 != "auth.test" } == ["oauth.v2.access"] + steps, "\(name): a slow choice: \(sent) \(result.error)")
    check(call(ticketStep).flatMap(token) == "ann-new" && call(shareStep).flatMap(token) == "ann-new", "\(name): the new token")

    signIn("ann", id: "one", account: ann)
    serve(during: expire)
    result = await upload(account: account)
    check(result.error.isEmpty && sent.suffix(4) == [ticketStep, bytesStep, "oauth.v2.access", shareStep], "\(name): a slow upload: \(sent) \(result.error)")
    check(call(ticketStep).flatMap(token) == "ann" && call(shareStep).flatMap(token) == "ann-new", "\(name): a new token to share")
    check(form(call(shareStep))["thread_ts"] == threadID, "\(name): the thread survives a refresh")

    for known in [bob, nil] {
        signIn("ann", id: "one", account: ann)
        serve()
        result = await upload(account: account) {
            signIn("bob", id: "two", account: known)
            serve(as: "UBOB")
        }
        check(result.accountChanged == true && !sent.contains { $0.hasPrefix("files.") || $0 == bytesStep },
              "\(name): another account while choosing gets nothing: \(sent)")
    }
    signIn("ann", id: "one", account: ann)
    serve(during: { signIn("bob", id: "two", account: bob) })
    result = await upload(account: account)
    check(result.accountChanged == true && sent.last == bytesStep, "\(name): another account while sending shares nothing: \(sent)")

    signIn("ann", id: "one", account: ann)
    serve()
    result = await upload(account: account) { signIn("ann-again", id: "two", account: nil) }
    check(result.error.isEmpty && result.accountChanged == nil && call(shareStep).flatMap(token) == "ann-again",
          "\(name): signing in to the same account again: \(sent) \(result.error)")

    signIn("ann", id: "one", account: ann)
    serve()
    result = await upload(account: account) { TestHooks.keychain = nil }
    check(result.error.contains("not signed in") && !sent.contains(ticketStep), "\(name): signing out while choosing: \(sent)")
}

var asked = false
signIn("bob", id: "two", account: bob)
serve(as: "UBOB")
var refusal = await upload(account: ann) { asked = true }
check(refusal.accountChanged == true && !asked && !sent.contains(ticketStep), "the wrong account is refused before choosing")
TestHooks.keychain = nil
serve()
refusal = await upload { asked = true }
check(refusal.error.contains("not signed in") && !asked && sent.isEmpty, "signed out before choosing")

struct Cancelled: Error {}
signIn("ann", id: "one", account: ann)
serve()
refusal = await upload { throw SlackError.usage("upload cancelled") }
check(refusal.error == "upload cancelled" && sent.isEmpty, "cancelling sends nothing")

// Only a lost answer to the last request leaves any doubt.
for (step, answer, expected, last, doubt) in [
    (ticketStep, (200, Data(#"{"ok":true,"upload_url":"https://evil.example/ticket","file_id":"F1"}"#.utf8)), "unexpected response", ticketStep, false),
    (bytesStep, nil, "network error", bytesStep, false), (bytesStep, (500, Data()), "HTTP 500", bytesStep, false),
    ("oauth.v2.access", nil, "network error", "oauth.v2.access", false),
    (shareStep, (200, Data(#"{"ok":false,"error":"not_in_channel"}"#.utf8)), "not_in_channel", shareStep, false),
    (shareStep, nil, "network error", shareStep, true),
] as [(String, Stub.Answer?, String, String, Bool)] {
    signIn("ann", id: "one", account: ann)
    serve(during: expire, replacing: [step: answer])
    refusal = await upload()
    check(refusal.error.contains(expected) && sent.last == last, "\(step) fails: \(sent) \(refusal.error)")
    check(refusal.error.contains("may have been shared") == doubt, "\(step), whether it was shared: \(refusal.error)")
}

// Several attachments and a caption are one message.
let other = folder.appendingPathComponent("src")
try Data("second".utf8).write(to: other)
func shareBoth(_ caption: String = "", thread: String? = nil) async -> Output {
    Cache.removeAll()
    do {
        let command = try AccountCommand(["--account=" + ann, "share"])
        return try await shareFiles(
            [(document, "a.txt"), (other, "b/c.png")], room: "C1", thread: thread, caption: caption, command: command)
    } catch is AccountCommand.Changed {
        return Output(accountChanged: true)
    } catch {
        return Output(error: describe(error))
    }
}
for (caption, thread) in [("", nil), ("look &lt;here&gt; <@U9>", threadID)] as [(String, String?)] {
    signIn("ann", id: "one", account: ann)
    serve()
    let result = await shareBoth(caption, thread: thread)
    check(result.error.isEmpty && sent.filter { $0 != "auth.test" } == [ticketStep, bytesStep, ticketStep, bytesStep, shareStep], "one share for two files: \(sent) \(result.error)")
    var share = form(call(shareStep))
    let shared = try JSONDecoder().decode([[String: String]].self, from: Data((share.removeValue(forKey: "files") ?? "").utf8))
    check(shared.map { $0["title"] } == ["a.txt", "b-c.png"], "names, not the names of the copies: \(shared)")
    var wanted = ["channel_id": "C1"]
    if let thread { wanted["thread_ts"] = thread }
    if !caption.isEmpty { wanted["initial_comment"] = caption }
    check(share == wanted, "caption and destination: \(share)")
}
for (step, answer, doubt) in [(bytesStep, nil, false), (ticketStep, (500, Data()), false), (shareStep, nil, true)] as [(String, Stub.Answer?, Bool)] {
    signIn("ann", id: "one", account: ann)
    serve(replacing: [step: answer])
    let result = await shareBoth("x")
    check(!result.error.isEmpty && result.error.contains("may have been shared") == doubt && sent.contains(shareStep) == doubt, "\(step): \(result.error)")
}
signIn("ann", id: "one", account: ann)
serve(during: { signIn("bob", id: "two", account: bob) })
let switched = await shareBoth("x")
check(switched.accountChanged == true && !sent.contains(shareStep), "another account shares nothing: \(sent)")

setenv("SLACK_TOKEN", "xoxp-fixed", 1)
serve()
refusal = await upload { signIn("bob", id: "two", account: bob) }
check(refusal.error.isEmpty && sent == steps, "SLACK_TOKEN is not affected by a sign-in: \(sent) \(refusal.error)")
check([ticketStep, shareStep].allSatisfy { call($0)?.value(forHTTPHeaderField: "Authorization") == "Bearer xoxp-fixed" }, "the same SLACK_TOKEN")
unsetenv("SLACK_TOKEN")

TestHooks.keychain = nil
try? FileManager.default.removeItem(at: TestHooks.cache)
try? FileManager.default.removeItem(atPath: TestHooks.lock)
try? FileManager.default.removeItem(at: folder)
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
