/// A leading option makes older helpers reject the entire command. The key
/// comes from `list` and refers to an account across token refreshes.
struct AccountCommand {
    struct Changed: Error {
        static let message = "Couldn’t confirm the signed-in account. Reopen Splack before trying again."
    }

    let arguments: [String]
    let account: String?

    init(_ input: [String]) throws {
        let prefix = "--account="
        guard let option = input.first, option.hasPrefix(prefix) else {
            arguments = input
            account = nil
            return
        }
        let key = option.dropFirst(prefix.count)
        guard key.utf8.count == 32, key.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              input.count >= 2, !["login", "logout", "unlock", "setup"].contains(input[1]),
              input[1] != "list" || input.dropFirst().elementsEqual(["list", "--refresh"]) else {
            throw Changed()
        }
        account = key.lowercased()
        arguments = Array(input.dropFirst())
    }

    /// Check the identity of the exact session used to perform the request.
    func check(_ actual: @autoclosure () -> String?) throws {
        if let account, account != actual() { throw Changed() }
    }
}
