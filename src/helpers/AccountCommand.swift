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
    /// Only for `login`: the account to sign in to again. Nothing is signed in as it yet.
    let reconnect: String?

    init(_ input: [String]) throws {
        let again = "--reconnect="
        if let option = input.first, option.hasPrefix(again) {
            // An invitation is for a new account, so it never replaces a sign-in.
            guard let key = Self.key(option.dropFirst(again.count)), input.count >= 2, input[1] == "login",
                  !input.dropFirst(2).contains(where: { option in
                      ["--new", "--team", "--reconnect", "--account"].contains { option.hasPrefix($0) }
                  }) else { throw Changed() }
            arguments = Array(input.dropFirst())
            account = nil
            reconnect = key
            return
        }
        reconnect = nil
        let prefix = "--account="
        guard let option = input.first, option.hasPrefix(prefix) else {
            arguments = input
            account = nil
            return
        }
        guard let key = Self.key(option.dropFirst(prefix.count)),
              input.count >= 2, !["login", "logout", "forget", "unlock", "setup"].contains(input[1]),
              input[1] != "list" || !input.contains(ListMode.resume.rawValue) else {
            throw Changed()
        }
        account = key
        arguments = Array(input.dropFirst())
    }

    private static func key(_ text: Substring) -> String? {
        guard text.utf8.count == 32, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return text.lowercased()
    }

    /// Check the identity of the exact session used to perform the request.
    func check(_ actual: @autoclosure () -> String?) throws {
        if let account, account != actual() { throw Changed() }
    }
}
