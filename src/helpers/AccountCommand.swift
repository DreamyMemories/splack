/// How much `list` may look up before it answers. The rooms themselves always come from the provider.
enum ListMode: String {
    case full = ""
    case refresh = "--refresh"  // for an app that already shows the list and asks often
    case resume = "--resume"  // for opening a saved place: what is remembered will do for now
}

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
              input.count >= 2, !["login", "logout", "forget", "unlock", "setup"].contains(input[1]),
              input[1] != "list" || !input.contains(ListMode.resume.rawValue) else {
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
