import Foundation

/// Both services accept Markdown on new posts. Keep their existing chat
/// syntax for chosen mentions and text that already uses provider markup.
enum ChatFormatting {
    private static let heading = #/(?m)^[ \t]*(?:\#{1,6}|[0-9]{1,9}\.|[-+*>])[ \t]+/#
    private static let chatMarkers = #/(?i)https?:\/\/\S+|\*\*([^*\r\n]+)\*\*|~~([^~\r\n]+)~~/#
    private static let displayMarkers = #/(^|[\s(\[{])\*([^\s*](?:[^*\r\n]*[^\s*])?)\*(?=$|[\s.,;:!?)\]}])/#

    static func usesMarkdown(_ text: String) -> Bool {
        if text.contains("**") || text.contains("~~") || text.contains("](") || text.contains("```") { return true }
        return text.firstMatch(of: heading) != nil
    }

    /// Apply substitutions outside code. Walk ASCII delimiters in
    /// UTF-8 so an adjacent combining mark cannot hide one. Unfinished fenced
    /// examples stay literal to the end, inline ones to the next line.
    static func mapProse(_ text: String, _ transform: (String) -> String) -> String {
        guard text.utf8.contains(96) || text.contains("~~~") else { return transform(text) }
        if let result = text.utf8.withContiguousStorageIfAvailable({ bytes in
            mapProse(bytes, transform)
        }) {
            return result
        }
        return Array(text.utf8).withUnsafeBufferPointer { bytes in
            mapProse(bytes, transform)
        }
    }

    private static func mapProse(_ bytes: UnsafeBufferPointer<UInt8>, _ transform: (String) -> String) -> String {
        var result = ""
        result.reserveCapacity(bytes.count)
        var start = 0
        var offset = 0
        var line = 0
        var marker: UInt8 = 0
        var count = 0
        var block = false
        func append(_ end: Int, literal: Bool) {
            if start < end {
                let part = String(decoding: bytes[start..<end], as: UTF8.self)
                result += literal ? part : transform(part)
            }
            start = end
        }
        while offset < bytes.count {
            let byte = bytes[offset]
            if byte == 10 || byte == 13 {
                if count > 0 && !block { append(offset, literal: true); count = 0 }
                offset += 1
                line = offset
                continue
            }
            if count == 0 && byte == 92 && offset + 1 < bytes.count && (bytes[offset + 1] == 96 || bytes[offset + 1] == 92) {
                offset += 2
                continue
            }
            guard byte == 96 || byte == 126 else { offset += 1; continue }
            let at = offset
            while offset < bytes.count && bytes[offset] == byte { offset += 1 }
            let length = offset - at
            let fence = length >= 3 && bytes[line..<at].allSatisfy { $0 == 32 || $0 == 9 }
            if count == 0 {
                guard byte == 96 || fence else { continue }
                append(at, literal: false)
                count = length
                marker = byte
                block = fence
            } else if byte == marker && (block ? fence && length >= count : length == count) {
                if block {
                    var tail = offset
                    while tail < bytes.count && (bytes[tail] == 32 || bytes[tail] == 9) { tail += 1 }
                    if tail < bytes.count && bytes[tail] != 10 && bytes[tail] != 13 { continue }
                }
                append(offset, literal: true)
                count = 0
            }
        }
        append(bytes.count, literal: count > 0)
        return result
    }

    /// An aligned table inside a code fence is safe. Preserve raw tables
    /// left alone by the composer instead of invoking Slack's table parser.
    static func hasBarePipe(_ text: String) -> Bool {
        guard text.utf8.contains(124) else { return false }
        guard text.utf8.contains(96) || text.contains("~~~") else { return true }
        let check: (UnsafeBufferPointer<UInt8>) -> Bool = { bytes in
            func hasPipe(_ range: Range<Int>) -> Bool {
                range.contains { bytes[$0] == 124 }
            }
            var start = 0
            var offset = 0
            var line = 0
            var marker: UInt8 = 0
            var count = 0
            var block = false
            while offset < bytes.count {
                let byte = bytes[offset]
                if byte == 10 || byte == 13 {
                    if count > 0 && !block {
                        start = offset
                        count = 0
                    }
                    offset += 1
                    line = offset
                    continue
                }
                if count == 0 && byte == 92 && offset + 1 < bytes.count
                    && (bytes[offset + 1] == 96 || bytes[offset + 1] == 92) {
                    offset += 2
                    continue
                }
                guard byte == 96 || byte == 126 else { offset += 1; continue }
                let at = offset
                while offset < bytes.count && bytes[offset] == byte { offset += 1 }
                let length = offset - at
                let fence = length >= 3 && bytes[line..<at].allSatisfy { $0 == 32 || $0 == 9 }
                if count == 0 {
                    guard byte == 96 || fence else { continue }
                    if hasPipe(start..<at) { return true }
                    start = at
                    count = length
                    marker = byte
                    block = fence
                } else if byte == marker && (block ? fence && length >= count : length == count) {
                    if block {
                        var tail = offset
                        while tail < bytes.count && (bytes[tail] == 32 || bytes[tail] == 9) { tail += 1 }
                        if tail < bytes.count && bytes[tail] != 10 && bytes[tail] != 13 { continue }
                    }
                    start = offset
                    count = 0
                }
            }
            return count == 0 && hasPipe(start..<bytes.count)
        }
        if let found = text.utf8.withContiguousStorageIfAvailable(check) { return found }
        return Array(text.utf8).withUnsafeBufferPointer(check)
    }

    /// Common Markdown emphasis has double delimiters. Both providers'
    /// original chat dialects use one. Never rebuild or resolve a mention.
    static func chat(_ text: String) -> String {
        guard text.contains("**") || text.contains("~~") else { return text }
        return mapProse(text) { prose in
            prose.replacing(chatMarkers) { match in
                if let bold = match.1 { return "*\(bold)*" }
                if let strike = match.2 { return "~\(strike)~" }
                return String(match.0)
            }
        }
    }

    /// Slack mrkdwn uses single stars for bold. Leave
    /// lists, arithmetic, already-doubled stars and code alone.
    static func display(_ text: String) -> String {
        guard text.contains("*") else { return text }
        return mapProse(text) { prose in
            prose.replacing(displayMarkers) {
                "\($0.1)**\($0.2)**"
            }
        }
    }
}
