import Foundation

enum SyncLimit {
    static let messages = 100  // Slack returns at most 15 to unlisted distributed apps
    static let roomPages = 5
    static let newRooms = 10
    static let hints = 20  // search results looked at
    static let hintReads = 4  // conversations read because of them
}

/// The conversations one pass reads. New ones and those that search points at take places from the ones
/// whose turn it is, but never more than half, so neither can crowd out the other.
private struct Reads {
    private(set) var rooms: [SyncRequest.Room]
    private let most: Int
    private var extras: Int
    private var kept = Set<String>()

    init(_ plan: SyncRequest) {
        most = plan.historyReads > 0 ? plan.historyReads : .max
        extras = max(1, most / 2)
        rooms = Array(plan.rooms.prefix(min(plan.take, most)))
    }

    /// Whether it will be read now. Otherwise its own turn comes.
    mutating func add(_ room: SyncRequest.Room, first: Bool = false) -> Bool {
        guard extras > 0 else { return false }
        if rooms.count >= most {
            guard let last = rooms.lastIndex(where: { !kept.contains($0.id) }) else { return false }
            rooms.remove(at: last)
        }
        extras -= 1
        kept.insert(room.id)
        if first { rooms.insert(room, at: 0) } else { rooms.append(room) }
        return true
    }

    /// Whether its turn was coming anyway. Then it keeps its place. A gap does not reach the newest messages.
    mutating func keep(_ id: String) -> Bool {
        guard rooms.contains(where: { $0.id == id && $0.gapEnd == nil }) else { return false }
        kept.insert(id)
        return true
    }
}

/// Slack has no single request for what changed, so this reads a few conversations and threads, each
/// from its own cursor. One request at a time: a quota stops the rest of that kind at once.
func sync(_ plan: SyncRequest, client: Client, cache: Cache) async -> Output {
    var output = Output()
    guard !plan.epoch.isEmpty else {
        do { output.clock = try await client.serverTime() } catch { output.fail(error) }
        return output
    }
    let identity = await identify(client: client, cached: cache.people.identity)
    guard case .success(let me) = identity, let user = me.user_id else {
        if case .failure(let error) = identity { output.fail(error) }
        return output
    }
    output.account = accountKey(me)
    var cache = cache
    var reads = Reads(plan)
    var threads = plan.skipThreads ? [] : Array(plan.threads.prefix(plan.takeThreads))
    var after = Dictionary(plan.rooms.lazy.filter { $0.gapEnd == nil }.map { ($0.id, $0.after) }) { first, _ in first }

    // The app cannot add conversations to a full list, so what they say would be thrown away.
    let space = Limit.rooms - after.count
    if plan.discover && space > 0 {
        // What an interrupted list did bring is just as new.
        let (new, problem) = await newConversations(known: Set(after.keys), most: min(space, SyncLimit.newRooms), client: client)
        if let problem {
            output.fail(problem)
            if problem.isSignedOut { return output }
        }
        // Names have their own quota, but after any other failure more requests would only cost time.
        if problem == nil || problem?.isRateLimited == true {
            _ = await resolveNames(
                Set(new.compactMap(\.user)), client: client, cache: &cache, maxAge: 7 * Cache.day, refresh: true)
        }
        output.rooms = new.map { conversation in
            let group = conversation.is_mpim == true
            let name = group ? groupName(firstNonEmpty(conversation.name) ?? conversation.id)
                : conversation.user.map { firstNonEmpty(cache.people.names[$0]?.text) ?? $0 } ?? conversation.id
            return Room(id: conversation.id, name: clean(name, limit: Limit.nameCharacters), dm: true,
                        group: group, user: conversation.user ?? "", recent: conversation.recent)
        }
        for room in new {
            _ = reads.add(SyncRequest.Room(id: room.id, after: plan.epoch, active: ""), first: true)
            after[room.id] = plan.epoch
        }
    }

    // Search is a legacy method with an index that lags, and people can filter it. So a result is never
    // shown; it only says which conversation to read now rather than when its turn comes, and when a
    // direct message was last active.
    var recent: [String: UInt64] = [:]
    if plan.hints {
        do {
            let known = Dictionary(plan.threads.map { ("\($0.room)/\($0.id)", $0.after) }) { first, _ in first }
            var asked = 0
            let hits = try await hints(for: user, client: client)
            recent = newestDirect(hits, in: Set(plan.rooms.map(\.id)))
            for hit in hits where !hit.mine && asked < SyncLimit.hintReads {
                guard let start = after[hit.room], isEarlier(plan.epoch, hit.ts) else { continue }
                if let thread = hit.thread, thread != hit.ts {
                    if plan.skipThreads { continue }  // its cursor stays, so a later search finds it again
                    let from = known["\(hit.room)/\(thread)"] ?? plan.epoch
                    guard isEarlier(from, hit.ts), !threads.contains(where: { $0.room == hit.room && $0.id == thread }) else { continue }
                    threads.append(SyncRequest.Thread(room: hit.room, id: thread, after: from))
                } else {
                    guard isEarlier(start, hit.ts), !reads.keep(hit.room),
                          reads.add(SyncRequest.Room(id: hit.room, after: start, active: "")) else { continue }
                }
                asked += 1
            }
        } catch {
            output.hintsFailed = true
        }
    }

    var pages: [(page: SyncPage, messages: [RawMessage])] = []
    func read(_ method: String, _ page: SyncPage, after: String) async -> Bool {
        var page = page
        var pageLimit = SyncLimit.messages
        do {
            var found: HistoryPage
            while true {
                do {
                    found = try await client.get(method, query(for: page, after: after, limit: pageLimit))
                    break
                } catch SlackError.tooLarge(let method) {
                    guard let smaller = SlackPageLimit.smaller(than: pageLimit) else {
                        throw SlackError.tooLarge(method: method)
                    }
                    pageLimit = smaller
                }
            }
            let messages = news(in: found, for: page, after: after)
            page.more = found.isPartial
            pages.append((page, messages))
        } catch SlackError.api(_, let code, _) where isGone(code) {
            page.gone = true
            pages.append((page, []))
        } catch SlackError.tooLarge(let method) {
            // This conversation alone could not be read at any page size. Keep its place for a later pass
            // and let the remaining rooms and threads have theirs.
            let limited = output.error.hasPrefix("rate limited by Slack (conversations.")
            if !limited { output.fail(SlackError.tooLarge(method: method)) }
            page.more = true
            pages.append((page, []))
            return true
        } catch {
            // Any failure to read messages says more than a quota on the list, which `limits` still has.
            // Only a quota on messages stays, unless Slack no longer accepts the token.
            let limited = output.error.hasPrefix("rate limited by Slack (conversations.")
            if !limited || (error as? SlackError)?.isSignedOut == true { output.fail(error) }
            switch error as? SlackError {
            case .rateLimited, .network: break
            default:
                // Possibly just this conversation. An empty page gives the others a turn before it is tried again.
                page.more = true
                pages.append((page, []))
            }
            return false
        }
        return true
    }
    for room in reads.rooms {
        guard await read("conversations.history", SyncPage(room: room.id, before: room.gapEnd), after: room.after) else { break }
    }
    // The quotas are separate, but being offline or signed out is not.
    if output.error.isEmpty || output.error.hasPrefix("rate limited") || output.error.hasPrefix("Slack response too large") {
        for thread in threads {
            guard await read("conversations.replies", SyncPage(room: thread.room, thread: thread.id), after: thread.after)
            else { break }
        }
    }

    for item in pages where item.page.gone && item.page.thread.isEmpty { recent[item.page.room] = nil }
    if !recent.isEmpty {
        output.dmRecent = recent.map { DMRecent(room: $0.key, recent: $0.value) }
            .sorted { ($1.recent, $0.room) < ($0.recent, $1.room) }
    }

    // Names are looked up once for all pages. A missing name must not look like a failed read.
    let shown = await present(pages.flatMap(\.messages), error: "", identity: identity, client: client, cache: cache)
    var next = 0
    output.pages = pages.map { item in
        var page = item.page
        page.messages = Array(shown.messages[next..<next + item.messages.count])
        next += item.messages.count
        return page
    }
    return output
}

extension SyncRequest {
    /// Whether a fast plan names exactly one conversation or thread, with a message to go on from, and nothing else.
    var isSingleRead: Bool {
        guard !discover, !hints, rooms.count + threads.count == 1 else { return false }
        if let room = rooms.first {
            return take == 1 && takeThreads == 0 && historyReads <= 1 && room.gapEnd == nil && microseconds(room.after) != nil
        }
        return take == 0 && takeThreads == 1 && !skipThreads && threads.allSatisfy { microseconds($0.after) != nil }
    }
}

/// One request for the conversation or thread in use. Names and the identity come from the cache. Whatever goes
/// wrong, there is no page, so the app keeps its cursor and ordinary sync settles it.
func fastRead(_ plan: SyncRequest, client: Client, cache: Cache) async -> Output {
    var output = Output()
    guard let me = cache.people.identity else {
        output.fastUnavailable = true
        return output
    }
    output.account = accountKey(me)
    let method: String
    var page: SyncPage
    let after: String
    if let room = plan.rooms.first {
        (method, page, after) = ("conversations.history", SyncPage(room: room.id), room.after)
    } else if let thread = plan.threads.first {
        (method, page, after) = ("conversations.replies", SyncPage(room: thread.room, thread: thread.id), thread.after)
    } else {
        output.fastUnavailable = true
        return output
    }
    do {
        // Another helper may have been limited since the app planned this. A limit on any read ends the burst.
        try client.checkHolds()
        var pageLimit = SyncLimit.messages
        var found: HistoryPage
        while true {
            do {
                found = try await client.get(method, query(for: page, after: after, limit: pageLimit))
                break
            } catch SlackError.tooLarge(let method) {
                guard let smaller = SlackPageLimit.smaller(than: pageLimit) else {
                    throw SlackError.tooLarge(method: method)
                }
                pageLimit = smaller
            }
        }
        let shown = await present(
            news(in: found, for: page, after: after), error: "", identity: .success(me), client: client, cache: cache, lookUpNames: false)
        page.messages = shown.messages
        page.more = found.isPartial
        output.pages = [page]
    } catch {
        output.fail(error)
    }
    return output
}

private func query(for page: SyncPage, after: String, limit: Int = SyncLimit.messages) -> KeyValuePairs<String, String> {
    let limit = String(limit)
    if !page.thread.isEmpty { return ["channel": page.room, "ts": page.thread, "oldest": after, "limit": limit] }
    // The newest of a gap come first, so its next page ends where this one starts.
    if let before = page.before {
        return ["channel": page.room, "oldest": after, "latest": before, "inclusive": "false", "limit": limit]
    }
    return ["channel": page.room, "oldest": after, "limit": limit]
}

/// What follows the cursor, oldest first. Slack always includes the first message of a thread. It is not news,
/// but its reply count is.
private func news(in found: HistoryPage, for page: SyncPage, after: String) -> [RawMessage] {
    found.messages.filter { message in
        guard let ts = message.ts, isTimestamp(ts) else { return false }
        if let before = page.before, !isEarlier(ts, before) { return false }
        return isEarlier(after, ts) || !page.thread.isEmpty && ts == page.thread
    }.sorted { isEarlier($0.ts ?? "", $1.ts ?? "") }
}

/// Only this conversation is affected, so carry on with the others.
private func isGone(_ code: String) -> Bool {
    ["channel_not_found", "not_in_channel", "thread_not_found", "missing_scope", "no_permission",
     "channel_is_limited_access", "access_denied"].contains(code)
}

/// Direct messages the app has not listed yet, and what kept it from seeing the rest. Channels can wait for
/// the regular list.
private func newConversations(known: Set<String>, most: Int, client: Client) async -> ([Conversation], SlackError?) {
    var new: [Conversation] = []
    var seen = known
    var cursor = ""
    for _ in 0..<SyncLimit.roomPages {
        let page: ConversationPage
        do {
            page = try await client.get("users.conversations", [
                "types": "mpim,im", "exclude_archived": "true", "limit": "200", "cursor": cursor,
            ])
        } catch {
            return (new, error as? SlackError ?? .badResponse(method: "users.conversations"))
        }
        // Pages may overlap. Charge a new conversation only once against the pass.
        for room in page.channels where isSlackID(room.id, kinds: "CDG") && seen.insert(room.id).inserted {
            new.append(room)
            if new.count == most { return (new, nil) }
        }
        cursor = page.response_metadata?.next_cursor ?? ""
        if cursor.isEmpty { break }
    }
    return (new, nil)
}

private struct Hint { var room: String; var ts: String; var thread: String?; var mine: Bool }

/// The newest message search found in each one-to-one conversation the app already lists. Your own count
/// too, and so do replies, each at its own time rather than its thread's.
private func newestDirect(_ hits: [Hint], in known: Set<String>) -> [String: UInt64] {
    var newest: [String: UInt64] = [:]
    for hit in hits where hit.room.hasPrefix("D") && known.contains(hit.room) {
        guard let time = microseconds(hit.ts) else { continue }
        newest[hit.room] = max(time, newest[hit.room] ?? 0)
    }
    return newest
}

/// Recent messages that mention you or were sent to you, newest first for each search.
private func hints(for user: String, client: Client) async throws -> [Hint] {
    var found: [Hint] = []
    for query in ["<@\(user)>", "to:me"] {
        let reply: SearchReply = try await client.postForm("search.messages", [
            "query": query, "count": String(SyncLimit.hints), "sort": "timestamp", "sort_dir": "desc",
        ])
        for match in reply.messages.matches {
            guard let room = match.channel?.id, isSlackID(room, kinds: "CDG"),
                  let ts = match.message.ts, isTimestamp(ts) else { continue }
            found.append(Hint(room: room, ts: ts, thread: match.message.thread_ts ?? threadInLink(match.permalink),
                              mine: match.message.user == user))
        }
    }
    return found
}
