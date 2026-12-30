import Foundation

enum SyncLimit {
    static let messages = 100  // Slack returns at most 15 to unlisted distributed apps
    static let roomPages = 5
    static let newRooms = 10
    static let hints = 20  // search results looked at
    static let hintReads = 4  // conversations read because of them
}

/// Slack has no single request for what changed, so this reads a few conversations and threads, each
/// from its own cursor. One request at a time: a quota stops the rest of that kind at once.
func sync(_ plan: SyncRequest, client: Client, cache: Cache) async -> Output {
    var output = Output()
    guard !plan.epoch.isEmpty else {
        do { output.clock = try await client.serverTime() } catch { output.error = describe(error) }
        return output
    }
    let identity = await identify(client: client, cached: cache.people.identity)
    guard case .success(let me) = identity, let user = me.user_id else {
        if case .failure(let error) = identity { output.error = error.text }
        return output
    }
    output.account = accountKey(me)
    var cache = cache
    var rooms = Array(plan.rooms.prefix(plan.take))
    var threads = Array(plan.threads.prefix(plan.takeThreads))
    var after = Dictionary(plan.rooms.map { ($0.id, $0.after) }) { first, _ in first }

    if plan.discover {
        do {
            let new = try await newConversations(known: Set(after.keys), client: client)
            let names = await resolveNames(
                Set(new.compactMap(\.user)), client: client, cache: &cache, maxAge: 7 * Cache.day, refresh: true)
            output.rooms = new.map { conversation in
                let group = conversation.is_mpim == true
                let name = group ? groupName(firstNonEmpty(conversation.name) ?? conversation.id)
                    : conversation.user.map { names.byID[$0] ?? $0 } ?? conversation.id
                return Room(id: conversation.id, name: clean(name, limit: Limit.nameCharacters), dm: true,
                            group: group, user: conversation.user ?? "", recent: conversation.recent)
            }
            for room in new {
                rooms.insert(SyncRequest.Room(id: room.id, after: plan.epoch, active: ""), at: 0)
                after[room.id] = plan.epoch
            }
        } catch {
            output.error = describe(error)
            if (error as? SlackError)?.isSignedOut == true { return output }
        }
    }

    // Search is a legacy method with an index that lags, and people can filter it. So a result is never
    // shown; it only says which conversation to read now rather than when its turn comes, and when a
    // direct message was last active.
    var recent: [String: UInt64] = [:]
    if plan.hints {
        do {
            let known = Dictionary(plan.threads.map { ("\($0.room)/\($0.id)", $0.after) }) { first, _ in first }
            var reads = 0
            let hits = try await hints(for: user, client: client)
            recent = newestDirect(hits, in: Set(plan.rooms.map(\.id)))
            for hit in hits where !hit.mine && reads < SyncLimit.hintReads {
                guard let start = after[hit.room], isEarlier(plan.epoch, hit.ts) else { continue }
                if let thread = hit.thread, thread != hit.ts {
                    let from = known["\(hit.room)/\(thread)"] ?? plan.epoch
                    guard isEarlier(from, hit.ts), !threads.contains(where: { $0.room == hit.room && $0.id == thread }) else { continue }
                    threads.append(SyncRequest.Thread(room: hit.room, id: thread, after: from))
                } else {
                    guard isEarlier(start, hit.ts), !rooms.contains(where: { $0.id == hit.room }) else { continue }
                    rooms.append(SyncRequest.Room(id: hit.room, after: start, active: ""))
                }
                reads += 1
            }
        } catch {
            output.hintsFailed = true
        }
    }

    var pages: [(page: SyncPage, messages: [RawMessage])] = []
    func read(_ method: String, _ page: SyncPage, after: String) async -> Bool {
        var query: KeyValuePairs = [
            "channel": page.room, "oldest": after, "limit": String(SyncLimit.messages),
        ]
        if !page.thread.isEmpty {
            query = ["channel": page.room, "ts": page.thread, "oldest": after, "limit": String(SyncLimit.messages)]
        }
        var page = page
        do {
            let found: HistoryPage = try await client.get(method, query)
            // Slack always includes the first message of a thread. It is not news, but its reply count is.
            let messages = found.messages.filter { message in
                guard let ts = message.ts, isTimestamp(ts) else { return false }
                return isEarlier(after, ts) || !page.thread.isEmpty && ts == page.thread
            }.sorted { isEarlier($0.ts ?? "", $1.ts ?? "") }
            page.more = found.isPartial
            pages.append((page, messages))
        } catch SlackError.api(_, let code, _) where isGone(code) {
            page.gone = true
            pages.append((page, []))
        } catch {
            // A quota says more than an earlier, smaller problem.
            if output.error.isEmpty || !output.error.hasPrefix("rate limited") { output.error = describe(error) }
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
    for room in rooms { guard await read("conversations.history", SyncPage(room: room.id), after: room.after) else { break } }
    // The quotas are separate, but being offline or signed out is not.
    if output.error.isEmpty || output.error.hasPrefix("rate limited") {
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

/// Only this conversation is affected, so carry on with the others.
private func isGone(_ code: String) -> Bool {
    ["channel_not_found", "not_in_channel", "thread_not_found", "missing_scope", "no_permission",
     "channel_is_limited_access", "access_denied"].contains(code)
}

/// Direct messages the app has not listed yet. Channels can wait for the regular list.
private func newConversations(known: Set<String>, client: Client) async throws -> [Conversation] {
    var new: [Conversation] = []
    var cursor = ""
    for _ in 0..<SyncLimit.roomPages {
        let page: ConversationPage = try await client.get("users.conversations", [
            "types": "mpim,im", "exclude_archived": "true", "limit": "200", "cursor": cursor,
        ])
        new += page.channels.filter { isSlackID($0.id, kinds: "CDG") && !known.contains($0.id) }
        cursor = page.response_metadata?.next_cursor ?? ""
        if cursor.isEmpty { break }
    }
    return Array(new.prefix(SyncLimit.newRooms))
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
