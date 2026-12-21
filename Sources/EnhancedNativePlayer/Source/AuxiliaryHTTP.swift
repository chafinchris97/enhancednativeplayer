import Foundation

extension URL {
    /// `(scheme, host, effectivePort)` for `http` and `https` URLs, nil for any other scheme.
    var httpOrigin: (scheme: String, host: String, port: Int)? {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = host?.lowercased(), !host.isEmpty else { return nil }
        return (scheme, host, port ?? (scheme == "https" ? 443 : 80))
    }

    /// True when both URLs are `http`/`https` and share scheme, host, and effective port.
    func isSameHTTPOrigin(as other: URL) -> Bool {
        guard let lhs = httpOrigin, let rhs = other.httpOrigin else { return false }
        return lhs == rhs
    }

    /// True when `self` is `http` and `other` is `https`.
    func isSchemeDowngrade(from other: URL) -> Bool {
        other.scheme?.lowercased() == "https" && scheme?.lowercased() == "http"
    }

    /// Redacted URL representation for logs and user-facing error descriptions:
    /// strips userinfo, query parameters, and fragments that may hold auth tokens.
    var redactedForLog: String {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = host, !host.isEmpty else {
            return lastPathComponent.isEmpty ? "local file" : lastPathComponent
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let portSuffix = port.flatMap { $0 != defaultPort ? ":\($0)" : nil } ?? ""
        let file = lastPathComponent
        if file.isEmpty || file == "/" {
            return "\(scheme)://\(host)\(portSuffix)"
        }
        return "\(scheme)://\(host)\(portSuffix)/…/\(file)"
    }
}

/// Safe HTTP header filtering shared by `RangeConnection` and auxiliary fetchers.
enum HTTPHeaderSanitizer {
    /// Non-credential headers safe to forward across origins or redirects.
    static let crossOriginSafe: Set<String> = ["user-agent", "accept", "accept-language"]

    /// Validates that a header name and value cannot inject CRLF lines or NUL bytes.
    /// Uses `unicodeScalars` because Swift treats `"\r\n"` as a single `Character` grapheme cluster.
    static func isSafeHeader(name: String, value: String) -> Bool {
        guard !name.isEmpty else { return false }
        let badName = name.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v <= 0x20 || v >= 0x7F || scalar == ":"
        }
        guard !badName else { return false }
        return !value.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v == 0x00 || v == 0x0A || v == 0x0D
        }
    }

    /// Filters caller-supplied headers for a request to `target`, stripping credentials and
    /// custom headers when `target` is cross-origin or downgraded from `origin`.
    static func filtered(
        _ headers: [String: String],
        for target: URL,
        origin: URL?,
        excluding reserved: Set<String> = []
    ) -> [(name: String, value: String)] {
        let stripSensitive: Bool
        if let origin, origin.httpOrigin != nil {
            stripSensitive = !target.isSameHTTPOrigin(as: origin) || target.isSchemeDowngrade(from: origin)
        } else {
            stripSensitive = false
        }
        var result: [(name: String, value: String)] = []
        result.reserveCapacity(headers.count)
        for (name, value) in headers {
            guard isSafeHeader(name: name, value: value) else { continue }
            let lower = name.lowercased()
            guard !reserved.contains(lower) else { continue }
            if stripSensitive, !crossOriginSafe.contains(lower) { continue }
            result.append((name, value))
        }
        return result
    }
}

/// Fetches auxiliary resources (external subtitles, fonts, trickplay sprite sheets, artwork)
/// with an ephemeral `URLSession`, same-origin header scoping, redirect credential stripping,
/// scheme validation, and streaming size enforcement.
enum AuxiliaryHTTP {
    enum FetchError: Error {
        case unsupportedScheme
        case responseTooLarge
        case httpStatus(Int)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    /// Fetches `url` up to `maxBytes`.
    /// - Local `file://` URLs are read directly from disk (never sent HTTP headers) after checking size.
    /// - Remote `http`/`https` URLs use an ephemeral session with streaming size cap; caller `headers`
    ///   are only attached when `originURL` is nil or shares the same origin, and non-safe headers are
    ///   stripped on cross-origin or HTTPS→HTTP redirects. Redirects to non-HTTP(S) schemes are refused.
    static func fetch(
        _ url: URL,
        headers: [String: String],
        originURL: URL?,
        maxBytes: Int,
        timeout: TimeInterval = 30
    ) async throws -> Data {
        if url.isFileURL {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxBytes {
                throw FetchError.responseTooLarge
            }
            let data = try Data(contentsOf: url)
            guard data.count <= maxBytes else { throw FetchError.responseTooLarge }
            return data
        }
        guard url.httpOrigin != nil else {
            throw FetchError.unsupportedScheme
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        let allowed = HTTPHeaderSanitizer.filtered(headers, for: url, origin: originURL)
        for (field, value) in allowed {
            request.setValue(value, forHTTPHeaderField: field)
        }

        let delegate = StreamingDelegate(initialURL: originURL ?? url, maxBytes: maxBytes)
        let task = session.dataTask(with: request)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel(task: task)
        }
    }

    private final class StreamingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let initialURL: URL
        private let maxBytes: Int
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, any Error>?
        private var buffer = Data()
        private var failure: (any Error)?
        private var finished = false

        init(initialURL: URL, maxBytes: Int) {
            self.initialURL = initialURL
            self.maxBytes = maxBytes
        }

        func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data, any Error>) {
            lock.lock()
            if finished {
                let err = failure ?? CancellationError()
                lock.unlock()
                continuation.resume(throwing: err)
                return
            }
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }

        func cancel(task: URLSessionDataTask) {
            finish(with: .failure(CancellationError()))
            task.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let target = request.url, target.httpOrigin != nil else {
                // Refuse redirects to file://, data:, etc.
                completionHandler(nil)
                return
            }
            var next = request
            let crossOrigin = !target.isSameHTTPOrigin(as: initialURL) || target.isSchemeDowngrade(from: initialURL)
            if crossOrigin, let fields = request.allHTTPHeaderFields {
                for key in fields.keys where !HTTPHeaderSanitizer.crossOriginSafe.contains(key.lowercased()) {
                    next.setValue(nil, forHTTPHeaderField: key)
                }
            }
            completionHandler(next)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                finish(with: .failure(FetchError.httpStatus(http.statusCode)))
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > Int64(maxBytes) {
                finish(with: .failure(FetchError.responseTooLarge))
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let overflowed: Bool = lock.withLock {
                guard !finished else { return false }
                if buffer.count + data.count > maxBytes {
                    return true
                }
                buffer.append(data)
                return false
            }
            if overflowed {
                finish(with: .failure(FetchError.responseTooLarge))
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error {
                finish(with: .failure(error))
            } else {
                let data = lock.withLock { buffer }
                finish(with: .success(data))
            }
        }

        private func finish(with result: Result<Data, any Error>) {
            let cont: CheckedContinuation<Data, any Error>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                if case .failure(let err) = result { failure = err }
                let c = continuation
                continuation = nil
                buffer = Data()
                return c
            }
            cont?.resume(with: result)
        }
    }
}
