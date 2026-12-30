import CryptoKit
import Foundation

/// A sentence for Settings → Updates. It never includes a local path or a server's reply.
struct UpdateFailure: Error, Equatable {
    var text: String
    init(_ text: String) { self.text = text }
}

/// Digits and dots only: no prefixes, suffixes, signs or leading zeros.
struct Version: Comparable, Sendable {
    private let parts: [Int]

    init?(_ text: String, count: ClosedRange<Int> = 3...3) {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        guard count.contains(fields.count) else { return nil }
        var parts: [Int] = []
        for field in fields {
            guard (1...4).contains(field.utf8.count), field.utf8.allSatisfy({ (48...57).contains($0) }),
                  field == "0" || !field.hasPrefix("0"), let number = Int(field) else { return nil }
            parts.append(number)
        }
        self.parts = parts + Array(repeating: 0, count: 3 - parts.count)
    }

    static func < (a: Version, b: Version) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }

    static var system: Version {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return Version("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")!
    }
}

/// Plain text for Settings → Updates. It travels inside the signed manifest.
struct ReleaseChange: Codable, Equatable, Sendable {
    let title: String
    let detail: String

    var valid: Bool {
        func line(_ text: String, limit: Int) -> Bool {
            !text.isEmpty && text.utf8.count <= limit && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
                && text.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
        }
        return line(title, limit: 60) && line(detail, limit: 240)
    }
}

/// What a maintainer signs. The download address is derived from the version, never read from here.
struct Manifest: Codable, Equatable, Sendable {
    static let bundle = "local.splack.desktop"
    static let maxArchive = 100 * 1024 * 1024

    var schema = 1
    var bundle = Manifest.bundle
    var version: String
    var build: Int
    var minimumSystem: String
    var architecture = "arm64"
    /// The Developer ID team, or empty for an ad-hoc signature.
    var team = ""
    var size: Int
    var sha256: String
    /// Optional for releases made before the Version page.
    var changes: [ReleaseChange]?

    var archiveName: String { "Splack-\(version)-macos-arm64.zip" }

    func validate() throws {
        guard schema == 1 else { throw UpdateFailure("This update needs a newer version of Splack. Download it from GitHub.") }
        guard bundle == Self.bundle, architecture == "arm64", Version(version) != nil, (1...999_999).contains(build),
               Version(minimumSystem, count: 2...3) != nil, (1...Self.maxArchive).contains(size),
               sha256.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
               changes.map({ (1...12).contains($0.count) && $0.allSatisfy(\.valid) }) ?? true,
               team.isEmpty || team.wholeMatch(of: #/[A-Z0-9]{10}/#) != nil else {
            throw UpdateFailure("The update’s details aren’t valid, so Splack didn’t use it.")
        }
    }

    /// Equal versions are ordered by build. An older or identical release is never offered.
    func isNewer(than version: String, build: Int) -> Bool {
        guard let new = Version(self.version), let old = Version(version) else { return false }
        return new > old || (new == old && self.build > build)
    }

    var runsHere: Bool { Version(minimumSystem, count: 2...3).map { $0 <= .system } ?? false }
}

/// The published file. The signature covers the exact manifest bytes, so nothing is parsed
/// before it is trusted except this envelope.
struct SignedManifest: Codable {
    static let fileName = "splack-update.json"
    static let maxBytes = 16 * 1024
    /// Keeps a signature made for this purpose from being valid for any other.
    private static let context = Data("splack-update-manifest-1\n".utf8)

    private var manifest: Data
    private var signature: Data

    static func seal(_ manifest: Manifest, with key: Curve25519.Signing.PrivateKey) throws -> Data {
        try manifest.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let body = try encoder.encode(manifest)
        return try encoder.encode(SignedManifest(manifest: body, signature: key.signature(for: context + body))) + Data("\n".utf8)
    }

    static func open(_ data: Data, keys: [String]) throws -> Manifest {
        let trusted = try publicKeys(keys)
        let invalid = UpdateFailure("The update’s signature isn’t valid, so Splack didn’t use it.")
        guard data.count <= maxBytes, let sealed = try? JSONDecoder().decode(SignedManifest.self, from: data),
              trusted.contains(where: { $0.isValidSignature(sealed.signature, for: context + sealed.manifest) }) else {
            throw invalid
        }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: sealed.manifest) else { throw invalid }
        try manifest.validate()
        return manifest
    }

    /// One unusable key turns updates off instead of quietly trusting the others.
    static func publicKeys(_ keys: [String]) throws -> [Curve25519.Signing.PublicKey] {
        let parsed = keys.compactMap { text in
            Data(base64Encoded: text).flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
        }
        guard !keys.isEmpty, parsed.count == keys.count else { throw UpdateFailure("Updates aren’t set up in this build.") }
        return parsed
    }
}
