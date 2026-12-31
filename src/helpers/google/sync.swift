import Foundation

enum SyncLimit {
    static let newRooms = 10
    static let tiePages = 4  // read at once after an empty page, or one that a single time fills
    static let unreadPages = 2
    static let unreadPageSize = 100  // Google's maximum
    static let snippetCharacters = 500
}

/// A message by someone else that Google lists as unread. Its text is only a snippet, and its reactions,
/// files, reply count and participation are not looked up, so it must never replace a message in a history.
struct GoogleUnread: Encodable, Sendable {
    let room: String
    let post: Message
}

struct UnreadSearch: Encodable {
    // Search already defaults to newest first.
    let filter = "is_unread()"
    let pageSize = SyncLimit.unreadPageSize
    var pageToken: String?
}

struct UnreadPage: Decodable {
    struct Result: Decodable { var message: RawMessage? }
    // Without attachment names, a file is only mentioned in the text and cannot be downloaded from here.
    static let fields = "nextPageToken,results/message(name,sender(name,displayName,type),createTime,lastUpdateTime,text,"
        + "fallbackText,thread/name,threadReply,annotations/userMention/user/name,attachment/contentName,"
        + "attachedGifs/uri,quotedMessageMetadata/quotedMessageSnapshot/text)"
    var results: [Result]
    var nextPageToken: String?

    init(from decoder: any Decoder) throws {
        (results, nextPageToken) = try readPage(Result.self, named: "results", from: decoder)
    }
}

private let googleTimePattern = #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z/#

func isGoogleTime(_ text: String) -> Bool {
    text.wholeMatch(of: googleTimePattern) != nil
}

/// All nine fractional digits, so that times of any precision compare as text.
func precise(_ time: String) -> String {
    let trimmed = time.dropLast()
    guard let dot = trimmed.firstIndex(of: ".") else { return trimmed + ".000000000" }
    let fraction = trimmed[trimmed.index(after: dot)...]
    if fraction.count >= 9 { return trimmed[..<dot] + "." + fraction.prefix(9) }
    return trimmed[..<dot] + "." + fraction + String(repeating: "0", count: 9 - fraction.count)
}

/// One request says when each conversation was last active, thread replies included. Only those that
/// changed since the app last read them cost another one. `hints` adds a separate unread search.
func sync(_ plan: SyncRequest, me: String, readState: Bool, client: Client, cache: inout Cache) async -> Output {
    var output = Output(account: accountKey(me))
    let (spaces, truncated, failure) = await allSpaces(client: client)
    // A list that was cut short still says what it says about the spaces in it.
    if let failure { output.fail(failure); return output }
    let latest = spaces.compactMap { space in space.lastActiveTime.flatMap { isGoogleTime($0) ? $0 : nil } }
        .max { precise($0) < precise($1) }
    guard !plan.epoch.isEmpty else {
        // Google's own time of the newest message. The local clock can be wrong.
        output.clock = latest ?? Date().formatted(.iso8601)
        if plan.hints {
            await findUnread(in: spaces, all: !truncated, me: me, readState: readState, client: client, cache: cache, output: &output)
        }
        return output
    }

    var active: [String: String] = [:]
    for space in spaces { if let time = space.lastActiveTime, isGoogleTime(time) { active[space.name] = time } }
    let known = Set(plan.rooms.map(\.id))
    let epoch = precise(plan.epoch)
    let strangers = Array(spaces.filter { space in
        !known.contains(space.name) && active[space.name].map { precise($0) > epoch } == true
    }.prefix(SyncLimit.newRooms))
    let changed = strangers.map { SyncRequest.Room(id: $0.name, after: plan.epoch, active: "") } + plan.rooms.filter { room in
        guard let time = active[room.id] else { return false }
        return time != room.active && precise(time) > precise(room.after)
    }
    if changed.count > plan.take { output.hasMore = true }

    var pages: [SyncPage] = []
    for room in changed.prefix(plan.take) {
        var page = SyncPage(room: room.id, active: active[room.id])
        do {
            let found = try await oldestMessages(in: room.id, after: room.after, client: client)
            let messages = render(found.messages, threads: [:], me: me, cache: &cache)
            // Nearly always one page. The app takes no longer ones.
            for start in stride(from: 0, to: max(messages.count, 1), by: Limit.syncPageSize) {
                let end = min(start + Limit.syncPageSize, messages.count)
                var part = page
                part.messages = Array(messages[start..<end])
                part.more = found.more || end < messages.count
                if start > 0 { part.tied = true }
                pages.append(part)
            }
            if found.cut {
                // The cursor moves past what did arrive, but the pass must not look like it read everything.
                // With nothing at all it stays, and the empty page gives the others a turn first.
                output.fail(GoogleError.badResponse(method: "messages.list"))
                break
            }
            guard found.reads > 1 || messages.count > Limit.syncPageSize else { continue }
            // That took several requests or pages. The other conversations wait for the next pass, which comes soon.
            if changed.count > 1 { output.hasMore = true }
            break
        } catch GoogleError.api(_, let code, let reason) where reason == nil && isUnavailable(code) {
            page.gone = true
        } catch {
            output.fail(error)
            switch error as? GoogleError {
            case .rateLimited, .network: break
            default:
                // Possibly just this conversation. An empty page gives the others a turn before it is tried again.
                if known.contains(room.id) { pages.append(SyncPage(room: room.id, more: true)) }
            }
            break
        }
        pages.append(page)
    }

    // A conversation is only introduced together with its messages. The others wait for the next pass.
    let read = Set(pages.map(\.room))
    let arrived = strangers.filter { read.contains($0.name) }
    let nameless = output.error.isEmpty ? roomsToName(arrived, cache: cache, limit: SyncLimit.newRooms, stale: 0) : []
    for id in nameless {
        let users: [User]
        do { users = try await members(of: id, pages: 1, client: client) }
        catch {
            // Keep the messages and use IDs for missing names. Honor a wait before doing more work.
            if let error = error as? GoogleError, error.delay != nil || error.isSignedOut { output.fail(error) }
            break
        }
        users.forEach { cache.learn($0) }
        if let name = roomName(users, me: me, cache: cache) {
            cache.rooms[id] = Cache.Entry(name: name, user: otherPerson(users, me: me), at: Date())
        }
    }
    output.rooms = arrived.map { room($0, unread: false, cache: cache) }
    output.pages = pages
    // Last, so that messages have the first claim on the quota, and not at all once a request has failed.
    if plan.hints && output.error.isEmpty {
        await findUnread(in: spaces, all: !truncated, me: me, readState: readState, client: client, cache: cache, output: &output)
    }
    return output
}

/// The first messages after a time, oldest first. The next pass goes on after the last of them.
/// It cannot go on from an empty page, and after a page filled by one single time it would skip the rest of
/// that time. So the following pages are then read at once, up to `SyncLimit.tiePages`. `cut` means that even
/// those were not enough. If one of them fails, nothing is returned, and the next pass starts over from the
/// same place. However much Google sends, this returns at most as many messages as those pages should have.
private func oldestMessages(
    in room: String, after: String, client: Client
) async throws -> (messages: [RawMessage], more: Bool, cut: Bool, reads: Int) {
    let most = Limit.syncPageSize * (1 + SyncLimit.tiePages)
    var used = Limit.syncPageSize
    let first = try await shrinking(from: Limit.syncPageSize) { size in
        used = size
        return try await conversationPage(room, after: after, token: "", size: size, client: client)
    }
    // One message above the limit is enough to know that there are more.
    var all = Array(first.messages.prefix(most + 1))
    var token = firstNonEmpty(first.nextPageToken)
    var followed = Set<String>()
    var reads = 1
    while let next = token, reads <= SyncLimit.tiePages, all.count <= most, beforeTie(all[...]).isEmpty {
        // The same token again would only bring the same page.
        guard followed.insert(next).inserted else { break }
        // Google wants every page to have the same size.
        let page = try await conversationPage(room, after: after, token: next, size: used, client: client)
        reads += 1
        all = Array((all + page.messages).prefix(most + 1))
        token = firstNonEmpty(page.nextPageToken)
    }

    if token == nil && all.count <= Limit.syncPageSize { return (all, false, false, reads) }
    // One page is enough, unless a single time fills it.
    let page = beforeTie(all.prefix(Limit.syncPageSize))
    if !page.isEmpty { return (Array(page), true, false, reads) }
    if token == nil && all.count <= most { return (all, false, false, reads) }
    let kept = beforeTie(all.prefix(most))
    return kept.isEmpty ? (Array(all.prefix(most)), true, true, reads) : (Array(kept), true, false, reads)
}

/// The next pass starts after a time, so messages of the very same time must not be split between two.
/// Leaves out the last ones, which is everything when they all have that time.
private func beforeTie(_ messages: ArraySlice<RawMessage>) -> ArraySlice<RawMessage> {
    guard let last = messages.last?.createTime, isGoogleTime(last) else { return messages }
    let end = precise(last)
    return messages.prefix { message in
        guard let time = message.createTime, isGoogleTime(time) else { return true }
        return precise(time) != end
    }
}

/// Asks Google which messages are unread. The read position of a conversation cannot say so for replies:
/// a thread can stay unread after the conversation around it was read.
/// `cache` is a copy: names help to label the results, but nothing from a search is remembered.
/// A failure delays only the next search, because everything else in the pass is still good.
func findUnread(
    in spaces: [Space], all: Bool, me: String, readState: Bool, client: Client, cache: Cache, output: inout Output
) async {
    guard readState else {
        output.hintsFailed = true
        return
    }
    let rooms = Set(spaces.map(\.name))
    var complete = all
    var seen = Set<String>()
    var found: [(room: String, message: RawMessage)] = []
    var search = UnreadSearch()
    let clock = Clock()
    do {
        for _ in 0..<SyncLimit.unreadPages {
            let page: UnreadPage = try await client.write(
                "messages.search", "POST", "spaces/-/messages:search", [("fields", UnreadPage.fields)], search)
            if output.googleUnread == nil { output.googleUnread = [] }
            let results = page.results
            if results.count > SyncLimit.unreadPageSize { complete = false }
            for result in results.prefix(SyncLimit.unreadPageSize) {
                guard let message = result.message, let id = message.name, let room = messageRoom(id),
                      let root = message.thread?.name, isChild(root, "threads", of: room),
                      let sender = message.sender?.name, isUser(sender),
                      let time = message.createTime, isGoogleTime(time), !clock.read(time).date.isEmpty else {
                    complete = false  // something is unread, but not known to be where
                    continue
                }
                guard sender != me, rooms.contains(room), seen.insert(id).inserted else { continue }
                found.append((room, message))
            }
            search.pageToken = firstNonEmpty(page.nextPageToken)
            if search.pageToken == nil { break }
        }
        if search.pageToken != nil { complete = false }
    } catch {
        output.hintsFailed = true
        output.hintsRetryAfter = (error as? GoogleError)?.delay
        complete = false
    }
    guard output.googleUnread != nil else { return }

    var scratch = cache
    let posts = render(found.map(\.message), threads: [:], me: me, cache: &scratch)
    output.googleUnread = zip(found, posts).map { item, post in
        var post = post
        post.text = clean(post.text, limit: SyncLimit.snippetCharacters, keepLines: true)
        return GoogleUnread(room: item.room, post: post)
    }
    output.googleUnreadComplete = complete
}

/// The conversation of a message such as spaces/A/messages/T.M, or nil if it is not one.
private func messageRoom(_ id: String) -> String? {
    let room = id.split(separator: "/", omittingEmptySubsequences: false).prefix(2).joined(separator: "/")
    return isSpace(room) && isChild(id, "messages", of: room) ? room : nil
}
