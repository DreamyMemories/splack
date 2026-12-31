import CryptoKit
import Foundation

/// The browser can stay open for minutes. A second window may have saved a sign-in and
/// the only key to its drafts in the meantime. Check again under the lock before saving.
/// Never revoke a refused grant: another slot can be using it.
enum SignInSlot: Sendable {
    case empty
    case replace(SHA256.Digest)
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

    /// Call before opening the browser, so an occupied slot is refused without a wasted grant.
    /// A plain command-line login may replace the session it started with. With `newSlot`, Splack
    /// found no session before it showed the sign-in form, so any session here now is someone else's.
    init(reconnect account: String?, newSlot: Bool) throws {
        guard account == nil || !newSlot else { throw AccountCommand.Changed() }
        // A denied Keychain approval is not an empty slot.
        let data = try Keychain.read()
        if let account {
            self = .reconnect(account: account, unconfirmed: Saved(data).unconfirmed)
        } else if let data, !newSlot {
            self = .replace(SHA256.hash(data: data))
        } else {
            self = .empty
        }
        try checkSlot(data)
    }

    /// `granted` is whom the provider says the new sign-in belongs to.
    func check(granted: String?) throws {
        guard case .reconnect(let account, _) = self else { return }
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
        case .replace(let original):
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
}
