import Foundation

private let syncDecoder = JSONDecoder()

/// What `sync` should look at, as JSON on stdin. The app decides the order and the budget; the helper
/// spends it in one process, so a pass costs one Keychain read and one connection.
struct SyncRequest: Decodable, Sendable {
    struct Room: Decodable, Sendable {
        var id: String
        var after: String  // the newest message already known
        var active: String  // Google's lastActiveTime when it was last read, or empty
        var before: String?  // Slack only: read the gap between `after` and this time instead of the newest messages
        var gapEnd: String? { before?.isEmpty == false ? before : nil }
    }
    struct Thread: Decodable, Sendable {
        var room: String
        var id: String
        var after: String
    }

    /// Messages up to here are old news. Empty on the first run, which sets the clock without reading history.
    var epoch = ""
    /// Every known conversation, most important first. The first `take` can also include Slack gaps.
    var rooms: [Room] = []
    var take = 0
    /// Slack only: the most conversations to read for any reason, so new ones and hints share the pass. 0 sets no limit.
    var historyReads = 0
    /// Followed threads in the same way. Google needs none: its rooms include the replies.
    var threads: [Thread] = []
    var takeThreads = 0
    /// Slack only: read no thread at all, not even one that search points at, because replies are limited.
    /// `takeThreads` 0 alone only means that none was planned.
    var skipThreads = false
    /// Slack only: look for new direct messages.
    var discover = false
    /// Search for mentions and direct messages on Slack, or unread messages on Google Chat.
    var hints = false
    /// Exactly one incremental page for the active conversation or thread.
    var fast = false

    private enum Key: CodingKey { case epoch, rooms, take, historyReads, threads, takeThreads, skipThreads, discover, hints, fast }

    init() {}
    /// Whatever the app leaves out keeps its default. A value of the wrong type is still an error.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        epoch = try values.decodeIfPresent(String.self, forKey: .epoch) ?? epoch
        rooms = try values.decodeIfPresent([Room].self, forKey: .rooms) ?? rooms
        take = try values.decodeIfPresent(Int.self, forKey: .take) ?? take
        historyReads = try values.decodeIfPresent(Int.self, forKey: .historyReads) ?? historyReads
        threads = try values.decodeIfPresent([Thread].self, forKey: .threads) ?? threads
        takeThreads = try values.decodeIfPresent(Int.self, forKey: .takeThreads) ?? takeThreads
        skipThreads = try values.decodeIfPresent(Bool.self, forKey: .skipThreads) ?? skipThreads
        discover = try values.decodeIfPresent(Bool.self, forKey: .discover) ?? discover
        hints = try values.decodeIfPresent(Bool.self, forKey: .hints) ?? hints
        fast = try values.decodeIfPresent(Bool.self, forKey: .fast) ?? fast
    }

    static let bytes = 1024 * 1024
    static let entries = 2_000

    static func read(_ input: FileHandle = .standardInput) -> SyncRequest? {
        // A single pipe read can end in the middle of the list of rooms.
        var data = Data()
        do {
            while let chunk = try input.read(upToCount: min(65_536, bytes + 1 - data.count)), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= bytes else { return nil }
            }
            return try syncDecoder.decode(SyncRequest.self, from: data)
        } catch {
            return nil
        }
    }

    /// `gap` gets both ends of a gap and decides whether there can be one.
    func isValid(
        room: (String) -> Bool, thread: (String, String) -> Bool, time: (String) -> Bool, gap: (String, String) -> Bool
    ) -> Bool {
        guard (0...20).contains(take), (0...20).contains(takeThreads), (0...20).contains(historyReads) else { return false }
        // A gap uses a read, but the conversation also needs its own cursor for discovery and search.
        // Keep the full roster valid even when it has already reached the limit.
        let gaps = rooms.prefix(take).count { $0.gapEnd != nil }
        return rooms.count <= Self.entries + gaps && threads.count <= Self.entries && (epoch.isEmpty || time(epoch))
            && rooms.allSatisfy { item in
                guard room(item.id), time(item.after) else { return false }
                guard let end = item.gapEnd else { return true }
                return time(end) && gap(item.after, end)
            }
            && threads.allSatisfy { room($0.room) && thread($0.room, $0.id) && time($0.after) }
    }
}

/// The messages after a cursor in one conversation or thread, oldest first. An empty page still says
/// that it was checked.
struct SyncPage: Encodable, Sendable {
    var room: String
    var thread = ""
    var messages: [Message] = []
    var before: String?  // the end of the gap this was read for, as asked
    // There is more to read: before this page in a Slack conversation, after it in a Slack thread or a Google conversation.
    var more = false
    var tied: Bool?  // Google only: goes on from the page before it in this answer, possibly at the very same time
    var gone = false  // no longer accessible
    var active: String?  // Google's lastActiveTime, to pass back next time
}

/// The Date header of an HTTP response.
func serverDate(_ header: String?) -> Date? {
    guard let header else { return nil }
    return httpDateFormatter.date(from: header)
}

private let httpDateFormatter: DateFormatter = {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(identifier: "GMT")
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return format
}()

/// Reads a response body in chunks without the per-byte async hops of `URLSession.bytes`,
/// while keeping the same hard byte limit and refusing redirects.
final class BoundedHTTP: @unchecked Sendable {
    // The headers can still say why a preview failed, even when its body was refused.
    enum Failure: Error { case tooLarge(URLResponse?) }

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
                resume(failed, .failure(Failure.tooLarge(response)))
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
                resume(failed, .failure(Failure.tooLarge(failed.response)))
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
