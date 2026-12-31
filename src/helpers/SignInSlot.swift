import CryptoKit
import Foundation
import Synchronization

/// Names the exact session that a failed `list` or `unlock` used, so that the sign-in that follows can only
/// replace that one. The app passes it back unread. A keyed hash with a new salt every time says nothing
/// about the session, and nothing is stored with it.
struct SeenSession: Sendable {
    private static let saltBytes = 16
    private let bytes: Data  // the salt, then the code

    var text: String { bytes.base64EncodedString() }

    init(_ session: Data) {
        let salt = SymmetricKey(size: .bits128)
        bytes = salt.withUnsafeBytes { Data($0) } + Data(HMAC<SHA256>.authenticationCode(for: session, using: salt))
    }

    init?(text: String) {
        guard let bytes = Data(base64Encoded: text), bytes.count == Self.saltBytes + SHA256.byteCount else { return nil }
        self.bytes = bytes
    }

    func matches(_ session: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(
            bytes.dropFirst(Self.saltBytes), authenticating: session, using: SymmetricKey(data: bytes.prefix(Self.saltBytes)))
    }
}

/// The browser can stay open for minutes. A second window may have saved a sign-in and
/// the only key to its drafts in the meantime. Check again under the lock before saving.
/// Never revoke a refused grant: another slot can be using it.
enum SignInSlot: Sendable {
    case empty
    /// With an owner, only for a sign-in to the account whose saved drafts the session can still open.
    case replace(SHA256.Digest, owner: String?)
    case reconnect(account: String, unconfirmed: String?)

    /// What the slot holds now, as far as it says.
    private struct Saved {
        var owners: [String] = []  // of the session and of the saved state key, also when the rest is damaged
        var unconfirmed: String?  // the sign-in, when its session does not say whose it is

        init(_ data: Data?) {
            guard let data else { return }
            let decoder = JSONDecoder()
            let owner = (try? decoder.decode(SessionOwner.self, from: data))?.account
            owners = [owner, (try? decoder.decode(StateOwner.self, from: data))?.state?.account].compactMap(\.self)
            if owner == nil { unconfirmed = (try? decoder.decode(Session.self, from: data))?.signInID }
        }
    }

    private struct StateOwner: Decodable {
        struct Key: Decodable { var account: String }
        var state: Key?
    }

    /// The whole key, as `SavedState.saveSignIn` recovers it. One that is damaged opens nothing and protects nothing.
    private struct StateKey: Decodable { var state: SavedState.Key? }

    private static func keyOwner(_ data: Data) -> String? {
        guard let key = (try? JSONDecoder().decode(StateKey.self, from: data))?.state, key.secret.count == 32 else { return nil }
        return key.account
    }

    /// The only account that may be saved here, if there is one. The provider must then confirm the new sign-in's.
    var owner: String? {
        switch self {
        case .empty: nil
        case .replace(_, let owner): owner
        case .reconnect(let account, _): account
        }
    }

    /// Call before opening the browser, so an occupied slot is refused without a wasted grant.
    /// A plain command-line login may replace the session it started with. With `newSlot`, Splack
    /// found no session before it showed the sign-in form, so any session here now is someone else's.
    /// With `seen`, it found one that did not work, and only that one may be replaced.
    init(reconnect account: String?, newSlot: Bool, seen: SeenSession? = nil) throws {
        guard [account != nil, newSlot, seen != nil].count(where: { $0 }) <= 1 else { throw AccountCommand.Changed() }
        // A denied Keychain approval is not an empty slot.
        let data = try Keychain.read()
        if let account {
            self = .reconnect(account: account, unconfirmed: Saved(data).unconfirmed)
        } else if let seen {
            guard let data, seen.matches(data) else { throw Self.changed }
            self = .replace(SHA256.hash(data: data), owner: Self.keyOwner(data))
        } else if let data, !newSlot {
            self = .replace(SHA256.hash(data: data), owner: nil)
        } else {
            self = .empty
        }
        try checkSlot(data)
    }

    /// `granted` is whom the provider says the new sign-in belongs to.
    func check(granted: String?) throws {
        guard let account = owner else { return }
        guard let granted else {
            throw SavedState.Failure(
                text: "Splack couldn’t confirm the account. Your saved sign-in is unchanged. Wait a moment, then try again.")
        }
        guard granted == account else {
            throw SavedState.Failure(
                text: "You chose a different account. Your saved sign-in is unchanged. Try again and choose the original account.")
        }
    }

    /// Call again with the session locked, on the same bytes that the key to the drafts is recovered from.
    func checkSlot(_ data: Data?) throws {
        switch self {
        case .empty:
            guard data == nil else {
                let add = SavedState.provider == "slack" ? "Add Slack workspace" : "Add Google account"
                throw SavedState.Failure(text: "Another sign-in is already saved here. Reopen Splack and choose \(add).")
            }
        case .replace(let original, _):
            guard let data, SHA256.hash(data: data) == original else {
                // Also after a token refresh, or signing out, in another window.
                throw SavedState.Failure(
                    text: "The saved sign-in changed while your browser was open. Nothing was replaced. Try again.")
            }
        case .reconnect(let account, let unconfirmed):
            // A token refresh or a damaged session may be recoverable for the same owner.
            let saved = Saved(data)
            guard saved.owners.allSatisfy({ $0 == account }),
                  saved.unconfirmed == nil || saved.unconfirmed == unconfirmed else { throw Self.occupied }
        }
    }

    private static let occupied = SavedState.Failure(
        text: "Another sign-in is already saved here. Reopen Splack, then try again.")
    private static let changed = SavedState.Failure(
        text: "The saved sign-in changed in another window. Nothing was replaced. Reopen Splack, then try again.")
}

// MARK: - What a failed command saw

extension SignInSlot {
    private final class Witness: Sendable {
        struct Record {
            var looked = false
            var session: Data?
        }
        let record = Mutex(Record())
    }

    @TaskLocal private static var witness: Witness?

    /// Runs a command. If it is an unbound `list` or `unlock` and fails, the output names the session it used.
    /// So does a `list` that worked but found no conversations, because the app then offers a new sign-in too.
    /// Reading the Keychain again after the failure could name another window's new sign-in instead.
    static func watching(_ arguments: [String], _ body: () async -> Output) async -> Output {
        guard ["list", "unlock"].contains(arguments.first) else { return await body() }
        let watch = Witness()
        var output = await $witness.withValue(watch) { await body() }
        if !output.error.isEmpty || (arguments.first == "list" && output.rooms.isEmpty) {
            output.signInSeen = watch.record.withLock { $0.session }.map { SeenSession($0).text }
        }
        return output
    }

    /// Call with every session that is loaded, before decoding it. Only the first counts: a different one
    /// later in the same command came from another window.
    static func loaded(_ session: Data?) {
        witness?.record.withLock { record in
            guard !record.looked else { return }
            record = .init(looked: true, session: session)
        }
    }

    /// Call with the exact bytes this command has just saved, for example after a token refresh.
    static func saved(_ session: Data) {
        witness?.record.withLock { $0 = .init(looked: true, session: session) }
    }

    /// Takes the app's `--seen=` off the end of a login. Anything unreadable is refused, never ignored.
    static func split(_ arguments: [String]) throws -> (arguments: [String], seen: SeenSession?) {
        let prefix = "--seen="
        guard arguments.first == "login", let option = arguments.last, option.hasPrefix(prefix) else { return (arguments, nil) }
        guard let seen = SeenSession(text: String(option.dropFirst(prefix.count))) else { throw changed }
        return (Array(arguments.dropLast()), seen)
    }
}
