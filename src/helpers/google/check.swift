import Foundation

/// What `check` found, for the app to put into words. Only these fixed names leave the helper: nothing that
/// Google sent does, because even an error code could repeat part of a request.
enum ConnectionCheck: String {
    case ok
    case serviceDisabled = "service_disabled"
    case clientRefused = "client_refused"
    case clientUserMismatch = "client_user_mismatch"
    case adminPolicy = "admin_policy"
    /// The OAuth client only accepts accounts from its own organization.
    case orgInternal = "org_internal"
    /// Google refused access while renewing the sign-in, without saying who decided that. Unlike `denied`, Chat was not asked.
    case accessDenied = "access_denied"
    /// Chat answered NOT_FOUND to the list itself. The Chat API or app may not be set up for the project, or Chat may not be
    /// available to the account. Google's answer does not settle which.
    case chatNotFound = "chat_not_found"
    case signedOut = "signed_out"
    case missingScope = "missing_scope"
    case denied
    case rateLimited = "rate_limited"
    case unavailable
    case network
    /// An answer that was not Google's usual one, for example a network's own sign-in page.
    case badResponse = "bad_response"
    case failed

    /// Specific only where Google gave a reason. A plain refusal can have several causes.
    init(_ error: any Error) {
        guard let error = error as? GoogleError else { self = .failed; return }
        if error.isClientRefusal { self = .clientRefused; return }
        switch error {
        case .network: self = .network
        case .rateLimited: self = .rateLimited
        case .unavailable: self = .unavailable
        case .known(_, .signedOut): self = .signedOut
        case .known(_, .permissionMissing): self = .missingScope
        case .http(_, let status): self = status >= 500 ? .unavailable : status == 403 ? .denied : .failed
        case .badResponse: self = .badResponse
        case .api("token", "org_internal", _): self = .orgInternal
        case .api("token", "access_denied", _): self = .accessDenied
        case .api(let method, let code, let reason):
            switch reason ?? code {
            case "SERVICE_DISABLED": self = .serviceDisabled
            case "client_user_mismatch": self = .clientUserMismatch
            case "admin_policy_enforced": self = .adminPolicy
            case "deleted_client", "disabled_client": self = .clientRefused
            case "ACCESS_TOKEN_SCOPE_INSUFFICIENT": self = .missingScope
            default:
                self = switch code {
                case _ where error.isSignedOut: .signedOut
                case "RESOURCE_EXHAUSTED": .rateLimited
                case "INTERNAL", "UNAVAILABLE", "DEADLINE_EXCEEDED", "UNKNOWN": .unavailable
                case "PERMISSION_DENIED": .denied
                case "NOT_FOUND" where method == "spaces.list": .chatNotFound
                default: .failed
                }
            }
        case .known, .usage, .tooLarge: self = .failed
        }
    }
}

/// Asks for the type of one conversation, so that no name or ID is even sent back. An empty list is an answer too,
/// and Google then leaves `spaces` out. Nothing else was asked for, so an object with any other field is not a list.
private struct CheckPage: Decodable {
    struct Kind: Decodable { var spaceType: String? }
    static let fields = "spaces(spaceType)"

    init(from decoder: any Decoder) throws {
        _ = try readPage(Kind.self, named: "spaces", from: decoder, paged: false)
    }
}

/// Refreshes the saved session and lists at most one conversation. It never signs in or out, and leaves the
/// cache alone. Whatever goes wrong, the saved session stays as it was or is the refreshed one.
func checkConnection(_ request: AccountCommand) async throws -> Output {
    guard request.account != nil else { throw AccountCommand.Changed() }
    var output = Output(account: request.account)
    do {
        let session = try await renewedSession(request)
        output.account = session.account
        let _: CheckPage = try await Client(token: session.accessToken)
            .get("spaces.list", "spaces", [("pageSize", "1"), ("fields", CheckPage.fields)])
        output.check = ConnectionCheck.ok.rawValue
    } catch let error as AccountCommand.Changed {
        throw error
    } catch let error as KeychainPolicy.ApprovalRequired {
        throw error
    } catch {
        let found = ConnectionCheck(error)
        output.check = found.rawValue
        output.error = "connection check failed: \(found.rawValue)"
    }
    return output
}

/// Refreshes even a token that is still good, because the check is about the sign-in behind it. The account is
/// confirmed under the lock, before anything is sent, and the old session is only replaced by a complete new one.
private func renewedSession(_ request: AccountCommand) async throws -> Session {
    let lock = try lockSession()
    defer { close(lock) }
    guard let session = try Keychain.load() else {
        throw GoogleError.api(method: "token", code: "invalid_grant", reason: nil)
    }
    try request.check(session.account)
    let renewed: Session
    do {
        renewed = try await refresh(session, client: Client(token: nil))
    } catch GoogleError.usage {
        // The answer had no usable access token.
        throw GoogleError.badResponse(method: "token")
    }
    try Keychain.save(renewed)
    return renewed
}
