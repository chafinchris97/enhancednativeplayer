import EPLibavutil
import FFmpegLogBridge
import Foundation
import Logging
import os

/// The part of the engine a log line comes from. Every line carries it as its `category`
/// metadata, and the default logger uses it as the unified log's category, so Console.app
/// filters on it (`category:video`).
enum LogCategory: String, Sendable {
    /// `EnhancedPlayer`: loading, state, tracks, the app and audio session around playback.
    case player
    /// AVPlayer's own reports: its status, stalls, access and error logs.
    case avplayer
    /// Display mode matching and the switch back.
    case display
    /// Range reads of the remote file.
    case source
    /// The local HLS server and its requests.
    case server
    /// The segment pipelines.
    case remux
    /// Video the engine decodes and draws, and the SDR master's tone mapping.
    case video
    /// PGS, ASS, external and forced subtitles.
    case subtitles
    case trickplay
    /// libavformat and libavcodec's own messages.
    case ffmpeg
}

extension Logging.Logger {
    /// The logger used when `EnhancedPlayerConfiguration.logger` is nil: the unified system
    /// log, subsystem `EnhancedNativePlayer`, one category per `LogCategory`. Console.app shows
    /// it on a device without Xcode attached.
    static let systemDefault = Logging.Logger(label: "EnhancedNativePlayer") { SystemLogHandler(subsystem: $0) }

    /// This logger with its lines tagged as coming from `category`.
    func category(_ category: LogCategory) -> Logging.Logger {
        var logger = self
        logger[metadataKey: LogMetadata.category] = .string(category.rawValue)
        return logger
    }
}

enum LogMetadata {
    static let category = "category"
    /// A short random ID per playback session, on every line logged for it.
    static let session = "session"

    static func newSessionID() -> String {
        String(UUID().uuidString.prefix(8)).lowercased()
    }
}

extension String {
    /// Replaces ASCII control characters and Unicode line separators with spaces so untrusted
    /// strings cannot forge extra log entries or emit terminal control sequences.
    var sanitizedForLog: String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(unicodeScalars.count)
        for scalar in unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) || v == 0x2028 || v == 0x2029 {
                out.append(" ")
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }
}

/// A swift-log handler over `os.Logger`. The `category` metadata becomes the unified log's
/// category, the session ID leads the text and other metadata follows it as `key=value`.
/// Messages are public: they hold file names, segment numbers and errors, and `<private>`
/// would hide all of it in Console.app. Nothing the engine logs holds a header's value.
struct SystemLogHandler: LogHandler {
    let subsystem: String
    var logLevel: Logging.Logger.Level = .info
    var metadata: Logging.Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        var merged = metadata.merging(event.metadata ?? [:]) { $1 }
        let category = merged.removeValue(forKey: LogMetadata.category).map { "\($0)".sanitizedForLog } ?? "general"
        let session = merged.removeValue(forKey: LogMetadata.session).map { "[\("\($0)".sanitizedForLog)] " } ?? ""
        let rest = merged.isEmpty ? "" : " " + merged.sorted { $0.key < $1.key }.map { "\($0.key.sanitizedForLog)=\("\($0.value)".sanitizedForLog)" }.joined(separator: " ")
        let text = "\(session)\("\(event.message)".sanitizedForLog)\(rest)"
        let log = Self.logger(subsystem: subsystem, category: category)
        switch event.level {
        case .trace, .debug: log.debug("\(text, privacy: .public)")
        case .info: log.info("\(text, privacy: .public)")
        case .notice, .warning: log.notice("\(text, privacy: .public)")
        case .error: log.error("\(text, privacy: .public)")
        case .critical: log.fault("\(text, privacy: .public)")
        }
    }

    private static let loggers = Mutex<[String: os.Logger]>([:])

    private static func logger(subsystem: String, category: String) -> os.Logger {
        loggers.withLock { loggers in
            let key = "\(subsystem)/\(category)"
            if let logger = loggers[key] { return logger }
            let logger = os.Logger(subsystem: subsystem, category: category)
            loggers[key] = logger
            return logger
        }
    }
}

/// Lets a message that repeats through once per interval, and says how many were held back
/// in between: a decoder failing on every packet logs one line every few seconds, not one per
/// packet. Messages are told apart by a key the caller picks.
final class LogThrottle: Sendable {
    private let interval: Duration
    private let maxKeys: Int
    private let state = Mutex<[String: (last: ContinuousClock.Instant, held: Int)]>([:])

    init(interval: Duration = .seconds(10), maxKeys: Int = 256) {
        self.interval = interval
        self.maxKeys = max(1, maxKeys)
    }

    /// Number of currently tracked throttle keys (for testing).
    var trackedKeyCount: Int {
        state.withLock { $0.count }
    }

    /// Logs the message unless one with the same key went out less than an interval ago.
    func log(_ logger: Logging.Logger, _ level: Logging.Logger.Level, key: String, _ message: () -> String) {
        guard logger.logLevel <= level else { return }
        let now = ContinuousClock.now
        let held: Int? = state.withLock { state in
            if let entry = state[key], now - entry.last < interval {
                state[key]!.held += 1
                return nil
            }
            let held = state[key]?.held ?? 0
            if state[key] == nil, state.count >= maxKeys {
                // Evict expired entries first; if still full, drop the stalest key.
                state = state.filter { now - $0.value.last < interval }
                if state.count >= maxKeys, let oldest = state.min(by: { $0.value.last < $1.value.last })?.key {
                    state.removeValue(forKey: oldest)
                }
            }
            state[key] = (now, 0)
            return held
        }
        guard let held else { return }
        let suffix = held > 0 ? " (\(held) more like it since the last)" : ""
        logger.log(level: level, "\(message().sanitizedForLog)\(suffix)")
    }
}

/// libav*'s messages, which otherwise go to stderr and are lost without Xcode attached.
/// Warnings and worse go to the `ffmpeg` category of the most recently started active session:
/// the callback is the process's, not a session's, and each session unroutes its token on stop.
/// A message that repeats is throttled.
enum FFmpegLog {
    struct RouteToken: Sendable, Hashable {
        fileprivate let id: UUID
    }

    private static let routes = Mutex<[(id: UUID, logger: Logging.Logger)]>([])
    private static let throttle = LogThrottle()
    private static let installed: Void = ep_log_install(AV_LOG_WARNING, sink)

    @discardableResult
    static func route(to logger: Logging.Logger) -> RouteToken {
        let token = RouteToken(id: UUID())
        routes.withLock { $0.append((token.id, logger.category(.ffmpeg))) }
        _ = installed
        return token
    }

    static func unroute(_ token: RouteToken) {
        routes.withLock { $0.removeAll { $0.id == token.id } }
    }

    /// Number of active FFmpeg log routes (for testing).
    static var activeRouteCount: Int {
        routes.withLock { $0.count }
    }

    private static let sink: @convention(c) (Int32, UnsafePointer<CChar>?) -> Void = { level, line in
        guard let line, let logger = routes.withLock({ $0.last?.logger }) else { return }
        // The context's address ("[matroska,webm @ 0x1067a4c80]") differs per session and says nothing.
        let text = String(cString: line)
            .sanitizedForLog
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #" @ 0x[0-9a-f]+\]"#, with: "]", options: .regularExpression)
        guard !text.isEmpty else { return }
        let swiftLevel: Logging.Logger.Level = switch level {
        case ...AV_LOG_FATAL: .critical
        case ...AV_LOG_ERROR: .error
        default: .warning
        }
        // Expected for zlib-compressed PGS and ASS tracks, which the engine inflates itself.
        let expected = text.contains("Unsupported encoding type")
        let throttleKey = text
            .replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "0x", options: .regularExpression)
            .filter { !$0.isNumber }
        throttle.log(logger, expected ? .debug : swiftLevel, key: throttleKey) { text }
    }
}
