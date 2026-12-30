// Link previews for GitHub pull requests and issues, and Linear issues.
//
// Usage: links card < URL | login github|linear | unlock github|linear | logout github|linear
//
// Prints one line of JSON. The link arrives on standard input, so other processes cannot see it in the
// argument list. Only IDs parsed from an exact github.com or linear.app address are used, and only
// api.github.com and api.linear.app are ever contacted. Redirects are refused.
import AppKit
import Foundation
import Security

private let sharedDecoder = JSONDecoder()
private let sharedEncoder = JSONEncoder()

enum Limit {
    static let linkBytes = 2048
    static let responseBytes = 8 * 1024 * 1024
    static let title = 300
    static let label = 120
    /// The longest a service may ask us to wait.
    static let wait = 3600
}

// MARK: - Links

enum Service: String, CaseIterable, Sendable {
    case github, linear

    var name: String { self == .github ? "GitHub" : "Linear" }

    /// Checked before a token is used, so a key pasted for the wrong service never leaves the Mac.
    func accepts(_ token: String) -> Bool {
        let prefixes = self == .github ? ["github_pat_", "ghp_"] : ["lin_api_"]
        guard let prefix = prefixes.first(where: token.hasPrefix) else { return false }
        let rest = token.dropFirst(prefix.count)
        return (16...400).contains(rest.utf8.count) && rest.utf8.allSatisfy { isLetter($0) || isDigit($0) || $0 == UInt8(ascii: "_") }
    }
}

func isLetter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
func isDigit(_ c: UInt8) -> Bool { (48...57).contains(c) }

/// What a supported link refers to. Nothing else from the address is kept.
enum Link: Equatable, Sendable {
    case github(owner: String, repo: String, number: Int, pull: Bool)
    case linear(workspace: String, issue: String)

    var service: Service {
        switch self {
        case .github: .github
        case .linear: .linear
        }
    }

    /// Nil for every other address, including look-alike hosts, ports, sign-in names and escaped paths.
    init?(_ text: String) {
        guard text.utf8.count <= Limit.linkBytes, text.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        let path = text.prefix { $0 != "?" && $0 != "#" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 6, parts[0] == "https:", parts[1].isEmpty else { return nil }
        switch parts[2] {
        case "github.com":
            guard parts.count >= 7, Self.isOwner(parts[3]), Self.isRepo(parts[4]), ["pull", "issues"].contains(parts[5]),
                  let number = Self.number(parts[6]) else { return nil }
            self = .github(owner: parts[3], repo: parts[4], number: number, pull: parts[5] == "pull")
        case "linear.app":
            guard Self.isWorkspace(parts[3]), parts[4] == "issue", let issue = Self.issue(parts[5]) else { return nil }
            self = .linear(workspace: parts[3].lowercased(), issue: issue)
        default: return nil
        }
    }

    private static func number(_ text: String) -> Int? {
        guard (1...9).contains(text.utf8.count), text.utf8.allSatisfy(isDigit), !text.hasPrefix("0") else { return nil }
        return Int(text)
    }

    private static func isOwner(_ text: String) -> Bool {
        (1...39).contains(text.utf8.count) && !text.hasPrefix("-")
            && text.utf8.allSatisfy { isLetter($0) || isDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
    }

    private static func isRepo(_ text: String) -> Bool {
        (1...100).contains(text.utf8.count) && text != "." && text != ".."
            && text.utf8.allSatisfy { isLetter($0) || isDigit($0) || "-_.".utf8.contains($0) }
    }

    private static func isWorkspace(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy { isLetter($0) || isDigit($0) || $0 == UInt8(ascii: "-") }
    }

    static func issue(_ text: String) -> String? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, (1...12).contains(parts[0].utf8.count), number(parts[1]) != nil,
              parts[0].utf8.first.map(isLetter) == true, parts[0].utf8.allSatisfy({ isLetter($0) || isDigit($0) })
        else { return nil }
        return text.uppercased()
    }
}

// MARK: - Output

/// Everything a preview shows. It exists only in this reply and the app's memory.
struct Card: Encodable, Equatable, Sendable {
    var kind: String  // pull or issue
    var key: String
    var place: String
    var title: String
    var status: String
    var tone: String  // open, active, done, closed or idle
    var person = ""
    var branch = ""
    var checks = ""  // passing, failing, pending or empty when not known
    var priority = ""
}

enum Trouble: String, Error, Sendable {
    case usage, connect, rejected, forbidden, missing, moved, workspace, limited, network, service, keychain, cancelled, token
}

struct Failure: Error {
    var trouble: Trouble
    var wait = 0
    init(_ trouble: Trouble, wait: Int = 0) {
        self.trouble = trouble
        self.wait = min(max(wait, 0), Limit.wait)
    }
}

struct Output: Encodable, Sendable {
    var error = ""
    /// Seconds before this service should be asked again.
    var wait = 0
    var card: Card?
    /// Whether a saved key was used. The app corrects its own note of it.
    var signed = false
    /// Who the new key belongs to, after `login`.
    var name = ""
}

/// One line without control or text-direction characters, so a title cannot rearrange the card.
func clean(_ text: String?, _ most: Int = Limit.label) -> String {
    var result = ""
    for scalar in (text ?? "").unicodeScalars.prefix(most * 8) {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned: result.append(" ")
        case .format where scalar.value != 0x200D: break  // the joiner inside emoji stays
        default: result.unicodeScalars.append(scalar)
        }
    }
    let line = result.split(separator: " ").joined(separator: " ")
    return line.count > most ? line.prefix(most - 1) + "…" : line
}

// MARK: - Keychain

/// One generic password per service. Nothing outside these two items is ever read: not the `gh` sign-in,
/// Git credentials, environment variables or a browser.
enum Keychain {
    private static func item(_ service: Service) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "splack.links-cli", kSecAttrAccount: service.rawValue]
    }

    #if LINKS_TESTS
    static func read(_ service: Service, interactive: Bool) throws -> String? {
        if TestHooks.locked && !interactive { throw KeychainPolicy.ApprovalRequired() }
        return TestHooks.keychain[service]
    }
    static func save(_ token: String, _ service: Service) throws { TestHooks.keychain[service] = token }
    static func delete(_ service: Service) throws { TestHooks.keychain[service] = nil }
    #else
    static func read(_ service: Service, interactive: Bool) throws -> String? {
        var query = item(service)
        query[kSecReturnData] = true
        query.merge(KeychainPolicy.readOptions(policy(interactive))) { $1 }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw Failure(.keychain) }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ token: String, _ service: Service) throws {
        let value: [CFString: Any] = [kSecValueData: Data(token.utf8)]
        var status = SecItemUpdate(item(service) as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            let new = item(service).merging(value) { $1 }.merging([kSecAttrLabel: "Splack \(service.name) link previews"]) { $1 }
            status = SecItemAdd(new as CFDictionary, nil)
        }
        try check(status)
    }

    static func delete(_ service: Service) throws {
        let status = SecItemDelete(item(service) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        try KeychainPolicy.checkApproval(status)
        throw Failure(.keychain)
    }
    #endif

    /// The shared policy knows the account helpers' commands. `login` is its interactive one.
    static func policy(_ interactive: Bool) -> [String] { interactive ? ["login"] : ["card"] }
}

// MARK: - Network

/// Refuses redirects, so a key and a private name can only ever reach the two hosts below.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct Client: Sendable {
    private let service: Service
    private let token: String?
    private let loader: BoundedHTTP

    init(_ service: Service, token: String?) {
        self.service = service
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #if LINKS_TESTS
        configuration.protocolClasses = TestHooks.protocols
        #endif
        loader = BoundedHTTP(configuration: configuration)
    }

    /// `path` holds only validated names and numbers.
    func github<Reply: Decodable>(_ path: String, _ query: String = "") async throws -> Reply {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.github.com"
        url.path = path
        if !query.isEmpty { url.query = query }
        guard let address = url.url else { throw Failure(.usage) }
        var request = URLRequest(url: address)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, http) = try await perform(request)
        switch http.statusCode {
        case 200: break
        case 301, 302, 307, 308: throw Failure(.moved)
        case 401: throw Failure(.rejected)
        case 403, 429:
            if let wait = Self.githubWait(http, data) { throw Failure(.limited, wait: wait) }
            throw Failure(.forbidden)
        case 404, 410: throw Failure(.missing)
        default: throw Failure(.service)
        }
        guard let reply = try? sharedDecoder.decode(Reply.self, from: data) else { throw Failure(.service) }
        return reply
    }

    /// GitHub uses 403 both for limits and for missing permissions.
    private static func githubWait(_ http: HTTPURLResponse, _ data: Data) -> Int? {
        if let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap({ Int($0) }) { return max(wait, 1) }
        if http.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" {
            let reset = http.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap { Double($0) } ?? 0
            return seconds(until: reset) ?? 60
        }
        struct Message: Decodable { var message: String? }
        let text = (try? sharedDecoder.decode(Message.self, from: data))?.message ?? ""
        return http.statusCode == 429 || text.localizedCaseInsensitiveContains("rate limit") ? 60 : nil
    }

    private static func seconds(until epoch: Double) -> Int? {
        let left = epoch - Date().timeIntervalSince1970
        return left.isFinite && left > 0 ? Int(min(left, Double(Limit.wait)).rounded(.up)) : nil
    }

    private struct Question: Encodable {
        var query: String
        var variables: [String: String]
    }
    private struct Answer<Reply: Decodable>: Decodable {
        struct Problem: Decodable {
            struct Extensions: Decodable { var code: String? }
            var message: String?
            var extensions: Extensions?
        }
        var data: Reply?
        var errors: [Problem]?
        enum Key: String, CodingKey { case data, errors }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            data = try? values.decode(Reply.self, forKey: .data)
            errors = try? values.decode([Problem].self, forKey: .errors)
        }
    }

    /// Personal API keys go in the header without a scheme.
    func linear<Reply: Decodable>(_ query: String, _ variables: [String: String] = [:]) async throws -> Reply {
        guard let token else { throw Failure(.connect) }
        var request = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try sharedEncoder.encode(Question(query: query, variables: variables))
        let (data, http) = try await perform(request)
        let answer = try? sharedDecoder.decode(Answer<Reply>.self, from: data)
        let codes = (answer?.errors ?? []).compactMap { $0.extensions?.code }
        if http.statusCode == 429 || codes.contains("RATELIMITED") {
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Requests-Reset").flatMap { Double($0) } ?? 0
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            throw Failure(.limited, wait: wait.map { max($0, 1) } ?? Self.seconds(until: reset / 1000) ?? 60)
        }
        if http.statusCode == 401 || codes.contains("AUTHENTICATION_ERROR") { throw Failure(.rejected) }
        if http.statusCode == 403 || codes.contains("FORBIDDEN") { throw Failure(.forbidden) }
        if (300..<400).contains(http.statusCode) { throw Failure(.moved) }
        if http.statusCode >= 500 { throw Failure(.service) }
        if let errors = answer?.errors, !errors.isEmpty {
            let absent = errors.contains { ($0.message ?? "").localizedCaseInsensitiveContains("not found") }
            throw Failure(absent ? .missing : .service)
        }
        guard http.statusCode == 200, let reply = answer?.data else { throw Failure(.service) }
        return reply
    }

    private func perform(_ original: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = original
        request.setValue("Splack", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await loader.data(for: request, limit: Limit.responseBytes)
            guard let http = response as? HTTPURLResponse else { throw Failure(.service) }
            return (data, http)
        } catch BoundedHTTP.Failure.tooLarge {
            throw Failure(.service)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(.network)  // a URLError can include the address
        }
    }
}

// MARK: - GitHub

private struct GitHubUser: Decodable { var login: String }

private struct Pull: Decodable {
    struct Branch: Decodable { var ref: String; var sha: String }
    var number: Int
    var title: String
    var state: String
    var draft: Bool?
    var merged: Bool?
    var user: GitHubUser?
    var head: Branch
    var base: Branch
}

private struct Issue: Decodable {
    struct Marker: Decodable {}
    var number: Int
    var title: String
    var state: String
    var state_reason: String?
    var user: GitHubUser?
    var pull_request: Marker?
}

private struct Runs: Decodable {
    struct Run: Decodable { var status: String; var conclusion: String? }
    var total_count: Int
    var check_runs: [Run]
}

private struct Statuses: Decodable { var state: String; var total_count: Int }

func githubCard(owner: String, repo: String, number: Int, pull: Bool, client: Client) async throws -> Card {
    let base = "/repos/\(owner)/\(repo)"
    var card = Card(kind: "issue", key: "#\(number)", place: "\(owner)/\(repo)", title: "", status: "", tone: "")
    if !pull {
        let issue: Issue = try await client.github("\(base)/issues/\(number)")
        guard issue.number == number else { throw Failure(.service) }
        // GitHub also gives pull requests an issue address.
        if issue.pull_request == nil {
            card.title = clean(issue.title, Limit.title)
            card.person = clean(issue.user?.login)
            switch (issue.state, issue.state_reason) {
            case ("open", _): (card.status, card.tone) = ("Open", "open")
            case (_, "not_planned"): (card.status, card.tone) = ("Not planned", "idle")
            case (_, "duplicate"): (card.status, card.tone) = ("Duplicate", "idle")
            default: (card.status, card.tone) = ("Closed", "done")
            }
            return card
        }
    }
    let found: Pull = try await client.github("\(base)/pulls/\(number)")
    guard found.number == number else { throw Failure(.service) }
    card.kind = "pull"
    card.title = clean(found.title, Limit.title)
    card.person = clean(found.user?.login)
    card.branch = "\(clean(found.head.ref)) → \(clean(found.base.ref))"
    if found.merged == true { (card.status, card.tone) = ("Merged", "done") }
    else if found.state != "open" { (card.status, card.tone) = ("Closed", "closed") }
    else if found.draft == true { (card.status, card.tone) = ("Draft", "idle") }
    else { (card.status, card.tone) = ("Open", "open") }
    // Results of a finished pull request no longer help anyone, and each takes two more requests.
    if found.state == "open" { card.checks = await checks(base, found.head.sha, client: client) }
    return card
}

/// Empty unless the answer is certain. A key without access to one of the two sources, or more runs than one
/// page holds, can prove a failure but never a pass.
private func checks(_ base: String, _ sha: String, client: Client) async -> String {
    guard [40, 64].contains(sha.utf8.count), sha.utf8.allSatisfy({ isDigit($0) || (97...102).contains($0) }) else { return "" }
    async let first: Runs? = try? client.github("\(base)/commits/\(sha)/check-runs", "filter=latest&per_page=100")
    async let second: Statuses? = try? client.github("\(base)/commits/\(sha)/status", "per_page=1")
    let (runs, statuses) = await (first, second)
    let good = ["success", "neutral", "skipped"]
    let done = (runs?.check_runs ?? []).filter { $0.status == "completed" }
    if done.contains(where: { !good.contains($0.conclusion ?? "") }) || ["failure", "error"].contains(statuses?.state) { return "failing" }
    guard let runs, let statuses else { return "" }
    if done.count < runs.check_runs.count || (statuses.state == "pending" && statuses.total_count > 0) { return "pending" }
    if runs.total_count > runs.check_runs.count || runs.total_count + statuses.total_count == 0 { return "" }
    return "passing"
}

// MARK: - Linear

private struct Organization: Decodable {
    var urlKey: String
    var previousUrlKeys: [String]?
    var name: String?
}

private struct IssueReply: Decodable {
    struct Issue: Decodable {
        struct State: Decodable { var name: String; var type: String }
        struct User: Decodable { var displayName: String }
        var identifier: String
        var title: String
        var priority: Double
        var priorityLabel: String
        var state: State
        var assignee: User?
    }
    var organization: Organization
    var issue: Issue
}

func linearCard(workspace: String, id: String, client: Client) async throws -> Card {
    // A key belongs to one workspace, and the same identifier can exist in another. Ask which one this is
    // before asking for the issue, so a link to somewhere else never shows the wrong one.
    struct Owner: Decodable { var organization: Organization }
    let owner: Owner = try await client.linear("query { organization { urlKey previousUrlKeys } }")
    let keys = [owner.organization.urlKey] + (owner.organization.previousUrlKeys ?? [])
    guard keys.contains(where: { $0.lowercased() == workspace }) else { throw Failure(.workspace) }
    let reply: IssueReply = try await client.linear(
        """
        query Issue($id: String!) { organization { urlKey } \
        issue(id: $id) { identifier title priority priorityLabel state { name type } assignee { displayName } } }
        """, ["id": id])
    guard reply.organization.urlKey == owner.organization.urlKey else { throw Failure(.workspace) }
    // The identifier changes when an issue moves to another team, so show the current one.
    guard let key = Link.issue(reply.issue.identifier) else { throw Failure(.service) }
    let tone = switch reply.issue.state.type {
    case "started": "active"
    case "completed": "done"
    case "unstarted", "triage": "open"
    case "canceled", "duplicate": "closed"
    default: "idle"
    }
    return Card(
        kind: "issue", key: key, place: workspace, title: clean(reply.issue.title, Limit.title),
        status: clean(reply.issue.state.name), tone: tone,
        person: clean(reply.issue.assignee?.displayName),
        priority: reply.issue.priority > 0 ? clean(reply.issue.priorityLabel) : "")
}

// MARK: - Keys

func owner(of token: String, _ service: Service) async throws -> String {
    let client = Client(service, token: token)
    switch service {
    case .github:
        let user: GitHubUser = try await client.github("/user")
        return clean(user.login)
    case .linear:
        struct Viewer: Decodable {
            struct User: Decodable { var displayName: String }
            var viewer: User
            var organization: Organization
        }
        let reply: Viewer = try await client.linear("query { viewer { displayName } organization { name urlKey } }")
        return clean("\(reply.viewer.displayName), \(reply.organization.name ?? reply.organization.urlKey)")
    }
}

@MainActor
final class TokenPrompt {
    let alert = NSAlert()
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))

    init(_ service: Service) {
        alert.messageText = "Connect \(service.name) link previews"
        alert.informativeText = service == .github
            ? "Paste a personal access token. Splack only reads pull requests, issues and checks. The token stays in your Mac’s Keychain."
            : "Paste a personal API key with read access. Splack only reads issues. The key stays in your Mac’s Keychain."
        field.placeholderString = service == .github ? "github_pat_…" : "lin_api_…"
        field.setAccessibilityLabel(service == .github ? "Personal access token" : "API key")
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.level = .floating
        alert.window.initialFirstResponder = field
    }

    /// Without a menu there is no ⌘V.
    static func menu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }
}

/// The key is typed into this helper's own window. It never enters the app, an argument list or a pipe.
@MainActor
func askToken(_ service: Service) throws -> String {
    #if LINKS_TESTS
    guard let typed = TestHooks.typed else { throw Failure(.cancelled) }
    return typed
    #else
    guard CGSessionCopyCurrentDictionary() != nil else { throw Failure(.usage) }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.mainMenu = TokenPrompt.menu()
    app.activate(ignoringOtherApps: true)
    let prompt = TokenPrompt(service)
    guard prompt.alert.runModal() == .alertFirstButtonReturn else { throw Failure(.cancelled) }
    prompt.alert.window.orderOut(nil)
    return prompt.field.stringValue
    #endif
}

// MARK: - Commands

enum Command: Equatable {
    case card, login(Service), unlock(Service), logout(Service)

    init(_ arguments: [String]) throws {
        if arguments == ["card"] { self = .card; return }
        guard arguments.count == 2, let service = Service(rawValue: arguments[1]) else { throw Failure(.usage) }
        switch arguments[0] {
        case "login": self = .login(service)
        case "unlock": self = .unlock(service)
        case "logout": self = .logout(service)
        default: throw Failure(.usage)
        }
    }
}

func readLink() throws -> Link {
    let data = try FileHandle.standardInput.read(upToCount: Limit.linkBytes + 2) ?? Data()
    guard let text = String(data: data, encoding: .utf8),
          let link = Link(text.hasSuffix("\n") ? String(text.dropLast()) : text) else { throw Failure(.usage) }
    return link
}

func run(_ arguments: [String]) async -> Output {
    var output = Output()
    do {
        let command = try Command(arguments)
        // Reject a bad link before touching the Keychain or the network.
        let link = command == .card ? try readLink() : nil
        let restore = try KeychainPolicy.begin(Keychain.policy(command != .card))
        defer { KeychainPolicy.end(restore) }
        switch command {
        case .card:
            guard let link else { throw Failure(.usage) }
            let token = try Keychain.read(link.service, interactive: false)
            output.signed = token != nil
            let client = Client(link.service, token: token)
            switch link {
            case .github(let owner, let repo, let number, let pull):
                output.card = try await githubCard(owner: owner, repo: repo, number: number, pull: pull, client: client)
            case .linear(let workspace, let issue):
                guard token != nil else { throw Failure(.connect) }
                output.card = try await linearCard(workspace: workspace, id: issue, client: client)
            }
        case .login(let service):
            let token = try await askToken(service).trimmingCharacters(in: .whitespacesAndNewlines)
            guard service.accepts(token) else { throw Failure(.token) }
            // Only a key that works replaces the previous one.
            output.name = try await owner(of: token, service)
            try Keychain.save(token, service)
            output.signed = true
        case .unlock(let service):
            output.signed = try Keychain.read(service, interactive: true) != nil
        case .logout(let service):
            try Keychain.delete(service)
        }
    } catch let failure as Failure {
        output.error = failure.trouble.rawValue
        output.wait = failure.wait
    } catch is KeychainPolicy.ApprovalRequired {
        output.error = Trouble.keychain.rawValue
        output.signed = true  // there is a key; macOS wants to ask about it
    } catch {
        output.error = Trouble.service.rawValue
    }
    return output
}

#if !LINKS_TESTS
let output = await run(Array(CommandLine.arguments.dropFirst()))
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
var line = try encoder.encode(output)
line.append(0x0A)
try? FileHandle.standardOutput.write(contentsOf: line)
exit(output.error.isEmpty ? 0 : 1)
#endif


/// Reads a response body in chunks with a hard byte limit and refusing redirects,
/// without the per-byte async hops of `URLSession.bytes`.
final class BoundedHTTP: @unchecked Sendable {
    enum Failure: Error { case tooLarge }

    private let router: Router
    private let session: URLSession

    init(configuration: URLSessionConfiguration) {
        let router = Router()
        self.router = router
        session = URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        let job = Job(limit: limit)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                router.start(task, job, continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Job: @unchecked Sendable {
        let limit: Int
        var data = Data()
        var response: URLResponse?
        var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
        var done = false

        init(limit: Int) { self.limit = limit }
    }

    private final class Router: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var jobs: [Int: Job] = [:]

        func start(
            _ task: URLSessionDataTask, _ job: Job,
            _ continuation: CheckedContinuation<(Data, URLResponse), any Error>
        ) {
            job.continuation = continuation
            lock.withLock { jobs[task.taskIdentifier] = job }
            task.resume()
        }

        private func take(_ id: Int) -> Job? {
            lock.lock()
            defer { lock.unlock() }
            guard let job = jobs.removeValue(forKey: id), !job.done else { return nil }
            job.done = true
            return job
        }

        private func resume(_ job: Job, _ result: Result<(Data, URLResponse), any Error>) {
            let continuation = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), any Error>? in
                let value = job.continuation
                job.continuation = nil
                return value
            }
            switch result {
            case .success(let value): continuation?.resume(returning: value)
            case .failure(let error): continuation?.resume(throwing: error)
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            let id = dataTask.taskIdentifier
            var failed: Job?
            lock.lock()
            if let job = jobs[id], !job.done {
                job.response = response
                if response.expectedContentLength > Int64(job.limit) {
                    job.done = true
                    jobs[id] = nil
                    failed = job
                } else if response.expectedContentLength > 0 {
                    job.data.reserveCapacity(Int(response.expectedContentLength))
                }
            }
            lock.unlock()
            if let failed {
                completionHandler(.cancel)
                dataTask.cancel()
                resume(failed, .failure(Failure.tooLarge))
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let id = dataTask.taskIdentifier
            var failed: Job?
            lock.lock()
            if let job = jobs[id], !job.done {
                if job.data.count + data.count > job.limit {
                    job.done = true
                    jobs[id] = nil
                    failed = job
                } else {
                    job.data.append(data)
                }
            }
            lock.unlock()
            if let failed {
                dataTask.cancel()
                resume(failed, .failure(Failure.tooLarge))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let id = task.taskIdentifier
            guard let job = take(id) else { return }
            if let error {
                resume(job, .failure(error))
            } else if let response = job.response {
                resume(job, .success((job.data, response)))
            } else {
                resume(job, .failure(URLError(.badServerResponse)))
            }
        }
    }
}
