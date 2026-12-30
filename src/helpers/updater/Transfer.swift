import Foundation

/// The only addresses the updater may contact.
enum GitHub {
    private static let releases = "/DreamyMemories/splack/releases/"
    static let latest = URL(string: "https://github.com\(releases)latest/download/\(SignedManifest.fileName)")!

    static func archive(_ manifest: Manifest) -> URL {
        URL(string: "https://github.com\(releases)download/v\(manifest.version)/\(manifest.archiveName)")!
    }

    /// Checked for the first request and every redirect. GitHub serves release files from its asset hosts.
    static func allows(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443 else { return false }
        let path = parts.percentEncodedPath
        guard !path.contains("%"), !path.contains("//"), !path.split(separator: "/").contains("..") else { return false }
        return switch parts.host {
        case "github.com": path.hasPrefix(releases)
        case "release-assets.githubusercontent.com", "objects.githubusercontent.com":
            path.hasPrefix("/github-production-release-asset")
        default: false
        }
    }
}

/// One bounded HTTPS download, without cookies, caches or credentials.
///
/// Unchecked because every mutable property is used only on the session's serial delegate queue
/// until `finished` is signalled, and only by the waiting caller after that.
final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let missing = UpdateFailure("The latest release doesn’t include a signed update.")
    private static let offline = UpdateFailure("Couldn’t reach GitHub. Check your connection and try again.")
    private static let unexpected = UpdateFailure("GitHub sent an unexpected reply. Try again later.")
    private static let redirected = UpdateFailure("The download was redirected to an unknown address, so Splack stopped it.")
    private static let oversized = UpdateFailure("The download is larger than expected, so Splack stopped it.")

    private let limit: Int
    private let receive: (Data) throws -> Void
    private let finished = DispatchSemaphore(value: 0)
    private var received = 0
    private var redirects = 0
    private var failure: UpdateFailure?

    private init(limit: Int, receive: @escaping (Data) throws -> Void) {
        self.limit = limit
        self.receive = receive
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 600
        return configuration
    }

    /// Blocks the calling thread. The updater is a separate process with nothing else to do.
    static func get(_ url: URL, limit: Int, _ configuration: URLSessionConfiguration, receive: @escaping (Data) throws -> Void) throws {
        guard GitHub.allows(url) else { throw redirected }
        let transfer = Transfer(limit: limit, receive: receive)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("Splack", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        session.dataTask(with: request).resume()
        transfer.finished.wait()
        if let failure = transfer.failure { throw failure }
    }

    private func stop(_ task: URLSessionTask, _ reason: UpdateFailure) {
        if failure == nil { failure = reason }
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 4, let url = request.url, GitHub.allows(url) else {
            stop(task, Self.redirected)
            return completionHandler(nil)
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode
        if status != 200 { stop(dataTask, status == 404 ? Self.missing : Self.unexpected) }
        else if response.expectedContentLength > Int64(limit) { stop(dataTask, Self.oversized) }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        received += data.count
        guard received <= limit else { return stop(dataTask, Self.oversized) }
        do { try receive(data) } catch { stop(dataTask, UpdateFailure("Couldn’t save the download on this Mac.")) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if error != nil, failure == nil { failure = Self.offline }
        finished.signal()
    }
}
