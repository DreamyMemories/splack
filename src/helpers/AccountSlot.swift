/// Splack can keep several sign-ins per provider. Each one has a numbered slot with its own Keychain
/// item, session lock, caches, and encrypted drafts and history.
///
/// The first slot adds nothing to any name, so everything that earlier versions saved stays where it
/// is, and commands without `--slot` mean what they always did.
enum AccountSlot {
    struct Invalid: Error {
        static let message = "Splack can’t open that account. Update Splack, then try again."
    }

    static let limit = 8

    /// Set once for a whole command. Child tasks inherit it, so no request can wander to another slot.
    @TaskLocal static var number = 1

    /// "splack.slack-cli" stays itself in the first slot, and is "splack.slack-cli-2" in the second.
    static func name(_ base: String) -> String { number == 1 ? base : "\(base)-\(number)" }

    /// Takes a leading `--slot=PROVIDER:NUMBER` off a command line. It names the provider so that a
    /// request can never be sent to the wrong helper. Anything but the exact spelling is refused.
    static func split(_ input: [String], provider: String) throws -> (number: Int, arguments: [String]) {
        let prefix = "--slot="
        guard let option = input.first, option.hasPrefix(prefix) else { return (1, input) }
        guard let number = (2...limit).first(where: { option == "\(prefix)\(provider):\($0)" }), input.count >= 2 else {
            throw Invalid()
        }
        return (number, Array(input.dropFirst()))
    }

    /// What this process was asked to do, without the slot and account. Empty, and so never interactive, if invalid.
    static func processArguments(_ input: [String] = Array(CommandLine.arguments.dropFirst()), provider: String) -> [String] {
        (try? AccountCommand(split(input, provider: provider).arguments).arguments) ?? []
    }
}
