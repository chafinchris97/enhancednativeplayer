import Foundation
import Logging
import Security

/// The local HTTP server AVPlayer talks to. Every playlist and segment is a route;
/// playlists are rendered when requested, segments come from the pipelines.
///
/// The system reclaims the listening socket of an app that stays suspended for a while,
/// after which AVPlayer's requests to this port go unanswered and playback spins forever.
/// So the listener is bound again on the same port when the player finds the app was
/// suspended, and whenever it closes without `stop()`.
final class HLSServer: Sendable {
    private struct Instance {
        let id: Int
        let listener: HTTPListener
    }

    private struct State {
        var port = 0
        var current: Instance?
        var launches = 0
        var rebinding = false
        var stopped = false
    }

    private let session: PlaybackSessionCore
    private let logger: Logger
    private let state = Mutex(State())
    /// Per-session random path prefix so other local processes cannot guess routes.
    let token: String

    init(session: PlaybackSessionCore, logger: Logger) {
        self.session = session
        self.logger = logger
        self.token = Self.makeToken()
    }

    private static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private static func isValidLoopbackHost(_ host: String?, port: Int) -> Bool {
        guard let host else { return true }
        let lower = host.lowercased()
        if port > 0 {
            return lower == "127.0.0.1:\(port)" || lower == "127.0.0.1"
        }
        return lower == "127.0.0.1" || lower.hasPrefix("127.0.0.1:")
    }

    private static func sanitizedForLog(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }

    /// Starts listening on an ephemeral loopback port and returns it.
    func start() async throws -> Int {
        try await launch(port: 0)
    }

    func stop() async {
        let current = state.withLock { state in
            state.stopped = true
            defer { state.current = nil }
            return state.current
        }
        guard let current else { return }
        await current.listener.shutdownAndWait()
    }

    /// Replaces the listener with a fresh one on the same port. With `replacing`, only
    /// if that instance is still the current one. One rebind at a time: a listener bound
    /// before a suspension may not have survived it, so a later call binds its own.
    func rebind(replacing id: Int? = nil) async {
        while state.withLock({ $0.rebinding && !$0.stopped }) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let claimed = state.withLock { state -> (old: Instance?, port: Int)? in
            guard !state.stopped, !state.rebinding, state.port > 0 else { return nil }
            if let id, state.current?.id != id { return nil }
            state.rebinding = true
            defer { state.current = nil }
            return (state.current, state.port)
        }
        guard let claimed else { return }
        defer { state.withLock { $0.rebinding = false } }
        claimed.old?.listener.shutdown()
        // The old listener may hold the port for a moment after it is cancelled.
        for attempt in 1...20 {
            do {
                _ = try await launch(port: claimed.port)
                logger.info("HLS server listening again on port \(claimed.port)")
                return
            } catch EnhancedPlayerError.cancelled {
                return
            } catch {
                if attempt == 20 { logger.error("HLS server could not listen again on port \(claimed.port): \(error)") }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Runs one listener on `port` (0 for an ephemeral one) and returns the port it bound.
    private func launch(port: Int) async throws -> Int {
        guard let id = state.withLock({ state -> Int? in
            guard !state.stopped else { return nil }
            state.launches += 1
            return state.launches
        }) else { throw EnhancedPlayerError.cancelled }

        let session = session
        let logger = logger
        let token = token
        let stateBox = state
        let listener = try HTTPListener(
            port: port,
            serverName: "EnhancedNativePlayer",
            handler: { request in
                let boundPort = stateBox.withLock { $0.port }
                guard Self.isValidLoopbackHost(request.header("Host"), port: boundPort) else {
                    return Response(status: .forbidden)
                }
                // Two path components: /<session-token>/<file-name>.
                let components = request.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                guard components.count == 2,
                      let providedToken = components.first.map(String.init),
                      Self.constantTimeEqual(providedToken, token),
                      let file = components.dropFirst().first.map(String.init),
                      !file.isEmpty else {
                    return Response(status: .notFound)
                }
                let ticks = request.query["runtimeTicks"].flatMap { Int64($0) }
                let safeFile = Self.sanitizedForLog(file)
                // One line when a request arrives and one when it is answered, so a stall shows
                // which file the player is waiting on. Debug: there are thousands in a film.
                logger.debug("GET \(safeFile)")
                let started = ContinuousClock.now
                let response = await session.respond(to: file, runtimeTicks: ticks)
                // A 404 can be meant (the withheld iframe.m3u8, a segment past the end).
                let level: Logger.Level = response.status.code >= 500 ? .warning : response.status.code >= 400 ? .info : .debug
                logger.log(level: level, "GET \(safeFile) → \(response.status.code) in \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])))")
                return response
            },
            onFailure: { [weak self] error in
                logger.error("HLS server stopped: \(error)")
                // A listener that closes on its own was taken away; bring it back.
                Task { await self?.rebind(replacing: id) }
            }
        )
        let installed = state.withLock { state in
            guard !state.stopped else { return false }
            state.current = Instance(id: id, listener: listener)
            return true
        }
        guard installed else {
            listener.shutdown()
            throw EnhancedPlayerError.cancelled
        }
        do {
            let bound = try await listener.start()
            state.withLock { $0.port = bound }
            return bound
        } catch {
            listener.shutdown()
            state.withLock { state in
                if state.current?.id == id { state.current = nil }
            }
            if case EnhancedPlayerError.cancelled = error { throw error }
            logger.error("HLS server did not start on port \(port): \(error)")
            throw EnhancedPlayerError.serverFailedToStart
        }
    }
}

/// Minimal lock-protected box (Synchronization.Mutex needs tvOS 18).
final class Mutex<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

enum HLSRoute: Equatable {
    case master
    case videoPlaylist
    case audioPlaylist(track: Int)
    case videoInit
    case videoSegment(Int)
    case audioInit(track: Int)
    case audioSegment(track: Int, index: Int)
    case sdrMaster
    case sdrVideoPlaylist
    case sdrVideoInit
    case sdrVideoSegment(Int)
    case subtitlePlaylist(track: Int)
    case subtitleSegment(track: Int, index: Int)
    case iFramePlaylist
    case iFrameInit
    case iFrameSegment(Int)

    /// master.m3u8, video.m3u8, audio_{t}.m3u8, init_video.mp4, video_{n}.mp4,
    /// audio_{t}_init.mp4, audio_{t}_{n}.mp4, master_sdr.m3u8, video_sdr.m3u8,
    /// init_video_sdr.mp4, video_sdr_{n}.mp4, subtitle_{t}.m3u8, subtitle_{t}_{n}.vtt,
    /// iframe.m3u8, init_iframe.mp4, iframe_{n}.mp4
    init?(fileName: String) {
        switch fileName {
        case "master.m3u8": self = .master
        case "video.m3u8": self = .videoPlaylist
        case "init_video.mp4": self = .videoInit
        case "master_sdr.m3u8": self = .sdrMaster
        case "video_sdr.m3u8": self = .sdrVideoPlaylist
        case "init_video_sdr.mp4": self = .sdrVideoInit
        case "iframe.m3u8": self = .iFramePlaylist
        case "init_iframe.mp4": self = .iFrameInit
        default:
            if let stem = fileName.dropSuffix(".m3u8"), let track = stem.dropPrefix("audio_").flatMap({ Int($0) }) {
                self = .audioPlaylist(track: track)
            } else if let stem = fileName.dropSuffix(".m3u8"), let track = stem.dropPrefix("subtitle_").flatMap({ Int($0) }) {
                self = .subtitlePlaylist(track: track)
            } else if let rest = fileName.dropSuffix(".vtt")?.dropPrefix("subtitle_") {
                let parts = rest.split(separator: "_")
                guard parts.count == 2, let track = Int(parts[0]), let index = Int(parts[1]) else { return nil }
                self = .subtitleSegment(track: track, index: index)
            } else if let stem = fileName.dropSuffix(".mp4") {
                if let index = stem.dropPrefix("iframe_").flatMap({ Int($0) }) {
                    self = .iFrameSegment(index)
                } else if let index = stem.dropPrefix("video_sdr_").flatMap({ Int($0) }) {
                    self = .sdrVideoSegment(index)
                } else if let index = stem.dropPrefix("video_").flatMap({ Int($0) }) {
                    self = .videoSegment(index)
                } else if let rest = stem.dropPrefix("audio_") {
                    let parts = rest.split(separator: "_")
                    guard parts.count == 2, let track = Int(parts[0]) else { return nil }
                    if parts[1] == "init" {
                        self = .audioInit(track: track)
                    } else if let index = Int(parts[1]) {
                        self = .audioSegment(track: track, index: index)
                    } else {
                        return nil
                    }
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
    }
}

private extension String {
    func dropSuffix(_ suffix: String) -> String? {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : nil
    }

    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
