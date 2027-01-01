// Google Chat API helper. See docs/GOOGLE.md and scripts/build-helpers.sh.
import AppKit
import CryptoKit
import Foundation
import Security
import UniformTypeIdentifiers

private let sharedDecoder = JSONDecoder()
private let sharedEncoder = JSONEncoder()
private let formCharacters = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
private let shortcodeRegex = #/(?i:https?):\/\/\S+|:([a-z_]+):/#
private let mentionMarkup = #/<\s*(?:users\/|chat-user)[^<>]*>?/#.ignoresCase().matchingSemantics(.unicodeScalar)

// MARK: - Limits

enum Limit {
    static let messages = 40
    static let threadMessages = 200
    static let recentReplies = 4  // of one thread, with `history`
    static let recentRepliesTotal = 24
    static let recentRepliesBytes = 64 * 1024  // as JSON
    static let messagePageSize = 100  // of an open conversation, which is read often
    static let threadPageSize = 200
    static let syncPageSize = 200  // the app ignores a longer page
    static let unreadPageSize = 1_000  // Google's maximum, with only the few fields the check needs
    static let messagePages = 6
    static let rooms = 1_000
    static let roomPages = 10
    static let memberLookups = 200  // unnamed conversations per run
    static let staleLookups = 10  // refreshes per run, so a cached list stays fast
    static let unreadLookups = 100  // most recently active conversations per run
    static let refreshMemberLookups = 10  // the same for `list --refresh`, which runs often
    static let refreshUnreadLookups = 30
    static let reactionLookups = 10  // per run; Google allows 15 reads a second in one space
    static let earlyReactionLookups = 15 - messagePages  // beside the pages, so both together stay within that
    static let concurrentLookups = 16
    static let memberPages = 3
    static let rosterLifetime: TimeInterval = 24 * 3600
    static let cachedRosters = 100
    static let cachedReactions = 500
    static let cachedRooms = 1_000
    static let cachedUnread = 1_000
    static let nameLifetime: TimeInterval = 7 * 24 * 3600
    static let cachedUsers = 10_000
    static let cacheBytes = 32 * 1024 * 1024
    static let responseBytes = 8 * 1024 * 1024
    static let retrySeconds = 24 * 3600  // the longest wait passed on
    static let retryDefault = 60  // for a rate limit that does not say
    static let retryJitter = 0...3  // added to every wait, so that clients do not all return at once
    static let sendBytes = 32_000  // Google Chat's maximum message size
    static let mentions = 50  // people chosen with --mentions
    static let userIDDigits = 64
    static let textCharacters = 8_000
    static let nameCharacters = 200
    static let fileNameCharacters = 120
    static let uploadBytes = 200 * 1024 * 1024  // Google Chat's maximum
    static let copyBytes = 1024 * 1024  // held in memory at a time
    static let transferSeconds: TimeInterval = 3_600
}

// MARK: - Output

struct Room: Encodable, Sendable {
    var id: String
    var name: String
    var dm: Bool
    var group: Bool  // a direct message with several people
    var user: String  // the other person in a one-to-one message, or empty
    var unread: Bool
    var active: String?  // when something was last posted, comparable as text
    var read: String? = nil  // when it was last read anywhere, in the same form
}

struct Reaction: Encodable, Sendable {
    var name: String
    var count: UInt
    var glyph: String  // empty for custom emoji
    var mine: Bool
}

struct Message: Encodable, Sendable {
    var ts: String
    var created: String  // The resource name in ts has no chronological order.
    var createTime: String?  // Keep every fractional digit for history boundaries.
    var thread: String
    var user: String
    var author: String
    var date: String  // local, yyyy-MM-dd
    var time: String
    var text: String
    var files: [FileInfo]
    var reactions: [Reaction]
    var replies: UInt
    var mine: Bool
    var mentioned: Bool
    var participating: Bool
    var edited: Bool?
    var formatted: String?
    var editing: String?
    var reply: Bool? = nil  // true for a reply in a thread
    var personal: Bool? = nil  // true when `mentioned` is about you and not only "@all"
}

struct FileInfo: Encodable, Sendable {
    var id: String
    var name: String
    var size: UInt  // always 0: Google does not report sizes
    var image: Bool?
}

struct Output: Encodable, Sendable {
    var error = ""
    var rooms: [Room] = []
    var roomsTruncated: Bool?  // only from `list`, when there are more pages than the app can show
    var messages: [Message] = []
    var sent: Receipt?
    var account: String?
    var accountName: String?  // only from `list`: the organization or person, to tell several sign-ins apart
    var needsApproval: Bool?
    var accountChanged: Bool?
    var signInSeen: String?  // only from an unbound `list` or `unlock` that failed, or a `list` without rooms: see SeenSession
    var errorCode: ErrorCode?  // what `error` means, when the app has better advice than a command to run
    var clientRefused: Bool?  // only from `login` by client ID: Google wants the client file instead
    var check: String?  // only from `check`: a ConnectionCheck
    var active: String?  // only from `history`: when the newest message was posted, as in Room
    var hasMore: Bool?
    var googleReplies: [Message]?  // only from the latest `history`: the newest replies of its threads, oldest first
    var pages: [SyncPage]?  // only from `sync`
    var clock: String?  // only from the first `sync`: messages after this time are new
    var googleUnread: [GoogleUnread]?  // only from `sync` with hints: what Google itself lists as unread, newest first
    var googleUnreadComplete: Bool?  // all pages of Google's searchable unread messages were checked
    var hintsFailed: Bool?  // only from `sync`: the unread search is unavailable or failed this time
    var partial: Bool?  // only from `sync`: `error` is about single conversations, and everything else went well
    var fastUnavailable: Bool?  // only from a fast `sync`: nothing was asked, because ordinary sync has to go first
    var hintsRetryAfter: Int?  // seconds before another unread search, independent of ordinary messages
    var savedDrafts: String?  // from `state-load` or a conflicting draft save
    var savedHistory: String?
    var draftsRevision: String?  // from `state-load` and `state-save`: see SavedState.Item
    var historyRevision: String?
    var stateConflict: Bool?  // `state-save` changed nothing, because the saved copy is not the expected one
    var shots: [Shot]?  // only from `shots`: attachments waiting in the composer
    var thumbnail: String?  // `thumbnail` or `preview`: one PNG in base64
}

// MARK: - Errors

/// Descriptions never include tokens, message bodies or request URLs.
enum GoogleError: Error {
    case usage(String)
    case known(String, ErrorCode)
    case rateLimited(method: String, retryAfter: Int)
    /// HTTP 503 with a time to come back. Unlike a rate limit, the request may have been carried out.
    case unavailable(method: String, code: String?, retryAfter: Int)
    case api(method: String, code: String, reason: String?)
    case http(method: String, status: Int)
    case network(method: String, reason: String)
    case tooLarge(method: String)
    case badResponse(method: String)

    var text: String {
        switch self {
        case .usage(let message), .known(let message, _):
            return message
        case .rateLimited(let method, let seconds):
            return "rate limited by Google (\(method)); retry after \(seconds)s"
        case .unavailable(_, _, let seconds):
            return withoutDelay.text + "; retry after \(seconds)s"
        case .api(let method, let code, let reason):
            return "Google error (\(method)): \(code)" + (reason.map { " \($0)" } ?? "") + hint
        case .http(let method, let status):
            return "Google returned HTTP \(status) (\(method))"
        case .network(let method, let reason):
            return "network error (\(method)): \(reason)"
        case .tooLarge(let method):
            return "Google response too large (\(method))"
        case .badResponse(let method):
            return "unexpected response from Google (\(method))"
        }
    }

    /// The same failure without advice to try again, for a message that may already have been posted.
    var withoutDelay: GoogleError {
        switch self {
        case .unavailable(let method, let code, _):
            return code.map { .api(method: method, code: $0, reason: nil) } ?? .http(method: method, status: 503)
        case .rateLimited(let method, _):
            return .usage("The second request was rate limited by Google (\(method))")
        default: return self
        }
    }

    var delay: Int? {
        switch self {
        case .rateLimited(_, let seconds), .unavailable(_, _, let seconds): return seconds
        default: return nil
        }
    }

    /// Several lookups can be in flight together. A revoked sign-in stops all of them;
    /// otherwise keep the longest wait, even when the shorter one finished first.
    static func combining(_ first: GoogleError?, _ second: GoogleError?) -> GoogleError? {
        guard let first else { return second }
        guard let second else { return first }
        if first.isSignedOut { return first }
        if second.isSignedOut { return second }
        if first.delay != second.delay { return (first.delay ?? -1) > (second.delay ?? -1) ? first : second }
        return first.code == nil && second.code != nil ? second : first
    }

    private var hint: String {
        guard case .api(let method, let code, let reason) = self else { return "" }
        if reason == "SERVICE_DISABLED" { return "; enable the Google Chat API in your Google Cloud project" }
        if self.code != nil { return "; run `google login`" }
        if method == "messages.delete", ["FAILED_PRECONDITION", "INVALID_ARGUMENT"].contains(code) {
            return "; a message with thread replies cannot be deleted from here"
        }
        if code == "NOT_FOUND", method == "messages.create" {
            return "; the conversation or thread is gone, or the Chat app is not configured (see GOOGLE.md)"
        }
        return ""
    }

    var code: ErrorCode? {
        switch self {
        case .known(_, let code): return code
        case .api(_, _, "ACCESS_TOKEN_SCOPE_INSUFFICIENT") where !isSignedOut: return .permissionMissing
        default: return isSignedOut ? .signedOut : nil
        }
    }

    /// Google no longer accepts the token.
    var isSignedOut: Bool {
        guard case .api(_, let code, _) = self else { return false }
        return ["UNAUTHENTICATED", "invalid_grant", "invalid_token"].contains(code)
    }

    /// Whether further reads would meet the same failure: no connection, a wait, or access that ended for the whole
    /// account. Anything else can be about a single conversation.
    var stopsReads: Bool {
        switch self {
        case .network, .rateLimited, .unavailable, .api(_, _, "SERVICE_DISABLED"): return true
        default: return code != nil
        }
    }

    /// Google did not accept the OAuth client itself, rather than the person or the code.
    var isClientRefusal: Bool {
        guard case .api("token", let code, let reason) = self else { return false }
        return ["invalid_client", "unauthorized_client"].contains(code) || reason == Failure.missingSecret
    }

    /// The server may have acted on the request even though we saw no valid reply.
    var isAmbiguous: Bool {
        switch self {
        case .network, .tooLarge, .badResponse, .unavailable: return true
        case .http(_, let status): return status >= 500
        case .api(_, let code, _): return ["INTERNAL", "UNAVAILABLE", "DEADLINE_EXCEEDED", "UNKNOWN"].contains(code)
        case .usage, .known, .rateLimited: return false
        }
    }
}

func describe(_ error: any Error) -> String {
    (error as? GoogleError)?.text ?? (error as? SavedState.Failure)?.text ?? (error as? Shots.Failure)?.text
        ?? "internal error"
}

func errorCodeOf(_ error: any Error) -> ErrorCode? { (error as? GoogleError)?.code }

// MARK: - Google payloads

/// The Chat API nests `error` in an object; the OAuth endpoints send a plain string.
struct Failure: Decodable {
    struct Detail: Decodable { var reason: String? }
    struct Body: Decodable {
        var status: String?
        var details: [Detail]?
    }

    /// The older form of `details`, which some Google APIs still send.
    private struct Legacy: Decodable { var errors: [Detail]? }

    var code: String?
    var reason: String?
    private var reasons: [String] = []

    /// Whether a 403 is a rate limit. Most say that access was denied, so only known codes count.
    var isRateLimit: Bool {
        code == "RESOURCE_EXHAUSTED"
            || reasons.contains { ["RATE_LIMIT_EXCEEDED", "rateLimitExceeded", "userRateLimitExceeded"].contains($0) }
    }

    /// Google reports a missing client secret as a plain `invalid_request`; only the description tells.
    static let missingSecret = "client_secret_missing"

    private enum Key: String, CodingKey { case error, error_description }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if let text = try? container.decode(String.self, forKey: .error) {
            code = text
            // The description itself is never kept or shown.
            if text == "invalid_request",
               let description = try? container.decode(String.self, forKey: .error_description),
               description.hasPrefix("client_secret is missing") {
                reason = Self.missingSecret
            }
        } else {
            let body = try container.decode(Body.self, forKey: .error)
            code = body.status
            let details = body.details?.compactMap(\.reason) ?? []
            reason = details.first
            let legacy = try? container.decode(Legacy.self, forKey: .error)
            reasons = details + (legacy?.errors?.compactMap(\.reason) ?? [])
        }
    }
}

/// Google omits an empty array. Only the requested fields can stand for a successful page:
/// an error object or a null list must never clear the Inbox or mark conversations as gone.
private struct PageField: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

func readPage<Item: Decodable>(
    _ type: Item.Type, named name: String, from decoder: any Decoder, paged: Bool = true
) throws -> ([Item], String?) {
    let page = try decoder.container(keyedBy: PageField.self)
    var items: [Item] = []
    var token: String?
    for field in page.allKeys {
        if field.stringValue == name { items = try page.decode([Item].self, forKey: field) }
        else if paged && field.stringValue == "nextPageToken" { token = try page.decode(String.self, forKey: field) }
        else { throw DecodingError.dataCorruptedError(forKey: field, in: page, debugDescription: "unexpected list field") }
    }
    return (items, token)
}

struct Space: Decodable, Sendable {
    var name: String
    var spaceType: String?
    var displayName: String?
    var lastActiveTime: String?
}

struct SpacePage: Decodable {
    static let fields = "nextPageToken,spaces(name,spaceType,displayName,lastActiveTime)"
    var spaces: [Space]
    var nextPageToken: String?

    init(from decoder: any Decoder) throws {
        (spaces, nextPageToken) = try readPage(Space.self, named: "spaces", from: decoder)
    }
}

struct User: Decodable, Sendable {
    var name: String?
    var displayName: String?
    var type: String?
}

struct MemberPage: Decodable, Sendable {
    struct Membership: Decodable, Sendable { var member: User? }
    static let fields = "nextPageToken,memberships(member(name,displayName,type))"
    var memberships: [Membership]?
    var nextPageToken: String?
}

struct Emoji: Codable, Sendable {
    struct Custom: Codable, Sendable { var emojiName: String?; var uid: String? }
    var unicode: String?
    var customEmoji: Custom?

    /// Identifies the emoji: Unicode without variation selectors, so "❤" equals "❤️", or a custom name.
    var key: String? {
        if let unicode = firstNonEmpty(unicode) { return withoutVariation(unicode) }
        return firstNonEmpty(customEmoji?.emojiName?.trimmingCharacters(in: [":"]))
    }

    /// The shortcode where Splack knows one, else the emoji or custom name itself.
    var name: String? {
        guard firstNonEmpty(unicode) != nil else { return key }
        return shortcodes.first { withoutVariation($0.value) == key }?.key ?? unicode
    }
}

struct RawReaction: Codable, Sendable {
    var name: String?
    var emoji: Emoji?
}

struct ReactionPage: Decodable, Sendable {
    static let fields = "reactions(name,emoji(unicode,customEmoji/emojiName))"
    var reactions: [RawReaction]?
}

struct ReadState: Decodable, Sendable {
    var lastReadTime: String?
}

struct RawMessage: Decodable {
    struct Thread: Codable { var name: String? }
    struct Mention: Decodable { var user: User? }
    struct Annotation: Decodable { var userMention: Mention? }
    struct Attachment: Decodable {
        struct Media: Codable { var resourceName: String?; var attachmentUploadToken: String? }
        struct Drive: Decodable { var driveFileId: String? }
        static let fields = "attachment(name,contentName,contentType,source,attachmentDataRef/resourceName,"
            + "driveDataRef/driveFileId)"

        var name: String?
        var contentName: String?
        var contentType: String?
        var source: String?
        var attachmentDataRef: Media?
        var driveDataRef: Drive?
    }
    struct Gif: Decodable { var uri: String? }
    struct Summary: Decodable { var emoji: Emoji?; var reactionCount: Int? }
    struct Snapshot: Decodable { var text: String? }
    struct Quote: Decodable { var quotedMessageSnapshot: Snapshot? }

    static let fields = "name,sender(name,displayName,type),createTime,lastUpdateTime,text,formattedText,fallbackText,thread/name,threadReply,"
        + "annotations/userMention/user/name,\(Attachment.fields),attachedGifs/uri,"
        + "emojiReactionSummaries(reactionCount,emoji(unicode,customEmoji/emojiName)),"
        + "quotedMessageMetadata/quotedMessageSnapshot/text"

    var name: String?
    var sender: User?
    var createTime: String?
    var lastUpdateTime: String?
    var text: String?
    var formattedText: String?
    var fallbackText: String?
    var thread: Thread?
    var threadReply: Bool?
    var annotations: [Annotation]?
    var attachment: [Attachment]?
    var attachedGifs: [Gif]?
    var emojiReactionSummaries: [Summary]?
    var quotedMessageMetadata: Quote?

    /// Nil when there are no reactions.
    var reactionSummary: String? {
        firstNonEmpty((emojiReactionSummaries ?? []).map { "\($0.emoji?.key ?? "")=\($0.reactionCount ?? 0)" }
            .joined(separator: " "))
    }

    var mentions: [String] { (annotations ?? []).compactMap(\.userMention?.user?.name) }
}

/// What the replies to one message add up to.
struct ThreadSummary {
    var replies: UInt = 0
    var involvesMe = false

    /// "@all" is not personal, so it does not make a thread yours.
    mutating func add(_ message: RawMessage, me: String) {
        if message.threadReply == true { replies += 1 }
        if message.sender?.name == me || message.mentions.contains(me) { involvesMe = true }
    }
}

struct MessagePage: Decodable {
    static let fields = "nextPageToken,messages(\(RawMessage.fields))"
    static let unreadFields = "messages(sender/name,threadReply,annotations/userMention/user/name)"
    var messages: [RawMessage]
    var nextPageToken: String?

    init(from decoder: any Decoder) throws {
        (messages, nextPageToken) = try readPage(RawMessage.self, named: "messages", from: decoder)
    }
}

/// The reply to an upload, passed back unchanged to attach the file to a message.
struct Uploaded: Codable { var attachmentDataRef: RawMessage.Attachment.Media }

/// The syntax in which <users/123> is a mention. Unless a request names one, the Cloud project's setting applies.
let chatMarkup = "MARKUP_SYNTAX_CHAT"
let markdownMarkup = "MARKUP_SYNTAX_MARKDOWN"

/// Chosen people use Chat's <users/...> syntax, which differs from
/// Markdown. Keep raw Chat tags on that same checked path.
func googlePost(_ text: String, mentions: [String]?) -> (text: String, markup: String?) {
    guard let mentions else { return (text, nil) }
    guard ChatFormatting.usesMarkdown(text) else { return (text, chatMarkup) }
    if mentions.isEmpty && !text.utf8.contains(60) && !text.contains("&#") && !text.localizedCaseInsensitiveContains("&lt;") {
        return (text, markdownMarkup)
    }
    return (ChatFormatting.chat(text), chatMarkup)
}

struct PostBody: Encodable {
    var text: String?
    var markupSyntax: String?
    var thread: RawMessage.Thread?
    var attachment: [Uploaded]?
}

struct Posted: Decodable {
    var name: String
    var thread: RawMessage.Thread?
    var createTime: String?
    var attached: Int?  // when the reply lists the attachments

    private struct Attached: Decodable { var name: String? }
    private enum Key: CodingKey { case name, thread, createTime, attachment }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        name = try values.decode(String.self, forKey: .name)
        thread = try values.decodeIfPresent(RawMessage.Thread.self, forKey: .thread)
        // An optional display field must never trigger a retry of a successful send.
        createTime = try? values.decode(String.self, forKey: .createTime)
        attached = (try? values.decode([Attached].self, forKey: .attachment))?.count
    }
}

struct EditBody: Encodable { var text: String; var markupSyntax: String? }

struct Ignored: Decodable {}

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

func body(of message: RawMessage) -> String {
    var parts: [String] = []
    if let text = firstNonEmpty(message.text, message.fallbackText) {
        parts.append(text)
    } else if let quoted = firstNonEmpty(message.quotedMessageMetadata?.quotedMessageSnapshot?.text) {
        parts.append("[forwarded] " + quoted)
    }
    for file in message.attachment ?? [] where fileInfo(file) == nil {
        let link = firstNonEmpty(file.driveDataRef?.driveFileId)
            .flatMap { $0.wholeMatch(of: #/[A-Za-z0-9_\-]{1,200}/#) == nil ? nil : $0 }
            .map { " https://drive.google.com/open?id=\($0)" }
        parts.append("[file: \(safeFileName(file.contentName))\(link ?? "")]")
    }
    for gif in message.attachedGifs ?? [] {
        parts.append(firstNonEmpty(gif.uri).map { "[GIF: \($0)]" } ?? "[GIF]")
    }
    if parts.isEmpty && (message.attachment ?? []).isEmpty { parts.append("[card]") }
    return clean(parts.joined(separator: "\n"), limit: Limit.textCharacters, keepLines: true)
}

/// A file that `download` can fetch. Drive files need Drive permission, so they are left out.
func fileInfo(_ file: RawMessage.Attachment) -> FileInfo? {
    guard let id = file.name, messageID(ofFile: id) != nil, file.source != "DRIVE_FILE",
          firstNonEmpty(file.attachmentDataRef?.resourceName) != nil else { return nil }
    return FileInfo(id: id, name: safeFileName(file.contentName), size: 0, image: PictureKind(file) == nil ? nil : true)
}

/// One path component without control characters, hidden-file dots, or marks that disguise an extension.
func safeFileName(_ candidate: String?) -> String {
    let visible = String(String.UnicodeScalarView((candidate ?? "").unicodeScalars.filter { scalar in
        !scalar.properties.isBidiControl && scalar != "\u{2028}" && scalar != "\u{2029}"
    }))
    let name = clean(visible, limit: Limit.textCharacters)
        .replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: ":", with: "-")
        .trimmingCharacters(in: .whitespaces)
        .drop { $0 == "." }
    guard !name.isEmpty else { return "Untitled" }
    guard name.count > Limit.fileNameCharacters else { return String(name) }
    // Shorten the stem, so the extension still tells the truth.
    let suffix = (String(name) as NSString).pathExtension
    guard !suffix.isEmpty, suffix.count <= 16 else { return String(name.prefix(Limit.fileNameCharacters)) }
    return name.prefix(Limit.fileNameCharacters - suffix.count - 1) + "." + suffix
}

/// The shortcodes Splack draws and inserts. Google Chat itself uses Unicode emoji.
let shortcodes: KeyValuePairs<String, String> = [
    "thumbsup": "👍", "thumbsdown": "👎", "heart": "❤️", "raised_hands": "🙌", "tada": "🎉",
    "eyes": "👀", "fire": "🔥", "joy": "😂", "coffee": "☕", "white_check_mark": "✅", "rocket": "🚀",
    "wave": "👋", "clap": "👏", "pray": "🙏", "smile": "😄", "thinking_face": "🤔",
]

func withoutVariation(_ text: String) -> String {
    guard text.unicodeScalars.contains(where: { $0.value == 0xFE0F }) else { return text }
    return text.replacingOccurrences(of: "\u{FE0F}", with: "")
}

func expandShortcodes(_ text: String) -> String {
    guard text.contains(":") else { return text }
    return ChatFormatting.mapProse(text) { prose in
        var after = prose.startIndex
        return prose.replacing(shortcodeRegex) { match in
            guard let name = match.1, let glyph = shortcodes.first(where: { $0.key == name }) else { return String(match.0) }
            if match.range.lowerBound > after {
                let previous = prose[prose.index(before: match.range.lowerBound)]
                if previous.isLetter || previous.isNumber || previous == ":" { return String(match.0) }
            }
            after = match.range.upperBound
            return glyph.value
        }
    }
}

/// Finds each "@" that could start a mention: not inside a word or address, and not in `code`.
func mentionStarts(in text: String) -> [String.Index] {
    var starts: [String.Index] = []
    var index = text.startIndex
    var previous: Character = " "
    while index < text.endIndex {
        let character = text[index]
        let next = text.index(after: index)
        if character == "`", let close = text[next...].firstIndex(where: { $0 != "`" }) {
            // Skip to the matching run of backquotes, if there is one.
            let fence = text[index..<close]
            if let end = text.range(of: fence, range: close..<text.endIndex) {
                index = end.upperBound
                previous = "`"
                continue
            }
        }
        if character == "@", !previous.isLetter, !previous.isNumber, next < text.endIndex, !text[next].isWhitespace {
            starts.append(index)
        }
        previous = character
        index = next
    }
    return starts
}

/// Turns "@Full Name" into Google's mention markup. `unresolved` is true if any "@" matched nobody.
/// A name that several members share is left as text rather than notifying the wrong person.
func resolveMentions(in text: String, members: [User]) -> (text: String, unresolved: Bool) {
    var ids: [String: Set<String>] = ["all": ["users/all"]]
    for member in members {
        guard let id = member.name, let name = firstNonEmpty(member.displayName) else { continue }
        ids[name.lowercased(), default: []].insert(id)
    }
    let names = ids.keys.sorted { $0.count > $1.count }
    var result = ""
    var rest = text.startIndex
    var unresolved = false
    for start in mentionStarts(in: text) where start >= rest {
        let after = text.index(after: start)
        let match = names.lazy.compactMap { name -> (String, String.Index)? in
            guard let range = text.range(of: name, options: [.anchored, .caseInsensitive], range: after..<text.endIndex),
                  range.upperBound == text.endIndex
                    || !(text[range.upperBound].isLetter || text[range.upperBound].isNumber) else { return nil }
            return (name, range.upperBound)
        }.first
        guard let (name, end) = match, let found = ids[name], found.count == 1, let id = found.first else {
            unresolved = true
            continue
        }
        result += text[rest..<start] + "<\(id)>"
        rest = end
    }
    return (result + text[rest...], unresolved)
}

/// Requires the mention markup in `text` to be exactly the <users/123> tokens of the people in `chosen`.
/// Anything else that Google might read as a mention is refused, in either of its syntaxes and in code too.
/// Matches Unicode scalars, because a neighbouring mark can hide a bracket from ordinary string searches.
func checkMentions(in text: String, chosen: [String]) throws {
    let tokens = Set(chosen.map { "<\($0)>" })
    let found = text.matches(of: mentionMarkup).map(\.range)
    guard found.allSatisfy({ tokens.contains(String(text[$0])) }) else {
        throw GoogleError.usage(
            "the message contains mention markup for someone who was not chosen, so nothing was sent; "
                + "remove the <users/...> or <chat-user ...> text, or choose the person from the mention list")
    }
    let present = Set(found.map { String(text[$0]) })
    if let missing = chosen.first(where: { !present.contains("<\($0)>") }) {
        throw GoogleError.usage("the message does not contain <\(missing)>, so nothing was sent; add it or drop it from --mentions")
    }
    if !found.isEmpty {
        var outside = 0
        _ = ChatFormatting.mapProse(text) { part in
            outside += part.matches(of: mentionMarkup).count
            return ""
        }
        guard outside == found.count else {
            throw GoogleError.usage("a chosen mention is inside backquotes or a code block, so nothing was sent; move it out of the code")
        }
    }
}

/// Makes Google's timestamps comparable as text, to the millisecond.
func sortable(_ timestamp: String) -> String {
    let trimmed = timestamp.hasSuffix("Z") ? timestamp.dropLast() : timestamp[...]
    guard let dot = trimmed.firstIndex(of: ".") else { return trimmed + ".000" }
    let fraction = trimmed[trimmed.index(after: dot)...]
    if fraction.count >= 3 { return trimmed[..<dot] + "." + fraction.prefix(3) }
    return trimmed[..<dot] + "." + fraction + String(repeating: "0", count: 3 - fraction.count)
}

extension Clock {
    /// Google sends zero to nine fractional digits, which the parser does not accept uniformly.
    func read(_ timestamp: String?) -> (date: String, time: String) {
        guard let timestamp else { return ("", "") }
        var whole = timestamp
        if let dot = whole.firstIndex(of: ".") {
            let end = whole[whole.index(after: dot)...].firstIndex { !("0"..."9").contains($0) } ?? whole.endIndex
            whole.removeSubrange(dot..<end)
        }
        return (try? Date(whole, strategy: .iso8601)).map { read($0) } ?? ("", "")
    }
}

func formEncode(_ fields: [(String, String)]) -> String {
    fields.map { key, value in
        "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: formCharacters) ?? "")"
    }.joined(separator: "&")
}

// MARK: - Client

/// Refuses redirects so credentials can only ever reach the hosts below.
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
    private static let chat = "https://chat.googleapis.com/v1/"
    private static let upload = "https://chat.googleapis.com/upload/v1/"
    private static let oauth = "https://oauth2.googleapis.com/"
    private let token: String?
    private let recovery: ReadRecovery?
    private let session: BoundedHTTP
    private let transfers: URLSession  // for file contents, which take longer
    private var allowance: ReadAllowance?

    /// For a command that only reads. When Google refuses the token early, the session is refreshed once.
    init(reading session: Session) {
        self.init(token: session.accessToken, recovery: ReadRecovery(session))
    }

    /// Pass nil only for the OAuth endpoints, which take no bearer token.
    /// `protocols` lets the offline tests answer requests.
    init(token: String?, protocols: [AnyClass]? = nil, recovery: ReadRecovery? = nil) {
        self.token = token
        self.recovery = recovery
        session = BoundedHTTP(configuration: Self.configuration(idle: 15, total: 30, protocols))
        transfers = URLSession(configuration: Self.configuration(idle: 60, total: Limit.transferSeconds, protocols))
    }

    /// The same connection, where every request must fit in `allowance`, even one repeated with a new token.
    func limited(to allowance: ReadAllowance) -> Client {
        var client = self
        client.allowance = allowance
        return client
    }

    private static func configuration(idle: TimeInterval, total: TimeInterval, _ protocols: [AnyClass]?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = idle
        configuration.timeoutIntervalForResource = total
        configuration.httpMaximumConnectionsPerHost = Limit.concurrentLookups
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #if GOOGLE_TESTS
        configuration.protocolClasses = protocols ?? TestHooks.protocols
        #else
        if let protocols { configuration.protocolClasses = protocols }
        #endif
        return configuration
    }

    /// `method` is only a label for errors. `path` must be a validated resource name.
    func get<Reply: Decodable>(_ method: String, _ path: String, _ query: [(String, String)]) async throws -> Reply {
        try await perform(method, try request(method, Self.chat + path + "?" + formEncode(query)))
    }

    func write<Reply: Decodable>(
        _ method: String, _ verb: String, _ path: String, _ query: [(String, String)], _ body: some Encodable
    ) async throws -> Reply {
        var request = try request(method, Self.chat + path + "?" + formEncode(query))
        request.httpMethod = verb
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try sharedEncoder.encode(body)
        return try await perform(method, request)
    }

    func delete(_ method: String, _ path: String, _ query: [(String, String)] = []) async throws {
        var request = try request(method, Self.chat + path + "?" + formEncode(query))
        request.httpMethod = "DELETE"
        let _: Ignored = try await perform(method, request)
    }

    func postOAuth<Reply: Decodable>(_ endpoint: String, _ fields: [(String, String)]) async throws -> Reply {
        var request = try request(endpoint, Self.oauth + endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(formEncode(fields).utf8)
        return try await perform(endpoint, request)
    }

    private func request(_ method: String, _ address: String) throws -> URLRequest {
        guard let url = URL(string: address) else { throw GoogleError.badResponse(method: method) }
        return URLRequest(url: url)
    }

    private func perform<Reply: Decodable>(_ method: String, _ original: URLRequest) async throws -> Reply {
        let (data, http) = try await exchange(method, original, limit: Limit.responseBytes)
        return try Self.decode(method, http, data)
    }

    /// Adds the bearer token. With `recovery`, a GET that Chat answers with 401 is asked once more with a new token.
    /// Only that request is repeated, so the pages and lookups before it are kept. Nothing but a GET is ever repeated.
    private func exchange(_ method: String, _ original: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        var request = original
        let used = await recovery?.token ?? token
        if let used { request.setValue("Bearer \(used)", forHTTPHeaderField: "Authorization") }
        let refused = try await read(method, request, limit: limit)
        guard let recovery, let used, refused.1.statusCode == 401, request.httpMethod == "GET",
              Self.isChat(request.url), Self.isChat(refused.1.url),
              let renewed = await recovery.renewedToken(after: used) else { return refused }
        request.setValue("Bearer \(renewed)", forHTTPHeaderField: "Authorization")
        let second = try await read(method, request, limit: limit)
        return second.1.statusCode == 401 ? refused : second
    }

    private static func isChat(_ url: URL?) -> Bool {
        url?.scheme == "https" && url?.host() == "chat.googleapis.com" && url?.port == nil
    }

    private func read(_ method: String, _ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        try await allowance?.spend()
        do {
            let (data, response) = try await session.data(for: request, limit: limit)
            guard let http = response as? HTTPURLResponse else { throw GoogleError.badResponse(method: method) }
            return (data, http)
        } catch BoundedHTTP.Failure.tooLarge {
            throw GoogleError.tooLarge(method: method)
        } catch let error as GoogleError {
            throw error
        } catch {
            throw GoogleError.network(method: method, reason: Self.reason(error))
        }
    }

    /// Sends a file from disk, so its contents are never held in memory.
    func upload<Reply: Decodable>(_ method: String, _ path: String, file: URL, type: String) async throws -> Reply {
        var request = try authorized(method, Self.upload + path + "?uploadType=multipart")
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        let (data, http) = try await transfer(method) {
            try await transfers.upload(for: request, fromFile: file, delegate: NoRedirects())
        }
        return try Self.decode(method, http, data)
    }

    private func mediaRequest(_ method: String, _ media: String) throws -> URLRequest {
        guard let path = Self.mediaPath(media) else { throw GoogleError.badResponse(method: method) }
        return try authorized(method, Self.chat + "media/" + path + "?alt=media")
    }

    /// Keeps an image in memory, even while it is being transferred. A larger one is given up as soon as that is known.
    func picture(media: String, limit: Int) async throws -> Data {
        let method = "media.download"
        let (data, http) = try await exchange(method, try mediaRequest(method, media), limit: limit)
        guard http.statusCode == 200 else { throw Self.failure(method, http, data) }
        guard http.mimeType != "text/html" else { throw GoogleError.usage("Google sent a web page instead of the image") }
        return data
    }

    /// Saves a file to a temporary place on disk, which the caller must remove.
    func download(_ method: String, media: String) async throws -> (file: URL, type: String?) {
        let request = try mediaRequest(method, media)
        let (file, http) = try await transfer(method) {
            try await transfers.download(for: request, delegate: NoRedirects())
        }
        guard http.statusCode == 200 else {
            defer { try? FileManager.default.removeItem(at: file) }
            let start = (try? FileHandle(forReadingFrom: file).read(upToCount: 65_536)) ?? Data()
            throw Self.failure(method, http, start)
        }
        return (file, http.mimeType)
    }

    /// The media name is opaque. Encoding everything but "/" keeps it inside the path of the fixed host.
    static func mediaPath(_ name: String) -> String? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard name.utf8.count <= 4_096, !parts.contains(where: { ["", ".", ".."].contains($0) }) else { return nil }
        let encoded = parts.compactMap { $0.addingPercentEncoding(withAllowedCharacters: formCharacters) }
        return encoded.count == parts.count ? encoded.joined(separator: "/") : nil
    }

    private func authorized(_ method: String, _ address: String) throws -> URLRequest {
        var request = try request(method, address)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func transfer<Value>(
        _ method: String, _ start: () async throws -> (Value, URLResponse)
    ) async throws -> (Value, HTTPURLResponse) {
        let value: Value, response: URLResponse
        do {
            (value, response) = try await start()
        } catch {
            throw GoogleError.network(method: method, reason: Self.reason(error))
        }
        guard let http = response as? HTTPURLResponse else { throw GoogleError.badResponse(method: method) }
        return (value, http)
    }

    private static func decode<Reply: Decodable>(_ method: String, _ http: HTTPURLResponse, _ data: Data) throws -> Reply {
        guard http.statusCode == 200 else { throw failure(method, http, data) }
        guard let reply = try? sharedDecoder.decode(Reply.self, from: data) else {
            throw GoogleError.badResponse(method: method)
        }
        return reply
    }

    private static func failure(_ method: String, _ http: HTTPURLResponse, _ data: Data) -> GoogleError {
        let failure = try? sharedDecoder.decode(Failure.self, from: data)
        if http.statusCode == 429 || http.statusCode == 403 && failure?.isRateLimit == true {
            return .rateLimited(method: method, retryAfter: (retryAfter(http) ?? Limit.retryDefault) + .random(in: Limit.retryJitter))
        }
        let code = identifier(failure?.code)
        if http.statusCode == 503, let seconds = retryAfter(http) {
            // Zero (including an HTTP date in the past) permits the one immediate, idempotent retry.
            return .unavailable(method: method, code: code, retryAfter: seconds == 0 ? 0 : seconds + .random(in: Limit.retryJitter))
        }
        if let code { return .api(method: method, code: code, reason: identifier(failure?.reason)) }
        if http.statusCode == 401, method != "token", method != "revoke" {
            return .api(method: method, code: "UNAUTHENTICATED", reason: nil)
        }
        return .http(method: method, status: http.statusCode)
    }

    /// The wait the server asked for, as seconds or as a date. A date in the past means now, and
    /// anything else counts as not asking.
    static func retryAfter(_ http: HTTPURLResponse) -> Int? {
        guard let header = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              !header.isEmpty else { return nil }
        if header.utf8.allSatisfy({ (48...57).contains($0) }) {
            return min(Int(header) ?? Limit.retrySeconds, Limit.retrySeconds)
        }
        guard let date = serverDate(header) else { return nil }
        // Against the server's own clock when it is given, because the local one can be wrong.
        let now = serverDate(http.value(forHTTPHeaderField: "Date")) ?? Date()
        return Int(min(max(date.timeIntervalSince(now).rounded(.up), 0), Double(Limit.retrySeconds)))
    }

    /// Accepts only identifier-like server strings, so a reply cannot smuggle data into `error`.
    private static func identifier(_ text: String?) -> String? {
        guard let text, text.wholeMatch(of: #/[A-Za-z0-9_.-]{1,120}/#) != nil else { return nil }
        return text
    }

    /// Fixed strings only: URLError descriptions can include the request URL.
    private static func reason(_ error: any Error) -> String {
        guard let code = (error as? URLError)?.code else { return "request failed" }
        switch code {
        case .timedOut: return "timed out"
        case .notConnectedToInternet: return "offline"
        case .cannotFindHost, .dnsLookupFailed: return "cannot resolve googleapis.com"
        case .cannotConnectToHost: return "cannot connect"
        case .networkConnectionLost: return "connection lost"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot: return "TLS failure"
        default: return "code \(code.rawValue)"
        }
    }
}

// MARK: - Cache

/// Names, read positions and which reactions are yours. Never message text or tokens.
/// Losing the file costs nothing but time.
struct Cache: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var name: String
        var user: String  // the other person in a one-to-one message, or empty
        var at: Date
    }
    /// The answer for a conversation as of its last activity. Times are `sortable`.
    struct Unread: Codable, Equatable {
        var active: String
        var read: String
        var unread: Bool
    }
    struct Roster: Codable, Equatable {
        var users: [String]
        var at: Date
    }
    struct Reactions: Codable, Equatable {
        var summary: String  // emoji and counts; any change means looking again
        var mine: [String]
        var at: Date
    }

    var account: String
    var users: [String: String] = [:]
    var rooms: [String: Entry] = [:]
    var unread: [String: Unread] = [:]
    var rosters: [String: Roster] = [:]
    var reactions: [String: Reactions] = [:]
    var reactionsAfter: Date?

    init(account: String) { self.account = account }

    #if GOOGLE_TESTS
    static var file: URL { TestHooks.support.appending(path: AccountSlot.name("google-cache") + ".json") }
    #else
    static var file: URL { URL.cachesDirectory.appending(path: "Splack/" + AccountSlot.name("google-cache") + ".json") }
    #endif

    /// Another account's names are never used.
    static func load(account: String, from file: URL = file) -> Cache {
        let folder = CacheFolder(directory: file.deletingLastPathComponent())
        guard var cache: Cache = folder.read(file.lastPathComponent),
              cache.account == account else { return Cache(account: account) }
        cache.reactionsAfter = validWait(cache.reactionsAfter)
        return cache
    }

    /// Ignore stale dates and a clock that has moved backwards.
    private static func validWait(_ date: Date?) -> Date? {
        guard let date, (0...Double(Limit.retrySeconds)).contains(date.timeIntervalSinceNow) else { return nil }
        return date
    }

    /// A slower refresh must not erase what another helper wrote in the same account. The saved file is read under
    /// the cache lock, and every field is merged with it: newer timestamps win, and entries only one helper knows stay.
    func save(to file: URL = file) {
        let folder = CacheFolder(directory: file.deletingLastPathComponent())
        folder.update(file.lastPathComponent) { (saved: Cache?) in
            var next = self
            guard let saved, saved.account == account else {
                next.reactionsAfter = Self.validWait(reactionsAfter)
                return next
            }
            next.users = saved.users.merging(users) { _, incoming in incoming }
            for (id, room) in saved.rooms where next.rooms[id].map({ room.at > $0.at }) ?? true {
                next.rooms[id] = room
            }
            for (id, state) in saved.unread {
                guard let mine = next.unread[id] else {
                    next.unread[id] = state
                    continue
                }
                if state.active > mine.active || state.active == mine.active && state.read > mine.read {
                    next.unread[id] = state
                }
            }
            for (id, roster) in saved.rosters where next.rosters[id].map({ roster.at > $0.at }) ?? true {
                next.rosters[id] = roster
            }
            for (id, reaction) in saved.reactions where next.reactions[id].map({ reaction.at > $0.at }) ?? true {
                next.reactions[id] = reaction
            }
            next.reactionsAfter = [saved.reactionsAfter, reactionsAfter].compactMap(Self.validWait).max()
            next.prune()
            return next
        }
    }

    mutating func prune() {
        func trim<Value, Key: Comparable>(_ values: inout [String: Value], to limit: Int, by key: (Value) -> Key) {
            guard values.count > limit else { return }
            for (name, _) in values.sorted(by: { key($0.value) > key($1.value) }).dropFirst(limit) { values[name] = nil }
        }
        trim(&rosters, to: Limit.cachedRosters, by: \.at)
        trim(&reactions, to: Limit.cachedReactions, by: \.at)
        trim(&rooms, to: Limit.cachedRooms, by: \.at)
        trim(&unread, to: Limit.cachedUnread, by: \.active)
    }

    static func delete(_ file: URL = file) {
        CacheFolder(directory: file.deletingLastPathComponent()).remove(file.lastPathComponent)
    }

    mutating func learn(_ user: User?) {
        guard let id = user?.name, let name = firstNonEmpty(user?.displayName) else { return }
        guard users[id] != nil || users.count < Limit.cachedUsers else { return }
        users[id] = clean(name, limit: Limit.nameCharacters)
    }

    mutating func learn(_ found: [(ChangedReactions, [RawReaction])]) {
        for (message, mine) in found {
            reactions[message.id] = Reactions(summary: message.summary, mine: mine.compactMap { $0.emoji?.key }, at: Date())
        }
    }

    /// A wait on reaction lookups leaves message reads alone.
    mutating func holdReactions(_ error: GoogleError?) {
        guard let seconds = error?.delay, seconds > 0 else { return }
        let until = Date().addingTimeInterval(Double(min(seconds, Limit.retrySeconds)))
        reactionsAfter = max(reactionsAfter ?? .distantPast, until)
    }

    func label(_ user: User?) -> String {
        if let name = firstNonEmpty(user?.displayName, user?.name.flatMap { users[$0] }) {
            return clean(name, limit: Limit.nameCharacters)
        }
        if user?.type == "BOT" { return "Chat app" }
        return user?.name.map { clean($0, limit: Limit.nameCharacters) } ?? "unknown"
    }
}

// MARK: - Commands

/// Runs `work` for each item, at most `limit` at a time, and stops starting more after the first failure.
func fanOut<Item: Sendable, Value: Sendable>(
    _ items: [Item], atMost limit: Int = Limit.concurrentLookups, _ work: @escaping @Sendable (Item) async throws -> Value
) async -> (values: [(Item, Value)], error: GoogleError?) {
    var queue = items[...]
    var values: [(Item, Value)] = []
    var failure: GoogleError?
    await withTaskGroup(of: (Item, Result<Value, GoogleError>).self) { group in
        func startNext() {
            guard let item = queue.popFirst() else { return }
            group.addTask {
                do { return (item, .success(try await work(item))) }
                catch { return (item, .failure(error as? GoogleError ?? .usage("internal error"))) }
            }
        }
        for _ in 0..<limit { startNext() }
        while let (item, result) = await group.next() {
            switch result {
            case .success(let value):
                values.append((item, value))
                if failure == nil { startNext() }
            case .failure(let error):
                failure = GoogleError.combining(failure, error)
            }
        }
    }
    return (values, failure)
}

func accountKey(_ me: String) -> String? {
    guard me.hasPrefix("users/"), !me.dropFirst(6).isEmpty,
          me.dropFirst(6).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return SHA256.hash(data: Data(me.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
}

/// A refresh makes fewer lookups, those with new activity first. To resume, only unknown names are looked
/// up: unread states and old names are the remembered ones until the app asks for a full list.
func list(me: String, unread: Bool = true, _ mode: ListMode = .full, client: Client, cache: inout Cache) async -> Output {
    var output = Output(account: accountKey(me))
    let (spaces, truncated, failure) = await allSpaces(client: client)

    // A failed page can still leave useful rooms. Don't follow it with more requests.
    let nameless = failure != nil ? [] : roomsToName(
        spaces, cache: cache, limit: mode == .refresh ? Limit.refreshMemberLookups : Limit.memberLookups,
        stale: mode == .resume ? 0 : Limit.staleLookups)
    let active = failure == nil && unread && mode != .resume
        ? roomsToCheck(spaces, cache: cache, limit: mode == .refresh ? Limit.refreshUnreadLookups : Limit.unreadLookups) : []
    let known = cache.unread
    async let named = fanOut(nameless) { try await members(of: $0, pages: 1, client: client) }
    async let checked = fanOut(active) { try await checkUnread($0, known: known[$0.name], me: me, client: client) }
    let (names, states) = await (named, checked)
    for (id, users) in names.values {
        users.forEach { cache.learn($0) }
        if let name = roomName(users, me: me, cache: cache) { cache.rooms[id] = Cache.Entry(name: name, user: otherPerson(users, me: me), at: Date()) }
    }
    for (space, state) in states.values { cache.unread[space.name] = state }
    if let error = failure ?? GoogleError.combining(names.error, states.error) { output.fail(error) }
    else if truncated {
        output.roomsTruncated = true
        output.error = "room list truncated at \(spaces.count)"
    }

    output.rooms = spaces.map { room($0, unread: unread, cache: cache) }
    // Finder order. Copying each name into Foundation's own storage once makes it compare faster.
    output.rooms = output.rooms.map { (room: $0, name: NSMutableString(string: $0.name)) }.sorted { left, right in
        if left.room.dm != right.room.dm { return !left.room.dm }
        let order = left.name.localizedStandardCompare(right.name as String)
        return order == .orderedSame ? left.room.id < right.room.id : order == .orderedAscending
    }.map(\.room)
    return output
}

/// Every conversation, or as many as could be read along with what went wrong.
func allSpaces(client: Client) async -> (spaces: [Space], truncated: Bool, failure: GoogleError?) {
    var spaces: [Space] = []
    var token = ""
    var tokens = Set<String>()
    var failure: GoogleError?
    do {
        for _ in 0..<Limit.roomPages {
            var query = [("pageSize", "1000"), ("fields", SpacePage.fields)]
            if !token.isEmpty { query.append(("pageToken", token)) }
            let page: SpacePage = try await client.get("spaces.list", "spaces", query)
            spaces += page.spaces
            token = page.nextPageToken ?? ""
            if token.isEmpty || spaces.count >= Limit.rooms || !tokens.insert(token).inserted { break }
        }
    } catch {
        failure = error as? GoogleError ?? .badResponse(method: "spaces.list")
    }
    let truncated = !token.isEmpty || spaces.count > Limit.rooms
    var seen = Set<String>()
    let valid = spaces.filter { isSpace($0.name) && seen.insert($0.name).inserted }
    // An overlapping, truncated list still supplies useful rooms. It can never confirm a removal.
    if valid.count != spaces.count && !truncated && failure == nil { failure = .badResponse(method: "spaces.list") }
    return (Array(valid.prefix(Limit.rooms)), truncated, failure)
}

func room(_ space: Space, unread: Bool, cache: Cache) -> Room {
    let direct = space.spaceType == "DIRECT_MESSAGE"
    let group = space.spaceType == "GROUP_CHAT"
    let name = firstNonEmpty(space.displayName, cache.rooms[space.name]?.name)
        ?? (direct ? "Direct message" : group ? "Group chat" : space.name)
    return Room(
        id: space.name, name: clean(name, limit: Limit.nameCharacters), dm: direct || group, group: group,
        user: direct ? cache.rooms[space.name]?.user ?? "" : "",
        unread: unread && cache.unread[space.name]?.unread ?? false,
        active: firstNonEmpty(space.lastActiveTime).map(sortable),
        read: unread ? firstNonEmpty(cache.unread[space.name]?.read) : nil)
}

/// Google does not name direct messages, so name them after their members and remember the result.
func roomsToName(_ spaces: [Space], cache: Cache, limit: Int, stale most: Int) -> [String] {
    let unnamed = spaces
        .filter { $0.spaceType == "DIRECT_MESSAGE" || $0.spaceType != "SPACE" && firstNonEmpty($0.displayName) == nil }
        .sorted { ($0.lastActiveTime ?? "") > ($1.lastActiveTime ?? "") }
    let missing = unnamed.filter { cache.rooms[$0.name] == nil }.prefix(limit)
    let stale = unnamed.filter { space in
        cache.rooms[space.name].map { abs($0.at.timeIntervalSinceNow) > Limit.nameLifetime } ?? false
    }.prefix(most)
    return (missing + stale).map(\.name)
}

/// A conversation needs a request only when something happened since it was last found read.
/// New activity goes first, so conversations that stay unread cannot use up the limit.
func roomsToCheck(_ spaces: [Space], cache: Cache, limit: Int) -> [Space] {
    let changed = spaces.compactMap { space -> (space: Space, active: String, fresh: Bool)? in
        guard let active = firstNonEmpty(space.lastActiveTime).map(sortable) else { return nil }
        guard let known = cache.unread[space.name] else { return (space, active, true) }
        let fresh = known.active != active
        guard known.unread || fresh && known.read < active else { return nil }
        return (space, active, fresh)
    }
    return changed.sorted { left, right in
        if left.fresh != right.fresh { return left.fresh }
        return left.active > right.active
    }.prefix(limit).map(\.space)
}

/// Activity after the read position is not enough: it may be your own message, or a reply in some thread.
func checkUnread(_ space: Space, known: Cache.Unread?, me: String, client: Client) async throws -> Cache.Unread {
    let active = sortable(space.lastActiveTime ?? "")
    let state: ReadState
    do {
        state = try await client.get(
            "getSpaceReadState", "users/me/\(space.name)/spaceReadState", [("fields", "lastReadTime")])
    } catch GoogleError.api(_, let code, let reason) where reason == nil && isUnavailable(code) {
        return Cache.Unread(active: active, read: "", unread: false)
    }
    let read = firstNonEmpty(state.lastReadTime).map(sortable) ?? ""
    if read >= active { return Cache.Unread(active: active, read: read, unread: false) }
    if let known, known.active == active, known.read == read { return known }

    let filter = firstNonEmpty(state.lastReadTime).map { "createTime > \"\($0)\"" }
    let page = try await shrinking(from: Limit.unreadPageSize) { size in
        try await messagePage(space.name, filter: filter, token: "", size: size, fields: MessagePage.unreadFields, client: client)
    }
    let unread = page.messages.contains { message in
        message.sender?.name != me && (message.threadReply != true || message.mentions.contains(me))
    }
    return Cache.Unread(active: active, read: read, unread: unread)
}

/// Only this conversation is affected, so carry on with the others.
func isUnavailable(_ code: String) -> Bool { ["NOT_FOUND", "PERMISSION_DENIED"].contains(code) }

func members(of space: String, pages: Int, client: Client) async throws -> [User] {
    var users: [User] = []
    var token = ""
    do {
        for _ in 0..<pages {
            var query = [
                ("pageSize", pages == 1 ? "100" : "1000"), ("showInvited", "true"), ("fields", MemberPage.fields),
            ]
            if !token.isEmpty { query.append(("pageToken", token)) }
            let page: MemberPage = try await client.get("members.list", space + "/members", query)
            users += (page.memberships ?? []).compactMap(\.member)
            token = page.nextPageToken ?? ""
            if token.isEmpty { break }
        }
    } catch GoogleError.api(_, let code, let reason) where reason == nil && isUnavailable(code) {}
    return users
}

/// Empty for groups, Chat apps and notes to yourself.
func otherPerson(_ users: [User], me: String) -> String {
    let others = users.filter { $0.name != me }
    return others.count == 1 && others[0].type != "BOT" ? others[0].name ?? "" : ""
}

/// Nil when nobody can be named, so the lookup is tried again next time.
func roomName(_ users: [User], me: String, cache: Cache) -> String? {
    let others = users.filter { $0.name != me }
    if others.isEmpty { return users.isEmpty ? nil : cache.label(users[0]) + " (you)" }
    let known = others.filter { firstNonEmpty($0.displayName) != nil || $0.type == "BOT" || cache.users[$0.name ?? ""] != nil }
    guard !known.isEmpty else { return nil }
    var names = known.map(cache.label).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    if known.count < others.count { names.append("+\(others.count - known.count)") }
    return clean(names.joined(separator: ", "), limit: Limit.nameCharacters)
}

/// Page sizes to try when Google answers that a page is too large. The reduced size stays for the later pages
/// of the same read.
enum GooglePageLimit {
    static let steps = [100, 50, 25]
    static func smaller(than size: Int) -> Int? { steps.first { $0 < size } }
}

/// A large page of long messages can exceed the limit on a response. Then read a smaller one instead.
/// Only for the first page: Google wants the later ones to have the same size.
func shrinking<Page>(from size: Int, _ read: (Int) async throws -> Page) async throws -> Page {
    var size = size
    while true {
        do {
            return try await read(size)
        } catch GoogleError.tooLarge(let method) {
            guard let smaller = GooglePageLimit.smaller(than: size) else {
                throw GoogleError.tooLarge(method: method)
            }
            size = smaller
        }
    }
}

func messagePage(
    _ room: String, filter: String?, token: String, size: Int, fields: String = MessagePage.fields,
    oldestFirst: Bool = false, client: Client
) async throws -> MessagePage {
    var query = [
        ("pageSize", String(size)), ("orderBy", oldestFirst ? "createTime ASC" : "createTime DESC"), ("fields", fields),
    ]
    // Ask explicitly: the project's default can be either Chat or Markdown.
    if fields == MessagePage.fields { query.append(("markupSyntax", markdownMarkup)) }
    if let filter { query.append(("filter", filter)) }
    if !token.isEmpty { query.append(("pageToken", token)) }
    return try await client.get("messages.list", room + "/messages", query)
}

/// Verify full message pages before using any returned resource names for further requests.
func conversationPage(
    _ room: String, thread: String? = nil, after: String? = nil, token: String, size: Int = Limit.messagePageSize, client: Client
) async throws -> MessagePage {
    let conditions = [after.map { "createTime > \"\($0)\"" }, thread.map { "thread.name = \($0)" }].compactMap(\.self)
    let filter = conditions.isEmpty ? nil : conditions.joined(separator: " AND ")
    // Sync resumes after a timestamp and needs the first messages after it.
    // History and thread reads need the newest page.
    var page = try await messagePage(room, filter: filter, token: token, size: size, oldestFirst: after != nil, client: client)
    for index in page.messages.indices {
        let root = page.messages[index].thread?.name
        guard let id = page.messages[index].name, isChild(id, "messages", of: room),
              root.map({ isChild($0, "threads", of: room) }) ?? true,
              thread == nil || root == thread else { throw GoogleError.badResponse(method: "messages.list") }
        page.messages[index].attachment?.removeAll { file in
            guard let name = file.name, let parent = messageID(ofFile: name) else { return false }
            return parent != id
        }
    }
    return page
}

/// Google lists thread replies among the top-level messages. Reading backwards from now, every reply
/// to a message arrives before the message itself, so the reply counts are complete.
func history(room: String, before: String? = nil, me: String, client: Client, cache: inout Cache) async -> Output {
    var output = Output()
    var newestFirst: [RawMessage] = []
    var threads: [String: ThreadSummary] = [:]
    // A createTime filter would omit newer replies to older roots. Scan the same
    // bounded prefix and locate the exact root, even when timestamps tie.
    var boundary = before
    var seen = Set<String>()
    var recent: [RawMessage] = []
    var kept: [String: Int] = [:]
    var token = ""
    var pageSize = Limit.messagePageSize
    var needsMore: Bool { !token.isEmpty && newestFirst.count < Limit.messages }
    func addPage() async throws {
        var page: MessagePage
        while true {
            do {
                page = try await conversationPage(room, token: token, size: pageSize, client: client)
                break
            } catch GoogleError.tooLarge(let method) {
                guard let smaller = GooglePageLimit.smaller(than: pageSize) else {
                    throw GoogleError.tooLarge(method: method)
                }
                pageSize = smaller
            }
        }
        for message in page.messages {
            guard let id = message.name, seen.insert(id).inserted else { continue }
            if let thread = message.thread?.name { threads[thread, default: ThreadSummary()].add(message, me: me) }
            guard message.threadReply != true else {
                if before == nil, let thread = message.thread?.name, kept[thread, default: 0] < Limit.recentReplies {
                    kept[thread, default: 0] += 1
                    recent.append(message)
                }
                continue
            }
            if let cursor = boundary {
                if let time = message.createTime, cursor == "\(time),\(id)" { boundary = nil }
                continue
            }
            newestFirst.append(message)
        }
        if output.active == nil { output.active = firstNonEmpty(page.messages.first?.createTime).map(sortable) }
        token = page.nextPageToken ?? ""
    }
    do { try await addPage() } catch { output.fail(error) }

    // When there are more pages to wait for, everything on the first is sure to be shown, and first in line for a lookup.
    let early = needsMore ? changedReactions(newestFirst, cache: cache, limit: Limit.earlyReactionLookups) : []
    async let found = fanOut(early) { try await myReactions(on: $0.id, me: me, client: client) }
    do {
        for _ in 1..<Limit.messagePages where needsMore { try await addPage() }
        if output.error.isEmpty && (boundary != nil || (newestFirst.isEmpty && !token.isEmpty)) {
            output.error = before == nil ? "only thread replies in the latest messages"
                : "Couldn’t reach earlier messages in recent Google Chat history. Refresh and try again."
        }
    } catch {
        output.fail(error)
    }
    let shown = Array(newestFirst.prefix(Limit.messages))
    if newestFirst.count > shown.count || !token.isEmpty { output.hasMore = true }
    let (reactions, failure) = await found
    cache.learn(reactions)
    cache.holdReactions(failure)
    if failure == nil && output.error.isEmpty {
        await findMyReactions(shown, me: me, limit: Limit.reactionLookups - early.count, client: client, cache: &cache)
    }
    output.messages = render(shown.reversed(), threads: threads, me: me, cache: &cache)
    output.googleReplies = recentReplies(recent, to: shown, me: me, cache: &cache)
    return output
}

/// The newest replies that came along with `shown`, oldest first. They cost no requests, not even for
/// reactions. A reply is never cut short to fit: it is left out with the older ones of its thread, so
/// what remains of a thread is always its end, without gaps.
func recentReplies(_ newestFirst: [RawMessage], to shown: [RawMessage], me: String, cache: inout Cache) -> [Message]? {
    let parents = Set(shown.compactMap { $0.thread?.name })
    let chosen = newestFirst.lazy.filter { $0.thread?.name.map(parents.contains) == true }.prefix(Limit.recentRepliesTotal)
    var bytes = 0
    var full = Set<String>()
    var kept: [Message] = []
    for reply in render(Array(chosen), threads: [:], me: me, cache: &cache) where !full.contains(reply.thread) {
        let size = (try? JSONEncoder().encode(reply).count) ?? .max
        guard size <= Limit.recentRepliesBytes - bytes else {
            full.insert(reply.thread)
            continue
        }
        bytes += size
        kept.append(reply)
    }
    return kept.isEmpty ? nil : kept.reversed()
}

/// The first message of the thread, then its replies, oldest first.
func replies(room: String, thread: String, me: String, client: Client, cache: inout Cache) async -> Output {
    var output = Output()
    var newestFirst: [RawMessage] = []
    var seen = Set<String>()
    var token = ""
    var size = Limit.threadPageSize
    var stopped = false
    do {
        for _ in 0..<Limit.messagePages {
            var page: MessagePage
            while true {
                do {
                    page = try await conversationPage(room, thread: thread, token: token, size: size, client: client)
                    break
                } catch GoogleError.tooLarge(let method) where token.isEmpty {
                    guard let smaller = GooglePageLimit.smaller(than: size) else {
                        throw GoogleError.tooLarge(method: method)
                    }
                    size = smaller  // as in `shrinking`, for every page
                }
            }
            // Pages can overlap. The cap, the counts and the lookups are for distinct messages.
            newestFirst += page.messages.filter { $0.name.map { seen.insert($0).inserted } ?? false }
            token = page.nextPageToken ?? ""
            if token.isEmpty || newestFirst.count >= Limit.threadMessages { break }
        }
        if !token.isEmpty || newestFirst.count > Limit.threadMessages {
            output.error = "thread truncated to the latest \(min(newestFirst.count, Limit.threadMessages)) messages"
        }
    } catch {
        output.fail(error)
        stopped = true
    }
    var summary = ThreadSummary()
    newestFirst.forEach { summary.add($0, me: me) }
    let shown = Array(newestFirst.prefix(Limit.threadMessages))
    if !stopped { await findMyReactions(shown, me: me, client: client, cache: &cache) }
    output.messages = render(shown.reversed(), threads: [thread: summary], me: me, cache: &cache)
    return output
}

/// Summaries do not say whose the reactions are, so ask once per change, newest messages first.
/// Best effort: the rest are looked up on later runs.
func findMyReactions(
    _ newestFirst: [RawMessage], me: String, limit: Int = Limit.reactionLookups, client: Client, cache: inout Cache
) async {
    let changed = changedReactions(newestFirst, cache: cache, limit: limit)
    let (found, failure) = await fanOut(changed) { try await myReactions(on: $0.id, me: me, client: client) }
    cache.learn(found)
    cache.holdReactions(failure)
}

/// A message whose reactions are not the ones last looked up.
struct ChangedReactions: Sendable {
    var id: String
    var summary: String
}

func changedReactions(_ newestFirst: [RawMessage], cache: Cache, limit: Int) -> [ChangedReactions] {
    if let until = cache.reactionsAfter, until > Date() { return [] }
    return Array(newestFirst.lazy.compactMap { message -> ChangedReactions? in
        guard let id = message.name, let summary = message.reactionSummary,
              cache.reactions[id]?.summary != summary else { return nil }
        return ChangedReactions(id: id, summary: summary)
    }.prefix(limit))
}

func myReactions(on message: String, me: String, client: Client) async throws -> [RawReaction] {
    let page: ReactionPage = try await client.get("reactions.list", message + "/reactions", [
        ("pageSize", "200"), ("filter", "user.name = \"\(me)\""), ("fields", ReactionPage.fields),
    ])
    return page.reactions ?? []
}

func render(
    _ messages: some Sequence<RawMessage>, threads: [String: ThreadSummary], me: String, cache: inout Cache
) -> [Message] {
    let clock = Clock()
    return messages.map { message in
        cache.learn(message.sender)
        let thread = message.thread?.name ?? ""
        let summary = message.threadReply == true ? ThreadSummary() : threads[thread] ?? ThreadSummary()
        let mine = message.sender?.name == me
        let mentions = mine ? [] : message.mentions
        let personal = mentions.contains(me)
        let sent = clock.read(message.createTime)
        // Counts can return to their previous values with different people reacting.
        if let id = message.name, let known = cache.reactions[id], known.summary != message.reactionSummary {
            cache.reactions[id] = nil
        }
        let myReactions = message.name.flatMap { cache.reactions[$0]?.mine } ?? []
        let plain = body(of: message)
        // Keep plain text for editing, indexing and copies. Provider markup
        // can include internal user IDs, which must not replace readable names.
        var formatted: String?
        // The Markdown serializer terminates even a single paragraph with
        // a newline. Keep the user's own breaks and avoid a false edit warning.
        var markup = firstNonEmpty(message.formattedText)
        if let value = markup, value.hasSuffix("\n"), message.text?.hasSuffix("\n") == false {
            markup = firstNonEmpty(String(value.dropLast()))
        }
        if let rich = markup, let raw = message.text,
           !rich.contains("<users/"), !rich.contains("<chat-user"), !rich.contains("<chat-emoji"),
           !raw.isEmpty, plain.hasPrefix(raw) {
            let styled = rich + String(plain.dropFirst(raw.count))
            if styled != plain { formatted = clean(styled, limit: Limit.textCharacters, keepLines: true) }
        }
        return Message(
            ts: message.name ?? "", created: message.createTime.map(sortable) ?? "", createTime: message.createTime,
            thread: thread, user: message.sender?.name ?? "",
            author: cache.label(message.sender), date: sent.date, time: sent.time, text: plain,
            files: (message.attachment ?? []).compactMap(fileInfo),
            reactions: (message.emojiReactionSummaries ?? []).compactMap { reaction in
                guard let emoji = reaction.emoji, let key = emoji.key, let name = emoji.name else { return nil }
                return Reaction(
                    name: clean(name, limit: Limit.nameCharacters), count: UInt(max(0, reaction.reactionCount ?? 0)),
                    glyph: clean(emoji.unicode ?? "", limit: Limit.nameCharacters), mine: myReactions.contains(key))
            },
            replies: summary.replies, mine: mine,
            mentioned: personal || mentions.contains("users/all"),
            participating: summary.involvesMe, edited: message.lastUpdateTime?.isEmpty == false ? true : nil,
            formatted: formatted, editing: mine && markup != nil && markup != message.text ? "flattens" : nil,
            reply: message.threadReply == true ? true : nil,
            personal: personal ? true : nil)
    }
}

/// Members of `room` straight from Google, remembered for later mentions.
func roster(of room: String, client: Client, cache: inout Cache) async throws -> [User] {
    let users: [User]
    do {
        users = try await members(of: room, pages: Limit.memberPages, client: client)
    } catch {
        let message = "cannot look up mentions, so nothing was sent: \(describe(error))"
        throw errorCodeOf(error).map { GoogleError.known(message, $0) } ?? .usage(message)
    }
    users.forEach { cache.learn($0) }
    cache.rosters[room] = Cache.Roster(users: users.compactMap(\.name), at: Date())
    return users
}

/// Finishes text for sending. With `mentions`, only those people are mentioned and names stay text.
/// Without it, members are fetched only when an "@" matches nobody already known.
func compose(
    _ raw: String, mentions: [String]? = nil, room: String, client: Client, cache: inout Cache
) async throws -> String {
    if let mentions {
        let text = expandShortcodes(raw)
        guard text.utf8.count <= Limit.sendBytes else { throw GoogleError.usage("message too long") }
        try checkMentions(in: text, chosen: mentions)
        if !mentions.isEmpty {
            // Not from the cache, which could still list somebody who has left.
            let present = Set(try await roster(of: room, client: client, cache: &cache).compactMap(\.name))
            if let stranger = mentions.first(where: { !present.contains($0) }) {
                throw GoogleError.usage(
                    "\(stranger) was not found among the members of this conversation, so nothing was sent; "
                        + "remove that mention")
            }
        }
        return text
    }
    var text = raw
    if !mentionStarts(in: raw).isEmpty {
        var resolved: (text: String, unresolved: Bool) = (raw, true)
        if let roster = cache.rosters[room], abs(roster.at.timeIntervalSinceNow) < Limit.rosterLifetime {
            resolved = resolveMentions(
                in: raw, members: roster.users.map { User(name: $0, displayName: cache.users[$0]) })
        }
        if resolved.unresolved {
            resolved = resolveMentions(in: raw, members: try await roster(of: room, client: client, cache: &cache))
        }
        text = resolved.text
    }
    text = expandShortcodes(text)
    guard text.utf8.count <= Limit.sendBytes else { throw GoogleError.usage("message too long") }
    return text
}

func edit(message: String, text: String, markup: String? = nil, client: Client) async throws {
    let _: Ignored = try await client.write(
        "messages.patch", "PATCH", message, [("updateMask", "text"), ("fields", "name")],
        EditBody(text: text, markupSyntax: markup))
}

/// Without `force`, Google refuses to delete a message that has replies, which would delete them too.
func delete(message: String, client: Client) async throws {
    try await client.delete("messages.delete", message, [("force", "false")])
}

/// Adding a reaction twice succeeds.
func react(message: String, emoji: Emoji, client: Client) async throws {
    var emoji = emoji
    if emoji.unicode == nil {
        // Creating one needs the custom emoji's ID, which the message has if somebody already used it.
        let raw: RawMessage = try await client.get(
            "messages.get", message, [("fields", "emojiReactionSummaries/emoji/customEmoji(uid,emojiName)")])
        let used = (raw.emojiReactionSummaries ?? []).compactMap(\.emoji).first { $0.key == emoji.key }
        guard let uid = used?.customEmoji?.uid else {
            throw GoogleError.usage("a custom emoji can be added only if it is already on the message")
        }
        emoji = Emoji(customEmoji: Emoji.Custom(uid: uid))
    }
    do {
        let _: Ignored = try await client.write(
            "reactions.create", "POST", message + "/reactions", [("fields", "name")], RawReaction(emoji: emoji))
    } catch GoogleError.api(_, "ALREADY_EXISTS", _) {}
}

/// Removing a reaction that is not there succeeds.
func unreact(message: String, emoji: Emoji, me: String, client: Client) async throws {
    for reaction in try await myReactions(on: message, me: me, client: client) where reaction.emoji?.key == emoji.key {
        guard let name = reaction.name, isChild(name, "reactions", of: message) else {
            throw GoogleError.badResponse(method: "reactions.list")
        }
        do { try await client.delete("reactions.delete", name) } catch GoogleError.api(_, "NOT_FOUND", _) {}
    }
}

/// Posts to `thread`, or at the top level when it is nil.
func send(
    room: String, thread: String? = nil, text: String?, markup: String? = nil, files: [Uploaded] = [], me: String = "", client: Client
) async -> Output {
    // Google ignores a repeated request ID, so one retry cannot post the message twice.
    var query = [("requestId", UUID().uuidString.lowercased()), ("fields", "name,thread/name,createTime" + (files.count > 1 ? ",attachment/name" : ""))]
    if thread != nil { query.append(("messageReplyOption", "REPLY_MESSAGE_OR_FAIL")) }
    let body = PostBody(
        text: text, markupSyntax: markup, thread: thread.map { RawMessage.Thread(name: $0) },
        attachment: files.isEmpty ? nil : files)
    var ambiguous = false
    do {
        let posted: Posted
        do {
            posted = try await client.write("messages.create", "POST", room + "/messages", query, body)
        } catch let error as GoogleError where error.isAmbiguous {
            ambiguous = true
            // Repeating it now would ignore the wait, and a later one would need this request ID.
            if case .unavailable(_, _, let delay) = error, delay > 0 { throw error }
            posted = try await client.write("messages.create", "POST", room + "/messages", query, body)
        }
        if let thread, posted.thread?.name != thread {
            return Output(error: "message sent, but Google did not put it in the thread; do not resend")
        }
        // The API describes a list of attachments but no limit, so check rather than lose one silently.
        if files.count > 1, let attached = posted.attached, attached < files.count {
            return Output(error: "message sent, but Google attached only \(attached) of \(files.count) files; do not resend")
        }
        var output = Output()
        if files.isEmpty, let time = posted.createTime, isChild(posted.name, "messages", of: room),
           let root = posted.thread?.name, isChild(root, "threads", of: room) {
            let local = Clock().read(time)
            if !local.time.isEmpty {
                output.sent = Receipt(room: room, ts: posted.name, thread: root, user: me,
                                      date: local.date, time: local.time, created: sortable(time))
            }
        }
        return output
    } catch {
        // Once an attempt is ambiguous it may have worked, whatever the retry says.
        let error = ambiguous ? (error as? GoogleError)?.withoutDelay ?? error : error
        return Output(failure: error, suffix: ambiguous ? "; message may have been sent, check before retrying" : "")
    }
}

func readMessage(from input: FileHandle = .standardInput, optional: Bool = false) throws -> String {
    var data = Data()
    do {
        while data.count <= Limit.sendBytes,
              let chunk = try input.read(upToCount: 65_536), !chunk.isEmpty {
            data.append(chunk)
        }
    } catch {
        throw GoogleError.usage("cannot read message from stdin")
    }
    guard data.count <= Limit.sendBytes else { throw GoogleError.usage("message too long") }
    guard let text = String(data: data, encoding: .utf8) else { throw GoogleError.usage("message is not valid UTF-8") }
    guard text.contains(where: { !$0.isWhitespace }) else {
        guard optional else { throw GoogleError.usage("message is empty") }
        return ""
    }
    return text
}

// MARK: - Files

/// Temporary request bodies for multipart uploads live in their own private folder. A helper killed before its
/// `defer` runs leaves a file behind; the next upload sweeps files from dead helpers or older than two hours.
enum UploadStaging {
    static let folderName = "splack.google-uploads"
    static let staleAfter: TimeInterval = 2 * 3600

    static func prepare(root: URL = FileManager.default.temporaryDirectory, now: Date = Date()) throws -> URL {
        let files = FileManager.default
        let folder = root.appendingPathComponent(folderName, isDirectory: true)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              chmod(folder.path, 0o700) == 0 else {
            throw GoogleError.usage("cannot prepare a private folder for uploads")
        }
        sweep(folder, now: now)
        return folder
    }

    static func fileName() -> String {
        let owner = Shots.session(getpid()) ?? "\(getpid())"
        return owner + "-" + UUID().uuidString
    }

    /// Removes leftovers from helpers that were killed or that have been running longer than any upload.
    static func sweep(_ folder: URL, now: Date = Date()) {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let item = folder.appendingPathComponent(name)
            guard let values = try? item.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey]),
                  values.isRegularFile == true else { continue }
            let changed = values.contentModificationDate ?? values.creationDate ?? .distantPast
            if now.timeIntervalSince(changed) > staleAfter || ownerIsGone(name) {
                try? files.removeItem(at: item)
            }
        }
    }

    /// Names are stamped with the helper's process and start time, as in `Shots.session`, so a reused process ID
    /// cannot keep an old upload alive.
    private static func ownerIsGone(_ name: String) -> Bool {
        let parts = name.split(separator: "-", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, let process = pid_t(parts[0]), Int(parts[1]) != nil, Int(parts[2]) != nil else {
            return false
        }
        return Shots.session(process) != parts.prefix(3).joined(separator: "-")
    }
}

/// Google takes a file in two steps. Nobody sees it until the message is posted.
/// `client` is asked for again after the transfer, which can outlast an access token.
func upload(_ file: URL, room: String, thread: String?, client: () async throws -> Client) async throws -> Output {
    let uploaded = try await transferFile(file, name: file.lastPathComponent, room: room, client: client)
    return await send(room: room, thread: thread, text: nil, files: [uploaded], client: try await client())
}

/// Gives Google one file for `room`. Nobody can see it yet.
func transferFile(_ file: URL, name: String, room: String, client: () async throws -> Client) async throws -> Uploaded {
    let boundary = "splack-" + UUID().uuidString
    let package = try multipart(file, name: name, boundary: boundary)
    defer { try? FileManager.default.removeItem(at: package) }
    let uploaded: Uploaded = try await client().upload(
        "media.upload", room + "/attachments:upload", file: package, type: "multipart/related; boundary=\(boundary)")
    let reference = uploaded.attachmentDataRef
    guard firstNonEmpty(reference.attachmentUploadToken, reference.resourceName) != nil else {
        throw GoogleError.badResponse(method: "media.upload")
    }
    return uploaded
}

/// Sends everything in the composer as one message. Mentions are checked before any file leaves the Mac.
func shareFiles(
    _ files: [(file: URL, name: String)], room: String, thread: String?, caption: String, mentions: [String]?,
    cache: inout Cache, client: () async throws -> Client
) async throws -> Output {
    var post: (text: String, markup: String?)?
    if !caption.isEmpty {
        let text = try await compose(caption, mentions: mentions, room: room, client: try await client(), cache: &cache)
        post = googlePost(text, mentions: mentions)
    } else if mentions?.isEmpty == false {
        throw GoogleError.usage("message is empty")
    }
    var uploaded: [Uploaded] = []
    for item in files { uploaded.append(try await transferFile(item.file, name: item.name, room: room, client: client)) }
    return await send(
        room: room, thread: thread, text: post?.text, markup: post?.markup, files: uploaded, client: try await client())
}

/// Writes the request body to a private temporary file, copying a little at a time.
func multipart(_ file: URL, name: String, boundary: String) throws -> URL {
    let values = try? file.resourceValues(forKeys: [.isRegularFileKey])
    guard values?.isRegularFile == true, let input = try? FileHandle(forReadingFrom: file) else {
        throw GoogleError.usage("only ordinary files can be uploaded, not folders or apps")
    }
    defer { try? input.close() }
    let name = safeFileName(name.precomposedStringWithCanonicalMapping)
    let type = UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    let head = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        + (try sharedEncoder.encode(["filename": name]))
        + Data("\r\n--\(boundary)\r\nContent-Type: \(type)\r\n\r\n".utf8)

    let files = FileManager.default
    let staging = try UploadStaging.prepare()
    let package = staging.appending(path: UploadStaging.fileName())
    var finished = false
    defer { if !finished { try? files.removeItem(at: package) } }
    var size = 0
    do {
        guard files.createFile(atPath: package.path, contents: head, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: package)
        defer { try? output.close() }
        try output.seekToEnd()
        while size <= Limit.uploadBytes {
            // Without the pool, every chunk would stay in memory until the end.
            let count = try autoreleasepool {
                let chunk = try input.read(upToCount: Limit.copyBytes) ?? Data()
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            if count == 0 { break }
            size += count
        }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    } catch {
        throw GoogleError.usage("cannot read the file, or there is not enough disk space")
    }
    guard size > 0 else { throw GoogleError.usage("empty files cannot be uploaded") }
    guard size <= Limit.uploadBytes else { throw GoogleError.usage("Google Chat accepts files up to 200 MB") }
    finished = true
    return package
}

/// Looks the file up on its own message, so an ID only ever leads to media that message really has.
func attachment(_ id: String, client: Client) async throws -> (RawMessage.Attachment, String) {
    guard let message = messageID(ofFile: id) else { throw GoogleError.badResponse(method: "messages.get") }
    let raw: RawMessage = try await client.get(
        "messages.get", message, [("fields", RawMessage.Attachment.fields)])
    guard let file = raw.attachment?.first(where: { $0.name == id }) else {
        throw GoogleError.usage("this file is no longer available in Google Chat")
    }
    guard fileInfo(file) != nil, let media = file.attachmentDataRef?.resourceName else {
        throw GoogleError.usage("this file is stored in Google Drive; open it there instead")
    }

    return (file, media)
}

func download(
    _ id: String, client: () async throws -> Client, choose: (String) async throws -> URL
) async throws -> Output {
    let (file, media) = try await attachment(id, client: try await client())
    let destination = try await choose(safeFileName(file.contentName))
    let (temporary, type) = try await client().download("media.download", media: media)
    defer { try? FileManager.default.removeItem(at: temporary) }
    if type == "text/html", let expected = file.contentType, !expected.hasPrefix("text/html") {
        throw GoogleError.usage("Google sent a web page instead of the file")
    }
    try place(temporary, at: destination)
    return Output()
}

/// Marks the file as downloaded, so Gatekeeper checks it, then swaps it in whole.
func place(_ temporary: URL, at destination: URL) throws {
    let files = FileManager.default
    do {
        let staging = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: staging) }
        var staged = staging.appending(path: "download")
        try files.moveItem(at: temporary, to: staged)
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Splack",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        try? staged.setResourceValues(values)  // some network volumes cannot store it
        guard rename(staged.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    } catch {
        throw GoogleError.usage("cannot save the file there")
    }
}

@MainActor
func show(_ panel: NSSavePanel, cancelled: String) throws -> URL {
    guard CGSessionCopyCurrentDictionary() != nil else {
        throw GoogleError.usage("choosing a file needs a desktop session")
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.mainMenu = editMenu()
    app.activate(ignoringOtherApps: true)
    panel.level = .floating
    guard panel.runModal() == .OK, let url = panel.url else { throw GoogleError.usage(cancelled) }
    panel.orderOut(nil)
    return url
}

@MainActor
func chooseUpload() throws -> URL {
    let panel = NSOpenPanel()
    panel.message = "Choose a file to share in Google Chat"
    panel.prompt = "Upload"
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    return try show(panel, cancelled: "upload cancelled")
}

/// The panel itself asks before replacing an existing file.
@MainActor
func chooseDestination(name: String) throws -> URL {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    return try show(panel, cancelled: "download cancelled")
}

/// Command-V and friends only work in the panel's text fields when menu items provide them.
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

// MARK: - Client configuration

/// The Desktop app OAuth client that the user downloads from Google Cloud.
struct Installed: Codable, Equatable, Sendable {
    var client_id: String
    var client_secret: String?

    static let file = URL.applicationSupportDirectory.appending(path: "Splack/google.json")

    /// Only the ID and secret are used. Endpoints in the file are ignored, so it cannot redirect tokens.
    static func load(from file: URL = file) throws -> Installed {
        struct File: Decodable { var installed: Installed?; var web: Ignored? }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch {
            throw GoogleError.usage(
                "cannot read ~/Library/Application Support/Splack/google.json; see GOOGLE.md for setup")
        }
        guard let data = try? handle.read(upToCount: 65_536),
              let content = try? sharedDecoder.decode(File.self, from: data) else {
            throw GoogleError.usage("google.json is not an OAuth client file from Google Cloud")
        }
        guard let installed = content.installed else {
            throw GoogleError.usage(
                content.web == nil ? "google.json has no \"installed\" client"
                    : "google.json is for a web application; create a Desktop app client instead")
        }
        guard installed.client_id.wholeMatch(of: #/[A-Za-z0-9_.\-]{1,200}\.apps\.googleusercontent\.com/#) != nil else {
            throw GoogleError.usage("google.json does not contain a valid client ID")
        }
        return installed
    }

    /// Reads a public client ID that is preconfigured by the publisher or a team. It has no secret.
    /// The input must be exactly the ID, so nothing else can reach the sign-in link.
    static func readID(from input: FileHandle = .standardInput) throws -> Installed {
        let limit = 200 + ".apps.googleusercontent.com".utf8.count
        // Checking for ASCII first keeps Unicode equivalents of a letter from matching it.
        guard let data = try readSignIn(from: input, limit: limit), let id = String(validating: data, as: Unicode.ASCII.self),
              id.wholeMatch(of: #/[A-Za-z0-9_\-]{1,200}\.apps\.googleusercontent\.com/#) != nil else {
            throw GoogleError.usage("the Google client ID is not valid; it must end in .apps.googleusercontent.com")
        }
        return Installed(client_id: id, client_secret: nil)
    }

    var fields: [(String, String)] {
        [("client_id", client_id)] + (firstNonEmpty(client_secret).map { [("client_secret", $0)] } ?? [])
    }
}

/// Everything on stdin, or nil when it is longer than `limit`. A failed read is an error, never the end of
/// the input, so sign-in cannot act on part of what was sent.
func readSignIn(from input: FileHandle = .standardInput, limit: Int) throws -> Data? {
    var data = Data()
    do {
        while let chunk = try input.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { return nil }
        }
    } catch {
        throw GoogleError.usage("cannot read the sign-in details from stdin")
    }
    return data
}

// MARK: - Stored session

struct Session: Codable, Sendable {
    var client: Installed  // the client that owns the refresh token
    var me: String  // users/{id}
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var readState: Bool  // whether the optional permission was granted
    var domain: String?  // the organization, when Google says; only for telling sign-ins apart
    var state: SavedState.Key?  // survives token refreshes and signing in to the same account again

    var needsRefresh: Bool { expiresAt.timeIntervalSinceNow < 300 }
}

extension SavedState { static let provider = "google" }

extension Session {
    /// From the ID token at sign-in.
    var account: String? { accountKey(me) }
    /// Tells one sign-in from another when `account` is unknown.
    var signInID: String { refreshToken }

    /// Whether this is the same person, OAuth client, grant and permissions. The access token may differ.
    func isSameSignIn(as other: Session) -> Bool {
        account != nil && me == other.me && signInID == other.signInID && client == other.client
            && readState == other.readState
    }
}

/// Whose session it is, even when the rest of it is damaged.
struct SessionOwner: Decodable {
    var me: String?
    var account: String? { me.flatMap(accountKey) }
}

/// One generic password in the login keychain holds the whole session.
enum Keychain {
    static var service: String { AccountSlot.name("splack.google-cli") }
    private static var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "session"]
    }

    static func load() throws -> Session? {
        let data = try read()
        SignInSlot.loaded(data)
        guard let data else { return nil }
        guard let session = try? sharedDecoder.decode(Session.self, from: data) else {
            throw GoogleError.known("saved Google session is unreadable; run `google logout`, then `google login`", .signedOut)
        }
        return session
    }

    #if GOOGLE_TESTS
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
        query.merge(KeychainPolicy.readOptions(AccountSlot.processArguments(provider: "google"))) { _, option in option }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw GoogleError.usage("cannot read the Google session from Keychain") }
        return data
    }

    static func save(_ session: Session) throws {
        let data = try sharedEncoder.encode(session)
        let value: [CFString: Any] = [kSecValueData: data]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            let new = item.merging(value) { $1 }.merging([kSecAttrLabel: "Splack Google session" + (AccountSlot.number == 1 ? "" : " \(AccountSlot.number)")]) { $1 }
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
        throw GoogleError.usage("Keychain error: \(reason)")
    }
    #endif
}

/// Serializes session changes between processes. Close the descriptor to unlock.
func lockSession() throws -> Int32 {
    #if GOOGLE_TESTS
    let path = AccountSlot.name(TestHooks.support.path) + ".lock"
    #else
    let path = NSTemporaryDirectory() + AccountSlot.name("splack.google-cli") + ".lock"
    #endif
    let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw GoogleError.usage("cannot lock the Google session") }
    while flock(descriptor, LOCK_EX) != 0 {
        guard errno == EINTR else {
            close(descriptor)
            throw GoogleError.usage("cannot lock the Google session")
        }
    }
    return descriptor
}

/// The saved session, refreshed when its access token is about to expire.
func currentSession() async throws -> Session {
    if let session = try Keychain.load(), !session.needsRefresh { return session }

    // Re-read under the lock: another process may have just refreshed or signed out.
    let lock = try lockSession()
    defer { close(lock) }
    guard let session = try Keychain.load() else { throw GoogleError.known("not signed in; run `google login`", .signedOut) }
    guard session.needsRefresh else { return session }
    let refreshed = try await refresh(session, client: Client(token: nil))
    try Keychain.save(refreshed)
    return refreshed
}

/// Gives a command that only reads one new token, when Google refuses one that should still be good.
/// Several requests can be refused together. They share a single attempt, and so does every later one.
actor ReadRecovery {
    /// What the next request should use.
    private(set) var token: String
    private let session: Session  // the one whose account this command has checked
    private let slot = AccountSlot.number
    private var attempt: Task<String?, Never>?

    init(_ session: Session) {
        self.session = session
        token = session.accessToken
    }

    /// Nil when there is no other token to try, and then the refusal stands.
    func renewedToken(after refused: String) async -> String? {
        // Task, unlike Task.detached, stays in this command's slot.
        let attempt = self.attempt ?? Task { [session, slot] in await Self.renew(session, slot: slot) }
        self.attempt = attempt
        guard let renewed = await attempt.value, renewed != refused else { return nil }
        token = renewed
        return renewed
    }

    /// Under the lock, so nobody can sign out or in between the check and the save. Whatever goes wrong, the
    /// saved session stays as it was, and the caller reports Google's refusal of the read.
    private static func renew(_ session: Session, slot: Int) async -> String? {
        guard session.account != nil, AccountSlot.number == slot, let lock = try? lockSession() else { return nil }
        defer { close(lock) }
        do {
            guard let saved = try Keychain.load(), saved.isSameSignIn(as: session) else { return nil }
            // Another process was refused too, and has already refreshed it.
            if saved.accessToken != session.accessToken, !saved.needsRefresh { return saved.accessToken }
            let renewed = try await refresh(saved, client: Client(token: nil), confirmingUser: true)
            try Keychain.save(renewed)
            return renewed.accessToken
        } catch {
            return nil
        }
    }
}

/// With `confirmingUser`, Google must also say that the new token is for the same person and permissions.
func refresh(_ session: Session, client: Client, confirmingUser: Bool = false) async throws -> Session {
    let reply: TokenReply = try await client.postOAuth("token", session.client.fields + [
        ("grant_type", "refresh_token"), ("refresh_token", session.refreshToken),
    ])
    if confirmingUser { try reply.confirm(session) }
    var refreshed = session
    refreshed.accessToken = try reply.accessToken()
    refreshed.refreshToken = firstNonEmpty(reply.refresh_token) ?? session.refreshToken
    refreshed.expiresAt = Date(timeIntervalSinceNow: reply.expires_in ?? 3600)
    return refreshed
}

// MARK: - OAuth

/// Google's flow for desktop apps: system browser, loopback redirect and PKCE.
/// https://developers.google.com/identity/protocols/oauth2/native-app
enum OAuth {
    static let timeout: TimeInterval = 300
    static let manualPort: UInt16 = 47825

    /// SPLACK_MANUAL_OAUTH=1 leaves opening the sign-in page to someone else.
    static var isManual: Bool { ProcessInfo.processInfo.environment["SPLACK_MANUAL_OAUTH"] == "1" }
    static let scopes = [
        "openid",
        "https://www.googleapis.com/auth/chat.spaces.readonly",
        "https://www.googleapis.com/auth/chat.memberships.readonly",
        "https://www.googleapis.com/auth/chat.messages",
    ]
    /// Sign-in works without this one; `unread` is then always false.
    static let readStateScope = "https://www.googleapis.com/auth/chat.users.readstate.readonly"

    static func authorizeURL(clientID: String, redirect: String, state: String, verifier: String) -> URL? {
        URL(string: "https://accounts.google.com/o/oauth2/v2/auth?" + formEncode([
            ("client_id", clientID), ("redirect_uri", redirect), ("response_type", "code"),
            ("scope", (scopes + [readStateScope]).joined(separator: " ")), ("state", state),
            ("code_challenge", base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))),
            ("code_challenge_method", "S256"), ("access_type", "offline"), ("prompt", "select_account consent"),
        ]))
    }

    static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw GoogleError.usage("cannot generate random data")
        }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ text: some StringProtocol) -> Data? {
        let base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
    }
}

struct TokenReply: Decodable {
    private struct Claims: Decodable { var sub: String; var aud: String; var hd: String? }

    var access_token: String?
    var refresh_token: String?
    var expires_in: Double?
    var scope: String?
    var id_token: String?

    func accessToken() throws -> String {
        guard let token = access_token, !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw GoogleError.usage("Google did not return an access token")
        }
        return token
    }

    /// Users can clear individual permissions on the consent screen.
    func session(client: Installed) throws -> Session {
        let granted = Set((scope ?? "").split(separator: " ").map(String.init))
        let missing = OAuth.scopes.filter { !granted.contains($0) }.map { $0.split(separator: "/").last ?? "" }
        guard missing.isEmpty else {
            throw GoogleError.known(
                "Google did not grant \(missing.joined(separator: ", ")); sign in again and allow the required permissions",
                .permissionMissing)
        }
        guard let refresh = firstNonEmpty(refresh_token) else {
            throw GoogleError.usage("Google did not return a refresh token")
        }
        let claims = try claims(clientID: client.client_id)
        return Session(
            client: client, me: "users/" + claims.sub, accessToken: try accessToken(),
            refreshToken: refresh, expiresAt: Date(timeIntervalSinceNow: expires_in ?? 3600),
            readState: granted.contains(OAuth.readStateScope),
            domain: firstNonEmpty(claims.hd).map { clean($0, limit: Limit.nameCharacters) })
    }

    /// Google leaves `scope` out of a refresh when it can, and that means nothing changed. The ID token must be there.
    func confirm(_ session: Session) throws {
        let claims = try claims(clientID: session.client.client_id)
        let granted = scope.map { Set($0.split(separator: " ").map(String.init)) }
        guard "users/" + claims.sub == session.me,
              granted.map({ $0.isSuperset(of: OAuth.scopes) && $0.contains(OAuth.readStateScope) == session.readState }) ?? true
        else { throw GoogleError.usage("Google did not confirm the account") }
    }

    /// The ID token comes straight from Google over TLS, so its signature needs no separate check.
    private func claims(clientID: String) throws -> Claims {
        let parts = (id_token ?? "").split(separator: ".")
        guard parts.count == 3, let data = OAuth.decodeBase64URL(parts[1]),
              let claims = try? sharedDecoder.decode(Claims.self, from: data), claims.aud == clientID,
              claims.sub.wholeMatch(of: #/[0-9]{1,255}/#) != nil else {
            throw GoogleError.usage("Google did not identify the account")
        }
        return claims
    }
}

/// With an account to `reconnect`, saves only a sign-in to that account, and with `seen`, only replaces that session.
/// Anything else leaves this Mac as it was.
func login(with installed: Installed, reconnect account: String?, newSlot: Bool, seen: SeenSession? = nil) async throws {
    let slot = try SignInSlot(reconnect: account, newSlot: newSlot, seen: seen)
    let state = try OAuth.randomToken()
    let verifier = try OAuth.randomToken()
    let manual = OAuth.isManual
    let server = try CallbackServer(port: manual ? OAuth.manualPort : 0)
    guard let url = OAuth.authorizeURL(
        clientID: installed.client_id, redirect: server.redirect, state: state, verifier: verifier) else {
        throw GoogleError.usage("cannot create the sign-in link")
    }
    if manual {
        server.start = url
    } else if LSOpenCFURLRef(url as CFURL, nil) != noErr {
        throw GoogleError.usage("cannot open the browser")
    }
    let code = try server.waitForCode(state: state)

    let reply: TokenReply = try await Client(token: nil).postOAuth("token", installed.fields + [
        ("grant_type", "authorization_code"), ("code", code), ("code_verifier", verifier),
        ("redirect_uri", server.redirect),
    ])
    let session = try reply.session(client: installed)
    let lock = try lockSession()
    defer { close(lock) }
    try SavedState.saveSignIn(session, in: slot)
}

/// Drops a sign-in that turned out to be connected in another slot. Providers can share one grant between
/// sign-ins of the same person, so revoking it here would end the other one as well.
func forget() throws {
    let lock = try lockSession()
    defer { close(lock) }
    try Keychain.delete()
    SavedState.forget()
    Cache.delete()
}

/// Always forgets the local session, even when Google cannot be reached.
func logout() async throws {
    let lock = try lockSession()
    defer { close(lock) }
    let session = try? Keychain.load()
    Cache.delete()
    try Keychain.delete()
    SavedState.forget()
    guard let session else { return }
    do {
        let _: Ignored = try await Client(token: nil).postOAuth("revoke", [("token", session.refreshToken)])
    } catch let error as GoogleError where error.isSignedOut {
        return
    } catch {
        throw GoogleError.usage("signed out on this Mac, but Google may not have revoked access: \(describe(error))")
    }
}

// MARK: - Loopback callback

/// Listens on 127.0.0.1 only, for one OAuth redirect. Port 0 picks a free port.
final class CallbackServer {
    private struct Connection {
        var descriptor: Int32
        var request = Data()
        var deadline = Date(timeIntervalSinceNow: 10)
    }

    private let listener: Int32
    private var connections: [Connection] = []
    let port: UInt16
    /// When set, /start redirects here. Only manual sign-in uses it.
    var start: URL?
    var redirect: String { "http://127.0.0.1:\(port)" }

    init(port requested: UInt16 = 0) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = requested.bigEndian
        // Lets a fixed port be used again right after a sign-in, but not while another one is listening.
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let ready = descriptor >= 0 && withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && listen(descriptor, 16) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        guard ready else {
            let inUse = errno == EADDRINUSE
            if descriptor >= 0 { close(descriptor) }
            throw GoogleError.usage(
                inUse ? "127.0.0.1:\(requested) is in use; another sign-in may be open" : "cannot listen on 127.0.0.1")
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        configure(descriptor)
    }

    deinit {
        close(listener)
        for connection in connections { close(connection.descriptor) }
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
            var polls = ([listener] + connections.map(\.descriptor)).map {
                pollfd(fd: $0, events: Int16(POLLIN), revents: 0)
            }
            guard poll(&polls, nfds_t(polls.count), 500) >= 0 || errno == EINTR else {
                throw GoogleError.usage("cannot receive the Google callback")
            }
            let ready = Set(polls.filter { $0.revents != 0 }.map(\.fd))

            var open: [Connection] = []
            var result: Result<String, GoogleError>?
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

            if ready.contains(listener) {
                let descriptor = accept(listener, nil, nil)
                guard descriptor >= 0 else { continue }
                guard connections.count < 16 else { close(descriptor); continue }
                configure(descriptor)
                connections.append(Connection(descriptor: descriptor))
            }
        }
        throw GoogleError.known("sign-in timed out; run `google login` to try again", .signInTimeout)
    }

    /// Returns nil for anything that is not our redirect, so stray requests cannot end the sign-in.
    private func respond(to request: Data, on descriptor: Int32, state: String) -> Result<String, GoogleError>? {
        let line = String(decoding: request.prefix { $0 != 0x0D }, as: UTF8.self).split(separator: " ")
        if let start, line.count == 3, line[0] == "GET", line[1] == "/start" {
            // The redirect holds the state and the PKCE challenge, never the verifier or client secret.
            reply(on: descriptor, status: "302 Found", text: "Continue in Google.", location: start)
            return nil
        }
        guard line.count == 3, line[0] == "GET", line[1].hasPrefix("/"),
              let url = URLComponents(string: redirect + line[1]), url.path == "/" else {
            reply(on: descriptor, status: "404 Not Found", text: "Not found.")
            return nil
        }
        func value(_ name: String) -> String? { firstNonEmpty(url.queryItems?.first { $0.name == name }?.value) }
        guard value("state") == state else {
            reply(on: descriptor, status: "400 Bad Request", text: "This sign-in link is not valid. Start again from Splack.")
            return nil
        }
        if let code = value("code") {
            reply(on: descriptor, status: "200 OK", text: "Google approved the request. You can close this tab.")
            return .success(code)
        }
        reply(on: descriptor, status: "200 OK", text: "Google sign-in was not completed. You can close this tab.")
        return .failure(.usage(Self.refusal(value("error"))))
    }

    /// Fixed text for each code, so nothing from the callback is repeated. Google shows most policy
    /// refusals on its own page instead, and then never calls back.
    private static func refusal(_ code: String?) -> String {
        switch code {
        case "access_denied": "sign-in cancelled in Google"
        case "admin_policy_enforced":
            "your Google Workspace administrator does not allow this app; ask them to approve it, then sign in again"
        case "org_internal":
            "this Google client only accepts accounts from its own organization; sign in with your work account"
        default: "Google did not approve the sign-in"
        }
    }

    private func reply(on descriptor: Int32, status: String, text: String, location: URL? = nil) {
        let redirect = location.map { "Location: \($0.absoluteString)\r\n" } ?? ""
        let html = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>Splack</title><p>\(text)</p></html>"
        let response = """
            HTTP/1.1 \(status)\r
            Content-Type: text/html; charset=utf-8\r
            Content-Length: \(html.utf8.count)\r
            Content-Security-Policy: default-src 'none'\r
            Referrer-Policy: no-referrer\r
            Cache-Control: no-store\r
            Connection: close\r
            \(redirect)\r
            \(html)
            """
        let bytes = Array(response.utf8)
        _ = write(descriptor, bytes, bytes.count)
    }
}

// MARK: - Entry point

/// These patterns also keep IDs safe inside URLs and filters.
/// `list` checks every conversation, and a regex literal would be compiled again each time.
func isSpace(_ id: String) -> Bool {
    let prefix = "spaces/".utf8
    let name = id.utf8.dropFirst(prefix.count)
    return id.utf8.starts(with: prefix) && (1...128).contains(name.count) && name.allSatisfy { byte in
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"): return true
        default: return false
        }
    }
}

/// One person by number. Google also accepts "users/all" and email addresses, which are not one exact identity.
func isUser(_ id: String) -> Bool {
    let prefix = "users/".utf8
    let digits = id.utf8.dropFirst(prefix.count)
    return id.utf8.starts(with: prefix) && (1...Limit.userIDDigits).contains(digits.count)
        && digits.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
}

/// Whether `id` is a resource such as spaces/A/messages/M directly inside `parent`.
func isChild(_ id: String, _ kind: String, of parent: String) -> Bool {
    let prefix = "\(parent)/\(kind)/"
    return id.hasPrefix(prefix)
        && id.dropFirst(prefix.count).wholeMatch(of: #/[A-Za-z0-9_\-][A-Za-z0-9_.\-]{0,255}/#) != nil
}

/// The message that holds an attachment such as spaces/A/messages/M/attachments/F, or nil if it is not one.
/// The last part is only ever compared, never put in a URL.
func messageID(ofFile id: String) -> String? {
    guard let match = id.wholeMatch(
        of: #/(spaces\/[A-Za-z0-9_\-]{1,128}\/messages\/[A-Za-z0-9_\-][A-Za-z0-9_.\-]{0,255})\/attachments\/[!-.0-~]{1,1024}/#)
    else { return nil }
    return String(match.1)
}

/// Accepts an emoji, a shortcode Splack knows, or the name of a custom emoji, with or without colons.
func parseEmoji(_ text: String) -> Emoji? {
    let name = text.trimmingCharacters(in: [":"])
    let alias = ["+1": "thumbsup", "-1": "thumbsdown"][name] ?? name
    if let known = shortcodes.first(where: { $0.key == alias })?.value { return Emoji(unicode: known) }
    if name.wholeMatch(of: #/[A-Za-z0-9_\-]{1,100}/#) != nil, name.contains(where: { !$0.isNumber }) {
        return Emoji(customEmoji: Emoji.Custom(emojiName: name))
    }
    let isEmoji = name.count == 1 && name.utf8.count <= 64
        && name.unicodeScalars.contains { $0.properties.isEmoji && !$0.isASCII || $0 == "\u{20E3}" }
    return isEmoji ? Emoji(unicode: name) : nil
}

enum Command {
    case login
    case logout
    case forget
    case list(ListMode)
    case sync
    case history(String, before: String?)
    case replies(String, thread: String)
    // `mentions` is nil without the option, which leaves "@Full Name" to be resolved.
    case send(String, mentions: [String]?)
    case reply(String, thread: String, mentions: [String]?)
    case edit(String, message: String, mentions: [String]?)
    case delete(message: String)
    case react(message: String, Emoji)
    case unreact(message: String, Emoji)
    case upload(String, thread: String?)
    case download(String)
    case preview(String)
    case thumbnail(String)

    /// Whether a refused token may be renewed on the way. Never for a command that changes something, not even
    /// for the lookups it begins with, and not for `download`, which can wait in a save panel.
    var onlyReads: Bool {
        switch self {
        case .list, .sync, .history, .replies, .preview, .thumbnail: true
        case .login, .logout, .forget, .send, .reply, .edit, .delete, .react, .unreact, .upload, .download: false
        }
    }

    private static let usage = """
        usage: google login [--new] | logout | forget | check | list [--refresh or --resume] | sync | history ROOM [--before=CREATE_TIME,MESSAGE] | replies ROOM THREAD | \
        send ROOM [--mentions=ID,ID] | reply ROOM THREAD [--mentions=ID,ID] | edit ROOM TS [--mentions=] | delete ROOM TS | react ROOM TS EMOJI | unreact ROOM TS EMOJI | \
        upload ROOM [THREAD] | share ROOM [THREAD] --files=ID,ID [--mentions=ID,ID] | download FILE_ID | preview FILE_ID | thumbnail FILE_ID display
        """

    init(_ arguments: [String]) throws {
        func room() throws -> String {
            guard isSpace(arguments[1]) else {
                throw GoogleError.usage("ROOM must be a conversation ID from `google list`")
            }
            return arguments[1]
        }
        func thread() throws -> String {
            guard isChild(arguments[2], "threads", of: try room()) else {
                throw GoogleError.usage("THREAD must be the `thread` of a message in ROOM")
            }
            return arguments[2]
        }
        func message() throws -> String {
            guard isChild(arguments[2], "messages", of: try room()) else {
                throw GoogleError.usage("TS must be the `ts` of a message in ROOM")
            }
            return arguments[2]
        }
        func emoji() throws -> Emoji {
            guard let emoji = parseEmoji(arguments[3]) else {
                throw GoogleError.usage("EMOJI must be one emoji, or a name such as thumbsup")
            }
            return emoji
        }
        /// The final argument at `index`, if there is one. An empty list means nobody.
        func mentions(at index: Int) throws -> [String]? {
            guard arguments.count > index else { return nil }
            let option = "--mentions="
            guard arguments[index].utf8.starts(with: option.utf8) else { throw GoogleError.usage(Self.usage) }
            let list = arguments[index].utf8.dropFirst(option.utf8.count)
            guard !list.isEmpty else { return [] }
            var ids: [String] = []
            for part in list.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false) {
                let id = String(decoding: part, as: UTF8.self)
                guard isUser(id) else {
                    throw GoogleError.usage("--mentions takes user IDs such as users/123, separated by commas")
                }
                if !ids.contains(id) { ids.append(id) }
            }
            guard ids.count <= Limit.mentions else {
                throw GoogleError.usage("a message can mention at most \(Limit.mentions) people")
            }
            return ids
        }
        switch (arguments.first, arguments.count) {
        case ("login", 1): self = .login
        case ("logout", 1): self = .logout
        case ("forget", 1): self = .forget
        case ("list", 1): self = .list(.full)
        case ("list", 2):
            guard let mode = ListMode(rawValue: arguments[1]), mode != .full else { throw GoogleError.usage(Self.usage) }
            self = .list(mode)
        case ("sync", 1): self = .sync
        case ("history", 2): self = .history(try room(), before: nil)
        case ("history", 3):
            let space = try room()
            let option = "--before="
            let cursor = String(arguments[2].dropFirst(option.count))
            let parts = cursor.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            guard arguments[2].hasPrefix(option), parts.count == 2,
                  parts[0].wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z/#) != nil,
                  !Clock().read(String(parts[0])).date.isEmpty,
                  isChild(String(parts[1]), "messages", of: space) else { throw GoogleError.usage(Self.usage) }
            self = .history(space, before: cursor)
        case ("send", 2), ("send", 3): self = .send(try room(), mentions: try mentions(at: 2))
        case ("replies", 3): self = .replies(try room(), thread: try thread())
        case ("reply", 3), ("reply", 4):
            self = .reply(try room(), thread: try thread(), mentions: try mentions(at: 3))
        case ("edit", 3), ("edit", 4):
            let chosen = try mentions(at: 3)
            guard chosen?.isEmpty != false else {
                throw GoogleError.usage("an edit cannot mention people; use an empty --mentions= and send a new message instead")
            }
            self = .edit(try room(), message: try message(), mentions: chosen)
        case ("delete", 3): self = .delete(message: try message())
        case ("react", 4): self = .react(message: try message(), try emoji())
        case ("unreact", 4): self = .unreact(message: try message(), try emoji())
        case ("upload", 2): self = .upload(try room(), thread: nil)
        case ("upload", 3): self = .upload(try room(), thread: try thread())
        case ("download", 2), ("preview", 2):
            guard messageID(ofFile: arguments[1]) != nil else {
                throw GoogleError.usage("FILE_ID must be the `id` of a file from `google history`")
            }
            self = arguments[0] == "preview" ? .preview(arguments[1]) : .download(arguments[1])
        case ("thumbnail", 3):
            guard messageID(ofFile: arguments[1]) != nil, arguments[2] == "display" else {
                throw GoogleError.usage("usage: google thumbnail FILE_ID display")
            }
            self = .thumbnail(arguments[1])
        default: throw GoogleError.usage(Self.usage)
        }
    }
}

extension AccountCommand {
    func session() async throws -> Session {
        let session = try await currentSession()
        try check(accountKey(session.me))
        return session
    }

    /// The saved session of the expected account as it is, or nil when an ordinary command has to see to it first.
    /// It never uses the network or the session lock, and it never reports a sign-out.
    func savedSession() throws -> Session? {
        let loaded: Session?
        do { loaded = try Keychain.load() } catch GoogleError.known(_, .signedOut) { return nil }
        guard let saved = loaded else { return nil }
        try check(accountKey(saved.me))
        return saved.needsRefresh ? nil : saved
    }

    func signedIn() async throws -> Client { Client(token: try await session().accessToken) }
}

#if GOOGLE_TESTS
/// Stands in for everything outside the process.
enum TestHooks {
    nonisolated(unsafe) static var protocols: [AnyClass] = []
    nonisolated(unsafe) static var keychains: [Int: Data] = [:]
    static var keychain: Data? {
        get { keychains[AccountSlot.number] }
        set { keychains[AccountSlot.number] = newValue }
    }
    static let support = FileManager.default.temporaryDirectory
        .appendingPathComponent("google-tests-\(UUID().uuidString)", isDirectory: true)
}
#endif

/// The slot applies to everything the command does, including its refreshes and uploads.
func run(_ input: [String]) async -> Output {
    guard let (slot, arguments) = try? AccountSlot.split(input, provider: SavedState.provider) else {
        return Output(error: AccountSlot.Invalid.message)
    }
    return await AccountSlot.$number.withValue(slot) {
        await SignInSlot.watching(arguments) { await runInSlot(arguments) }
    }
}

private func runInSlot(_ input: [String]) async -> Output {
    do {
        let request = try AccountCommand(input)
        if let shots = try Shots.run(request) { return Output(shots: shots) }
        let (given, seen) = try SignInSlot.split(request.arguments)
        let newSlot = given.first == "login" && given.last == "--new"
        let arguments = newSlot ? Array(given.dropLast()) : given
        let restore = try KeychainPolicy.begin(arguments)
        defer { KeychainPolicy.end(restore) }
        if arguments == ["unlock"] {
            guard try Keychain.load() != nil else { throw GoogleError.known("not signed in; run `google login`", .signedOut) }
            return Output()
        }
        if let command = try SavedState.Command(request) { return try SavedState.run(command, request) }
        if arguments == ["login", "--config-stdin"] {
            guard let data = try readSignIn(limit: 8192),
                  let path = String(data: data, encoding: .utf8), path.hasPrefix("/"),
                  !path.contains("\0"), path.lowercased().hasSuffix(".json") else {
                throw GoogleError.usage("Choose the desktop client JSON file downloaded from Google Cloud.")
            }
            let file = URL(fileURLWithPath: path)
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= 65_536 else {
                throw GoogleError.usage("Choose a desktop client JSON file smaller than 64 KB.")
            }
            try await login(with: Installed.load(from: file), reconnect: request.reconnect, newSlot: newSlot, seen: seen)
            return Output()
        }
        if arguments == ["login", "--client-id-stdin"] {
            do {
                try await login(with: Installed.readID(), reconnect: request.reconnect, newSlot: newSlot, seen: seen)
            } catch let error as GoogleError where error.isClientRefusal {
                return Output(
                    error: "Google couldn’t use this client ID alone. Choose the desktop client JSON file from Google Cloud.",
                    clientRefused: true)
            }
            return Output()
        }
        if let share = try ShareCommand(arguments) {
            let room: String, thread: String?, mentions: [String]?
            switch try Command(share.post) {
            case .send(let space, let chosen): (room, thread, mentions) = (space, nil, chosen)
            case .reply(let space, let root, let chosen): (room, thread, mentions) = (space, root, chosen)
            default: throw GoogleError.usage("this command cannot share files")
            }
            let caption = try readMessage(optional: true)
            let shots = try Shots.current()
            let files = try share.files.map(shots.outgoing)
            let session = try await request.session()
            let before = Cache.load(account: session.me)
            var cache = before
            defer {
                if cache != before {
                    cache.prune()
                    cache.save()
                }
            }
            return try await shareFiles(
                files, room: room, thread: thread, caption: caption, mentions: mentions, cache: &cache, client: request.signedIn)
        }
        if arguments == ["check"] { return try await checkConnection(request) }
        let command = try Command(arguments)
        var text = ""
        var plan = SyncRequest()
        switch command {
        case .sync:
            guard let request = SyncRequest.read(),
                  request.isValid(room: isSpace, thread: { isChild($1, "threads", of: $0) }, time: isGoogleTime, gap: { _, _ in false })
            else { throw GoogleError.usage("sync takes its plan as JSON on stdin") }
            plan = request
        case .login:
            try await login(with: Installed.load(), reconnect: request.reconnect, newSlot: newSlot, seen: seen)
            return Output()
        case .logout:
            try await logout()
            return Output()
        case .forget:
            try forget()
            return Output()
        case .upload(let room, let thread):
            _ = try await request.signedIn()  // before asking for a file
            return try await upload(try await chooseUpload(), room: room, thread: thread, client: request.signedIn)
        case .download(let id):
            return try await download(id, client: request.signedIn, choose: chooseDestination)
        case .preview(let id):
            return try await previewFile(id, client: Client(reading: request.session()))
        case .thumbnail(let id):
            return try await thumbnail(id, client: Client(reading: request.session()))
        case .send, .reply, .edit:
            text = try readMessage()
        default:
            break
        }

        let session: Session
        if plan.fast {
            // Not even a token request: renewing one is left to ordinary sync.
            guard let saved = try request.savedSession() else { return Output(fastUnavailable: true) }
            session = saved
        } else {
            session = try await request.session()
        }
        let before = Cache.load(account: session.me)
        var cache = before
        defer {
            if cache != before {
                cache.prune()
                cache.save()
            }
        }
        var output = try await perform(
            command, text: text, plan: plan, me: session.me, unread: session.readState,
            // A fast read is one request. Renewing a refused token is left to the next ordinary pass.
            client: command.onlyReads && !plan.fast ? Client(reading: session) : Client(token: session.accessToken), cache: &cache)
        // Two of someone's accounts usually share a name, but not an organization.
        if case .list = command { output.accountName = firstNonEmpty(session.domain, cache.users[session.me]) }
        return output
    } catch is AccountCommand.Changed {
        return Output(error: AccountCommand.Changed.message, accountChanged: true)
    } catch is KeychainPolicy.ApprovalRequired {
        return Output(error: "Google Chat needs Keychain access. Open Settings → Accounts to reconnect.", needsApproval: true)
    } catch {
        return Output(failure: error)
    }
}

/// Every command that uses the cache.
func perform(
    _ command: Command, text: String, plan: SyncRequest = SyncRequest(), me: String, unread: Bool, client: Client, cache: inout Cache
) async throws -> Output {
    switch command {
    case .login, .logout, .forget, .upload, .download, .preview, .thumbnail:
        break  // handled by run
    case .list(let mode):
        return await list(me: me, unread: unread, mode, client: client, cache: &cache)
    case .sync:
        return await sync(plan, me: me, readState: unread, client: client, cache: &cache)
    case .history(let room, let before):
        return await history(room: room, before: before, me: me, client: client, cache: &cache)
    case .replies(let room, let thread):
        return await replies(room: room, thread: thread, me: me, client: client, cache: &cache)
    case .send(let room, let mentions):
        let text = try await compose(text, mentions: mentions, room: room, client: client, cache: &cache)
        let post = googlePost(text, mentions: mentions)
        return await send(room: room, text: post.text, markup: post.markup, me: me, client: client)
    case .reply(let room, let thread, let mentions):
        let text = try await compose(text, mentions: mentions, room: room, client: client, cache: &cache)
        let post = googlePost(text, mentions: mentions)
        return await send(
            room: room, thread: thread, text: post.text, markup: post.markup, me: me, client: client)
    case .edit(let room, let message, let mentions):
        let text = try await compose(text, mentions: mentions, room: room, client: client, cache: &cache)
        let post = googlePost(text, mentions: mentions)
        try await edit(message: message, text: post.text, markup: post.markup, client: client)
    case .delete(let message):
        try await delete(message: message, client: client)
    case .react(let message, let emoji):
        cache.reactions[message] = nil
        try await react(message: message, emoji: emoji, client: client)
    case .unreact(let message, let emoji):
        cache.reactions[message] = nil
        try await unreact(message: message, emoji: emoji, me: me, client: client)
    }
    return Output()
}

func encode(_ output: Output) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(output) + [0x0A]
}

#if !GOOGLE_TESTS
let output = await run(Array(CommandLine.arguments.dropFirst()))
try? FileHandle.standardOutput.write(contentsOf: encode(output))
exit(output.error.isEmpty ? 0 : 1)
#endif
