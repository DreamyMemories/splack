// Draws simple, static SVG artwork such as logos. Uploaded files are untrusted, so this reads a small part of the
// format into plain values and draws those with Core Graphics. It never opens a link, a file or a font, and never runs
// anything. A file that needs more than this is refused as a whole, because half a logo is worse than none.
import CoreGraphics
import Foundation
import Synchronization

struct StaticSVG {
    enum Limit {
        static let bytes = 1024 * 1024
        static let elements = 4_000
        static let depth = 24
        static let attributes = 64  // on one element
        static let rules = 1_000
        static let declarations = 64  // in one rule
        static let segments = 50_000  // of all paths together
        static let layers = 200
        static let nestedLayers = 4  // a transparency layer can need a full extra canvas (12.4 MiB)
        static let clipShapes = 50
        static let stops = 64
        static let links = 4  // from one gradient to the next
        static let coordinate = 1e6
        static let scale = 1e9
        static let aspect = 50.0
        static let seconds = 3.0
    }

    /// Anything unsupported, malformed or too large.
    struct Refused: Error {}

    struct Element: Sendable {
        var name: String
        var attributes: [String: String]
        var children: [Element] = []
    }

    fileprivate struct Rule: Sendable {
        var name: String
        var declarations: [(String, String)]
    }

    /// An element with the groups around it, because clips and gradients inherit from where they are written.
    fileprivate struct Named {
        var element: Element
        var ancestors: [Element]
    }

    private let root: Element
    private let rules: [Rule]
    private let ids: [String: Named]
    private let view: CGRect

    /// Draws the artwork as large as fits in `box`, because it stays sharp at any size. Reading and drawing share one
    /// deadline. Work that misses it is abandoned, and ends with this short-lived helper at the latest.
    static func image(
        _ data: Data, fitting box: (width: Int, height: Int), maxPixels: Int = .max, seconds: Double = Limit.seconds
    ) -> CGImage? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let deadline = DispatchTime.now() + seconds
        let result = Handoff()
        let thread = Thread {
            result.finish(try? StaticSVG(data).draw(fitting: box, maxPixels: maxPixels))
        }
        thread.stackSize = 4 * 1024 * 1024
        thread.start()
        return result.wait(until: deadline)
    }

    private init(_ data: Data) throws {
        guard let text = Self.plainXML(data) else { throw Refused() }
        let reader = SVGReader()
        let parser = XMLParser(data: text)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), !reader.refused, let root = reader.root, root.name == "svg" else { throw Refused() }
        self.root = root
        rules = try CSS.rules(reader.css)
        view = try Self.view(of: root)
        var ids: [String: Named] = [:]
        func collect(_ element: Element, _ ancestors: [Element]) {
            if let id = element.attributes["id"], ids[id] == nil { ids[id] = Named(element: element, ancestors: ancestors) }
            for child in element.children { collect(child, ancestors + [element]) }
        }
        collect(root, [])
        self.ids = ids
    }

    /// UTF-8 without a DOCTYPE, so there are no entities to expand and no DTD to load, and without
    /// processing instructions such as xml-stylesheet. The parser never sees anything else.
    static func plainXML(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= Limit.bytes, String(data: data, encoding: .utf8) != nil else { return nil }
        var bytes = Array(data)[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        bytes = bytes.drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
        if bytes.starts(with: Array("<?xml ".utf8)) {
            guard let end = bytes.prefix(200).firstIndex(of: UInt8(ascii: ">")) else { return nil }
            let declaration = String(decoding: bytes[...end], as: UTF8.self).lowercased()
            guard declaration.hasSuffix("?>"), !declaration.contains("encoding")
                    || declaration.contains(#/encoding\s*=\s*["'](utf-8|us-ascii)["']/#) else { return nil }
            bytes = bytes[(end + 1)...]
        }
        bytes = withoutIllustratorDTD(bytes)
        for index in bytes.indices {
            if bytes[index] == 0 { return nil }
            guard bytes[index] == UInt8(ascii: "<") else { continue }
            let next = bytes[(index + 1)...]
            if next.first == UInt8(ascii: "?") { return nil }
            if next.first == UInt8(ascii: "!"), !next.starts(with: Array("!--".utf8)), !next.starts(with: Array("![CDATA[".utf8)) {
                return nil
            }
        }
        return Data(bytes)
    }

    /// Older versions of Illustrator declare the SVG and XLink namespaces as entities, and use them only in the opening
    /// tag. Exactly that DTD is dropped and the two bindings are written out from the constants below. Everything else
    /// comes back as it was: `plainXML` refuses any other DTD, and the parser any other use of the entities.
    private static func withoutIllustratorDTD(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var start = bytes.startIndex
        while true {  // the generator comment comes first
            start = bytes[start...].firstIndex { ![0x20, 0x09, 0x0A, 0x0D].contains($0) } ?? bytes.endIndex
            guard bytes[start...].starts(with: "<!--".utf8) else { break }
            guard let end = bytes[(start + 4)...].indices.first(where: { bytes[$0...].starts(with: "-->".utf8) }) else { return bytes }
            start = end + 3
        }
        guard bytes[start...].starts(with: "<!DOCTYPE".utf8) else { return bytes }
        let head = String(decoding: bytes[start...].prefix(4096), as: UTF8.self)
        let prologue = #/
            <!DOCTYPE\s+svg\s+PUBLIC\s+(["'])-\/\/W3C\/\/DTD\ SVG\ 1\.1\/\/EN\1
            \s+(["'])http:\/\/www\.w3\.org\/Graphics\/SVG\/1\.1\/DTD\/svg11\.dtd\2\s*\[
            \s*<!ENTITY\s+ns_svg\s+(["'])http:\/\/www\.w3\.org\/2000\/svg\3\s*>
            \s*<!ENTITY\s+ns_xlink\s+(["'])http:\/\/www\.w3\.org\/1999\/xlink\4\s*>
            \s*\]\s*>\s*<svg
            /#.asciiOnlyWhitespace().matchingSemantics(.unicodeScalar)
        let attribute = #/\s+([^\s"'=<>\/]+)\s*=\s*("[^"<]*"|'[^'<]*')/#.asciiOnlyWhitespace().matchingSemantics(.unicodeScalar)
        guard let match = head.prefixMatch(of: prologue) else { return bytes }
        var rest = head[match.range.upperBound...]
        var tag = "<svg"
        var bound = 0
        while let next = rest.prefixMatch(of: attribute) {
            switch (next.1, next.2.dropFirst().dropLast()) {
            case ("xmlns", "&ns_svg;"):
                tag += #" xmlns="http://www.w3.org/2000/svg""#
                bound += 1
            case ("xmlns:xlink", "&ns_xlink;"):
                tag += #" xmlns:xlink="http://www.w3.org/1999/xlink""#
                bound += 1
            default:
                tag += next.0
            }
            rest = rest[next.range.upperBound...]
        }
        guard bound == 2, rest.drop(while: \.isWhitespace).first == ">" else { return bytes }
        let end = start + head.utf8.distance(from: head.startIndex, to: rest.startIndex)
        return (bytes[..<start] + Array(tag.utf8) + bytes[end...])[...]
    }

    private static func view(of root: Element) throws -> CGRect {
        let view: CGRect
        if let box = root.attributes["viewBox"] {
            let values = try SVGNumbers.list(box)
            guard values.count == 4 else { throw Refused() }
            view = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        } else {
            guard let width = root.attributes["width"], let height = root.attributes["height"] else { throw Refused() }
            view = CGRect(x: 0, y: 0, width: try SVGNumbers.length(width), height: try SVGNumbers.length(height))
        }
        guard view.width > 1e-3, view.height > 1e-3,
              max(view.width / view.height, view.height / view.width) <= Limit.aspect else { throw Refused() }
        return view
    }

    private final class Handoff: Sendable {
        private let image = Mutex<CGImage?>(nil)
        private let done = DispatchSemaphore(value: 0)

        func finish(_ drawn: CGImage?) {
            image.withLock { $0 = drawn }
            done.signal()
        }

        func wait(until deadline: DispatchTime) -> CGImage? {
            // A signal already queued before wait() can succeed even after the deadline.
            guard done.wait(timeout: deadline) == .success, .now() <= deadline else { return nil }
            return image.withLock { $0 }
        }
    }

    private func draw(fitting box: (width: Int, height: Int), maxPixels: Int) throws -> CGImage? {
        let scale = min(
            Double(box.width) / view.width, Double(box.height) / view.height,
            sqrt(Double(maxPixels) / (view.width * view.height)))
        let width = max(1, Int((view.width * scale + 1e-6).rounded(.down)))
        let height = max(1, Int((view.height * scale + 1e-6).rounded(.down)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // SVG counts down from the top.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / view.width, y: -CGFloat(height) / view.height)
        context.translateBy(x: -view.minX, y: -view.minY)
        var painter = SVGPainter(context: context, space: space, rules: rules, ids: ids, view: view)
        try painter.draw(root, SVGPainter.Style())
        return context.makeImage()
    }
}

// MARK: - Reading

/// Builds the tree and refuses anything that could run, load, animate or repeat something.
private final class SVGReader: NSObject, XMLParserDelegate {
    private static let namespace = "http://www.w3.org/2000/svg"
    private static let shapes: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polyline", "polygon"]
    private static let gradients: Set<String> = ["linearGradient", "radialGradient"]
    private static let containers: Set<String> = ["svg", "g", "defs", "clipPath"]
    private static let notes: Set<String> = ["title", "desc", "metadata"]

    private(set) var root: StaticSVG.Element?
    private(set) var css = ""
    private(set) var refused = false
    private var open: [StaticSVG.Element] = []
    private var skipped = 0  // depth inside notes and editor data
    private var inStyle = false
    private var count = 0

    private func refuse(_ parser: XMLParser) {
        refused = true
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        count += 1
        guard !refused, count <= StaticSVG.Limit.elements, open.count + skipped < StaticSVG.Limit.depth,
              attributes.count <= StaticSVG.Limit.attributes, !inStyle, name.lowercased() != "script" else { return refuse(parser) }
        if skipped > 0 { skipped += 1; return }
        guard namespaceURI == Self.namespace else {
            // Inkscape and Illustrator keep their own data beside the artwork. It is never drawn.
            guard !open.isEmpty, namespaceURI?.isEmpty == false, namespaceURI != "http://www.w3.org/1999/xhtml" else {
                return refuse(parser)
            }
            skipped = 1
            return
        }
        guard Self.isSafe(attributes, on: name) else { return refuse(parser) }
        if Self.notes.contains(name), !open.isEmpty { skipped = 1; return }

        let parent = open.last?.name
        let fits = switch name {
        case "svg": parent == nil
        case "style":
            (parent == "svg" || parent == "defs" || parent == "g")
                && ["", "text/css"].contains(attributes["type"] ?? "") && ["", "all"].contains(attributes["media"] ?? "")
        case "stop": parent.map(Self.gradients.contains) == true
        case let shape where Self.shapes.contains(shape): parent.map(Self.containers.contains) == true
        case let other where Self.containers.contains(other) || Self.gradients.contains(other):
            parent == "svg" || parent == "g" || parent == "defs"
        default: false
        }
        guard fits else { return refuse(parser) }
        if name == "style" { inStyle = true; return }
        open.append(StaticSVG.Element(name: name, attributes: attributes))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if skipped > 0 { skipped -= 1; return }
        if inStyle { inStyle = false; css += "\n"; return }
        guard let element = open.popLast() else { return }
        if open.isEmpty { root = element } else { open[open.count - 1].children.append(element) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if inStyle { css += string } }
    func parser(_ parser: XMLParser, foundCDATA block: Data) { if inStyle { css += String(decoding: block, as: UTF8.self) } }
    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        refuse(parser)
        return nil
    }

    private static func isSafe(_ attributes: [String: String], on name: String) -> Bool {
        attributes.allSatisfy { key, value in
            let local = key.split(separator: ":").last.map { $0.lowercased() } ?? ""
            if local.hasPrefix("on") || local == "src" || key.lowercased() == "xml:base" { return false }
            if local == "href" { return gradients.contains(name) && value.hasPrefix("#") && value.count > 1 }
            return key.contains(":") || CSS.isLocal(value)
        }
    }
}

/// The part of CSS that drawing programs export: `.name, .other { property: value }`.
private enum CSS {
    /// Whether every url() stays inside the document.
    static func isLocal(_ value: String) -> Bool {
        let text = value.lowercased()
        return text.matches(of: #/url\s*\(/#).allSatisfy { match in
            text[match.range.upperBound...].prefixMatch(of: #/\s*["']?#/#) != nil
        }
    }

    static func rules(_ source: String) throws -> [StaticSVG.Rule] {
        let sheet = try withoutComments(source)
        guard isLocal(sheet), !sheet.contains(where: { "@\\<".contains($0) }) else { throw StaticSVG.Refused() }
        var rules: [StaticSVG.Rule] = []
        var rest = sheet[...]
        while let open = rest.firstIndex(of: "{") {
            guard let close = rest[open...].firstIndex(of: "}") else { throw StaticSVG.Refused() }
            let body = try declarations(String(rest[rest.index(after: open)..<close]))
            for selector in rest[..<open].split(separator: ",", omittingEmptySubsequences: false) {
                let name = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                guard name.wholeMatch(of: #/\.[A-Za-z_\-][A-Za-z0-9_\-]{0,127}/#) != nil,
                      rules.count < StaticSVG.Limit.rules else { throw StaticSVG.Refused() }
                rules.append(StaticSVG.Rule(name: String(name.dropFirst()), declarations: body))
            }
            rest = rest[rest.index(after: close)...]
        }
        guard rest.allSatisfy(\.isWhitespace) else { throw StaticSVG.Refused() }
        return rules
    }

    private static func withoutComments(_ source: String) throws -> String {
        let bytes = Array(source.utf8)
        var kept: [UInt8] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index...].starts(with: [0x2F, 0x2A]) else { kept.append(bytes[index]); index += 1; continue }
            index += 2
            while index < bytes.count, !bytes[index...].starts(with: [0x2A, 0x2F]) { index += 1 }
            guard index < bytes.count else { throw StaticSVG.Refused() }
            index += 2
            kept.append(0x20)
        }
        return String(decoding: kept, as: UTF8.self)
    }

    static func declarations(_ source: String) throws -> [(String, String)] {
        guard isLocal(source), !source.contains(where: { "@\\<{}!".contains($0) }), !source.contains("/*") else {
            throw StaticSVG.Refused()
        }
        let parts = source.split(separator: ";")
        guard parts.count <= StaticSVG.Limit.declarations else { throw StaticSVG.Refused() }
        return try parts.compactMap { part in
            if part.allSatisfy(\.isWhitespace) { return nil }
            guard let colon = part.firstIndex(of: ":") else { throw StaticSVG.Refused() }
            return (
                part[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                part[part.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

/// Reads numbers the way SVG packs them, such as "1-2.5.5e1".
private struct SVGNumbers {
    private let bytes: [UInt8]
    private var index = 0

    init(_ text: String) { bytes = Array(text.utf8) }

    static func list(_ text: String) throws -> [Double] {
        var numbers = SVGNumbers(text)
        var values: [Double] = []
        while !numbers.isAtEnd { values.append(try numbers.next()) }
        return values
    }

    /// A number in user units, or a percentage of `whole` when there is one.
    static func length(_ text: String, of whole: Double? = nil) throws -> Double {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var unit = 1.0
        if text.hasSuffix("px") {
            text.removeLast(2)
        } else if text.hasSuffix("%"), let whole {
            text.removeLast()
            unit = whole / 100
        }
        let values = try list(text)
        guard values.count == 1 else { throw StaticSVG.Refused() }
        return values[0] * unit
    }

    var isAtEnd: Bool {
        mutating get {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D, 0x2C].contains(bytes[index]) { index += 1 }
            return index == bytes.count
        }
    }

    /// The next letter, or nil when a number or the end follows.
    mutating func letter() -> UInt8? {
        guard !isAtEnd, (0x41...0x5A).contains(bytes[index]) || (0x61...0x7A).contains(bytes[index]) else { return nil }
        index += 1
        return bytes[index - 1]
    }

    /// Arc flags are single digits that may touch what follows.
    mutating func flag() throws -> Bool {
        guard !isAtEnd, bytes[index] == 0x30 || bytes[index] == 0x31 else { throw StaticSVG.Refused() }
        index += 1
        return bytes[index - 1] == 0x31
    }

    mutating func point() throws -> CGPoint { CGPoint(x: try next(), y: try next()) }

    mutating func next() throws -> Double {
        guard !isAtEnd else { throw StaticSVG.Refused() }
        let start = index
        func digits(_ from: Int) -> Int {
            var end = from
            while end < bytes.count, (0x30...0x39).contains(bytes[end]) { end += 1 }
            return end
        }
        func isSign(_ at: Int) -> Bool { at < bytes.count && (bytes[at] == 0x2B || bytes[at] == 0x2D) }
        if isSign(index) { index += 1 }
        let whole = digits(index)
        var found = whole - index
        index = whole
        if index < bytes.count, bytes[index] == 0x2E {
            let end = digits(index + 1)
            found += end - index - 1
            index = end
        }
        if index < bytes.count, bytes[index] | 0x20 == 0x65 {
            let from = isSign(index + 1) ? index + 2 : index + 1
            let end = digits(from)
            if end > from { index = end }
        }
        // strtod also takes "1." and ".5", which Double's own parser may not.
        guard found > 0, index - start <= 64,
              case let value = strtod(String(decoding: bytes[start..<index], as: UTF8.self), nil),
              value.isFinite, abs(value) <= StaticSVG.Limit.coordinate else { throw StaticSVG.Refused() }
        return value
    }
}

private struct SVGColor: Equatable {
    var red = 0.0, green = 0.0, blue = 0.0, alpha = 1.0

    init() {}

    init(_ text: String) throws {
        let name = text.lowercased()
        if name.hasPrefix("#") {
            var digits = String(name.dropFirst())
            if digits.count == 3 || digits.count == 4 { digits = digits.map { "\($0)\($0)" }.joined() }
            guard digits.count == 6 || digits.count == 8, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let value = UInt32(digits, radix: 16) else { throw StaticSVG.Refused() }
            self.init(digits.count == 6 ? value << 8 | 0xFF : value)
        } else if let match = name.wholeMatch(of: #/rgba?\(([0-9.%,\/\s+\-e]*)\)/#) {
            let parts = match.1.split(whereSeparator: { $0 == "," || $0 == "/" || $0.isWhitespace }).map(String.init)
            guard parts.count == 3 || parts.count == 4 else { throw StaticSVG.Refused() }
            self.init()
            func channel(_ part: String) throws -> Double {
                min(1, max(0, try SVGNumbers.length(part, of: 255) / 255))
            }
            (red, green, blue) = (try channel(parts[0]), try channel(parts[1]), try channel(parts[2]))
            if parts.count == 4 { alpha = min(1, max(0, try SVGNumbers.length(parts[3], of: 1))) }
        } else if name == "transparent" {
            self.init()
            alpha = 0
        } else if let value = Self.named[name] {
            self.init(value << 8 | 0xFF)
        } else {
            throw StaticSVG.Refused()
        }
    }

    private init(_ value: UInt32) {
        func channel(_ shift: UInt32) -> Double { Double(value >> shift & 0xFF) / 255 }
        (red, green, blue, alpha) = (channel(24), channel(16), channel(8), channel(0))
    }

    func cgColor(_ space: CGColorSpace, opacity: Double) -> CGColor? {
        CGColor(colorSpace: space, components: [red, green, blue, alpha * opacity])
    }

    /// The CSS color keywords.
    private static let named: [String: UInt32] = [
        "aliceblue": 0xF0F8FF, "antiquewhite": 0xFAEBD7, "aqua": 0x00FFFF, "aquamarine": 0x7FFFD4, "azure": 0xF0FFFF,
        "beige": 0xF5F5DC, "bisque": 0xFFE4C4, "black": 0x000000, "blanchedalmond": 0xFFEBCD, "blue": 0x0000FF,
        "blueviolet": 0x8A2BE2, "brown": 0xA52A2A, "burlywood": 0xDEB887, "cadetblue": 0x5F9EA0, "chartreuse": 0x7FFF00,
        "chocolate": 0xD2691E, "coral": 0xFF7F50, "cornflowerblue": 0x6495ED, "cornsilk": 0xFFF8DC, "crimson": 0xDC143C,
        "cyan": 0x00FFFF, "darkblue": 0x00008B, "darkcyan": 0x008B8B, "darkgoldenrod": 0xB8860B, "darkgray": 0xA9A9A9,
        "darkgreen": 0x006400, "darkgrey": 0xA9A9A9, "darkkhaki": 0xBDB76B, "darkmagenta": 0x8B008B,
        "darkolivegreen": 0x556B2F, "darkorange": 0xFF8C00, "darkorchid": 0x9932CC, "darkred": 0x8B0000,
        "darksalmon": 0xE9967A, "darkseagreen": 0x8FBC8F, "darkslateblue": 0x483D8B, "darkslategray": 0x2F4F4F,
        "darkslategrey": 0x2F4F4F, "darkturquoise": 0x00CED1, "darkviolet": 0x9400D3, "deeppink": 0xFF1493,
        "deepskyblue": 0x00BFFF, "dimgray": 0x696969, "dimgrey": 0x696969, "dodgerblue": 0x1E90FF, "firebrick": 0xB22222,
        "floralwhite": 0xFFFAF0, "forestgreen": 0x228B22, "fuchsia": 0xFF00FF, "gainsboro": 0xDCDCDC,
        "ghostwhite": 0xF8F8FF, "gold": 0xFFD700, "goldenrod": 0xDAA520, "gray": 0x808080, "green": 0x008000,
        "greenyellow": 0xADFF2F, "grey": 0x808080, "honeydew": 0xF0FFF0, "hotpink": 0xFF69B4, "indianred": 0xCD5C5C,
        "indigo": 0x4B0082, "ivory": 0xFFFFF0, "khaki": 0xF0E68C, "lavender": 0xE6E6FA, "lavenderblush": 0xFFF0F5,
        "lawngreen": 0x7CFC00, "lemonchiffon": 0xFFFACD, "lightblue": 0xADD8E6, "lightcoral": 0xF08080,
        "lightcyan": 0xE0FFFF, "lightgoldenrodyellow": 0xFAFAD2, "lightgray": 0xD3D3D3, "lightgreen": 0x90EE90,
        "lightgrey": 0xD3D3D3, "lightpink": 0xFFB6C1, "lightsalmon": 0xFFA07A, "lightseagreen": 0x20B2AA,
        "lightskyblue": 0x87CEFA, "lightslategray": 0x778899, "lightslategrey": 0x778899, "lightsteelblue": 0xB0C4DE,
        "lightyellow": 0xFFFFE0, "lime": 0x00FF00, "limegreen": 0x32CD32, "linen": 0xFAF0E6, "magenta": 0xFF00FF,
        "maroon": 0x800000, "mediumaquamarine": 0x66CDAA, "mediumblue": 0x0000CD, "mediumorchid": 0xBA55D3,
        "mediumpurple": 0x9370DB, "mediumseagreen": 0x3CB371, "mediumslateblue": 0x7B68EE, "mediumspringgreen": 0x00FA9A,
        "mediumturquoise": 0x48D1CC, "mediumvioletred": 0xC71585, "midnightblue": 0x191970, "mintcream": 0xF5FFFA,
        "mistyrose": 0xFFE4E1, "moccasin": 0xFFE4B5, "navajowhite": 0xFFDEAD, "navy": 0x000080, "oldlace": 0xFDF5E6,
        "olive": 0x808000, "olivedrab": 0x6B8E23, "orange": 0xFFA500, "orangered": 0xFF4500, "orchid": 0xDA70D6,
        "palegoldenrod": 0xEEE8AA, "palegreen": 0x98FB98, "paleturquoise": 0xAFEEEE, "palevioletred": 0xDB7093,
        "papayawhip": 0xFFEFD5, "peachpuff": 0xFFDAB9, "peru": 0xCD853F, "pink": 0xFFC0CB, "plum": 0xDDA0DD,
        "powderblue": 0xB0E0E6, "purple": 0x800080, "rebeccapurple": 0x663399, "red": 0xFF0000, "rosybrown": 0xBC8F8F,
        "royalblue": 0x4169E1, "saddlebrown": 0x8B4513, "salmon": 0xFA8072, "sandybrown": 0xF4A460, "seagreen": 0x2E8B57,
        "seashell": 0xFFF5EE, "sienna": 0xA0522D, "silver": 0xC0C0C0, "skyblue": 0x87CEEB, "slateblue": 0x6A5ACD,
        "slategray": 0x708090, "slategrey": 0x708090, "snow": 0xFFFAFA, "springgreen": 0x00FF7F, "steelblue": 0x4682B4,
        "tan": 0xD2B48C, "teal": 0x008080, "thistle": 0xD8BFD8, "tomato": 0xFF6347, "turquoise": 0x40E0D0,
        "violet": 0xEE82EE, "wheat": 0xF5DEB3, "white": 0xFFFFFF, "whitesmoke": 0xF5F5F5, "yellow": 0xFFFF00,
        "yellowgreen": 0x9ACD32,
    ]
}

// MARK: - Drawing

private struct SVGPainter {
    typealias Element = StaticSVG.Element
    typealias Refused = StaticSVG.Refused
    typealias Limit = StaticSVG.Limit

    enum Paint {
        case none
        case color(SVGColor)
        case current  // the `color` of the element that is painted, not of the one that said so
        case gradient(String)
    }

    /// What children inherit.
    struct Style {
        var color = SVGColor()
        var fill = Paint.color(SVGColor())
        var stroke = Paint.none
        var fillOpacity = 1.0
        var strokeOpacity = 1.0
        var fillRule = CGPathFillRule.winding
        var clipRule = CGPathFillRule.winding
        var width = 1.0
        var cap = CGLineCap.butt
        var join = CGLineJoin.miter
        var miter = 4.0
        var visible = true
    }

    struct Gradient {
        var radial = false
        var values: [String: String] = [:]
        var stops: [(offset: Double, color: SVGColor)] = []
    }

    let context: CGContext
    let space: CGColorSpace
    let rules: [StaticSVG.Rule]
    let ids: [String: StaticSVG.Named]
    let view: CGRect
    private let deadline = Date(timeIntervalSinceNow: Limit.seconds)
    private var segments = 0
    private var layers = 0
    private var openLayers = 0

    init(context: CGContext, space: CGColorSpace, rules: [StaticSVG.Rule], ids: [String: StaticSVG.Named], view: CGRect) {
        self.context = context
        self.space = space
        self.rules = rules
        self.ids = ids
        self.view = view
    }

    mutating func draw(_ element: Element, _ inherited: Style) throws {
        guard deadline.timeIntervalSinceNow > 0 else { throw Refused() }
        switch element.name {
        case "defs", "clipPath", "linearGradient", "radialGradient": return
        default: break
        }
        let properties = try properties(of: element)
        if properties["display"]?.lowercased() == "none" { return }
        let style = try style(properties, inherited)
        let isGroup = element.name == "g" || element.name == "svg"
        let path = isGroup ? nil : try shape(element)

        context.saveGState()
        defer { context.restoreGState() }
        if let text = element.attributes["transform"] {
            let transform = try Self.transform(text)
            guard Self.isInvertible(transform) else { return }  // drawn with no area
            context.concatenate(transform)
            let total = context.ctm
            guard [total.a, total.b, total.c, total.d, total.tx, total.ty].allSatisfy({ $0.isFinite && abs($0) <= Limit.scale })
            else { throw Refused() }
        }
        if let clip = properties["clip-path"], clip.lowercased() != "none" {
            guard try applyClip(try Self.reference(clip), to: path) else { return }
        }
        let opacity = try Self.fraction(properties["opacity"] ?? "1")
        if opacity == 0 { return }
        if opacity < 1 {
            layers += 1
            guard layers <= Limit.layers, openLayers < Limit.nestedLayers else { throw Refused() }
            openLayers += 1
            context.setAlpha(opacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer {
            if opacity < 1 {
                context.endTransparencyLayer()
                openLayers -= 1
            }
        }
        if isGroup {
            for child in element.children { try draw(child, style) }
        } else if let path, !path.isEmpty, style.visible {
            if element.name != "line" { try paint(path, style.fill, style.fillOpacity, stroke: false, style) }
            if style.width > 0 { try paint(path, style.stroke, style.strokeOpacity, stroke: true, style) }
        }
    }

    // MARK: Properties

    private static let supported: Set<String> = [
        "color", "fill", "stroke", "fill-opacity", "stroke-opacity", "fill-rule", "clip-rule", "stroke-width",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "visibility", "display", "opacity", "clip-path",
        "stop-color", "stop-opacity",
    ]
    /// These change the picture, so only a value that does nothing is accepted.
    private static let neutral: [String: Set<String>] = [
        "filter": ["none"], "mask": ["none"], "marker": ["none"], "marker-start": ["none"], "marker-mid": ["none"],
        "marker-end": ["none"], "mix-blend-mode": ["normal"], "stroke-dasharray": ["none"], "vector-effect": ["none"],
        "paint-order": ["normal"], "clip": ["auto"], "transform-origin": [], "transform-box": [],
    ]
    /// CSS that cannot affect shapes. Anything else in CSS is refused.
    private static let irrelevant = [
        "font", "text-", "letter-spacing", "word-spacing", "line-height", "white-space", "writing-mode", "direction",
        "baseline-shift", "dominant-baseline", "overflow", "enable-background", "isolation", "color-interpolation",
        "color-rendering", "shape-rendering", "image-rendering", "stroke-dashoffset", "solid-", "flood-", "lighting-color",
        "pointer-events", "user-select", "block-progression", "-inkscape-", "flex", "vertical-align",
    ]

    /// Attributes, then the style sheet, then the element's own style.
    private func properties(of element: Element) throws -> [String: String] {
        var result: [String: String] = [:]
        func set(_ name: String, _ value: String, css: Bool) throws {
            if let accepted = Self.neutral[name] {
                guard accepted.contains(value.lowercased()) else { throw Refused() }
            } else if Self.supported.contains(name) {
                if value.lowercased() == "inherit" {
                    guard !["opacity", "clip-path", "display", "stop-color", "stop-opacity"].contains(name) else { throw Refused() }
                    result[name] = nil
                } else if css, value.lowercased().hasPrefix("color(") {
                    // Figma repeats each color for wide displays. Keep the ordinary one before it.
                    guard result[name] != nil else { throw Refused() }
                } else {
                    result[name] = value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if css, !Self.irrelevant.contains(where: name.hasPrefix) {
                throw Refused()
            }
        }
        for (name, value) in element.attributes { try set(name, value, css: false) }
        if let names = element.attributes["class"]?.split(whereSeparator: \.isWhitespace).map(String.init), !names.isEmpty {
            for rule in rules where names.contains(rule.name) {
                for (name, value) in rule.declarations { try set(name, value, css: true) }
            }
        }
        if let own = element.attributes["style"] {
            for (name, value) in try CSS.declarations(own) { try set(name, value, css: true) }
        }
        return result
    }

    private func style(_ properties: [String: String], _ inherited: Style) throws -> Style {
        var style = inherited
        if let value = properties["color"], value.lowercased() != "currentcolor" { style.color = try SVGColor(value) }
        if let value = properties["fill"] { style.fill = try Self.paint(value) }
        if let value = properties["stroke"] { style.stroke = try Self.paint(value) }
        if let value = properties["fill-opacity"] { style.fillOpacity = try Self.fraction(value) }
        if let value = properties["stroke-opacity"] { style.strokeOpacity = try Self.fraction(value) }
        if let value = properties["fill-rule"] { style.fillRule = try Self.choose(value, ["nonzero": .winding, "evenodd": .evenOdd]) }
        if let value = properties["clip-rule"] { style.clipRule = try Self.choose(value, ["nonzero": .winding, "evenodd": .evenOdd]) }
        if let value = properties["stroke-width"] { style.width = try length(value, view.diagonal) }
        if let value = properties["stroke-linecap"] {
            style.cap = try Self.choose(value, ["butt": .butt, "round": .round, "square": .square])
        }
        if let value = properties["stroke-linejoin"] {
            style.join = try Self.choose(value, ["miter": .miter, "round": .round, "bevel": .bevel])
        }
        if let value = properties["stroke-miterlimit"] { style.miter = try SVGNumbers.length(value) }
        if let value = properties["visibility"] {
            style.visible = try Self.choose(value, ["visible": true, "hidden": false, "collapse": false])
        }
        guard style.width >= 0, style.miter >= 1 else { throw Refused() }
        return style
    }

    private func inherited(from ancestors: [Element]) throws -> Style {
        try ancestors.reduce(Style()) { try style(properties(of: $1), $0) }
    }

    private static func paint(_ value: String) throws -> Paint {
        switch value.lowercased() {
        case "none": return .none
        case "currentcolor": return .current
        case let text where text.hasPrefix("url"): return .gradient(try reference(value))
        default: return .color(try SVGColor(value))
        }
    }

    private static func choose<Value>(_ value: String, _ choices: [String: Value]) throws -> Value {
        guard let found = choices[value.lowercased()] else { throw Refused() }
        return found
    }

    private static func fraction(_ value: String) throws -> Double { min(1, max(0, try SVGNumbers.length(value, of: 1))) }

    private static func reference(_ value: String) throws -> String {
        guard let match = value.wholeMatch(of: #/(?i:url)\(\s*(["']?)#([^"'()\s]{1,256})\1\s*\)/#) else { throw Refused() }
        return String(match.2)
    }

    private func length(_ value: String, _ whole: Double) throws -> Double { try SVGNumbers.length(value, of: whole) }

    private static func isInvertible(_ transform: CGAffineTransform) -> Bool {
        let area = transform.a * transform.d - transform.b * transform.c
        return area.isFinite && abs(area) > 1e-18
    }

    static func transform(_ text: String) throws -> CGAffineTransform {
        var result = CGAffineTransform.identity
        var rest = text[...]
        var count = 0
        while let match = rest.prefixMatch(of: #/[\s,]*([A-Za-z]+)\s*\(([^()]*)\)/#) {
            count += 1
            guard count <= 16 else { throw Refused() }
            let values = try SVGNumbers.list(String(match.2))
            let step: CGAffineTransform
            switch (match.1, values.count) {
            case ("matrix", 6):
                step = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            case ("translate", 1), ("translate", 2):
                step = CGAffineTransform(translationX: values[0], y: values.count > 1 ? values[1] : 0)
            case ("scale", 1), ("scale", 2):
                step = CGAffineTransform(scaleX: values[0], y: values.count > 1 ? values[1] : values[0])
            case ("rotate", 1):
                step = CGAffineTransform(rotationAngle: values[0] * .pi / 180)
            case ("rotate", 3):
                step = CGAffineTransform(translationX: values[1], y: values[2])
                    .rotated(by: values[0] * .pi / 180).translatedBy(x: -values[1], y: -values[2])
            case ("skewX", 1): step = CGAffineTransform(a: 1, b: 0, c: tan(values[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case ("skewY", 1): step = CGAffineTransform(a: 1, b: tan(values[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            default: throw Refused()
            }
            result = step.concatenating(result)
            rest = rest[match.range.upperBound...]
        }
        guard rest.allSatisfy(\.isWhitespace) else { throw Refused() }
        return result
    }

    // MARK: Shapes

    private mutating func shape(_ element: Element) throws -> CGPath {
        func value(_ name: String, _ whole: Double) throws -> Double {
            try element.attributes[name].map { try length($0, whole) } ?? 0
        }
        func size(_ name: String, _ whole: Double) throws -> Double {
            let size = try value(name, whole)
            guard size >= 0 else { throw Refused() }
            return size
        }
        let path = CGMutablePath()
        let width = view.width, height = view.height
        switch element.name {
        case "path":
            try outline(element.attributes["d"] ?? "", into: path)
        case "rect":
            let rect = CGRect(
                x: try value("x", width), y: try value("y", height), width: try size("width", width), height: try size("height", height))
            guard rect.width > 0, rect.height > 0 else { break }
            func corner(_ name: String, _ whole: Double) throws -> Double? {
                guard let text = element.attributes[name], text != "auto" else { return nil }
                return try size(name, whole)
            }
            let rx = try corner("rx", width), ry = try corner("ry", height)
            let x = min(rx ?? ry ?? 0, rect.width / 2), y = min(ry ?? rx ?? 0, rect.height / 2)
            if x > 0, y > 0 { path.addRoundedRect(in: rect, cornerWidth: x, cornerHeight: y) } else { path.addRect(rect) }
        case "circle", "ellipse":
            let rx = try element.name == "circle" ? size("r", view.diagonal) : size("rx", width)
            let ry = try element.name == "circle" ? rx : size("ry", height)
            guard rx > 0, ry > 0 else { break }
            path.addEllipse(in: CGRect(x: try value("cx", width) - rx, y: try value("cy", height) - ry, width: 2 * rx, height: 2 * ry))
        case "line":
            path.move(to: CGPoint(x: try value("x1", width), y: try value("y1", height)))
            path.addLine(to: CGPoint(x: try value("x2", width), y: try value("y2", height)))
        case "polyline", "polygon":
            let values = try SVGNumbers.list(element.attributes["points"] ?? "")
            guard values.count.isMultiple(of: 2) else { throw Refused() }
            guard !values.isEmpty else { break }
            try count(values.count / 2)
            path.addLines(between: stride(from: 0, to: values.count, by: 2).map { CGPoint(x: values[$0], y: values[$0 + 1]) })
            if element.name == "polygon" { path.closeSubpath() }
        default:
            throw Refused()
        }
        return path
    }

    private mutating func count(_ more: Int) throws {
        segments += more
        guard segments <= Limit.segments else { throw Refused() }
    }

    private mutating func outline(_ text: String, into path: CGMutablePath) throws {
        var numbers = SVGNumbers(text)
        var command: UInt8 = 0
        var at = CGPoint.zero, start = CGPoint.zero
        var control = CGPoint.zero  // of the previous curve
        var previous: UInt8 = 0  // lowercase
        while !numbers.isAtEnd {
            if let letter = numbers.letter() {
                command = letter
            } else if command | 0x20 == UInt8(ascii: "z") {
                throw Refused()
            }
            let kind = command | 0x20
            guard kind == UInt8(ascii: "m") || !path.isEmpty else { throw Refused() }
            try count(1)
            let origin = command == kind ? at : .zero
            func point() throws -> CGPoint {
                let next = try numbers.point()
                let result = CGPoint(x: origin.x + next.x, y: origin.y + next.y)
                guard abs(result.x) <= Limit.scale, abs(result.y) <= Limit.scale else { throw Refused() }
                return result
            }
            func mirrored(after curves: String) -> CGPoint {
                curves.utf8.contains(previous) ? CGPoint(x: 2 * at.x - control.x, y: 2 * at.y - control.y) : at
            }
            switch kind {
            case UInt8(ascii: "m"):
                at = try point()
                start = at
                path.move(to: at)
                command = command == kind ? UInt8(ascii: "l") : UInt8(ascii: "L")  // further pairs are lines
            case UInt8(ascii: "l"):
                at = try point()
                path.addLine(to: at)
            case UInt8(ascii: "h"):
                at.x = origin.x + (try numbers.next())
                path.addLine(to: at)
            case UInt8(ascii: "v"):
                at.y = origin.y + (try numbers.next())
                path.addLine(to: at)
            case UInt8(ascii: "c"), UInt8(ascii: "s"):
                let first = kind == UInt8(ascii: "c") ? try point() : mirrored(after: "cs")
                control = try point()
                at = try point()
                path.addCurve(to: at, control1: first, control2: control)
            case UInt8(ascii: "q"), UInt8(ascii: "t"):
                control = kind == UInt8(ascii: "q") ? try point() : mirrored(after: "qt")
                at = try point()
                path.addQuadCurve(to: at, control: control)
            case UInt8(ascii: "a"):
                let radii = try numbers.point(), turn = try numbers.next()
                let large = try numbers.flag(), sweep = try numbers.flag()
                let end = try point()
                Self.arc(from: at, to: end, radii: radii, turn: turn * .pi / 180, large: large, sweep: sweep, into: path)
                at = end
            case UInt8(ascii: "z"):
                path.closeSubpath()
                at = start
            default:
                throw Refused()
            }
            previous = kind
        }
    }

    /// Finds the ellipse through both ends, as in appendix B.2.4 of the SVG 2 specification.
    private static func arc(
        from: CGPoint, to: CGPoint, radii: CGPoint, turn: Double, large: Bool, sweep: Bool, into path: CGMutablePath
    ) {
        var rx = abs(radii.x), ry = abs(radii.y)
        if from == to { return }
        guard rx > 1e-9, ry > 1e-9 else { return path.addLine(to: to) }
        let dx = (from.x - to.x) / 2, dy = (from.y - to.y) / 2
        let x = cos(turn) * dx + sin(turn) * dy, y = cos(turn) * dy - sin(turn) * dx
        let reach = x * x / (rx * rx) + y * y / (ry * ry)
        if reach > 1 { rx *= sqrt(reach); ry *= sqrt(reach) }
        let base = rx * rx * y * y + ry * ry * x * x
        let factor = (large == sweep ? -1 : 1) * sqrt(max(0, (rx * rx * ry * ry - base) / base))
        let cx = factor * rx * y / ry, cy = -factor * ry * x / rx
        let begin = atan2((y - cy) / ry, (x - cx) / rx)
        var delta = atan2((-y - cy) / ry, (-x - cx) / rx) - begin
        if sweep, delta < 0 { delta += 2 * .pi } else if !sweep, delta > 0 { delta -= 2 * .pi }
        guard begin.isFinite, delta.isFinite else { return path.addLine(to: to) }
        let place = CGAffineTransform(
            translationX: cos(turn) * cx - sin(turn) * cy + (from.x + to.x) / 2,
            y: sin(turn) * cx + cos(turn) * cy + (from.y + to.y) / 2).rotated(by: turn).scaledBy(x: rx, y: ry)
        path.addRelativeArc(center: .zero, radius: 1, startAngle: begin, delta: delta, transform: place)
    }

    // MARK: Clips

    /// Returns false when nothing is left to draw. A clip cannot have a clip of its own, so there are no loops.
    private mutating func applyClip(_ id: String, to path: CGPath?) throws -> Bool {
        guard let named = ids[id], case let clip = named.element, clip.name == "clipPath", clip.children.count <= Limit.clipShapes else { throw Refused() }
        let own = try properties(of: clip)
        guard own["clip-path"].map({ $0.lowercased() == "none" }) ?? true else { throw Refused() }
        let inherited = try style(own, inherited(from: named.ancestors))
        var base = try Self.transform(clip.attributes["transform"] ?? "")
        if try Self.isBoxed(clip.attributes["clipPathUnits"], otherwise: false) {
            guard let box = path?.boundingBoxOfPath, !box.isNull, box.width > 0, box.height > 0 else { throw Refused() }
            base = base.concatenating(CGAffineTransform(a: box.width, b: 0, c: 0, d: box.height, tx: box.minX, ty: box.minY))
        }
        var shapes: [(path: CGPath, rule: CGPathFillRule)] = []
        for child in clip.children {
            let properties = try properties(of: child)
            guard properties["clip-path"].map({ $0.lowercased() == "none" }) ?? true else { throw Refused() }
            let style = try style(properties, inherited)
            guard properties["display"]?.lowercased() != "none", style.visible else { continue }
            var place = try Self.transform(child.attributes["transform"] ?? "").concatenating(base)
            guard let shape = try shape(child).copy(using: &place) else { throw Refused() }
            if !shape.isEmpty { shapes.append((shape, style.clipRule)) }
        }
        guard let first = shapes.first else { return false }
        if shapes.count == 1 {
            context.addPath(first.path)
            context.clip(using: first.rule)
        } else {
            let all = shapes.dropFirst().reduce(first.path.normalized(using: first.rule)) {
                $0.union($1.path.normalized(using: $1.rule))
            }
            guard !all.isEmpty else { return false }
            context.addPath(all)
            context.clip()
        }
        return true
    }

    private static func isBoxed(_ units: String?, otherwise: Bool) throws -> Bool {
        try units.map { try choose($0, ["userspaceonuse": false, "objectboundingbox": true]) } ?? otherwise
    }

    // MARK: Paint

    private func paint(_ path: CGPath, _ paint: Paint, _ opacity: Double, stroke: Bool, _ style: Style) throws {
        context.saveGState()
        defer { context.restoreGState() }
        if stroke {
            context.setLineWidth(style.width)
            context.setLineCap(style.cap)
            context.setLineJoin(style.join)
            context.setMiterLimit(style.miter)
        }
        func flat(_ color: SVGColor) {
            guard let color = color.cgColor(space, opacity: opacity) else { return }
            context.addPath(path)
            if stroke {
                context.setStrokeColor(color)
                context.strokePath()
            } else {
                context.setFillColor(color)
                context.fillPath(using: style.fillRule)
            }
        }
        switch paint {
        case .none: return
        case .color(let color): flat(color)
        case .current: flat(style.color)
        case .gradient(let id):
            let gradient = try gradient(id)
            guard let last = gradient.stops.last else { return }
            let boxed = try Self.isBoxed(gradient.values["gradientUnits"], otherwise: true)
            func value(_ name: String, _ whole: Double, _ standard: Double) throws -> Double {
                try gradient.values[name].map { try length($0, boxed ? 1 : whole) } ?? standard * (boxed ? 1 : whole)
            }
            let from: CGPoint, to: CGPoint, radius: Double
            if gradient.radial {
                to = CGPoint(x: try value("cx", view.width, 0.5), y: try value("cy", view.height, 0.5))
                from = CGPoint(
                    x: try gradient.values["fx"] == nil ? to.x : value("fx", view.width, 0.5),
                    y: try gradient.values["fy"] == nil ? to.y : value("fy", view.height, 0.5))
                radius = try value("r", view.diagonal, 0.5)
                guard radius >= 0, hypot(from.x - to.x, from.y - to.y) <= radius else { throw Refused() }
            } else {
                from = CGPoint(x: try value("x1", view.width, 0), y: try value("y1", view.height, 0))
                to = CGPoint(x: try value("x2", view.width, 1), y: try value("y2", view.height, 0))
                radius = 0
            }
            if gradient.stops.count == 1 || (gradient.radial ? radius == 0 : from == to) { return flat(last.color) }

            var place = try Self.transform(gradient.values["gradientTransform"] ?? "")
            if boxed {
                let box = path.boundingBoxOfPath
                guard !box.isNull, box.width > 0, box.height > 0 else { return }
                place = place.concatenating(CGAffineTransform(a: box.width, b: 0, c: 0, d: box.height, tx: box.minX, ty: box.minY))
            }
            guard Self.isInvertible(place) else { return flat(last.color) }
            let colors = gradient.stops.compactMap { $0.color.cgColor(space, opacity: opacity) }
            guard colors.count == gradient.stops.count, let shade = CGGradient(
                colorsSpace: space, colors: colors as CFArray, locations: gradient.stops.map { CGFloat($0.offset) }) else { throw Refused() }
            context.addPath(path)
            if stroke {
                context.replacePathWithStrokedPath()
                context.clip()
            } else {
                context.clip(using: style.fillRule)
            }
            context.concatenate(place)
            let beyond: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            if gradient.radial {
                context.drawRadialGradient(shade, startCenter: from, startRadius: 0, endCenter: to, endRadius: radius, options: beyond)
            } else {
                context.drawLinearGradient(shade, start: from, end: to, options: beyond)
            }
        }
    }

    /// Illustrator shares stops between gradients by linking one to another.
    private func gradient(_ id: String) throws -> Gradient {
        var result = Gradient()
        var next: String? = id
        var steps = 0
        while let id = next {
            steps += 1
            guard steps <= Limit.links, let named = ids[id], case let element = named.element, ["linearGradient", "radialGradient"].contains(element.name),
                  element.children.count <= Limit.stops,
                  element.attributes["spreadMethod"].map({ $0 == "pad" }) ?? true,
                  element.attributes["fr"].map({ Double($0) == 0 }) ?? true else { throw Refused() }
            let radial = element.name == "radialGradient"
            if steps == 1 { result.radial = radial }
            var names = ["gradientUnits", "gradientTransform"]
            if radial == result.radial { names += radial ? ["cx", "cy", "r", "fx", "fy"] : ["x1", "y1", "x2", "y2"] }
            for name in names where result.values[name] == nil { result.values[name] = element.attributes[name] }
            if result.stops.isEmpty {
                let inherited = try style(properties(of: element), inherited(from: named.ancestors))
                for stop in element.children {
                    let properties = try properties(of: stop)
                    let text = properties["stop-color"] ?? "black"
                    var color = try text.lowercased() == "currentcolor"
                        ? style(properties, inherited).color : SVGColor(text)
                    color.alpha *= try Self.fraction(properties["stop-opacity"] ?? "1")
                    let offset = try Self.fraction(stop.attributes["offset"] ?? "0")
                    result.stops.append((max(offset, result.stops.last?.offset ?? 0), color))
                }
            }
            // SVG 2 prefers the plain name when a file has both for older programs.
            let link = element.attributes["href"] ?? element.attributes.first { $0.key.hasSuffix(":href") }?.value
            next = link.map { String($0.dropFirst()) }
        }
        return result
    }
}

private extension CGRect {
    /// What percentages of a radius or a line width refer to.
    var diagonal: Double { sqrt((width * width + height * height) / 2) }
}
