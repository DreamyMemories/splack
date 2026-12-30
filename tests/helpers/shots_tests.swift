// Offline tests for attachments waiting in the composer. Every file is made here, in a temporary folder.
// Nothing reads the clipboard, the Keychain or the network.
//
// Run with sh scripts/test-helpers.sh.

#if SLACK_TESTS
import ImageIO
import UniformTypeIdentifiers

var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAILED line \(line): \(name)") }
}
func problem(_ work: () throws -> Void) -> String {
    do { try work(); return "" } catch { return describe(error) }
}

let files = FileManager.default
let folder = files.temporaryDirectory.appendingPathComponent("splack-shots-tests-\(UUID().uuidString)", isDirectory: true)
try files.createDirectory(at: folder, withIntermediateDirectories: true)
let session = folder.appendingPathComponent("root/session", isDirectory: true)
let shots = Shots(directory: session)

/// Four colored quarters: red, green, blue, white from the top left.
func picture(_ width: Int, _ height: Int, _ type: UTType = .png, orientation: Int = 1, frames: Int = 1) -> Data {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let half = (CGFloat(width) / 2, CGFloat(height) / 2)
    for (x, y, color) in [(0, 1, (1.0, 0.0, 0.0)), (1, 1, (0, 1, 0)), (0, 0, (0, 0, 1)), (1, 0, (1, 1, 1))] as [(CGFloat, CGFloat, (CGFloat, CGFloat, CGFloat))] {
        context.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        context.fill([CGRect(x: x * half.0, y: y * half.1, width: half.0, height: half.1)])
    }
    let data = NSMutableData()
    let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil)!
    for _ in 0..<frames {
        CGImageDestinationAddImage(output, context.makeImage()!, [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 51.5, kCGImagePropertyGPSLatitudeRef: "N"],
        ] as CFDictionary)
    }
    CGImageDestinationFinalize(output)
    return data as Data
}
func pixel(_ data: Data, _ x: Int, _ y: Int) -> [Int] {
    let source = CGImageSourceCreateWithData(data as CFData, nil)!, image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    var bytes = [UInt8](repeating: 0, count: 4)
    let context = CGContext(
        data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.draw(image, in: CGRect(x: -x, y: y + 1 - image.height, width: image.width, height: image.height))
    return bytes[0..<3].map(Int.init)
}
func close(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) < 12 } }
func edits(_ json: String) -> ShotEdits { try! JSONDecoder().decode(ShotEdits.self, from: Data(json.utf8)) }
func mode(_ url: URL) -> Int { (try? files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0 }
func stored() -> Set<String> { Set((try? files.contentsOfDirectory(atPath: session.path)) ?? []) }

// Pasted images
let png = picture(400, 200)
let shot = try shots.add(image: png)
check(shot.width == 400 && shot.height == 200 && shot.editable && !shot.edited && shot.size == UInt(png.count), "pasted image \(shot)")
check(shot.name.wholeMatch(of: #/Screenshot \d{4}-\d\d-\d\d at \d\d\.\d\d\.\d\d\.png/#) != nil, "name \(shot.name)")
check(Shots.isID(shot.id) && mode(session) == 0o700 && mode(session.deletingLastPathComponent()) == 0o700, "private folder")
check(stored() == ["\(shot.id).src", "\(shot.id).json"] && stored().allSatisfy { mode(session.appendingPathComponent($0)) == 0o600 }, "private files")
check(try Data(contentsOf: shots.outgoing(shot.id).file) == png, "the image as it was pasted")
let small = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(Data(base64Encoded: shot.thumb)! as CFData, nil)!, 0, nil)!
check(small.width == 128 && small.height == 64, "thumbnail \(small.width)x\(small.height)")
for bad in [Data(), Data("hello".utf8), picture(40, 40, .jpeg), png.prefix(20)] {
    check(!problem { _ = try shots.add(image: bad) }.isEmpty, "refuses \(bad.count) bytes")
}
check(stored().count == 2, "refused images leave nothing")

// Edits always start again from the original
let covered = try shots.edit(shot.id, edits(#"{"marks":[{"kind":"redact","points":[1000,1000,2000,4000]}]}"#))
var out = try Data(contentsOf: shots.outgoing(shot.id).file)
check(try covered.edited && covered.width == 400 && mode(shots.outgoing(shot.id).file) == 0o600, "edited")
check(pixel(out, 60, 50) == [0, 0, 0] && close(pixel(out, 20, 50), [255, 0, 0]) && close(pixel(out, 300, 150), [255, 255, 255]), "only the covered part is black")
let cropped = try shots.edit(shot.id, edits(#"{"crop":[5000,5000,10000,10000]}"#))
out = try Data(contentsOf: shots.outgoing(shot.id).file)
check(cropped.width == 200 && cropped.height == 100 && pixel(out, 5, 5) == [255, 255, 255] && pixel(out, 195, 95) == [255, 255, 255], "crop from the top left, without the earlier mark")
let marked = try shots.edit(shot.id, edits(#"{"marks":[{"kind":"box","points":[1000,1000,4000,4000]},{"kind":"arrow","points":[9000,9000,6000,6000]},{"kind":"pen","points":[0,0,100,100,500,900]}]}"#))
out = try Data(contentsOf: shots.outgoing(shot.id).file)
check(marked.width == 400 && close(pixel(out, 240, 120), [255, 59, 48]) && close(pixel(out, 100, 50), [255, 0, 0]), "box and arrow \(pixel(out, 240, 120))")
let viewed = try shots.view(shot.id)
check(viewed.width == 400 && close(pixel(Data(base64Encoded: viewed.thumb)!, 240, 120), [255, 255, 255]), "the editor shows the original")
let restored = try shots.edit(shot.id, edits("{}"))
check(!restored.edited && restored.size == UInt(png.count) && stored().count == 2, "no edits restores the original")
for bad in [#"{"crop":[0,0,0,5]}"#, #"{"crop":[0,0,10001,5]}"#, #"{"crop":[1,2]}"#, #"{"marks":[{"kind":"x","points":[0,0,1,1]}]}"#,
            #"{"marks":[{"kind":"box","points":[0,0,1]}]}"#, #"{"marks":[{"kind":"pen","points":[0,0]}]}"#, #"{"marks":[{"kind":"box","points":[-1,0,1,1]}]}"#,
            "{\"marks\":[" + Array(repeating: #"{"kind":"box","points":[0,0,1,1]}"#, count: 101).joined(separator: ",") + "]}"] {
    check(!problem { _ = try shots.edit(shot.id, edits(bad)) }.isEmpty, "refuses \(bad.prefix(60))")
}
check(!(try shots.outgoing(shot.id).name).isEmpty && stored().count == 2, "refused edits change nothing")

// Files
let photo = folder.appendingPathComponent("holiday.jpeg")
try picture(300, 200, .jpeg, orientation: 6).write(to: photo)
let notes = folder.appendingPathComponent("no\u{202E}tes.txt")
try Data("hello".utf8).write(to: notes)
let pair = try shots.add(paths: [photo.path, notes.path])
check(pair[0].width == 200 && pair[0].height == 300 && pair[0].editable, "upright size \(pair[0])")
check(pair[1].name == "notes.txt" && pair[1].size == 5 && pair[1].width == 0 && pair[1].thumb.isEmpty && !pair[1].editable, "plain file \(pair[1])")
try Data("changed".utf8).write(to: notes)
check(try Data(contentsOf: shots.outgoing(pair[1].id).file) == Data("hello".utf8), "a snapshot, whatever happens to the original")
_ = try shots.edit(pair[0].id, edits(#"{"crop":[0,0,5000,5000]}"#))
let edited = try shots.outgoing(pair[0].id)
let values = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(edited.file as CFURL, nil)!, 0, nil) as! [CFString: Any]
check(edited.name == "holiday.jpg" && values[kCGImagePropertyPixelWidth] as? Int == 100 && values[kCGImagePropertyGPSDictionary] == nil, "an edited photo keeps its type and loses its location")
check(try Data(contentsOf: photo) == picture(300, 200, .jpeg, orientation: 6), "the original is untouched")
let movie = folder.appendingPathComponent("loop.gif")
try picture(20, 20, .gif, frames: 3).write(to: movie)
let loop = try shots.add(paths: [movie.path])[0]
check(loop.width == 20 && !loop.editable && !loop.thumb.isEmpty, "animations are shown but not edited")
check(problem { _ = try shots.edit(loop.id, edits(#"{"crop":[0,0,5,5]}"#)) }.contains("cannot be edited"), "animations stay whole")

let before = stored()
let empty = folder.appendingPathComponent("empty"), link = folder.appendingPathComponent("link"), huge = folder.appendingPathComponent("huge")
try Data().write(to: empty)
try files.createSymbolicLink(at: link, withDestinationURL: notes)
files.createFile(atPath: huge.path, contents: nil)
try FileHandle(forWritingTo: huge).truncate(atOffset: UInt64(Shots.Limit.fileBytes) + 1)
for (path, reason) in [(empty.path, "empty"), (link.path, "ordinary"), (folder.path, "ordinary"), (huge.path, "200 MB"),
                       (folder.path + "/missing", "cannot read"), ("relative", "unreadable")] {
    let text = problem { _ = try shots.add(paths: [notes.path, path]) }
    check(text.contains(reason) && !text.contains(folder.path), "\(path.suffix(9)): \(text)")
}
check(!problem { _ = try shots.add(paths: Array(repeating: notes.path, count: 11)) }.isEmpty && !problem { _ = try shots.add(paths: []) }.isEmpty, "count")
check(stored() == before, "one refused file leaves none of its selection")

// Identifiers never become paths
for bad in ["", "..", "../../x", String(repeating: "a", count: 31), String(repeating: "A", count: 32), shot.id + "/", shot.id + "\n"] {
    check(!Shots.isID(bad) && problem { _ = try shots.outgoing(bad) }.contains("no longer available"), "ID \(bad)")
}
check((try? Shots.ids("\(shot.id),\(shot.id)")) == nil && (try? Shots.ids("")) == nil && (try? Shots.ids(shot.id)) == [shot.id], "lists of IDs")
shots.remove(shot.id)
check(problem { _ = try shots.outgoing(shot.id) }.contains("no longer available") && stored().count == before.count - 2, "removed")

// Folders of processes that are gone
let root = folder.appendingPathComponent("sweep")
let mine = Shots.session(getpid())!
for name in [mine, "\(getpid())-1-1", "999999-1-1", "junk"] {
    try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
}
Shots.sweep(root)
check(try files.contentsOfDirectory(atPath: root.path) == [mine], "only the live session stays")
let trap = folder.appendingPathComponent("trap")
try files.createSymbolicLink(at: trap, withDestinationURL: folder)
check(problem { _ = try Shots(directory: trap).add(image: png) }.contains("private folder"), "a link in place of the folder is refused")

// Commands
let account = "--account=" + String(repeating: "a", count: 32)
check(try Shots.run(AccountCommand(["list"])) == nil, "other verbs pass")
for bad in [[account, "shots", "clear"], ["shots"], ["shots", "edit"], ["shots", "drop", "x"], ["shots", "view", "../x"]] {
    check(!problem { _ = try Shots.run(AccountCommand(bad)) }.isEmpty, "refuses \(bad)")
}
let two = pair.map(\.id).joined(separator: ",")
let top = try ShareCommand(["share", "C1", "--files=" + two, "--mentions=U1"])
check(top?.files == pair.map(\.id) && top?.post == ["send", "C1", "--mentions=U1"], "share \(String(describing: top))")
let reply = try ShareCommand(["share", "C1", "1.000001", "--files=" + pair[0].id])
check(reply?.post == ["reply", "C1", "1.000001"], "share in a thread")
check(try ShareCommand(["send", "C1", "--files=" + two]) == nil, "send stays as it was")
for bad in [["share", "C1"], ["share", "--files=" + two], ["share", "C1", "--files="], ["share", "C1", "--files=../x"],
            ["share", "C1", "--files=\(two)", "a", "b"]] {
    check(!problem { _ = try ShareCommand(bad) }.isEmpty, "refuses \(bad)")
}

try? files.removeItem(at: folder)
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
