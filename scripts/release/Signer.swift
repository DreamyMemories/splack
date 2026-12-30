import CryptoKit
import Foundation

/// Where the private key lives. Tests use memory; only main.swift uses the login keychain.
protocol KeyStore {
    /// Nil if there is no key.
    func load() throws -> Data?
    /// Must fail rather than replace an existing key.
    func add(_ key: Data) throws
}

/// Makes the signed file that is published next to a release. It never uses the network.
struct Signer {
    let store: any KeyStore

    static func text(_ key: Curve25519.Signing.PrivateKey) -> String { key.publicKey.rawRepresentation.base64EncodedString() }

    /// Returns the public key.
    func createKey() throws -> String {
        guard try store.load() == nil else {
            throw UpdateFailure("A release key already exists. Replacing it would strand everyone who has the current one.")
        }
        let key = Curve25519.Signing.PrivateKey()
        try store.add(key.rawRepresentation)
        guard try load().rawRepresentation == key.rawRepresentation else { throw UpdateFailure("The saved key could not be read back.") }
        return Self.text(key)
    }

    func publicKey() throws -> String { Self.text(try load()) }

    /// Checks the archive exactly as Splack will, then writes splack-update.json beside it.
    func sign(_ archive: URL, team: String = "", pinned: [String]) throws -> (manifest: Manifest, file: URL) {
        let manifest = try Self.describe(archive, team: team) { app in
            // Without this, the people who install this release could not verify the next one.
            let key = Data(try publicKey().utf8)
            let updater = try Data(contentsOf: app.appending(path: "Contents/MacOS/updater"))
            guard pinned.contains(where: { Data($0.utf8) == key }), updater.range(of: key) != nil else {
                throw UpdateFailure("This build does not pin your release key. Add it to ReleaseKey.swift, rebuild and package again.")
            }
        }
        let signed = try SignedManifest.seal(manifest, with: load())
        guard try SignedManifest.open(signed, keys: [publicKey()]) == manifest else { throw UpdateFailure("The new signature is not valid.") }
        let file = archive.deletingLastPathComponent().appending(path: SignedManifest.fileName)
        try signed.write(to: file, options: .atomic)
        return (manifest, file)
    }

    /// Needs no private key, so anyone can check a published pair.
    static func verify(_ file: URL, _ archive: URL, keys: [String]) throws -> Manifest {
        let manifest = try SignedManifest.open(Data(contentsOf: file), keys: keys)
        guard try describe(archive, team: manifest.team, { _ in }) == manifest else {
            throw UpdateFailure("The signed details do not match this archive.")
        }
        return manifest
    }

    private func load() throws -> Curve25519.Signing.PrivateKey {
        guard let data = try store.load() else { throw UpdateFailure("There is no release key on this Mac. Run create-key first.") }
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else { throw UpdateFailure("The saved release key is damaged.") }
        return key
    }

    private static func describe(_ archive: URL, team: String, _ inspect: (URL) throws -> Void) throws -> Manifest {
        let folder = FileManager.default.temporaryDirectory.appending(path: "splack-sign-\(UUID().uuidString)")
        guard mkdir(folder.path, 0o700) == 0 else { throw UpdateFailure("Couldn’t create a temporary folder.") }
        defer { try? FileManager.default.removeItem(at: folder) }
        // Read one private copy, so the bytes that are checked are the bytes that are signed.
        let copy = folder.appending(path: "archive.zip")
        try FileManager.default.copyItem(at: archive, to: copy)
        let unpacked = folder.appending(path: "app")
        guard mkdir(unpacked.path, 0o700) == 0 else { throw UpdateFailure("Couldn’t create a temporary folder.") }
        let (size, sha256) = try Archive.digest(copy)
        let app = try AppBundle(Archive.unpack(copy, into: unpacked))
        let manifest = Manifest(version: app.version, build: app.build, minimumSystem: app.minimumSystem, team: team, size: size, sha256: sha256)
        try manifest.validate()
        guard archive.lastPathComponent == manifest.archiveName else {
            throw UpdateFailure("Expected the archive to be named \(manifest.archiveName). Splack downloads it by that name.")
        }
        try app.checkSignatures(team: team)
        try inspect(app.url)
        return manifest
    }
}
