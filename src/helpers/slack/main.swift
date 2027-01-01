// Slack Web API helper. See docs/SLACK.md and scripts/build-helpers.sh.
import AppKit
import CryptoKit
import Foundation
import Security
import Synchronization

private let sharedDecoder = JSONDecoder()
private let sharedEncoder = JSONEncoder()
private let formCharacters = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
private let emojiNameCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-+'"))

// MARK: - Limits

enum Limit {
    static let messages = 40
    static let restrictedMessages = 15  // the most Slack returns per page to unlisted distributed apps
    static let historyPages = 3
    static let contextMessages = 20  // on each side of a message
    static let replies = 200  // the root plus the newest replies
    static let replyPages = 5
    static let rooms = 1_000
    static let roomPages = 10
    static let responseBytes = 8 * 1024 * 1024
    static let sendCharacters = 40_000  // Slack truncates anything longer
    static let sendBytes = 160_000
    static let textCharacters = 8_000
    static let nameCharacters = 200
    static let directoryThreshold = 40  // above this, page users.list first
    static let directoryPages = 5
    static let userLookups = 60
    static let refreshLookups = 10  // `list --refresh` runs often, so it only names a few new people
    static let concurrentLookups = 16  // users.info is limited per minute, so this changes the wait, not the cost
    static let editCharacters = 4_000
    static let mentions = 50
    static let people = 1_000
    static let cachedNames = 5_000
    static let cacheBytes = 16 * 1024 * 1024
}

/// A large page can exceed a response limit. Then try the next smaller page size.
func nextHistoryLimit(after limit: Int) -> Int? {
    [200, 100, 50, 20].first { $0 < limit }
}

/// Page sizes to try when Slack answers that a response is too large. A smaller size stays for the later pages
/// of the same read.
enum SlackPageLimit {
    static let steps = [200, 100, 50, 20]
    static func smaller(than size: Int) -> Int? { steps.first { $0 < size } }
}

// MARK: - Output

struct Room: Encodable, Sendable {
    var id: String
    var name: String
    var dm: Bool
    var group = false
    var user = ""
    var recent: UInt64? = nil  // one-to-one only: the newest message, in microseconds since 1970, when Slack says so
}

/// When a known one-to-one conversation last had a message or reply, according to search. It says nothing about
/// what has been read or checked.
struct DMRecent: Encodable, Sendable {
    let room: String
    let recent: UInt64  // microseconds since 1970
}

struct Reaction: Encodable, Sendable {
    var name: String
    var count: UInt
    var glyph: String  // empty when there is no Unicode equivalent
    var mine: Bool
}

struct Message: Encodable, Sendable {
    var author: String
    var time: String
    var text: String
    var reactions: [Reaction]
    var replies: UInt
    var ts: String
    var thread: String
    var mine: Bool
    var mentioned: Bool
    var room = ""
    var user = ""
    var files: [FileInfo] = []
    var participating = false
    var date = ""
    var links: [Link]?  // only for your own messages: what an edit can keep
    var editing: String?  // "flattens" or "blocked", when an edit would lose something else
    var edited: Bool? = nil  // true when Slack says so, and otherwise left out
    var formatted: String?
    var notice: Bool? = nil  // true for "joined the channel" and the like, which nobody wrote
    var broadcast: Bool? = nil
    var personal: Bool? = nil  // true when `mentioned` is about you and not only "@here" and the like
}

/// A link or channel as it appears in `text`, with the Slack markup behind it.
struct Link: Encodable, Equatable, Sendable {
    var at: Int  // UTF-8 bytes from the start of `text`
    var text: String
    var raw: String
}

struct Emoji: Codable, Sendable {
    var name: String
    var glyph: String
    var url: String
}

/// Someone to offer when choosing whom to mention. Names can repeat; IDs cannot.
struct Person: Encodable, Sendable {
    var id: String
    var name: String
}

/// A Web API method that Slack asked us to leave alone for a while. Its other methods still work.
struct MethodLimit: Encodable, Equatable, Sendable {
    let method: String
    let retryAfter: Int?  // seconds, when Slack said
}

/// How often one command called a Web API method, including calls that failed or were refused.
struct MethodAttempts: Encodable, Equatable, Sendable {
    let method: String
    let count: Int
}

struct Output: Encodable, Sendable {
    var error = ""
    var attempts: [MethodAttempts]?  // every request sent to Slack; left out when there was none
    var slackEligible: Bool?  // true after one ordinary page of messages that a restricted app could not get
    var fastUnavailable: Bool?  // only from a fast `sync`: nothing was asked, because ordinary sync has to go first
    var limits: [MethodLimit]?  // only from reads: every method that was limited, even if `error` names another problem
    var roomsTruncated: Bool?  // only from `list`: it worked, but there are more conversations. `error` says so too
    var rooms: [Room] = []
    var messages: [Message] = []
    var sent: Receipt?
    var emoji: [Emoji]?  // omitted except by `emoji`
    var people: [Person]?  // only from `list`, and only when there are any
    var account: String?  // from `list` and account-bound message reads
    var readRoom: String?  // the conversation read with --account, for callers that check both
    var accountName: String?  // only from `list`: the workspace, to tell several sign-ins apart
    // The workspace's ID, from auth.test, and the public ID of the app that signed in. Signed-in commands give both
    // or neither: together they name the quota that `attempts` used. With SLACK_TOKEN, `list` gives only the first.
    var slackTeam: String?
    var slackClient: String?
    var needsApproval: Bool?
    var accountChanged: Bool?
    var signInSeen: String?  // only from an unbound `list` or `unlock` that failed, or a `list` without rooms: see SeenSession
    var errorCode: ErrorCode?  // what `error` means, when the app has better advice than a command to run
    var profile: Profile?
    var presence: [Presence]?
    var art: [Art]?
    var thumbnail: String?  // `thumbnail` or `preview`: one PNG in base64
    var pages: [SyncPage]?  // only from `sync`
    var dmRecent: [DMRecent]?  // only from `sync`, and only when search found any
    var clock: String?  // only from the first `sync`: the server's time, from which messages are new
    var hintsFailed: Bool?  // only from `sync`: search could not point at mentions this time
    var hasMore: Bool?  // older messages in `history`, or newer ones still to read in `replies`
    var savedDrafts: String?  // from `state-load` or a conflicting draft save
    var savedHistory: String?
    var draftsRevision: String?  // from `state-load` and `state-save`: see SavedState.Item
    var historyRevision: String?
    var stateConflict: Bool?  // `state-save` changed nothing, because the saved copy is not the expected one
    var shots: [Shot]?  // only from `shots`: attachments waiting in the composer
}

// MARK: - Errors

/// Descriptions never include the token, message bodies or request URLs.
enum SlackError: Error {
    case usage(String)
    case known(String, ErrorCode)
    case rateLimited(method: String, retryAfter: Int?)
    case api(method: String, code: String, needed: String?)
    case http(method: String, status: Int)
    case network(method: String, reason: String)
    case tooLarge(method: String)
    case badResponse(method: String)

    var text: String {
        switch self {
        case .usage(let message), .known(let message, _):
            return message
        case .rateLimited(let method, let seconds):
            let wait = seconds.map { "retry after \($0)s" } ?? "retry later"
            return "rate limited by Slack (\(method)); \(wait)"
        case .api(let method, let code, let needed):
            let scope = needed.map { "; needs scope \($0)" } ?? ""
            let hint = self.code != nil
                ? "; run `slack login`, or replace SLACK_TOKEN if you set it" : ""
            return "Slack error (\(method)): \(code)" + scope + hint
        case .http(let method, let status):
            return "Slack returned HTTP \(status) (\(method))"
        case .network(let method, let reason):
            return "network error (\(method)): \(reason)"
        case .tooLarge(let method):
            return "Slack response too large (\(method))"
        case .badResponse(let method):
            return "unexpected response from Slack (\(method))"
        }
    }

    var code: ErrorCode? {
        switch self {
        case .known(_, let code): return code
        case .api(_, "missing_scope", _): return .permissionMissing
        default: return isSignedOut ? .signedOut : nil
        }
    }

    var isRateLimited: Bool {
        if case .rateLimited = self { return true }
        return false
    }

    /// Slack no longer accepts the token.
    var isSignedOut: Bool {
        guard case .api(_, let code, _) = self else { return false }
        return ["invalid_auth", "not_authed", "token_expired", "token_revoked", "account_inactive",
                "invalid_refresh_token"].contains(code)
    }

    /// The server may have acted on the request even though we saw no valid reply.
    var isAmbiguous: Bool {
        switch self {
        case .network, .tooLarge, .badResponse: return true
        case .http(_, let status): return status >= 500
        case .usage, .known, .rateLimited, .api: return false
        }
    }
}

func describe(_ error: any Error) -> String {
    (error as? SlackError)?.text ?? (error as? SavedState.Failure)?.text ?? (error as? Shots.Failure)?.text
        ?? "internal error"
}

func errorCodeOf(_ error: any Error) -> ErrorCode? { (error as? SlackError)?.code }

// MARK: - Slack payloads

struct Status: Decodable {
    var ok: Bool
    var error: String?
    var needed: String?
}

struct Metadata: Decodable {
    var next_cursor: String?
}

struct Conversation: Decodable {
    /// Slack does not promise this field here, so no shape of it may cost the list. The text is never decoded.
    struct Latest: Decodable {
        var ts: String?

        private enum Key: CodingKey { case ts }
        init(from decoder: any Decoder) { ts = try? decoder.container(keyedBy: Key.self).decode(String.self, forKey: .ts) }
    }

    var id: String
    var name: String?
    var user: String?
    var is_im: Bool?
    var is_mpim: Bool?
    var latest: Latest?

    /// Never made up from `created`, `updated` or `last_read`, which are not messages.
    var recent: UInt64? { is_im == true ? latest?.ts.flatMap(microseconds) : nil }
}

struct ConversationPage: Decodable {
    var channels: [Conversation]
    var response_metadata: Metadata?
}

struct RawMessage: Decodable {
    struct Bot: Decodable { var name: String? }
    /// A message someone forwarded, a card from an app, or the preview of a link.
    struct Attachment: Decodable {
        private struct Quoted: Decodable {
            struct Message: Decodable { var blocks: [Block]? }
            var message: Message?
        }

        var text: String?
        var fallback: String?
        var author: String?
        var blocks: [Block]
        var isShare: Bool  // forwarded; a link pasted into the text never has this
        var isPreview: Bool

        private enum Key: CodingKey {
            case text, fallback, author_name, blocks, message_blocks, is_share, is_msg_unfurl, from_url, original_url
        }
        init(from decoder: any Decoder) {
            let values = try? decoder.container(keyedBy: Key.self)
            func string(_ key: Key) -> String? { try? values?.decode(String.self, forKey: key) }
            text = string(.text)
            fallback = string(.fallback)
            author = string(.author_name)
            let quoted = (try? values?.decode([Quoted].self, forKey: .message_blocks)) ?? []
            blocks = quoted.flatMap { $0.message?.blocks ?? [] }
            if blocks.isEmpty { blocks = (try? values?.decode([Block].self, forKey: .blocks)) ?? [] }
            isShare = (try? values?.decode(Bool.self, forKey: .is_share)) ?? false
            let isMessagePreview = (try? values?.decode(Bool.self, forKey: .is_msg_unfurl)) ?? false
            isPreview = !isShare && (isMessagePreview || string(.from_url) != nil || string(.original_url) != nil)
        }
    }
    struct Edited: Decodable {
        var ts: String?

        private enum Key: CodingKey { case ts }
        init(from decoder: any Decoder) { ts = try? decoder.container(keyedBy: Key.self).decode(String.self, forKey: .ts) }
    }
    struct Reaction: Decodable { var name: String?; var count: Int?; var users: [String]? }
    /// A block, or anything inside one. An unfamiliar shape must not cost the whole page.
    struct Block: Decodable {
        struct Style: Decodable {
            var code: Bool?
            var bold: Bool?
            var italic: Bool?
            var strike: Bool?
        }

        var type: String
        var elements: [Block]
        var fields: [Block]
        var text: String?
        var label: [Block]  // `text` or `title`, when it is an object: at most one
        var alt: String?
        var url: String?
        var target: String?  // the ID of a person, group or channel, or the range of a broadcast
        var name: String?
        var fallback: String?
        var style: Style?
        var isCode: Bool { style?.code == true }
        var isOrdered: Bool
        var indent: Int
        var offset: Int

        private enum Key: CodingKey {
            case type, elements, fields, text, title, alt_text, url, user_id, usergroup_id, channel_id, range, name
            case fallback, style, indent, offset
        }
        init(from decoder: any Decoder) {
            let values = try? decoder.container(keyedBy: Key.self)
            func string(_ key: Key) -> String? { try? values?.decode(String.self, forKey: key) }
            func blocks(_ key: Key) -> [Block] { (try? values?.decode([Block].self, forKey: key)) ?? [] }
            func object(_ key: Key) -> Block? {
                (try? values?.decode(Block.self, forKey: key)).flatMap { $0.type.isEmpty ? nil : $0 }
            }
            type = string(.type) ?? ""
            elements = blocks(.elements)
            fields = blocks(.fields)
            text = string(.text)
            label = [object(.text) ?? object(.title)].compactMap { $0 }
            alt = string(.alt_text)
            url = string(.url)
            target = string(.user_id) ?? string(.usergroup_id) ?? string(.channel_id) ?? string(.range)
            name = string(.name)
            fallback = string(.fallback)
            style = try? values?.decode(Style.self, forKey: .style)
            isOrdered = string(.style) == "ordered"
            indent = (try? values?.decode(Int.self, forKey: .indent)) ?? 0
            offset = (try? values?.decode(Int.self, forKey: .offset)) ?? 0
        }
    }

    var user: String?
    var username: String?
    var bot_id: String?
    var bot_profile: Bot?
    var text: String?
    var ts: String?
    var thread_ts: String?
    var files: [SlackFile]?
    var attachments: [Attachment]?
    var blocks: [Block]?
    var reactions: [Reaction]?
    var reply_count: Int?
    var reply_users: [String]?
    var edited: Edited?
    var subtype: String?

    /// Slack records joins, renames, pins and so on as messages. Unknown kinds count as such too.
    var isNotice: Bool {
        guard let subtype else { return false }
        return !["thread_broadcast", "file_share", "me_message", "bot_message"].contains(subtype)
    }
}

struct HistoryPage: Decodable {
    var messages: [RawMessage]
    var has_more: Bool?
    var response_metadata: Metadata?

    var cursor: String { response_metadata?.next_cursor ?? "" }
    var isPartial: Bool { has_more == true || !cursor.isEmpty }
}

struct User: Decodable, Sendable {
    struct Profile: Decodable, Sendable { var display_name: String?; var real_name: String?; var image_72: String? }

    var id: String
    var name: String?
    var real_name: String?
    var profile: Profile?

    var label: String {
        firstNonEmpty(profile?.display_name, profile?.real_name, real_name, name) ?? id
    }
}

struct UserReply: Decodable { var user: User }

struct UserPage: Decodable {
    var members: [User]
    var response_metadata: Metadata?
}

struct Identity: Codable, Equatable, Sendable {
    var team_id: String?
    var user_id: String?
    var team: String?  // the workspace's name; nil only in caches from before it was kept
}

struct EmojiReply: Decodable {
    struct Category: Decodable { var emoji_names: [String]? }

    var emoji: [String: String]?
    var categories: [Category]?
}

/// Optional fields are left out of the JSON when nil.
struct PostBody: Encodable {
    var channel: String
    var text: String?
    var thread_ts: String?
    var reply_broadcast: Bool?
    var ts: String?
    var markdown_text: String?
}

/// `ok` settles delivery. A missing or malformed receipt only means the
/// timeline has to wait for conversations.history, as on older versions.
struct Posted: Decodable {
    private struct Details: Decodable { let user: String?; let thread_ts: String? }
    private enum Key: CodingKey { case channel, ts, message }
    let channel: String?
    let ts: String?
    private let details: Details?

    init(from decoder: any Decoder) {
        let values = try? decoder.container(keyedBy: Key.self)
        channel = try? values?.decode(String.self, forKey: .channel)
        ts = try? values?.decode(String.self, forKey: .ts)
        details = try? values?.decode(Details.self, forKey: .message)
    }

    func receipt(in room: String, thread: String?) -> Receipt? {
        guard channel == room, let ts, isTimestamp(ts), let seconds = Double(ts),
              details?.thread_ts == nil || details?.thread_ts == (thread ?? ts) else { return nil }
        let local = Clock().read(Date(timeIntervalSince1970: seconds))
        let user = details?.user.flatMap { isSlackID($0, kinds: "UW") ? $0 : nil } ?? ""
        return Receipt(room: room, ts: ts, thread: thread ?? ts, user: user, date: local.date, time: local.time)
    }
}

struct ReactionBody: Encodable {
    var channel: String
    var timestamp: String
    var name: String
}

struct Ignored: Decodable {}

/// Reads the status and the reply in one pass, so a large response is only parsed once.
struct Envelope<Reply: Decodable>: Decodable {
    var status: Status
    var reply: Reply?  // nil when it does not have the expected shape

    init(from decoder: any Decoder) throws {
        status = try Status(from: decoder)
        reply = status.ok ? try? Reply(from: decoder) : nil
    }
}

// MARK: - Text

func firstNonEmpty(_ candidates: String?...) -> String? {
    for case let value? in candidates where !value.isEmpty { return value }
    return nil
}

@inline(__always) func firstNonEmpty(_ a: String?, _ b: String?) -> String? {
    if let a, !a.isEmpty { return a }
    if let b, !b.isEmpty { return b }
    return nil
}

@inline(__always) func firstNonEmpty(_ a: String?, _ b: String?, _ c: String?) -> String? {
    if let a, !a.isEmpty { return a }
    if let b, !b.isEmpty { return b }
    if let c, !c.isEmpty { return c }
    return nil
}

@inline(__always) func firstNonEmpty(_ a: String?, _ b: String?, _ c: String?, _ d: String?) -> String? {
    if let a, !a.isEmpty { return a }
    if let b, !b.isEmpty { return b }
    if let c, !c.isEmpty { return c }
    if let d, !d.isEmpty { return d }
    return nil
}

@inline(__always) func firstNonEmpty(_ a: String?, _ b: String?, _ c: String?, _ d: String?, _ e: String?) -> String? {
    if let a, !a.isEmpty { return a }
    if let b, !b.isEmpty { return b }
    if let c, !c.isEmpty { return c }
    if let d, !d.isEmpty { return d }
    if let e, !e.isEmpty { return e }
    return nil
}

/// Drops control characters (terminal escapes and the like) and caps the length.
func clean(_ text: String, limit: Int, keepLines: Bool = false) -> String {
    if text.utf8.count <= limit, text.utf8.allSatisfy({
        ($0 >= 32 && $0 < 127) || (keepLines && ($0 == 10 || $0 == 9))
    }) { return text }
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        if scalar.properties.generalCategory != .control || (keepLines && (scalar == "\n" || scalar == "\t")) {
            scalars.append(scalar)
        }
    }
    let result = String(scalars)
    guard let end = result.index(result.startIndex, offsetBy: limit, limitedBy: result.endIndex),
          end < result.endIndex else { return result }
    return result[..<end] + "…"
}

/// Works on scalars, because a combining mark after "<" would hide it from a character search.
func escapeMarkup(_ text: String) -> String {
    guard text.utf8.contains(where: { $0 == 38 || $0 == 60 || $0 == 62 }) else { return text }
    var result = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&": result.append(contentsOf: "&amp;".unicodeScalars)
        case "<": result.append(contentsOf: "&lt;".unicodeScalars)
        case ">": result.append(contentsOf: "&gt;".unicodeScalars)
        default: result.append(scalar)
        }
    }
    return String(result)
}

/// Escapes everything, then restores exactly <@ID> for the people chosen.
/// Nothing else can notify anyone: not a pasted mention, @here, <!channel> or a plain @name.
func outgoing(_ text: String, mentions: [String] = []) throws -> String {
    var result = escapeMarkup(text)
    for id in mentions {
        let token = escapeMarkup("<@\(id)>")
        guard result.range(of: token, options: .literal) != nil else {
            throw SlackError.usage("\(id) was chosen, but the message does not contain <@\(id)>")
        }
        result = result.replacingOccurrences(of: token, with: "<@\(id)>", options: .literal)
    }
    return result
}

func unescapeMarkup(_ text: String) -> String {
    guard text.utf8.contains(38) else { return text }
    return text.replacingOccurrences(of: "&lt;", with: "<", options: .literal)
        .replacingOccurrences(of: "&gt;", with: ">", options: .literal)
        .replacingOccurrences(of: "&amp;", with: "&", options: .literal)
}

/// Rewrites every `<...>` token in Slack markup.
func replaceTokens(in text: String, _ transform: (Substring) -> String) -> String {
    var result = ""
    var rest = text[...]
    while let open = rest.firstIndex(of: "<"),
          let close = rest[open...].firstIndex(of: ">") {
        result += rest[..<open]
        result += transform(rest[rest.index(after: open)..<close])
        rest = rest[rest.index(after: close)...]
    }
    return result + rest
}

func mentionedUsers(in text: String) -> [String] {
    var ids: [String] = []
    _ = replaceTokens(in: text) { token in
        if token.hasPrefix("@"), !token.contains("|") { ids.append(String(token.dropFirst())) }
        return ""
    }
    return ids
}

/// True when the text names this user, or everyone in the conversation unless `personal`.
func mentions(_ user: String, in text: String, personal: Bool = false) -> Bool {
    if text.contains("`") {
        // A run of three backticks also toggles code an odd number of times.
        return text.split(separator: "`", omittingEmptySubsequences: false).enumerated().contains {
            $0.offset.isMultiple(of: 2) && mentions(user, in: String($0.element), personal: personal)
        }
    }
    var found = false
    _ = replaceTokens(in: text) { token in
        let target = token.prefix { $0 != "|" }
        if target == "@" + user || !personal && ["!here", "!channel", "!everyone"].contains(target) { found = true }
        return ""
    }
    return found
}

/// An app can put a mention in a block and only a summary in `text`.
/// Quoted attachments, literal text, group names and code never identify the reader.
func mentions(_ user: String, in message: RawMessage, personal: Bool = false) -> Bool {
    func namesReader(_ block: RawMessage.Block) -> Bool {
        guard !block.isCode else { return false }
        switch block.type {
        case "user": return block.target == user
        case "broadcast": return !personal && ["here", "channel", "everyone"].contains(block.target)
        case "mrkdwn": return mentions(user, in: block.text ?? "", personal: personal)
        case "section": return block.label.contains(where: namesReader) || block.fields.contains(where: namesReader)
        case "context", "rich_text", "rich_text_section", "rich_text_list":
            return block.elements.contains(where: namesReader)
        default: return false
        }
    }
    return mentions(user, in: message.text ?? "", personal: personal) || message.blocks?.contains(where: namesReader) == true
}

func plainText(_ text: String, names: [String: String]) -> String {
    let replaced = replaceTokens(in: text) { token in
        let parts = token.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let target = String(parts[0])
        let label = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil
        // Names come from user profiles unescaped; escape them so the final unescape is lossless.
        switch target.first {
        case "@":
            let id = String(target.dropFirst())
            return "@" + (label ?? names[id].map(escapeMarkup) ?? id)
        case "#":
            return "#" + (label ?? String(target.dropFirst()))
        case "!":
            // Without a label the ID stays as it is. Nothing here looks up a group or who is in it.
            guard let label, target.hasPrefix("!subteam^"), !label.hasPrefix("@") else { return label ?? "@" + target.dropFirst() }
            return "@" + label
        default:
            return linkText(target, label: label)
        }
    }
    return unescapeMarkup(replaced)
}

func linkText(_ target: String, label: String?) -> String {
    guard let label, !label.isEmpty, label != target else { return target }
    return "\(label) (\(target))"
}

func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

/// The words of Slack's blocks, without buttons or menus. The display copy
/// can also restore structure that Slack flattens in its fallback text.
func plainText(_ blocks: [RawMessage.Block], names: [String: String], styled: Bool = false) -> String {
    typealias Block = RawMessage.Block

    /// A text object. Only "mrkdwn" has tokens; "plain_text" just has escapes.
    func words(_ object: Block) -> String {
        guard let text = object.text else { return object.alt ?? "" }
        return object.type == "mrkdwn" ? plainText(text, names: names) : unescapeMarkup(text)
    }
    /// Part of a line of rich text, which has no markup or escapes.
    func inline(_ part: Block, literal: Bool) -> String {
        let target = part.target ?? ""
        let text = switch part.type {
        case "link": linkText(part.url ?? "", label: part.text)
        case "user": "@" + (names[target] ?? target)
        case "usergroup": "@" + (firstNonEmpty(part.name.map { String($0.drop { $0 == "@" }) }) ?? "subteam^" + target)
        case "channel": "#" + target
        case "broadcast": "@" + target
        case "emoji": part.name.map { ":\($0):" } ?? ""
        default: part.text ?? part.fallback ?? ""
        }
        guard !literal, !text.isEmpty else { return text }
        if part.isCode { return styled ? slackCode(text, block: false) : "`\(text)`" }
        guard styled, let style = part.style else { return text }
        let stars = (style.bold == true ? "**" : "") + (style.italic == true ? "*" : "")
        let strike = style.strike == true ? "~~" : ""
        return strike + stars + text + stars + strike
    }
    func rich(_ part: Block) -> String {
        if part.type == "rich_text_list" {
            // Slack counts from the offset. Neither number is to be trusted with arithmetic.
            let first = min(max(part.offset, 0), 1_000_000) + 1
            let margin = String(repeating: "    ", count: min(max(part.indent, 0), 8))
            return part.elements.enumerated().map { index, item in
                margin + (part.isOrdered ? "\(first + index). " : styled ? "- " : "• ") + rich(item)
            }.joined(separator: "\n")
        }
        let pre = part.type == "rich_text_preformatted"
        var text = part.elements.map { inline($0, literal: pre) }.joined()
        if text.hasSuffix("\n") { text.removeLast() }
        switch part.type {
        case "rich_text_quote": return text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        case "rich_text_preformatted": return styled ? slackCode(text, block: true) : "```\(text)```"
        default: return text
        }
    }
    func show(_ block: Block) -> String {
        switch block.type {
        case "header" where styled: return block.label.first.map { "## " + words($0) } ?? ""
        case "divider" where styled: return "---"
        case "rich_text": return block.elements.map(rich).joined(separator: "\n")
        case "context": return block.elements.map(words).filter { !isBlank($0) }.joined(separator: " ")
        case "markdown": return block.text ?? ""
        case "image":
            let title = firstNonEmpty(block.label.first.map(words), block.alt)
            return title.map { "[image: \($0)]" } ?? ""
        default:
            var lines = block.label.map(words)
            for field in block.fields.map(words) {
                // Short values such as "OK" may well repeat in a table. A label with its value may not.
                if field != lines.first || block.label.isEmpty, !(field.contains("\n") && lines.contains(field)) { lines.append(field) }
            }
            return lines.filter { !isBlank($0) }.joined(separator: "\n")
        }
    }
    return blocks.map(show).filter { !isBlank($0) }.joined(separator: styled ? "\n\n" : "\n")
}

/// Slack stores the contents of a code block with neither fence. Pick a
/// delimiter that won't close it early, even for an example of Markdown.
func slackCode(_ text: String, block: Bool) -> String {
    var size = block ? 3 : 1
    var run = 0
    for byte in text.utf8 {
        run = byte == 96 ? run + 1 : 0
        size = max(size, run + 1)
    }
    let ticks = String(repeating: "`", count: size)
    let pad = block ? "\n" : text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
    return ticks + pad + text + pad + ticks
}

/// `markdown_text` can come back with a header and the first list item on
/// the same line in `text`, and with code touching the fences. Use rich
/// blocks for display only when they account for the same message. Cards,
/// forwarded messages, unknown blocks and truncated copies keep the fallback.
func slackDisplay(_ message: RawMessage, text: String, names: [String: String]) -> String {
    guard let blocks = message.blocks,
          blocks.allSatisfy({ ["header", "divider", "rich_text"].contains($0.type) }),
          blocks.contains(where: { block in
              block.type != "rich_text" || block.elements.contains { $0.type != "rich_text_section" }
          }) else { return ChatFormatting.display(text) }
    let rendered = clean(plainText(blocks, names: names, styled: true), limit: Limit.textCharacters, keepLines: true)
    func content(_ value: String) -> String {
        value.filter { !$0.isWhitespace && !"#*_~`>-•".contains($0) }
    }
    guard !rendered.isEmpty, content(rendered) == content(text) else { return ChatFormatting.display(text) }
    return rendered
}

/// What an attachment says. Its text, blocks and fallback repeat each other, so only one is used.
func plainText(_ attachment: RawMessage.Attachment, names: [String: String]) -> String? {
    let text = firstNonEmpty(attachment.text).map { plainText($0, names: names) }
    guard let words = firstNonEmpty(text, plainText(attachment.blocks, names: names)) else {
        return firstNonEmpty(attachment.fallback).map { plainText($0, names: names) }
    }
    guard attachment.isShare else { return words }
    return (firstNonEmpty(attachment.author).map { "Forwarded from \(unescapeMarkup($0)):" } ?? "Forwarded message:") + "\n" + words
}

/// What to show for a message, with its own text apart from everything an edit could not write back.
struct Readable {
    var text: String?  // nil when Slack has none, or only a notice in place of the blocks
    var added: [String] = []
}

func readable(_ message: RawMessage, names: [String: String]) -> Readable {
    var result = Readable(text: firstNonEmpty(message.text))
    // Slack writes the notice itself when an app sends blocks without text.
    if result.text.map({ isBlank($0) || $0 == "This content can't be displayed." }) ?? true {
        let words = plainText(message.blocks ?? [], names: names)
        if !words.isEmpty, words != result.text { result = Readable(added: [words]) }
    }
    for attachment in message.attachments ?? [] {
        // The text already has the links that are previewed, and usually what an app's card says.
        let isNew = attachment.isShare || (result.text == nil && !(attachment.isPreview && !result.added.isEmpty))
        guard isNew, let words = plainText(attachment, names: names), !result.added.contains(words) else { continue }
        result.added.append(words)
    }
    for file in message.files ?? [] where !file.isDownloadable {
        if file.isGone {
            result.added.append(file.mode == "tombstone" ? "[File deleted]" : "[File unavailable]")
        } else {
            result.added.append("[file: \(safeFileName(file.name, file.title))]")
        }
    }
    return result
}

func body(of message: RawMessage, names: [String: String]) -> String {
    let parts = readable(message, names: names)
    let text = parts.text.map { [plainText($0, names: names)] } ?? []
    return clean((text + parts.added).joined(separator: "\n"), limit: Limit.textCharacters, keepLines: true)
}

// MARK: - Editing

/// Exactly one link or channel token. Mentions of people, groups or everyone never qualify.
func isLink(_ raw: String) -> Bool {
    let scalars = raw.unicodeScalars
    guard scalars.count > 2, scalars.first == "<", scalars.last == ">" else { return false }
    let inside = scalars.dropFirst().dropLast()
    guard !inside.contains(where: { $0 == "<" || $0 == ">" || $0.properties.generalCategory == .control }) else { return false }
    let target = String(String.UnicodeScalarView(inside.prefix { $0 != "|" }))
    if target.hasPrefix("#") { return isSlackID(String(target.dropFirst()), kinds: "CG") }
    return ["https://", "http://", "mailto:", "tel:", "slack://"].contains { target.lowercased().hasPrefix($0) }
}

/// Finds the links in a message as shown, and whether saving it as text would lose anything else.
/// Mentions are not reported: the app always says that they become plain text.
func editing(_ message: RawMessage, shown: String, names: [String: String]) -> (links: [Link], loss: String?) {
    // Slack drops the blocks when the text changes. It writes rich text into `text` itself.
    let blocks = message.blocks ?? []
    // Whatever is shown besides the text would be written into it.
    let parts = readable(message, names: names)
    guard let text = parts.text, parts.added.isEmpty, blocks.allSatisfy({ $0.type == "rich_text" }) else { return ([], "blocked") }
    func isPlain(_ block: RawMessage.Block) -> Bool {
        ["rich_text", "rich_text_section", "rich_text_quote", "rich_text_preformatted", "text", "link", "user",
         "usergroup", "channel", "broadcast", "emoji"].contains(block.type) && block.elements.allSatisfy(isPlain)
    }
    func plain(_ part: Substring) -> String { clean(plainText(String(part), names: names), limit: .max, keepLines: true) }

    var flattens = !blocks.allSatisfy(isPlain)
    var links: [Link] = []
    var before = ""
    var rest = text[...]
    while let open = rest.firstIndex(of: "<"), let close = rest[open...].firstIndex(of: ">") {
        before += plain(rest[..<open])
        let words = plain(rest[open...close])
        let raw = String(rest[open...close])
        if isLink(raw) { links.append(Link(at: before.utf8.count, text: words, raw: raw)) }
        else if !words.hasPrefix("@") { flattens = true }
        before += words
        rest = rest[rest.index(after: close)...]
    }
    // Two channels can look the same. After an edit nobody could tell which one is left.
    let targets = Dictionary(grouping: links, by: \.text).mapValues { Set($0.map(\.raw)).count }
    let known = links.filter { targets[$0.text] == 1 }
    guard known.count == links.count, shown.utf8.starts(with: (before + plain(rest)).utf8) else {
        return (shown.utf8.starts(with: before.utf8) ? known : [], "flattens")
    }
    return (links, flattens ? "flattens" : nil)
}

/// An edited message in order: text to send literally, or in `raw` a link that was not touched.
struct EditPart: Decodable {
    var text: String
    var raw: String
}

func readEdit(parts: Bool) throws -> String {
    guard parts else { return try readMessage(limit: Limit.editCharacters) }
    guard let parts = try? sharedDecoder.decode([EditPart].self, from: Data(try readInput().utf8)) else {
        throw SlackError.usage("--parts takes a JSON list of text and raw links")
    }
    let result = try parts.map { part in
        guard !part.raw.isEmpty else { return escapeMarkup(part.text) }
        guard part.text.isEmpty, isLink(part.raw) else { throw SlackError.usage("an edit can only keep links and channels") }
        return part.raw
    }.joined()
    guard result.contains(where: { !$0.isWhitespace }) else { throw SlackError.usage("message is empty") }
    guard result.unicodeScalars.count <= Limit.editCharacters else { throw SlackError.usage("message too long") }
    return result
}

/// URLComponents leaves "+" alone, which corrupts cursors, so encode strictly.
func formEncode(_ fields: KeyValuePairs<String, String>) -> String {
    fields.map { key, value in
        "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: formCharacters) ?? "")"
    }.joined(separator: "&")
}

// MARK: - Client

/// Refuses redirects so the Authorization header can only ever reach slack.com.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// The app and workspace that share Slack's quotas, once both are confirmed for one sign-in.
struct QuotaPair: Equatable, Sendable {
    let client: String
    let team: String

    /// The identity comes from an ordinary file, so it only counts if it matches the account in the session.
    init?(client: String?, account: String?, identity: Identity?) {
        guard let client, OAuth.isClientID(client), let account, let identity, accountKey(identity) == account,
              let team = identity.team_id, OAuth.isTeamID(team) else { return nil }
        self.client = client
        self.team = team
    }

    /// Neither ID can contain the separator.
    var key: String {
        SHA256.hash(data: Data("\(client):\(team)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// What one command cost, across all of its clients. Child tasks inherit it.
final class QuotaLog: Sendable {
    private struct Record {
        var counts: [String: Int] = [:]
        var pair: QuotaPair?
    }

    @TaskLocal static var current: QuotaLog?
    private let record = Mutex(Record())

    func sent(_ method: String) { record.withLock { $0.counts[method, default: 0] += 1 } }
    func belongs(to pair: QuotaPair?) { record.withLock { $0.pair = pair } }

    func describe(_ output: inout Output) {
        let (counts, pair) = record.withLock { ($0.counts, $0.pair) }
        if !counts.isEmpty {
            output.attempts = counts.map { MethodAttempts(method: $0.key, count: $0.value) }.sorted { $0.method < $1.method }
        }
        if let pair, output.accountChanged != true {
            output.slackTeam = pair.team
            output.slackClient = pair.client
        }
    }
}

/// The methods that were limited during one command, and whether Slack gave it a large page.
private final class LimitLog: Sendable {
    private let found = Mutex<[String: Int?]>([:])
    private let large = Mutex(false)

    /// Before anything is merged or filtered. Several small pages prove nothing.
    func read(_ page: HistoryPage) {
        if page.messages.count > Limit.restrictedMessages { large.withLock { $0 = true } }
    }

    var sawLargePage: Bool { large.withLock { $0 } }

    func add(_ method: String, _ seconds: Int?) {
        found.withLock { found in
            let known = found[method] ?? nil
            found[method] = .some([known, seconds].compactMap { $0 }.max())
        }
    }

    var limits: [MethodLimit] {
        found.withLock { $0.map { MethodLimit(method: $0.key, retryAfter: $0.value) } }.sorted { $0.method < $1.method }
    }
}

struct Client: Sendable {
    private static let base = "https://slack.com/api/"
    private let token: String?
    private let loader: BoundedHTTP
    private let cooldowns: Cooldowns?
    private let log = LimitLog()

    /// For the commands of one sign-in, which wait together when Slack limits a method.
    init(_ access: Access) {
        self.init(token: access.token, cooldowns: Cooldowns(key: access.cacheKey, shared: access.quota?.key))
    }

    /// Every method that was limited so far, or nil.
    var limits: [MethodLimit]? {
        let limits = log.limits
        return limits.isEmpty ? nil : limits
    }

    /// Whether one page of messages was larger than a restricted app can get.
    var sawLargePage: Bool { log.sawLargePage }

    /// Throws if any read method has to wait, not only the next one. Call right before a read that can be skipped.
    func checkHolds() throws {
        let holds = cooldowns?.active ?? []
        for hold in holds { log.add(hold.method, hold.retryAfter) }
        guard let longest = holds.max(by: { ($0.retryAfter ?? 0) < ($1.retryAfter ?? 0) }) else { return }
        throw SlackError.rateLimited(method: longest.method, retryAfter: longest.retryAfter)
    }

    /// Pass nil only for the OAuth token exchange, which is unauthenticated.
    init(token: String?, cooldowns: Cooldowns? = nil) {
        self.token = token
        self.cooldowns = cooldowns
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #if SLACK_TESTS
        configuration.protocolClasses = TestHooks.protocols
        #endif
        loader = BoundedHTTP(configuration: configuration)
    }

    func get<Reply: Decodable>(_ method: String, _ query: KeyValuePairs<String, String>) async throws -> Reply {
        guard let url = URL(string: Self.base + method + "?" + formEncode(query)) else {
            throw SlackError.badResponse(method: method)
        }
        return try await perform(method, URLRequest(url: url))
    }

    func post(_ method: String, _ body: some Encodable) async throws {
        let _: Ignored = try await postJSON(method, body)
    }

    func postJSON<Reply: Decodable>(_ method: String, _ body: some Encodable) async throws -> Reply {
        try await post(method, body: sharedEncoder.encode(body), type: "application/json; charset=utf-8")
    }

    func postForm<Reply: Decodable>(_ method: String, _ fields: KeyValuePairs<String, String>) async throws -> Reply {
        try await post(method, body: Data(formEncode(fields).utf8), type: "application/x-www-form-urlencoded")
    }

    /// For fields that depend on the request. Sorted, so the same request is always the same bytes.
    func postForm<Reply: Decodable>(_ method: String, fields: [String: String]) async throws -> Reply {
        let body = fields.sorted { $0.key < $1.key }.map { formEncode([$0.key: $0.value]) }.joined(separator: "&")
        return try await post(method, body: Data(body.utf8), type: "application/x-www-form-urlencoded")
    }

    private func post<Reply: Decodable>(_ method: String, body: Data, type: String) async throws -> Reply {
        guard let url = URL(string: Self.base + method) else { throw SlackError.badResponse(method: method) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await perform(method, request)
    }

    /// Slack's own clock as a message timestamp. Any answer carries it, and this one is cheap.
    func serverTime() async throws -> String {
        guard let url = URL(string: Self.base + "auth.test") else { throw SlackError.badResponse(method: "auth.test") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        var date: Date?
        let _: Ignored = try await perform("auth.test", request) { date = serverDate($0.value(forHTTPHeaderField: "Date")) }
        return "\(Int((date ?? Date()).timeIntervalSince1970)).000000"
    }

    private func perform<Reply: Decodable>(
        _ method: String, _ original: URLRequest, answered: (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> Reply {
        // Another helper may have been limited a moment ago. Asking again would only extend that.
        if let seconds = cooldowns?.remaining(method) { throw limited(method, seconds) }
        var request = original
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let data: Data
        let http: HTTPURLResponse
        // Slack may count a request even when no answer arrives.
        QuotaLog.current?.sent(method)
        do {
            let (body, response) = try await loader.data(for: request, limit: Limit.responseBytes)
            guard let response = response as? HTTPURLResponse else { throw SlackError.badResponse(method: method) }
            data = body
            http = response
        } catch BoundedHTTP.Failure.tooLarge {
            throw SlackError.tooLarge(method: method)
        } catch let error as SlackError {
            throw error
        } catch {
            throw SlackError.network(method: method, reason: Self.reason(error))
        }
        answered(http)

        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }.flatMap { $0 >= 0 ? $0 : nil }
        if http.statusCode == 429 {
            cooldowns?.start(method, seconds: retryAfter)
            throw limited(method, retryAfter)
        }

        let envelope = try? sharedDecoder.decode(Envelope<Reply>.self, from: data)
        if let status = envelope?.status, !status.ok {
            let code = Self.identifier(status.error) ?? "unknown_error"
            if code == "ratelimited" || code == "rate_limited" {
                cooldowns?.start(method, seconds: retryAfter)
                throw limited(method, retryAfter)
            }
            throw SlackError.api(method: method, code: code, needed: Self.identifier(status.needed))
        }
        guard http.statusCode == 200 else { throw SlackError.http(method: method, status: http.statusCode) }
        guard let reply = envelope?.reply else { throw SlackError.badResponse(method: method) }
        if let page = reply as? HistoryPage { log.read(page) }
        return reply
    }

    private func limited(_ method: String, _ seconds: Int?) -> SlackError {
        log.add(method, seconds)
        return .rateLimited(method: method, retryAfter: seconds)
    }

    /// Accepts only identifier-like server strings, so a reply cannot smuggle data into `error`.
    private static func identifier(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.count <= 120,
              text.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || "0123456789_:.,-".unicodeScalars.contains($0)) })
        else { return nil }
        return text
    }

    /// Fixed strings only: URLError descriptions can include the request URL.
    private static func reason(_ error: any Error) -> String {
        guard let code = (error as? URLError)?.code else { return "request failed" }
        switch code {
        case .timedOut: return "timed out"
        case .notConnectedToInternet: return "offline"
        case .cannotFindHost, .dnsLookupFailed: return "cannot resolve slack.com"
        case .cannotConnectToHost: return "cannot connect"
        case .networkConnectionLost: return "connection lost"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot: return "TLS failure"
        default: return "code \(code.rawValue)"
        }
    }
}

// MARK: - Cache

/// Names, identity and emoji on disk, so opening a conversation normally needs one request.
/// Holds no tokens or messages. Every failure here just means a slower run.
struct Cache: Sendable {
    struct Name: Codable, Sendable {
        var text: String  // empty when Slack does not know the user
        var fetched: Date
        var photo: String?
    }
    struct People: Codable, Sendable {
        var identity: Identity?
        var names: [String: Name] = [:]
    }
    struct EmojiSet: Codable, Sendable {
        var emoji: [Emoji]
        var fetched: Date
    }

    static let day: TimeInterval = 86_400
    private let key: String
    private(set) var people = People()
    private var added: [String: Name] = [:]
    private var identityChanged = false

    init(key: String) {
        self.key = key
        people = Self.folder?.read("\(key).people.json") ?? People()
    }

    /// Nil means the name must be looked up. Unknown users are retried daily.
    func name(_ id: String, maxAge: TimeInterval) -> String? {
        guard let name = people.names[id] else { return nil }
        let age = -name.fetched.timeIntervalSinceNow
        return age >= 0 && age < (name.text.isEmpty ? min(maxAge, Self.day) : maxAge) ? name.text : nil
    }

    mutating func remember(_ id: String, _ text: String, photo: String) {
        added[id] = Name(text: text, fetched: Date(), photo: photo)
        people.names[id] = added[id]
    }

    mutating func remember(_ identity: Identity) {
        people.identity = identity
        identityChanged = true
    }

    /// Merges into the file as it is now, because another helper may have written it meanwhile.
    func save() {
        guard !added.isEmpty || identityChanged else { return }
        Self.folder?.update("\(key).people.json") { (saved: People?) in
            var latest = saved ?? People()
            let now = Date()
            latest.names.merge(added) { saved, incoming in
                saved.fetched <= now && saved.fetched > incoming.fetched ? saved : incoming
            }
            if latest.names.count > Limit.cachedNames {
                let newest = latest.names.sorted { $0.value.fetched > $1.value.fetched }.prefix(Limit.cachedNames)
                latest.names = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
            }
            if identityChanged { latest.identity = people.identity }
            return latest
        }
    }

    func emoji() -> EmojiSet? { Self.folder?.read("\(key).emoji.json") }
    func save(_ emoji: EmojiSet) { Self.folder?.update("\(key).emoji.json") { (_: EmojiSet?) in emoji } }

    static func removeAll() { folder?.remove() }

    private static var directory: URL? {
        #if SLACK_TESTS
        return TestHooks.folder
        #else
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(AccountSlot.name("splack.slack-cli"), isDirectory: true)
        #endif
    }

    fileprivate static var folder: CacheFolder? { directory.map { CacheFolder(directory: $0) } }

    /// For waits that several slots share. Holds only hashes, methods and times. Signing out leaves it
    /// alone, because Slack still holds the other sign-ins to the same app and workspace to the wait.
    fileprivate static var sharedFolder: CacheFolder? {
        #if SLACK_TESTS
        return CacheFolder(directory: TestHooks.quota)
        #else
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            .map { CacheFolder(directory: $0.appendingPathComponent("splack.slack-cli.quota", isDirectory: true)) }
        #endif
    }
}

/// How long Slack asked each method to wait, on disk, because every command is its own process.
/// Slack counts per app and workspace, so confirmed sign-ins to the same pair wait together, in one small
/// file for all pairs. Until the pair is known, a wait belongs to one sign-in and has its own file in that
/// slot's cache, as in earlier versions. Signing in or out removes those.
struct Cooldowns: Sendable {
    private struct Pause: Codable {
        var from: Date
        var until: Date

        /// Can never hold anything again. One that starts a little later stays, in case the clock was only corrected.
        func isOver(at now: Date) -> Bool {
            let longest = Double(Cooldowns.longest)
            return until <= now || until.timeIntervalSince(from) > longest || from.timeIntervalSince(now) > longest
        }
    }

    static let longest = 86_400
    static let sharedFile = "holds.json"
    static let sharedHolds = 256  // far more than eight sign-ins can have at once
    /// Every method that waits. A sign-in has one file for each at most, so a fast read need not list its folder.
    private static let methods = [
        "auth.test", "conversations.history", "conversations.replies", "emoji.list", "search.messages", "users.conversations",
        "users.getPresence", "users.info", "users.list", "users.profile.get",
    ]
    let key: String
    var shared: String? = nil  // from `QuotaPair.key`

    /// Slack also limits messages per conversation, so a refused message says nothing about the next one.
    /// Whatever someone sends, edits or shares is always tried.
    private static func isShared(_ method: String) -> Bool {
        !["chat.", "reactions.", "files."].contains { method.hasPrefix($0) }
    }

    private func file(_ method: String) -> String { "\(key).\(method).pause.json" }

    private func savedHolds() -> [String: Pause] {
        guard shared != nil else { return [:] }
        return Cache.sharedFolder?.read(Self.sharedFile) ?? [:]
    }

    /// Reads both places: this sign-in may have been limited before its workspace was known.
    private func remaining(_ method: String, in holds: [String: Pause], at now: Date) -> Int? {
        let own = Self.left(Cache.folder?.read(file(method)), at: now)
        let pair = shared.flatMap { Self.left(holds["\($0).\(method)"], at: now) }
        return [own, pair].compactMap { $0 }.max()
    }

    /// Whole seconds left, rounded up, or nil. A clock that was set back must not prolong a pause.
    func remaining(_ method: String) -> Int? {
        guard Self.isShared(method) else { return nil }
        return remaining(method, in: savedHolds(), at: Date())
    }

    /// Every method that still has to wait.
    var active: [MethodLimit] {
        let holds = savedHolds()
        let now = Date()
        return Self.methods.compactMap { method in
            remaining(method, in: holds, at: now).map { MethodLimit(method: method, retryAfter: $0) }
        }
    }

    private static func left(_ pause: Pause?, at now: Date) -> Int? {
        guard let pause, pause.from <= now, pause.until > now,
              pause.until.timeIntervalSince(pause.from) <= Double(longest) else { return nil }
        return Int(pause.until.timeIntervalSince(now).rounded(.up))
    }

    /// A new pause, unless another helper has noted one that is at least as long since.
    private static func longer(than saved: Pause?, seconds: Int, at now: Date) -> Pause? {
        guard seconds > left(saved, at: now) ?? 0 else { return nil }
        return Pause(from: now, until: now.addingTimeInterval(Double(min(seconds, longest))))
    }

    /// Without a time from Slack there is nothing to share, and the app chooses its own.
    func start(_ method: String, seconds: Int?) {
        guard Self.isShared(method), let seconds, seconds > 0 else { return }
        // Share it even if this sign-in alone already waits longer: the others do not know that.
        if let shared, share("\(shared).\(method)", seconds: seconds) { return }
        guard seconds > remaining(method) ?? 0 else { return }
        Cache.folder?.update(file(method)) { (saved: Pause?) in Self.longer(than: saved, seconds: seconds, at: Date()) }
    }

    /// Notes a wait for every sign-in to the pair and drops those that are over. A full file keeps the waits
    /// it has. False if this one could not be saved, so that at least this sign-in can remember it.
    private func share(_ name: String, seconds: Int) -> Bool {
        if seconds <= Self.left(savedHolds()[name], at: Date()) ?? 0 { return true }
        Cache.sharedFolder?.update(Self.sharedFile) { (saved: [String: Pause]?) -> [String: Pause]? in
            let now = Date()
            var holds = (saved ?? [:]).filter { !$0.value.isOver(at: now) }
            if let pause = Self.longer(than: holds[name], seconds: seconds, at: now),
               holds[name] != nil || holds.count < Self.sharedHolds {
                holds[name] = pause
            }
            return holds
        }
        // The update itself may fail, for example if another helper keeps the folder locked.
        guard let noted = Self.left(savedHolds()[name], at: Date()) else { return false }
        // Saving may have taken as long as the wait for the lock.
        return Double(noted) >= Double(min(seconds, Self.longest)) - CacheFolder.lockWait - 1
    }
}

/// auth.test, once per sign-in.
func identify(client: Client, cached: Identity?) async -> Result<Identity, SlackError> {
    if let cached, cached.user_id != nil, cached.team_id != nil { return .success(cached) }
    do {
        var me: Identity = try await client.postForm("auth.test", [:])
        me.team = clean(me.team ?? "", limit: Limit.nameCharacters)
        return .success(me)
    } catch {
        return .failure(error as? SlackError ?? .badResponse(method: "auth.test"))
    }
}

/// Asks once more if the cache is from before workspace names were kept. A name is never worth failing for.
func identifyNamed(client: Client, cached: Identity?) async -> Result<Identity, SlackError> {
    if cached?.team != nil { return await identify(client: client, cached: cached) }
    let asked = await identify(client: client, cached: nil)
    guard case .failure = asked, let cached else { return asked }
    return await identify(client: client, cached: cached)
}

// MARK: - Name resolution

struct Names: Sendable {
    var byID: [String: String] = [:]
    var error: SlackError?

    /// What to report. A limit on names is not a problem with what was read: IDs stand in for a while,
    /// and `Output.limits` still has it.
    var problem: SlackError? { error?.isRateLimited == true ? nil : error }
}

/// Best effort: unresolved users are simply absent from `byID`. An expired name beats none.
/// Without `lookUp`, only saved names are used.
func resolveNames(
    _ ids: Set<String>, client: Client, cache: inout Cache, maxAge: TimeInterval, refresh: Bool = false, lookUp: Bool = true
) async -> Names {
    var missing = ids.filter { cache.name($0, maxAge: maxAge) == nil }
    let error = missing.isEmpty || !lookUp ? nil : await fetchNames(&missing, client: client, cache: &cache, refresh: refresh)
    var names = Names(error: error)
    for id in ids {
        if let text = cache.people.names[id]?.text, !text.isEmpty { names.byID[id] = text }
    }
    return names
}

private func fetchNames(_ missing: inout Set<String>, client: Client, cache: inout Cache, refresh: Bool) async -> SlackError? {
    var limited: SlackError?
    if !refresh, missing.count > Limit.directoryThreshold {
        var cursor = ""
        directory: for _ in 0..<Limit.directoryPages where !missing.isEmpty {
            do {
                let page: UserPage = try await client.get("users.list", ["limit": "200", "cursor": cursor])
                // Keep everyone on the page: they are likely authors in the next conversation opened.
                for user in page.members {
                    missing.remove(user.id)
                    cache.remember(user.id, clean(user.label, limit: Limit.nameCharacters), photo: user.profile?.image_72 ?? "")
                }
                cursor = page.response_metadata?.next_cursor ?? ""
                if cursor.isEmpty { break }
            } catch {
                guard let error = error as? SlackError, error.isRateLimited else { return error as? SlackError }
                limited = error
                break directory
            }
        }
    }

    // Bounded fan-out: start a few lookups, add one as each finishes, stop on a real failure.
    var failure: SlackError?
    // Single lookups have their own quota. They cannot stand in for the whole directory, so only a few are made.
    var queue = missing.sorted().prefix(refresh || limited != nil ? Limit.refreshLookups : Limit.userLookups)[...]
    if queue.count == missing.count { limited = nil }
    await withTaskGroup(of: (String, Result<User?, SlackError>).self) { group in
        func startNext() {
            guard let id = queue.popFirst() else { return }
            group.addTask { (id, await lookUp(id, client: client)) }
        }
        for _ in 0..<Limit.concurrentLookups { startNext() }
        while let (id, result) = await group.next() {
            switch result {
            case .success(let user):
                cache.remember(id, user.map { clean($0.label, limit: Limit.nameCharacters) } ?? "", photo: user?.profile?.image_72 ?? "")
                if failure == nil { startNext() }
            case .failure(let error):
                // Lookups run side by side, so a limit can arrive just before the news that the sign-in ended.
                if failure == nil || (error.isSignedOut && failure?.isSignedOut != true) { failure = error }
            }
        }
    }
    return failure ?? limited
}

func lookUp(_ id: String, client: Client) async -> Result<User?, SlackError> {
    do {
        let reply: UserReply = try await client.get("users.info", ["user": id])
        return .success(reply.user)
    } catch SlackError.api(_, let code, _) where ["user_not_found", "user_not_visible"].contains(code) {
        return .success(nil)
    } catch {
        return .failure(error as? SlackError ?? .badResponse(method: "users.info"))
    }
}

// MARK: - Commands

private extension Output {
    /// Keeps the first problem, except that an ended sign-in replaces any other: nothing else can be fixed before it.
    mutating func report(_ problem: SlackError?) {
        guard let problem, error.isEmpty || (problem.isSignedOut && errorCode != .signedOut) else { return }
        fail(problem)
    }
}

/// Identifies one person in one workspace, and stays the same across sign-ins. It is made only from
/// Slack's IDs, never from a token. Neither ID can contain the separator.
func accountKey(_ identity: Identity) -> String? {
    guard let team = identity.team_id, isSlackID(team, kinds: "TE"),
          let user = identity.user_id, isSlackID(user, kinds: "UW") else { return nil }
    return SHA256.hash(data: Data("\(team):\(user)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
}

/// Known names are good for a week, or for a day in a full list. A refresh looks up only a few.
func list(_ mode: ListMode = .full, client: Client, cache: Cache) async -> Output {
    // Opening a saved place should not wait for the workspace's name. A later refresh finds it.
    async let identity = mode == .resume ? identify(client: client, cached: cache.people.identity)
        : identifyNamed(client: client, cached: cache.people.identity)
    var cache = cache
    var output = Output()
    var conversations: [Conversation] = []
    var cursor = ""
    do {
        for _ in 0..<Limit.roomPages {
            let page: ConversationPage = try await client.get("users.conversations", [
                "types": "public_channel,private_channel,mpim,im",
                "exclude_archived": "true", "limit": "200", "cursor": cursor,
            ])
            conversations += page.channels
            cursor = page.response_metadata?.next_cursor ?? ""
            if cursor.isEmpty || conversations.count >= Limit.rooms { break }
        }
        if !cursor.isEmpty || conversations.count > Limit.rooms {
            // Older callers only look at `error`, and must not take this for every conversation.
            output.error = "room list truncated at \(min(conversations.count, Limit.rooms))"
            output.roomsTruncated = true
        }
    } catch {
        output.fail(error)
    }
    var seen = Set<String>()
    let valid = conversations.filter { isSlackID($0.id, kinds: "CDG") && seen.insert($0.id).inserted }
    if valid.count != conversations.count && output.error.isEmpty {
        // A partial or ambiguous list must not confirm a destination or remove other rooms.
        output.fail(SlackError.badResponse(method: "users.conversations"))
    }
    conversations = Array(valid.prefix(Limit.rooms))

    let people = Set(conversations.filter { $0.is_im == true }.compactMap(\.user))
    let names = await resolveNames(
        people, client: client, cache: &cache, maxAge: mode == .full ? Cache.day : 7 * Cache.day, refresh: mode == .refresh)
    // The rooms are complete without an account key, so failing to get one is reported only if the sign-in ended.
    let found = await identity
    if case .failure(let error) = found, error.isSignedOut { output.report(error) }
    if case .success(let me) = found, let key = accountKey(me) {
        output.account = key
        output.accountName = firstNonEmpty(me.team)
        output.slackTeam = me.team_id.flatMap { OAuth.isTeamID($0) ? $0 : nil }
        if cache.people.identity != me { cache.remember(me) }
    }
    cache.save()
    // A plain list promises names: someone may confirm where a message goes by them.
    output.report(mode == .full ? names.error : names.problem)
    // Callers take a truncated list for one that worked.
    if output.errorCode == .signedOut { output.roomsTruncated = nil }

    output.rooms = conversations.map { conversation in
        let isGroup = conversation.is_mpim == true
        let isDirect = conversation.is_im == true
        let name: String
        if isDirect {
            let person = conversation.user.map { names.byID[$0] ?? $0 } ?? conversation.id
            if let user = conversation.user, user == cache.people.identity?.user_id {
                name = clean(person, limit: Limit.nameCharacters - 6) + " (you)"
            } else {
                name = person
            }
        } else {
            let raw = firstNonEmpty(conversation.name) ?? conversation.id
            name = isGroup ? groupName(raw) : raw
        }
        return Room(id: conversation.id, name: clean(name, limit: Limit.nameCharacters), dm: isDirect || isGroup,
                    group: isGroup, user: conversation.user ?? "", recent: conversation.recent)
    }
    let known = mentionable(cache.people.names, first: people)
    if !known.isEmpty { output.people = known }
    let (channels, direct) = (output.rooms.filter { !$0.dm }, output.rooms.filter(\.dm))
    output.rooms = sortedByName(channels, name: \.name, id: \.id) + sortedByName(direct, name: \.name, id: \.id)
    return output
}

/// Finder order, then by ID. Copies each name into Foundation's own storage once, which compares faster.
func sortedByName<Item>(_ items: [Item], name: (Item) -> String, id: (Item) -> String) -> [Item] {
    items.map { (item: $0, name: NSMutableString(string: name($0)), id: id($0)) }
        .sorted { left, right in
            let order = left.name.localizedStandardCompare(right.name as String)
            return order == .orderedSame ? left.id < right.id : order == .orderedAscending
        }
        .map(\.item)
}

/// People whose names are already known, so offering them costs no requests. Direct message
/// partners always make the cut, then whoever was seen most recently.
func mentionable(_ names: [String: Cache.Name], first: Set<String>) -> [Person] {
    let known = names.filter { !$0.value.text.isEmpty && $0.key != "USLACKBOT" && isSlackID($0.key, kinds: "UW") }
        .map { (person: Person(id: $0.key, name: $0.value.text), fetched: $0.value.fetched, isFirst: first.contains($0.key)) }
    // Everyone fits in most workspaces, so there is nobody to choose between.
    let chosen = known.count <= Limit.people ? known[...] : known.sorted { left, right in
        if left.isFirst != right.isFirst { return left.isFirst }
        return left.fetched == right.fetched ? left.person.id < right.person.id : left.fetched > right.fetched
    }.prefix(Limit.people)
    return sortedByName(chosen.map(\.person), name: \.name, id: \.id)
}

/// "mpdm-ann--bob--cy-1" becomes "ann, bob, cy".
func groupName(_ raw: String) -> String {
    guard raw.hasPrefix("mpdm-") else { return raw }
    var name = raw.dropFirst("mpdm-".count)
    if let dash = name.lastIndex(of: "-"), name[dash...].dropFirst().allSatisfy(\.isNumber) { name = name[..<dash] }
    return name.replacingOccurrences(of: "--", with: ", ")
}

enum HistoryRange {
    case latest
    case before(String)
    case around(String)
}

func history(channel: String, range: HistoryRange = .latest, client: Client, cache: Cache) async -> Output {
    async let identity = identify(client: client, cached: cache.people.identity)
    var older: Older
    var newer: [RawMessage] = []
    switch range {
    case .latest:
        older = await olderMessages(channel: channel, want: Limit.messages, client: client)
    case .before(let ts):
        older = await olderMessages(channel: channel, latest: ts, want: Limit.messages, client: client)
    case .around(let ts):
        async let first = newerPage(channel: channel, from: ts, client: client)
        older = await olderMessages(
            channel: channel, latest: ts, inclusive: true, want: Limit.contextMessages + 1, client: client)
        do {
            newer = try await newerMessages(
                channel: channel, after: ts, neighbor: older.newestFirst.first?.ts, first: await first, client: client)
        } catch {
            if older.error.isEmpty { older.fail(error) }
        }
        // A reply is not in the history itself, which leaves one earlier message too many.
        if older.newestFirst.first?.ts != ts, older.newestFirst.count > Limit.contextMessages {
            older.newestFirst.removeLast()
            older.hasMore = older.hasMore == nil ? nil : true
        }
    }
    var output = await present(
        older.newestFirst.reversed() + newer, error: older.error, code: older.errorCode, identity: await identity, client: client, cache: cache)
    output.hasMore = older.hasMore
    return output
}

struct Older {
    var newestFirst: [RawMessage] = []
    var hasMore: Bool?  // nil after an error
    var error = ""
    var errorCode: ErrorCode?

    mutating func fail(_ failure: any Error) {
        error = describe(failure)
        errorCode = errorCodeOf(failure)
    }
}

/// Slack may return short pages, so this keeps going, up to a limit, until there are enough.
func olderMessages(
    channel: String, latest: String? = nil, inclusive: Bool = false, want: Int, client: Client
) async -> Older {
    var older = Older()
    var cursor = ""
    var pageLimit = want
    do {
        for _ in 0..<Limit.historyPages {
            var page: HistoryPage
            while true {
                let limit = String(min(pageLimit, want - older.newestFirst.count))
                do {
                    if let latest {
                        page = try await client.get("conversations.history", [
                            "channel": channel, "latest": latest, "inclusive": String(inclusive), "limit": limit, "cursor": cursor,
                        ])
                    } else {
                        page = try await client.get("conversations.history", ["channel": channel, "limit": limit, "cursor": cursor])
                    }
                    break
                } catch SlackError.tooLarge(let method) {
                    guard let smaller = SlackPageLimit.smaller(than: pageLimit) else {
                        throw SlackError.tooLarge(method: method)
                    }
                    pageLimit = smaller
                }
            }
            if let latest {
                older.newestFirst += page.messages.filter { message in
                    guard let ts = message.ts, isTimestamp(ts) else { return false }
                    return isEarlier(ts, latest) || (inclusive && ts == latest)
                }
            } else {
                older.newestFirst += page.messages
            }
            cursor = page.cursor
            older.hasMore = page.isPartial
            if cursor.isEmpty || older.newestFirst.count >= want { break }
        }
    } catch {
        older.fail(error)
        older.hasMore = nil
    }
    if older.newestFirst.count > want {
        older.newestFirst.removeSubrange(want...)
        if older.hasMore != nil { older.hasMore = true }
    }
    return older
}

/// Messages from `ts` on, including the message at `ts` itself.
private func newerPage(
    channel: String, from ts: String, to latest: String? = nil, client: Client
) async -> Result<HistoryPage, SlackError> {
    var size = latest != nil ? 200 : Limit.contextMessages + 1
    do {
        while true {
            do {
                if let latest {
                    return .success(try await client.get("conversations.history", [
                        "channel": channel, "oldest": ts, "latest": latest, "inclusive": "true", "limit": String(size),
                    ]))
                }
                return .success(try await client.get("conversations.history", [
                    "channel": channel, "oldest": ts, "inclusive": "true", "limit": String(size),
                ]))
            } catch SlackError.tooLarge(let method) {
                guard let smaller = SlackPageLimit.smaller(than: size) else {
                    throw SlackError.tooLarge(method: method)
                }
                size = smaller
            }
        }
    } catch {
        return .failure(error as? SlackError ?? .badResponse(method: "conversations.history"))
    }
}

/// The messages right after `ts`, oldest first. Slack's documentation is unclear on whether a partial page
/// holds the messages nearest to `oldest` or the newest of all. Asking for the starting message too settles it:
/// if it comes back, nothing was skipped. `neighbor` is the last message before `ts`, for when `ts` is a reply.
private func newerMessages(
    channel: String, after ts: String, neighbor: String?, first: Result<HistoryPage, SlackError>, client: Client
) async throws -> [RawMessage] {
    var found: [String: RawMessage] = [:]
    func add(_ page: HistoryPage) {
        for message in page.messages {
            if let time = message.ts, isTimestamp(time), isEarlier(ts, time) { found[time] = message }
        }
    }
    func nearest() -> [RawMessage] {
        found.sorted { isEarlier($0.key, $1.key) }.prefix(Limit.contextMessages).map(\.value)
    }

    var start = ts
    var page = try first.get()
    for attempt in 0..<Limit.historyPages {
        if !page.isPartial || page.messages.contains(where: { $0.ts == start }) {
            add(page)
            let newest = found.keys.max(by: isEarlier)
            guard page.isPartial, found.count < Limit.contextMessages, let newest, newest != start else { return nearest() }
            start = newest
        } else if attempt == 0, let neighbor, neighbor != ts {
            start = neighbor
        } else {
            break
        }
        if attempt + 1 < Limit.historyPages { page = try await newerPage(channel: channel, from: start, client: client).get() }
    }
    if !found.isEmpty { return nearest() }

    // Otherwise a window that fits in one page is certain to be complete.
    for seconds: UInt64 in [86_400, 3_600] {
        let page = try await newerPage(channel: channel, from: ts, to: later(ts, by: seconds), client: client).get()
        guard !page.isPartial else { continue }
        add(page)
        return nearest()
    }
    throw SlackError.usage("newer messages could not be loaded")
}

/// Slack pages replies from the oldest. A later pass can start at the last reply we saw,
/// inclusively, even if Slack's short-lived cursor expired while waiting for a quota.
func replies(channel: String, thread: String, from: String? = nil, client: Client, cache: Cache) async -> Output {
    async let identity = identify(client: client, cached: cache.people.identity)
    var problem = ""
    var code: ErrorCode?
    var byTime: [String: RawMessage] = [:]  // Slack may repeat the root on every page
    var cursor = ""
    var cursors = Set<String>()
    var incomplete = false
    var size = SlackPageLimit.steps[0]
    do {
        for _ in 0..<Limit.replyPages {
            var page: HistoryPage
            while true {
                var query: KeyValuePairs = ["channel": channel, "ts": thread, "limit": String(size), "cursor": cursor]
                if let from {
                    query = ["channel": channel, "ts": thread, "limit": String(size), "cursor": cursor, "oldest": from, "inclusive": "true"]
                }
                do {
                    page = try await client.get("conversations.replies", query)
                    break
                } catch SlackError.tooLarge(let method) {
                    guard let smaller = SlackPageLimit.smaller(than: size) else {
                        throw SlackError.tooLarge(method: method)
                    }
                    size = smaller
                }
            }
            for message in page.messages {
                guard let ts = message.ts, isTimestamp(ts) else { continue }
                if ts != thread, let from, isEarlier(ts, from) { continue }
                byTime[ts] = message
            }
            // Keep only what can reach the screen. Pages may overlap, or omit the parent.
            if byTime.count > Limit.replies {
                let times = byTime.keys.filter { $0 != thread }.sorted(by: isEarlier)
                for ts in times.dropLast(Limit.replies - 1) { byTime[ts] = nil }
            }
            incomplete = page.isPartial
            cursor = page.cursor
            if cursor.isEmpty {
                if page.has_more == true { problem = "Slack didn’t return the newest replies. Try again later." }
                break
            }
            if !cursors.insert(cursor).inserted { break }
        }
        if !cursor.isEmpty { problem = "Catching up on newer replies." }
    } catch {
        problem = describe(error)
        code = errorCodeOf(error)
    }
    let messages = byTime.sorted { isEarlier($0.key, $1.key) }.map(\.value)
    var output = await present(messages, error: problem, code: code, identity: await identity, client: client, cache: cache)
    if incomplete { output.hasMore = true }
    return output
}

/// Turns Slack's messages into output, resolving names and what concerns the signed-in user.
func present(
    _ messages: [RawMessage], error: String, code: ErrorCode? = nil, identity: Result<Identity, SlackError>, client: Client, cache: Cache,
    lookUpNames: Bool = true
) async -> Output {
    var output = Output(error: error, errorCode: code)
    var cache = cache
    var me: String?
    switch identity {
    case .success(let identity):
        me = identity.user_id
        if cache.people.identity?.user_id != me { cache.remember(identity) }
    case .failure(let error):
        output.report(error)
    }

    var people = Set<String>()
    for message in messages {
        if let user = message.user { people.insert(user) }
        people.formUnion(mentionedUsers(in: message.text ?? ""))
    }
    let names = await resolveNames(people, client: client, cache: &cache, maxAge: 7 * Cache.day, lookUp: lookUpNames)
    cache.save()
    output.report(names.problem)
    // Blocks and forwarded messages name more people. They get names already saved, but cost no requests.
    let known = cache.people.names.compactMapValues { firstNonEmpty($0.text) }

    let glyphs = glyphs(for: Set(messages.flatMap { $0.reactions ?? [] }.compactMap(\.name)), cache: cache)
    let clock = Clock()
    output.messages = messages.map { message in
        let author = firstNonEmpty(
            message.username, message.user.flatMap { names.byID[$0] }, message.bot_profile?.name,
            message.user, message.bot_id) ?? "unknown"
        let ts = message.ts.flatMap { isTimestamp($0) ? $0 : nil } ?? ""
        let local = Double(ts).map { clock.read(Date(timeIntervalSince1970: $0)) }
        let reactions = (message.reactions ?? []).compactMap { reaction in
            firstNonEmpty(reaction.name).map { name in
                Reaction(
                    name: clean(name, limit: Limit.nameCharacters), count: UInt(max(0, reaction.count ?? 0)),
                    glyph: glyphs[name] ?? "", mine: me.map { reaction.users?.contains($0) ?? false } ?? false)
            }
        }
        let text = body(of: message, names: known)
        let formatted = slackDisplay(message, text: text, names: known)
        let mine = me != nil && message.user == me
        let mentioned = me.map { mentions($0, in: message) } ?? false
        let personal = mentioned && !mine && me.map { mentions($0, in: message, personal: true) } == true
        let edit: (links: [Link], loss: String?) = mine ? editing(message, shown: text, names: known) : ([], nil)
        return Message(
            author: clean(author, limit: Limit.nameCharacters), time: local?.time ?? "",
            text: text, reactions: reactions,
            replies: UInt(max(0, message.reply_count ?? 0)),
            ts: ts, thread: message.thread_ts.flatMap { isTimestamp($0) ? $0 : nil } ?? ts,
            mine: mine,
            mentioned: mentioned,
            user: message.user ?? "", files: slackFileInfo(message.files),
            participating: me.map { message.reply_users?.contains($0) == true } ?? false,
            date: local?.date ?? "",
            links: edit.links.isEmpty ? nil : edit.links, editing: edit.loss,
            edited: firstNonEmpty(message.edited?.ts) == nil ? nil : true,
            formatted: formatted == text ? nil : formatted, notice: message.isNotice ? true : nil,
            broadcast: message.subtype == "thread_broadcast" && message.thread_ts != ts &&
                message.thread_ts.map(isTimestamp) == true ? true : nil,
            personal: personal ? true : nil)
    }
    return output
}

/// Runs a request that changes something in Slack. `done` lists errors that mean it was already so.
func change(_ warning: String, done: Set<String> = [], _ request: () async throws -> Void) async -> Output {
    do {
        try await request()
        return Output()
    } catch SlackError.api(_, let code, _) where done.contains(code) {
        return Output()
    } catch {
        let ambiguous = (error as? SlackError)?.isAmbiguous ?? false
        return Output(failure: error, suffix: ambiguous ? "; \(warning), check before retrying" : "")
    }
}

/// `text` has already passed outgoing()'s explicit mention allowlist. Only
/// choose Slack's separate Markdown field for unambiguous, untagged posts.
/// Keep raw tables outside that parser; Splack sends safe tables as code.
func slackPost(channel: String, thread: String?, text: String) -> PostBody {
    let source = unescapeMarkup(text)
    guard ChatFormatting.usesMarkdown(source) else { return PostBody(channel: channel, text: text, thread_ts: thread) }
    if source.unicodeScalars.count <= 12_000, !source.utf8.contains(60), !source.utf8.contains(64),
       !source.contains("&#"), !source.localizedCaseInsensitiveContains("&lt;"),
       !ChatFormatting.hasBarePipe(source) {
        return PostBody(channel: channel, thread_ts: thread, markdown_text: source)
    }
    return PostBody(channel: channel, text: ChatFormatting.chat(text), thread_ts: thread)
}

func send(channel: String, thread: String? = nil, broadcast: Bool = false, text: String, client: Client) async -> Output {
    var receipt: Receipt?
    var output = await change("message may have been sent") {
        var body = slackPost(channel: channel, thread: thread, text: text)
        if thread != nil && broadcast { body.reply_broadcast = true }
        let posted: Posted = try await client.postJSON("chat.postMessage", body)
        receipt = posted.receipt(in: channel, thread: thread)
    }
    output.sent = receipt
    return output
}

func edit(channel: String, ts: String, text: String, client: Client) async -> Output {
    await change("message may have been edited") {
        try await client.post("chat.update", PostBody(channel: channel, text: text, ts: ts))
    }
}

func delete(channel: String, ts: String, client: Client) async -> Output {
    await change("message may have been deleted") {
        try await client.post("chat.delete", PostBody(channel: channel, ts: ts))
    }
}

func react(channel: String, ts: String, name: String, add: Bool, client: Client) async -> Output {
    await change("reaction may have changed", done: [add ? "already_reacted" : "no_reaction"]) {
        try await client.post(
            add ? "reactions.add" : "reactions.remove", ReactionBody(channel: channel, timestamp: ts, name: name))
    }
}

/// Standard and workspace emoji. Falls back to the last saved list, then to the built-in table.
func listEmoji(client: Client, cache: Cache) async -> Output {
    let saved = cache.emoji()
    if let saved, (0..<3_600).contains(-saved.fetched.timeIntervalSinceNow) { return Output(emoji: saved.emoji) }
    do {
        let reply: EmojiReply = try await client.get("emoji.list", ["include_categories": "true"])
        let emoji = mergeEmoji(reply)
        cache.save(Cache.EmojiSet(emoji: emoji, fetched: Date()))
        return Output(emoji: emoji)
    } catch {
        var output = Output(failure: error)
        output.emoji = saved?.emoji ?? mergeEmoji(EmojiReply())
        return output
    }
}

@MainActor
func openSlackHuddle(team: String, channel: String) async -> Bool {
    let workspace = NSWorkspace.shared
    guard let app = workspace.urlForApplication(withBundleIdentifier: "com.tinyspeck.slackmacgap"),
          let link = URL(string: "slack://join-huddle?team=\(team)&id=\(channel)") else { return false }
    do {
        _ = try await workspace.open([link], withApplicationAt: app, configuration: .init())
        return true
    } catch {
        return false
    }
}

func openHuddle(channel: String, client: Client, cache: Cache, browserOnly: Bool) async throws {
    let identity = try await identify(client: client, cached: cache.people.identity).get()
    guard let team = identity.team_id, isSlackID(team, kinds: "TE"),
          let url = URL(string: "https://app.slack.com/huddle/\(team)/\(channel)") else {
        throw SlackError.badResponse(method: "auth.test")
    }
    if !browserOnly, await openSlackHuddle(team: team, channel: channel) { return }
    guard await openInBrowser(url) else { throw SlackError.usage("cannot open the browser") }
}

func readInput() throws -> String {
    var data = Data()
    do {
        while data.count <= Limit.sendBytes,
              let chunk = try FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
            data.append(chunk)
        }
    } catch {
        throw SlackError.usage("cannot read message from stdin")
    }
    guard data.count <= Limit.sendBytes else { throw SlackError.usage("message too long") }
    guard let text = String(data: data, encoding: .utf8) else { throw SlackError.usage("message is not valid UTF-8") }
    return text
}

func readMessage(limit: Int = Limit.sendCharacters, mentions: [String] = [], optional: Bool = false) throws -> String {
    let text = try readInput()
    guard text.contains(where: { !$0.isWhitespace }) else {
        guard optional, mentions.isEmpty else { throw SlackError.usage("message is empty") }
        return ""
    }
    let escaped = try outgoing(text, mentions: mentions)
    guard escaped.unicodeScalars.count <= limit else { throw SlackError.usage("message too long") }
    return escaped
}

// MARK: - Emoji

enum StandardEmoji {
    /// Splits bytes, not characters: a skin tone would merge with the space before it.
    static let entries: [(glyph: String, names: [String])] = table.utf8
        .split { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\n") }
        .compactMap { entry in
            guard let equals = entry.lastIndex(of: UInt8(ascii: "=")) else { return nil }
            let names = entry[entry.index(after: equals)...].split(separator: UInt8(ascii: ","))
            return (String(decoding: entry[..<equals], as: UTF8.self), names.map { String(decoding: $0, as: UTF8.self) })
        }
    static let glyphs = Dictionary(
        entries.flatMap { entry in entry.names.map { ($0, entry.glyph) } }, uniquingKeysWith: { first, _ in first })
    static let names = Dictionary(
        entries.map { (withoutVariation($0.glyph), $0.names[0]) }, uniquingKeysWith: { first, _ in first })

    /// U+FE0F only asks for color, and keyboards include it inconsistently.
    static func withoutVariation(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value != 0xFE0F }))
    }

    /// Accepts "thumbsup" and "thumbsup::skin-tone-2".
    static func glyph(_ name: String) -> String? {
        if let glyph = glyphs[name] { return glyph }
        let parts = name.components(separatedBy: "::")
        guard parts.count == 2, let base = glyphs[parts[0]], let tone = glyphs[parts[1]],
              parts[1].hasPrefix("skin-tone-"), let first = base.unicodeScalars.first else { return nil }
        // The tone follows the first scalar and replaces its variation selector.
        let rest = base.unicodeScalars.dropFirst().drop { $0.value == 0xFE0F }
        return String(first) + tone + String(String.UnicodeScalarView(rest))
    }
}

/// Turns an emoji, "name" or ":name:" into the name Slack expects. Workspace emoji pass through by name.
func reactionName(_ input: String) -> String? {
    var plain = String.UnicodeScalarView()
    var tones = Set<UInt32>()
    for scalar in StandardEmoji.withoutVariation(input).unicodeScalars {
        if (0x1F3FB...0x1F3FF).contains(scalar.value) { tones.insert(scalar.value) } else { plain.append(scalar) }
    }
    if tones.count <= 1, let name = StandardEmoji.names[String(plain)] {
        return name + (tones.first.map { "::skin-tone-\($0 - 0x1F3FB + 2)" } ?? "")
    }

    var name = input[...]
    if name.count > 2, name.hasPrefix(":"), name.hasSuffix(":") { name = name.dropFirst().dropLast() }
    var base = name
    if let tone = name.range(of: "::skin-tone-") {
        guard ["2", "3", "4", "5", "6"].contains(name[tone.upperBound...]) else { return nil }
        base = name[..<tone.lowerBound]
    }
    guard !base.isEmpty, base.count <= 100, base.unicodeScalars.allSatisfy(emojiNameCharacters.contains) else { return nil }
    return String(name)
}

/// Unicode for reaction names. Only a workspace alias needs the saved emoji list; this never uses the network.
func glyphs(for names: Set<String>, cache: Cache) -> [String: String] {
    var result: [String: String] = [:]
    for name in names { result[name] = StandardEmoji.glyph(name) }
    guard result.count < names.count, let saved = cache.emoji() else { return result }
    for emoji in saved.emoji where !emoji.glyph.isEmpty && names.contains(emoji.name) {
        if result[emoji.name] == nil { result[emoji.name] = emoji.glyph }
    }
    return result
}

/// Slack's standard names in picker order, other standard aliases, then workspace emoji by name.
/// Slack sends names without Unicode, so glyphs come from the built-in table.
func mergeEmoji(_ reply: EmojiReply) -> [Emoji] {
    var result: [Emoji] = []
    var seen = Set<String>()
    func add(_ name: String, glyph: String, url: String = "") {
        guard name.count <= Limit.nameCharacters, seen.insert(name).inserted else { return }
        result.append(Emoji(name: clean(name, limit: Limit.nameCharacters), glyph: glyph, url: url))
    }
    let custom = reply.emoji ?? [:]
    for name in (reply.categories ?? []).flatMap({ $0.emoji_names ?? [] }) where custom[name] == nil {
        add(name, glyph: StandardEmoji.glyph(name) ?? "")
    }
    for entry in StandardEmoji.entries {
        for name in entry.names where custom[name] == nil { add(name, glyph: entry.glyph) }
    }
    for name in custom.keys.sorted() {
        // Follow aliases a few steps, so a loop cannot hang us.
        var target = name
        for _ in 0..<8 {
            guard let value = custom[target], value.hasPrefix("alias:") else { break }
            target = String(value.dropFirst("alias:".count))
        }
        if let url = custom[target] {
            add(name, glyph: "", url: url.hasPrefix("https://") ? clean(url, limit: 2_000) : "")
        } else {
            add(name, glyph: StandardEmoji.glyph(target) ?? "")
        }
    }
    return result
}

/// Slack's names for Unicode emoji, from https://github.com/iamcal/emoji-data v16.0.0.
/// The MIT License (MIT). Copyright (c) 2013 Cal Henderson.
/// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
/// documentation files (the "Software"), to deal in the Software without restriction, including without limitation
/// the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and
/// to permit persons to whom the Software is furnished to do so, subject to the following conditions: The above
/// copyright notice and this permission notice shall be included in all copies or substantial portions of the
/// Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT
/// LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
/// SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
/// OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
/// DEALINGS IN THE SOFTWARE.
extension StandardEmoji {
    static let table = """
    😀=grinning 😃=smiley 😄=smile 😁=grin 😆=laughing,satisfied 😅=sweat_smile 🤣=rolling_on_the_floor_laughing 😂=joy
    🙂=slightly_smiling_face 🙃=upside_down_face 🫠=melting_face 😉=wink 😊=blush 😇=innocent 🥰=smiling_face_with_3_hearts
    😍=heart_eyes 🤩=star-struck,grinning_face_with_star_eyes 😘=kissing_heart 😗=kissing ☺️=relaxed
    😚=kissing_closed_eyes 😙=kissing_smiling_eyes 🥲=smiling_face_with_tear 😋=yum 😛=stuck_out_tongue
    😜=stuck_out_tongue_winking_eye 🤪=zany_face,grinning_face_with_one_large_and_one_small_eye
    😝=stuck_out_tongue_closed_eyes 🤑=money_mouth_face 🤗=hugging_face
    🤭=face_with_hand_over_mouth,smiling_face_with_smiling_eyes_and_hand_covering_mouth
    🫢=face_with_open_eyes_and_hand_over_mouth 🫣=face_with_peeking_eye
    🤫=shushing_face,face_with_finger_covering_closed_lips 🤔=thinking_face 🫡=saluting_face 🤐=zipper_mouth_face
    🤨=face_with_raised_eyebrow,face_with_one_eyebrow_raised 😐=neutral_face 😑=expressionless 😶=no_mouth
    🫥=dotted_line_face 😶‍🌫️=face_in_clouds 😏=smirk 😒=unamused 🙄=face_with_rolling_eyes 😬=grimacing 😮‍💨=face_exhaling
    🤥=lying_face 🫨=shaking_face 🙂‍↔️=head_shaking_horizontally 🙂‍↕️=head_shaking_vertically 😌=relieved 😔=pensive
    😪=sleepy 🤤=drooling_face 😴=sleeping 🫩=face_with_bags_under_eyes 😷=mask 🤒=face_with_thermometer
    🤕=face_with_head_bandage 🤢=nauseated_face 🤮=face_vomiting,face_with_open_mouth_vomiting 🤧=sneezing_face
    🥵=hot_face 🥶=cold_face 🥴=woozy_face 😵=dizzy_face 😵‍💫=face_with_spiral_eyes
    🤯=exploding_head,shocked_face_with_exploding_head 🤠=face_with_cowboy_hat 🥳=partying_face 🥸=disguised_face
    😎=sunglasses 🤓=nerd_face 🧐=face_with_monocle 😕=confused 🫤=face_with_diagonal_mouth 😟=worried
    🙁=slightly_frowning_face ☹️=white_frowning_face 😮=open_mouth 😯=hushed 😲=astonished 😳=flushed 🥺=pleading_face
    🥹=face_holding_back_tears 😦=frowning 😧=anguished 😨=fearful 😰=cold_sweat 😥=disappointed_relieved 😢=cry 😭=sob
    😱=scream 😖=confounded 😣=persevere 😞=disappointed 😓=sweat 😩=weary 😫=tired_face 🥱=yawning_face 😤=triumph 😡=rage
    😠=angry 🤬=face_with_symbols_on_mouth,serious_face_with_symbols_covering_mouth 😈=smiling_imp 👿=imp 💀=skull
    ☠️=skull_and_crossbones 💩=hankey,poop,shit 🤡=clown_face 👹=japanese_ogre 👺=japanese_goblin 👻=ghost 👽=alien
    👾=space_invader 🤖=robot_face 😺=smiley_cat 😸=smile_cat 😹=joy_cat 😻=heart_eyes_cat 😼=smirk_cat 😽=kissing_cat
    🙀=scream_cat 😿=crying_cat_face 😾=pouting_cat 🙈=see_no_evil 🙉=hear_no_evil 🙊=speak_no_evil 💌=love_letter 💘=cupid
    💝=gift_heart 💖=sparkling_heart 💗=heartpulse 💓=heartbeat 💞=revolving_hearts 💕=two_hearts 💟=heart_decoration
    ❣️=heavy_heart_exclamation_mark_ornament 💔=broken_heart ❤️‍🔥=heart_on_fire ❤️‍🩹=mending_heart ❤️=heart
    🩷=pink_heart 🧡=orange_heart 💛=yellow_heart 💚=green_heart 💙=blue_heart 🩵=light_blue_heart 💜=purple_heart
    🤎=brown_heart 🖤=black_heart 🩶=grey_heart 🤍=white_heart 💋=kiss 💯=100 💢=anger 💥=boom,collision 💫=dizzy
    💦=sweat_drops 💨=dash 🕳️=hole 💬=speech_balloon 👁️‍🗨️=eye-in-speech-bubble 🗨️=left_speech_bubble
    🗯️=right_anger_bubble 💭=thought_balloon 💤=zzz 👋=wave 🤚=raised_back_of_hand 🖐️=raised_hand_with_fingers_splayed
    ✋=hand,raised_hand 🖖=spock-hand 🫱=rightwards_hand 🫲=leftwards_hand 🫳=palm_down_hand 🫴=palm_up_hand
    🫷=leftwards_pushing_hand 🫸=rightwards_pushing_hand 👌=ok_hand 🤌=pinched_fingers 🤏=pinching_hand ✌️=v
    🤞=crossed_fingers,hand_with_index_and_middle_fingers_crossed 🫰=hand_with_index_finger_and_thumb_crossed
    🤟=i_love_you_hand_sign 🤘=the_horns,sign_of_the_horns 🤙=call_me_hand 👈=point_left 👉=point_right 👆=point_up_2
    🖕=middle_finger,reversed_hand_with_middle_finger_extended 👇=point_down ☝️=point_up 🫵=index_pointing_at_the_viewer
    👍=+1,thumbsup 👎=-1,thumbsdown ✊=fist 👊=facepunch,punch 🤛=left-facing_fist 🤜=right-facing_fist 👏=clap
    🙌=raised_hands 🫶=heart_hands 👐=open_hands 🤲=palms_up_together 🤝=handshake 🙏=pray ✍️=writing_hand 💅=nail_care
    🤳=selfie 💪=muscle 🦾=mechanical_arm 🦿=mechanical_leg 🦵=leg 🦶=foot 👂=ear 🦻=ear_with_hearing_aid 👃=nose 🧠=brain
    🫀=anatomical_heart 🫁=lungs 🦷=tooth 🦴=bone 👀=eyes 👁️=eye 👅=tongue 👄=lips 🫦=biting_lip 👶=baby 🧒=child 👦=boy 👧=girl
    🧑=adult 👱=person_with_blond_hair 👨=man 🧔=bearded_person 🧔‍♂️=man_with_beard 🧔‍♀️=woman_with_beard
    👨‍🦰=red_haired_man 👨‍🦱=curly_haired_man 👨‍🦳=white_haired_man 👨‍🦲=bald_man 👩=woman 👩‍🦰=red_haired_woman
    🧑‍🦰=red_haired_person 👩‍🦱=curly_haired_woman 🧑‍🦱=curly_haired_person 👩‍🦳=white_haired_woman
    🧑‍🦳=white_haired_person 👩‍🦲=bald_woman 🧑‍🦲=bald_person 👱‍♀️=blond-haired-woman 👱‍♂️=blond-haired-man
    🧓=older_adult 👴=older_man 👵=older_woman 🙍=person_frowning 🙍‍♂️=man-frowning 🙍‍♀️=woman-frowning
    🙎=person_with_pouting_face 🙎‍♂️=man-pouting 🙎‍♀️=woman-pouting 🙅=no_good 🙅‍♂️=man-gesturing-no
    🙅‍♀️=woman-gesturing-no 🙆=ok_woman 🙆‍♂️=man-gesturing-ok 🙆‍♀️=woman-gesturing-ok 💁=information_desk_person
    💁‍♂️=man-tipping-hand 💁‍♀️=woman-tipping-hand 🙋=raising_hand 🙋‍♂️=man-raising-hand 🙋‍♀️=woman-raising-hand
    🧏=deaf_person 🧏‍♂️=deaf_man 🧏‍♀️=deaf_woman 🙇=bow 🙇‍♂️=man-bowing 🙇‍♀️=woman-bowing 🤦=face_palm
    🤦‍♂️=man-facepalming 🤦‍♀️=woman-facepalming 🤷=shrug 🤷‍♂️=man-shrugging 🤷‍♀️=woman-shrugging 🧑‍⚕️=health_worker
    👨‍⚕️=male-doctor 👩‍⚕️=female-doctor 🧑‍🎓=student 👨‍🎓=male-student 👩‍🎓=female-student 🧑‍🏫=teacher 👨‍🏫=male-teacher
    👩‍🏫=female-teacher 🧑‍⚖️=judge 👨‍⚖️=male-judge 👩‍⚖️=female-judge 🧑‍🌾=farmer 👨‍🌾=male-farmer 👩‍🌾=female-farmer
    🧑‍🍳=cook 👨‍🍳=male-cook 👩‍🍳=female-cook 🧑‍🔧=mechanic 👨‍🔧=male-mechanic 👩‍🔧=female-mechanic 🧑‍🏭=factory_worker
    👨‍🏭=male-factory-worker 👩‍🏭=female-factory-worker 🧑‍💼=office_worker 👨‍💼=male-office-worker
    👩‍💼=female-office-worker 🧑‍🔬=scientist 👨‍🔬=male-scientist 👩‍🔬=female-scientist 🧑‍💻=technologist
    👨‍💻=male-technologist 👩‍💻=female-technologist 🧑‍🎤=singer 👨‍🎤=male-singer 👩‍🎤=female-singer 🧑‍🎨=artist
    👨‍🎨=male-artist 👩‍🎨=female-artist 🧑‍✈️=pilot 👨‍✈️=male-pilot 👩‍✈️=female-pilot 🧑‍🚀=astronaut 👨‍🚀=male-astronaut
    👩‍🚀=female-astronaut 🧑‍🚒=firefighter 👨‍🚒=male-firefighter 👩‍🚒=female-firefighter 👮=cop 👮‍♂️=male-police-officer
    👮‍♀️=female-police-officer 🕵️=sleuth_or_spy 🕵️‍♂️=male-detective 🕵️‍♀️=female-detective 💂=guardsman
    💂‍♂️=male-guard 💂‍♀️=female-guard 🥷=ninja 👷=construction_worker 👷‍♂️=male-construction-worker
    👷‍♀️=female-construction-worker 🫅=person_with_crown 🤴=prince 👸=princess 👳=man_with_turban 👳‍♂️=man-wearing-turban
    👳‍♀️=woman-wearing-turban 👲=man_with_gua_pi_mao 🧕=person_with_headscarf 🤵=person_in_tuxedo 🤵‍♂️=man_in_tuxedo
    🤵‍♀️=woman_in_tuxedo 👰=bride_with_veil 👰‍♂️=man_with_veil 👰‍♀️=woman_with_veil 🤰=pregnant_woman 🫃=pregnant_man
    🫄=pregnant_person 🤱=breast-feeding 👩‍🍼=woman_feeding_baby 👨‍🍼=man_feeding_baby 🧑‍🍼=person_feeding_baby 👼=angel
    🎅=santa 🤶=mrs_claus,mother_christmas 🧑‍🎄=mx_claus 🦸=superhero 🦸‍♂️=male_superhero 🦸‍♀️=female_superhero
    🦹=supervillain 🦹‍♂️=male_supervillain 🦹‍♀️=female_supervillain 🧙=mage 🧙‍♂️=male_mage 🧙‍♀️=female_mage 🧚=fairy
    🧚‍♂️=male_fairy 🧚‍♀️=female_fairy 🧛=vampire 🧛‍♂️=male_vampire 🧛‍♀️=female_vampire 🧜=merperson 🧜‍♂️=merman
    🧜‍♀️=mermaid 🧝=elf 🧝‍♂️=male_elf 🧝‍♀️=female_elf 🧞=genie 🧞‍♂️=male_genie 🧞‍♀️=female_genie 🧟=zombie
    🧟‍♂️=male_zombie 🧟‍♀️=female_zombie 🧌=troll 💆=massage 💆‍♂️=man-getting-massage 💆‍♀️=woman-getting-massage
    💇=haircut 💇‍♂️=man-getting-haircut 💇‍♀️=woman-getting-haircut 🚶=walking 🚶‍♂️=man-walking 🚶‍♀️=woman-walking
    🚶‍➡️=person_walking_facing_right 🚶‍♀️‍➡️=woman_walking_facing_right 🚶‍♂️‍➡️=man_walking_facing_right
    🧍=standing_person 🧍‍♂️=man_standing 🧍‍♀️=woman_standing 🧎=kneeling_person 🧎‍♂️=man_kneeling 🧎‍♀️=woman_kneeling
    🧎‍➡️=person_kneeling_facing_right 🧎‍♀️‍➡️=woman_kneeling_facing_right 🧎‍♂️‍➡️=man_kneeling_facing_right
    🧑‍🦯=person_with_probing_cane 🧑‍🦯‍➡️=person_with_white_cane_facing_right 👨‍🦯=man_with_probing_cane
    👨‍🦯‍➡️=man_with_white_cane_facing_right 👩‍🦯=woman_with_probing_cane 👩‍🦯‍➡️=woman_with_white_cane_facing_right
    🧑‍🦼=person_in_motorized_wheelchair 🧑‍🦼‍➡️=person_in_motorized_wheelchair_facing_right
    👨‍🦼=man_in_motorized_wheelchair 👨‍🦼‍➡️=man_in_motorized_wheelchair_facing_right 👩‍🦼=woman_in_motorized_wheelchair
    👩‍🦼‍➡️=woman_in_motorized_wheelchair_facing_right 🧑‍🦽=person_in_manual_wheelchair
    🧑‍🦽‍➡️=person_in_manual_wheelchair_facing_right 👨‍🦽=man_in_manual_wheelchair
    👨‍🦽‍➡️=man_in_manual_wheelchair_facing_right 👩‍🦽=woman_in_manual_wheelchair
    👩‍🦽‍➡️=woman_in_manual_wheelchair_facing_right 🏃=runner,running 🏃‍♂️=man-running 🏃‍♀️=woman-running
    🏃‍➡️=person_running_facing_right 🏃‍♀️‍➡️=woman_running_facing_right 🏃‍♂️‍➡️=man_running_facing_right 💃=dancer
    🕺=man_dancing 🕴️=man_in_business_suit_levitating 👯=dancers
    👯‍♂️=men-with-bunny-ears-partying,man-with-bunny-ears-partying
    👯‍♀️=women-with-bunny-ears-partying,woman-with-bunny-ears-partying 🧖=person_in_steamy_room
    🧖‍♂️=man_in_steamy_room 🧖‍♀️=woman_in_steamy_room 🧗=person_climbing 🧗‍♂️=man_climbing 🧗‍♀️=woman_climbing
    🤺=fencer 🏇=horse_racing ⛷️=skier 🏂=snowboarder 🏌️=golfer 🏌️‍♂️=man-golfing 🏌️‍♀️=woman-golfing 🏄=surfer
    🏄‍♂️=man-surfing 🏄‍♀️=woman-surfing 🚣=rowboat 🚣‍♂️=man-rowing-boat 🚣‍♀️=woman-rowing-boat 🏊=swimmer
    🏊‍♂️=man-swimming 🏊‍♀️=woman-swimming ⛹️=person_with_ball ⛹️‍♂️=man-bouncing-ball ⛹️‍♀️=woman-bouncing-ball
    🏋️=weight_lifter 🏋️‍♂️=man-lifting-weights 🏋️‍♀️=woman-lifting-weights 🚴=bicyclist 🚴‍♂️=man-biking
    🚴‍♀️=woman-biking 🚵=mountain_bicyclist 🚵‍♂️=man-mountain-biking 🚵‍♀️=woman-mountain-biking
    🤸=person_doing_cartwheel 🤸‍♂️=man-cartwheeling 🤸‍♀️=woman-cartwheeling 🤼=wrestlers 🤼‍♂️=man-wrestling
    🤼‍♀️=woman-wrestling 🤽=water_polo 🤽‍♂️=man-playing-water-polo 🤽‍♀️=woman-playing-water-polo 🤾=handball
    🤾‍♂️=man-playing-handball 🤾‍♀️=woman-playing-handball 🤹=juggling 🤹‍♂️=man-juggling 🤹‍♀️=woman-juggling
    🧘=person_in_lotus_position 🧘‍♂️=man_in_lotus_position 🧘‍♀️=woman_in_lotus_position 🛀=bath
    🛌=sleeping_accommodation 🧑‍🤝‍🧑=people_holding_hands 👭=two_women_holding_hands,women_holding_hands
    👫=man_and_woman_holding_hands,woman_and_man_holding_hands,couple 👬=two_men_holding_hands,men_holding_hands
    💏=couplekiss 👩‍❤️‍💋‍👨=woman-kiss-man 👨‍❤️‍💋‍👨=man-kiss-man 👩‍❤️‍💋‍👩=woman-kiss-woman 💑=couple_with_heart
    👩‍❤️‍👨=woman-heart-man 👨‍❤️‍👨=man-heart-man 👩‍❤️‍👩=woman-heart-woman 👨‍👩‍👦=man-woman-boy 👨‍👩‍👧=man-woman-girl
    👨‍👩‍👧‍👦=man-woman-girl-boy 👨‍👩‍👦‍👦=man-woman-boy-boy 👨‍👩‍👧‍👧=man-woman-girl-girl 👨‍👨‍👦=man-man-boy
    👨‍👨‍👧=man-man-girl 👨‍👨‍👧‍👦=man-man-girl-boy 👨‍👨‍👦‍👦=man-man-boy-boy 👨‍👨‍👧‍👧=man-man-girl-girl
    👩‍👩‍👦=woman-woman-boy 👩‍👩‍👧=woman-woman-girl 👩‍👩‍👧‍👦=woman-woman-girl-boy 👩‍👩‍👦‍👦=woman-woman-boy-boy
    👩‍👩‍👧‍👧=woman-woman-girl-girl 👨‍👦=man-boy 👨‍👦‍👦=man-boy-boy 👨‍👧=man-girl 👨‍👧‍👦=man-girl-boy 👨‍👧‍👧=man-girl-girl
    👩‍👦=woman-boy 👩‍👦‍👦=woman-boy-boy 👩‍👧=woman-girl 👩‍👧‍👦=woman-girl-boy 👩‍👧‍👧=woman-girl-girl
    🗣️=speaking_head_in_silhouette 👤=bust_in_silhouette 👥=busts_in_silhouette 🫂=people_hugging 👪=family
    🧑‍🧑‍🧒=family_adult_adult_child 🧑‍🧑‍🧒‍🧒=family_adult_adult_child_child 🧑‍🧒=family_adult_child
    🧑‍🧒‍🧒=family_adult_child_child 👣=footprints 🫆=fingerprint 🏻=skin-tone-2 🏼=skin-tone-3 🏽=skin-tone-4 🏾=skin-tone-5
    🏿=skin-tone-6 🐵=monkey_face 🐒=monkey 🦍=gorilla 🦧=orangutan 🐶=dog 🐕=dog2 🦮=guide_dog 🐕‍🦺=service_dog 🐩=poodle
    🐺=wolf 🦊=fox_face 🦝=raccoon 🐱=cat 🐈=cat2 🐈‍⬛=black_cat 🦁=lion_face 🐯=tiger 🐅=tiger2 🐆=leopard 🐴=horse 🫎=moose
    🫏=donkey 🐎=racehorse 🦄=unicorn_face 🦓=zebra_face 🦌=deer 🦬=bison 🐮=cow 🐂=ox 🐃=water_buffalo 🐄=cow2 🐷=pig 🐖=pig2
    🐗=boar 🐽=pig_nose 🐏=ram 🐑=sheep 🐐=goat 🐪=dromedary_camel 🐫=camel 🦙=llama 🦒=giraffe_face 🐘=elephant 🦣=mammoth
    🦏=rhinoceros 🦛=hippopotamus 🐭=mouse 🐁=mouse2 🐀=rat 🐹=hamster 🐰=rabbit 🐇=rabbit2 🐿️=chipmunk 🦫=beaver 🦔=hedgehog
    🦇=bat 🐻=bear 🐻‍❄️=polar_bear 🐨=koala 🐼=panda_face 🦥=sloth 🦦=otter 🦨=skunk 🦘=kangaroo 🦡=badger 🐾=feet,paw_prints
    🦃=turkey 🐔=chicken 🐓=rooster 🐣=hatching_chick 🐤=baby_chick 🐥=hatched_chick 🐦=bird 🐧=penguin 🕊️=dove_of_peace
    🦅=eagle 🦆=duck 🦢=swan 🦉=owl 🦤=dodo 🪶=feather 🦩=flamingo 🦚=peacock 🦜=parrot 🪽=wing 🐦‍⬛=black_bird 🪿=goose
    🐦‍🔥=phoenix 🐸=frog 🐊=crocodile 🐢=turtle 🦎=lizard 🐍=snake 🐲=dragon_face 🐉=dragon 🦕=sauropod 🦖=t-rex 🐳=whale
    🐋=whale2 🐬=dolphin,flipper 🦭=seal 🐟=fish 🐠=tropical_fish 🐡=blowfish 🦈=shark 🐙=octopus 🐚=shell 🪸=coral 🪼=jellyfish
    🦀=crab 🦞=lobster 🦐=shrimp 🦑=squid 🦪=oyster 🐌=snail 🦋=butterfly 🐛=bug 🐜=ant 🐝=bee,honeybee 🪲=beetle
    🐞=ladybug,lady_beetle 🦗=cricket 🪳=cockroach 🕷️=spider 🕸️=spider_web 🦂=scorpion 🦟=mosquito 🪰=fly 🪱=worm 🦠=microbe
    💐=bouquet 🌸=cherry_blossom 💮=white_flower 🪷=lotus 🏵️=rosette 🌹=rose 🥀=wilted_flower 🌺=hibiscus 🌻=sunflower
    🌼=blossom 🌷=tulip 🪻=hyacinth 🌱=seedling 🪴=potted_plant 🌲=evergreen_tree 🌳=deciduous_tree 🌴=palm_tree 🌵=cactus
    🌾=ear_of_rice 🌿=herb ☘️=shamrock 🍀=four_leaf_clover 🍁=maple_leaf 🍂=fallen_leaf 🍃=leaves 🪹=empty_nest
    🪺=nest_with_eggs 🍄=mushroom 🪾=leafless_tree 🍇=grapes 🍈=melon 🍉=watermelon 🍊=tangerine 🍋=lemon 🍋‍🟩=lime 🍌=banana
    🍍=pineapple 🥭=mango 🍎=apple 🍏=green_apple 🍐=pear 🍑=peach 🍒=cherries 🍓=strawberry 🫐=blueberries 🥝=kiwifruit
    🍅=tomato 🫒=olive 🥥=coconut 🥑=avocado 🍆=eggplant 🥔=potato 🥕=carrot 🌽=corn 🌶️=hot_pepper 🫑=bell_pepper 🥒=cucumber
    🥬=leafy_green 🥦=broccoli 🧄=garlic 🧅=onion 🥜=peanuts 🫘=beans 🌰=chestnut 🫚=ginger_root 🫛=pea_pod 🍄‍🟫=brown_mushroom
    🫜=root_vegetable 🍞=bread 🥐=croissant 🥖=baguette_bread 🫓=flatbread 🥨=pretzel 🥯=bagel 🥞=pancakes 🧇=waffle
    🧀=cheese_wedge 🍖=meat_on_bone 🍗=poultry_leg 🥩=cut_of_meat 🥓=bacon 🍔=hamburger 🍟=fries 🍕=pizza 🌭=hotdog 🥪=sandwich
    🌮=taco 🌯=burrito 🫔=tamale 🥙=stuffed_flatbread 🧆=falafel 🥚=egg 🍳=fried_egg,cooking 🥘=shallow_pan_of_food 🍲=stew
    🫕=fondue 🥣=bowl_with_spoon 🥗=green_salad 🍿=popcorn 🧈=butter 🧂=salt 🥫=canned_food 🍱=bento 🍘=rice_cracker
    🍙=rice_ball 🍚=rice 🍛=curry 🍜=ramen 🍝=spaghetti 🍠=sweet_potato 🍢=oden 🍣=sushi 🍤=fried_shrimp 🍥=fish_cake
    🥮=moon_cake 🍡=dango 🥟=dumpling 🥠=fortune_cookie 🥡=takeout_box 🍦=icecream 🍧=shaved_ice 🍨=ice_cream 🍩=doughnut
    🍪=cookie 🎂=birthday 🍰=cake 🧁=cupcake 🥧=pie 🍫=chocolate_bar 🍬=candy 🍭=lollipop 🍮=custard 🍯=honey_pot 🍼=baby_bottle
    🥛=glass_of_milk ☕=coffee 🫖=teapot 🍵=tea 🍶=sake 🍾=champagne 🍷=wine_glass 🍸=cocktail 🍹=tropical_drink 🍺=beer
    🍻=beers 🥂=clinking_glasses 🥃=tumbler_glass 🫗=pouring_liquid 🥤=cup_with_straw 🧋=bubble_tea 🧃=beverage_box
    🧉=mate_drink 🧊=ice_cube 🥢=chopsticks 🍽️=knife_fork_plate 🍴=fork_and_knife 🥄=spoon 🔪=hocho,knife 🫙=jar 🏺=amphora
    🌍=earth_africa 🌎=earth_americas 🌏=earth_asia 🌐=globe_with_meridians 🗺️=world_map 🗾=japan 🧭=compass
    🏔️=snow_capped_mountain ⛰️=mountain 🌋=volcano 🗻=mount_fuji 🏕️=camping 🏖️=beach_with_umbrella 🏜️=desert
    🏝️=desert_island 🏞️=national_park 🏟️=stadium 🏛️=classical_building 🏗️=building_construction 🧱=bricks 🪨=rock
    🪵=wood 🛖=hut 🏘️=house_buildings 🏚️=derelict_house_building 🏠=house 🏡=house_with_garden 🏢=office 🏣=post_office
    🏤=european_post_office 🏥=hospital 🏦=bank 🏨=hotel 🏩=love_hotel 🏪=convenience_store 🏫=school 🏬=department_store
    🏭=factory 🏯=japanese_castle 🏰=european_castle 💒=wedding 🗼=tokyo_tower 🗽=statue_of_liberty ⛪=church 🕌=mosque
    🛕=hindu_temple 🕍=synagogue ⛩️=shinto_shrine 🕋=kaaba ⛲=fountain ⛺=tent 🌁=foggy 🌃=night_with_stars 🏙️=cityscape
    🌄=sunrise_over_mountains 🌅=sunrise 🌆=city_sunset 🌇=city_sunrise 🌉=bridge_at_night ♨️=hotsprings 🎠=carousel_horse
    🛝=playground_slide 🎡=ferris_wheel 🎢=roller_coaster 💈=barber 🎪=circus_tent 🚂=steam_locomotive 🚃=railway_car
    🚄=bullettrain_side 🚅=bullettrain_front 🚆=train2 🚇=metro 🚈=light_rail 🚉=station 🚊=tram 🚝=monorail
    🚞=mountain_railway 🚋=train 🚌=bus 🚍=oncoming_bus 🚎=trolleybus 🚐=minibus 🚑=ambulance 🚒=fire_engine 🚓=police_car
    🚔=oncoming_police_car 🚕=taxi 🚖=oncoming_taxi 🚗=car,red_car 🚘=oncoming_automobile 🚙=blue_car 🛻=pickup_truck
    🚚=truck 🚛=articulated_lorry 🚜=tractor 🏎️=racing_car 🏍️=racing_motorcycle 🛵=motor_scooter 🦽=manual_wheelchair
    🦼=motorized_wheelchair 🛺=auto_rickshaw 🚲=bike 🛴=scooter 🛹=skateboard 🛼=roller_skate 🚏=busstop 🛣️=motorway
    🛤️=railway_track 🛢️=oil_drum ⛽=fuelpump 🛞=wheel 🚨=rotating_light 🚥=traffic_light 🚦=vertical_traffic_light
    🛑=octagonal_sign 🚧=construction ⚓=anchor 🛟=ring_buoy ⛵=boat,sailboat 🛶=canoe 🚤=speedboat 🛳️=passenger_ship
    ⛴️=ferry 🛥️=motor_boat 🚢=ship ✈️=airplane 🛩️=small_airplane 🛫=airplane_departure 🛬=airplane_arriving 🪂=parachute
    💺=seat 🚁=helicopter 🚟=suspension_railway 🚠=mountain_cableway 🚡=aerial_tramway 🛰️=satellite 🚀=rocket
    🛸=flying_saucer 🛎️=bellhop_bell 🧳=luggage ⌛=hourglass ⏳=hourglass_flowing_sand ⌚=watch ⏰=alarm_clock ⏱️=stopwatch
    ⏲️=timer_clock 🕰️=mantelpiece_clock 🕛=clock12 🕧=clock1230 🕐=clock1 🕜=clock130 🕑=clock2 🕝=clock230 🕒=clock3
    🕞=clock330 🕓=clock4 🕟=clock430 🕔=clock5 🕠=clock530 🕕=clock6 🕡=clock630 🕖=clock7 🕢=clock730 🕗=clock8 🕣=clock830
    🕘=clock9 🕤=clock930 🕙=clock10 🕥=clock1030 🕚=clock11 🕦=clock1130 🌑=new_moon 🌒=waxing_crescent_moon
    🌓=first_quarter_moon 🌔=moon,waxing_gibbous_moon 🌕=full_moon 🌖=waning_gibbous_moon 🌗=last_quarter_moon
    🌘=waning_crescent_moon 🌙=crescent_moon 🌚=new_moon_with_face 🌛=first_quarter_moon_with_face
    🌜=last_quarter_moon_with_face 🌡️=thermometer ☀️=sunny 🌝=full_moon_with_face 🌞=sun_with_face 🪐=ringed_planet
    ⭐=star 🌟=star2 🌠=stars 🌌=milky_way ☁️=cloud ⛅=partly_sunny ⛈️=thunder_cloud_and_rain
    🌤️=mostly_sunny,sun_small_cloud 🌥️=barely_sunny,sun_behind_cloud 🌦️=partly_sunny_rain,sun_behind_rain_cloud
    🌧️=rain_cloud 🌨️=snow_cloud 🌩️=lightning,lightning_cloud 🌪️=tornado,tornado_cloud 🌫️=fog 🌬️=wind_blowing_face
    🌀=cyclone 🌈=rainbow 🌂=closed_umbrella ☂️=umbrella ☔=umbrella_with_rain_drops ⛱️=umbrella_on_ground ⚡=zap
    ❄️=snowflake ☃️=snowman ⛄=snowman_without_snow ☄️=comet 🔥=fire 💧=droplet 🌊=ocean 🎃=jack_o_lantern
    🎄=christmas_tree 🎆=fireworks 🎇=sparkler 🧨=firecracker ✨=sparkles 🎈=balloon 🎉=tada 🎊=confetti_ball 🎋=tanabata_tree
    🎍=bamboo 🎎=dolls 🎏=flags 🎐=wind_chime 🎑=rice_scene 🧧=red_envelope 🎀=ribbon 🎁=gift 🎗️=reminder_ribbon
    🎟️=admission_tickets 🎫=ticket 🎖️=medal 🏆=trophy 🏅=sports_medal 🥇=first_place_medal 🥈=second_place_medal
    🥉=third_place_medal ⚽=soccer ⚾=baseball 🥎=softball 🏀=basketball 🏐=volleyball 🏈=football 🏉=rugby_football 🎾=tennis
    🥏=flying_disc 🎳=bowling 🏏=cricket_bat_and_ball 🏑=field_hockey_stick_and_ball 🏒=ice_hockey_stick_and_puck
    🥍=lacrosse 🏓=table_tennis_paddle_and_ball 🏸=badminton_racquet_and_shuttlecock 🥊=boxing_glove
    🥋=martial_arts_uniform 🥅=goal_net ⛳=golf ⛸️=ice_skate 🎣=fishing_pole_and_fish 🤿=diving_mask
    🎽=running_shirt_with_sash 🎿=ski 🛷=sled 🥌=curling_stone 🎯=dart 🪀=yo-yo 🪁=kite 🔫=gun 🎱=8ball 🔮=crystal_ball
    🪄=magic_wand 🎮=video_game 🕹️=joystick 🎰=slot_machine 🎲=game_die 🧩=jigsaw 🧸=teddy_bear 🪅=pinata 🪩=mirror_ball
    🪆=nesting_dolls ♠️=spades ♥️=hearts ♦️=diamonds ♣️=clubs ♟️=chess_pawn 🃏=black_joker 🀄=mahjong
    🎴=flower_playing_cards 🎭=performing_arts 🖼️=frame_with_picture 🎨=art 🧵=thread 🪡=sewing_needle 🧶=yarn 🪢=knot
    👓=eyeglasses 🕶️=dark_sunglasses 🥽=goggles 🥼=lab_coat 🦺=safety_vest 👔=necktie 👕=shirt,tshirt 👖=jeans 🧣=scarf
    🧤=gloves 🧥=coat 🧦=socks 👗=dress 👘=kimono 🥻=sari 🩱=one-piece_swimsuit 🩲=briefs 🩳=shorts 👙=bikini 👚=womans_clothes
    🪭=folding_hand_fan 👛=purse 👜=handbag 👝=pouch 🛍️=shopping_bags 🎒=school_satchel 🩴=thong_sandal 👞=mans_shoe,shoe
    👟=athletic_shoe 🥾=hiking_boot 🥿=womans_flat_shoe 👠=high_heel 👡=sandal 🩰=ballet_shoes 👢=boot 🪮=hair_pick 👑=crown
    👒=womans_hat 🎩=tophat 🎓=mortar_board 🧢=billed_cap 🪖=military_helmet ⛑️=helmet_with_white_cross 📿=prayer_beads
    💄=lipstick 💍=ring 💎=gem 🔇=mute 🔈=speaker 🔉=sound 🔊=loud_sound 📢=loudspeaker 📣=mega 📯=postal_horn 🔔=bell 🔕=no_bell
    🎼=musical_score 🎵=musical_note 🎶=notes 🎙️=studio_microphone 🎚️=level_slider 🎛️=control_knobs 🎤=microphone
    🎧=headphones 📻=radio 🎷=saxophone 🪗=accordion 🎸=guitar 🎹=musical_keyboard 🎺=trumpet 🎻=violin 🪕=banjo
    🥁=drum_with_drumsticks 🪘=long_drum 🪇=maracas 🪈=flute 🪉=harp 📱=iphone 📲=calling ☎️=phone,telephone
    📞=telephone_receiver 📟=pager 📠=fax 🔋=battery 🪫=low_battery 🔌=electric_plug 💻=computer 🖥️=desktop_computer
    🖨️=printer ⌨️=keyboard 🖱️=three_button_mouse 🖲️=trackball 💽=minidisc 💾=floppy_disk 💿=cd 📀=dvd 🧮=abacus
    🎥=movie_camera 🎞️=film_frames 📽️=film_projector 🎬=clapper 📺=tv 📷=camera 📸=camera_with_flash 📹=video_camera 📼=vhs
    🔍=mag 🔎=mag_right 🕯️=candle 💡=bulb 🔦=flashlight 🏮=izakaya_lantern,lantern 🪔=diya_lamp
    📔=notebook_with_decorative_cover 📕=closed_book 📖=book,open_book 📗=green_book 📘=blue_book 📙=orange_book 📚=books
    📓=notebook 📒=ledger 📃=page_with_curl 📜=scroll 📄=page_facing_up 📰=newspaper 🗞️=rolled_up_newspaper 📑=bookmark_tabs
    🔖=bookmark 🏷️=label 💰=moneybag 🪙=coin 💴=yen 💵=dollar 💶=euro 💷=pound 💸=money_with_wings 💳=credit_card 🧾=receipt
    💹=chart ✉️=email,envelope 📧=e-mail 📨=incoming_envelope 📩=envelope_with_arrow 📤=outbox_tray 📥=inbox_tray 📦=package
    📫=mailbox 📪=mailbox_closed 📬=mailbox_with_mail 📭=mailbox_with_no_mail 📮=postbox 🗳️=ballot_box_with_ballot
    ✏️=pencil2 ✒️=black_nib 🖋️=lower_left_fountain_pen 🖊️=lower_left_ballpoint_pen 🖌️=lower_left_paintbrush
    🖍️=lower_left_crayon 📝=memo,pencil 💼=briefcase 📁=file_folder 📂=open_file_folder 🗂️=card_index_dividers 📅=date
    📆=calendar 🗒️=spiral_note_pad 🗓️=spiral_calendar_pad 📇=card_index 📈=chart_with_upwards_trend
    📉=chart_with_downwards_trend 📊=bar_chart 📋=clipboard 📌=pushpin 📍=round_pushpin 📎=paperclip 🖇️=linked_paperclips
    📏=straight_ruler 📐=triangular_ruler ✂️=scissors 🗃️=card_file_box 🗄️=file_cabinet 🗑️=wastebasket 🔒=lock 🔓=unlock
    🔏=lock_with_ink_pen 🔐=closed_lock_with_key 🔑=key 🗝️=old_key 🔨=hammer 🪓=axe ⛏️=pick ⚒️=hammer_and_pick
    🛠️=hammer_and_wrench 🗡️=dagger_knife ⚔️=crossed_swords 💣=bomb 🪃=boomerang 🏹=bow_and_arrow 🛡️=shield
    🪚=carpentry_saw 🔧=wrench 🪛=screwdriver 🔩=nut_and_bolt ⚙️=gear 🗜️=compression ⚖️=scales 🦯=probing_cane 🔗=link
    ⛓️‍💥=broken_chain ⛓️=chains 🪝=hook 🧰=toolbox 🧲=magnet 🪜=ladder 🪏=shovel ⚗️=alembic 🧪=test_tube 🧫=petri_dish 🧬=dna
    🔬=microscope 🔭=telescope 📡=satellite_antenna 💉=syringe 🩸=drop_of_blood 💊=pill 🩹=adhesive_bandage 🩼=crutch
    🩺=stethoscope 🩻=x-ray 🚪=door 🛗=elevator 🪞=mirror 🪟=window 🛏️=bed 🛋️=couch_and_lamp 🪑=chair 🚽=toilet 🪠=plunger
    🚿=shower 🛁=bathtub 🪤=mouse_trap 🪒=razor 🧴=lotion_bottle 🧷=safety_pin 🧹=broom 🧺=basket 🧻=roll_of_paper 🪣=bucket
    🧼=soap 🫧=bubbles 🪥=toothbrush 🧽=sponge 🧯=fire_extinguisher 🛒=shopping_trolley 🚬=smoking ⚰️=coffin 🪦=headstone
    ⚱️=funeral_urn 🧿=nazar_amulet 🪬=hamsa 🗿=moyai 🪧=placard 🪪=identification_card 🏧=atm 🚮=put_litter_in_its_place
    🚰=potable_water ♿=wheelchair 🚹=mens 🚺=womens 🚻=restroom 🚼=baby_symbol 🚾=wc 🛂=passport_control 🛃=customs
    🛄=baggage_claim 🛅=left_luggage ⚠️=warning 🚸=children_crossing ⛔=no_entry 🚫=no_entry_sign 🚳=no_bicycles
    🚭=no_smoking 🚯=do_not_litter 🚱=non-potable_water 🚷=no_pedestrians 📵=no_mobile_phones 🔞=underage
    ☢️=radioactive_sign ☣️=biohazard_sign ⬆️=arrow_up ↗️=arrow_upper_right ➡️=arrow_right ↘️=arrow_lower_right
    ⬇️=arrow_down ↙️=arrow_lower_left ⬅️=arrow_left ↖️=arrow_upper_left ↕️=arrow_up_down ↔️=left_right_arrow
    ↩️=leftwards_arrow_with_hook ↪️=arrow_right_hook ⤴️=arrow_heading_up ⤵️=arrow_heading_down 🔃=arrows_clockwise
    🔄=arrows_counterclockwise 🔙=back 🔚=end 🔛=on 🔜=soon 🔝=top 🛐=place_of_worship ⚛️=atom_symbol 🕉️=om_symbol
    ✡️=star_of_david ☸️=wheel_of_dharma ☯️=yin_yang ✝️=latin_cross ☦️=orthodox_cross ☪️=star_and_crescent
    ☮️=peace_symbol 🕎=menorah_with_nine_branches 🔯=six_pointed_star 🪯=khanda ♈=aries ♉=taurus ♊=gemini ♋=cancer ♌=leo
    ♍=virgo ♎=libra ♏=scorpius ♐=sagittarius ♑=capricorn ♒=aquarius ♓=pisces ⛎=ophiuchus 🔀=twisted_rightwards_arrows
    🔁=repeat 🔂=repeat_one ▶️=arrow_forward ⏩=fast_forward ⏭️=black_right_pointing_double_triangle_with_vertical_bar
    ⏯️=black_right_pointing_triangle_with_double_vertical_bar ◀️=arrow_backward ⏪=rewind
    ⏮️=black_left_pointing_double_triangle_with_vertical_bar 🔼=arrow_up_small ⏫=arrow_double_up 🔽=arrow_down_small
    ⏬=arrow_double_down ⏸️=double_vertical_bar ⏹️=black_square_for_stop ⏺️=black_circle_for_record ⏏️=eject 🎦=cinema
    🔅=low_brightness 🔆=high_brightness 📶=signal_strength 🛜=wireless 📳=vibration_mode 📴=mobile_phone_off
    ♀️=female_sign ♂️=male_sign ⚧️=transgender_symbol ✖️=heavy_multiplication_x ➕=heavy_plus_sign ➖=heavy_minus_sign
    ➗=heavy_division_sign 🟰=heavy_equals_sign ♾️=infinity ‼️=bangbang ⁉️=interrobang ❓=question ❔=grey_question
    ❕=grey_exclamation ❗=exclamation,heavy_exclamation_mark 〰️=wavy_dash 💱=currency_exchange 💲=heavy_dollar_sign
    ⚕️=medical_symbol,staff_of_aesculapius ♻️=recycle ⚜️=fleur_de_lis 🔱=trident 📛=name_badge 🔰=beginner ⭕=o
    ✅=white_check_mark ☑️=ballot_box_with_check ✔️=heavy_check_mark ❌=x ❎=negative_squared_cross_mark ➰=curly_loop
    ➿=loop 〽️=part_alternation_mark ✳️=eight_spoked_asterisk ✴️=eight_pointed_black_star ❇️=sparkle ©️=copyright
    ®️=registered ™️=tm 🫟=splatter #️⃣=hash *️⃣=keycap_star 0️⃣=zero 1️⃣=one 2️⃣=two 3️⃣=three 4️⃣=four 5️⃣=five
    6️⃣=six 7️⃣=seven 8️⃣=eight 9️⃣=nine 🔟=keycap_ten 🔠=capital_abcd 🔡=abcd 🔢=1234 🔣=symbols 🔤=abc 🅰️=a 🆎=ab 🅱️=b
    🆑=cl 🆒=cool 🆓=free ℹ️=information_source 🆔=id Ⓜ️=m 🆕=new 🆖=ng 🅾️=o2 🆗=ok 🅿️=parking 🆘=sos 🆙=up 🆚=vs 🈁=koko 🈂️=sa
    🈷️=u6708 🈶=u6709 🈯=u6307 🉐=ideograph_advantage 🈹=u5272 🈚=u7121 🈲=u7981 🉑=accept 🈸=u7533 🈴=u5408 🈳=u7a7a
    ㊗️=congratulations ㊙️=secret 🈺=u55b6 🈵=u6e80 🔴=red_circle 🟠=large_orange_circle 🟡=large_yellow_circle
    🟢=large_green_circle 🔵=large_blue_circle 🟣=large_purple_circle 🟤=large_brown_circle ⚫=black_circle ⚪=white_circle
    🟥=large_red_square 🟧=large_orange_square 🟨=large_yellow_square 🟩=large_green_square 🟦=large_blue_square
    🟪=large_purple_square 🟫=large_brown_square ⬛=black_large_square ⬜=white_large_square ◼️=black_medium_square
    ◻️=white_medium_square ◾=black_medium_small_square ◽=white_medium_small_square ▪️=black_small_square
    ▫️=white_small_square 🔶=large_orange_diamond 🔷=large_blue_diamond 🔸=small_orange_diamond 🔹=small_blue_diamond
    🔺=small_red_triangle 🔻=small_red_triangle_down 💠=diamond_shape_with_a_dot_inside 🔘=radio_button
    🔳=white_square_button 🔲=black_square_button 🏁=checkered_flag 🚩=triangular_flag_on_post 🎌=crossed_flags
    🏴=waving_black_flag 🏳️=waving_white_flag 🏳️‍🌈=rainbow-flag 🏳️‍⚧️=transgender_flag 🏴‍☠️=pirate_flag 🇦🇨=flag-ac
    🇦🇩=flag-ad 🇦🇪=flag-ae 🇦🇫=flag-af 🇦🇬=flag-ag 🇦🇮=flag-ai 🇦🇱=flag-al 🇦🇲=flag-am 🇦🇴=flag-ao 🇦🇶=flag-aq 🇦🇷=flag-ar
    🇦🇸=flag-as 🇦🇹=flag-at 🇦🇺=flag-au 🇦🇼=flag-aw 🇦🇽=flag-ax 🇦🇿=flag-az 🇧🇦=flag-ba 🇧🇧=flag-bb 🇧🇩=flag-bd 🇧🇪=flag-be
    🇧🇫=flag-bf 🇧🇬=flag-bg 🇧🇭=flag-bh 🇧🇮=flag-bi 🇧🇯=flag-bj 🇧🇱=flag-bl 🇧🇲=flag-bm 🇧🇳=flag-bn 🇧🇴=flag-bo 🇧🇶=flag-bq
    🇧🇷=flag-br 🇧🇸=flag-bs 🇧🇹=flag-bt 🇧🇻=flag-bv 🇧🇼=flag-bw 🇧🇾=flag-by 🇧🇿=flag-bz 🇨🇦=flag-ca 🇨🇨=flag-cc 🇨🇩=flag-cd
    🇨🇫=flag-cf 🇨🇬=flag-cg 🇨🇭=flag-ch 🇨🇮=flag-ci 🇨🇰=flag-ck 🇨🇱=flag-cl 🇨🇲=flag-cm 🇨🇳=cn,flag-cn 🇨🇴=flag-co 🇨🇵=flag-cp
    🇨🇶=flag-sark 🇨🇷=flag-cr 🇨🇺=flag-cu 🇨🇻=flag-cv 🇨🇼=flag-cw 🇨🇽=flag-cx 🇨🇾=flag-cy 🇨🇿=flag-cz 🇩🇪=de,flag-de
    🇩🇬=flag-dg 🇩🇯=flag-dj 🇩🇰=flag-dk 🇩🇲=flag-dm 🇩🇴=flag-do 🇩🇿=flag-dz 🇪🇦=flag-ea 🇪🇨=flag-ec 🇪🇪=flag-ee 🇪🇬=flag-eg
    🇪🇭=flag-eh 🇪🇷=flag-er 🇪🇸=es,flag-es 🇪🇹=flag-et 🇪🇺=flag-eu 🇫🇮=flag-fi 🇫🇯=flag-fj 🇫🇰=flag-fk 🇫🇲=flag-fm 🇫🇴=flag-fo
    🇫🇷=fr,flag-fr 🇬🇦=flag-ga 🇬🇧=gb,uk,flag-gb 🇬🇩=flag-gd 🇬🇪=flag-ge 🇬🇫=flag-gf 🇬🇬=flag-gg 🇬🇭=flag-gh 🇬🇮=flag-gi
    🇬🇱=flag-gl 🇬🇲=flag-gm 🇬🇳=flag-gn 🇬🇵=flag-gp 🇬🇶=flag-gq 🇬🇷=flag-gr 🇬🇸=flag-gs 🇬🇹=flag-gt 🇬🇺=flag-gu 🇬🇼=flag-gw
    🇬🇾=flag-gy 🇭🇰=flag-hk 🇭🇲=flag-hm 🇭🇳=flag-hn 🇭🇷=flag-hr 🇭🇹=flag-ht 🇭🇺=flag-hu 🇮🇨=flag-ic 🇮🇩=flag-id 🇮🇪=flag-ie
    🇮🇱=flag-il 🇮🇲=flag-im 🇮🇳=flag-in 🇮🇴=flag-io 🇮🇶=flag-iq 🇮🇷=flag-ir 🇮🇸=flag-is 🇮🇹=it,flag-it 🇯🇪=flag-je 🇯🇲=flag-jm
    🇯🇴=flag-jo 🇯🇵=jp,flag-jp 🇰🇪=flag-ke 🇰🇬=flag-kg 🇰🇭=flag-kh 🇰🇮=flag-ki 🇰🇲=flag-km 🇰🇳=flag-kn 🇰🇵=flag-kp
    🇰🇷=kr,flag-kr 🇰🇼=flag-kw 🇰🇾=flag-ky 🇰🇿=flag-kz 🇱🇦=flag-la 🇱🇧=flag-lb 🇱🇨=flag-lc 🇱🇮=flag-li 🇱🇰=flag-lk 🇱🇷=flag-lr
    🇱🇸=flag-ls 🇱🇹=flag-lt 🇱🇺=flag-lu 🇱🇻=flag-lv 🇱🇾=flag-ly 🇲🇦=flag-ma 🇲🇨=flag-mc 🇲🇩=flag-md 🇲🇪=flag-me 🇲🇫=flag-mf
    🇲🇬=flag-mg 🇲🇭=flag-mh 🇲🇰=flag-mk 🇲🇱=flag-ml 🇲🇲=flag-mm 🇲🇳=flag-mn 🇲🇴=flag-mo 🇲🇵=flag-mp 🇲🇶=flag-mq 🇲🇷=flag-mr
    🇲🇸=flag-ms 🇲🇹=flag-mt 🇲🇺=flag-mu 🇲🇻=flag-mv 🇲🇼=flag-mw 🇲🇽=flag-mx 🇲🇾=flag-my 🇲🇿=flag-mz 🇳🇦=flag-na 🇳🇨=flag-nc
    🇳🇪=flag-ne 🇳🇫=flag-nf 🇳🇬=flag-ng 🇳🇮=flag-ni 🇳🇱=flag-nl 🇳🇴=flag-no 🇳🇵=flag-np 🇳🇷=flag-nr 🇳🇺=flag-nu 🇳🇿=flag-nz
    🇴🇲=flag-om 🇵🇦=flag-pa 🇵🇪=flag-pe 🇵🇫=flag-pf 🇵🇬=flag-pg 🇵🇭=flag-ph 🇵🇰=flag-pk 🇵🇱=flag-pl 🇵🇲=flag-pm 🇵🇳=flag-pn
    🇵🇷=flag-pr 🇵🇸=flag-ps 🇵🇹=flag-pt 🇵🇼=flag-pw 🇵🇾=flag-py 🇶🇦=flag-qa 🇷🇪=flag-re 🇷🇴=flag-ro 🇷🇸=flag-rs 🇷🇺=ru,flag-ru
    🇷🇼=flag-rw 🇸🇦=flag-sa 🇸🇧=flag-sb 🇸🇨=flag-sc 🇸🇩=flag-sd 🇸🇪=flag-se 🇸🇬=flag-sg 🇸🇭=flag-sh 🇸🇮=flag-si 🇸🇯=flag-sj
    🇸🇰=flag-sk 🇸🇱=flag-sl 🇸🇲=flag-sm 🇸🇳=flag-sn 🇸🇴=flag-so 🇸🇷=flag-sr 🇸🇸=flag-ss 🇸🇹=flag-st 🇸🇻=flag-sv 🇸🇽=flag-sx
    🇸🇾=flag-sy 🇸🇿=flag-sz 🇹🇦=flag-ta 🇹🇨=flag-tc 🇹🇩=flag-td 🇹🇫=flag-tf 🇹🇬=flag-tg 🇹🇭=flag-th 🇹🇯=flag-tj 🇹🇰=flag-tk
    🇹🇱=flag-tl 🇹🇲=flag-tm 🇹🇳=flag-tn 🇹🇴=flag-to 🇹🇷=flag-tr 🇹🇹=flag-tt 🇹🇻=flag-tv 🇹🇼=flag-tw 🇹🇿=flag-tz 🇺🇦=flag-ua
    🇺🇬=flag-ug 🇺🇲=flag-um 🇺🇳=flag-un 🇺🇸=us,flag-us 🇺🇾=flag-uy 🇺🇿=flag-uz 🇻🇦=flag-va 🇻🇨=flag-vc 🇻🇪=flag-ve 🇻🇬=flag-vg
    🇻🇮=flag-vi 🇻🇳=flag-vn 🇻🇺=flag-vu 🇼🇫=flag-wf 🇼🇸=flag-ws 🇽🇰=flag-xk 🇾🇪=flag-ye 🇾🇹=flag-yt 🇿🇦=flag-za 🇿🇲=flag-zm
    🇿🇼=flag-zw 🏴󠁧󠁢󠁥󠁮󠁧󠁿=flag-england 🏴󠁧󠁢󠁳󠁣󠁴󠁿=flag-scotland 🏴󠁧󠁢󠁷󠁬󠁳󠁿=flag-wales
    """
}

// MARK: - Stored session

struct Session: Codable, Sendable {
    var clientID: String
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var cacheID: String?  // survives token refreshes, changes on every sign-in
    var account: String?  // confirmed by Slack for this sign-in; survives token refreshes
    var state: SavedState.Key?  // survives token refreshes and signing in to the same account again
}

extension Session {
    /// Tells one sign-in from another when `account` is unknown. Survives token refreshes.
    var signInID: String { Access(self).cacheKey }
}

/// Whose session it is, even when the rest of it is damaged.
struct SessionOwner: Decodable { var account: String? }

extension SavedState { static let provider = "slack" }

/// A token, and the cache that belongs to the same sign-in.
struct Access: Sendable {
    var token: String
    var cacheKey: String
    private(set) var needsAccount = false  // the saved session does not say whose it is yet
    private(set) var account: String?
    private(set) var clientID: String?  // the app that issued a saved session's token; nil for SLACK_TOKEN
    private var loaded: Cache?

    /// The cache that confirmed the account, if one did, rather than reading the same file again.
    var cache: Cache { loaded ?? Cache(key: cacheKey) }

    /// Whose quota this sign-in uses. Nil with SLACK_TOKEN, and until `keeping` has a cache with a matching identity.
    var quota: QuotaPair? { QuotaPair(client: clientID, account: account, identity: loaded?.people.identity) }

    init(token: String, cacheID: String? = nil) {
        self.token = token
        let digest = SHA256.hash(data: Data((cacheID ?? token).utf8))
        cacheKey = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    init(_ session: Session) {
        self.init(token: session.accessToken, cacheID: session.cacheID)
        needsAccount = session.account == nil
        account = session.account
        clientID = session.clientID
    }

    /// Pass the account when Slack has just confirmed it for a session that did not say.
    func keeping(_ cache: Cache, confirmed: String? = nil) -> Access {
        var access = self
        access.account = confirmed ?? account
        access.loaded = cache
        return access
    }
}

/// One generic password in the login keychain holds the whole session.
enum Keychain {
    static var service: String { AccountSlot.name("splack.slack-cli") }
    private static var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "session"]
    }

    static func load() throws -> Session? {
        let data = try read()
        SignInSlot.loaded(data)
        guard let data else { return nil }
        guard let session = try? sharedDecoder.decode(Session.self, from: data) else {
            throw SlackError.known("saved Slack session is unreadable; run `slack logout`, then `slack login`", .signedOut)
        }
        return session
    }

    #if SLACK_TESTS
    static func read() throws -> Data? { TestHooks.keychain }
    static func save(_ session: Session) throws {
        let data = try sharedEncoder.encode(session)
        TestHooks.keychain = data
        SignInSlot.saved(data)
    }
    static func delete() throws { TestHooks.keychain = nil }
    #else
    static func read() throws -> Data? {
        var query = item
        query[kSecReturnData] = true
        query.merge(KeychainPolicy.readOptions(AccountSlot.processArguments(provider: "slack"))) { _, option in option }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw SlackError.usage("cannot read the Slack session from Keychain") }
        return data
    }

    static func save(_ session: Session) throws {
        let data = try sharedEncoder.encode(session)
        let value: [CFString: Any] = [kSecValueData: data]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            let new = item.merging(value) { $1 }.merging([kSecAttrLabel: "Splack Slack session" + (AccountSlot.number == 1 ? "" : " \(AccountSlot.number)")]) { $1 }
            status = SecItemAdd(new as CFDictionary, nil)
        }
        try check(status)
        SignInSlot.saved(data)
    }

    static func delete() throws {
        let status = SecItemDelete(item as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        try KeychainPolicy.checkApproval(status)
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "code \(status)"
        throw SlackError.usage("Keychain error: \(reason)")
    }
    #endif
}

/// Serializes session changes between processes. Close the descriptor to unlock.
func lockSession() throws -> Int32 {
    #if SLACK_TESTS
    let path = AccountSlot.name(TestHooks.lock)
    #else
    let path = NSTemporaryDirectory() + AccountSlot.name("splack.slack-cli") + ".lock"
    #endif
    let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw SlackError.usage("cannot lock the Slack session") }
    while flock(descriptor, LOCK_EX) != 0 {
        guard errno == EINTR else {
            close(descriptor)
            throw SlackError.usage("cannot lock the Slack session")
        }
    }
    return descriptor
}

func isUserToken(_ token: String) -> Bool {
    (token.hasPrefix("xoxp-") || token.hasPrefix("xoxe.xoxp-")) && token.utf8.allSatisfy { (33...126).contains($0) }
}

func environmentValue(_ name: String) -> String? {
    firstNonEmpty(ProcessInfo.processInfo.environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Only the first slot takes a token from a terminal. In another one it would post as the wrong person.
func environmentToken() -> String? { AccountSlot.number == 1 ? environmentValue("SLACK_TOKEN") : nil }

/// SLACK_TOKEN wins; otherwise the saved session, refreshed when it is about to expire.
func currentAccess() async throws -> Access {
    if let token = environmentToken() {
        guard isUserToken(token) else { throw SlackError.usage("SLACK_TOKEN must be a Slack user token (xoxp-)") }
        return Access(token: token)
    }
    if let session = try Keychain.load(), !needsRefresh(session) { return Access(session) }

    // Refresh tokens are single use, so re-read under the lock: another process may have just refreshed.
    let lock = try lockSession()
    defer { close(lock) }
    guard let session = try Keychain.load() else { throw SlackError.known("not signed in; run `slack login`", .signedOut) }
    guard needsRefresh(session), let refreshToken = session.refreshToken else { return Access(session) }
    let reply: TokenReply = try await Client(token: nil).postForm("oauth.v2.access", [
        "grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": session.clientID,
    ])
    var refreshed = try reply.session(clientID: session.clientID)
    refreshed.cacheID = session.cacheID
    refreshed.account = session.account
    refreshed.state = session.state
    try Keychain.save(refreshed)
    return Access(refreshed)
}

/// Asks Slack once per sign-in whose session this is, and keeps the answer in the Keychain. The cache is
/// an ordinary file, so the list must wait for a confirmed account before it can open saved drafts.
func confirmAccount(_ access: Access, client: Client) async throws -> Identity {
    let me = try await identify(client: client, cached: nil).get()
    guard let account = accountKey(me) else { throw AccountCommand.Changed() }
    let lock = try lockSession()
    defer { close(lock) }
    // Another sign-in may have replaced the session meanwhile.
    guard var session = try Keychain.load(), Access(session).cacheKey == access.cacheKey else { throw AccountCommand.Changed() }
    session.account = account
    if session.state?.account != account { session.state = nil }
    try Keychain.save(session)
    if session.state == nil { SavedState.forget() }
    return me
}

func needsRefresh(_ session: Session) -> Bool {
    guard session.refreshToken != nil, let expiry = session.expiresAt else { return false }
    return expiry.timeIntervalSinceNow < 300
}

// MARK: - OAuth

/// Slack's PKCE flow for public desktop clients: no client secret, user scopes only.
/// https://docs.slack.dev/authentication/using-pkce
enum OAuth {
    static let port: UInt16 = 47823
    static let path = "/slack/callback"
    static let redirect = "http://localhost:\(port)\(path)"
    static let timeout: TimeInterval = 300
    static let scopes = [
        "channels:read", "groups:read", "im:read", "mpim:read",
        "channels:history", "groups:history", "im:history", "mpim:history",
        "users:read", "users.profile:read", "chat:write",
        "emoji:read", "reactions:read", "reactions:write",
        "search:read", "files:read", "files:write",
    ]

    /// Same content as resources/manifest.json, so the app can be created from a link.
    static let manifest = """
        {"display_information":{"name":"Splack"},\
        "oauth_config":{"redirect_urls":["\(redirect)"],\
        "scopes":{"user":[\(scopes.map { "\"\($0)\"" }.joined(separator: ","))]},"pkce_enabled":true},\
        "settings":{"org_deploy_enabled":false,"socket_mode_enabled":false,"token_rotation_enabled":false}}
        """

    static var createAppURL: URL? {
        URL(string: "https://api.slack.com/apps?" + formEncode(["new_app": "1", "manifest_json": manifest]))
    }

    /// `team` is only a hint: Slack may sign someone in to another workspace, so check its answer too.
    static func authorizeURL(clientID: String, team: String? = nil, state: String, verifier: String) -> URL? {
        let hint = team.map { "&" + formEncode(["team": $0]) } ?? ""
        return URL(string: "https://slack.com/oauth/v2/authorize?" + formEncode([
            "client_id": clientID, "scope": "", "user_scope": scopes.joined(separator: ","),
            "redirect_uri": redirect, "state": state,
            "code_challenge": base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))),
            "code_challenge_method": "S256",
        ]) + hint)
    }

    static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw SlackError.usage("cannot generate random data")
        }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func isClientID(_ text: String) -> Bool {
        text.wholeMatch(of: #/[0-9]{1,32}\.[0-9]{1,32}/#) != nil
    }

    /// One workspace, never an organization (E…): T, then 1 to 63 uppercase ASCII letters or digits.
    static func isTeamID(_ text: String) -> Bool { isSlackID(text, kinds: "T") }
}

struct TokenReply: Decodable {
    struct Grant: Decodable {
        var access_token: String?
        var refresh_token: String?
        var expires_in: Double?
    }
    /// Never fails to decode, because only a sign-in that expects a workspace needs one.
    struct Workspace: Decodable {
        var id: String?

        private enum CodingKeys: CodingKey { case id }
        init(from decoder: any Decoder) {
            id = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .id)
        }
    }

    var team: Workspace?  // null when the app was approved for a whole organization
    var authed_user: Grant?
    var access_token: String?
    var refresh_token: String?
    var expires_in: Double?

    /// Call before saving anything. Does not revoke the new grant on a mismatch: Slack may have given the
    /// same one to a sign-in that is already saved.
    func check(team expected: String) throws {
        guard let id = team?.id, OAuth.isTeamID(id) else {
            throw SlackError.usage("Slack didn’t say which workspace you chose. Nothing was saved. Try again or check the setup message.")
        }
        guard id == expected else {
            throw SlackError.usage("You chose a different Slack workspace. Nothing was saved. Try again with the workspace in the setup message.")
        }
    }

    /// Sign-in nests the user token in `authed_user`; a refresh may return it at the top level.
    func session(clientID: String) throws -> Session {
        let top = Grant(access_token: access_token, refresh_token: refresh_token, expires_in: expires_in)
        for case let grant? in [authed_user, top] {
            guard let token = grant.access_token, isUserToken(token) else { continue }
            return Session(
                clientID: clientID, accessToken: token, refreshToken: firstNonEmpty(grant.refresh_token),
                expiresAt: grant.expires_in.map { Date(timeIntervalSinceNow: $0) })
        }
        throw SlackError.usage("Slack did not return a user token")
    }
}

/// With a `team`, saves only a sign-in to that workspace, and with an account to `reconnect`, only one to that
/// account. With `seen`, it only replaces that session. Anything else leaves this Mac as it was.
func login(
    clientID given: String?, team: String? = nil, newSlot: Bool = false, reconnect account: String? = nil, seen: SeenSession? = nil
) async throws {
    let slot = try SignInSlot(reconnect: account, newSlot: newSlot || team != nil, seen: seen)
    let clientID: String
    if let given {
        clientID = given
    } else if let value = environmentValue("SLACK_CLIENT_ID") {
        guard OAuth.isClientID(value) else { throw SlackError.usage("SLACK_CLIENT_ID is not a Slack client ID") }
        clientID = value
    } else if let saved = try? Keychain.load() {
        clientID = saved.clientID
    } else if let config = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let id = try? String(contentsOf: config.appendingPathComponent("Splack/slack-client-id"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              OAuth.isClientID(id) {
        clientID = id
    } else {
        clientID = try await askForClientID()
    }

    let state = try OAuth.randomToken()
    let verifier = try OAuth.randomToken()
    let server = try CallbackServer()
    guard let url = OAuth.authorizeURL(clientID: clientID, team: team, state: state, verifier: verifier) else {
        throw SlackError.usage("invalid Slack sign-in URL")
    }
    if environmentValue("SPLACK_MANUAL_OAUTH") == "1" {
        server.startURL = url
    } else if !(await openInBrowser(url)) {
        throw SlackError.usage("cannot open the browser")
    }
    let code = try server.waitForCode(state: state)

    let reply: TokenReply = try await Client(token: nil).postForm("oauth.v2.access", [
        "client_id": clientID, "code": code, "code_verifier": verifier, "redirect_uri": OAuth.redirect,
    ])
    if let team { try reply.check(team: team) }
    var session = try reply.session(clientID: clientID)
    session.cacheID = try OAuth.randomToken()
    if slot.owner != nil { session.account = await owner(of: session) }
    let lock = try lockSession()
    defer { close(lock) }
    try SavedState.saveSignIn(session, in: slot)
    Cache.removeAll()
}

/// Whom Slack says a new sign-in belongs to, or nil if it does not say. Asks with the new token alone:
/// without an `Access`, the client reads and writes no cache.
func owner(of session: Session) async -> String? {
    let me = try? await identify(client: Client(token: session.accessToken), cached: nil).get()
    return me.flatMap(accountKey)
}

/// Drops a sign-in that turned out to be connected in another slot. Providers can share one grant between
/// sign-ins of the same person, so revoking it here would end the other one as well.
func forget() throws {
    let lock = try lockSession()
    defer { close(lock) }
    try Keychain.delete()
    SavedState.forget()
    Cache.removeAll()
}

/// Always forgets the local session, even when Slack cannot be reached.
func logout() async throws {
    let lock = try lockSession()
    defer { close(lock) }
    let session = try? Keychain.load()
    try Keychain.delete()
    SavedState.forget()
    Cache.removeAll()
    guard let session else { return }
    do {
        let _: Ignored = try await Client(token: session.accessToken).postForm("auth.revoke", [:])
    } catch let error as SlackError where error.isSignedOut {
        return
    } catch {
        throw SlackError.usage("signed out on this Mac, but Slack may not have revoked access: \(describe(error))")
    }
}

// MARK: - Native UI

@MainActor
func openInBrowser(_ url: URL) -> Bool {
    #if SLACK_TESTS
    return TestHooks.open(url)
    #else
    NSWorkspace.shared.open(url)
    #endif
}

/// Opens Slack's page for creating the app, filled in from the manifest. Signs nobody in.
func setup() async throws {
    guard let url = OAuth.createAppURL, await openInBrowser(url) else {
        throw SlackError.usage("cannot open the browser")
    }
}

@MainActor
func askForClientID() throws -> String {
    guard CGSessionCopyCurrentDictionary() != nil else {
        throw SlackError.usage("set SLACK_CLIENT_ID to sign in without a desktop session")
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.mainMenu = editMenu()
    let (alert, field) = clientIDAlert()
    while true {
        app.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if OAuth.isClientID(text) {
                alert.window.orderOut(nil)
                return text
            }
            alert.informativeText = "That isn’t a Client ID. It looks like 1234567890.1234567890, "
                + "under Basic Information > App Credentials."
        case .alertSecondButtonReturn:
            if let url = OAuth.createAppURL { _ = openInBrowser(url) }
        default:
            throw SlackError.usage("sign-in cancelled")
        }
    }
}

@MainActor
func clientIDAlert() -> (NSAlert, NSTextField) {
    let alert = NSAlert()
    alert.messageText = "Connect to Slack"
    alert.informativeText = "Choose Create App to set up a Slack app in your workspace. "
        + "Then paste its Client ID from Basic Information > App Credentials."
    alert.addButton(withTitle: "Continue")
    alert.addButton(withTitle: "Create App")
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
    field.placeholderString = "Client ID"
    field.setAccessibilityLabel("Client ID")
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.window.level = .floating
    return (alert, field)
}

/// Command-V only works in the text field when a menu item provides it.
@MainActor
func editMenu() -> NSMenu {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let main = NSMenu()
    main.addItem(NSMenuItem())  // the first item is the application menu
    let holder = NSMenuItem()
    holder.submenu = edit
    main.addItem(holder)
    return main
}

// MARK: - Loopback callback

/// Listens on localhost only, for one OAuth redirect.
final class CallbackServer {
    var startURL: URL?
    private struct Connection {
        var descriptor: Int32
        var request = Data()
        var deadline = Date(timeIntervalSinceNow: 10)
    }

    private var listeners: [Int32] = []
    private var connections: [Connection] = []

    init() throws {
        // Browsers may resolve localhost to either address.
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_port = OAuth.port.bigEndian
        v4.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_port = OAuth.port.bigEndian
        v6.sin6_addr = in6addr_loopback
        try listen(AF_INET, &v4)
        try listen(AF_INET6, &v6)
        guard !listeners.isEmpty else { throw SlackError.usage("cannot listen on localhost:\(OAuth.port)") }
    }

    deinit {
        for descriptor in listeners + connections.map(\.descriptor) { close(descriptor) }
    }

    /// An address in use is fatal; an unavailable address family is not.
    private func listen<Address>(_ family: Int32, _ address: inout Address) throws {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return }
        configure(descriptor)
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<Address>.size))
            }
        }
        if bound == 0, Darwin.listen(descriptor, 16) == 0 {
            listeners.append(descriptor)
            return
        }
        let inUse = errno == EADDRINUSE
        close(descriptor)
        if inUse {
            throw SlackError.usage("localhost:\(OAuth.port) is in use; another sign-in may be open")
        }
    }

    private func configure(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Serves connections side by side, because browsers open idle ones speculatively.
    func waitForCode(state: String, timeout: TimeInterval = OAuth.timeout) throws -> String {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while deadline.timeIntervalSinceNow > 0 {
            var polls = (listeners + connections.map(\.descriptor)).map {
                pollfd(fd: $0, events: Int16(POLLIN), revents: 0)
            }
            guard poll(&polls, nfds_t(polls.count), 500) >= 0 || errno == EINTR else {
                throw SlackError.usage("cannot receive the Slack callback")
            }
            let ready = Set(polls.filter { $0.revents != 0 }.map(\.fd))

            var open: [Connection] = []
            var result: Result<String, SlackError>?
            for var connection in connections {
                guard ready.contains(connection.descriptor) else {
                    if connection.deadline.timeIntervalSinceNow > 0 { open.append(connection) }
                    else { close(connection.descriptor) }
                    continue
                }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = read(connection.descriptor, &buffer, buffer.count)
                if count > 0 { connection.request.append(contentsOf: buffer[..<count]) }
                if count > 0, let end = connection.request.range(of: Data("\r\n\r\n".utf8)) {
                    let answer = respond(to: connection.request[..<end.lowerBound], on: connection.descriptor, state: state)
                    if result == nil { result = answer }
                    close(connection.descriptor)
                } else if count > 0 && connection.request.count < 16_384 || count < 0 && errno == EAGAIN {
                    open.append(connection)
                } else {
                    close(connection.descriptor)
                }
            }
            connections = open
            if let result { return try result.get() }

            for listener in listeners where ready.contains(listener) {
                let descriptor = accept(listener, nil, nil)
                guard descriptor >= 0 else { continue }
                guard connections.count < 16 else { close(descriptor); continue }
                configure(descriptor)
                connections.append(Connection(descriptor: descriptor))
            }
        }
        throw SlackError.known("sign-in timed out; run `slack login` to try again", .signInTimeout)
    }

    /// Returns nil for anything that is not our redirect, so stray requests cannot end the sign-in.
    private func respond(to request: Data, on descriptor: Int32, state: String) -> Result<String, SlackError>? {
        let line = String(decoding: request.prefix { $0 != 0x0D }, as: UTF8.self).split(separator: " ")
        if line.count == 3, line[0] == "GET", line[1] == "/start", let url = startURL,
           String(decoding: request, as: UTF8.self).lowercased().components(separatedBy: "\r\n")
            .contains("host: localhost:\(OAuth.port)") {
            let response = "HTTP/1.1 302 Found\r\nLocation: \(url.absoluteString)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            let bytes = Array(response.utf8)
            _ = write(descriptor, bytes, bytes.count)
            return nil
        }
        guard line.count == 3, line[0] == "GET", line[1].hasPrefix("/"),
              let url = URLComponents(string: "http://localhost" + line[1]), url.path == OAuth.path else {
            reply(on: descriptor, status: "404 Not Found", text: "Not found.")
            return nil
        }
        func value(_ name: String) -> String? { firstNonEmpty(url.queryItems?.first { $0.name == name }?.value) }
        guard value("state") == state else {
            reply(on: descriptor, status: "400 Bad Request", text: "This sign-in link is not valid. Start again from Splack.")
            return nil
        }
        if let code = value("code") {
            reply(on: descriptor, status: "200 OK", text: "Slack approved the request. You can close this tab.")
            return .success(code)
        }
        reply(on: descriptor, status: "200 OK", text: "Slack sign-in was not completed. You can close this tab.")
        let denied = value("error") == "access_denied"
        return .failure(denied ? .known("sign-in cancelled in Slack", .signInDenied) : .usage("Slack did not approve the sign-in"))
    }

    private func reply(on descriptor: Int32, status: String, text: String) {
        let html = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>Splack</title><p>\(text)</p></html>"
        let response = """
            HTTP/1.1 \(status)\r
            Content-Type: text/html; charset=utf-8\r
            Content-Length: \(html.utf8.count)\r
            Content-Security-Policy: default-src 'none'\r
            Referrer-Policy: no-referrer\r
            Cache-Control: no-store\r
            Connection: close\r
            \r
            \(html)
            """
        let bytes = Array(response.utf8)
        _ = write(descriptor, bytes, bytes.count)
    }
}

// MARK: - Entry point

/// Uppercase ASCII letters and digits only, so an ID is always safe inside a URL.
func isSlackID(_ id: String, kinds: String) -> Bool {
    guard let kind = id.first, kinds.contains(kind), (2...64).contains(id.utf8.count) else { return false }
    return id.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
}

/// Message timestamps are IDs, such as 1712345678.123456. Never treat them as numbers.
func isTimestamp(_ text: String) -> Bool {
    var whole = 0
    var fraction = 0
    var separator = false
    for byte in text.utf8 {
        if byte == 46 {
            if separator { return false }
            separator = true
        } else if (48...57).contains(byte) {
            if separator { fraction += 1 } else { whole += 1 }
        } else {
            return false
        }
    }
    return separator && (1...16).contains(whole) && fraction == 6
}

/// A timestamp as whole microseconds, only for putting conversations in order. Exact, and nil when it
/// is malformed, zero or too large.
func microseconds(_ ts: String) -> UInt64? {
    guard isTimestamp(ts) else { return nil }
    // Always six decimals, so without the point the digits already count microseconds.
    guard let time = UInt64(ts.replacing(".", with: "")), time > 0 else { return nil }
    return time
}

#if SLACK_TESTS
/// Stands in for everything outside the process. slack_tests.swift sets these before running anything.
enum TestHooks {
    nonisolated(unsafe) static var protocols: [AnyClass] = []
    nonisolated(unsafe) static var keychains: [Int: Data] = [:]
    static var keychain: Data? {
        get { keychains[AccountSlot.number] }
        set { keychains[AccountSlot.number] = newValue }
    }
    nonisolated(unsafe) static var open: (URL) -> Bool = { _ in false }
    static let cache = FileManager.default.temporaryDirectory
        .appendingPathComponent("slack-tests-\(UUID().uuidString)", isDirectory: true)
    static var folder: URL { cache.deletingLastPathComponent().appendingPathComponent(AccountSlot.name(cache.lastPathComponent), isDirectory: true) }
    static let quota = cache.appendingPathExtension("quota")  // shared by every slot
    static let lock = cache.path + ".lock"
    static let support = cache.appendingPathExtension("support")  // must exist before anything is saved
}
#endif

/// Compares whole seconds, then microseconds, because a Double cannot hold every timestamp exactly.
func isEarlier(_ left: String, _ right: String) -> Bool {
    func parts(_ ts: String) -> (UInt64, UInt64) {
        var seconds: UInt64 = 0
        var micros: UInt64 = 0
        var fraction = false
        for byte in ts.utf8 {
            if byte == 46 {
                if fraction { break }
                fraction = true
            } else if (48...57).contains(byte) {
                let digit = UInt64(byte - 48)
                if fraction { micros = micros &* 10 &+ digit } else { seconds = seconds &* 10 &+ digit }
            }
        }
        return (seconds, micros)
    }
    return parts(left) < parts(right)
}

func later(_ ts: String, by seconds: UInt64) -> String {
    let parts = ts.split(separator: ".")
    return "\((UInt64(parts[0]) ?? 0) + seconds).\(parts[1])"
}

enum Command {
    case setup
    case login(String?, team: String?, newSlot: Bool)
    case logout
    case forget
    case list(ListMode)
    case emoji
    case sync
    case history(String, HistoryRange)
    case replies(String, thread: String, from: String?)
    case send(String, mentions: [String])
    case reply(String, thread: String, mentions: [String], broadcast: Bool)
    case edit(String, ts: String, parts: Bool)
    case delete(String, ts: String)
    case react(String, ts: String, name: String, add: Bool)
    case huddle(String, browserOnly: Bool)

    private static let usage = """
        usage: slack setup | login [CLIENT_ID [--team=TEAM_ID or --new]] | logout | forget | list [--refresh or --resume] | sync | emoji | history ROOM [--before=TS or --around=TS] | replies ROOM THREAD [--from=TS] | \
        send ROOM [--mentions=ID,ID] | reply ROOM THREAD [--mentions=ID,ID] [--broadcast] | edit ROOM TS [--parts] | delete ROOM TS | react ROOM TS EMOJI | unreact ROOM TS EMOJI | huddle ROOM
        """

    init(_ arguments: [String]) throws {
        switch (arguments.first, arguments.count) {
        case ("setup", 1): self = .setup
        case ("login", 1): self = .login(nil, team: nil, newSlot: false)
        case ("login", 2), ("login", 3):
            guard OAuth.isClientID(arguments[1]) else {
                throw SlackError.usage("CLIENT_ID must look like 1234567890.1234567890")
            }
            let option = arguments.dropFirst(2).first
            let team = option == "--new" ? nil : try Self.team(option)
            self = .login(arguments[1], team: team, newSlot: option != nil)
        case ("logout", 1): self = .logout
        case ("forget", 1): self = .forget
        case ("list", 1): self = .list(.full)
        case ("list", 2):
            guard let mode = ListMode(rawValue: arguments[1]), mode != .full else { throw SlackError.usage(Self.usage) }
            self = .list(mode)
        case ("emoji", 1): self = .emoji
        case ("sync", 1): self = .sync
        case ("history", 2), ("history", 3):
            self = .history(try Self.channel(arguments[1]), try Self.range(arguments.dropFirst(2).first))
        case ("replies", 3), ("replies", 4):
            let thread = try Self.timestamp(arguments[2])
            var from: String?
            if arguments.count == 4 {
                let flag = "--from="
                guard arguments[3].hasPrefix(flag) else { throw SlackError.usage(Self.usage) }
                let ts = try Self.timestamp(String(arguments[3].dropFirst(flag.count)))
                guard isEarlier(thread, ts) else { throw SlackError.usage(Self.usage) }
                from = ts
            }
            self = .replies(try Self.channel(arguments[1]), thread: thread, from: from)
        case ("send", 2), ("send", 3):
            self = .send(try Self.channel(arguments[1]), mentions: try Self.mentions(arguments.dropFirst(2).first))
        case ("reply", 3...5):
            let broadcast = arguments.last == "--broadcast"
            let options = arguments.dropFirst(3).dropLast(broadcast ? 1 : 0)
            guard options.count <= 1 else { throw SlackError.usage(Self.usage) }
            self = .reply(
                try Self.channel(arguments[1]), thread: try Self.timestamp(arguments[2]),
                mentions: try Self.mentions(options.first), broadcast: broadcast)
        case ("edit", 3),
             ("edit", 4) where arguments[3] == "--parts":
            self = .edit(try Self.channel(arguments[1]), ts: try Self.timestamp(arguments[2]), parts: arguments.count == 4)
        case ("delete", 3): self = .delete(try Self.channel(arguments[1]), ts: try Self.timestamp(arguments[2]))
        case ("react", 4), ("unreact", 4):
            guard let name = reactionName(arguments[3]) else {
                throw SlackError.usage("EMOJI must be an emoji or a Slack name such as thumbsup")
            }
            self = .react(
                try Self.channel(arguments[1]), ts: try Self.timestamp(arguments[2]), name: name,
                add: arguments[0] == "react")
        case ("huddle", 2), ("web-huddle", 2):
            self = .huddle(try Self.channel(arguments[1]), browserOnly: arguments[0] == "web-huddle")
        default: throw SlackError.usage(Self.usage)
        }
    }

    private static func range(_ argument: String?) throws -> HistoryRange {
        guard let argument else { return .latest }
        let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        switch (parts[0], parts.count) {
        case ("--before", 2): return .before(try timestamp(parts[1]))
        case ("--around", 2): return .around(try timestamp(parts[1]))
        default: throw SlackError.usage(Self.usage)
        }
    }

    private static func team(_ argument: String?) throws -> String? {
        guard let argument else { return nil }
        let option = "--team="
        guard argument.hasPrefix(option) else { throw SlackError.usage(Self.usage) }
        let id = String(argument.dropFirst(option.count))
        guard OAuth.isTeamID(id) else {
            throw SlackError.usage("--team takes a Slack workspace ID such as T0123456789")
        }
        return id
    }

    /// An empty list means nobody, so a caller can always pass the option.
    private static func mentions(_ argument: String?) throws -> [String] {
        guard let argument else { return [] }
        let option = "--mentions="
        guard argument.hasPrefix(option) else { throw SlackError.usage(Self.usage) }
        guard argument != option else { return [] }
        var ids: [String] = []
        for id in argument.dropFirst(option.count).split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            guard isSlackID(id, kinds: "UW"), id != "USLACKBOT" else {
                throw SlackError.usage("--mentions takes user IDs such as U0123456789, separated by commas")
            }
            if !ids.contains(id) { ids.append(id) }
        }
        guard ids.count <= Limit.mentions else {
            throw SlackError.usage("a message can mention at most \(Limit.mentions) people")
        }
        return ids
    }

    private static func timestamp(_ text: String) throws -> String {
        guard isTimestamp(text) else {
            throw SlackError.usage("message ID must be a `ts` or `thread` value from `slack history`")
        }
        return text
    }

    private static func channel(_ id: String) throws -> String {
        guard isSlackID(id, kinds: "CDG") else {
            throw SlackError.usage("ROOM must be a conversation ID from `slack list`")
        }
        return id
    }
}

extension AccountCommand {
    func access() async throws -> Access {
        let access = try await confirmedAccess()
        QuotaLog.current?.belongs(to: access.quota)
        return access
    }

    /// For a read that may make no other request. Nil if the token must be refreshed or the account confirmed first.
    func savedAccess() throws -> Access? {
        guard environmentToken() == nil else { return nil }
        guard let session = try Keychain.load() else { throw SlackError.known("not signed in; run `slack login`", .signedOut) }
        let access = Access(session)
        guard let owner = access.account else { return nil }
        try check(owner)
        let saved = access.keeping(access.cache)
        guard !needsRefresh(session), let quota = saved.quota else { return nil }
        QuotaLog.current?.belongs(to: quota)
        return saved
    }

    private func confirmedAccess() async throws -> Access {
        let access = try await currentAccess()
        guard account != nil || arguments.first == "list" && (access.needsAccount || access.account != nil) else {
            return access.keeping(access.cache)
        }
        if let owner = access.account { try check(owner) }
        var cache = access.cache
        let known = cache.people.identity
        let client = Client(access)
        let me: Identity
        if access.needsAccount {
            me = try await confirmAccount(access, client: client)
        } else {
            // Cached names may be stale or missing. Never let their identity
            // override the account that Slack confirmed for this session.
            let trusted = access.account == nil || known.flatMap(accountKey) == access.account
            let result = await identify(client: client, cached: trusted ? known : nil)
            if let owner = access.account {
                me = try result.get()
                guard accountKey(me) == owner else { throw Changed() }
            } else {
                guard case .success(let identity) = result else { throw Changed() }
                me = identity
            }
        }
        let confirmed = accountKey(me)
        try check(confirmed)
        // Confirmed above, so the command need not ask Slack again. Whatever saves the cache keeps it.
        if known?.team_id != me.team_id || known?.user_id != me.user_id { cache.remember(me) }
        return access.keeping(cache, confirmed: confirmed)
    }
}

/// The slot applies to everything the command does, including its refreshes and uploads.
func run(_ input: [String]) async -> Output {
    guard let (slot, arguments) = try? AccountSlot.split(input, provider: SavedState.provider) else {
        return Output(error: AccountSlot.Invalid.message)
    }
    return await AccountSlot.$number.withValue(slot) {
        let log = QuotaLog()
        var output = await QuotaLog.$current.withValue(log) {
            await SignInSlot.watching(arguments) { await runInSlot(arguments) }
        }
        log.describe(&output)
        return output
    }
}

private func runInSlot(_ input: [String]) async -> Output {
    do {
        let request = try AccountCommand(input)
        if let shots = try Shots.run(request) { return Output(shots: shots) }
        let (arguments, seen) = try SignInSlot.split(request.arguments)
        let restore = try KeychainPolicy.begin(arguments)
        defer { KeychainPolicy.end(restore) }
        if arguments == ["unlock"] {
            guard try Keychain.load() != nil else { throw SlackError.known("not signed in; run `slack login`", .signedOut) }
            return Output()
        }
        if let command = try SavedState.Command(request) {
            guard environmentToken() == nil else {
                throw SlackError.usage("drafts and history are not saved while SLACK_TOKEN is set")
            }
            return try SavedState.run(command, request)
        }
        if let result = try await slackFeature(request) { return result }
        let command = try Command(arguments)
        switch command {
        case .setup:
            try await setup()
            return Output()
        case .login(let clientID, let team, let newSlot):
            try await login(clientID: clientID, team: team, newSlot: newSlot, reconnect: request.reconnect, seen: seen)
            return Output()
        case .logout:
            try await logout()
            return Output()
        case .forget:
            try forget()
            return Output()
        default:
            return try await runSignedIn(command, request: request)
        }
    } catch is AccountCommand.Changed {
        return Output(error: AccountCommand.Changed.message, accountChanged: true)
    } catch is KeychainPolicy.ApprovalRequired {
        return Output(error: "Slack needs Keychain access. Open Settings → Accounts to reconnect.", needsApproval: true)
    } catch {
        return Output(failure: error)
    }
}

func runSignedIn(_ command: Command, request: AccountCommand) async throws -> Output {
    // Reject bad input before touching the Keychain or the network.
    var text = ""
    var plan = SyncRequest()
    switch command {
    case .sync:
        guard let request = SyncRequest.read(),
              request.isValid(room: { isSlackID($0, kinds: "CDG") }, thread: { isTimestamp($1) }, time: isTimestamp, gap: isEarlier)
        else { throw SlackError.usage("sync takes its plan as JSON on stdin") }
        guard !request.fast || request.isSingleRead else {
            throw SlackError.usage("a fast sync takes one conversation or thread with the time of its newest known message")
        }
        plan = request
    case .send(_, let mentions), .reply(_, _, let mentions, _): text = try readMessage(mentions: mentions)
    case .edit(_, _, let parts): text = try readEdit(parts: parts)
    default: break
    }
    if plan.fast {
        guard let access = try request.savedAccess() else { return Output(fastUnavailable: true) }
        let client = Client(access)
        var output = await fastRead(plan, client: client, cache: access.cache)
        output.limits = client.limits
        return output
    }
    let access = try await request.access()
    let client = Client(access)

    /// The methods to leave alone, besides whatever the command itself reports, and what the reads say about the quota.
    func noting(_ output: Output) -> Output {
        var output = output
        output.limits = client.limits
        if client.sawLargePage && access.quota != nil { output.slackEligible = true }
        return output
    }

    // The optional read-only server checks the result as well as binding the request. Use the
    // identity confirmed for this token, even if someone has since signed in to the same slot.
    func read(_ output: Output, in channel: String) -> Output {
        var result = noting(output)
        guard request.account != nil else { return result }
        result.account = access.account
        result.readRoom = channel
        return result
    }

    switch command {
    case .setup, .login, .logout, .forget:
        return Output()  // handled by run
    case .list(let mode):
        var output = await list(mode, client: client, cache: access.cache)
        // Only the app behind the very session that made this list, and only once Slack confirmed whose it is.
        if let id = access.clientID, OAuth.isClientID(id), output.slackTeam != nil, access.account == output.account {
            output.slackClient = id
        }
        return noting(output)
    case .sync:
        return noting(await sync(plan, client: client, cache: access.cache))
    case .emoji:
        return await listEmoji(client: client, cache: access.cache)
    case .history(let channel, let range):
        return read(await history(channel: channel, range: range, client: client, cache: access.cache), in: channel)
    case .replies(let channel, let thread, let from):
        return read(await replies(channel: channel, thread: thread, from: from, client: client, cache: access.cache), in: channel)
    case .send(let channel, _):
        return await send(channel: channel, text: text, client: client)
    case .reply(let channel, let thread, _, let broadcast):
        return await send(channel: channel, thread: thread, broadcast: broadcast, text: text, client: client)
    case .edit(let channel, let ts, _):
        return await edit(channel: channel, ts: ts, text: text, client: client)
    case .delete(let channel, let ts):
        return await delete(channel: channel, ts: ts, client: client)
    case .react(let channel, let ts, let name, let add):
        return await react(channel: channel, ts: ts, name: name, add: add, client: client)
    case .huddle(let channel, let browserOnly):
        try await openHuddle(channel: channel, client: client, cache: access.cache, browserOnly: browserOnly)
        return Output()
    }
}

#if !SLACK_TESTS
let output = await run(Array(CommandLine.arguments.dropFirst()))
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
var line = try encoder.encode(output)
line.append(0x0A)
try? FileHandle.standardOutput.write(contentsOf: line)
exit(output.error.isEmpty ? 0 : 1)
#endif
