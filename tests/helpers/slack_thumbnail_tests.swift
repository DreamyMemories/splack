// Offline tests for image previews in Slack. HTTP is stubbed, the token is made up, and nothing touches
// the Keychain or the real cache.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS
import ImageIO
import UniformTypeIdentifiers

final class Stub: URLProtocol {
    struct Answer {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]
        var breaks = false  // the connection drops after the body
        var timeout = false
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    nonisolated(unsafe) private static var handler: (URL) -> Answer? = { _ in nil }

    static var calls: [URLRequest] { lock.withLock { recorded } }
    static var links: [String] { calls.map { $0.url!.absoluteString } }
    /// Returning nil simulates a dropped connection.
    static func answer(_ new: @escaping (URL) -> Answer?) { lock.withLock { recorded = []; handler = new } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let answer = Self.lock.withLock { Self.recorded.append(request); return Self.handler(url) }
        guard let answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if answer.timeout {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!
        if let location = answer.headers["Location"] {
            var next = request
            next.url = URL(string: location)
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        if answer.breaks {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name)") }
}

/// Each color is one frame.
func sample(
    _ width: Int, _ height: Int, type: UTType = .png, colors: [CGColor] = [CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)],
    orientation: Int = 1
) -> Data {
    let data = NSMutableData()
    let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, colors.count, nil)!
    for color in colors {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        CGImageDestinationAddImage(
            output, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    }
    CGImageDestinationFinalize(output)
    return data as Data
}

func shape(_ png: Data?) -> [Int] {
    guard let png, png.starts(with: [0x89, 0x50, 0x4E, 0x47]), let image = NSBitmapImageRep(data: png) else { return [] }
    return [image.pixelsWide, image.pixelsHigh]
}

let host = "https://files.slack.com/"
/// A 4000 by 3000 photo with every usual thumbnail, as Slack describes it.
func photo(_ changes: [String: Any?] = [:]) -> [String: Any] {
    var file: [String: Any] = [
        "id": "F1", "name": "a.jpg", "size": 9_000_000, "mode": "hosted", "mimetype": "image/jpeg", "filetype": "jpg",
        "is_external": false, "url_private": host + "original", "original_w": 4000, "original_h": 3000,
        "thumb_64": host + "64", "thumb_80": host + "80", "thumb_160": host + "160",
    ]
    for (side, height) in [(360, 270), (480, 360), (720, 540), (960, 720)] {
        file["thumb_\(side)"] = host + "\(side)"
        file["thumb_\(side)_w"] = side
        file["thumb_\(side)_h"] = height
    }
    for (key, value) in changes { file[key] = value }
    return file
}
let noThumbnails: [String: Any?] = Dictionary(
    uniqueKeysWithValues: [64, 80, 160, 360, 480, 720, 960].map { ("thumb_\($0)", nil) })
func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
func file(_ changes: [String: Any?] = [:]) -> SlackFile {
    try! JSONDecoder().decode(SlackFile.self, from: json(photo(changes)))
}
func source(_ size: ThumbnailSize, _ changes: [String: Any?] = [:]) -> String? {
    file(changes).previewSource(size).map { $0.url.lastPathComponent }
}

// Files in messages
func listed(_ changes: [String: Any?] = [:]) -> [UInt?] {
    slackFileInfo([file(changes)]).flatMap { [$0.width, $0.height] }
}
check(listed() == [4000, 3000], "original size")
check(listed(["original_w": nil]) == [720, 540], "thumbnail size when the original is unknown")
check(listed(["original_w": -4, "original_h": "x"]) == [720, 540], "invalid sizes are ignored")
for (name, changes) in [
    ("a PDF", ["mimetype": "application/pdf"]), ("a video", ["mimetype": "video/mp4"]), ("no type", ["mimetype": nil]),
    ("a large original alone", noThumbnails),
] as [(String, [String: Any?])] {
    check(listed(changes) == [nil, nil], "\(name) is listed without a preview")
}
check(listed(["is_external": true]) == [] && file(["is_external": true]).previewSource(.tiny) == nil, "remote files")
let plain = String(decoding: try JSONEncoder().encode(slackFileInfo([file(["mimetype": "text/plain"])])), as: UTF8.self)
check(!plain.contains("width") && !plain.contains("height") && !plain.contains("files.slack"), "omitted: \(plain)")

// Choosing an image
check(source(.tiny) == "360" && source(.display) == "720", "small for a blur, large to look at")
check(source(.tiny, ["original_w": 3000]) == "64", "square thumbnails suit square images")
check(source(.display, ["original_w": 300, "original_h": 200, "thumb_360_w": 300, "thumb_360_h": 200]) == "360", "small images")
check(source(.display, [
    "original_w": 1000, "original_h": 4000, "thumb_480_w": 120, "thumb_480_h": 480, "thumb_720_w": 180, "thumb_720_h": 720,
]) == "720", "tall images")
check(source(.display, ["thumb_720": "https://evil.example/720"]) == "480", "an untrusted thumbnail is skipped")
let small = noThumbnails.merging(["size": 9_000, "original_w": 50, "original_h": 40]) { $1 }
check(source(.display, small) == "original", "a small original")
for changes in [
    ["size": ThumbnailLimit.originalBytes + 1], ["size": nil], ["original_w": 19_000, "original_h": 19_000],
    ["original_w": nil], ["mimetype": "image/svg+xml"], ["url_private": "https://files.slack.com.evil.example/original"],
    ["url_private": "http://files.slack.com/original"],
] as [[String: Any?]] {
    check(source(.display, small.merging(changes) { $1 }) == nil, "unsafe original: \(changes)")
}

// Drawing
let display = ThumbnailSize.display.box, tiny = ThumbnailSize.tiny.box
for type in [UTType.png, .jpeg, .gif] {
    check(shape(previewPNG(sample(1600, 800, type: type), fitting: display)) == [720, 360], "wide \(type)")
    check(shape(previewPNG(sample(1600, 800, type: type), fitting: tiny)) == [12, 6], "tiny \(type)")
}
check(shape(previewPNG(sample(500, 1000), fitting: display)) == [270, 540], "tall")
check(shape(previewPNG(sample(20, 16), fitting: display)) == [20, 16], "never enlarged")
check(shape(previewPNG(sample(2_000, 1), fitting: tiny)) == [12, 1], "extreme shapes")
check(shape(previewPNG(sample(400, 200, type: .jpeg, orientation: 6), fitting: display)) == [200, 400], "turned upright")
let frames = sample(40, 40, type: .gif, colors: [
    CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1),
])
let still = previewPNG(frames, fitting: display).flatMap { NSBitmapImageRep(data: $0) }
let color = still?.colorAt(x: 20, y: 20)
check((color?.redComponent ?? 0) > 0.9 && (color?.blueComponent ?? 1) < 0.1, "the first frame")
let clear = previewPNG(sample(40, 40, colors: [CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)]), fitting: display)
check(clear.flatMap { NSBitmapImageRep(data: $0) }?.colorAt(x: 5, y: 5)?.alphaComponent == 0, "transparency is kept")
check(previewPNG(sample(8, 8, type: .tiff), fitting: tiny) == nil, "other formats are refused")
check(previewPNG(sample(2_001, 2_000), fitting: tiny) == nil, "too many pixels")
check(previewPNG(sample(8, 8).prefix(20), fitting: tiny) == nil && previewPNG(Data(), fitting: tiny) == nil, "damaged images")

// Tiny images sent with a message
func inlined(_ text: Any?, _ changes: [String: Any?] = [:]) -> String? {
    slackFileInfo([file(changes.merging(["thumb_tiny": text]) { $1 })]).first?.tiny
}
let encoded = sample(48, 36, type: .jpeg).base64EncodedString()
for text in [encoded, "data:image/jpeg;base64," + encoded] {
    let png = inlined(text).flatMap { Data(base64Encoded: $0) }
    check(shape(png) == [12, 9] && (png?.count ?? .max) < 2_048, "inline image: \(png?.count ?? 0) bytes")
}
for text in [
    nil, 7, "", "AwAwADCkKKUUALikp3akoA==", "not base64!", "data:image/png," + encoded, "https://files.slack.com/tiny",
    String(encoded.prefix(80)), sample(8, 8, type: .tiff).base64EncodedString(), sample(400, 400).base64EncodedString(),
    encoded + String(repeating: "A", count: ThumbnailLimit.inlineCharacters),
] as [Any?] {
    check(inlined(text) == nil && listed(["thumb_tiny": text]) == [4000, 3000], "ignored: \(String(describing: text).prefix(40))")
}
check(inlined(encoded, ["mimetype": "application/pdf"]) == nil, "only images have a tiny preview")

// The whole command
let token = "xoxp-test"
setenv("SLACK_TOKEN", token, 1)
TestHooks.protocols = [Stub.self]
typealias Fetch = (URL) -> Stub.Answer?
func slack(_ size: String, info: [String: Any?] = [:], image: @escaping Fetch) async -> Output {
    let reply = json(["ok": true, "file": photo(info)])
    Stub.answer { $0.host == "slack.com" ? Stub.Answer(body: reply) : image($0) }
    return await run(["thumbnail", "F1", size])
}
let picture = sample(720, 540, type: .jpeg)
let info = "https://slack.com/api/files.info?file=F1"

for (size, link, expected) in [("tiny", "360", [12, 9]), ("display", "720", [720, 540])] {
    let output = await slack(size) { _ in Stub.Answer(body: picture) }
    check(output.error.isEmpty && shape(output.thumbnail.flatMap { Data(base64Encoded: $0) }) == expected, "\(size): \(output.error)")
    check(Stub.links == [info, host + link], "\(size) requests: \(Stub.links)")
    check(Stub.calls.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer " + token }, "authorized")
    check(Stub.calls.allSatisfy { $0.httpMethod == "GET" }, "read only")
}
check(!FileManager.default.fileExists(atPath: TestHooks.cache.path), "nothing is saved")

// Explicit previews: inspect the file again, then read only the bounded, trusted image.
func opened(_ changes: [String: Any?] = [:], _ answer: Stub.Answer) async -> Output {
    let reply = json(["ok": true, "file": photo(changes)])
    Stub.answer { $0.host == "slack.com" ? Stub.Answer(body: reply) : answer }
    return await run(["preview", "F1"])
}
let tallJPEG = sample(4000, 1000, type: .jpeg, orientation: 6)
let openedPhoto = await opened([:], Stub.Answer(body: tallJPEG))
check(openedPhoto.error.isEmpty && shape(openedPhoto.thumbnail.flatMap { Data(base64Encoded: $0) }) == [640, 2560],
      "the viewer gets a larger upright still: \(openedPhoto.error)")
check(Stub.links == [info, host + "original"] &&
      Stub.calls.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer " + token },
      "one authorized original, on demand")
check(slackFileInfo([file(noThumbnails)]).first?.image == true, "an image without a thumbnail still opens")
check(slackFileInfo([file(["mimetype": "application/pdf"])]).first?.image == nil, "non-images keep download")
check(shape(Shots.preview(sample(2048, 2048)).flatMap { Data(base64Encoded: $0) }) == [1800, 1800], "square images stay within the decoded pixel limit")
check(Shots.preview(Data(count: Shots.Limit.previewBytes + 1)) == nil, "too many source bytes")
check(Shots.preview(sample(30_001, 1)) == nil, "extreme source dimensions are rejected")
check(shape(Shots.preview(frames).flatMap { Data(base64Encoded: $0) }) == [40, 40], "an animated GIF opens as a still")
let smallerPhoto = await opened(["size": Shots.Limit.previewBytes + 1], Stub.Answer(body: picture))
check(smallerPhoto.error.isEmpty && Stub.links == [info, host + "960"], "oversized files use a Slack rendition")
let externalPhoto = await opened(["url_private": "https://not-slack.example/a", "thumb_960": "http://files.slack.com/b"],
                                 Stub.Answer(body: picture))
check(externalPhoto.error.isEmpty && Stub.links == [info, host + "720"], "untrusted addresses are skipped")
for changes in [["id": "F2"], ["mode": "tombstone"], ["is_external": true], ["mimetype": "application/pdf"],
                noThumbnails.merging(["size": Shots.Limit.previewBytes + 1]) { $1 }] as [[String: Any?]] {
    let out = await opened(changes, Stub.Answer(body: picture))
    check(out.thumbnail == nil && !out.error.isEmpty && Stub.links == [info], "an unavailable original stays private")
}
for answer in [Stub.Answer(status: 302, headers: ["Location": "https://untrusted.example/"]),
               Stub.Answer(headers: ["Content-Length": "\(Shots.Limit.previewBytes + 1)"]),
               Stub.Answer(body: Data("not a picture".utf8)), Stub.Answer(body: picture, headers: ["Content-Type": "text/html"])] {
    let out = await opened([:], answer)
    check(out.thumbnail == nil && !out.error.isEmpty && Stub.links == [info, host + "original"], "invalid preview bytes or redirect")
}
check(!FileManager.default.fileExists(atPath: TestHooks.cache.path), "opening a photo leaves no cache")

// Download is the only action that should ask for a destination. Exercise the real
// transfer and replacement, with a private, disposable stand-in for the save panel.
do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("slack-download-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appendingPathComponent("test.jpg")
    let before = Data("prior contents".utf8)
    try before.write(to: saved)
    let reply = json(["ok": true, "file": photo(["url_private_download": host + "save"])])
    Stub.answer { url in Stub.Answer(body: url.host == "slack.com" ? reply : tallJPEG) }
    do {
        _ = try await download("F1", token: token) { _ in throw SlackError.usage("download cancelled") }
        check(false, "cancelled the save panel")
    } catch {
        check(describe(error) == "download cancelled" && Stub.links == [info] && (try? Data(contentsOf: saved)) == before,
              "cancel closes the panel before the file transfer")
    }
    Stub.answer { url in Stub.Answer(body: url.host == "slack.com" ? reply : tallJPEG) }
    let savedReply = try await download("F1", token: token) { name in
        check(name == "a.jpg", "save suggests the original filename")
        return saved
    }
    check(savedReply.error.isEmpty && savedReply.thumbnail == nil && Stub.links == [info, host + "save"] &&
          (try? Data(contentsOf: saved)) == tallJPEG, "Download saves the original exactly once")
    let quarantine = try saved.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
    check(quarantine?[kLSQuarantineAgentNameKey as String] as? String == "Splack", "download retains macOS quarantine")
    let mismatched = json(["ok": true, "file": photo(["id": "F2"])])
    Stub.answer { _ in Stub.Answer(body: mismatched) }
    let refused = try? await download("F1", token: token) { _ in check(false, "wrong file must not open a panel"); return saved }
    check(refused == nil && Stub.links == [info], "mismatched file IDs never reach the save panel")
}

func fails(_ text: String, _ requests: Int, info: [String: Any?] = [:], line: Int = #line, image: @escaping Fetch) async {
    let output = await slack("display", info: info, image: image)
    check(output.thumbnail == nil && output.error.contains(text), "expected \(text): \(output.error)", line: line)
    check(!output.error.contains("files.slack.com") && !output.error.contains(token), "private error", line: line)
    check(Stub.calls.count == requests, "requests: \(Stub.links)", line: line)
}
let unused: Fetch = { _ in Stub.Answer(body: picture) }
await fails("unexpected response", 1, info: ["id": "F2"], image: unused)
await fails("no longer available", 1, info: ["mode": "tombstone"], image: unused)
await fails("no preview", 1, info: ["is_external": true], image: unused)
await fails("no preview", 1, info: ["mimetype": "text/plain"], image: unused)
await fails("no preview", 1, info: noThumbnails, image: unused)
await fails("HTTP 403", 2) { _ in Stub.Answer(status: 403) }
await fails("HTTP 302", 2) { _ in Stub.Answer(status: 302, headers: ["Location": "https://evil.example/a"]) }
await fails("files:read", 2) { _ in Stub.Answer(body: Data("<html>".utf8), headers: ["Content-Type": "text/html"]) }
await fails("HTTP 403", 2) { _ in Stub.Answer(status: 403, headers: ["Content-Length": "\(ThumbnailLimit.bytes + 1)"]) }
await fails("files:read", 2) { _ in Stub.Answer(body: Data(count: ThumbnailLimit.bytes + 1), headers: ["Content-Type": "text/html"]) }
await fails("timed out", 2) { _ in Stub.Answer(timeout: true) }
await fails("cannot be shown", 2) { _ in Stub.Answer(body: Data("junk".utf8)) }
await fails("too large", 2) { _ in Stub.Answer(body: Data(count: ThumbnailLimit.bytes + 1)) }
await fails("too large", 2) { _ in Stub.Answer(headers: ["Content-Length": "\(ThumbnailLimit.bytes + 1)"]) }
await fails("too large", 2, info: small) { _ in Stub.Answer(body: Data(count: ThumbnailLimit.originalBytes + 1)) }
await fails("transfer failed", 2) { _ in Stub.Answer(body: picture.prefix(100), breaks: true) }
await fails("transfer failed", 2) { _ in nil }

for (code, extra) in [("missing_scope", #","needed":"files:read""#), ("file_not_found", "")] {
    Stub.answer { _ in Stub.Answer(body: Data(#"{"ok":false,"error":"\#(code)"\#(extra)}"#.utf8)) }
    let output = await run(["thumbnail", "F1", "tiny"])
    check(output.thumbnail == nil && output.error.contains(code) && Stub.calls.count == 1, output.error)
    check(extra.isEmpty || output.error.contains("files:read"), "names the missing scope")
}

Stub.answer { _ in nil }
for arguments in [
    ["thumbnail"], ["thumbnail", "F1"], ["thumbnail", "F1", "large"], ["thumbnail", "C1", "tiny"],
    ["thumbnail", host + "360", "tiny"], ["thumbnail", "F1/../x", "tiny"], ["thumbnail", "F1", "tiny", "x"],
] {
    let output = await run(arguments)
    check(output.error.contains("thumbnail FILE_ID") && Stub.calls.isEmpty, "accepted \(arguments)")
}
Stub.answer { _ in Stub.Answer(body: Data(#"{"ok":true,"user_id":"U1","team_id":"T1"}"#.utf8)) }
let other = await run(["--account=" + String(repeating: "0", count: 32), "thumbnail", "F1", "tiny"])
check(other.accountChanged == true && Stub.links == ["https://slack.com/api/auth.test"], "another account's file is not requested")
Stub.answer { _ in Stub.Answer(body: Data(#"{"ok":true,"user_id":"U1","team_id":"T1"}"#.utf8)) }
let wrongViewer = await run(["--account=" + String(repeating: "0", count: 32), "preview", "F1"])
check(wrongViewer.accountChanged == true && Stub.links == ["https://slack.com/api/auth.test"], "account checked before preview")
Stub.answer { _ in nil }
for args in [["preview"], ["preview", "C1"], ["preview", "F1/../x"], ["preview", host + "360"], ["preview", "F1", "F2"]] {
    let out = await run(args)
    check(!out.error.isEmpty && Stub.calls.isEmpty, "refuses an invalid preview command")
}

try? FileManager.default.removeItem(at: TestHooks.cache)
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
