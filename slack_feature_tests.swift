// Offline tests for slack_features.swift. HTTP is stubbed, and files go to a temporary folder.
// They never touch the Keychain, the real cache, a token, a panel or the network.
//
//   d=$(mktemp -d) && sed '/^let output = await run/,$d' slack.swift > "$d/main.swift" \
//     && cat slack_feature_tests.swift >> "$d/main.swift" \
//     && swiftc -D SLACK_TESTS "$d/main.swift" slack_features.swift -o "$d/tests" && "$d/tests"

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

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let answer = Self.lock.withLock { Self.recorded.append(request); return Self.handler(request.url!) }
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

try? FileManager.default.removeItem(at: folder)
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
