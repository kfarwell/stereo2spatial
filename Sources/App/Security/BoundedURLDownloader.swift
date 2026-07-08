import Foundation

/// Downloads a remote URL, but only from an explicitly allowed set of hosts and
/// only up to a byte cap. The host allowlist (empty by default) is the SSRF
/// defense: the server only ever connects to hosts an operator has approved,
/// including after redirects. The size cap keeps a single response from
/// exhausting memory.
struct BoundedURLDownloader {
    let maxBytes: Int
    let allowedHosts: Set<String>

    enum DownloadError: Error, LocalizedError {
        case hostNotAllowed
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .hostNotAllowed: return "URL host is not in the download allowlist"
            case .tooLarge: return "remote response exceeded the size limit"
            }
        }
    }

    /// Only http(s) URLs whose host is in the allowlist (case-insensitive) pass.
    static func isAllowed(_ url: URL, hosts: Set<String>) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), hosts.contains(host) else {
            return false
        }
        return true
    }

    func download(from url: URL) async throws -> Data {
        guard Self.isAllowed(url, hosts: allowedHosts) else {
            throw DownloadError.hostNotAllowed
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 2

        let delegate = Delegate(maxBytes: maxBytes, allowedHosts: allowedHosts)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("stereo2spatial", forHTTPHeaderField: "User-Agent")
        return try await delegate.run(request, on: session)
    }

    /// Serial `URLSession` delegate; all callbacks arrive on a single background
    /// queue, but the continuation and buffer are also touched from `run`, so a
    /// lock guards the shared state and the type is `@unchecked Sendable`.
    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let allowedHosts: Set<String>
        private let lock = NSLock()
        private var buffer = Data()
        private var pendingError: Error?
        private var continuation: CheckedContinuation<Data, Error>?
        private var settled = false

        init(maxBytes: Int, allowedHosts: Set<String>) {
            self.maxBytes = maxBytes
            self.allowedHosts = allowedHosts
        }

        func run(_ request: URLRequest, on session: URLSession) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                session.dataTask(with: request).resume()
            }
        }

        private func settle(_ result: Result<Data, Error>) {
            lock.lock()
            defer { lock.unlock() }
            guard !settled, let continuation else { return }
            settled = true
            self.continuation = nil
            continuation.resume(with: result)
        }

        // Reject redirects that leave the host allowlist.
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let url = request.url, BoundedURLDownloader.isAllowed(url, hosts: allowedHosts) {
                completionHandler(request)
            } else {
                lock.lock(); pendingError = DownloadError.hostNotAllowed; lock.unlock()
                completionHandler(nil)
            }
        }

        // Reject early when the advertised length already exceeds the cap.
        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if response.expectedContentLength > Int64(maxBytes) {
                completionHandler(.cancel)
                settle(.failure(DownloadError.tooLarge))
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            buffer.append(data)
            let overflow = buffer.count > maxBytes
            lock.unlock()
            if overflow {
                dataTask.cancel()
                settle(.failure(DownloadError.tooLarge))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let pending = pendingError
            let data = buffer
            lock.unlock()
            if let pending {
                settle(.failure(pending))
            } else if let error {
                settle(.failure(error))
            } else {
                settle(.success(data))
            }
        }
    }
}
