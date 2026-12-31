// Search, files, profiles and small images for the Slack helper. See docs/SLACK.md.
import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

private let artSourceOptions = [
    kCGImageSourceShouldCache: false,
    kCGImageSourceShouldCacheImmediately: false,
] as CFDictionary
private let artImageTypes = [UTType.png, .jpeg, .gif, .webP].map(\.identifier)
private let artDecoder = JSONDecoder()
private let featureEncoder = JSONEncoder()

enum FeatureLimit {
    static let searchResults = 50
    static let queryCharacters = 1_000
    static let fileNameCharacters = 120
    static let fileNameBytes = 240  // the file system allows 255
    static let artKeys = 64
    static let presenceUsers = 5
    static let artRequestBytes = 64 * 1024
    static let artPixels = 72
    static let photoPixels = 96
    static let imageBytes = 2 * 1024 * 1024
    static let imageSourcePixels = 40_000_000
    static let imageDownloads = 8
    static let directoryLookup = 4  // above this, page users.list first
    static let userLookups = 8
    static let transferSeconds: TimeInterval = 3_600
}

// MARK: - Output

struct FileInfo: Encodable, Sendable {
    var id: String
    var name: String
    var size: UInt
    var image: Bool?
    var width: UInt?  // pixels; only for images that `thumbnail` can show
    var height: UInt?
    var tiny: String?  // a very small PNG in base64, when Slack sent one with the message
}

struct Profile: Encodable, Sendable {
    var id: String
    var name: String
    var title: String
    var pronouns: String
    var status: String
    var emoji: String  // status emoji name, without colons
    var glyph: String  // the same as Unicode; empty for workspace images
    var presence: String  // "active", "away", or empty when unknown
    var photo: String  // path of a local PNG, or empty
}

struct Art: Encodable, Sendable {
    var key: String  // "emoji:NAME" or "user:USERID"
    var path: String  // a local square PNG; empty when there is no image to show
    var glyph: String?  // a workspace alias for a Unicode emoji
}

struct Presence: Encodable, Sendable {
    var id: String
    var state: String
}

// MARK: - Slack payloads

/// Decodes field by field, so one odd file cannot make a whole conversation unreadable.
struct SlackFile: Decodable, Sendable {
    var id: String?
    var name: String?
    var title: String?
    var size: Int?
    var mode: String?
    var filetype: String?
    var mimetype: String?
    var is_external: Bool?
    var url_private: String?
    var url_private_download: String?
    var images = SlackImages()

    private enum Key: CodingKey {
        case id, name, title, size, mode, filetype, mimetype, is_external, url_private, url_private_download
    }

    init(from decoder: any Decoder) throws {
        guard let values = try? decoder.container(keyedBy: Key.self) else { return }
        func text(_ key: Key) -> String? { try? values.decode(String.self, forKey: key) }
        id = text(.id)
        name = text(.name)
        title = text(.title)
        size = try? values.decode(Int.self, forKey: .size)
        mode = text(.mode)
        filetype = text(.filetype)
        mimetype = text(.mimetype)
        is_external = try? values.decode(Bool.self, forKey: .is_external)
        url_private = text(.url_private)
        url_private_download = text(.url_private_download)
        images = SlackImages(from: decoder)
    }

    /// Remote files live wherever another app says, so Slack credentials must never follow them.
    var isRemote: Bool { is_external == true || mode == "external" || filetype == "remote" }
    var isGone: Bool { mode == "tombstone" || mode == "hidden_by_limit" }
    var isDownloadable: Bool { id.map { isSlackID($0, kinds: "F") } == true && !isRemote && !isGone }
}

struct FileReply: Decodable { var file: SlackFile }

private struct UploadTicket: Decodable {
    var upload_url: String
    var file_id: String
}

struct SearchReply: Decodable {
    struct Channel: Decodable {
        var id: String?
        var name: String?
        var is_mpim: Bool?
    }
    struct Match: Decodable {
        var message: RawMessage
        var channel: Channel?
        var permalink: String?

        private enum Key: CodingKey { case channel, permalink }

        init(from decoder: any Decoder) throws {
            message = try RawMessage(from: decoder)
            let values = try decoder.container(keyedBy: Key.self)
            channel = try values.decodeIfPresent(Channel.self, forKey: .channel)
            permalink = try values.decodeIfPresent(String.self, forKey: .permalink)
        }
    }
    struct Matches: Decodable { var matches: [Match] }

    var messages: Matches
}

private struct ProfileReply: Decodable {
    struct Details: Decodable {
        var display_name: String?
        var real_name: String?
        var title: String?
        var pronouns: String?
        var status_text: String?
        var status_emoji: String?
        var status_expiration: Double?
        var image_192: String?
        var image_72: String?
    }
    var profile: Details
}

private struct PresenceReply: Decodable { var presence: String? }

// MARK: - Entry point

/// Runs a verb from this file. Returns nil for any other verb, so the caller can try its own.
func slackFeature(_ command: AccountCommand) async throws -> Output? {
    let arguments = command.arguments
    guard let verb = arguments.first else { return nil }
    switch (verb, arguments.count) {
    case ("search", 1):
        let query = try readQuery()
        let access = try await command.access()
        return try await search(query, client: Client(access), cache: access.cache)
    case ("upload", 2), ("upload", 3):
        guard isSlackID(arguments[1], kinds: "CDG") else {
            throw SlackError.usage("ROOM must be a conversation ID from `slack list`")
        }
        let thread = arguments.count == 3 ? arguments[2] : nil
        if let thread, !isTimestamp(thread) {
            throw SlackError.usage("THREAD must be a `thread` value from `slack history`")
        }
        return try await upload(room: arguments[1], thread: thread, command: command) { try await chooseUpload() }
    case ("share", _):
        guard let share = try ShareCommand(arguments) else { return nil }
        let room: String, thread: String?, mentions: [String]
        switch try Command(share.post) {
        case .send(let channel, let chosen): (room, thread, mentions) = (channel, nil, chosen)
        case .reply(let channel, let root, let chosen, false): (room, thread, mentions) = (channel, root, chosen)
        case .reply: throw SlackError.usage("Slack file replies can only be sent to the thread")
        default: return nil
        }
        let caption = try readMessage(mentions: mentions, optional: true)
        let shots = try Shots.current()
        return try await shareFiles(
            try share.files.map(shots.outgoing), room: room, thread: thread, caption: caption, command: command)
    case ("download", 2), ("preview", 2):
        guard isSlackID(arguments[1], kinds: "F") else {
            throw SlackError.usage("FILE_ID must be a file ID from `slack history`")
        }
        let access = try await command.access()
        if verb == "preview" { return try await previewFile(arguments[1], token: access.token) }
        return try await download(arguments[1], token: access.token, choose: chooseDestination)
    case ("thumbnail", 3):
        guard isSlackID(arguments[1], kinds: "F"), let size = ThumbnailSize(rawValue: arguments[2]) else {
            throw SlackError.usage("usage: slack thumbnail FILE_ID tiny|display")
        }
        return try await thumbnail(arguments[1], size, token: try await command.access().token)
    case ("art", 1):
        let request = try readArtRequest()
        let access = try await command.access()
        return await art(request, access: access)
    case ("presence", 2):
        let users = arguments[1].components(separatedBy: ",")
        guard users.count <= FeatureLimit.presenceUsers, users.allSatisfy({ isSlackID($0, kinds: "UW") }) else {
            throw SlackError.usage("presence takes up to \(FeatureLimit.presenceUsers) comma-separated user IDs")
        }
        return await availability(Set(users), client: Client(try await command.access()))
    case ("profile", 2),
         ("profile", 3) where arguments[2] == "--no-presence":
        guard isSlackID(arguments[1], kinds: "UW") else {
            throw SlackError.usage("USER_ID must be a user ID from `slack history`")
        }
        return try await profile(arguments[1], client: Client(try await command.access()), includePresence: arguments.count == 2)
    case ("search", _), ("upload", _), ("download", _), ("preview", _), ("thumbnail", _), ("art", _), ("profile", _), ("presence", _):
        throw SlackError.usage(
            "usage: slack search | upload ROOM [THREAD] | share ROOM [THREAD] --files=ID,ID [--mentions=ID,ID] | download FILE_ID | preview FILE_ID | thumbnail FILE_ID tiny|display | art | profile USER_ID [--no-presence] | presence USER_IDS")
    default:
        return nil
    }
}

// MARK: - Trust

/// Exact hosts only: a suffix or prefix match would let look-alike hosts through.
enum SlackHost {
    static let scheme = "https"
    static let files: Set<String> = ["files.slack.com"]
    static let photos: Set<String> = ["avatars.slack-edge.com", "a.slack-edge.com"]
    static let emoji: Set<String> = ["emoji.slack-edge.com", "a.slack-edge.com"]

    /// Some directory photos wrap a Slack default in Gravatar's `d` query
    /// parameter. Only the separately validated Slack URL may be requested.
    static func photo(_ link: String) -> URL? {
        if let url = trusted(link, in: photos) { return url }
        guard let wrapper = trusted(link, in: ["secure.gravatar.com"]),
              let query = URLComponents(url: wrapper, resolvingAgainstBaseURL: false)?.queryItems,
              let fallback = query.first(where: { $0.name == "d" })?.value else { return nil }
        return trusted(fallback, in: photos)
    }

    static func trusted(_ text: String?, in hosts: Set<String>) -> URL? {
        guard let text, let url = URL(string: text), url.scheme?.lowercased() == scheme,
              let host = url.host?.lowercased(), hosts.contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return nil }
        return url
    }
}

/// For file contents. Every request also refuses redirects, so nothing leaves the host we checked.
func transferConfiguration(
    idle: TimeInterval = 60, total: TimeInterval = FeatureLimit.transferSeconds
) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForRequest = idle
    configuration.timeoutIntervalForResource = total
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    #if SLACK_TESTS
    configuration.protocolClasses = TestHooks.protocols
    #endif
    return configuration
}

func transferSession(
    idle: TimeInterval = 60, total: TimeInterval = FeatureLimit.transferSeconds
) -> URLSession {
    URLSession(configuration: transferConfiguration(idle: idle, total: total))
}

/// The URL is a credential of its own for uploads, so errors never include it.
func transfer<Value>(
    _ method: String, _ request: () async throws -> (Value, URLResponse)
) async throws -> (Value, HTTPURLResponse) {
    let value: Value, response: URLResponse
    do {
        (value, response) = try await request()
    } catch {
        let timedOut = (error as? URLError)?.code == .timedOut
        throw SlackError.network(method: method, reason: timedOut ? "timed out" : "transfer failed")
    }
    guard let http = response as? HTTPURLResponse else { throw SlackError.badResponse(method: method) }
    guard http.statusCode == 200 else { throw SlackError.http(method: method, status: http.statusCode) }
    return (value, http)
}

/// One path component without control characters, hidden-file dots, or marks that disguise an extension.
func safeFileName(_ candidates: String?...) -> String {
    for case let candidate? in candidates {
        let visible = String(String.UnicodeScalarView(candidate.unicodeScalars.filter { scalar in
            !scalar.properties.isBidiControl && scalar != "\u{2028}" && scalar != "\u{2029}"
        }))
        let name = clean(visible, limit: Limit.textCharacters)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
            .drop { $0 == "." }
        guard !name.isEmpty else { continue }
        func fits(_ text: some StringProtocol) -> Bool {
            text.count <= FeatureLimit.fileNameCharacters && text.utf8.count <= FeatureLimit.fileNameBytes
        }
        if fits(name) { return String(name) }
        // Shorten the stem, so the extension still tells the truth.
        var suffix = (String(name) as NSString).pathExtension
        suffix = suffix.isEmpty || suffix.count > 16 ? "" : "." + suffix
        var stem = name.dropLast(suffix.count).prefix(FeatureLimit.fileNameCharacters - suffix.count)
        while stem.count > 1, !fits(stem + suffix) { stem.removeLast() }
        return stem + suffix
    }
    return "Untitled"
}

/// Files that `download` can fetch. Deleted and remote files are left out.
func slackFileInfo(_ files: [SlackFile]?) -> [FileInfo] {
    (files ?? []).compactMap { file in
        guard let id = file.id, file.isDownloadable else { return nil }
        let shape = file.previewShape
        return FileInfo(
            id: id, name: safeFileName(file.name, file.title), size: UInt(max(0, file.size ?? 0)),
            image: Shots.supportsPreview(file.mimetype) ? true : nil,
            width: shape.map { UInt($0.width) }, height: shape.map { UInt($0.height) },
            tiny: shape == nil ? nil : file.images.inlinePNG)
    }
}

// MARK: - Search

/// Search syntax such as from:<@U123> must reach Slack unescaped, unlike message text.
private func readQuery() throws -> String {
    let input = FileHandle.standardInput
    var data = Data()
    while data.count <= FeatureLimit.queryCharacters * 4, let chunk = try? input.read(upToCount: 65_536), !chunk.isEmpty {
        data.append(chunk)
    }
    guard let text = String(data: data, encoding: .utf8) else { throw SlackError.usage("search is not valid UTF-8") }
    let query = clean(text, limit: .max, keepLines: true)
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !query.isEmpty else { throw SlackError.usage("search is empty") }
    guard query.count <= FeatureLimit.queryCharacters else { throw SlackError.usage("search is too long") }
    return query
}

/// Newest first. `rooms` names the conversations found, which may include channels you have not joined.
private func search(_ query: String, client: Client, cache: Cache) async throws -> Output {
    async let identity = identify(client: client, cached: cache.people.identity)
    let reply: SearchReply
    do {
        reply = try await client.postForm("search.messages", [
            "query": query, "count": String(FeatureLimit.searchResults), "sort": "timestamp", "sort_dir": "desc",
        ])
    } catch {
        _ = await identity
        throw error
    }

    // Without a room and a timestamp, a result cannot be opened.
    var found: [(room: String, message: RawMessage)] = []
    var channels: [String: SearchReply.Channel] = [:]
    for match in reply.messages.matches {
        guard let channel = match.channel, let room = channel.id, isSlackID(room, kinds: "CDG"),
              let ts = match.message.ts, isTimestamp(ts) else { continue }
        channels[room] = channel
        var message = match.message
        if firstNonEmpty(message.user) == nil { message.user = nil } else { message.username = nil }
        message.thread_ts = message.thread_ts ?? threadInLink(match.permalink)
        found.append((room, message))
    }

    // Slack names a direct message by the other person's user ID.
    var cache = cache
    let people = Set(channels.filter { $0.key.hasPrefix("D") }.compactMap(\.value.name).filter { isSlackID($0, kinds: "UW") })
    let names = await resolveNames(people, client: client, cache: &cache, maxAge: 7 * Cache.day)
    let problem = names.problem

    var output = await present(
        found.map(\.message), error: problem?.text ?? "", code: problem?.code,
        identity: await identity, client: client, cache: cache)
    for (index, result) in found.enumerated() where output.messages.indices.contains(index) {
        output.messages[index].room = result.room
    }
    output.limits = client.limits
    output.rooms = channels.map { id, channel in
        let raw = firstNonEmpty(channel.name) ?? id
        let isDirect = id.hasPrefix("D")
        let name = isDirect ? names.byID[raw] ?? raw : groupName(raw)
        let isGroup = channel.is_mpim == true || raw.hasPrefix("mpdm-")
        return Room(
            id: id, name: clean(name, limit: Limit.nameCharacters), dm: isDirect || isGroup,
            group: isGroup, user: isDirect && isSlackID(raw, kinds: "UW") ? raw : "")
    }.sorted { $0.id < $1.id }
    return output
}

/// Search omits thread_ts, but links to replies carry it.
func threadInLink(_ link: String?) -> String? {
    guard let link, let items = URLComponents(string: link)?.queryItems,
          let thread = items.first(where: { $0.name == "thread_ts" })?.value, isTimestamp(thread) else { return nil }
    return thread
}

// MARK: - Files

/// The sign-in an upload began with. Choosing and sending a file can outlast a token, and someone may
/// sign in to another account meanwhile, so each step gets a current token for the same account.
private struct UploadAccount {
    private let command: AccountCommand  // names the account, except with SLACK_TOKEN from a terminal
    private let cacheKey: String

    init(_ command: AccountCommand) async throws {
        let access = try await command.access()
        cacheKey = access.cacheKey
        guard command.account == nil else {
            self.command = command
            return
        }
        // Without --account, the account signed in now is the one to keep.
        let account = access.needsAccount
            ? accountKey(try await confirmAccount(access, client: Client(token: access.token))) : access.account
        self.command = try account.map { try AccountCommand(["--account=" + $0] + command.arguments) } ?? command
    }

    func client() async throws -> Client {
        let access = try await currentAccess()
        // The key survives token refreshes and changes on every sign-in, so this one is already checked.
        if access.cacheKey == cacheKey { return Client(token: access.token) }
        guard command.account != nil else { throw AccountCommand.Changed() }
        return Client(token: try await command.access().token)
    }
}

/// `choose` stands in for the panel in tests. It is not called unless somebody is signed in.
func upload(
    room: String, thread: String?, command: AccountCommand, choose: () async throws -> URL
) async throws -> Output {
    let account = try await UploadAccount(command)
    let file = try await choose()
    let ticket = try await transferFile(file, name: file.lastPathComponent, account: account)
    return try await complete([ticket], room: room, thread: thread, caption: "", account: account)
}

/// Sends everything in the composer as one message, with its text as the caption. Slack shows nothing
/// until the last request, so a file that fails on the way leaves no trace in the conversation.
func shareFiles(
    _ files: [(file: URL, name: String)], room: String, thread: String?, caption: String, command: AccountCommand
) async throws -> Output {
    let account = try await UploadAccount(command)
    var tickets: [[String: String]] = []
    for item in files { tickets.append(try await transferFile(item.file, name: item.name, account: account)) }
    return try await complete(tickets, room: room, thread: thread, caption: caption, account: account)
}

/// Gives Slack one file. Nobody can see it yet.
private func transferFile(_ file: URL, name: String, account: UploadAccount) async throws -> [String: String] {
    let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values?.isRegularFile == true, let size = values?.fileSize else {
        throw SlackError.usage("only ordinary files can be uploaded, not folders or apps")
    }
    guard size > 0 else { throw SlackError.usage("Slack does not accept empty files") }

    let name = safeFileName(name.precomposedStringWithCanonicalMapping)
    let ticket: UploadTicket = try await account.client().postForm(
        "files.getUploadURLExternal", ["filename": name, "length": String(size)])
    guard isSlackID(ticket.file_id, kinds: "F"),
          let target = SlackHost.trusted(ticket.upload_url, in: SlackHost.files) else {
        throw SlackError.badResponse(method: "files.getUploadURLExternal")
    }

    // The upload URL is its own authorization, so the token is not sent.
    var request = URLRequest(url: target)
    request.httpMethod = "POST"
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    _ = try await transfer("file upload") {
        try await transferSession().upload(for: request, fromFile: file, delegate: NoRedirects())
    }

    return ["id": ticket.file_id, "title": name]
}

/// Nothing is shared until this call, so earlier failures are safe to retry.
private func complete(
    _ tickets: [[String: String]], room: String, thread: String?, caption: String, account: UploadAccount
) async throws -> Output {
    var form = ["files": String(decoding: try featureEncoder.encode(tickets), as: UTF8.self), "channel_id": room]
    if let thread { form["thread_ts"] = thread }
    // `caption` has passed outgoing(), so only the people chosen can be notified.
    if !caption.isEmpty { form["initial_comment"] = ChatFormatting.usesMarkdown(unescapeMarkup(caption)) ? ChatFormatting.chat(caption) : caption }
    let client = try await account.client()
    let request = form
    return await change("\(tickets.count == 1 ? "file" : "files") may have been shared") {
        let _: Ignored = try await client.postForm("files.completeUploadExternal", fields: request)
    }
}

func download(_ id: String, token: String, choose: (String) async throws -> URL) async throws -> Output {
    let reply: FileReply = try await Client(token: token).get("files.info", ["file": id])
    let file = reply.file
    guard file.id == id else { throw SlackError.badResponse(method: "files.info") }
    guard !file.isGone else { throw SlackError.usage("this file is no longer available in Slack") }
    guard !file.isRemote else { throw SlackError.usage("this file is stored outside Slack; open it in Slack instead") }
    guard let source = SlackHost.trusted(firstNonEmpty(file.url_private_download, file.url_private), in: SlackHost.files)
    else { throw SlackError.usage("Slack gave no trusted download address for this file") }

    let destination = try await choose(safeFileName(file.name, file.title))
    var request = URLRequest(url: source)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (temporary, response) = try await transfer("file download") {
        try await transferSession().download(for: request, delegate: NoRedirects())
    }
    defer { try? FileManager.default.removeItem(at: temporary) }
    // Without access, Slack can answer 200 with a sign-in page.
    if response.mimeType == "text/html", let type = file.mimetype, type != "text/html" {
        throw SlackError.usage("Slack sent a web page instead of the file; check that files:read is granted")
    }
    try place(temporary, at: destination)
    return Output()
}

/// Marks the file as downloaded, so Gatekeeper checks it, then swaps it in whole.
private func place(_ temporary: URL, at destination: URL) throws {
    let files = FileManager.default
    do {
        let staging = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: staging) }
        var staged = staging.appendingPathComponent("download")
        try files.moveItem(at: temporary, to: staged)
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Splack",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        try? staged.setResourceValues(values)  // some network volumes cannot store it
        guard rename(staged.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    } catch {
        throw SlackError.usage("cannot save the file there")
    }
}

// MARK: - Panels

@MainActor
private func activateForPanel() throws {
    guard CGSessionCopyCurrentDictionary() != nil else {
        throw SlackError.usage("choosing a file needs a desktop session")
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.mainMenu = editMenu()
    app.activate(ignoringOtherApps: true)
}

@MainActor
func chooseUpload() throws -> URL {
    try activateForPanel()
    let panel = NSOpenPanel()
    panel.message = "Choose a file to share in Slack"
    panel.prompt = "Upload"
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.level = .floating
    guard panel.runModal() == .OK, let url = panel.url else { throw SlackError.usage("upload cancelled") }
    panel.orderOut(nil)
    return url
}

/// The panel itself asks before replacing an existing file.
@MainActor
func chooseDestination(name: String) throws -> URL {
    try activateForPanel()
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    panel.level = .floating
    guard panel.runModal() == .OK, let url = panel.url else { throw SlackError.usage("download cancelled") }
    panel.orderOut(nil)
    return url
}

// MARK: - Profiles

private func profile(_ user: String, client: Client, includePresence: Bool) async throws -> Output {
    async let presence: Result<String, SlackError> = includePresence ? presence(of: user, client: client) : .success("")
    let details: ProfileReply.Details
    do {
        let reply: ProfileReply = try await client.get("users.profile.get", ["user": user])
        details = reply.profile
    } catch {
        _ = await presence
        throw error
    }

    func short(_ text: String?) -> String { clean(text ?? "", limit: Limit.nameCharacters) }
    var result = Profile(
        id: user, name: short(firstNonEmpty(details.display_name, details.real_name) ?? user),
        title: short(details.title), pronouns: short(details.pronouns),
        status: "", emoji: "", glyph: "", presence: "", photo: "")
    let expiry = details.status_expiration ?? 0
    if expiry <= 0 || Date(timeIntervalSince1970: expiry) > Date() {
        result.status = short(unescapeMarkup(details.status_text ?? ""))
        result.emoji = short(details.status_emoji).trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        result.glyph = StandardEmoji.glyph(result.emoji) ?? ""
    }
    let store = ArtStore()
    if case .found(let path) = await store.image(Picture(
        link: firstNonEmpty(details.image_192, details.image_72) ?? "", pixels: FeatureLimit.photoPixels, isPhoto: true)) {
        result.photo = path
        store.prune(keeping: [path])
    }

    var output = Output()
    switch await presence {
    case .success(let presence): result.presence = presence
    case .failure(let error): output.fail(error)
    }
    output.profile = result
    return output
}

private func presence(of user: String, client: Client) async -> Result<String, SlackError> {
    do {
        let reply: PresenceReply = try await client.get("users.getPresence", ["user": user])
        return .success(["active", "away"].contains(reply.presence) ? reply.presence ?? "" : "")
    } catch {
        return .failure(error as? SlackError ?? .badResponse(method: "users.getPresence"))
    }
}

/// Slack returns presence for one person per request. The app paces batches;
/// keep successful responses even if another person could not be looked up.
private func availability(_ users: Set<String>, client: Client) async -> Output {
    await withTaskGroup(of: (String, Result<String, SlackError>).self) { group in
        for user in users { group.addTask { (user, await presence(of: user, client: client)) } }
        var people: [Presence] = []
        var problem: String?
        for await (id, result) in group {
            switch result {
            case .success(let state):
                if !state.isEmpty { people.append(Presence(id: id, state: state)) }
            case .failure(let error):
                if case .rateLimited = error { problem = error.text }
                else if problem == nil { problem = error.text }
            }
        }
        return Output(error: problem ?? "", presence: people)
    }
}

// MARK: - Small images

struct Picture: Hashable, Sendable {
    var link: String
    var pixels: Int
    var isPhoto: Bool  // photos fill the square; emoji keep their shape on a transparent one

    init(link: String, pixels: Int, isPhoto: Bool) {
        self.link = isPhoto ? SlackHost.photo(link)?.absoluteString ?? "" : link
        self.pixels = pixels
        self.isPhoto = isPhoto
    }
}

enum PictureResult: Equatable, Sendable {
    case found(String)
    case missing  // there is no usable image
    case later  // unknown for now, so worth asking again
}

/// Square PNGs in the helper's private cache, so signing in or out removes them.
/// Slack changes a URL whenever its image changes, so a saved copy never goes stale.
struct ArtStore: Sendable {
    static let day: TimeInterval = 86_400
    static let pause: TimeInterval = 120

    var directory: URL
    private let loader: BoundedHTTP
    var maxFiles = 2_000
    var maxBytes = 24 * 1024 * 1024

    init(directory: URL? = nil, session: URLSession? = nil) {
        #if SLACK_TESTS
        self.directory = directory ?? TestHooks.folder.appendingPathComponent("art", isDirectory: true)
        #else
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directory = directory ?? caches.appendingPathComponent(AccountSlot.name("splack.slack-cli") + "/art", isDirectory: true)
        #endif
        let configuration = session?.configuration ?? transferConfiguration(idle: 10, total: 20)
        self.loader = BoundedHTTP(configuration: configuration)
    }

    // MARK: Files

    private func file(_ key: String, _ kind: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + "." + kind)
    }

    private func modified(_ file: URL) -> Date? {
        // Read the attributes afresh; URL resource values are cached.
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    private func write(_ data: Data, to file: URL) -> Bool {
        let files = FileManager.default
        for folder in [directory.deletingLastPathComponent(), directory] {
            try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard (try? data.write(to: file, options: .atomic)) != nil else { return false }
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return true
    }

    /// An empty file remembers a failure until its modification date.
    func block(_ key: String, for seconds: TimeInterval) {
        let marker = file(key, "wait")
        guard write(Data(), to: marker) else { return }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: seconds)], ofItemAtPath: marker.path)
    }

    /// The remaining wait, or nil. A date further ahead than we ever set means the clock moved.
    func wait(_ key: String) -> TimeInterval? {
        guard let left = modified(file(key, "wait"))?.timeIntervalSinceNow, left > 0, left <= Self.day else { return nil }
        return left
    }

    /// Removes expired markers, then the least recently used files once either limit is passed.
    func prune(keeping kept: Set<String> = []) {
        let files = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let found = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        let names = Set(kept.map { ($0 as NSString).lastPathComponent })
        var entries: [(url: URL, date: Date, size: Int)] = []
        for url in found {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let date = values?.contentModificationDate ?? .distantPast
            if url.pathExtension == "wait", date < Date() {
                try? files.removeItem(at: url)
            } else {
                entries.append((url, date, values?.fileSize ?? 0))
            }
        }
        var count = entries.count
        var bytes = entries.reduce(0) { $0 + $1.size }
        guard count > maxFiles || bytes > maxBytes else { return }
        // Go a little below the limits, so this does not run every time.
        for entry in entries.sorted(by: { $0.date < $1.date }) where !names.contains(entry.url.lastPathComponent) {
            guard count > maxFiles * 4 / 5 || bytes > maxBytes * 4 / 5 else { return }
            try? files.removeItem(at: entry.url)
            count -= 1
            bytes -= entry.size
        }
    }

    // MARK: Images

    private func cached(_ key: String) -> PictureResult? {
        let file = file(key, "png")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
           let date = attrs[.modificationDate] as? Date,
           attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? Int,
           (1...65_536).contains(size), let data = try? Data(contentsOf: file),
           let source = CGImageSourceCreateWithData(data as CFData, artSourceOptions),
           CGImageSourceGetType(source) as String? == UTType.png.identifier,
           CGImageSourceGetStatus(source) == .statusComplete {
            // Mark as recently used, at most daily.
            if abs(date.timeIntervalSinceNow) > Self.day {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            }
            return .found(file.path)
        }
        if let left = wait(key) { return left > Self.pause ? .missing : .later }
        return nil
    }

    /// No token is ever sent: these are public addresses on Slack's image servers.
    private func load(_ picture: Picture, url: URL, key: String) async -> PictureResult {
        switch await fetch(url) {
        case .success(let data):
            guard let png = squarePNG(data, picture) else { break }
            let file = file(key, "png")
            return write(png, to: file) ? .found(file.path) : .later
        case .failure(let problem) where problem == .temporary:
            block(key, for: Self.pause)
            return .later
        case .failure: break
        }
        block(key, for: Self.day)
        return .missing
    }

    private enum Problem: Error { case temporary, lasting }

    private func fetch(_ url: URL) async -> Result<Data, Problem> {
        do {
            let (data, response) = try await loader.data(for: URLRequest(url: url), limit: FeatureLimit.imageBytes)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                return .failure(status == 429 || status == 408 || status >= 500 ? .temporary : .lasting)
            }
            return .success(data)
        } catch BoundedHTTP.Failure.tooLarge {
            return .failure(.lasting)
        } catch {
            return .failure(.temporary)
        }
    }

    func image(_ picture: Picture) async -> PictureResult {
        await images([picture])[picture] ?? .later
    }

    /// Cached failures are not evidence of a new outage. Satisfy all cache
    /// hits before applying the error budget to the remaining network work.
    func images(_ pictures: Set<Picture>) async -> [Picture: PictureResult] {
        var results: [Picture: PictureResult] = [:]
        var queue: [(Picture, URL, String)] = []
        for picture in pictures {
            guard let url = SlackHost.trusted(picture.link, in: picture.isPhoto ? SlackHost.photos : SlackHost.emoji) else {
                results[picture] = .missing
                continue
            }
            let key = "\(picture.pixels) \(picture.isPhoto) \(url.absoluteString)"
            if let result = cached(key) { results[picture] = result }
            else { queue.append((picture, url, key)) }
        }
        var failures = 0
        await withTaskGroup(of: (Picture, PictureResult).self) { group in
            func startNext() {
                guard failures < 3, let (picture, url, key) = queue.popLast() else { return }
                group.addTask { (picture, await load(picture, url: url, key: key)) }
            }
            for _ in 0..<FeatureLimit.imageDownloads { startNext() }
            while let (picture, result) = await group.next() {
                results[picture] = result
                if result == .later { failures += 1 }
                startNext()
            }
        }
        return results
    }
}

/// Decodes the first frame and draws it again, so the app only ever opens a plain, small, square PNG.
func squarePNG(_ data: Data, _ picture: Picture) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, artSourceOptions),
          let type = CGImageSourceGetType(source) as String?, artImageTypes.contains(type),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let sourceWidth = properties[kCGImagePropertyPixelWidth] as? Int,
          let sourceHeight = properties[kCGImagePropertyPixelHeight] as? Int,
          (1...20_000).contains(sourceWidth), (1...20_000).contains(sourceHeight),
          sourceWidth * sourceHeight <= FeatureLimit.imageSourcePixels else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCache: false,
        kCGImageSourceShouldCacheImmediately: false,
        kCGImageSourceThumbnailMaxPixelSize: picture.pixels * 4,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

    let width = CGFloat(image.width), height = CGFloat(image.height)
    // Small images stay small rather than blurry.
    let side = min(picture.pixels, max(image.width, image.height))
    let scale = CGFloat(side) / (picture.isPhoto ? min(width, height) : max(width, height))
    let size = CGSize(width: width * scale, height: height * scale)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(
        x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2, width: size.width, height: size.height))

    let png = NSMutableData()
    guard let square = context.makeImage(),
          let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(output, square, nil)
    return CGImageDestinationFinalize(output) ? png as Data : nil
}

// MARK: - Art

struct ArtRequest: Decodable {
    var emoji: [String]?
    var users: [String]?
}

private func readArtRequest() throws -> ArtRequest {
    var data = Data()
    while data.count <= FeatureLimit.artRequestBytes,
          let chunk = try? FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
        data.append(chunk)
    }
    guard data.count <= FeatureLimit.artRequestBytes, let request = try? artDecoder.decode(ArtRequest.self, from: data)
    else { throw SlackError.usage(#"art needs JSON such as {"emoji":["name"],"users":["U123"]}"#) }
    guard Set(request.emoji ?? []).count + Set(request.users ?? []).count <= FeatureLimit.artKeys else {
        throw SlackError.usage("art takes at most \(FeatureLimit.artKeys) images at a time")
    }
    return request
}

/// A link that is empty means there is no image. A name without a link is not known yet.
private struct Links {
    var byName: [String: String] = [:]
    var glyphs: [String: String] = [:]
    var message: String?
}

/// Answers in the order asked, without repeats. Keys that could not be settled now are left out.
private func art(_ request: ArtRequest, access: Access) async -> Output {
    var seen = Set<String>()
    let emoji = (request.emoji ?? []).filter { seen.insert($0).inserted }
    seen = []
    let users = (request.users ?? []).filter { seen.insert($0).inserted }
    let client = Client(access)
    let cache = access.cache
    let store = ArtStore()

    async let emojiLinks = links(emoji: emoji, client: client, cache: cache, store: store, key: access.cacheKey)
    async let userLinks = links(users: users, client: client, cache: cache, store: store, key: access.cacheKey)
    let (byEmoji, byUser) = await (emojiLinks, userLinks)

    let wanted = [("emoji:", emoji, byEmoji, false), ("user:", users, byUser, true)].flatMap { prefix, names, links, isPhoto in
        names.compactMap { name in
            links.byName[name].map {
                (key: prefix + name, picture: Picture(link: $0, pixels: FeatureLimit.artPixels, isPhoto: isPhoto))
            }
        }
    }
    let results = await store.images(Set(wanted.map(\.picture)))
    var output = Output()
    output.error = byEmoji.message ?? byUser.message ?? ""
    output.art = wanted.compactMap { key, picture in
        switch results[picture] {
        case .found(let path): return Art(key: key, path: path)
        case .missing: return Art(key: key, path: "", glyph: byEmoji.glyphs[key])
        case .later, nil: return nil
        }
    }
    store.prune(keeping: Set(output.art?.map(\.path) ?? []))
    return output
}

private func links(emoji names: [String], client: Client, cache: Cache, store: ArtStore, key: String) async -> Links {
    var links = Links()
    guard !names.isEmpty else { return links }
    let saved = cache.emoji()?.emoji
    var known = Dictionary((saved ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

    // Standard emoji have no image, and an unknown name is only worth a request if the list may be old.
    let pause = "emoji.list " + key
    var complete = true
    if names.contains(where: { known[$0] == nil && StandardEmoji.glyph($0) == nil }) {
        complete = false
        if store.wait(pause) == nil {
            let output = await listEmoji(client: client, cache: cache)  // reuses a list from the last hour
            if output.error.isEmpty {
                complete = true
                known = Dictionary((output.emoji ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            } else {
                links.message = output.error
                store.block(pause, for: ArtStore.pause)
            }
        }
    }
    for name in names {
        if let item = known[name] {
            links.byName[name] = item.url
            if !item.glyph.isEmpty { links.glyphs["emoji:" + name] = item.glyph }
        } else if complete || StandardEmoji.glyph(name) != nil { links.byName[name] = "" }
    }
    return links
}

/// Uses addresses saved with people's names. Only people never seen before need a request.
private func links(users ids: [String], client: Client, cache: Cache, store: ArtStore, key: String) async -> Links {
    var links = Links()
    var cache = cache
    var missing = Set<String>()
    for id in ids {
        if !isSlackID(id, kinds: "UW") { links.byName[id] = "" }
        else if cache.people.names[id]?.photo == nil { missing.insert(id) }
    }

    let pause = "users " + key
    if !missing.isEmpty, store.wait(pause) == nil {
        do {
            try await learn(&missing, client: client, cache: &cache, store: store, key: key)
        } catch {
            links.message = describe(error)
            store.block(pause, for: ArtStore.pause)
        }
        cache.save()
    }
    for id in ids where links.byName[id] == nil {
        if let link = cache.people.names[id]?.photo { links.byName[id] = link }
    }
    return links
}

/// One directory page covers 200 people, so page first and look up only a few stragglers one by one.
private func learn(
    _ missing: inout Set<String>, client: Client, cache: inout Cache, store: ArtStore, key: String
) async throws {
    let directory = "users.list " + key
    if missing.count > FeatureLimit.directoryLookup, store.wait(directory) == nil {
        var cursor = ""
        for _ in 0..<Limit.directoryPages where !missing.isEmpty {
            let page: UserPage = try await client.get("users.list", ["limit": "200", "cursor": cursor])
            for user in page.members {
                missing.remove(user.id)
                remember(user, in: &cache)
            }
            cursor = page.response_metadata?.next_cursor ?? ""
            if cursor.isEmpty { break }
        }
        // Whoever is still missing is beyond these pages; reading them again today would not help.
        store.block(directory, for: ArtStore.day)
    }

    let batch = missing.sorted().prefix(FeatureLimit.userLookups)
    let found = await withTaskGroup(of: (String, Result<User?, SlackError>).self) { group in
        for id in batch { group.addTask { (id, await lookUp(id, client: client)) } }
        return await group.reduce(into: [(String, Result<User?, SlackError>)]()) { $0.append($1) }
    }
    var failure: SlackError?
    for (id, result) in found {
        switch result {
        case .success(let user?): remember(user, in: &cache)
        case .success(nil): cache.remember(id, "", photo: "")
        case .failure(let error): failure = error
        }
    }
    if let failure { throw failure }
}

private func remember(_ user: User, in cache: inout Cache) {
    cache.remember(user.id, clean(user.label, limit: Limit.nameCharacters), photo: user.profile?.image_72 ?? "")
}
