// Signs a finished release on a maintainer's Mac. Run it through scripts/sign-release.sh.
// It is not part of the app, and CI never runs it. See docs/UPDATES.md.
import Foundation
import Security

/// One generic password in the login keychain. It does not sync and lists no trusted apps,
/// so macOS asks before every use, including by this tool.
struct LoginKeychain: KeyStore {
    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "splack.release-signing", kSecAttrAccount: "ed25519",
         kSecUseDataProtectionKeychain: false]
    }

    func load() throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let text = result as? Data else { throw Self.failure("read", status) }
        return Data(base64Encoded: text) ?? Data()
    }

    func add(_ key: Data) throws {
        var access: SecAccess?
        let made = SecAccessCreate("Splack release signing key" as CFString, [] as CFArray, &access)
        guard made == errSecSuccess, let access else { throw Self.failure("protect", made) }
        // Text, so that it can be copied from Keychain Access into an offline backup.
        let status = SecItemAdd(item.merging([
            kSecValueData: key.base64EncodedData(), kSecAttrAccess: access, kSecAttrLabel: "Splack release signing key",
            kSecAttrComment: "Signs Splack updates. Keep an offline backup.",
        ]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw Self.failure("save", status) }
    }

    private static func failure(_ verb: String, _ status: OSStatus) -> UpdateFailure {
        UpdateFailure("Couldn’t \(verb) the release key: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")")
    }
}

let usage = """
    usage: sh scripts/sign-release.sh create-key        make the release key and print its public half
           sh scripts/sign-release.sh public-key        print the public half again
           sh scripts/sign-release.sh sign ZIP [TEAM]   write splack-update.json beside ZIP
           sh scripts/sign-release.sh verify JSON ZIP   check a published pair with the pinned key
    """
let arguments = Array(CommandLine.arguments.dropFirst())
let signer = Signer(store: LoginKeychain())
do {
    switch (arguments.first, arguments.count) {
    case ("create-key", 1): print(try signer.createKey())
    case ("public-key", 1): print(try signer.publicKey())
    case ("sign", 2...3):
        let (manifest, file) = try signer.sign(URL(filePath: arguments[1]), team: arguments.count == 3 ? arguments[2] : "", pinned: ReleaseKey.pinned)
        print("Signed Splack \(manifest.version) (\(manifest.build)) for macOS \(manifest.minimumSystem) or later")
        print("SHA-256 \(manifest.sha256)")
        print(file.path)
    case ("verify", 3):
        let manifest = try Signer.verify(URL(filePath: arguments[1]), URL(filePath: arguments[2]), keys: ReleaseKey.pinned)
        print("Valid: Splack \(manifest.version) (\(manifest.build)), SHA-256 \(manifest.sha256)")
    default:
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data(("error: " + ((error as? UpdateFailure)?.text ?? error.localizedDescription) + "\n").utf8))
    exit(1)
}
