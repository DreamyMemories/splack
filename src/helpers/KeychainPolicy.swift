import Foundation
import LocalAuthentication
import Security

/// One helper process handles one command. Only an explicit account action in
/// Settings is allowed to ask the user to authorise a Keychain operation.
enum KeychainPolicy {
    struct ApprovalRequired: Error {}

    static func interactive(_ arguments: [String]) -> Bool {
        arguments == ["unlock"] || arguments == ["logout"] || arguments.first == "login"
    }

    static func checkApproval(_ status: OSStatus) throws {
        switch status {
        case errSecInteractionNotAllowed, errSecInteractionRequired, errSecUserCanceled, errSecAuthFailed:
            throw ApprovalRequired()
        default:
            break
        }
    }

    static func readOptions(_ arguments: [String]) -> [CFString: Any] {
        guard !interactive(arguments) else { return [:] }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecUseAuthenticationContext: context]
    }

    /// Existing Splack sessions use the Mac login keychain. Its file-based ACL
    /// prompts are separate from LocalAuthentication. Scope this legacy switch
    /// to the short-lived helper and restore its previous value on exit.
    static func begin(_ arguments: [String]) throws -> Bool {
        guard !interactive(arguments) else { return false }
        var previous = DarwinBoolean(true)
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess else { throw ApprovalRequired() }
        if !previous.boolValue { return false }
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw ApprovalRequired() }
        return true
    }

    static func end(_ restore: Bool) {
        if restore { _ = SecKeychainSetUserInteractionAllowed(true) }
    }
}
