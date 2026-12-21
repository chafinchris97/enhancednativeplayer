import Foundation
import Logging

/// What a reader of the file is for, which decides how its reads are fetched.
enum ReadRole: Sendable, CustomStringConvertible {
    /// The probe and the init builders: headers and indexes, a few jumps each.
    case lookup
    /// The remux runs and the drawn video's decoder, which read on through the file and
    /// hand that reading to the prefetcher.
    case playback
    /// Subtitle reads, which wander behind and around the playhead.
    case subtitles

    var description: String {
        switch self {
        case .lookup: "lookup"
        case .playback: "playback"
        case .subtitles: "subtitles"
        }
    }
}

/// Random access to a remote file, one connection per reader plus a prefetcher.
///
/// The file is read in fixed-size blocks that are shared by every reader of the session:
/// the probe, the video remux, the audio remux and the init builders all demux the same
/// interleaved bytes, so a block fetched for one is a cache hit for the others. Recent
/// blocks stay in memory; older ones spill to disk up to a byte budget, which is what lets
/// the audio remux trail the video remux by a few segments without downloading the file twice.
///
/// Each connection is one request from a position to the end of the file, read only as far
/// ahead as needed and paused, by not reading, once it is. Each reader has its own, so a
/// jump to an index or a subtitle read never waits for another reader's connection to move.
/// Once a playback reader has read on for a few blocks, its connection becomes the
/// prefetcher, which reads further ahead than a reader's own connection does, and the
/// reader reads from the cache. The connection carries on rather than a new one opening:
/// a server slow to answer a new position would make each handover a stall of its own,
/// right after the one a seek already caused. A reader waits on any connection that is about
/// to bring the block it wants, whoever's it is, rather than fetch it twice.
///
/// Lookup and subtitle readers jump more than they read on, so their connections ask for
/// bounded ranges instead, starting at one block after a jump and growing as the reader reads
/// on. Each is kept open once its response is read, and the next range, wherever it is, goes
/// out on the same socket without a new handshake.
///
/// A connection a reader waits on that brings less than `trickleFloor` in `trickleWindow` is
/// replaced by a new one at the same place: a stalled route or an overloaded server node
/// often keeps a connection alive at a trickle while a new one gets full speed.
///
/// A server that answers 429 or 503 gets no new requests until its `Retry-After` has passed,
/// and from then on no more connections at once than it had open, less one. A reader waiting
/// on a block takes the place of a connection nobody waits on when the limit is reached.
///
/// After a redirect, later connections go straight to where it led, back to the file's own
/// URL if that stops working.
final class RemoteFile: @unchecked Sendable {
    let url: URL
    let length: Int64
    let blockSize: Int

    private let headers: [String: String]
    private let directory: URL
    private let logger: Logger
    private let queue: DispatchQueue
    private let diskQueue = DispatchQueue(label: "ENP.source.disk", qos: .utility)
    private let maxDiskBlocks: Int
    private let maxMemoryBlocks = 32
    /// Container header and index blocks (read by `.lookup`) kept pinned in memory so every
    /// seek opens its demuxer without disk or network I/O.
    private let maxPinnedBlocks = 16
    /// How far the prefetcher reads past the furthest block playback asked of it.
    private static let prefetchAhead = 64
    private var prefetchAhead: Int { Self.prefetchAhead }
    /// How far a reader's own connection reads past its furthest block, once the reader
    /// has shown it reads on; right after a jump it reads `firstReadAhead`.
    private let readerAhead = 8
    private let firstReadAhead = 2
    /// A block this close past a connection's position is waited for on it.
    private let reach = 16
    /// The same for a connection from before a seek. What lies between is skipped now, so it
    /// is worth reading through only if that is quicker than a new connection's first byte.
    private let seekReach = 3
    /// Blocks a playback reader reads on its own connection before it becomes the prefetcher.
    private let handOver = 4
    /// A connection paused this long is closed; it opens again when a reader needs it.
    private let idleClose = Duration.seconds(15)
    /// A connection a reader waits on that brings fewer bytes than this in a window is replaced.
    /// Set before the first read; tests shorten the window.
    var trickleWindow = Duration.seconds(20)
    var trickleFloor = 2 << 20
    /// The longest `Retry-After` waited for; a longer one is retried after this.
    private static let maxRetryAfter: TimeInterval = 60
    /// Minimum cooldown after a 429/503 response that carries no `Retry-After` header.
    private static let defaultThrottleCooldown: TimeInterval = 2
    /// How long small-range thumbnail/chapter reads stay paused after a `Connection refused`
    /// so we don't keep hammering a CDN node whose firewall has temporarily blocked the client.
    private static let connectionRefusedSmallRangePause: Duration = .seconds(30)
    /// Minimum spacing between uncached small-range network requests so rapid scrubbing on a
    /// kept-alive socket never bursts a CDN's per-second range-request ceiling.
    private static let smallRangeMinInterval: Duration = .milliseconds(200)
    /// Maximum concurrent small-range network fetches across the whole session (chapter + trickplay).
    private static let maxSmallRangeConcurrent = 1

    private let condition = NSCondition()
    private var pinned: [Int: Data] = [:]
    private var pinnedDisk: Set<Int> = []
    private var memory: [Int: Data] = [:]
    private var memoryOrder: [Int] = []
    /// Blocks written to `memory` whose asynchronous spill to disk is still in flight.
    private var pendingDisk: [Int: Data] = [:]
    private var disk: [Int: UInt64] = [:]
    private var useClock: UInt64 = 0
    private var failures: [Int: Error] = [:]
    private var closed = false
    /// Where connections go: the file's URL, or where it last redirected to.
    private var target: URL
    /// How many connections the server takes at once, once it has throttled; nil until then.
    private var connectionLimit: Int?
    /// No connection opens before this, after the server asked to wait.
    private var holdUntil: ContinuousClock.Instant?
    /// Small-range reads (trickplay/chapters) skip the network until this passes after a hard refusal.
    private var smallRangePausedUntil: ContinuousClock.Instant?
    /// When the last uncached small-range network request started, for gentle pacing.
    private var lastSmallRangeStart: ContinuousClock.Instant?
    /// Active network requests currently in flight across all `SmallRangeFetcher` instances.
    private var activeSmallRangeFetches = 0
    /// Callbacks to close idle keep-alive sockets owned by `SmallRangeFetcher` instances on throttle/close.
    private var smallRangeIdleClosers: [UUID: @Sendable () -> Void] = [:]

    /// One connection and where it reads. Guarded by `condition`.
    fileprivate final class Fetch: @unchecked Sendable {
        var name: String
        var maxAhead: Int
        /// Whether its read-ahead starts small after a move and grows with what's read.
        var ramps: Bool
        /// Whether it asks for bounded ranges on a kept-open socket instead of the rest of the file.
        let bounded: Bool
        var connection: RangeConnection?
        /// A bounded connection whose response was read to its end, kept for the next request.
        var idle: RangeConnection?
        /// The block after the last one its bounded range asked for.
        var requestEnd = 0
        /// When the throughput window opened, while a reader waits on it, and the bytes since.
        var windowStart: ContinuousClock.Instant?
        var windowBytes = 0
        /// Tells the current connection's callbacks from those of one already closed.
        var generation = 0
        /// The block it delivers next, or where it opens if it has no connection.
        var position = 0
        /// The bytes received so far of the block at `position`.
        var partial = Data()
        var connecting = false
        var reading = false
        var backingOff = false
        var attempt = 0
        /// Where it was last moved to, and the furthest block asked of it since; -1 when
        /// nothing has been.
        var runStart = 0
        var demand = -1
        var waiters = 0
        var pausedAt: ContinuousClock.Instant?
        var retired = false
        /// The seek it was opened after; older than `seekEpoch` when a later one left its place.
        var epoch = 0

        init(name: String, maxAhead: Int, ramps: Bool, bounded: Bool = false) {
            self.name = name
            self.maxAhead = maxAhead
            self.ramps = ramps
            self.bounded = bounded
        }
    }

    /// A reader's handle: its role and its own connection.
    final class Reader: @unchecked Sendable {
        let role: ReadRole
        /// Replaced by a new one when its connection becomes the prefetcher.
        fileprivate var fetch: Fetch
        /// Last block returned to this reader, used to distinguish sequential reading from jumps.
        fileprivate var lastBlock = -1

        fileprivate init(role: ReadRole, fetch: Fetch) {
            self.role = role
            self.fetch = fetch
        }
    }

    /// Replaced when a reader's connection becomes the prefetcher.
    private var prefetch: Fetch
    /// Every connection that may be reading: the prefetcher, each reader's, and the one
    /// `open` made to learn the length, which reads the start of the file for the probe.
    private var fetches: [Fetch]
    private var nextReader = 0
    /// How many seeks there have been, and the segment and time of the last one.
    private var seekEpoch = 0
    private var seekSegment: Int?
    private var lastSeekAt: ContinuousClock.Instant?

    private init(url: URL, length: Int64, blockSize: Int, headers: [String: String], directory: URL, diskBudget: Int64, queue: DispatchQueue, logger: Logger) {
        self.url = url
        self.target = url
        self.length = length
        self.blockSize = blockSize
        self.headers = headers
        self.directory = directory
        self.queue = queue
        self.logger = logger
        self.maxDiskBlocks = max(0, Int(diskBudget / Int64(blockSize)))
        prefetch = Fetch(name: "prefetch", maxAhead: Self.prefetchAhead, ramps: false)
        fetches = [prefetch]
    }

    var blockCount: Int {
        guard length > 0, blockSize > 0 else { return 0 }
        let bs = Int64(blockSize)
        let quotient = length / bs
        return Int(length % bs > 0 ? quotient + 1 : quotient)
    }

    /// Opens a connection at the start of the file, which also yields its length.
    /// Retries transient connection errors briefly so re-opening right after a prior session
    /// or a brief upstream hiccup succeeds without failing playback start.
    static func open(url: URL, headers: [String: String], directory: URL, blockSize: Int = 1 << 20, diskBudget: Int64, logger: Logger) async throws -> RemoteFile {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = DispatchQueue(label: "ENP.source")
        let retryDelays: [TimeInterval] = [0.3, 0.8, 1.5]
        var attempt = 0
        while true {
            let connection = RangeConnection(url: url, headers: headers, offset: 0, queue: queue)
            do {
                let head: RangeConnection.Head = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        connection.start { continuation.resume(with: $0) }
                    }
                } onCancel: {
                    connection.cancel()
                }
                let file = RemoteFile(url: url, length: head.total, blockSize: blockSize, headers: headers, directory: directory, diskBudget: diskBudget, queue: queue, logger: logger)
                file.adopt(connection, answeredAt: head.url)
                return file
            } catch {
                connection.cancel()
                let maxAttempts = Self.isConnectionRefused(error) ? 1 : retryDelays.count
                if Task.isCancelled || !Self.isTransientOpenError(error) || attempt >= maxAttempts {
                    throw Self.playerError(error, url: url)
                }
                var delay = Self.isConnectionRefused(error) ? 0.5 : retryDelays[attempt]
                if case RangeConnection.Failure.throttled(_, let retryAfter) = error, let retryAfter {
                    delay = max(delay, min(retryAfter, 5))
                }
                attempt += 1
                logger.warning("Source open attempt \(attempt) failed (\(error)), retrying in \(delay) s")
                try await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded())))
            }
        }
    }

    private static func isTransientOpenError(_ error: Error) -> Bool {
        switch error {
        case RangeConnection.Failure.status(let status):
            return status == 408 || status >= 500
        case RangeConnection.Failure.throttled:
            return true
        case RangeConnection.Failure.closedEarly, RangeConnection.Failure.timedOut, RangeConnection.Failure.connection:
            return true
        case RangeConnection.Failure.notPartial,
             RangeConnection.Failure.unsupportedURL,
             RangeConnection.Failure.tooManyRedirects,
             RangeConnection.Failure.malformed,
             RangeConnection.Failure.cancelled:
            return false
        default:
            return true
        }
    }

    private static func playerError(_ error: Error, url: URL) -> Error {
        switch error {
        case RangeConnection.Failure.notPartial: EnhancedPlayerError.rangeRequestsUnsupported(url)
        case RangeConnection.Failure.status(let status): EnhancedPlayerError.http(status: status, url: url)
        case RangeConnection.Failure.throttled(let status, _): EnhancedPlayerError.http(status: status, url: url)
        case RangeConnection.Failure.cancelled: EnhancedPlayerError.cancelled
        default: EnhancedPlayerError.network(String(describing: error))
        }
    }

    private func adopt(_ connection: RangeConnection, answeredAt answered: URL) {
        condition.lock()
        defer { condition.unlock() }
        noteAnswered(answered)
        let start = Fetch(name: "start", maxAhead: readerAhead, ramps: true)
        start.connection = connection
        start.demand = 0
        fetches.append(start)
        logger.debug("Source connection \(start.name) opened at block 0")
        readNext(start, start.generation)
    }

    /// A handle for one reader, with its own connection. Close it when the reader is done.
    func makeReader(role: ReadRole) -> Reader {
        condition.lock()
        defer { condition.unlock() }
        nextReader += 1
        let fetch = Fetch(name: "\(role) \(nextReader)", maxAhead: readerAhead, ramps: true, bounded: role != .playback)
        let reader = Reader(role: role, fetch: fetch)
        fetches.append(reader.fetch)
        return reader
    }

    func closeReader(_ reader: Reader) {
        condition.lock()
        defer { condition.unlock() }
        retire(reader.fetch)
    }

    fileprivate static func isConnectionRefused(_ error: Error) -> Bool {
        String(describing: error).contains("Connection refused") || String(describing: error).contains("rawValue: 61")
    }

    /// Whether the remote server has throttled this session with 429/503 or refused connections.
    var isThrottled: Bool {
        condition.lock()
        defer { condition.unlock() }
        let now = ContinuousClock.now
        if let paused = smallRangePausedUntil, now < paused { return true }
        return connectionLimit != nil || (holdUntil.map { now < $0 } ?? false)
    }

    /// A lightweight, cache-first small-range fetcher for random-access reads such as trickplay
    /// thumbnails. Reads from the session cache when present; on a miss, issues a bounded
    /// keep-alive range request for only the requested bytes without polluting the playback
    /// block cache or pinning disk blocks.
    func makeSmallRangeFetcher() -> SmallRangeFetcher {
        SmallRangeFetcher(file: self, headers: headers, logger: logger)
    }

    fileprivate func registerSmallRangeIdleCloser(id: UUID, closeIdle: @escaping @Sendable () -> Void) {
        condition.lock()
        let alreadyClosed = closed
        if !alreadyClosed { smallRangeIdleClosers[id] = closeIdle }
        condition.unlock()
        if alreadyClosed { closeIdle() }
    }

    fileprivate func unregisterSmallRangeIdleCloser(id: UUID) {
        condition.lock()
        smallRangeIdleClosers.removeValue(forKey: id)
        condition.unlock()
    }

    /// Waits for a network slot respecting `smallRangePausedUntil`, `holdUntil`, `connectionLimit`
    /// (giving priority to waiting playback readers), `smallRangeMinInterval`, and
    /// `maxSmallRangeConcurrent`, then returns the current target URL and whether throttled.
    fileprivate func acquireSmallRangeSlot(token: CancellationToken) throws -> (url: URL, throttled: Bool) {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if closed || token.isCancelled { throw EnhancedPlayerError.cancelled }
            let now = ContinuousClock.now
            if let paused = smallRangePausedUntil {
                if now < paused {
                    throw EnhancedPlayerError.network("small-range reads paused after server connection refusal")
                }
                smallRangePausedUntil = nil
            }
            if let hold = holdUntil {
                if now < hold {
                    let remaining = hold - now
                    let waitSeconds = min(0.05, max(0.005, Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18))
                    _ = condition.wait(until: Date().addingTimeInterval(waitSeconds))
                    continue
                }
                holdUntil = nil
            }
            if let lastStart = lastSmallRangeStart {
                let nextAllowed = lastStart + Self.smallRangeMinInterval
                if now < nextAllowed {
                    let remaining = nextAllowed - now
                    let waitSeconds = min(0.05, max(0.005, Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18))
                    _ = condition.wait(until: Date().addingTimeInterval(waitSeconds))
                    continue
                }
            }
            let openFetches = fetches.filter { $0.connection != nil }
            let playbackWaiting = fetches.contains { $0.waiters > 0 }
            let allowed: Bool
            if let limit = connectionLimit {
                // Respect the server's connection limit and never steal the only slot from playback.
                let smallRangeCap = (limit == 1 && playbackWaiting) ? 0 : 1
                if activeSmallRangeFetches < smallRangeCap, openFetches.count + activeSmallRangeFetches >= limit,
                   !playbackWaiting, let paused = openFetches.first(where: { $0.waiters == 0 && $0.pausedAt != nil }) {
                    logger.debug("Source connection \(paused.name) closed for a thumbnail read at the server's limit of \(limit)")
                    closeConnection(paused)
                    allowed = true
                } else {
                    allowed = activeSmallRangeFetches < smallRangeCap && (openFetches.count + activeSmallRangeFetches) < limit
                }
            } else {
                // Keep total simultaneous connections modest (<= 4 across playback + thumbnails)
                // so debrid CDNs like TorBox don't trip per-link connection limits before even
                // returning a 429.
                let smallRangeCap = playbackWaiting ? 1 : Self.maxSmallRangeConcurrent
                allowed = activeSmallRangeFetches < smallRangeCap && (openFetches.count + activeSmallRangeFetches) < 4
            }
            if allowed {
                activeSmallRangeFetches += 1
                lastSmallRangeStart = now
                return (target, connectionLimit != nil)
            }
            _ = condition.wait(until: Date().addingTimeInterval(0.05))
        }
    }

    fileprivate func noteSmallRangeConnectionRefused() {
        let idleClosers: [@Sendable () -> Void]
        condition.lock()
        guard !closed else {
            condition.unlock()
            return
        }
        let until = ContinuousClock.now + Self.connectionRefusedSmallRangePause
        let alreadyPaused = smallRangePausedUntil.map { $0 > ContinuousClock.now } ?? false
        smallRangePausedUntil = max(smallRangePausedUntil ?? until, until)
        idleClosers = Array(smallRangeIdleClosers.values)
        condition.broadcast()
        condition.unlock()
        if !alreadyPaused {
            logger.notice("Source refused connection; pausing thumbnail/chapter network reads for \(Self.connectionRefusedSmallRangePause.components.seconds) s")
        }
        for closeIdle in idleClosers { closeIdle() }
    }

    fileprivate func releaseSmallRangeSlot() {
        condition.lock()
        activeSmallRangeFetches = max(0, activeSmallRangeFetches - 1)
        condition.broadcast()
        condition.unlock()
    }

    /// Returns `[offset ..< end]` if every overlapping block is already in memory or on disk.
    /// Does not modify pinned blocks or trigger network I/O.
    fileprivate func cachedRange(offset: Int64, end: Int64, token: CancellationToken) throws -> Data? {
        guard offset >= 0, end > offset, end <= length else { return Data() }
        let firstBlock = Int(offset / Int64(blockSize))
        let lastBlock = Int((end - 1) / Int64(blockSize))
        var out = Data()
        out.reserveCapacity(Int(end - offset))
        for blockIndex in firstBlock...lastBlock {
            condition.lock()
            if closed || token.isCancelled {
                condition.unlock()
                throw EnhancedPlayerError.cancelled
            }
            var blockData = pinned[blockIndex] ?? memory[blockIndex] ?? pendingDisk[blockIndex]
            if blockData == nil, disk[blockIndex] != nil {
                let url = blockURL(blockIndex)
                condition.unlock()
                blockData = try? Data(contentsOf: url)
                condition.lock()
                if closed || token.isCancelled {
                    condition.unlock()
                    throw EnhancedPlayerError.cancelled
                }
            }
            condition.unlock()
            guard let blockData else { return nil }
            let blockStart = Int64(blockIndex) * Int64(blockSize)
            let sliceStart = Int(max(offset, blockStart) - blockStart)
            let sliceEnd = Int(min(end, blockStart + Int64(blockData.count)) - blockStart)
            guard sliceEnd > sliceStart, sliceEnd <= blockData.count else { return nil }
            out.append(blockData[sliceStart..<sliceEnd])
        }
        return out.count == Int(end - offset) ? out : nil
    }

    fileprivate func smallRangeNoteAnswered(_ answered: URL) {
        condition.lock()
        defer { condition.unlock() }
        guard !closed else { return }
        noteAnswered(answered)
    }

    fileprivate func smallRangeResetRedirectIfMatching(_ failedURL: URL, reason: String = "answered 4xx") -> URL? {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, target == failedURL, target != url else { return nil }
        logger.notice("Source redirect target \(reason); going back to the file's URL")
        target = url
        return url
    }

    fileprivate func smallRangeNoteThrottled(status: Int, retryAfter: TimeInterval?) {
        let idleClosers: [@Sendable () -> Void]
        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        idleClosers = noteThrottledLocked(status: status, retryAfter: retryAfter, alreadyCounted: true)
        condition.broadcast()
        condition.unlock()
        for closeIdle in idleClosers { closeIdle() }
    }

    /// Returns block `index`, fetching it if needed. Blocks the calling thread.
    func block(_ index: Int, for reader: Reader, token: CancellationToken) throws -> Data {
        let asked = ContinuousClock.now
        /// Why the block wasn't in memory, for the slow-read log.
        var missed: String?
        var waitingOn: Fetch?
        condition.lock()
        defer {
            waitingOn?.waiters -= 1
            condition.unlock()
        }
        while true {
            if closed || token.isCancelled { throw EnhancedPlayerError.cancelled }
            if let data = pinned[index] ?? memory[index] ?? pendingDisk[index] {
                if memory[index] != nil { touchMemory(index) }
                pinIfLookup(index, data: data, role: reader.role)
                noteReaderProgress(index, reader)
                logIfSlow(index, since: asked, missed)
                return data
            }
            if disk[index] != nil {
                useClock += 1
                disk[index] = useClock
                let url = blockURL(index)
                let reading = ContinuousClock.now
                condition.unlock()
                let data = try? Data(contentsOf: url)
                condition.lock()
                if closed || token.isCancelled { throw EnhancedPlayerError.cancelled }
                if let data {
                    insertMemory(data, for: index)
                    pinIfLookup(index, data: data, role: reader.role)
                    noteReaderProgress(index, reader)
                    logIfSlow(index, since: asked, missed ?? "read from the disk cache in \(Self.ms(ContinuousClock.now - reading))")
                    return data
                }
                disk[index] = nil
            }
            if let error = failures.removeValue(forKey: index) { throw error }

            let fetch: Fetch
            if let bringing = fetches.first(where: { isBringing($0, index) }) {
                fetch = bringing
                fetch.demand = max(fetch.demand, index)
                if missed == nil {
                    missed = "waited on the \(fetch.name) connection \(index - fetch.position) blocks short of it"
                }
            } else {
                fetch = reader.fetch
                if missed == nil {
                    missed = fetch.connection == nil
                        ? "opened the \(fetch.name) connection at it"
                        : "moved the \(fetch.name) connection from block \(fetch.position)"
                }
                move(fetch, to: index, demand: index)
                closeLeftBehind(by: reader)
            }
            if fetch !== waitingOn {
                waitingOn?.waiters -= 1
                if fetch.waiters == 0 { fetch.windowStart = nil }
                fetch.waiters += 1
                waitingOn = fetch
            }
            if fetch === reader.fetch { handOverIfReadingOn(reader) }
            if fetch === prefetch, reader.role == .playback, prefetch.ramps, prefetch.position - prefetch.runStart >= handOver {
                prefetch.ramps = false
            }
            resume(fetch)
            replaceIfTrickling(fetch)
            _ = condition.wait(until: Date().addingTimeInterval(0.2))
        }
    }

    /// A reader waiting this long for a block is logged, with where the block came from.
    static let slowBlock = Duration.milliseconds(50)
    private let slowReads = LogThrottle(interval: .seconds(1))

    private func logIfSlow(_ index: Int, since asked: ContinuousClock.Instant, _ missed: String?) {
        let waited = ContinuousClock.now - asked
        guard waited > Self.slowBlock, let missed else { return }
        slowReads.log(logger, .warning, key: "slow") {
            let open = fetches.filter { $0.connection != nil }.count
            return "Source block \(index) took \(Self.ms(waited)) to read: \(missed); \(open) connections open, \(memory.count) blocks in memory, \(disk.count) on disk"
        }
    }

    private static func ms(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.1f ms", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
    }

    /// Cancels every open and idle network connection immediately without waiting on disk cleanup.
    func closeConnections() {
        let idleClosers: [@Sendable () -> Void]
        condition.lock()
        closed = true
        fetches.forEach(retire)
        fetches.removeAll()
        idleClosers = Array(smallRangeIdleClosers.values)
        smallRangeIdleClosers.removeAll()
        condition.broadcast()
        condition.unlock()
        for closeIdle in idleClosers { closeIdle() }
    }

    func close() {
        closeConnections()
        condition.lock()
        pinned.removeAll()
        pinnedDisk.removeAll()
        memory.removeAll()
        memoryOrder.removeAll()
        pendingDisk.removeAll()
        condition.broadcast()
        condition.unlock()
        let directory = directory
        diskQueue.sync {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Playback moved to another segment: stale connections reading on where it was are
    /// closed, and when `startBlock` is known and not cached, the prefetcher opens there
    /// right away so the network round trip overlaps demuxer setup. Video and audio runs
    /// both call this for the same seek; duplicate calls within a short window are ignored.
    func playbackSeeked(toSegment segment: Int, startBlock: Int? = nil) {
        condition.lock()
        defer { condition.unlock() }
        guard !closed else { return }
        let now = ContinuousClock.now
        if seekSegment == segment, let last = lastSeekAt, now - last < .seconds(2) {
            return
        }
        seekSegment = segment
        lastSeekAt = now
        seekEpoch += 1
        if let startBlock, startBlock >= 0, startBlock < blockCount {
            // Immediately drop old connections that won't serve the new position so they
            // stop sharing bandwidth with the seek.
            for fetch in fetches where !fetch.bounded && fetch.epoch < seekEpoch && fetch.connection != nil {
                if isBringing(fetch, startBlock) { continue }
                logger.debug("Source connection \(fetch.name) at block \(fetch.position) closed: playback seeked")
                closeConnection(fetch)
                fetch.demand = -1
            }
            // Start fetching the seek target immediately while the demuxers open and seek.
            // Ramping keeps rapid scrubbing to a couple of blocks until playback reads on.
            if !isCached(startBlock), !fetches.contains(where: { isBringing($0, startBlock) }) {
                prefetch.ramps = true
                move(prefetch, to: startBlock, demand: startBlock)
            }
        }
        // Readers of runs the seek ended are waiting.
        condition.broadcast()
    }

    // MARK: - Where connections read (condition locked)

    /// Closes the connections playback opened before the last seek, which another place is read from now.
    private func closeLeftBehind(by reader: Reader) {
        guard reader.role == .playback else { return }
        for fetch in fetches where fetch !== reader.fetch && !fetch.bounded && fetch.epoch < seekEpoch && fetch.connection != nil {
            logger.debug("Source connection \(fetch.name) at block \(fetch.position) closed: playback seeked")
            closeConnection(fetch)
            fetch.demand = -1
        }
    }

    private func isCached(_ index: Int) -> Bool {
        pinned[index] != nil || memory[index] != nil || pendingDisk[index] != nil || disk[index] != nil
    }

    /// Pins container header and index blocks read by `.lookup` so seeks never re-fetch them.
    private func pinIfLookup(_ index: Int, data: Data, role: ReadRole) {
        guard role == .lookup else { return }
        pinnedDisk.insert(index)
        if pinned[index] == nil, pinned.count < maxPinnedBlocks {
            pinned[index] = data
        }
    }

    /// Updates sequential-reading tracking and only prefetches ahead for sequential playback
    /// reads, so opening a demuxer at block 0 or reading Cues never opens a speculative
    /// connection at block 7.
    private func noteReaderProgress(_ index: Int, _ reader: Reader) {
        let sequential = reader.lastBlock >= 0 && index == reader.lastBlock + 1
        reader.lastBlock = index
        guard reader.role == .playback, sequential else { return }
        readerReached(index, reader)
    }

    private func ahead(_ fetch: Fetch) -> Int {
        guard fetch.ramps else { return fetch.maxAhead }
        // A bounded range after a jump is the one block asked for, so it is read to its end,
        // and its socket free for the next one, by the time the reader jumps again.
        if fetch.bounded { return min(fetch.maxAhead, fetch.demand - fetch.runStart) }
        return min(fetch.maxAhead, max(firstReadAhead, fetch.demand - fetch.runStart + 1))
    }

    /// Whether the connection should be reading at its position.
    private func wantsMore(_ fetch: Fetch) -> Bool {
        guard !fetch.retired, fetch.demand >= 0, fetch.position < blockCount else { return false }
        return fetch.position <= fetch.demand + ahead(fetch)
    }

    /// Whether a reader wanting `index` should wait on this connection.
    ///
    /// A bounded connection brings only the range it asked for and the block after it, which
    /// its next range carries on from. Further on, a new range on its kept-open socket costs
    /// a round trip, where reading through costs every block between: an MP4 subtitle track's
    /// samples lie a few blocks apart, and read through, each segment would download the
    /// whole stretch of the file it covers.
    private func isBringing(_ fetch: Fetch, _ index: Int) -> Bool {
        guard !fetch.retired, fetch.demand >= 0, index >= fetch.position else { return false }
        if fetch.bounded { return index <= max(fetch.position, fetch.requestEnd) }
        return index <= fetch.position + (fetch.epoch < seekEpoch ? seekReach : reach)
    }

    /// A reader got block `index` from the cache. The next block it lacks, if close, should
    /// be on its way before the reader gets there.
    private func readerReached(_ index: Int, _ reader: Reader) {
        var next = index + 1
        while next < blockCount, next <= index + prefetchAhead, isCached(next) { next += 1 }
        guard next < blockCount, next <= index + prefetchAhead else { return }
        if let bringing = fetches.first(where: { isBringing($0, next) }) {
            bringing.demand = max(bringing.demand, index)
            if bringing === reader.fetch { handOverIfReadingOn(reader) }
            if bringing === prefetch, prefetch.ramps, prefetch.position - prefetch.runStart >= handOver {
                prefetch.ramps = false
            }
            resume(bringing)
        } else if next - index <= readerAhead {
            // About to run out with nothing on the way: its own connection fetches the gap.
            move(reader.fetch, to: next, demand: next)
        }
    }

    /// Once a playback reader has read on for a few blocks on its own connection, that
    /// connection becomes the prefetcher and the reader gets a new one, unopened.
    ///
    /// The prefetcher stays as it is only if it brings the first block past the reader's
    /// connection that isn't cached. Blocks it read earlier may have been evicted since:
    /// after a restart behind the playhead, the reader is inside the stretch the prefetcher
    /// already passed, and a prefetcher left further on would leave the reader's own
    /// connection to fetch it all.
    private func handOverIfReadingOn(_ reader: Reader) {
        let own = reader.fetch
        guard reader.role == .playback, own.connection != nil, own.position - own.runStart >= handOver else { return }
        var missing = own.position + reach
        while missing < blockCount, missing < prefetch.position, isCached(missing) { missing += 1 }
        if missing >= blockCount || isBringing(prefetch, missing) { return }
        logger.debug("Source connection \(own.name) at block \(own.position) becomes the prefetcher")
        retire(prefetch)
        let fresh = Fetch(name: own.name, maxAhead: readerAhead, ramps: true)
        own.name = prefetch.name
        own.maxAhead = prefetchAhead
        own.ramps = false
        prefetch = own
        reader.fetch = fresh
        fetches.append(fresh)
        condition.broadcast()
    }

    private func move(_ fetch: Fetch, to index: Int, demand: Int) {
        if fetch.bounded, fetch.connection != nil, !fetch.connecting, fetch.partial.isEmpty, fetch.position >= fetch.requestEnd {
            // Its range has all arrived, though its end may not have been read: the socket is free.
            park(fetch)
        }
        if fetch.connection != nil, fetch.position != index {
            logger.debug("Source connection \(fetch.name) moved from block \(fetch.position) to \(index)")
        }
        if fetch.position != index || fetch.connection == nil { closeConnection(fetch) }
        fetch.position = index
        fetch.runStart = index
        fetch.demand = demand
        fetch.epoch = seekEpoch
        fetch.attempt = 0
        resume(fetch)
    }

    /// Reads on at the position, opening the connection there if it isn't open.
    private func resume(_ fetch: Fetch) {
        guard !closed, !fetch.backingOff else { return }
        if fetch.connection == nil {
            while fetch.position < blockCount, isCached(fetch.position) { fetch.position += 1 }
            guard wantsMore(fetch), mayOpen(fetch) else { return }
            open(fetch)
        } else if !fetch.connecting, !fetch.reading {
            // A bounded range is read to its end, which frees its socket for the next one.
            if wantsMore(fetch) || fetch.bounded {
                readNext(fetch, fetch.generation)
            } else {
                pause(fetch)
            }
        }
    }

    /// Whether the server's wait and connection limit let the connection open now.
    private func mayOpen(_ fetch: Fetch) -> Bool {
        if let holdUntil {
            guard ContinuousClock.now >= holdUntil else { return false }
            self.holdUntil = nil
        }
        guard let limit = connectionLimit else { return true }
        let open = fetches.filter { $0 !== fetch && $0.connection != nil }
        if open.count + activeSmallRangeFetches < limit { return true }
        guard fetch.waiters > 0, let spare = open.first(where: { $0.waiters == 0 }) else { return false }
        logger.debug("Source connection \(spare.name) closed for \(fetch.name), which a reader waits on, at the server's limit of \(limit)")
        closeConnection(spare)
        return true
    }

    private func open(_ fetch: Fetch) {
        fetch.generation += 1
        let id = fetch.generation
        let offset = Int64(fetch.position) * Int64(blockSize)
        var end: Int64?
        if fetch.bounded {
            let last = min(blockCount - 1, max(fetch.position, fetch.demand + ahead(fetch)))
            end = min(length, Int64(last + 1) * Int64(blockSize))
            fetch.requestEnd = last + 1
        }
        let reusing = fetch.idle
        fetch.idle = nil
        let connection = RangeConnection(url: target, originURL: url, headers: headers, offset: offset, end: end, reusing: reusing, queue: queue)
        fetch.connection = connection
        fetch.connecting = true
        fetch.partial = Data()
        fetch.pausedAt = nil
        logger.debug("Source connection \(fetch.name) opened at block \(fetch.position)")
        connection.start { [weak self, fetch] result in self?.opened(fetch, result, id: id) }
    }

    private func closeConnection(_ fetch: Fetch) {
        let hadConnection = fetch.connection != nil
        fetch.connection?.cancel()
        fetch.connection = nil
        fetch.generation += 1
        fetch.connecting = false
        fetch.reading = false
        fetch.backingOff = false
        fetch.pausedAt = nil
        fetch.partial = Data()
        fetch.windowStart = nil
        if hadConnection { condition.broadcast() }
    }

    /// Keeps a bounded connection whose response was read to its end for the next request.
    private func park(_ fetch: Fetch) {
        let connection = fetch.connection
        fetch.connection = nil
        closeConnection(fetch)
        fetch.idle?.cancel()
        fetch.idle = nil
        guard let connection else { return }
        guard connectionLimit == nil else { return connection.cancel() }
        fetch.idle = connection
        queue.asyncAfter(deadline: .now() + .seconds(Int(idleClose.components.seconds))) { [weak self, fetch, connection] in
            guard let self else { return }
            self.condition.lock()
            defer { self.condition.unlock() }
            guard fetch.idle === connection else { return }
            fetch.idle = nil
            connection.cancel()
        }
    }

    /// Replaces the connection a reader waits on if it has brought too little for a while.
    private func replaceIfTrickling(_ fetch: Fetch) {
        guard fetch.connection != nil, !fetch.connecting, !fetch.backingOff else {
            fetch.windowStart = nil
            return
        }
        let now = ContinuousClock.now
        guard let start = fetch.windowStart else {
            fetch.windowStart = now
            fetch.windowBytes = 0
            return
        }
        guard now - start >= trickleWindow else { return }
        let bytes = fetch.windowBytes
        fetch.windowStart = now
        fetch.windowBytes = 0
        guard bytes < trickleFloor else { return }
        logger.warning("Source connection \(fetch.name) at block \(fetch.position) brought \(bytes >> 10) KB in \(Self.ms(trickleWindow)) while a reader waited; replaced by a new one")
        closeConnection(fetch)
        resume(fetch)
    }

    private func retire(_ fetch: Fetch) {
        closeConnection(fetch)
        fetch.idle?.cancel()
        fetch.idle = nil
        fetch.retired = true
        fetches.removeAll { $0 === fetch }
    }

    private func readNext(_ fetch: Fetch, _ id: Int) {
        guard let connection = fetch.connection, id == fetch.generation, !fetch.reading else { return }
        fetch.reading = true
        fetch.pausedAt = nil
        connection.read { [weak self, fetch] result in self?.received(fetch, result, id: id) }
    }

    /// Far enough ahead: stop reading, and close the connection if it stays that way.
    private func pause(_ fetch: Fetch) {
        fetch.windowStart = nil
        guard fetch.pausedAt == nil else { return }
        let now = ContinuousClock.now
        fetch.pausedAt = now
        let id = fetch.generation
        queue.asyncAfter(deadline: .now() + .seconds(Int(idleClose.components.seconds))) { [weak self, fetch] in
            guard let self else { return }
            self.condition.lock()
            defer { self.condition.unlock() }
            guard id == fetch.generation, fetch.pausedAt == now, fetch.connection != nil else { return }
            self.logger.debug("Source connection \(fetch.name) idle at block \(fetch.position), closed")
            self.closeConnection(fetch)
        }
    }

    /// After a redirect, connections go straight to where it led.
    private func noteAnswered(_ answered: URL) {
        guard answered != target else { return }
        logger.debug("Source answered at \(answered.host ?? "another host") after a redirect; connections go there")
        target = answered
    }

    // MARK: - Connection callbacks (on the queue)

    private func opened(_ fetch: Fetch, _ result: Result<RangeConnection.Head, Error>, id: Int) {
        condition.lock()
        defer { condition.unlock() }
        guard id == fetch.generation, !closed else { return }
        fetch.connecting = false
        switch result {
        case .success(let head):
            if head.total != length {
                logger.warning("Source length changed from \(length) to \(head.total) bytes")
            }
            noteAnswered(head.url)
            resume(fetch)
        case .failure(let error):
            failed(fetch, error)
        }
    }

    private func received(_ fetch: Fetch, _ result: Result<Data?, Error>, id: Int) {
        condition.lock()
        defer { condition.unlock() }
        guard id == fetch.generation, !closed else { return }
        fetch.reading = false
        switch result {
        case .success(let data?):
            fetch.attempt = 0
            fetch.windowBytes += data.count
            take(data, into: fetch)
            condition.broadcast()
            if !fetch.bounded, fetch.connection != nil, fetch.partial.isEmpty, fetch.position < blockCount, isCached(fetch.position) {
                // It reached blocks another connection brought: read on past them, not through them.
                // A bounded range is short and reads on to its end instead, which keeps its socket.
                closeConnection(fetch)
                resume(fetch)
            } else {
                resume(fetch)
            }
        case .success(nil) where fetch.bounded:
            // The range was read to its end; the next one goes out on the same socket.
            park(fetch)
            resume(fetch)
        case .success(nil):
            if fetch.position < blockCount {
                failed(fetch, RangeConnection.Failure.closedEarly)
            } else {
                closeConnection(fetch)
            }
        case .failure(let error):
            failed(fetch, error)
        }
    }

    /// Splits received bytes into blocks. Each byte is copied once, into the block it
    /// belongs to: re-copying what's left of the data after every block would cost a copy
    /// of the remainder per block.
    private func take(_ data: Data, into fetch: Fetch) {
        var offset = data.startIndex
        while fetch.position < blockCount, offset < data.endIndex {
            let size = blockLength(fetch.position)
            let count = min(size - fetch.partial.count, data.endIndex - offset)
            if fetch.partial.isEmpty, count == size {
                store(data.subdata(in: offset..<offset + count), for: fetch.position)
            } else {
                if fetch.partial.isEmpty { fetch.partial.reserveCapacity(size) }
                fetch.partial.append(data[offset..<offset + count])
                guard fetch.partial.count == size else { break }
                store(fetch.partial, for: fetch.position)
                fetch.partial = Data()
            }
            offset += count
            fetch.position += 1
        }
    }

    private func failed(_ fetch: Fetch, _ error: Error) {
        closeConnection(fetch)
        let reason = String(describing: error)
        guard fetch.waiters > 0 || wantsMore(fetch) else {
            // It had read far enough ahead and nobody waits on it: a server drops a
            // response it can't send for a while. Opened again when a reader needs it.
            logger.debug("Source connection \(fetch.name) at block \(fetch.position) closed (\(reason)), idle")
            return
        }
        // Where a redirect led may stop working, as signed links expire or an edge node drops
        // connections: go back to the file's URL.
        if target != url {
            if case RangeConnection.Failure.status(let status) = error, (400..<500).contains(status) {
                logger.notice("Source redirect target answered HTTP \(status); going back to the file's URL")
                target = url
                resume(fetch)
                return
            }
            if fetch.attempt >= 1 {
                logger.notice("Source redirect target failed (\(reason)); going back to the file's URL")
                target = url
            }
        }
        // A client error won't clear up by retrying; anything else (a slow or briefly
        // unreachable server, a timeout, a 5xx) is retried for as long as it's wanted.
        let permanent: Bool
        switch error {
        case RangeConnection.Failure.status(let status): permanent = (400..<500).contains(status) && status != 408 && status != 429
        case RangeConnection.Failure.notPartial, RangeConnection.Failure.unsupportedURL, RangeConnection.Failure.tooManyRedirects: permanent = true
        default: permanent = false
        }
        if permanent, fetch.attempt >= 3 {
            logger.error("Source block \(fetch.position) failed after \(fetch.attempt + 1) attempts: \(reason)")
            failures[fetch.position] = Self.playerError(error, url: url)
            condition.broadcast()
            return
        }
        var delay = min(0.5 * Double(1 << min(fetch.attempt, 4)), 8)
        var idleClosers: [@Sendable () -> Void] = []
        if case RangeConnection.Failure.throttled(let status, let retryAfter) = error {
            idleClosers = noteThrottledLocked(status: status, retryAfter: retryAfter, alreadyCounted: false)
            let wait = min(retryAfter ?? Self.defaultThrottleCooldown, Self.maxRetryAfter)
            delay = max(delay, wait)
        } else if Self.isConnectionRefused(error) {
            let until = ContinuousClock.now + Self.connectionRefusedSmallRangePause
            smallRangePausedUntil = max(smallRangePausedUntil ?? until, until)
            idleClosers = Array(smallRangeIdleClosers.values)
        }
        fetch.attempt += 1
        fetch.backingOff = true
        let id = fetch.generation
        logger.warning("Source connection \(fetch.name) at block \(fetch.position) attempt \(fetch.attempt) failed (\(reason)), retrying in \(delay) s")
        if !idleClosers.isEmpty {
            let closers = idleClosers
            queue.async { for closeIdle in closers { closeIdle() } }
        }
        queue.asyncAfter(deadline: .now() + delay) { [weak self, fetch] in
            guard let self else { return }
            self.condition.lock()
            defer { self.condition.unlock() }
            guard id == fetch.generation else { return }
            fetch.backingOff = false
            self.resume(fetch)
        }
    }

    /// The server asked for fewer or later requests: nothing opens before its `Retry-After`
    /// (or a short default cooldown when omitted), and never more connections at once than were
    /// open when it asked, less one. Returns small-range idle-socket closers to run unlocked.
    private func noteThrottledLocked(status: Int, retryAfter: TimeInterval?, alreadyCounted: Bool) -> [@Sendable () -> Void] {
        let wait = min(retryAfter ?? Self.defaultThrottleCooldown, Self.maxRetryAfter)
        let until = ContinuousClock.now + .milliseconds(Int((wait * 1000).rounded()))
        holdUntil = max(holdUntil ?? until, until)
        // Count every open playback/subtitle fetch plus in-flight small-range fetches.
        let open = fetches.filter { $0.connection != nil }.count + activeSmallRangeFetches + (alreadyCounted ? 0 : 1)
        let limit = max(1, open - 1)
        if limit < connectionLimit ?? .max {
            connectionLimit = limit
            logger.notice("Source server answered HTTP \(status) with \(open) connections open; at most \(limit) from now on")
        }
        for fetch in fetches {
            fetch.idle?.cancel()
            fetch.idle = nil
        }
        return Array(smallRangeIdleClosers.values)
    }

    // MARK: - Cache (condition locked)

    private func blockLength(_ index: Int) -> Int {
        Int(min(Int64(blockSize), length - Int64(index) * Int64(blockSize)))
    }

    private func store(_ data: Data, for index: Int) {
        guard !isCached(index) else { return }
        insertMemory(data, for: index)
        guard maxDiskBlocks > 0 else { return }
        pendingDisk[index] = data
        let url = blockURL(index)
        diskQueue.async { [weak self] in
            let wrote = (try? data.write(to: url)) != nil
            guard let self else { return }
            self.condition.lock()
            self.pendingDisk[index] = nil
            var victims: [URL] = []
            if !self.closed, wrote {
                self.useClock += 1
                self.disk[index] = self.useClock
                victims = self.takeDiskEvictionVictims()
            }
            self.condition.unlock()
            for victim in victims {
                try? FileManager.default.removeItem(at: victim)
            }
        }
    }

    private func insertMemory(_ data: Data, for index: Int) {
        memory[index] = data
        touchMemory(index)
        while memoryOrder.count > maxMemoryBlocks {
            memory[memoryOrder.removeFirst()] = nil
        }
    }

    private func touchMemory(_ index: Int) {
        if let position = memoryOrder.lastIndex(of: index) { memoryOrder.remove(at: position) }
        memoryOrder.append(index)
    }

    private func takeDiskEvictionVictims() -> [URL] {
        guard disk.count > maxDiskBlocks else { return [] }
        let excess = disk.count - maxDiskBlocks
        // Prefer evicting non-pinned blocks so container headers and Cues stay cached.
        let unpinned = disk.filter { !pinnedDisk.contains($0.key) }.sorted { $0.value < $1.value }
        let chosen = unpinned.prefix(excess)
        var urls: [URL] = []
        urls.reserveCapacity(chosen.count)
        for (index, _) in chosen {
            disk[index] = nil
            urls.append(blockURL(index))
        }
        return urls
    }

    private func blockURL(_ index: Int) -> URL {
        directory.appendingPathComponent("\(index).block")
    }
}

/// One reader's position in a `RemoteFile`, the opaque behind a custom `AVIOContext`.
/// Its connection closes with it.
final class RemoteCursor {
    let file: RemoteFile
    let token: CancellationToken
    private let reader: RemoteFile.Reader
    private(set) var position: Int64 = 0
    private var currentIndex = -1
    private var current = Data()

    init(file: RemoteFile, token: CancellationToken, role: ReadRole) {
        self.file = file
        self.token = token
        reader = file.makeReader(role: role)
    }

    deinit { file.closeReader(reader) }

    /// Fills `buffer`, returning bytes read, `AVERROR_EOF`, or a negative error.
    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int32 {
        if token.isCancelled { return FF.errorExit }
        if position >= file.length { return FF.errorEOF }
        let index = Int(position / Int64(file.blockSize))
        do {
            if index != currentIndex {
                current = try file.block(index, for: reader, token: token)
                currentIndex = index
            }
        } catch EnhancedPlayerError.cancelled {
            return FF.errorExit
        } catch {
            return -EIO
        }
        let offset = Int(position - Int64(index) * Int64(file.blockSize))
        let count = min(capacity, current.count - offset)
        guard count > 0 else { return FF.errorEOF }
        current.withUnsafeBytes { raw in
            buffer.update(from: raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count)
        }
        position += Int64(count)
        return Int32(count)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        let mode = whence & ~FF.seekForce
        if mode == FF.seekSize { return file.length }
        let target: Int64
        switch mode {
        case SEEK_SET:
            target = offset
        case SEEK_CUR:
            let (sum, overflow) = position.addingReportingOverflow(offset)
            guard !overflow else { return -1 }
            target = sum
        case SEEK_END:
            let (sum, overflow) = file.length.addingReportingOverflow(offset)
            guard !overflow else { return -1 }
            target = sum
        default:
            return -1
        }
        guard target >= 0 else { return -1 }
        position = target
        return target
    }
}

/// Fetches exact small byte ranges from a `RemoteFile`, checking the shared block cache first
/// and otherwise reusing a single keep-alive HTTP socket. Coordinated with `RemoteFile`'s
/// connection budget and throttle state. Not thread-safe across concurrent `read` calls on the
/// same instance (one fetcher per worker), though `close()` is thread-safe.
final class SmallRangeFetcher: @unchecked Sendable {
    private static let idleCloseSeconds = 10
    /// Short timeout for small random-access thumbnail reads so a silently dropped keep-alive
    /// socket fails over to a fresh socket instead of freezing scrubbing for 30 s.
    private static let requestTimeout: TimeInterval = 5

    private let id = UUID()
    private let file: RemoteFile
    private let headers: [String: String]
    private let logger: Logger
    private let errorLogThrottle = LogThrottle(interval: .seconds(5))
    private let queue = DispatchQueue(label: "ENP.source.smallRange")
    private let lock = NSLock()
    private var idle: RangeConnection?
    private var active: RangeConnection?
    private var closed = false

    fileprivate init(file: RemoteFile, headers: [String: String], logger: Logger) {
        self.file = file
        self.headers = headers
        self.logger = logger
        file.registerSmallRangeIdleCloser(id: id) { [weak self] in
            self?.cancelIdle()
        }
    }

    deinit {
        close()
    }

    var fileLength: Int64 { file.length }

    private func cancelIdle() {
        let toCancel: RangeConnection? = lock.withLock {
            defer { idle = nil }
            return idle
        }
        toCancel?.cancel()
    }

    func close() {
        file.unregisterSmallRangeIdleCloser(id: id)
        let (toCancelActive, toCancelIdle): (RangeConnection?, RangeConnection?) = lock.withLock {
            closed = true
            defer { active = nil; idle = nil }
            return (active, idle)
        }
        toCancelActive?.cancel()
        toCancelIdle?.cancel()
    }

    /// Reads `[offset ..< min(end, file.length)]`. Checks `RemoteFile`'s RAM and disk cache
    /// first; on a miss, fetches only that exact range over a reused keep-alive connection.
    func read(offset: Int64, end: Int64, token: CancellationToken) throws -> Data {
        let clampedEnd = min(end, file.length)
        guard offset >= 0, clampedEnd > offset else { return Data() }
        if lock.withLock({ closed }) || token.isCancelled { throw EnhancedPlayerError.cancelled }

        if let cached = try file.cachedRange(offset: offset, end: clampedEnd, token: token) {
            return cached
        }

        var attempt = 0
        while true {
            let (target, throttled) = try file.acquireSmallRangeSlot(token: token)
            var slotReleased = false
            func releaseSlotIfNeeded() {
                guard !slotReleased else { return }
                slotReleased = true
                file.releaseSmallRangeSlot()
            }
            defer { releaseSlotIfNeeded() }

            do {
                return try fetchOnce(url: target, offset: offset, end: clampedEnd, keepIdle: !throttled, token: token)
            } catch EnhancedPlayerError.cancelled {
                throw EnhancedPlayerError.cancelled
            } catch let error as RangeConnection.Failure {
                if case .cancelled = error { throw EnhancedPlayerError.cancelled }
                if case .status(let status) = error, (400..<500).contains(status),
                   file.smallRangeResetRedirectIfMatching(target, reason: "answered HTTP \(status)") != nil, attempt == 0 {
                    releaseSlotIfNeeded()
                    attempt += 1
                    continue
                }
                if case .throttled(let status, let retryAfter) = error {
                    file.smallRangeNoteThrottled(status: status, retryAfter: retryAfter)
                    releaseSlotIfNeeded()
                    if attempt < 1, (retryAfter ?? 2) <= 3, !token.isCancelled, !lock.withLock({ closed }) {
                        attempt += 1
                        continue
                    }
                    errorLogThrottle.log(logger, .warning, key: "smallRange:\(status)") {
                        "Small-range read at \(offset) failed: \(error)"
                    }
                    throw EnhancedPlayerError.http(status: status, url: target)
                }
                releaseSlotIfNeeded()
                if RemoteFile.isConnectionRefused(error) {
                    file.noteSmallRangeConnectionRefused()
                    errorLogThrottle.log(logger, .warning, key: "smallRange:refused") {
                        "Small-range read at \(offset) failed: \(error)"
                    }
                    throw Self.mapError(error, url: target)
                }
                if attempt < 2, isTransient(error), !token.isCancelled, !lock.withLock({ closed }) {
                    if attempt == 1 {
                        _ = file.smallRangeResetRedirectIfMatching(target, reason: "failed (\(error))")
                    }
                    attempt += 1
                    try sleepInterruptible(seconds: 0.25 * Double(attempt), token: token)
                    continue
                }
                errorLogThrottle.log(logger, .warning, key: "smallRange:failure") {
                    "Small-range read at \(offset) failed: \(error)"
                }
                throw Self.mapError(error, url: target)
            } catch {
                releaseSlotIfNeeded()
                if lock.withLock({ closed }) || token.isCancelled { throw EnhancedPlayerError.cancelled }
                if RemoteFile.isConnectionRefused(error) {
                    file.noteSmallRangeConnectionRefused()
                    errorLogThrottle.log(logger, .warning, key: "smallRange:refused") {
                        "Small-range read at \(offset) failed: \(error)"
                    }
                    throw EnhancedPlayerError.network(String(describing: error))
                }
                if attempt < 2 {
                    if attempt == 1 {
                        _ = file.smallRangeResetRedirectIfMatching(target, reason: "failed (\(error))")
                    }
                    attempt += 1
                    try sleepInterruptible(seconds: 0.25 * Double(attempt), token: token)
                    continue
                }
                errorLogThrottle.log(logger, .warning, key: "smallRange:network") {
                    "Small-range read at \(offset) failed: \(error)"
                }
                throw EnhancedPlayerError.network(String(describing: error))
            }
        }
    }

    private func sleepInterruptible(seconds: TimeInterval, token: CancellationToken) throws {
        let deadline = ContinuousClock.now + .milliseconds(Int((seconds * 1000).rounded()))
        while ContinuousClock.now < deadline {
            if lock.withLock({ closed }) || token.isCancelled { throw EnhancedPlayerError.cancelled }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func fetchOnce(url: URL, offset: Int64, end: Int64, keepIdle: Bool, token: CancellationToken) throws -> Data {
        let reused: RangeConnection? = lock.withLock {
            guard !closed else { return nil }
            defer { idle = nil }
            return idle
        }
        if lock.withLock({ closed }) || token.isCancelled {
            reused?.cancel()
            throw EnhancedPlayerError.cancelled
        }

        let connection = RangeConnection(url: url, originURL: file.url, headers: headers, offset: offset, end: end, reusing: reused, timeout: Self.requestTimeout, queue: queue)
        let installed: Bool = lock.withLock {
            guard !closed else { return false }
            active = connection
            return true
        }
        guard installed else {
            connection.cancel()
            throw EnhancedPlayerError.cancelled
        }
        defer {
            lock.withLock {
                if active === connection { active = nil }
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = Mutex<Result<Data, Error>>(.failure(RangeConnection.Failure.cancelled))
        let expected = Int(end - offset)
        let bufferBox = Mutex(Data())
        bufferBox.withLock { $0.reserveCapacity(expected) }

        @Sendable func readLoop() {
            connection.read { result in
                switch result {
                case .success(let chunk?):
                    let exceeded: Bool = bufferBox.withLock { buf in
                        if buf.count + chunk.count > expected { return true }
                        buf.append(chunk)
                        return false
                    }
                    if exceeded {
                        resultBox.withLock { $0 = .failure(RangeConnection.Failure.malformed("range body exceeded requested length")) }
                        connection.cancel()
                        semaphore.signal()
                        return
                    }
                    readLoop()
                case .success(nil):
                    let data = bufferBox.withLock { $0 }
                    resultBox.withLock { $0 = .success(data) }
                    semaphore.signal()
                case .failure(let error):
                    resultBox.withLock { $0 = .failure(error) }
                    semaphore.signal()
                }
            }
        }

        connection.start { [file] headResult in
            switch headResult {
            case .success(let head):
                file.smallRangeNoteAnswered(head.url)
                readLoop()
            case .failure(let error):
                resultBox.withLock { $0 = .failure(error) }
                semaphore.signal()
            }
        }

        while semaphore.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            if lock.withLock({ closed }) || token.isCancelled {
                connection.cancel()
                _ = semaphore.wait(timeout: .now() + .seconds(1))
                throw EnhancedPlayerError.cancelled
            }
        }

        let result = resultBox.withLock { $0 }
        switch result {
        case .success(let data):
            if keepIdle {
                park(connection)
            } else {
                connection.cancel()
            }
            return data
        case .failure(let error):
            connection.cancel()
            throw error
        }
    }

    private func park(_ connection: RangeConnection) {
        let shouldPark: Bool = lock.withLock {
            guard !closed else { return false }
            idle?.cancel()
            idle = connection
            return true
        }
        guard shouldPark else { return connection.cancel() }
        queue.asyncAfter(deadline: .now() + .seconds(Self.idleCloseSeconds)) { [weak self, connection] in
            guard let self else { return }
            let dropped: Bool = self.lock.withLock {
                guard self.idle === connection else { return false }
                self.idle = nil
                return true
            }
            if dropped { connection.cancel() }
        }
    }

    private func isTransient(_ error: RangeConnection.Failure) -> Bool {
        switch error {
        case .closedEarly, .timedOut, .connection: return true
        case .status(let code): return code == 408 || code >= 500
        default: return false
        }
    }

    private static func mapError(_ error: RangeConnection.Failure, url: URL) -> Error {
        switch error {
        case .notPartial: EnhancedPlayerError.rangeRequestsUnsupported(url)
        case .status(let status): EnhancedPlayerError.http(status: status, url: url)
        case .throttled(let status, _): EnhancedPlayerError.http(status: status, url: url)
        case .cancelled: EnhancedPlayerError.cancelled
        default: EnhancedPlayerError.network(String(describing: error))
        }
    }
}
