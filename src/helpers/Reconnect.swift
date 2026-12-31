import Foundation

/// Signing in again to the account that a slot already holds. The browser lets someone choose any account,
/// so the new sign-in is checked before it replaces the session, and with it the only key to that account's
/// drafts and history. Nothing on this Mac changes when a check fails, and the new grant is not revoked:
/// a provider can share it with a sign-in in another slot.
struct Reconnect: Sendable {
    /// What the slot holds now, as far as it says.
    private struct Saved {
        var owners: [String] = []  // of the session and of the saved state key, also when the rest is damaged
        var unconfirmed: String?  // the sign-in, when its session does not say whose it is

        init() throws {
            // A denied Keychain approval is not an empty slot.
            guard let data = try Keychain.read() else { return }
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

    let account: String
    private let unconfirmed: String?

    /// Call before opening the browser. A slot that belongs to someone else is refused right away.
    init(_ account: String) throws {
        let saved = try Saved()
        guard saved.owners.allSatisfy({ $0 == account }) else { throw Self.occupied }
        self.account = account
        unconfirmed = saved.unconfirmed
    }

    /// `granted` is whom the provider says the new sign-in belongs to.
    func check(granted: String?) throws {
        guard let granted else {
            throw SavedState.Failure(
                text: "Splack couldn’t confirm the account. Your saved sign-in is unchanged. Wait a moment, then try again.")
        }
        guard granted == account else {
            throw SavedState.Failure(
                text: "You chose a different account. Your saved sign-in is unchanged. Try again and choose the original account.")
        }
    }

    /// Call with the session locked, right before saving. An empty or damaged slot can be recovered, but not
    /// one that someone else, or someone still unknown, signed in to while the browser was open.
    func checkSlot() throws {
        let saved = try Saved()
        guard saved.owners.allSatisfy({ $0 == account }),
              saved.unconfirmed == nil || saved.unconfirmed == unconfirmed else { throw Self.occupied }
    }

    private static let occupied = SavedState.Failure(
        text: "Another sign-in is already saved here. Reopen Splack, then try again.")
}
