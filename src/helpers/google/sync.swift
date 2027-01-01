import Foundation

enum SyncLimit {
    static let newRooms = 10
    static let tiePages = 4  // read at once after an empty page, or one that a single time fills
    static let spaces = 2  // read at a time
    static let messageReads = 8  // messages.list requests in an ordinary pass, repeated ones and later pages included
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

/// No request is left for this read, or the pass has stopped. What it was for waits for the next pass.
struct ReadsSpent: Error {}

/// The requests that all conversations of one pass share.
actor ReadBudget {
    private var left: Int
    private(set) var stopped = false

    init(_ count: Int) { left = count }

    /// All of them or none.
    func take(_ count: Int) -> Bool {
        guard !stopped, left >= count else { return false }
        left -= count
        return true
    }
    func give(_ count: Int) { left += count }
    /// After a failure that concerns them all, not even a conversation that is being read gets another request.
    func stop() { stopped = true }
}

/// One conversation's part of the budget. Its requests follow one another, so nothing else changes `held` meanwhile.
actor ReadAllowance {
    private let budget: ReadBudget
    private var held = 0

    init(_ budget: ReadBudget) { self.budget = budget }

    /// Sets requests aside, so that what needs several of them is never left half read for want of one.
    func reserve(_ count: Int) async throws {
        guard await budget.take(count) else { throw ReadsSpent() }
        held += count
    }
    func spend() async throws {
        if held == 0 { try await reserve(1) }
        else if await budget.stopped { throw ReadsSpent() }
        held -= 1
    }
    func finish() async {
        let unused = held
        held = 0
        await budget.give(unused)
    }
}

/// The one conversation or thread of a fast read.
private struct FastTarget {
    let room: String
    let thread: String?
    let after: String

    init?(_ plan: SyncRequest) {
        guard plan.rooms.count == plan.take, plan.threads.count == plan.takeThreads,
              plan.take + plan.takeThreads == 1 else { return nil }
        if let item = plan.rooms.first {
            room = item.id
            thread = nil
            after = item.after
        } else if let item = plan.threads.first {
            room = item.room
            thread = item.id
            after = item.after
        } else {
            return nil
        }
    }
}

/// Exactly one request for what followed a confirmed time, and nothing else: no list, names, reactions or search.
/// It never repeats the request or reads on. Whatever it cannot finish is left to ordinary passes, with no page
/// after a failure, so that no cursor moves.
private func fastSync(_ plan: SyncRequest, me: String, client: Client, cache: inout Cache) async -> Output {
    var output = Output(account: accountKey(me))
    guard let target = FastTarget(plan) else {
        output.fail(GoogleError.usage("a fast sync takes exactly one conversation or thread"))
        return output
    }
    do {
        let size = Limit.messagePageSize
        let found = try await conversationPage(
            target.room, thread: target.thread, after: target.after, token: "", size: size, client: client)
        let more = firstNonEmpty(found.nextPageToken) != nil || found.messages.count > size
        // Messages of the last time can continue on the next page, which is not read here.
        let whole = more ? beforeTie(found.messages.prefix(size)) : found.messages[...]
        var page = SyncPage(room: target.room, thread: target.thread ?? "")
        page.messages = render(whole, threads: [:], me: me, cache: &cache)
        page.more = more
        output.pages = [page]
    } catch let error as GoogleError where error.isSignedOut {
        // An ordinary pass can renew the token, so this alone must not end the sign-in.
        output.fail(GoogleError.usage("Google refused a fast read; the next ordinary sync checks the sign-in"))
    } catch {
        output.fail(error)
    }
    return output
}

/// One request says when each conversation was last active, thread replies included. Only those that
/// changed since the app last read them cost more, two conversations at a time and `SyncLimit.messageReads` in all.
/// `hints` adds a separate unread search.
func sync(_ plan: SyncRequest, me: String, readState: Bool, client: Client, cache: inout Cache) async -> Output {
    if plan.fast { return await fastSync(plan, me: me, client: client, cache: &cache) }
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
    // The latest first, so that one that cannot be read does not stay ahead of those that come after it.
    let strangers = Array(spaces.compactMap { space -> (space: Space, time: String)? in
        guard !known.contains(space.name), let time = active[space.name].map(precise), time > epoch else { return nil }
        return (space, time)
    }.sorted { $0.time > $1.time }.prefix(SyncLimit.newRooms).map(\.space))
    let familiar = plan.rooms.filter { room in
        guard let time = active[room.id] else { return false }
        return time != room.active && precise(time) > precise(room.after)
    }
    // In turn, beginning with a known one. A new one that fails is new again in every pass, and must not take
    // the place of the others each time.
    var changed: [SyncRequest.Room] = []
    for index in 0..<max(familiar.count, strangers.count) {
        if index < familiar.count { changed.append(familiar[index]) }
        if index < strangers.count { changed.append(SyncRequest.Room(id: strangers[index].name, after: plan.epoch, active: "")) }
    }
    if changed.count > plan.take { output.hasMore = true }

    let planned = Array(changed.prefix(plan.take))
    let budget = ReadBudget(SyncLimit.messageReads)
    let (reads, _) = await fanOut(Array(planned.indices), atMost: SyncLimit.spaces) { index in
        await readSpace(planned[index], budget: budget, client: client)
    }
    let results = Dictionary(uniqueKeysWithValues: reads)
    var pages: [SyncPage] = []
    var stopped: GoogleError?
    var local: GoogleError?
    var progress = false
    // In the order of the plan, whichever answer came first.
    for (index, room) in planned.enumerated() {
        var page = SyncPage(room: room.id, active: active[room.id])
        switch results[index] {
        case .read(let found, let more):
            progress = true
            let messages = render(found, threads: [:], me: me, cache: &cache)
            // Nearly always one page. The app takes no longer ones.
            for start in stride(from: 0, to: max(messages.count, 1), by: Limit.syncPageSize) {
                let end = min(start + Limit.syncPageSize, messages.count)
                var part = page
                part.messages = Array(messages[start..<end])
                part.more = more || end < messages.count
                if start > 0 { part.tied = true }
                pages.append(part)
            }
        case .gone:
            progress = true
            page.gone = true
            pages.append(page)
        case .failed(let error):
            if error.stopsReads { stopped = GoogleError.combining(stopped, error) } else { local = local ?? error }
            switch error {
            case .rateLimited, .network: break
            default:
                // Possibly just this conversation. An empty page gives the others a turn before it is tried again.
                // A new one is not introduced without its messages. Only the error tells of it.
                if known.contains(room.id) { pages.append(SyncPage(room: room.id, more: true)) }
            }
        case .deferred, nil:
            // Without a page its cursor and its turn stay, so it is among the first in the next pass.
            output.hasMore = true
        }
    }
    if let error = stopped ?? local { output.fail(error) }
    var blocked = stopped != nil
    // `hasMore` brings the next pass forward. After nothing but failures of single conversations it would only
    // meet the same ones again, so that one comes at its usual time.
    if local != nil && !blocked && !progress { output.hasMore = nil }

    // A conversation is only introduced together with its messages. The others wait for the next pass.
    let read = Set(pages.map(\.room))
    let arrived = strangers.filter { read.contains($0.name) }
    let nameless = !blocked ? roomsToName(arrived, cache: cache, limit: SyncLimit.newRooms, stale: 0) : []
    for id in nameless {
        let users: [User]
        do { users = try await members(of: id, pages: 1, client: client) }
        catch {
            // Keep the messages and use IDs for missing names. Honor a wait before doing more work.
            if let error = error as? GoogleError, error.delay != nil || error.isSignedOut {
                output.fail(error)
                blocked = true
            }
            break
        }
        users.forEach { cache.learn($0) }
        if let name = roomName(users, me: me, cache: cache) {
            cache.rooms[id] = Cache.Entry(name: name, user: otherPerson(users, me: me), at: Date())
        }
    }
    output.rooms = arrived.map { room($0, unread: false, cache: cache) }
    output.pages = pages
    if local != nil && !blocked { output.partial = true }
    // Last, so that messages have the first claim on the quota, and not at all once Google has to be left alone.
    if plan.hints && !blocked {
        await findUnread(in: spaces, all: !truncated, me: me, readState: readState, client: client, cache: cache, output: &output)
    }
    return output
}

private enum SpaceRead: Sendable {
    case read([RawMessage], more: Bool)
    case gone
    case failed(GoogleError)
    case deferred
}

/// The pages of one conversation follow one another. Only a failure that others would meet too stops the pass.
private func readSpace(_ room: SyncRequest.Room, budget: ReadBudget, client: Client) async -> SpaceRead {
    let allowance = ReadAllowance(budget)
    let result: SpaceRead
    do {
        let found = try await oldestMessages(
            in: room.id, after: room.after, allowance: allowance, client: client.limited(to: allowance))
        result = .read(found.messages, more: found.more)
    } catch is ReadsSpent {
        result = .deferred
    } catch GoogleError.api(_, let code, let reason) where reason == nil && isUnavailable(code) {
        result = .gone
    } catch {
        let error = error as? GoogleError ?? .badResponse(method: "messages.list")
        if error.stopsReads { await budget.stop() }
        result = .failed(error)
    }
    await allowance.finish()
    return result
}

/// The first messages after a time, oldest first. The next pass goes on after the last of them.
/// It cannot go on from an empty page, and after a page filled by one single time it would skip the rest of
/// that time. So the following pages are then read at once, up to `SyncLimit.tiePages`, all of them set aside
/// before the first. If they are not available, not enough, or one fails, nothing is returned, and a later pass
/// starts over from the same place. However much Google sends, this returns at most as many messages as those
/// pages should have.
private func oldestMessages(
    in room: String, after: String, allowance: ReadAllowance, client: Client
) async throws -> (messages: [RawMessage], more: Bool) {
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
    while let next = token, followed.count < SyncLimit.tiePages, all.count <= most, beforeTie(all[...]).isEmpty {
        if followed.isEmpty { try await allowance.reserve(SyncLimit.tiePages) }
        // The same token again would only bring the same page.
        guard followed.insert(next).inserted else { break }
        // Google wants every page to have the same size.
        let page = try await conversationPage(room, after: after, token: next, size: used, client: client)
        all = Array((all + page.messages).prefix(most + 1))
        token = firstNonEmpty(page.nextPageToken)
    }

    if token == nil && all.count <= Limit.syncPageSize { return (all, false) }
    // One page is enough, unless a single time fills it.
    let page = beforeTie(all.prefix(Limit.syncPageSize))
    if !page.isEmpty { return (Array(page), true) }
    if token == nil && all.count <= most { return (all, false) }
    let kept = beforeTie(all.prefix(most))
    guard !kept.isEmpty else { throw GoogleError.badResponse(method: "messages.list") }
    return (Array(kept), true)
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
