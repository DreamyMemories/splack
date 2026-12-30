// Previews of images uploaded to Google Chat. They are private, so nothing here is ever saved.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PictureLimit {
    static let box = (width: 720, height: 540)  // the app refuses anything larger beside a message
    static let bytes = 6 * 1024 * 1024  // of an original fetched without a click; many screenshots and photos fit
    static let pngBytes = 2 * 1024 * 1024  // of the PNG made from it
    static let pixels = 16_000_000  // before decoding; enough for a 5K screenshot
    static let side = 20_000
    static let svgBytes = 256 * 1024  // fetched without a click
    static let svgPreviewBytes = 1024 * 1024
}

/// How to show an attachment, or nil when it can only be downloaded. Google offers no smaller copies that
/// Splack's access covers, so a preview is always made from the original.
enum PictureKind {
    case raster, svg

    init?(_ file: RawMessage.Attachment) {
        guard file.source == "UPLOADED_CONTENT", file.driveDataRef == nil,
              firstNonEmpty(file.attachmentDataRef?.resourceName) != nil else { return nil }
        let type = file.contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if Shots.supportsPreview(type) {
            self = .raster
        } else if type == "image/svg+xml" {
            self = .svg
        } else if ["", "application/octet-stream", "application/xml", "text/xml", "text/plain"].contains(type),
                  file.contentName?.lowercased().hasSuffix(".svg") == true {
            self = .svg  // the uploading app did not know the type; the contents are checked before drawing
        } else {
            return nil
        }
    }
}

private let svgRefusal = GoogleError.usage("this SVG uses features Splack does not preview; download it to see the original")
/// The app compares this text exactly, to offer the picture without trying again. Change both together.
let clickToPreview = GoogleError.usage("Open this image to preview it.")
private let pictureRefusal = GoogleError.usage("the preview of this file cannot be shown")

/// The larger still for the viewer. Only an explicit click asks for it.
func previewFile(_ id: String, client: Client) async throws -> Output {
    let (file, media) = try await attachment(id, client: client)
    switch PictureKind(file) {
    case .raster:
        let data = try await client.picture(media: media, limit: Shots.Limit.previewBytes)
        guard let png = Shots.preview(data) else { throw pictureRefusal }
        return Output(thumbnail: png)
    case .svg:
        let data = try await client.picture(media: media, limit: PictureLimit.svgPreviewBytes)
        for side in [2_048, 1_400, 1_000] {
            guard let image = StaticSVG.image(data, fitting: (side, side), maxPixels: Shots.Limit.previewPixels) else {
                throw svgRefusal
            }
            if let png = encodePNG(image, limit: Shots.Limit.viewBytes) { return Output(thumbnail: png.base64EncodedString()) }
        }
        throw pictureRefusal
    case nil:
        throw GoogleError.usage("this file has no image preview")
    }
}

/// The small still beside a message. The app asks for it by itself, so its limits are much lower.
func thumbnail(_ id: String, client: Client) async throws -> Output {
    let (file, media) = try await attachment(id, client: client)
    /// Only the size of the media itself means that a click could do better. Other errors stay as they are.
    func original(limit: Int) async throws -> Data {
        do {
            return try await client.picture(media: media, limit: limit)
        } catch GoogleError.tooLarge {
            throw clickToPreview
        }
    }
    let png: Data?
    switch PictureKind(file) {
    case .raster:
        guard isAutomatic(file.contentType) else { throw clickToPreview }
        png = try thumbnailPNG(try await original(limit: PictureLimit.bytes))
    case .svg:
        let data = try await original(limit: PictureLimit.svgBytes)
        guard let image = StaticSVG.image(data, fitting: PictureLimit.box) else { throw svgRefusal }
        png = encodePNG(image, limit: PictureLimit.pngBytes)
    case nil:
        throw GoogleError.usage("this file has no image preview")
    }
    guard let png else { throw pictureRefusal }
    return Output(thumbnail: png.base64EncodedString())
}

/// HEIC, TIFF and BMP wait for a click, so their decoders never run on something nobody opened.
private let automaticTypes: [UTType] = [.png, .jpeg, .gif, .webP]

private func isAutomatic(_ type: String?) -> Bool {
    let name = type?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
    return automaticTypes.contains { $0.preferredMIMEType == name }
}

/// Draws the first frame again, so the app only ever opens a plain, small PNG without metadata.
/// Returns nil for data that a click could not open either.
func thumbnailPNG(_ data: Data) throws -> Data? {
    let box = PictureLimit.box
    guard !data.isEmpty, data.count <= PictureLimit.bytes,
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let type = CGImageSourceGetType(source) as String? else { return nil }
    guard automaticTypes.contains(where: { $0.identifier == type }) else {
        // The contents decide, whatever type the sender claimed.
        if [UTType.heic, .tiff, .bmp].contains(where: { $0.identifier == type }) { throw clickToPreview }
        return nil
    }
    guard let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = values[kCGImagePropertyPixelWidth] as? Int, let height = values[kCGImagePropertyPixelHeight] as? Int,
          (1...30_000).contains(width), (1...30_000).contains(height),
          width * height <= Shots.Limit.imagePixels else { return nil }  // what the viewer accepts
    guard max(width, height) <= PictureLimit.side, width * height <= PictureLimit.pixels else { throw clickToPreview }
    // Decode at up to twice the final size, turned upright, and let the drawing below smooth it.
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceShouldCache: false,
              kCGImageSourceThumbnailMaxPixelSize: max(box.width, box.height) * 2,
          ] as CFDictionary),
          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let scale = min(1, Double(box.width) / Double(image.width), Double(box.height) / Double(image.height))
    let size = (
        width: max(1, Int((Double(image.width) * scale).rounded())),
        height: max(1, Int((Double(image.height) * scale).rounded())))
    let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
    guard let context = CGContext(
        data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: alpha.rawValue) else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
    return context.makeImage().flatMap { encodePNG($0, limit: PictureLimit.pngBytes) }
}

private func encodePNG(_ image: CGImage, limit: Int) -> Data? {
    let png = NSMutableData()
    guard let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(output, image, nil)
    guard CGImageDestinationFinalize(output), png.length <= limit else { return nil }
    return png as Data
}
