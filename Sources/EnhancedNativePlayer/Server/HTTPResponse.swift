import Foundation

/// What the local server answers one request with.
struct Response: Sendable {
    struct Status: Sendable, Equatable {
        let code: Int
        let reason: String

        static let ok = Status(code: 200, reason: "OK")
        static let badRequest = Status(code: 400, reason: "Bad Request")
        static let forbidden = Status(code: 403, reason: "Forbidden")
        static let notFound = Status(code: 404, reason: "Not Found")
        static let methodNotAllowed = Status(code: 405, reason: "Method Not Allowed")
        static let requestTimeout = Status(code: 408, reason: "Request Timeout")
        static let contentTooLarge = Status(code: 413, reason: "Content Too Large")
        static let requestHeaderFieldsTooLarge = Status(code: 431, reason: "Request Header Fields Too Large")
        static let internalServerError = Status(code: 500, reason: "Internal Server Error")
        static let notImplemented = Status(code: 501, reason: "Not Implemented")
    }

    enum Body: Sendable {
        case bytes(Data)
        /// A file sent in chunks from its handle, which the connection closes once done.
        /// `completion` is called exactly once, with whether every byte was handed to the socket.
        case file(FileHandle, size: Int, completion: @Sendable (Bool) -> Void)

        /// A segment still being written, sent chunked as it grows. If it is abandoned the
        /// connection closes without the final chunk, so the client can't take what it has
        /// for the whole. `completion` as for `file`.
        case growing(SegmentFile, FileHandle, completion: @Sendable (Bool) -> Void)

        /// The length, when it is known before sending.
        var count: Int? {
            switch self {
            case .bytes(let data): data.count
            case .file(_, let size, _): size
            case .growing: nil
            }
        }
    }

    var status: Status
    var headers: [(name: String, value: String)]
    var body: Body

    init(status: Status, headers: [(name: String, value: String)] = [], body: Body = .bytes(Data())) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

extension Response {
    static func playlist(_ text: String) -> Response {
        Response(
            status: .ok,
            headers: [("Content-Type", "application/vnd.apple.mpegurl"), ("Cache-Control", "no-cache")],
            body: .bytes(Data(text.utf8))
        )
    }

    static func webVTT(_ text: String) -> Response {
        Response(status: .ok, headers: [("Content-Type", "text/vtt")], body: .bytes(Data(text.utf8)))
    }

    static func mp4(_ data: Data, audio: Bool) -> Response {
        Response(status: .ok, headers: [("Content-Type", audio ? "audio/mp4" : "video/mp4")], body: .bytes(data))
    }

    /// Streams a segment, as it is written if it isn't finished, then reports whether all
    /// of it reached the client.
    static func segment(_ file: SegmentFile, audio: Bool, completion: @escaping @Sendable (Bool) -> Void) throws -> Response {
        let size = file.finishedSize
        let handle = try file.reader()
        return Response(
            status: .ok,
            headers: [("Content-Type", audio ? "audio/mp4" : "video/mp4")],
            body: size.map { .file(handle, size: $0, completion: completion) } ?? .growing(file, handle, completion: completion)
        )
    }
}
