import Foundation
import Security

/// Facts about a Splack.app on disk. Reading them never runs any of its code.
struct AppBundle {
    static let required = ["Splack", "updater", "slack", "google", "links"]
    private static let invalid = UpdateFailure("The app inside the update isn’t a valid Splack build, so Splack didn’t use it.")

    let url: URL
    let version: String
    let build: Int
    let minimumSystem: String

    init(_ url: URL) throws {
        // Bundle caches what it reads, and the installer replaces the app at this very path.
        guard let (handle, size) = try? Store.openFile(url.appending(path: "Contents/Info.plist")), size <= 65_536,
              let data = try? handle.readToEnd(),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == Manifest.bundle, info["CFBundleExecutable"] as? String == "Splack",
              info["CFBundlePackageType"] as? String == "APPL",
              let version = info["CFBundleShortVersionString"] as? String, Version(version) != nil,
              let build = (info["CFBundleVersion"] as? String).flatMap({ Int($0) }), build > 0,
              let minimum = info["LSMinimumSystemVersion"] as? String, Version(minimum, count: 2...3) != nil else {
            throw Self.invalid
        }
        self.url = url
        self.version = version
        self.build = build
        minimumSystem = minimum
    }

    /// Use the notes from the packaged app, even when the checkout has moved on.
    func changes() throws -> [ReleaseChange]? {
        struct Notes: Decodable {
            let version: String
            let build: Int
            let changes: [ReleaseChange]
        }
        let path = url.appending(path: "Contents/Resources/WhatsNew.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        guard let (file, size) = try? Store.openFile(path), size <= 8192,
              let data = try file.readToEnd(), let notes = try? JSONDecoder().decode(Notes.self, from: data),
              notes.version == version, notes.build == build else {
            throw UpdateFailure("The release notes don’t match this build.")
        }
        return notes.changes
    }

    /// The signed manifest, the property list and the code signature all have to agree.
    static func verify(_ url: URL, _ manifest: Manifest) throws {
        let app = try AppBundle(url)
        guard app.version == manifest.version, app.build == manifest.build, app.minimumSystem == manifest.minimumSystem else {
            throw invalid
        }
        try app.checkSignatures(team: manifest.team)
        if let changes = manifest.changes, try app.changes() != changes { throw invalid }
    }

    func checkSignatures(team: String) throws {
        try Self.checkSignature(url, Manifest.bundle, team: team, deep: true)
        let folder = url.appending(path: "Contents/MacOS")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard Self.required.allSatisfy(names.contains) else { throw Self.invalid }
        for name in names {
            let file = folder.appending(path: name)
            guard access(file.path, X_OK) == 0, try Self.isArm64(file) else { throw Self.invalid }
            if name != "Splack" { try Self.checkSignature(file, "\(Manifest.bundle).\(name)", team: team, deep: false) }
        }
    }

    /// A thin 64-bit Mach-O for Apple silicon.
    private static func isArm64(_ url: URL) throws -> Bool {
        try Store.openFile(url).handle.read(upToCount: 8) == Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 0x01])
    }

    private static func checkSignature(_ url: URL, _ identifier: String, team: String, deep: Bool) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { throw invalid }
        var requirement: SecRequirement?
        if !team.isEmpty {
            let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
            guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { throw invalid }
        }
        var options = kSecCSCheckAllArchitectures | kSecCSStrictValidate | SecCSFlags.noNetworkAccess.rawValue
        if deep { options |= kSecCSCheckNestedCode | kSecCSRestrictSymlinks | kSecCSRestrictToAppLike }
        guard SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: options), requirement) == errSecSuccess else { throw invalid }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [CFString: Any], info[kSecCodeInfoIdentifier] as? String == identifier,
              let flags = info[kSecCodeInfoFlags] as? UInt32 else { throw invalid }
        // The same hardened runtime as this build, and never a signature of a kind the manifest did not name.
        let signature = SecCodeSignatureFlags(rawValue: flags)
        guard signature.contains(.runtime), signature.contains(.adhoc) == team.isEmpty,
              (info[kSecCodeInfoTeamIdentifier] as? String ?? "") == team else { throw invalid }
    }
}
