// Offline tests for image previews in Google Chat. HTTP is stubbed, the token is made up, and nothing touches
// the Keychain or the real cache.
//
// Run with sh scripts/test-helpers.sh.

#if GOOGLE_TESTS
import ImageIO

final class Stub: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    nonisolated(unsafe) private static var handler: (URL) -> Answer? = { _ in nil }

    static var calls: [URLRequest] { lock.withLock { recorded } }
    static var paths: [String] { calls.map { $0.url!.path(percentEncoded: true) } }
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
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!
        if let location = answer.headers["Location"] {
            var next = request
            next.url = URL(string: location)
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

nonisolated(unsafe) var failures = 0
func check(_ passed: Bool, _ name: String, line: Int = #line) {
    if !passed { failures += 1; print("FAIL (test line \(line)): \(name)") }
}

func sample(_ width: Int, _ height: Int, type: UTType = .png, frames: Int = 1, orientation: Int = 1) -> Data {
    let data = NSMutableData()
    let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil)!
    for _ in 0..<frames {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        CGImageDestinationAddImage(output, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    }
    CGImageDestinationFinalize(output)
    return data as Data
}

/// Noise compresses about as badly as a detailed photo, so the file is as large as a real one.
func photo(_ width: Int, _ height: Int, type: UTType, quality: Double = 0.9) -> Data {
    var seed: UInt64 = 7
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let start = (y * width + x) * 4, grain = Int(seed >> 60)
            bytes[start] = UInt8(x * 200 / width + grain)
            bytes[start + 1] = UInt8(y * 200 / height + grain)
            bytes[start + 2] = UInt8(100 + grain)
        }
    }
    let image = bytes.withUnsafeMutableBytes {
        CGContext(
            data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    }
    let data = NSMutableData()
    let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(output)
    return data as Data
}

func shape(_ output: Output?) -> [Int] {
    guard let data = output?.thumbnail.flatMap({ Data(base64Encoded: $0) }), data.starts(with: [0x89, 0x50, 0x4E, 0x47]),
          let image = NSBitmapImageRep(data: data) else { return [] }
    return [image.pixelsWide, image.pixelsHigh]
}

/// Drawn on a grid, so that tests can ask for the color in one cell: "ff0000ff" is opaque red.
struct Picture {
    let image: CGImage
    let cells: Int
    private let bytes: [UInt8]

    init?(_ svg: String, cells: Int = 4) {
        guard let image = StaticSVG.image(Data(svg.utf8), fitting: (cells * 10, cells * 10)) else { return nil }
        self.image = image
        self.cells = cells
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes {
            CGContext(
                data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        self.bytes = bytes
    }

    subscript(_ x: Int, _ y: Int) -> String {
        let start = ((y * 10 + 5) * image.width + x * 10 + 5) * 4
        return bytes[start..<start + 4].map { String(format: "%02x", $0) }.joined()
    }

    var corners: [String] { [self[0, 0], self[cells - 1, 0], self[0, cells - 1], self[cells - 1, cells - 1]] }
}

func svg(_ body: String, _ attributes: String = "") -> String {
    #"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 4 4" \#(attributes)>\#(body)</svg>"#
}
let red = "ff0000ff", green = "00ff00ff", blue = "0000ffff", clear = "00000000"

// MARK: SVG that draws

for (name, body, expected) in [
    ("rect", ##"<rect width="2" height="2" fill="#f00"/>"##, [red, clear, clear, clear]),
    ("inherited none", ##"<g fill="none"><rect width="2" height="2" fill="#F00"/><rect x="2" width="2" height="2"/></g>"##, [red, clear, clear, clear]),
    ("compact path", ##"<path d="M2 0H4V4H2zm-2 2h2v2H0z" fill="#ff0000"/>"##, [clear, red, red, red]),
    ("relative moves", #"<path d="m0 0 2 0 0 2-2 0z m2 2 2 0 0 2-2 0z" fill="red"/>"#, [red, clear, clear, red]),
    ("curves", #"<path d="M0 0C0 0 4 0 4 0S4 4 4 4Q4 4 0 4T0 0" fill="red"/>"#, [red, red, red, red]),
    ("polygon", #"<polygon points="2,0 4,0 4,4 2,4" fill="red"/>"#, [clear, red, clear, red]),
    ("transform order", #"<rect width="1" height="1" fill="red" transform="translate(2 2) scale(2)"/>"#, [clear, clear, clear, red]),
    ("rotate about a point", #"<rect width="2" height="2" fill="red" transform="rotate(180, 2, 2)"/>"#, [clear, clear, clear, red]),
    ("stroke", #"<path d="M0 .5H4" stroke="red" stroke-width="1"/>"#, [red, red, clear, clear]),
    ("line", #"<line x1="0" y1="3.5" x2="4" y2="3.5" stroke="red"/>"#, [clear, clear, red, red]),
    ("clip", ##"<g clip-path="url(#c)"><rect width="4" height="4" fill="red"/></g><defs><clipPath id="c"><rect width="2" height="2"/></clipPath></defs>"##, [red, clear, clear, clear]),
    ("clip with two shapes", ##"<clipPath id="c"><rect width="2" height="2"/><rect width="2" height="2" transform="translate(2 2)"/></clipPath><rect clip-path="url('#c')" width="4" height="4" fill="red"/>"##, [red, clear, clear, red]),
    ("hidden", #"<rect width="4" height="4" fill="red" display="none"/><g visibility="hidden"><rect width="4" height="4"/></g>"#, [clear, clear, clear, clear]),
    ("group opacity", #"<g opacity=".5"><rect width="4" height="4" fill="blue"/><rect width="4" height="4" fill="red"/></g>"#, Array(repeating: "80000080", count: 4)),
    ("gradient keeps sRGB", ##"<linearGradient id="a"><stop stop-color="red"/><stop offset="1" stop-color="red"/></linearGradient><rect width="4" height="4" fill="url(#a)"/>"##, [red, red, red, red]),
    ("current color", #"<g color="red"><rect width="4" height="4" fill="currentColor"/></g>"#, [red, red, red, red]),
    ("rgb", #"<rect width="4" height="4" fill="rgb(100%, 0%, 0%)"/>"#, [red, red, red, red]),
    ("editor data", #"<metadata><x xmlns="urn:x"/></metadata><y xmlns="urn:y"><z/></y><title>Logo</title><rect width="4" height="4" fill="red"/>"#, [red, red, red, red]),
] {
    check(Picture(svg(body))?.corners == expected, "\(name): \(Picture(svg(body))?.corners ?? ["refused"])")
}
let hollow = Picture(svg(#"<path fill-rule="evenodd" d="M0 0H4V4H0ZM1 1H3V3H1Z" fill="red"/>"#))
check(hollow?[0, 0] == red && hollow?[1, 1] == clear, "even-odd holes stay open")
let dome = Picture(svg(#"<path d="M0 2a2 2 0 014 0z" fill="red"/>"#)), bowl = Picture(svg(#"<path d="M0 2a2 2 0 004 0z" fill="red"/>"#))
check(dome?[1, 1] == red && dome?[1, 2] == clear && dome?[0, 0] != red, "packed arc flags, one way")
check(bowl?[1, 1] == clear && bowl?[1, 2] == red && bowl?[0, 3] != red, "packed arc flags, the other way")
let shaded = Picture(svg(##"<radialGradient id="a" cx="0" cy="0" r="1" gradientUnits="userSpaceOnUse" gradientTransform="translate(2 2) scale(2)"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></radialGradient><rect width="4" height="4" fill="url(#a)"/>"##))
check(shaded?[0, 0] == blue && shaded?[1, 1] != blue, "radial gradient")

// Clips, gradients and currentColor take what they inherit from the right place.
let clipHole = ##"<defs><clipPath id="c"><path d="M0 0H4V4H0ZM1 1H3V3H1Z"/></clipPath></defs><rect clip-path="url(#c)" width="4" height="4" fill="red"/>"##
let clipped = Picture(svg(clipHole, #"style="clip-rule:evenodd""#))
check(clipped?[0, 0] == red && clipped?[1, 1] == clear, "a clip inherits its rule from the groups around it")
for (name, body) in [
    ("current color of the painted element", #"<g fill="currentColor"><rect color="red" width="4" height="4"/></g>"#),
    ("current color of a stop", ##"<g color="red"><linearGradient id="a"><stop stop-color="currentColor"/></linearGradient></g><rect width="4" height="4" fill="url(#a)"/>"##),
    ("href before xlink:href", ##"<linearGradient id="r"><stop stop-color="red"/></linearGradient><linearGradient id="b"><stop stop-color="blue"/></linearGradient><linearGradient id="a" href="#r" xlink:href="#b"/><rect width="4" height="4" fill="url(#a)"/>"##),
] {
    check(Picture(svg(body))?[1, 1] == red, name)
}

// The shapes that drawing programs really export
let illustrator = ##"""
    <?xml version="1.0" encoding="UTF-8"?>
    <!-- Generator: Adobe Illustrator 28.0.0, SVG Export Plug-In . SVG Version: 6.00 Build 0)  -->
    <svg id="Layer_1" data-name="Layer 1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
      version="1.1" x="0px" y="0px" viewBox="0 0 4 4" style="enable-background:new 0 0 4 4;" xml:space="preserve">
    <defs><style type="text/css"><![CDATA[
      /* exported */ .st0{fill:#FF0000;} .cls-1, .cls-2 { fill: url(#linear-gradient-2); isolation: isolate }
    ]]></style>
    <linearGradient id="linear-gradient" x1="0" y1="2" x2="4" y2="2" gradientUnits="userSpaceOnUse">
      <stop offset="0" stop-color="#0f0"/><stop offset="1" style="stop-color:#00FF00"/></linearGradient>
    <linearGradient id="linear-gradient-2" y1="1" y2="1" xlink:href="#linear-gradient"/></defs>
    <path class="st0" d="M0,0h2v2H0V0z"/><rect class="cls-1" x="2" y="2" width="2" height="2"/></svg>
    """##
check(Picture(illustrator)?.corners == [red, clear, clear, green], "Illustrator: \(Picture(illustrator)?.corners ?? [])")
let figma = ##"""
    <svg width="400" height="400" viewBox="0 0 4 4" fill="none" xmlns="http://www.w3.org/2000/svg">
    <g clip-path="url(#clip0_12_34)"><path fill-rule="evenodd" clip-rule="evenodd" d="M0 0H2V2H0V0Z" fill="#FF0000" style="fill:#FF0000;fill:color(display-p3 1.0000 0.0000 0.0000);fill-opacity:1;"/>
    <rect x="2" y="2" width="2" height="2" fill="url(#paint0_linear_12_34)"/></g>
    <defs><linearGradient id="paint0_linear_12_34" x1="2" y1="0" x2="2" y2="4" gradientUnits="userSpaceOnUse">
    <stop stop-color="#00FF00"/><stop offset="1" stop-color="#00FF00"/></linearGradient>
    <clipPath id="clip0_12_34"><rect width="4" height="4" fill="white"/></clipPath></defs></svg>
    """##
check(Picture(figma)?.corners == [red, clear, clear, green], "Figma: \(Picture(figma)?.corners ?? [])")
check(Picture(#"<svg xmlns="http://www.w3.org/2000/svg" width="8px" height="4px"><rect width="100%" height="100%"/></svg>"#)
    .map { [$0.image.width, $0.image.height] } == [40, 20], "size without a viewBox")
check(Picture("\u{FEFF}" + svg(#"<rect width="4" height="4"/>"#)) != nil, "a byte order mark is harmless")

// Older Illustrator files name two namespaces in a DTD. Only that exact DTD is understood.
let legacy = ##"""
    <?xml version="1.0" encoding="utf-8"?>
    <!-- Generator: Adobe Illustrator 16.0.0, SVG Export Plug-In . SVG Version: 6.00 Build 0)  -->
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd" [
    \##t<!ENTITY ns_svg "http://www.w3.org/2000/svg">
    \##t<!ENTITY ns_xlink "http://www.w3.org/1999/xlink">
    ]>
    <svg  version="1.1" id="Layer_1" xmlns="&ns_svg;" xmlns:xlink="&ns_xlink;" width="4" height="4"
    \##t viewBox="0 0 4 4" overflow="visible" enable-background="new 0 0 4 4" xml:space="preserve">
    <g><path fill="#FF0000" d="M0,0h2v2H0V0z"/></g>
    <linearGradient id="a"><stop stop-color="#00FF00"/></linearGradient><linearGradient id="b" xlink:href="#a"/>
    <rect x="2" y="2" fill="url(#b)" width="2" height="2"/>
    </svg>
    """##.replacing("\n", with: "\r\n")
func legacy(_ old: String, _ new: String) -> String {
    check(legacy.contains(old), "the legacy file contains \(old)")
    return legacy.replacing(old, with: new)
}
for (name, source) in [
    ("CRLF", legacy), ("LF", legacy("\r\n", "\n")), ("no comment", legacy.replacing(#/<!-- .* -->/#, with: "")),
    ("single quotes", legacy("\"", "'")), ("other spacing", legacy("<!ENTITY ", "\n <!ENTITY\t ").replacing("\">", with: "\" >")),
    ("no spacing", legacy("\" [\r\n\t", "\"[").replacing(">\r\n]>\r\n", with: ">]>")),
] {
    check(Picture(source)?.corners == [red, clear, clear, green], "legacy Illustrator, \(name): \(Picture(source)?.corners ?? ["refused"])")
}
for (name, source) in [
    ("another entity", legacy("\r\n]>", "\r\n\t<!ENTITY x \"y\">\r\n]>")),
    ("an unused external entity", legacy("\r\n]>", "\r\n\t<!ENTITY x SYSTEM \"file:///etc/passwd\">\r\n]>")),
    ("a parameter entity", legacy("\r\n]>", "\r\n\t<!ENTITY % x SYSTEM \"https://untrusted.example/x\"> %x;\r\n]>")),
    ("an attribute list", legacy("\r\n]>", "\r\n\t<!ATTLIST svg onload CDATA \"a()\">\r\n]>")),
    ("a comment in the DTD", legacy("\r\n]>", "\r\n\t<!-- x -->\r\n]>")),
    ("one entity", legacy("\t<!ENTITY ns_xlink \"http://www.w3.org/1999/xlink\">\r\n", "")),
    ("a repeated entity", legacy("\t<!ENTITY ns_xlink \"http://www.w3.org/1999/xlink\">", "\t<!ENTITY ns_svg \"http://www.w3.org/2000/svg\">")),
    ("another namespace", legacy("ns_svg \"http://www.w3.org/2000/svg\"", "ns_svg \"http://www.w3.org/1999/xhtml\"")),
    ("an external namespace", legacy("ns_svg \"http", "ns_svg SYSTEM \"http")),
    ("another entity name", legacy("ns_svg", "ns_other")),
    ("another DTD address", legacy("http://www.w3.org/Graphics", "https://untrusted.example/Graphics")),
    ("another DTD name", legacy("DTD SVG 1.1", "DTD SVG 1.0")), ("a system DTD", legacy("PUBLIC \"-//W3C//DTD SVG 1.1//EN\"", "SYSTEM")),
    ("mixed quotes", legacy("SVG 1.1//EN\"", "SVG 1.1//EN'")), ("no bindings", legacy("&ns_svg;", "http://www.w3.org/2000/svg")),
    ("swapped bindings", legacy("xmlns=\"&ns_svg;\" xmlns:xlink=\"&ns_xlink;\"", "xmlns=\"&ns_xlink;\" xmlns:xlink=\"&ns_svg;\"")),
    ("a repeated binding", legacy("xmlns:xlink=\"&ns_xlink;\"", "xmlns=\"&ns_svg;\"")),
    ("a binding inside a value", legacy("xmlns=\"&ns_svg;\"", "class=' xmlns=\"&ns_svg;\"'")),
    ("an entity in another attribute", legacy("id=\"Layer_1\"", "id=\"&ns_svg;\"")),
    ("an entity in text", legacy("<g>", "<title>&ns_svg;</title><g>")), ("an entity in a shape", legacy("#FF0000", "&ns_svg;")),
    ("a binding further down", legacy("<g>", "<g xmlns=\"&ns_svg;\">")),
    ("a second DTD", legacy("]>\r\n", "]>\r\n<!DOCTYPE svg>\r\n")), ("a later DTD", legacy("<g>", "<!DOCTYPE svg><g>")),
    ("a DTD in a comment", legacy("<!DOCTYPE", "<!-- <!DOCTYPE").replacing("]>", with: "]> -->")),
    ("an instruction", legacy("]>\r\n", "]>\r\n<?xml-stylesheet href=\"https://untrusted.example/a.css\"?>\r\n")),
    ("a handler", legacy("id=\"Layer_1\"", "onload=\"alert(1)\"")), ("a script", legacy("<g>", "<script>alert(1)</script><g>")),
    ("HTML", legacy("<svg ", "<html ").replacing("</svg>", with: "</html>")), ("an endless tag", legacy("id=\"Layer_1\"", "id=\"\(String(repeating: "a", count: 5_000))\"")),
    ("a cut tag", String(legacy.prefix(while: { $0 != "]" })) + "]><svg xmlns=\"&ns_svg;\" xmlns:xlink=\"&ns_xlink;\""),
] {
    check(Picture(source) == nil, "refuses legacy Illustrator with \(name)")
}

// MARK: SVG that is refused

let square = #"<rect width="4" height="4"/>"#
for (name, source) in [
    ("nothing", ""), ("text", "hello"), ("HTML", "<html><svg/></html>"), ("cut short", String(svg(square).dropLast(3))),
    ("no namespace", #"<svg viewBox="0 0 4 4"><rect width="4" height="4"/></svg>"#),
    ("no size", #"<svg xmlns="http://www.w3.org/2000/svg"/>"#),
    ("empty size", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 0 4"/>"#),
    ("sliver", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1"/>"#),
    ("DTD", #"<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">"# + svg(square)),
    ("entities", #"<!DOCTYPE svg [<!ENTITY a "aaaa"><!ENTITY b "&a;&a;">]>"# + svg("<title>&b;</title>")),
    ("local file entity", #"<!DOCTYPE svg [<!ENTITY a SYSTEM "file:///etc/passwd">]>"# + svg("<title>&a;</title>")),
    ("undeclared entity", svg("<title>&a;</title>")),
    ("other encoding", #"<?xml version="1.0" encoding="UTF-7"?>"# + svg(square)),
    ("stylesheet instruction", #"<?xml-stylesheet href="https://untrusted.example/a.css"?>"# + svg(square)),
    ("script", svg("<script>alert(1)</script>" + square)),
    ("script in metadata", svg(#"<metadata><script xmlns="http://www.w3.org/1999/xhtml"/></metadata>"#)),
    ("event handler", svg(square, #"onload="alert(1)""#)), ("event on a shape", svg(#"<rect onclick="a()" width="4" height="4"/>"#)),
    ("link", svg(#"<a href="https://untrusted.example">\#(square)</a>"#)),
    ("remote image", svg(#"<image href="https://untrusted.example/a.png"/>"#)),
    ("embedded image", svg(#"<image xlink:href="data:image/png;base64,AAAA"/>"#)),
    ("local image", svg(#"<image xlink:href="file:///etc/passwd"/>"#)),
    ("foreign object", svg(#"<foreignObject><p xmlns="http://www.w3.org/1999/xhtml">x</p></foreignObject>"#)),
    ("HTML inside", svg(#"<iframe xmlns="http://www.w3.org/1999/xhtml"/>"#)),
    ("use", svg(##"<g id="a">\##(square)</g><use href="#a"/>"##)), ("nested svg", svg(svg(square))),
    ("animation", svg(#"<rect width="4" height="4"><animate attributeName="x" to="4"/></rect>"#)), ("set", svg(#"<set attributeName="x"/>"#)),
    ("text", svg("<text>hi</text>")), ("filter", svg(##"<filter id="f"/><rect filter="url(#f)" width="4" height="4"/>"##)),
    ("mask", svg(##"<mask id="m"/><rect mask="url(#m)"/>"##)), ("pattern", svg(#"<pattern id="p"/>"#)),
    ("remote paint", svg(#"<rect width="4" height="4" fill="url(https://untrusted.example/#a)"/>"#)),
    ("remote gradient", svg(#"<linearGradient id="a" href="https://untrusted.example/#b"/>"#)),
    ("import", svg(#"<style>@import "https://untrusted.example/a.css";</style>"# + square)),
    ("font face", svg(#"<style>@font-face{font-family:a;src:url(https://untrusted.example/a)}</style>"# + square)),
    ("CSS url", svg(#"<style>.a{fill:url( "//untrusted.example/#a")}</style>"# + square)),
    ("CSS escape", svg(#"<style>.a{fill:u\72l(//untrusted.example)}</style>"# + square)),
    ("CSS animation", svg(#"<rect width="4" height="4" style="animation:a 1s"/>"#)),
    ("open comment", svg("<style>/* </style>" + square)), ("other selector", svg("<style>rect{fill:red}</style>" + square)),
    ("dashes", svg(#"<path d="M0 0H4" stroke="red" stroke-dasharray=".0001"/>"#)),
    ("clip loop", svg(##"<clipPath id="c"><rect clip-path="url(#c)" width="4" height="4"/></clipPath><rect clip-path="url(#c)" width="4" height="4"/>"##)),
    ("gradient loop", svg(##"<linearGradient id="a" href="#b"/><linearGradient id="b" href="#a"/><rect width="4" height="4" fill="url(#a)"/>"##)),
    ("missing paint", svg(##"<rect width="4" height="4" fill="url(#a)"/>"##)),
    ("paint that is a clip", svg(##"<clipPath id="a"/><rect width="4" height="4" fill="url(#a)"/>"##)),
    ("bad path", svg(#"<path d="M0 0L1"/>"#)), ("path without a start", svg(#"<path d="L1 1"/>"#)), ("not a number", svg(#"<path d="M0 nan"/>"#)),
    ("huge number", svg(#"<rect width="1e300" height="4"/>"#)), ("huge scale", svg(#"<g transform="scale(1e6)"><rect width="1" height="1" transform="scale(1e6)"/></g>"#)),
    ("deep", svg(String(repeating: "<g>", count: 40) + String(repeating: "</g>", count: 40))),
    ("too many shapes", svg(String(repeating: "<path/>", count: StaticSVG.Limit.elements))),
    ("too many segments", svg(#"<path d="M0 0\#(String(repeating: "h1", count: StaticSVG.Limit.segments))"/>"#)),
    ("too many layers", svg(String(repeating: #"<g opacity=".5"/>"#, count: StaticSVG.Limit.layers + 1))),
] {
    check(Picture(source) == nil, "refuses \(name)")
}
check(StaticSVG.image(Data(svg(square).utf8) + [0], fitting: (9, 9)) == nil, "zero bytes")
check(StaticSVG.image(svg(square).data(using: .utf16)!, fitting: (9, 9)) == nil, "UTF-16")
check(StaticSVG.image(Data([0x1F, 0x8B, 8, 0]), fitting: (9, 9)) == nil, "compressed SVG")
check(StaticSVG.image(Data(svg(square + String(repeating: " ", count: StaticSVG.Limit.bytes)).utf8), fitting: (9, 9)) == nil, "too many bytes")
for seconds in [0, -1, .nan, .infinity, Double.leastNormalMagnitude] {
    check(StaticSVG.image(Data(svg(square).utf8), fitting: (9, 9), seconds: seconds) == nil, "a missed or invalid deadline draws nothing")
}
// Nested transparency layers can each need their own canvas; sibling groups reuse the same space.
for depth in [StaticSVG.Limit.nestedLayers, StaticSVG.Limit.nestedLayers + 1] {
    let group = String(repeating: #"<g opacity=".9">"#, count: depth) + square + String(repeating: "</g>", count: depth)
    check((Picture(svg(group + group)) != nil) == (depth == StaticSVG.Limit.nestedLayers), "bounded simultaneous layers")
}
// Input made to be slow must still end at the deadline.
for (name, source) in [
    ("comments", svg("<style>" + String(repeating: "/*", count: 400_000) + "</style>")),
    ("markup", svg(String(repeating: "<!---->", count: 120_000) + square)),
    ("comments before a DTD", String(repeating: "<!---->", count: 120_000) + "<!DOCTYPE svg" + String(repeating: " ", count: 100_000)),
    ("layers", svg(String(repeating: #"<g opacity=".9">"#, count: 20) + String(repeating: square, count: 3_000) + String(repeating: "</g>", count: 20))),
] {
    let start = Date()
    _ = StaticSVG.image(Data(source.utf8), fitting: PictureLimit.box)
    check(Date().timeIntervalSince(start) < StaticSVG.Limit.seconds + 1, "\(name) took too long")
}

// MARK: Commands

let fileID = "spaces/A/messages/M.M/attachments/AAT=="
let client = Client(token: "secret-token", protocols: [Stub.self])
let logo = Data(figma.utf8)
let mediaPath = "/v1/media/Ab%2B/c%20d%3Fx%3D1%23y"

func attached(_ changes: [String: Any?] = [:]) -> [String: Any] {
    var file: [String: Any] = [
        "name": fileID, "contentName": "photo.png", "contentType": "image/png", "source": "UPLOADED_CONTENT",
        "attachmentDataRef": ["resourceName": "Ab+/c d?x=1#y"],
        "thumbnailUri": "https://untrusted.example/thumb", "downloadUri": "https://untrusted.example/file",
    ]
    for (key, value) in changes { file[key] = value }
    return file
}
let vector: [String: Any?] = ["contentName": "logo.svg", "contentType": "image/svg+xml"]
func serve(_ file: [String: Any], _ media: Stub.Answer) {
    let message = try! JSONSerialization.data(withJSONObject: ["attachment": [file]])
    Stub.answer { $0.path().hasPrefix("/v1/media/") ? media : Stub.Answer(body: message) }
}
func outcome(_ work: () async throws -> Output) async -> Output {
    do { return try await work() } catch { return Output(error: describe(error)) }
}
func flagged(_ changes: [String: Any?]) -> Bool? {
    let file = try! JSONDecoder().decode(
        RawMessage.Attachment.self, from: JSONSerialization.data(withJSONObject: attached(changes)))
    return fileInfo(file)?.image
}

for type in ["image/png", "IMAGE/JPEG", "image/gif", "image/webp", "image/heic", "image/svg+xml", "image/svg+xml; charset=utf-8"] {
    check(flagged(["contentType": type]) == true, "\(type) is an image")
}
for type in ["", "application/octet-stream", "text/xml", "text/plain"] {
    check(flagged(["contentType": type, "contentName": "Logo.SVG"]) == true, "an SVG sent as '\(type)'")
    check(flagged(["contentType": type, "contentName": "logo.svg.exe"]) == nil, "only the last extension counts")
}
for changes in [["contentType": "application/pdf"], ["contentType": "text/html", "contentName": "a.svg"], ["source": nil],
                ["source": "DRIVE_FILE"], ["driveDataRef": ["driveFileId": "d"]], ["attachmentDataRef": nil]] as [[String: Any?]] {
    check(flagged(changes) == nil, "not an uploaded image: \(changes)")
}

for (name, changes, body, small, large) in [
    ("photo", [:], sample(2_000, 1_000), [720, 360], [2_000, 1_000]),
    ("small image", [:], sample(30, 20), [30, 20], [30, 20]),
    ("turned photo", ["contentType": "image/jpeg"], sample(1_200, 400, type: .jpeg, orientation: 6), [180, 540], [400, 1_200]),
    ("animation", ["contentType": "image/gif"], sample(40, 40, type: .gif, frames: 3), [40, 40], [40, 40]),
    ("logo", vector, logo, [540, 540], [1_800, 1_800]),
    ("legacy logo", vector, Data(legacy.utf8), [540, 540], [1_800, 1_800]),
] as [(String, [String: Any?], Data, [Int], [Int])] {
    for (wanted, command) in [(small, thumbnail), (large, previewFile)] {
        serve(attached(changes), Stub.Answer(body: body, headers: ["Content-Type": "application/octet-stream"]))
        let output = await outcome { try await command(fileID, client) }
        check(output.error.isEmpty && shape(output) == wanted, "\(name): \(shape(output)) \(output.error)")
        check(Stub.paths == ["/v1/spaces/A/messages/M.M", mediaPath], "\(name) uses the message, then its media: \(Stub.paths)")
        check(Stub.calls.allSatisfy {
            $0.url?.scheme == "https" && $0.url?.host() == "chat.googleapis.com" && $0.httpMethod == "GET"
                && $0.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token"
        }, "\(name) stays with Google Chat")
    }
}

// Refused before the media is requested
for changes in [["contentType": "application/pdf"], ["source": "DRIVE_FILE"], ["driveDataRef": ["driveFileId": "d"]],
                ["name": "spaces/A/messages/M.M/attachments/other"], ["name": "spaces/B/messages/M.M/attachments/AAT=="],
                ["attachmentDataRef": nil], ["attachmentDataRef": ["resourceName": "../../v1/spaces"]]] as [[String: Any?]] {
    for command in [thumbnail, previewFile] {
        serve(attached(changes), Stub.Answer(body: sample(9, 9)))
        let output = await outcome { try await command(fileID, client) }
        check(output.thumbnail == nil && !output.error.isEmpty && Stub.calls.count == 1, "no media for \(changes): \(output.error)")
    }
}

// Photos and screenshots of an ordinary size
let camera = photo(4_032, 3_024, type: .jpeg), screenshot = photo(1_800, 1_100, type: .png)
for (name, changes, body, wanted) in [
    ("camera photo", ["contentType": "image/jpeg"], camera, [720, 540]), ("screenshot", [:], screenshot, [720, 440]),
] as [(String, [String: Any?], Data, [Int])] {
    check((2 * 1024 * 1024 + 1...PictureLimit.bytes).contains(body.count), "\(name) has a realistic size: \(body.count)")
    serve(attached(changes), Stub.Answer(body: body, headers: ["Content-Length": "\(body.count)"]))
    let start = Date()
    let output = await outcome { try await thumbnail(fileID, client: client) }
    check(shape(output) == wanted, "\(name): \(shape(output)) \(output.error)")
    check((output.thumbnail ?? "").utf8.count <= 2_796_204, "\(name) fits the app's limit")
    check(Date().timeIntervalSince(start) < 10, "\(name) took too long")
}

// Left for a click. The app compares this text exactly.
let wait = "Open this image to preview it."
for type in ["image/heic", "image/tiff", "IMAGE/BMP; x=y"] {
    serve(attached(["contentType": type]), Stub.Answer(body: sample(9, 9)))
    let output = await outcome { try await thumbnail(fileID, client: client) }
    check(output.error == wait && output.thumbnail == nil && Stub.paths == ["/v1/spaces/A/messages/M.M"], "\(type) is not downloaded: \(output.error)")
}
serve(attached(["contentType": "image/tiff"]), Stub.Answer(body: sample(9, 9, type: .tiff)))
check(shape(await outcome { try await previewFile(fileID, client: client) }) == [9, 9], "a click opens TIFF")
for (name, changes, answer) in [
    ("announced size", [:], Stub.Answer(body: sample(9, 9), headers: ["Content-Length": "\(PictureLimit.bytes + 1)"])),
    ("actual size", [:], Stub.Answer(body: sample(9, 9) + Data(count: PictureLimit.bytes))),
    ("too many pixels", [:], Stub.Answer(body: sample(16_001, 1_000))),
    ("too long", [:], Stub.Answer(body: sample(20_001, 1))),
    ("TIFF called PNG", [:], Stub.Answer(body: sample(9, 9, type: .tiff))),
    ("large SVG", vector, Stub.Answer(body: logo + Data(repeating: 0x20, count: PictureLimit.svgBytes))),
] as [(String, [String: Any?], Stub.Answer)] {
    serve(attached(changes), answer)
    let output = await outcome { try await thumbnail(fileID, client: client) }
    check(output.error == wait && output.thumbnail == nil && Stub.paths.count == 2, "\(name) waits for a click: \(output.error)")
}
let exact = sample(9, 9)
serve(attached(), Stub.Answer(body: exact + Data(count: PictureLimit.bytes - exact.count)))
check(shape(await outcome { try await thumbnail(fileID, client: client) }) == [9, 9], "exactly the limit is allowed")

// Real failures keep their own text
for (status, body, text) in [
    (401, "{}", "UNAUTHENTICATED"), (403, #"{"error":{"status":"PERMISSION_DENIED"}}"#, "PERMISSION_DENIED"),
    (429, "{}", "rate limited"), (503, "", "HTTP 503"),
] {
    serve(attached(), Stub.Answer(status: status, body: Data(body.utf8)))
    let output = await outcome { try await thumbnail(fileID, client: client) }
    check(output.error.contains(text) && output.error != wait, "\(status): \(output.error)")
}
let message = try JSONSerialization.data(withJSONObject: ["attachment": [attached()]])
Stub.answer { $0.path().hasPrefix("/v1/media/") ? nil : Stub.Answer(body: message) }
check(await outcome { try await thumbnail(fileID, client: client) }.error.contains("connection lost"), "a dropped connection")

// Refused afterwards
let padding = Data(repeating: 0x20, count: PictureLimit.svgBytes)
for (name, changes, answer) in [
    ("redirect", [:], Stub.Answer(status: 302, headers: ["Location": "https://untrusted.example/x"])),
    ("web page", [:], Stub.Answer(body: Data("<html>".utf8), headers: ["Content-Type": "text/html"])),
    ("forbidden", [:], Stub.Answer(status: 403, body: Data(#"{"error":{"status":"PERMISSION_DENIED","message":"private detail"}}"#.utf8))),
    ("more than a click allows", [:], Stub.Answer(body: sample(30_001, 1))),
    ("not an image", [:], Stub.Answer(body: Data("hello".utf8))),
    ("SVG called PNG", [:], Stub.Answer(body: logo)),
    ("PNG called SVG", vector, Stub.Answer(body: sample(9, 9))),
    ("active SVG", vector, Stub.Answer(body: Data(svg("<script/>").utf8))),
] as [(String, [String: Any?], Stub.Answer)] {
    serve(attached(changes), answer)
    let output = await outcome { try await thumbnail(fileID, client: client) }
    check(output.thumbnail == nil && !output.error.isEmpty && output.error != wait && Stub.paths.count == 2, "\(name): \(output.error)")
    check(!["untrusted", "private detail", "secret-token", "Ab+"].contains { output.error.contains($0) }, "\(name) leaks: \(output.error)")
}
serve(attached(vector), Stub.Answer(body: logo + padding))
check(shape(await outcome { try await previewFile(fileID, client: client) }) == [1_800, 1_800], "a click allows a larger SVG")
serve(attached(vector), Stub.Answer(body: Data(svg("<script/>").utf8)))
check(await outcome { try await previewFile(fileID, client: client) }.error.contains("download it"), "the original can still be saved")

for bad in [["thumbnail"], ["thumbnail", fileID], ["thumbnail", fileID, "tiny"], ["thumbnail", fileID, "display", "x"],
            ["thumbnail", "spaces/A/messages/../attachments/F", "display"], ["thumbnail", "https://untrusted.example", "display"],
            ["thumbnail", "spaces/A/messages/M", "display"]] {
    Stub.answer { _ in nil }
    check((try? Command(bad)) == nil && Stub.calls.isEmpty, "rejects \(bad)")
}
if case .thumbnail(fileID)? = try? Command(["thumbnail", fileID, "display"]) {} else { check(false, "thumbnail command") }

// The whole command, in a slot and for one account
TestHooks.protocols = [Stub.self]
try FileManager.default.createDirectory(at: TestHooks.support, withIntermediateDirectories: true)
Stub.answer { _ in nil }
let signedOut = await run(["--slot=google:2", "--account=" + String(repeating: "0", count: 32), "thumbnail", fileID, "display"])
check(signedOut.thumbnail == nil && signedOut.error.contains("not signed in") && Stub.calls.isEmpty, "signed out: \(signedOut.error)")
try AccountSlot.$number.withValue(2) { try Keychain.save(Session(
    client: Installed(client_id: "1.apps.googleusercontent.com", client_secret: "x"), me: "users/1", accessToken: "secret-token",
    refreshToken: "refresh", expiresAt: Date(timeIntervalSinceNow: 3_600), readState: false)) }
serve(attached(vector), Stub.Answer(body: logo))
let mine = await run(["--slot=google:2", "--account=" + accountKey("users/1")!, "thumbnail", fileID, "display"])
check(shape(mine) == [540, 540] && Stub.calls.count == 2, "the signed-in account: \(mine.error)")
serve(attached(vector), Stub.Answer(body: logo))
let other = await run(["--slot=google:2", "--account=" + accountKey("users/2")!, "thumbnail", fileID, "display"])
check(other.accountChanged == true && other.thumbnail == nil && Stub.calls.isEmpty, "another account asks for nothing")
let reply = String(decoding: try encode(mine), as: UTF8.self)
check(reply.contains(#""thumbnail":"iVBOR"#) && !reply.contains("secret-token"), "one PNG in the reply")
try? FileManager.default.removeItem(at: TestHooks.support)

print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
#endif
