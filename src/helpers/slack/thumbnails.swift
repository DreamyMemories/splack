// Previews of image attachments for the Slack helper. They are private, so nothing here is ever saved.
import Foundation
import ImageIO
import UniformTypeIdentifiers

private let previewImageTypes = [UTType.png, .jpeg, .gif, .webP].map(\.identifier)
private let previewSourceOptions = [
    kCGImageSourceShouldCache: false,
    kCGImageSourceShouldCacheImmediately: false,
] as CFDictionary

enum ThumbnailLimit {
    static let bytes = 2 * 1024 * 1024
    static let originalBytes = 1024 * 1024  // originals are only for small images without thumbnails
    static let pixels = 4_000_000  // before decoding
    static let side = 20_000
    static let inlineCharacters = 16 * 1024
    static let inlinePixels = 256 * 256
}

struct PixelSize: Equatable, Sendable {
    var width: Int
    var height: Int

    init?(_ width: Int?, _ height: Int?) {
        guard let width, let height, (1...ThumbnailLimit.side).contains(width),
              (1...ThumbnailLimit.side).contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    var pixels: Int { width * height }

    /// Keeps the shape and never enlarges.
    func fitted(in box: (width: Int, height: Int)) -> PixelSize {
        let scale = min(1, Double(box.width) / Double(width), Double(box.height) / Double(height))
        var size = self
        size.width = max(1, Int((Double(width) * scale).rounded()))
        size.height = max(1, Int((Double(height) * scale).rounded()))
        return size
    }

    func covers(_ other: PixelSize) -> Bool { width >= other.width && height >= other.height }
}

enum ThumbnailSize: String {
    case tiny, display

    var box: (width: Int, height: Int) {
        switch self {
        case .tiny: (12, 12)  // blurred by enlarging it
        case .display: (720, 540)
        }
    }
}

// MARK: - Slack payload

/// The image fields of a file. Like SlackFile, a field of the wrong type is only ignored.
struct SlackImages: Sendable {
    struct Variant: Sendable {
        var side: Int
        var link: String
        var size: PixelSize?
    }

    /// Slack crops these to a square, so they only suit images that are square already.
    /// thumb_80 is left out, because Slack pads it.
    private static let squares = [64, 72, 160]
    private static let scaled = [360, 480, 720]

    var original: PixelSize?
    private(set) var variants: [Variant] = []  // smallest first
    private(set) var large: [String] = []  // never fetched by an automatic thumbnail request
    private var inline: String?

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    init() {}

    init(from decoder: any Decoder) {
        guard let values = try? decoder.container(keyedBy: Key.self) else { return }
        func size(_ name: String) -> PixelSize? {
            PixelSize(
                try? values.decode(Int.self, forKey: Key(name + "_w")),
                try? values.decode(Int.self, forKey: Key(name + "_h")))
        }
        original = size("original")
        inline = try? values.decode(String.self, forKey: Key("thumb_tiny"))
        large = [1_024, 960].compactMap { try? values.decode(String.self, forKey: Key("thumb_\($0)")) }
        for side in Self.squares + Self.scaled {
            let name = "thumb_\(side)"
            guard let link = try? values.decode(String.self, forKey: Key(name)) else { continue }
            if Self.squares.contains(side) {
                guard let original, original.width == original.height, original.width >= side else { continue }
                variants.append(Variant(side: side, link: link, size: PixelSize(side, side)))
            } else {
                variants.append(Variant(
                    side: side, link: link, size: size(name) ?? original?.fitted(in: (side, side))))
            }
        }
    }

    /// Slack's own tiny image, if it is an ordinary one. Anything else is left to `thumbnail`.
    var inlinePNG: String? {
        guard var text = inline?[...], text.utf8.count <= ThumbnailLimit.inlineCharacters else { return nil }
        if text.hasPrefix("data:image/") {
            guard let marker = text.range(of: ";base64,") else { return nil }
            text = text[marker.upperBound...]
        }
        guard let data = Data(base64Encoded: String(text)) else { return nil }
        return previewPNG(data, fitting: ThumbnailSize.tiny.box, maxPixels: ThumbnailLimit.inlinePixels)?
            .base64EncodedString()
    }
}

extension SlackFile {
    /// The image's size, or nil when there is no preview to ask for.
    var previewShape: PixelSize? {
        guard let shape = images.original ?? images.variants.last(where: { $0.size != nil })?.size,
              previewSource(.display) != nil else { return nil }
        return shape
    }

    /// The smallest image Slack offers that is large enough, or else the largest.
    func previewSource(_ wanted: ThumbnailSize) -> (url: URL, maxBytes: Int)? {
        guard !isRemote, !isGone, mimetype?.lowercased().hasPrefix("image/") == true else { return nil }
        let usable = images.variants.compactMap { variant in
            SlackHost.trusted(variant.link, in: SlackHost.files).map { (variant: variant, url: $0) }
        }
        if let largest = usable.last {
            let target = (images.original ?? largest.variant.size)?.fitted(in: wanted.box)
            let enough = usable.first { candidate in
                guard let target, let size = candidate.variant.size else { return false }
                return size.covers(target)
            }
            return ((enough ?? largest).url, ThumbnailLimit.bytes)
        }

        guard ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mimetype?.lowercased()),
              let size, (1...ThumbnailLimit.originalBytes).contains(size),
              let original = images.original, original.pixels <= ThumbnailLimit.pixels,
              let url = SlackHost.trusted(firstNonEmpty(url_private, url_private_download), in: SlackHost.files)
        else { return nil }
        return (url, ThumbnailLimit.originalBytes)
    }
}

// MARK: - Commands

/// Only an explicit click may load the original. Prefer a Slack rendition for
/// files beyond the limit, and never send the token to an external host.
func previewFile(_ id: String, token: String) async throws -> Output {
    let reply: FileReply = try await Client(token: token).get("files.info", ["file": id])
    let file = reply.file
    guard file.id == id else { throw SlackError.badResponse(method: "files.info") }
    guard file.isDownloadable, file.mimetype?.lowercased().hasPrefix("image/") == true else {
        throw SlackError.usage("Slack has no preview of this file")
    }
    let source: URL?
    if Shots.supportsPreview(file.mimetype), (1...Shots.Limit.previewBytes).contains(file.size ?? 0),
       (file.images.original?.pixels ?? 0) <= Shots.Limit.imagePixels,
       let url = [file.url_private, file.url_private_download].compactMap({ SlackHost.trusted($0, in: SlackHost.files) }).first {
        source = url
    } else {
        source = file.images.large.compactMap { SlackHost.trusted($0, in: SlackHost.files) }.first
            ?? file.previewSource(.display)?.url
    }
    guard let source else { throw SlackError.usage("Slack has no preview of this file") }
    let data = try await fetchImage(source, maxBytes: Shots.Limit.previewBytes, token: token)
    guard let png = Shots.preview(data) else { throw SlackError.usage("the preview of this file cannot be shown") }
    return Output(thumbnail: png)
}

func thumbnail(_ id: String, _ size: ThumbnailSize, token: String) async throws -> Output {
    let reply: FileReply = try await Client(token: token).get("files.info", ["file": id])
    let file = reply.file
    guard file.id == id else { throw SlackError.badResponse(method: "files.info") }
    guard !file.isGone else { throw SlackError.usage("this file is no longer available in Slack") }
    guard let source = file.previewSource(size) else {
        throw SlackError.usage("Slack has no preview of this file")
    }
    let data = try await fetchImage(source.url, maxBytes: source.maxBytes, token: token)
    guard let png = previewPNG(data, fitting: size.box) else {
        throw SlackError.usage("the preview of this file cannot be shown")
    }
    var output = Output()
    output.thumbnail = png.base64EncodedString()
    return output
}

/// Held in memory only. `url` must already be trusted, because the token goes with it.
private func fetchImage(_ url: URL, maxBytes: Int, token: String) async throws -> Data {
    let method = "file preview"
    let loader = BoundedHTTP(configuration: transferConfiguration(idle: 10, total: 20))
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let data: Data
    let response: URLResponse
    do {
        (data, response) = try await loader.data(for: request, limit: maxBytes)
    } catch BoundedHTTP.Failure.tooLarge {
        throw SlackError.tooLarge(method: method)
    } catch let error as SlackError {
        throw error
    } catch {
        throw SlackError.network(method: method, reason: "transfer failed")
    }
    guard let response = response as? HTTPURLResponse else { throw SlackError.badResponse(method: method) }
    guard response.statusCode == 200 else { throw SlackError.http(method: method, status: response.statusCode) }
    // Without access, Slack can answer 200 with a sign-in page.
    guard response.mimeType != "text/html" else {
        throw SlackError.usage("Slack sent a web page instead of the preview; check that files:read is granted")
    }
    return data
}

/// Draws the first frame again, so the app only ever opens a plain, small PNG without metadata.
func previewPNG(
    _ data: Data, fitting box: (width: Int, height: Int), maxPixels: Int = ThumbnailLimit.pixels
) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, previewSourceOptions),
          let type = CGImageSourceGetType(source) as String?, previewImageTypes.contains(type),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let stored = PixelSize(
            properties[kCGImagePropertyPixelWidth] as? Int, properties[kCGImagePropertyPixelHeight] as? Int),
          stored.pixels <= maxPixels else { return nil }
    // Decode at up to twice the final size, turned upright, and let the drawing below smooth it.
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCache: false,
        kCGImageSourceShouldCacheImmediately: false,
        kCGImageSourceThumbnailMaxPixelSize: max(box.width, box.height) * 2,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          let size = PixelSize(image.width, image.height)?.fitted(in: box),
          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
    guard let context = CGContext(
        data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: alpha.rawValue) else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))

    let png = NSMutableData()
    guard let drawn = context.makeImage(),
          let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(output, drawn, nil)
    guard CGImageDestinationFinalize(output), png.length <= ThumbnailLimit.bytes else { return nil }
    return png as Data
}
