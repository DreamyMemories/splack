// Images and files waiting in the composer. See docs/ATTACHMENTS.md.
//
// `shots` never touches an account, the Keychain or the network. It copies what somebody pasted or
// dropped into a private temporary folder. Nothing leaves the Mac until `share`.
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One attachment as the app sees it. The app only ever holds the ID, never a path.
struct Shot: Encodable, Sendable {
    var id: String
    var name: String
    var size: UInt
    var width: UInt = 0  // pixels after any crop; 0 unless this is an image that can be shown
    var height: UInt = 0
    var editable = false
    var edited = false
    var thumb = ""  // a small PNG in base64
}

/// What the editor asks for. Points run from 0 to 10,000 across the upright, uncropped image, so the
/// same marks fit the preview and the full-size original.
struct ShotEdits: Decodable {
    struct Mark: Decodable {
        var kind: String
        var points: [Int]
    }
    var crop: [Int] = []  // left, top, right, bottom; empty keeps everything
    var marks: [Mark] = []

    private enum Key: CodingKey { case crop, marks }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        crop = try values.decodeIfPresent([Int].self, forKey: .crop) ?? []
        marks = try values.decodeIfPresent([Mark].self, forKey: .marks) ?? []
    }

    static let unit = 10_000
    static let marksLimit = 100
    static let pointsLimit = 8_000

    func check() throws {
        let points = marks.reduce(0) { $0 + $1.points.count }
        guard marks.count <= Self.marksLimit, points <= Self.pointsLimit else {
            throw Shots.Failure("too many marks on one image")
        }
        let inside = { (values: [Int]) in values.allSatisfy { (0...Self.unit).contains($0) } }
        guard crop.isEmpty || crop.count == 4 && inside(crop) && crop[0] < crop[2] && crop[1] < crop[3],
              marks.allSatisfy({ mark in
                  guard inside(mark.points), mark.points.count.isMultiple(of: 2) else { return false }
                  switch mark.kind {
                  case "box", "arrow", "redact": return mark.points.count == 4
                  case "pen": return mark.points.count >= 4
                  default: return false
                  }
              }) else { throw Shots.Failure("unreadable image edits") }
    }
}

struct Shots {
    struct Failure: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    enum Limit {
        static let files = 10  // in one message
        static let fileBytes = 200 * 1024 * 1024
        static let sessionBytes = 1024 * 1024 * 1024
        static let imageBytes = 64 * 1024 * 1024  // a pasted image arrives over stdin
        static let requestBytes = 256 * 1024
        static let imagePixels = 60_000_000
        static let thumbPixels = 128
        static let viewPixels = 1_400
        static let viewBytes = 5 * 1024 * 1024
        static let previewBytes = 16 * 1024 * 1024
        static let previewSide = 2_560
        static let previewPixels = 3_240_000
        static let nameBytes = 240
    }

    /// Kept beside each copy.
    private struct Record: Codable {
        var name: String
        var editable: Bool
        var outName: String?  // set once there is an edited copy
    }

    let directory: URL

    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("splack.shots", isDirectory: true)
    }

    /// Both helpers run as children of the app, so its process names the folder without being told.
    /// The start time keeps a reused process ID from adopting an old folder.
    static func current(parent: pid_t = getppid()) throws -> Shots {
        guard parent > 1, let name = session(parent) else { throw Failure("Splack is closing") }
        return Shots(directory: root.appendingPathComponent(name, isDirectory: true))
    }

    static func session(_ process: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return "\(process)-\(info.pbi_start_tvsec)-\(info.pbi_start_tvusec)"
    }

    // MARK: Commands

    /// Returns nil for any other verb.
    static func run(_ command: AccountCommand, input: FileHandle = .standardInput) throws -> [Shot]? {
        let arguments = command.arguments
        guard arguments.first == "shots" else { return nil }
        guard command.account == nil else { throw Failure("shots does not use an account") }
        let shots = try current()
        switch (arguments.dropFirst().first, arguments.count) {
        case ("add-files", 2):
            sweep(root)
            guard let paths = try? ShotCoding.decoder.decode([String].self, from: read(input, limit: Limit.requestBytes)) else {
                throw Failure("unreadable list of files")
            }
            return try shots.add(paths: paths)
        case ("add-image", 2):
            sweep(root)
            return [try shots.add(image: try read(input, limit: Limit.imageBytes))]
        case ("edit", 3):
            guard let edits = try? ShotCoding.decoder.decode(ShotEdits.self, from: read(input, limit: Limit.requestBytes)) else {
                throw Failure("unreadable image edits")
            }
            return [try shots.edit(arguments[2], edits)]
        case ("view", 3):
            return [try shots.view(arguments[2])]
        case ("drop", 3):
            for id in try ids(arguments[2]) { shots.remove(id) }
            return []
        case ("clear", 2):
            try? FileManager.default.removeItem(at: shots.directory)
            sweep(root)
            return []
        default:
            throw Failure("usage: shots add-files | add-image | edit ID | view ID | drop ID,ID | clear")
        }
    }

    /// Up to ten different IDs. The pattern also keeps them safe inside a path.
    static func ids(_ list: String) throws -> [String] {
        let ids = list.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard (1...Limit.files).contains(ids.count), Set(ids).count == ids.count, ids.allSatisfy(isID) else {
            throw Failure("a message takes 1 to \(Limit.files) attachments")
        }
        return ids
    }

    static func isID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Folders left by a Splack that crashed or was killed. A live process keeps its own.
    static func sweep(_ root: URL) {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: root.path)) ?? [] {
            guard let process = name.split(separator: "-").first.flatMap({ pid_t($0) }), session(process) == name else {
                try? files.removeItem(at: root.appendingPathComponent(name))
                continue
            }
        }
    }

    // MARK: Adding

    /// All or nothing, so one refused file never leaves half a selection behind.
    func add(paths: [String]) throws -> [Shot] {
        guard (1...Limit.files).contains(paths.count) else {
            throw Failure("attach up to \(Limit.files) files at a time")
        }
        var added: [Shot] = []
        do {
            for path in paths {
                guard path.hasPrefix("/"), !path.contains("\0") else { throw Failure("unreadable file name") }
                added.append(try add(file: URL(fileURLWithPath: path)))
            }
        } catch {
            for shot in added { remove(shot.id) }
            throw error
        }
        return added
    }

    /// Takes a snapshot, so later changes to the original cannot change what is sent.
    private func add(file: URL) throws -> Shot {
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard let values else { throw Failure("cannot read that file") }
        guard values.isRegularFile == true else { throw Failure("only ordinary files can be attached, not folders or apps") }
        try room(for: values.fileSize ?? 0)
        let name = Self.fileName(file.lastPathComponent)
        return try store(name) { copy in
            // Clones on APFS, which takes no time or space.
            let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_NOFOLLOW_SRC)
            guard copyfile(file.path, copy.path, nil, flags) == 0 else { throw Failure("cannot read that file") }
        }
    }

    func add(image data: Data) throws -> Shot {
        try room(for: data.count)
        guard let source = CGImageSourceCreateWithData(data as CFData, ShotCoding.sourceOptions),
              CGImageSourceGetType(source) as String? == UTType.png.identifier, Self.size(of: source) != nil else {
            throw Failure("the clipboard does not hold a readable image")
        }
        return try store("Screenshot \(ShotCoding.screenshotName.string(from: Date())).png") { try data.write(to: $0) }
    }

    private func room(for size: Int) throws {
        guard size > 0 else { throw Failure("empty files cannot be attached") }
        guard size <= Limit.fileBytes else { throw Failure("attachments can be up to 200 MB each") }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let used = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        guard used + size <= Limit.sessionBytes else {
            throw Failure("too much is waiting to be sent; send or remove some attachments first")
        }
    }

    private func store(_ name: String, write: (URL) throws -> Void) throws -> Shot {
        let files = FileManager.default
        for folder in [directory.deletingLastPathComponent(), directory] {
            try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // A link or somebody else's folder in our place is refused.
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                  chmod(folder.path, 0o700) == 0 else { throw Failure("cannot prepare a private folder for attachments") }
        }
        let id = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        let copy = file(id, "src")
        do {
            try write(copy)
            var info = stat()
            guard lstat(copy.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= Limit.fileBytes else {
                throw Failure("the file changed while it was being attached")
            }
            _ = chflags(copy.path, 0)  // a locked original must not lock our copy
            guard chmod(copy.path, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try save(Record(name: name, editable: Self.isEditable(copy)), id)
            return try describe(id)
        } catch {
            remove(id)
            throw error as? Failure ?? Failure("cannot copy the file, or there is not enough disk space")
        }
    }

    // MARK: Files

    private func file(_ id: String, _ kind: String) -> URL { directory.appendingPathComponent("\(id).\(kind)") }

    private func save(_ record: Record, _ id: String) throws {
        let target = file(id, "json")
        try ShotCoding.encoder.encode(record).write(to: target, options: .atomic)
        guard chmod(target.path, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    private func record(_ id: String) throws -> Record {
        guard Self.isID(id), let data = try? Data(contentsOf: file(id, "json")),
              let record = try? ShotCoding.decoder.decode(Record.self, from: data) else {
            throw Failure("an attachment is no longer available; remove it and attach it again")
        }
        return record
    }

    func remove(_ id: String) {
        guard Self.isID(id) else { return }
        for kind in ["src", "out", "json"] { try? FileManager.default.removeItem(at: file(id, kind)) }
    }

    /// The exact bytes and name that will be shared.
    func outgoing(_ id: String) throws -> (file: URL, name: String) {
        let record = try record(id)
        let url = file(id, record.outName == nil ? "src" : "out")
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw Failure("an attachment is no longer available; remove it and attach it again")
        }
        return (url, record.outName ?? record.name)
    }

    /// The stored fields and outgoing file, read from one record instead of looking it up twice.
    private func base(_ id: String, record: Record) throws -> (shot: Shot, url: URL) {
        let url = file(id, record.outName == nil ? "src" : "out")
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw Failure("an attachment is no longer available; remove it and attach it again")
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let shot = Shot(
            id: id, name: record.outName ?? record.name, size: UInt(max(0, bytes)),
            editable: record.editable, edited: record.outName != nil)
        return (shot, url)
    }

    private func describe(_ id: String) throws -> Shot {
        let record = try record(id)
        var (shot, url) = try base(id, record: record)
        if let source = CGImageSourceCreateWithURL(url as CFURL, ShotCoding.sourceOptions),
           let size = Self.size(of: source),
           let thumb = Self.shrink(source, to: Limit.thumbPixels), let png = Self.encode(thumb, .png) {
            shot.width = UInt(size.width)
            shot.height = UInt(size.height)
            shot.thumb = png.base64EncodedString()
        }
        return shot
    }

    // MARK: Images

    static func supportsPreview(_ mime: String?) -> Bool {
        guard let type = mime?.split(separator: ";").first?.lowercased() else { return false }
        return ["image/png", "image/jpeg", "image/gif", "image/webp", "image/heic", "image/tiff", "image/bmp"].contains(type)
    }

    /// Received images never enter the tray. Send one upright, metadata-free still to the
    /// window. A long screenshot can keep more lines than a square photo at the same cost.
    static func preview(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= Limit.previewBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let size = size(of: source), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = min(1, sqrt(Double(Limit.previewPixels) / Double(size.width * size.height)))
        let side = min(Limit.previewSide, Int(Double(max(size.width, size.height)) * scale))
        for pixels in [side, 1_400, 1_000, 700] where pixels <= side {
            guard let image = shrink(source, to: pixels),
                  image.width <= Limit.previewSide, image.height <= Limit.previewSide else { return nil }
            guard image.width * image.height <= Limit.previewPixels else { continue }
            let alpha: CGImageAlphaInfo = hasAlpha(image) ? .premultipliedLast : .noneSkipLast
            guard let context = CGContext(data: nil, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let still = context.makeImage(), let png = encode(still, .png) else { return nil }
            if png.count <= Limit.viewBytes { return png.base64EncodedString() }
        }
        return nil
    }

    /// The upright original, small enough to draw on. Edits stay in the app until they are applied.
    func view(_ id: String) throws -> Shot {
        let record = try record(id)
        var (shot, _) = try base(id, record: record)
        guard record.editable, let source = CGImageSourceCreateWithURL(file(id, "src") as CFURL, ShotCoding.sourceOptions),
              let size = Self.size(of: source) else { throw Failure("this file cannot be edited") }
        shot.width = UInt(size.width)
        shot.height = UInt(size.height)
        // Photographs compress badly as PNG, so step down until the answer is a sensible size.
        for pixels in [Limit.viewPixels, 1_000, 700] {
            guard let image = Self.shrink(source, to: pixels), let png = Self.encode(image, .png) else { break }
            guard png.count <= Limit.viewBytes else { continue }
            shot.thumb = png.base64EncodedString()
            return shot
        }
        throw Failure("cannot show this image")
    }

    /// Always starts again from the original, so changing one's mind never costs quality.
    func edit(_ id: String, _ edits: ShotEdits) throws -> Shot {
        try edits.check()
        var record = try record(id)
        guard record.editable else { throw Failure("this file cannot be edited") }
        let out = file(id, "out")
        guard !edits.crop.isEmpty || !edits.marks.isEmpty else {
            let changed = record.outName != nil
            record.outName = nil
            if changed { try? save(record, id) }
            try? FileManager.default.removeItem(at: out)
            return try describe(id)
        }
        guard let source = CGImageSourceCreateWithURL(file(id, "src") as CFURL, ShotCoding.sourceOptions),
              let size = Self.size(of: source),
              let image = Self.shrink(source, to: max(size.width, size.height)),
              let drawn = Self.draw(edits, on: image) else { throw Failure("cannot edit this image") }
        // Drawing afresh also leaves out metadata such as the location, and a covered area cannot be recovered.
        let photo = CGImageSourceGetType(source).map { $0 as String != UTType.png.identifier } ?? false
            && !Self.hasAlpha(image)
        guard let data = Self.encode(drawn, photo ? .jpeg : .png), data.count <= Limit.fileBytes else {
            throw Failure("cannot save the edited image")
        }
        let stem = (record.name as NSString).deletingPathExtension
        record.outName = Self.fileName((stem.isEmpty ? "Image" : stem) + (photo ? ".jpg" : ".png"))
        do {
            try data.write(to: out, options: .atomic)
            guard chmod(out.path, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try save(record, id)
        } catch {
            throw Failure("cannot save the edited image")
        }
        return try describe(id)
    }

    private static func isEditable(_ file: URL) -> Bool {
        // More than one picture means an animation or several pages, which editing would lose.
        guard let source = CGImageSourceCreateWithURL(file as CFURL, ShotCoding.sourceOptions), CGImageSourceGetCount(source) == 1 else { return false }
        return size(of: source) != nil
    }

    /// Upright pixels, or nil for something that is not a picture or is unreasonably large.
    private static func size(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let type = CGImageSourceGetType(source) as String?, ShotCoding.imageTypes.contains(type),
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int, let height = values[kCGImagePropertyPixelHeight] as? Int,
              (1...30_000).contains(width), (1...30_000).contains(height), width * height <= Limit.imagePixels else { return nil }
        let turned = (values[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        return turned ? (height, width) : (width, height)
    }

    private static func shrink(_ source: CGImageSource, to pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    private static func encode(_ image: CGImage, _ type: UTType) -> Data? {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, ShotCoding.encodeOptions)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }

    /// Whole pixels: a covered area grows to the next pixel, and a crop never keeps more than was asked.
    static func draw(_ edits: ShotEdits, on image: CGImage) -> CGImage? {
        let width = CGFloat(image.width), height = CGFloat(image.height), unit = CGFloat(ShotEdits.unit)
        func point(_ points: [Int], _ index: Int) -> CGPoint {
            CGPoint(x: CGFloat(points[index]) / unit * width, y: height - CGFloat(points[index + 1]) / unit * height)
        }
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: hasAlpha(image) ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let line = max(2, max(width, height) / 250)  // the same share as in src/chat/shot_editor.blood
        context.setLineWidth(line)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        // Covers first, as the editor shows them, so an arrow can point at one.
        for mark in edits.marks.filter({ $0.kind == "redact" }) + edits.marks.filter({ $0.kind != "redact" }) {
            let from = point(mark.points, 0), to = point(mark.points, 2)
            let area = CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y))
            switch mark.kind {
            case "redact":
                context.fill([area.integral])
            case "box":
                context.stroke(area)
            case "arrow":
                let angle = atan2(to.y - from.y, to.x - from.x)
                let head = min(line * 6, hypot(to.x - from.x, to.y - from.y) / 2)
                context.move(to: from)
                context.addLine(to: to)
                for side in [CGFloat.pi * 5 / 6, -CGFloat.pi * 5 / 6] {
                    context.move(to: to)
                    context.addLine(to: CGPoint(x: to.x + head * cos(angle + side), y: to.y + head * sin(angle + side)))
                }
                context.strokePath()
            default:
                context.move(to: from)
                for index in stride(from: 2, to: mark.points.count, by: 2) { context.addLine(to: point(mark.points, index)) }
                context.strokePath()
            }
        }
        guard let drawn = context.makeImage(), edits.crop.count == 4 else { return context.makeImage() }
        let left = (CGFloat(edits.crop[0]) / unit * width).rounded(.up), top = (CGFloat(edits.crop[1]) / unit * height).rounded(.up)
        let right = (CGFloat(edits.crop[2]) / unit * width).rounded(.down), bottom = (CGFloat(edits.crop[3]) / unit * height).rounded(.down)
        guard right > left, bottom > top else { return nil }
        return drawn.cropping(to: CGRect(x: left, y: top, width: right - left, height: bottom - top))
    }

    // MARK: Input

    private static func read(_ input: FileHandle, limit: Int) throws -> Data {
        var data = Data()
        while data.count <= limit, let chunk = try? input.read(upToCount: 1_048_576), !chunk.isEmpty { data.append(chunk) }
        guard data.count <= limit else { throw Failure("the image is too large to attach") }
        return data
    }

    /// Only what a file name needs here. Each provider's own rules are applied again when it is shared.
    private static func fileName(_ name: String) -> String {
        let scalars = name.precomposedStringWithCanonicalMapping.unicodeScalars.filter {
            !$0.properties.isBidiControl && $0.properties.generalCategory != .control
                && $0 != "\u{2028}" && $0 != "\u{2029}" && $0 != "/"
        }
        let text = String(String.UnicodeScalarView(scalars))
        guard text.utf8.count > Limit.nameBytes else { return text.isEmpty ? "Untitled" : text }
        let suffix = (text as NSString).pathExtension
        let ending = suffix.isEmpty || suffix.utf8.count > 16 ? "" : "." + suffix
        var stem = text.dropLast(ending.count)
        while stem.utf8.count + ending.utf8.count > Limit.nameBytes { stem.removeLast() }
        return stem + ending
    }
}

/// `share ROOM [THREAD] --files=ID,ID [--mentions=ID,ID]`, with the caption on stdin.
/// Returns the attachments and an ordinary `send` or `reply` to check the rest.
struct ShareCommand {
    let files: [String]
    let post: [String]

    init?(_ arguments: [String]) throws {
        guard arguments.first == "share" else { return nil }
        let option = "--files="
        guard let index = arguments.firstIndex(where: { $0.hasPrefix(option) }), (2...3).contains(index),
              arguments.count - index <= 2 else {
            throw Shots.Failure("usage: share ROOM [THREAD] --files=ID,ID [--mentions=ID,ID]")
        }
        files = try Shots.ids(String(arguments[index].dropFirst(option.count)))
        var post = Array(arguments)
        post.remove(at: index)
        post[0] = index == 2 ? "send" : "reply"
        self.post = post
    }
}

private enum ShotCoding {
    static let decoder = JSONDecoder()
    static let encoder = JSONEncoder()
    static let screenshotName: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter
    }()
    static let sourceOptions = [
        kCGImageSourceShouldCache: false,
        kCGImageSourceShouldCacheImmediately: false,
    ] as CFDictionary
    static let encodeOptions = [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
    static let imageTypes = [UTType.png, .jpeg, .gif, .webP, .heic, .tiff, .bmp].map(\.identifier)
}
