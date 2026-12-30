import Foundation

enum SyncLimit {
    static let newRooms = 10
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
/// changed since the app last read them cost another one, so a quiet pass is a single request.
func sync(_ plan: SyncRequest, me: String, client: Client, cache: inout Cache) async -> Output {
    var output = Output(account: accountKey(me))
    let (spaces, problem) = await allSpaces(client: client)
    // A list that was cut short still says what it says about the spaces in it.
    guard problem.isEmpty || !spaces.isEmpty && problem.hasPrefix("room list truncated") else {
        output.error = problem
        return output
    }
    let latest = spaces.compactMap { space in space.lastActiveTime.flatMap { isGoogleTime($0) ? $0 : nil } }
        .max { precise($0) < precise($1) }
    guard !plan.epoch.isEmpty else {
        // Google's own time of the newest message. The local clock can be wrong.
        output.clock = latest ?? Date().formatted(.iso8601)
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
            let found = try await conversationPage(room.id, after: room.after, token: "", client: client)
            page.more = firstNonEmpty(found.nextPageToken) != nil
            page.messages = render((found.messages ?? []).reversed(), threads: [:], me: me, cache: &cache)
        } catch GoogleError.api(_, let code, let reason) where reason == nil && isUnavailable(code) {
            page.gone = true
        } catch {
            output.error = describe(error)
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
    for id in roomsToName(arrived, cache: cache, limit: SyncLimit.newRooms, stale: 0) {
        guard let users = try? await members(of: id, pages: 1, client: client) else { break }
        users.forEach { cache.learn($0) }
        if let name = roomName(users, me: me, cache: cache) {
            cache.rooms[id] = Cache.Entry(name: name, user: otherPerson(users, me: me), at: Date())
        }
    }
    output.rooms = arrived.map { room($0, unread: false, cache: cache) }
    output.pages = pages
    return output
}
