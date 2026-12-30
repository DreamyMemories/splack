// Offline tests for the updater and the release signing tool.
// Keys are made for one run and never leave its private temporary folder. HTTP is stubbed. Every app is a small stand-in inside
// a temporary folder, signed ad hoc. Nothing touches the Keychain, the network, Finder or /Applications.
//
// Run with sh scripts/test-updater.sh.
import CryptoKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
umask(0o077)
if CommandLine.arguments[1] == "key" {
    // For the script: a throwaway key in the private test folder, and its public half to compile in.
    let key = Curve25519.Signing.PrivateKey()
    try key.rawRepresentation.write(to: URL(filePath: CommandLine.arguments[2]), options: .withoutOverwriting)
    print(Signer.text(key))
    exit(0)
}
nonisolated(unsafe) var failures = 0
func check(_ ok: @autoclosure () throws -> Bool, _ name: String, line: Int = #line) {
    if (try? ok()) != true { failures += 1; print("FAILED line \(line): \(name)") }
}
func refusal(_ body: () throws -> Void) -> String {
    do { try body(); return "" } catch { return (error as? UpdateFailure)?.text ?? "unexpected: \(error)" }
}
func refuses(_ part: String, _ name: String, line: Int = #line, _ body: () throws -> Void) {
    let text = refusal(body)
    if part.isEmpty || !text.contains(part) { failures += 1; print("FAILED line \(line): \(name): \(text.isEmpty ? "accepted" : text)") }
}

// MARK: HTTP

final class Stub: URLProtocol, @unchecked Sendable {
    enum Answer { case data(Data, declared: Bool), status(Int), redirect(String), offline }
    nonisolated(unsafe) private static var answers: [String: Answer] = [:]
    nonisolated(unsafe) private static var seen: [URLRequest] = []
    private static let lock = NSLock()

    static func set(_ new: [URL: Answer]) {
        lock.withLock { answers = Dictionary(uniqueKeysWithValues: new.map { ($0.absoluteString, $1) }); seen = [] }
    }
    static var requests: [URLRequest] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let answer = Self.lock.withLock { Self.seen.append(request); return Self.answers[url.absoluteString] ?? .status(404) }
        func respond(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/2", headerFields: headers)!
        }
        switch answer {
        case .offline: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
        case .status(let code): client?.urlProtocol(self, didReceive: respond(code), cacheStoragePolicy: .notAllowed)
        case .redirect(let to):
            var next = request
            next.url = URL(string: to)!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: respond(302, ["Location": to]))
            return
        case .data(let data, let declared):
            client?.urlProtocol(self, didReceive: respond(200, declared ? ["Content-Length": "\(data.count)"] : [:]), cacheStoragePolicy: .notAllowed)
            for start in stride(from: 0, to: data.count, by: 65_536) {
                client?.urlProtocol(self, didLoad: data[start..<min(start + 65_536, data.count)])
            }
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

// MARK: Fixtures

let files = FileManager.default
let tools = URL(filePath: CommandLine.arguments[1])  // the stand-in app and the test updater
let root = URL(filePath: CommandLine.arguments[2])
let key = Curve25519.Signing.PrivateKey()
let publicKey = Signer.text(key)

@discardableResult
func tool(_ path: String, _ arguments: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(filePath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try! process.run()
    process.waitUntilExit()
    return process.terminationStatus == 0
}

func folder(_ name: String) -> URL {
    let url = root.appending(path: "\(name)-\(UUID().uuidString.prefix(8))")
    try! files.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct Recipe {
    var version = "0.3.0", build = "5", mode = "good", bundle = Manifest.bundle, minimum = "15.0"
    var helper = "updater", runtime = true, helperIdentifier = "local.splack.desktop.updater"
}

func sign(_ url: URL, _ identifier: String, runtime: Bool = true) {
    let options = runtime ? ["--options", "runtime"] : []
    precondition(tool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier] + options + [url.path]))
}

/// A complete ad-hoc signed bundle.
func makeApp(_ recipe: Recipe = Recipe(), in parent: URL, change: (URL) -> Void = { _ in }) -> URL {
    let app = parent.appending(path: "Splack.app")
    let contents = app.appending(path: "Contents")
    for name in ["MacOS", "Resources"] { try! files.createDirectory(at: contents.appending(path: name), withIntermediateDirectories: true) }
    let info: [String: Any] = [
        "CFBundleExecutable": "Splack", "CFBundleIdentifier": recipe.bundle, "CFBundleName": "Splack", "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": recipe.version, "CFBundleVersion": recipe.build, "LSMinimumSystemVersion": recipe.minimum,
    ]
    try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
    try! Data("\(recipe.mode) \(recipe.version)".utf8).write(to: contents.appending(path: "Resources/mode"))
    try! files.copyItem(at: tools.appending(path: "Splack"), to: contents.appending(path: "MacOS/Splack"))
    for name in ["slack", "google", "links"] where name != recipe.helper {
        let companion = contents.appending(path: "MacOS/\(name)")
        try! files.copyItem(at: tools.appending(path: "Splack"), to: companion)
        sign(companion, "\(Manifest.bundle).\(name)")
    }
    let helper = contents.appending(path: "MacOS/\(recipe.helper)")
    try! files.copyItem(at: tools.appending(path: "updater"), to: helper)
    change(app)
    sign(helper, recipe.helperIdentifier, runtime: recipe.runtime)
    sign(app, recipe.bundle, runtime: recipe.runtime)
    return app
}

func zip(_ app: URL) -> Data {
    let file = folder("zip").appending(path: "a.zip")
    precondition(tool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noacl", "--keepParent", app.path, file.path]))
    return try! Data(contentsOf: file)
}

func manifest(_ archive: Data, _ recipe: Recipe = Recipe()) -> Manifest {
    Manifest(version: recipe.version, build: Int(recipe.build)!, minimumSystem: recipe.minimum, size: archive.count,
             sha256: SHA256.hash(data: archive).hex)
}

/// One Mac: an installed 0.2.0, an empty support folder and a stubbed GitHub.
struct Mac {
    let folder: URL, app: URL, base: URL
    var updater: Updater

    init(_ recipe: Recipe = Recipe(version: "0.2.0", build: "4")) {
        folder = main.folder("mac")
        let real = URL(filePath: String(cString: realpath(folder.path, nil)))
        app = makeApp(recipe, in: real)
        base = real.appending(path: "support")
        try! files.createDirectory(at: base, withIntermediateDirectories: true)
        try! Data(publicKey.utf8).write(to: real.appending(path: "key"))
        updater = Updater(app: app, keys: [publicKey], base: base)
        updater.launcher = .direct
        updater.configuration = Transfer.configuration
        updater.configuration.protocolClasses = [Stub.self]
        setenv("SPLACK_FIXTURE", real.path, 1)
    }

    var updates: URL { base.appending(path: "Splack/updates") }
    var names: [String] { ((try? files.contentsOfDirectory(atPath: updates.path)) ?? []).filter { $0 != "lock" && $0 != "state.json" }.sorted() }
    var version: String? { try? AppBundle(app).version }
    var valid: Bool { (try? AppBundle(app).checkSignatures(team: "")) != nil }
    func text(_ name: String) -> String { (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? "" }
    func reply(_ name: String) -> Output? { try? JSONDecoder().decode(Output.self, from: Data(text(name).utf8)) }

    func start(_ argument: String, digest: String? = nil) -> Process {
        let process = Process()
        process.executableURL = app.appending(path: "Contents/MacOS/Splack")
        process.arguments = argument == "install" ? [argument, digest ?? (try! updater.status()).sha256] : [argument]
        try! process.run()
        usleep(200_000)
        return process
    }

    /// Wait for the installer to let go of its lock.
    func settle() -> Output {
        for _ in 0..<200 {
            if let store = try? Store(base: base), (try? store.lock()) != nil { break }
            usleep(100_000)
        }
        return (try? updater.status()) ?? Output(error: "no status")
    }
}

func publish(_ archive: Data, _ details: Manifest, with signer: Curve25519.Signing.PrivateKey = key) {
    let asset = "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=x%2Fy"
    Stub.set([
        GitHub.latest: .redirect("https://github.com/DreamyMemories/splack/releases/download/v\(details.version)/splack-update.json"),
        URL(string: "https://github.com/DreamyMemories/splack/releases/download/v\(details.version)/splack-update.json")!:
            .data(try! SignedManifest.seal(details, with: signer), declared: true),
        GitHub.archive(details): .redirect(asset),
        URL(string: asset)!: .data(archive, declared: true),
    ])
}

let goodApp = makeApp(in: folder("release"))
let good = zip(goodApp)
let details = manifest(good)

// MARK: Versions and addresses

for text in ["0.2.0", "10.20.30", "0.0.0"] { check(Version(text) != nil, text) }
for text in ["", "1", "1.2", "1.2.3.4", "v1.2.3", "01.2.3", "1.2.-3", "1.2.3-beta", "1..3", "1.2.3 ", "1.2.99999", "１.2.3", "+1.2.3"] {
    check(Version(text) == nil, "refuse version \(text)")
}
check(Version("0.10.0")! > Version("0.9.9")! && Version("15.0", count: 2...3) == Version("15.0.0"), "versions compare as numbers")
check(details.isNewer(than: "0.2.0", build: 99) && details.isNewer(than: "0.3.0", build: 4), "newer version or build")
check(!details.isNewer(than: "0.3.0", build: 5) && !details.isNewer(than: "0.3.1", build: 1) && !details.isNewer(than: "junk", build: 1), "never the same or older")

for url in ["https://github.com/DreamyMemories/splack/releases/download/v1.0.0/a.zip", GitHub.latest.absoluteString,
            "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=a%2Fb"] {
    check(GitHub.allows(URL(string: url)!), url)
}
for url in ["http://github.com/DreamyMemories/splack/releases/a", "https://github.com/other/splack/releases/a",
            "https://github.com/DreamyMemories/splack/releases/../../../x/y", "https://github.com/DreamyMemories/splack/releases/%2e%2e/x",
            "https://github.com.example.com/DreamyMemories/splack/releases/a", "https://user@github.com/DreamyMemories/splack/releases/a",
            "https://github.com:8443/DreamyMemories/splack/releases/a", "https://raw.githubusercontent.com/github-production-release-asset/a",
            "https://release-assets.githubusercontent.com/elsewhere", "file:///DreamyMemories/splack/releases/a"] {
    check(!GitHub.allows(URL(string: url)!), "refuse \(url)")
}

// MARK: Signatures

let envelope = try SignedManifest.seal(details, with: key)
check(try SignedManifest.open(envelope, keys: [publicKey]) == details, "a signed manifest opens")
let second = Curve25519.Signing.PrivateKey()
check(try SignedManifest.open(envelope, keys: [Signer.text(second), publicKey]) == details, "either pinned key works")
refuses("signature isn’t valid", "another key") { _ = try SignedManifest.open(envelope, keys: [Signer.text(second)]) }
refuses("aren’t set up", "no key") { _ = try SignedManifest.open(envelope, keys: []) }
refuses("aren’t set up", "one bad key disables updates") { _ = try SignedManifest.open(envelope, keys: [publicKey, "AAAA"]) }
refuses("signature isn’t valid", "oversized") { _ = try SignedManifest.open(envelope + Data(repeating: 32, count: 16_384), keys: [publicKey]) }
refuses("signature isn’t valid", "not JSON") { _ = try SignedManifest.open(Data("<html>".utf8), keys: [publicKey]) }

func envelopeOf(_ body: Data, _ signature: Data) -> Data {
    try! JSONSerialization.data(withJSONObject: ["manifest": body.base64EncodedString(), "signature": signature.base64EncodedString()])
}
let body = try JSONEncoder().encode(details)
let changed = Data(String(decoding: body, as: UTF8.self).replacingOccurrences(of: "0.3.0", with: "0.4.0").utf8)
let context = Data("splack-update-manifest-1\n".utf8)
check(try SignedManifest.open(envelopeOf(body, key.signature(for: context + body)), keys: [publicKey]) == details, "the envelope format is stable")
refuses("signature isn’t valid", "changed after signing") { _ = try SignedManifest.open(envelopeOf(changed, key.signature(for: context + body)), keys: [publicKey]) }
refuses("signature isn’t valid", "signed for another purpose") { _ = try SignedManifest.open(envelopeOf(body, key.signature(for: body)), keys: [publicKey]) }

let highlight = ReleaseChange(title: "Search", detail: "Search across accounts.")
var withNotes = details
withNotes.changes = [highlight]
let notesBody = try JSONEncoder().encode(withNotes)
check(try SignedManifest.open(envelope, keys: [publicKey]).changes == nil, "older releases need no notes")
check(try SignedManifest.open(SignedManifest.seal(withNotes, with: key), keys: [publicKey]) == withNotes, "signed notes round-trip")
refuses("signature isn’t valid", "unsigned notes added to an existing release") {
    _ = try SignedManifest.open(envelopeOf(notesBody, key.signature(for: context + body)), keys: [publicKey])
}

let bad: [(String, (inout Manifest) -> Void)] = [
    ("bundle", { $0.bundle = "com.example" }), ("architecture", { $0.architecture = "x86_64" }), ("version", { $0.version = "../0.3.0" }),
    ("build", { $0.build = 0 }), ("minimum", { $0.minimumSystem = "15" }), ("empty", { $0.size = 0 }), ("huge", { $0.size = Manifest.maxArchive + 1 }),
    ("digest", { $0.sha256 = String($0.sha256.dropLast()) + "G" }), ("team", { $0.team = "\" or true" }),
    ("empty highlights", { $0.changes = [] }),
    ("too many highlights", { $0.changes = Array(repeating: highlight, count: 13) }),
    ("title in bytes", { $0.changes = [ReleaseChange(title: String(repeating: "é", count: 31), detail: "Text")] }),
    ("empty title", { $0.changes = [ReleaseChange(title: "", detail: "Text")] }),
    ("oversize detail", { $0.changes = [ReleaseChange(title: "Title", detail: String(repeating: "a", count: 241))] }),
    ("blank detail", { $0.changes = [ReleaseChange(title: "Title", detail: " ")] }),
    ("multiline detail", { $0.changes = [ReleaseChange(title: "Title", detail: "One\nTwo")] }),
    ("direction override", { $0.changes = [ReleaseChange(title: "Title", detail: "One\u{202e}Two")] }),
]
for (name, change) in bad {
    var wrong = details
    change(&wrong)
    let data = try JSONEncoder().encode(wrong)
    refuses("details aren’t valid", "signed but invalid \(name)") {
        _ = try SignedManifest.open(envelopeOf(data, key.signature(for: context + data)), keys: [publicKey])
    }
}
var later = details
later.schema = 2
let laterData = try JSONEncoder().encode(later)
refuses("newer version of Splack", "unknown schema") {
    _ = try SignedManifest.open(envelopeOf(laterData, key.signature(for: context + laterData)), keys: [publicKey])
}

// MARK: Archives

/// Stored entries with chosen names and modes, which ditto would never write.
func rawZip(_ entries: [(name: String, mode: mode_t)], size: UInt32 = 0, flags: UInt16 = 0) -> Data {
    func little<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    var (data, directory) = (Data(), Data())
    for entry in entries {
        let name = Data(entry.name.utf8)
        let start = UInt32(data.count)
        let common = little(flags) + little(UInt16(0)) + little(UInt32(0)) + little(UInt32(0)) + little(UInt32(0)) + little(size)
        data += little(UInt32(0x0403_4b50)) + little(UInt16(20)) + common + little(UInt16(name.count)) + little(UInt16(0)) + name
        directory += little(UInt32(0x0201_4b50)) + little(UInt16(0x0314)) + little(UInt16(20)) + common + little(UInt16(name.count))
        directory += little(UInt16(0)) + little(UInt16(0)) + little(UInt16(0)) + little(UInt16(0))
        directory += little(UInt32(entry.mode) << 16) + little(start) + name
    }
    let count = UInt16(entries.count)
    return data + directory + little(UInt32(0x0605_4b50)) + little(UInt32(0)) + little(count) + little(count)
        + little(UInt32(directory.count)) + little(UInt32(data.count)) + little(UInt16(0))
}
func write(_ data: Data) -> URL {
    let url = folder("archive").appending(path: "a.zip")
    try! data.write(to: url)
    return url
}
let (file, directory) = (mode_t(S_IFREG | 0o644), mode_t(S_IFDIR | 0o755))
check((try? Archive.inspect(write(good))) != nil, "a packaged app is accepted")
check((try? Archive.inspect(write(rawZip([("Splack.app/", directory), ("Splack.app/a", file)])))) != nil, "the raw fixture is well formed")
let hostile: [(String, Data)] = [
    ("parent folder", rawZip([("Splack.app/../../evil", file)])), ("absolute", rawZip([("/tmp/evil", file)])),
    ("outside the app", rawZip([("Splack.app/a", file), ("evil", file)])), ("dot", rawZip([("Splack.app/./a", file)])),
    ("backslash", rawZip([("Splack.app/a\\b", file)])), ("symbolic link", rawZip([("Splack.app/a", mode_t(S_IFLNK | 0o777))])),
    ("device", rawZip([("Splack.app/a", mode_t(S_IFCHR | 0o600))])), ("folder named as a file", rawZip([("Splack.app/a", directory)])),
    ("duplicate", rawZip([("Splack.app/a", file), ("Splack.app/A", file)])), ("encrypted", rawZip([("Splack.app/a", file)], flags: 1)),
    ("too large", rawZip([("Splack.app/a", file), ("Splack.app/b", file)], size: 200 << 20)),
    ("too many", rawZip((0...Archive.maxFiles).map { ("Splack.app/\($0)", file) })),
    ("empty", rawZip([])), ("cut short", Data(good.dropLast(9))), ("trailing data", good + Data("x".utf8)), ("not a ZIP", Data(repeating: 7, count: 400)),
]
for (name, data) in hostile { refuses("isn’t safe to open", "refuse an archive: \(name)") { try Archive.inspect(write(data)) } }
let linked = folder("link").appending(path: "a.zip")
try files.createSymbolicLink(at: linked, withDestinationURL: write(good))
check(!refusal { _ = try Archive.digest(linked) }.isEmpty, "never follow a link to an archive")

// MARK: App bundles

func bundleRefusal(_ recipe: Recipe = Recipe(), change: (URL) -> Void = { _ in }, after: (URL) -> Void = { _ in }) -> String {
    let app = makeApp(recipe, in: folder("bundle"), change: change)
    after(app)
    return refusal { try AppBundle.verify(app, details) }
}
let invalidApp = "isn’t a valid Splack build"
check(bundleRefusal().isEmpty, "a matching app is accepted")
func addNotes(_ app: URL, version: String = "0.3.0", build: Int = 5) {
    let json = try! JSONSerialization.data(withJSONObject: ["version": version, "build": build,
        "changes": [["title": highlight.title, "detail": highlight.detail]]])
    try! json.write(to: app.appending(path: "Contents/Resources/WhatsNew.json"))
}
check(try AppBundle(goodApp).changes() == nil, "archives without notes still open")
refuses(invalidApp, "archive is missing signed notes") { try AppBundle.verify(goodApp, withNotes) }
for (version, build) in [("0.2.0", 5), ("0.3.0", 4)] {
    let wrongApp = makeApp(in: folder("mismatch")) { addNotes($0, version: version, build: build) }
    refuses("notes don’t match", "notes for another version or build") { _ = try AppBundle(wrongApp).changes() }
}
let hugeNotes = makeApp(in: folder("oversize")) { app in
    try! Data(count: 8193).write(to: app.appending(path: "Contents/Resources/WhatsNew.json"))
}
refuses("notes don’t match", "oversize notes resource") { _ = try AppBundle(hugeNotes).changes() }
check(bundleRefusal(Recipe(bundle: "com.example.other")).contains(invalidApp), "another bundle identifier")
check(bundleRefusal(Recipe(version: "0.2.9")).contains(invalidApp), "another version")
check(bundleRefusal(Recipe(build: "6")).contains(invalidApp), "another build")
check(bundleRefusal(Recipe(minimum: "14.0")).contains(invalidApp), "another minimum macOS")
check(bundleRefusal(Recipe(helper: "slack")).contains(invalidApp), "no updater")
for name in ["slack", "google", "links"] {
    check(bundleRefusal(change: { app in try! files.removeItem(at: app.appending(path: "Contents/MacOS/\(name)")) }).contains(invalidApp), "missing \(name)")
}
check(bundleRefusal(Recipe(helperIdentifier: "com.example.updater")).contains(invalidApp), "a helper with another identifier")
check(bundleRefusal(Recipe(runtime: false)).contains(invalidApp), "no hardened runtime")
check(bundleRefusal(change: { app in try! Data("#!/bin/sh\n".utf8).write(to: app.appending(path: "Contents/MacOS/updater")); chmod(app.appending(path: "Contents/MacOS/updater").path, 0o755) })
    .contains(invalidApp), "a script instead of a program")
check(bundleRefusal(after: { try! Data("changed".utf8).write(to: $0.appending(path: "Contents/Resources/mode")) }).contains(invalidApp), "changed after signing")
check(bundleRefusal(after: { try! Data().write(to: $0.appending(path: "Contents/Resources/extra")) }).contains(invalidApp), "a file added after signing")
check(bundleRefusal(after: { tool("/usr/bin/codesign", ["--remove-signature", $0.path]) }).contains(invalidApp), "unsigned")
check(bundleRefusal(change: { app in try! files.removeItem(at: app.appending(path: "Contents/MacOS/Splack")); try! files.copyItem(at: tools.appending(path: "Splack-x86_64"), to: app.appending(path: "Contents/MacOS/Splack")) })
    .contains(invalidApp), "an Intel build")
var teamed = details
teamed.team = "ABCDE12345"
refuses(invalidApp, "an ad-hoc app cannot claim a team") { try AppBundle.verify(goodApp, teamed) }

// MARK: Checking and downloading

var mac = Mac()
check(try mac.updater.status() == Output(current: "0.2.0"), "a new install has nothing to report")
var unconfigured = mac.updater
unconfigured = Updater(app: mac.app, keys: [], base: root.appending(path: "never"), launcher: .direct, configuration: mac.updater.configuration)
publish(good, details)
for command in [unconfigured.status, unconfigured.check, unconfigured.download, unconfigured.automatic] { refuses("aren’t set up", "no release key") { _ = try command() } }
check(Stub.requests.isEmpty && !files.fileExists(atPath: root.appending(path: "never").path), "without a key: no network and no files")
check(unconfigured.failed(UpdateFailure("x")) == Output(error: "x", configured: false, current: "0.2.0"), "and Settings can say so")

var output = try mac.updater.check()
check(output.version == "0.3.0" && !output.ready && !output.latest && output.blocked.isEmpty && !output.checked.isEmpty, "a check finds the update")
check(mac.names.isEmpty && Stub.requests.count == 2, "without downloading it")
check(Stub.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "Splack" && $0.value(forHTTPHeaderField: "Cookie") == nil && $0.httpMethod == "GET" }, "anonymous requests")
output = try mac.updater.download()
check(output.version == "0.3.0" && output.ready && output.sha256 == details.sha256, "a download is ready")
check(mac.names == ["Splack-0.3.0-macos-arm64.zip", "ready.json"], "only the archive and its signature are kept")
let before = Stub.requests.count
check(try mac.updater.download().ready && Stub.requests.count == before + 2, "a second download reuses the archive")
check(try mac.updater.status().ready && mac.version == "0.2.0", "it stays ready and installs nothing by itself")
var info = stat()
check(lstat(mac.updates.path, &info) == 0 && info.st_mode & 0o777 == 0o700, "a private folder")
check(lstat(mac.updates.appending(path: details.archiveName).path, &info) == 0 && info.st_mode & 0o777 == 0o600, "a private archive")

let requests = Stub.requests.count
check(try mac.updater.automatic().ready && Stub.requests.count == requests, "automatic checks run once a day")
mac.updater.now = { .now.addingTimeInterval(25 * 3_600) }
check(try mac.updater.automatic().ready && Stub.requests.count == requests + 2, "and again the next day")
mac.updater.now = { .now.addingTimeInterval(-99 * 3_600) }
check(try mac.updater.automatic().ready && Stub.requests.count == requests + 4, "a clock set back does not stop them")
mac.updater.now = { .now }

// An older signed update must not displace a newer signed download.
for recipe in [Recipe(version: "0.2.9", build: "99"), Recipe(build: "4"), Recipe(mode: "changed")] {
    let data = zip(makeApp(recipe, in: folder("stale")))
    publish(data, manifest(data, recipe))
    let checked = try mac.updater.check()
    check(checked.ready && checked.sha256 == details.sha256, "a check keeps the newer or identical release")
    let downloaded = try mac.updater.download()
    check(downloaded.ready && downloaded.sha256 == details.sha256 && Stub.requests.count == 4, "a manual download does not replace it")
    mac.updater.now = { .now.addingTimeInterval(25 * 3_600) }
    let automatic = try mac.updater.automatic()
    check(automatic.ready && automatic.sha256 == details.sha256 && Stub.requests.count == 6, "an automatic download does not replace it")
    mac.updater.now = { .now }
}
publish(good, details)

// What is on disk is never trusted
let archive = mac.updates.appending(path: details.archiveName)
var tampered = good
tampered[tampered.count / 2] ^= 1
try tampered.write(to: archive)
check(try !mac.updater.status().ready && mac.names.isEmpty, "a changed archive is dropped")
check(try mac.updater.download().ready, "and can be downloaded again")
try SignedManifest.seal(details, with: second).write(to: mac.updates.appending(path: "ready.json"))
check(try !mac.updater.status().ready && mac.names.isEmpty, "so is a replaced signature")

func fresh(_ name: String, _ part: String, line: Int = #line, answers: () -> Void) {
    let mac = Mac()
    answers()
    refuses(part, name, line: line) { _ = try mac.updater.download() }
    check(mac.names.isEmpty && mac.version == "0.2.0", "\(name): nothing is kept", line: line)
}
fresh("signed by someone else", "signature isn’t valid") { publish(good, details, with: second) }
fresh("another archive", "doesn’t match the signed update") { publish(tampered, details) }
fresh("a short archive", "doesn’t match the signed update") { publish(good.dropLast(100), details) }
fresh("a long archive", "larger than expected") { publish(good + Data(count: 100), details) }
fresh("an endless manifest", "larger than expected") { Stub.set([GitHub.latest: .data(Data(count: 1 << 20), declared: false)]) }
fresh("offline", "Couldn’t reach GitHub") { Stub.set([GitHub.latest: .offline]) }
fresh("no metadata", "doesn’t include a signed update") { Stub.set([:]) }
fresh("a server error", "unexpected reply") { Stub.set([GitHub.latest: .status(503)]) }
fresh("a redirect elsewhere", "unknown address") { Stub.set([GitHub.latest: .redirect("https://example.com/splack-update.json")]) }
fresh("a redirect to HTTP", "unknown address") { Stub.set([GitHub.latest: .redirect("http://github.com/DreamyMemories/splack/releases/a")]) }
fresh("a redirect loop", "unknown address") { Stub.set([GitHub.latest: .redirect(GitHub.latest.absoluteString)]) }
fresh("the wrong app in a signed archive", invalidApp) {
    let wrong = zip(makeApp(Recipe(version: "0.3.1"), in: folder("wrong")))
    publish(wrong, manifest(wrong))
}
let future = Recipe(minimum: "99.0")
let futureZip = zip(makeApp(future, in: folder("future")))
fresh("a later macOS", "needs macOS 99.0") { publish(futureZip, manifest(futureZip, future)) }

let older = Mac(Recipe(version: "0.3.0", build: "5"))
publish(good, details)
output = try older.updater.download()
check(output.latest && !output.ready && output.version.isEmpty && older.names.isEmpty, "the same release is up to date")
let beforeReopen = Stub.requests.count
check(try older.updater.status().latest && older.updater.automatic().latest && Stub.requests.count == beforeReopen,
      "a verified current release stays current across relaunch without another request")
check(!older.updater.failed(UpdateFailure("offline")).latest, "a failed check never reports up to date")
var expired = older.updater
expired.now = { .now.addingTimeInterval(25 * 3_600) }
check(try !expired.status().latest, "an expired check cannot confirm the current version")
expired.now = { .now.addingTimeInterval(-3_600) }
check(try !expired.status().latest, "a future check cannot confirm the current version")
let newest = Mac(Recipe(version: "1.0.0", build: "1"))
check(try newest.updater.download().latest && newest.names.isEmpty, "an older release is never offered")

// Private storage
let redirected = Mac()
try files.createDirectory(at: redirected.base.appending(path: "Splack"), withIntermediateDirectories: true)
let elsewhere = folder("elsewhere")
try files.createSymbolicLink(at: redirected.updates, withDestinationURL: elsewhere)
refuses("update folder", "a linked folder is refused") { _ = try redirected.updater.download() }
check(try files.contentsOfDirectory(atPath: elsewhere.path).isEmpty, "and never written to")

// MARK: Places that cannot be replaced

func blocked(_ app: URL, _ mac: Mac) -> String {
    Installer(app: app, store: try! Store(base: mac.base), launcher: .direct).blocked() ?? ""
}
let place = Mac()
check(blocked(place.app, place).isEmpty, "an ordinary folder is fine")
chmod(place.folder.path, 0o500)
check(blocked(place.app, place).contains("can’t replace Splack"), "a folder without write access")
chmod(place.folder.path, 0o700)
chflags(place.app.path, UInt32(UF_IMMUTABLE))
check(blocked(place.app, place).contains("can’t replace Splack"), "a locked app")
chflags(place.app.path, 0)
let moved = folder("AppTranslocation").appending(path: "Splack.app")
check(blocked(URL(filePath: "/private/var/folders/x/AppTranslocation/1/d/Splack.app"), place).contains("Move Splack to Applications"), "a translocated copy")
check(blocked(moved, place).contains("moved or renamed"), "an app that is gone")
check(blocked(URL(filePath: "/System/Applications/Calculator.app"), place).contains("read-only"), "a read-only disk")

// MARK: Installing

func ready(_ recipe: Recipe = Recipe()) -> Mac {
    let mac = Mac()
    let data = zip(makeApp(recipe, in: folder("new")))
    publish(data, manifest(data, recipe))
    precondition((try? mac.updater.download().ready) == true)
    return mac
}
/// Runs the installer in this process, for the paths the real one takes only when something goes wrong.
func install(_ mac: Mac, for pid: pid_t, quit: Int = 5, start: Int = 10, launcher: Launcher = .direct, consent: Bool? = true, ready: () -> Bool) throws -> String {
    var installer = Installer(app: mac.app, store: try Store(base: mac.base), launcher: launcher)
    installer.quitSeconds = quit
    installer.startSeconds = start
    let envelope = try Data(contentsOf: mac.updates.appending(path: "ready.json"))
    let manifest = try SignedManifest.open(envelope, keys: [publicKey])
    return try installer.run(for: pid, manifest, archive: mac.updates.appending(path: manifest.archiveName)) { token in
        if let consent {
            let answer = consent ? token : "cancel:\(token)"
            try! installer.store.write(Data(answer.utf8), Installer.restartName)
        }
        return ready()
    }
}
func leftovers(_ mac: Mac) -> [String] { mac.names.filter { !$0.hasSuffix(".zip") && $0 != "ready.json" } }

// The whole path, with the real helper in its own processes
mac = ready()
mac.start("install", digest: String(repeating: "0", count: 64)).waitUntilExit()
check(mac.reply("reply")?.error.contains("downloaded update changed") == true, "a different release needs fresh confirmation")
check(mac.version == "0.2.0" && mac.text("launched").isEmpty && mac.settle().ready, "nothing is installed on stale confirmation")

mac = ready()
let app = mac.start("install")
app.waitUntilExit()
check(mac.reply("reply")?.leaving == true && mac.reply("reply")?.error == "", "Splack is told to quit: \(mac.text("reply"))")
output = mac.settle()
check(mac.version == "0.3.0" && mac.valid, "the new version is in place")
check(mac.text("launched") == "good 0.3.0;" && output.outcome == "Updated to Splack 0.3.0.", "it was opened once: \(output.outcome)")
check(mac.names.isEmpty && !output.ready, "the previous version and the archive are gone")

mac = ready(Recipe(mode: "crash"))
mac.start("install").waitUntilExit()
output = mac.settle()
check(mac.version == "0.2.0" && mac.valid, "a version that cannot start is rolled back")
check(output.outcome.contains("couldn’t start, so Splack 0.2.0 was put back"), "and explained: \(output.outcome)")
check(mac.text("launched") == "crash 0.3.0;good 0.2.0;" && leftovers(mac).isEmpty, "the previous version is open again")
check(output.ready, "the archive is still there to look at")

// Refused before anything changes
mac = ready()
var running = mac.start("wait")
let other = mac.start("wait")
refuses("Another copy of Splack is open", "two copies") { _ = try install(mac, for: running.processIdentifier) { true } }
other.terminate(); other.waitUntilExit()
refuses("Open Splack to install", "a process that is not this app") { _ = try install(mac, for: getpid()) { true } }
refuses("Open Splack to install", "no process") { _ = try install(mac, for: 1) { true } }
refuses("Nothing changed", "Splack went away") { _ = try install(mac, for: running.processIdentifier) { false } }
check(try install(mac, for: running.processIdentifier, consent: false) { true }.contains("Restart cancelled"), "new unsaved work cancels the restart")
check(try install(mac, for: running.processIdentifier, quit: 1) { true }.contains("didn’t quit in time"), "Splack stays open")
check(running.isRunning && mac.version == "0.2.0" && leftovers(mac).isEmpty && mac.text("launched").isEmpty, "nothing changed and nothing was opened")
try Data("an earlier attempt".utf8).write(to: mac.updates.appending(path: Installer.restartName))
check(try install(mac, for: running.processIdentifier, consent: nil) { running.terminate(); return true }.contains("wasn’t confirmed"), "a normal exit and a stale receipt cannot install")
check(mac.version == "0.2.0" && leftovers(mac).isEmpty && mac.text("launched").isEmpty, "the old app is unchanged")
running = mac.start("wait")

// Failures after Splack has quit
check(try install(mac, for: running.processIdentifier) { running.terminate(); chmod(mac.folder.path, 0o500); return true }
    .contains("can’t replace Splack in its current folder"), "the folder became read-only")
chmod(mac.folder.path, 0o700)
check(mac.version == "0.2.0" && mac.valid && leftovers(mac).isEmpty, "the previous version is unchanged")

// An access rule that ordinary permission checks do not show, much like macOS protecting an app.
mac = ready()
running = mac.start("wait")
check(try install(mac, for: running.processIdentifier) {
    precondition(tool("/bin/chmod", ["+a", "everyone deny delete", mac.app.path]))
    running.terminate()
    return true
}.contains("macOS didn’t allow Splack to replace itself"), "macOS refuses the exchange")
tool("/bin/chmod", ["-N", mac.app.path])
check(mac.version == "0.2.0" && mac.valid && leftovers(mac).isEmpty && mac.text("launched") == "good 0.2.0;", "the previous version is opened again, unchanged")
check(try mac.updater.status().ready, "and the archive can still be shown in Finder")

mac = ready()
running = mac.start("wait")
let aside = mac.folder.appending(path: "Moved.app")
check(try install(mac, for: running.processIdentifier) {
    try! files.moveItem(at: mac.app, to: aside)
    try! files.copyItem(at: aside, to: mac.app)
    running.terminate()
    return true
}.contains("moved or replaced"), "the app was swapped while closing")
check(mac.version == "0.2.0" && files.fileExists(atPath: aside.path), "both copies are left alone")

mac = ready(Recipe(mode: "silent"))
running = mac.start("wait")
check(try install(mac, for: running.processIdentifier, start: 1) { running.terminate(); return true }.contains("kept until it opens"), "a slow start is not a crash")
check(mac.version == "0.3.0" && mac.names.contains { $0.hasPrefix("install-") }, "it is not replaced while it is open, and the old version is kept")
let bystander = makeApp(Recipe(version: "0.2.0", build: "4"), in: folder("bystander"))
_ = try Updater(app: bystander, keys: [publicKey], base: mac.base, launcher: .direct).status()
check(mac.names.contains { $0.hasPrefix("install-") }, "another copy of Splack does not discard it")
check(try mac.updater.status().version.isEmpty && mac.names.isEmpty, "the first report does")

// A quarantine attribute is neither removed nor added
mac = ready()
running = mac.start("wait")
let mark = "0081;00000000;Splack;"
_ = mark.withCString { setxattr(mac.updates.appending(path: details.archiveName).path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
// Never run a quarantined app here: macOS would ask about it on screen.
nonisolated(unsafe) var opened: [Bool] = []
let gatekeeper = Launcher(open: { app in
    let quarantined = getxattr(app.path, "com.apple.quarantine", nil, 0, 0, 0) > 0
    opened.append(quarantined)
    return quarantined ? nil : 1
}, isRunning: { _ in true })
check(try install(mac, for: running.processIdentifier, launcher: gatekeeper) { running.terminate(); return true }.contains("0.2.0 was put back"), "macOS may refuse the new version")
check(opened == [true, false] && mac.version == "0.2.0" && mac.valid, "its quarantine is kept, and the previous version comes back")
mac = ready()
check(getxattr(mac.updates.appending(path: details.archiveName).path, "com.apple.quarantine", nil, 0, 0, 0) < 0, "none is invented")

// Only the app that was just installed can say that it started
let store = try Store(base: mac.base)
let pending = Installer.Pending(app: mac.app.path, version: "0.2.0", build: 4, token: "T")
for (name, wrong) in [("path", Installer.Pending(app: "/elsewhere/Splack.app", version: "0.2.0", build: 4, token: "T")),
                      ("version", Installer.Pending(app: mac.app.path, version: "0.3.0", build: 4, token: "T"))] {
    try store.write(JSONEncoder().encode(wrong), Installer.pendingName)
    Installer.reportStart(try AppBundle(mac.app), store)
    check(store.read(Installer.startedName) == nil, "another \(name) does not count")
}
try store.write(JSONEncoder().encode(pending), Installer.pendingName)
let held = try store.lock()
_ = try mac.updater.status()
check(store.read(Installer.startedName) == Data("T".utf8), "a start is reported while the installer holds the lock")
check(mac.names.contains(Installer.pendingName), "and nothing is cleaned up under it")
refuses("Another copy of Splack is updating", "one operation at a time") { _ = try store.lock() }
withExtendedLifetime(held) {}

// MARK: Signing a release

final class Memory: KeyStore {
    var key: Data?
    var reads = 0
    func load() -> Data? { reads += 1; return key }
    func add(_ new: Data) { precondition(key == nil); key = new }
}
let memory = Memory()
let signer = Signer(store: memory)
let release = folder("dist").appending(path: details.archiveName)
try good.write(to: release)
refuses("no release key", "sign without a key") { _ = try signer.sign(release, pinned: []) }
let made = try signer.createKey()
check(try signer.publicKey() == made && Data(base64Encoded: made)?.count == 32, "a new key")
refuses("already exists", "never replace a key") { _ = try signer.createKey() }
refuses("does not pin", "a build that could not update again") { _ = try signer.sign(release, pinned: []) }
refuses("does not pin", "a source checkout ahead of the build") { _ = try signer.sign(release, pinned: [made]) }

// This key is compiled into a real updater the way a release pins it. It is never run.
let releaseKey = try Data(contentsOf: tools.appending(path: "signing-key"))
memory.key = releaseKey
let pinned = try signer.publicKey()
let pinnedApp = makeApp(in: folder("pinned")) { app in
    addNotes(app)
    let helper = app.appending(path: "Contents/MacOS/updater")
    try! files.removeItem(at: helper)
    try! files.copyItem(at: tools.appending(path: "updater-pinned"), to: helper)
}
let pinnedZip = zip(pinnedApp)
try pinnedZip.write(to: release)
let previousReads = memory.reads
let (signed, json) = try signer.sign(release, pinned: [pinned])
var expectedNotes = manifest(pinnedZip)
expectedNotes.changes = [highlight]
check(signed == expectedNotes && json.lastPathComponent == "splack-update.json", "the signer takes the release notes from the archive")
check(try Signer.verify(json, release, keys: [pinned]) == signed, "it verifies")
check(memory.reads == previousReads + 1, "one Keychain read to sign, none to verify")
check(try !Data(contentsOf: json).contains(memory.key!) && !String(contentsOf: json, encoding: .utf8).contains(memory.key!.base64EncodedString()), "without the private key")
refuses("signature isn’t valid", "verify with another key") { _ = try Signer.verify(json, release, keys: [publicKey]) }
let renamed = release.deletingLastPathComponent().appending(path: "Splack-0.3.0-abc123-macos-arm64.zip")
try pinnedZip.write(to: renamed)
refuses("to be named Splack-0.3.0-macos-arm64.zip", "a name Splack would not find") { _ = try signer.sign(renamed, pinned: [pinned]) }
try good.write(to: release)
refuses("do not match", "verify another archive") { _ = try Signer.verify(json, release, keys: [pinned]) }
try Data("unreadable ZIP".utf8).write(to: release)
refuses("do not match", "check signed bytes before attempting to open a ZIP") { _ = try Signer.verify(json, release, keys: [pinned]) }

mac = Mac()
mac.updater = Updater(app: mac.app, keys: [pinned], base: mac.base, launcher: .direct, configuration: mac.updater.configuration)
publish(pinnedZip, signed)
Stub.set([GitHub.latest: .data(try Data(contentsOf: json), declared: true), GitHub.archive(signed): .data(pinnedZip, declared: true)])
let releaseCheck = try mac.updater.check()
check(releaseCheck.changes == [highlight] && releaseCheck.build == 5 && !releaseCheck.ready, "show the verified highlights before download")
let countBeforeStatus = Stub.requests.count
let checkedOffline = try mac.updater.status()
check(checkedOffline.version == signed.version && checkedOffline.build == signed.build && checkedOffline.changes == [highlight],
      "the last check survives relaunch without a download")
check(!checkedOffline.ready && checkedOffline.sha256.isEmpty && Stub.requests.count == countBeforeStatus,
      "cached notes cannot authorize an installation or trigger a request")
let stateFile = mac.updates.appending(path: "state.json")
let cleanState = try Data(contentsOf: stateFile)
let foreignEnvelope = try SignedManifest.seal(withNotes, with: second)
try JSONEncoder().encode(["envelope": foreignEnvelope]).write(to: stateFile, options: .atomic)
let ignored = try mac.updater.status()
check(ignored.version.isEmpty && ignored.changes.isEmpty && !ignored.ready, "cached notes are verified with the pinned key")
try cleanState.write(to: stateFile, options: .atomic)
let downloaded = try mac.updater.download()
check(downloaded.ready && downloaded.changes == [highlight], "Splack accepts what the tool signed")
check(try mac.updater.status().changes == [highlight], "a staged release retains its notes offline")
var newerNotes = signed
newerNotes.version = "0.3.1"
newerNotes.changes = [ReleaseChange(title: "Drafts", detail: "Restore more drafts.")]
let testKey = try Curve25519.Signing.PrivateKey(rawRepresentation: releaseKey)
let nextEnvelope = try SignedManifest.seal(newerNotes, with: testKey)
Stub.set([GitHub.latest: .data(nextEnvelope, declared: true)])
let nextCheck = try mac.updater.check()
let nextStatus = try mac.updater.status()
check(nextStatus.version == nextCheck.version && nextStatus.changes == newerNotes.changes,
      "offline status shows a newer checked release even with a previous download")
check(!nextStatus.ready && nextStatus.sha256.isEmpty && Stub.requests.count == 1,
      "a previous archive cannot authorize the new release")
Stub.set([GitHub.latest: .data(try SignedManifest.seal(details, with: testKey), declared: true)])
check(try mac.updater.check().changes == [highlight], "an equal version cannot displace staged notes")
let retained = try mac.updater.status()
check(retained.ready && retained.sha256 == signed.sha256 && retained.changes == [highlight], "the earlier download is intact")

print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
