import CoreVideo
import EPLibavcodec
import EPLibavformat
import EPLibavutil
import Foundation
import Logging

/// Maps a file's video keyframes onto a coarse trickplay grid (2 s for clips ≤ 1 min, 5 s up to
/// 5 min, 10 s for longer videos — matching standard sprite-sheet spacing), snapping each grid
/// point to the nearest keyframe at or before it and deduplicating identical keyframes.
struct TrickplaySlotGrid: Sendable {
    struct Slot: Sendable, Equatable {
        let index: Int
        let keyframeIndex: Int
        let indexTimestamp: Int64
        /// Presentation time on the file's timeline, in seconds.
        let presentationSeconds: Double
        /// Byte offset of the keyframe or cluster in the file, -1 when unknown.
        let position: Int64
        /// Exact compressed sample byte size when the container index provides it (MP4 `stsz`), 0 otherwise.
        let size: Int32
    }

    let slots: [Slot]
    let targetInterval: Double
    private let timestampToSlot: [Int64: Int]

    /// Target spacing between distinct trickplay thumbnails: 2 s (≤ 1 min), 5 s (≤ 5 min), 10 s (> 5 min).
    static func defaultInterval(forDuration duration: Double) -> Double {
        if duration <= 60 { return 2.0 }
        if duration <= 300 { return 5.0 }
        return 10.0
    }

    init(keyframes: KeyframeIndex, duration: Double, originSeconds: Double, targetInterval: Double? = nil) {
        let interval = max(0.5, targetInterval ?? Self.defaultInterval(forDuration: duration))
        self.targetInterval = interval
        let shift = keyframes.usesDecodeTimestamps ? keyframes.presentationOffset : 0
        let tb = keyframes.timeBase
        let count = keyframes.timestamps.count
        guard count > 0 else {
            self.slots = []
            self.timestampToSlot = [:]
            return
        }

        let presSeconds: [Double] = (0..<count).map { i in
            let (ts, overflow) = keyframes.timestamps[i].addingReportingOverflow(shift)
            return tb.seconds(overflow ? keyframes.timestamps[i] : ts)
        }
        let startSeconds = presSeconds[0]
        let endSeconds = max(startSeconds, originSeconds + duration)

        var chosenKeyframeIndices: [Int] = [0]
        var nextTarget = startSeconds + interval
        var cursor = 0
        while cursor + 1 < count, nextTarget <= endSeconds + 0.001 {
            while cursor + 1 < count, presSeconds[cursor + 1] <= nextTarget + 0.001 {
                cursor += 1
            }
            if cursor != chosenKeyframeIndices.last {
                chosenKeyframeIndices.append(cursor)
            }
            if cursor + 1 < count, presSeconds[cursor + 1] > nextTarget + interval {
                // Jump over empty multi-interval gaps instead of stepping linearly.
                nextTarget = presSeconds[cursor + 1]
            } else {
                nextTarget += interval
            }
        }
        // Include the last keyframe if it lies meaningfully past the last chosen slot.
        if let lastChosen = chosenKeyframeIndices.last, lastChosen < count - 1,
           presSeconds[count - 1] - presSeconds[lastChosen] >= interval * 0.5 {
            chosenKeyframeIndices.append(count - 1)
        }

        var slots: [Slot] = []
        slots.reserveCapacity(chosenKeyframeIndices.count)
        var byTimestamp: [Int64: Int] = [:]
        byTimestamp.reserveCapacity(chosenKeyframeIndices.count)

        for (slotIndex, kf) in chosenKeyframeIndices.enumerated() {
            let ts = keyframes.timestamps[kf]
            let pos = kf < keyframes.positions.count ? keyframes.positions[kf] : -1
            let size = kf < keyframes.sizes.count ? keyframes.sizes[kf] : 0
            slots.append(Slot(
                index: slotIndex,
                keyframeIndex: kf,
                indexTimestamp: ts,
                presentationSeconds: presSeconds[kf],
                position: pos,
                size: size
            ))
            byTimestamp[ts] = slotIndex
        }
        self.slots = slots
        self.timestampToSlot = byTimestamp
    }

    var count: Int { slots.count }

    /// The slot showing at `seconds` on the file's timeline (the last slot at or before it).
    func slot(atFileSeconds seconds: Double) -> Slot {
        var low = 0
        var high = slots.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if slots[mid].presentationSeconds <= seconds + 0.000_5 {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return slots[low]
    }

    /// O(1) lookup from a container keyframe timestamp (`pts` in Matroska, `dts` in MP4) to its slot.
    func slotIndex(forIndexTimestamp timestamp: Int64) -> Int? {
        timestampToSlot[timestamp]
    }

    /// Matches a decoded keyframe presentation time (file timeline seconds) to its slot within `tolerance`.
    func slotIndex(nearFileSeconds seconds: Double, tolerance: Double = 0.5) -> Int? {
        guard !slots.isEmpty else { return nil }
        var low = 0
        var high = slots.count - 1
        while low < high {
            let mid = (low + high) / 2
            if slots[mid].presentationSeconds < seconds { low = mid + 1 } else { high = mid }
        }
        var bestIndex = low
        var bestDistance = abs(slots[low].presentationSeconds - seconds)
        if low > 0 {
            let prevDistance = abs(slots[low - 1].presentationSeconds - seconds)
            if prevDistance < bestDistance {
                bestIndex = low - 1
                bestDistance = prevDistance
            }
        }
        return bestDistance <= tolerance ? bestIndex : nil
    }
}

/// On-the-fly Motion JPEG I-frame rendition generated from the stream's own keyframes whenever
/// sprite-sheet trickplay was not supplied.
///
/// Keyframes are decoded on demand with one shared hardware VideoToolbox session (H.264, HEVC,
/// HW AV1) and FFmpeg fallback (software-rendered codecs), downscaled and HDR→SDR tone-mapped on
/// the GPU into `320×180` SDR JPEGs (~8–15 KB each) and cached in a bounded 16 MB LRU. Up to 4
/// parallel network workers check `RemoteFile`'s cache first and otherwise fetch small bounded
/// byte ranges (exact sample size in MP4, adaptive cluster window in Matroska) over keep-alive
/// sockets. Scrub requests are coalesced per slot, scheduled LIFO with immediate cancellation of
/// stale prefetches, backed by directional lookahead, passive playback harvesting, and a gentle
/// coarse anchor pre-warm.
final class GeneratedTrickplayRendition: IFrameRendition, Sendable {
    /// Maximum thumbnail bounding box: 320×180 for 16:9 (~8–15 KB JPEG, ~230 KB decoded in AVPlayer).
    static let maxWidth = 320
    static let maxHeight = 180
    /// Upper bound on in-memory cached JPEGs for the session (~1,000–2,000 stills).
    static let maxCacheBytes = 16 << 20
    /// Single network fetch worker on one persistent keep-alive socket so scrubbing never
    /// bursts parallel connections or trips strict CDN rate limits (e.g. TorBox).
    static let maxWorkers = 1
    /// Maximum evenly-spaced coarse anchor thumbnails gently pre-warmed while playback is idle.
    static let coarseAnchorCount = 24
    /// Delay after `iframe.m3u8` before starting gentle coarse pre-warming so startup/chapters run first.
    static let prewarmDelaySeconds: Double = 5

    let width: Int
    let height: Int
    let codecs = "mjpg"
    let videoRange: VideoRange = .sdr
    let duration: Double
    let originSeconds: Double
    let startTime: UInt64
    let initSegment: Data
    let grid: TrickplaySlotGrid

    private let store: GeneratedThumbnailStore
    private let prewarmTask = Mutex<Task<Void, Never>?>(nil)

    /// Nil when the file's video cannot be decoded to SDR JPEGs (e.g. Dolby Vision profile 5
    /// or unsupported codec) or has no keyframes.
    init?(
        context: RemuxContext,
        sharedDecoder: SharedThumbnailDecoder? = nil,
        maxCacheBytes: Int = GeneratedTrickplayRendition.maxCacheBytes,
        logger: Logger
    ) {
        let video = context.media.video
        guard KeyframeThumbnailDecoder.canDecode(video), !context.media.keyframes.timestamps.isEmpty else {
            return nil
        }
        guard let decoder = sharedDecoder ?? SharedThumbnailDecoder(video: video, logger: logger) else {
            return nil
        }
        let duration = context.plan.segments.reduce(0) { $0 + $1.duration }
        let originSeconds = Double(context.originTicks) / 10_000_000
        let grid = TrickplaySlotGrid(keyframes: context.media.keyframes, duration: duration, originSeconds: originSeconds)
        guard !grid.slots.isEmpty else { return nil }

        let size = KeyframeThumbnailDecoder.targetSize(
            width: video.width,
            height: video.height,
            sampleAspect: video.sampleAspect,
            maxWidth: Self.maxWidth,
            maxHeight: Self.maxHeight
        )
        self.width = size.width
        self.height = size.height
        self.duration = duration
        self.originSeconds = originSeconds
        self.startTime = UInt64(Timeline.leadInMicroseconds / 1000)
        self.initSegment = MotionJPEGFragments.initSegment(width: size.width, height: size.height)
        self.grid = grid
        self.store = GeneratedThumbnailStore(
            file: context.file,
            media: context.media,
            grid: grid,
            targetSize: size,
            decoder: decoder,
            ownsDecoder: sharedDecoder == nil,
            maxCacheBytes: maxCacheBytes,
            maxWorkers: Self.maxWorkers,
            token: context.token,
            logger: logger
        )
        logger.info("On-the-fly trickplay: \(grid.count) slots of \(size.width)x\(size.height) (~every \(Int(grid.targetInterval)) s) from \(context.media.keyframes.timestamps.count) keyframes")
    }

    var entryCount: Int {
        max(1, Int((duration - 0.000_5).rounded(.up)))
    }

    func entryDuration(_ index: Int) -> Double {
        min(1, duration - Double(index))
    }

    var bandwidth: Int {
        (TrickplayRendition.maxStillBytes + 512) * 8
    }

    var averageBandwidth: Int {
        14 * 1024 * 8
    }

    func initSegmentData() async throws -> Data { initSegment }

    /// No-op: avoid unsolicited background range scans across the file that can trip CDN
    /// burst/rate limits; thumbnails populate via passive playback harvesting and on-demand scrubbing.
    func prefetch(fromPlaylistSeconds seconds: Double) {}

    func stop() {
        prewarmTask.withLock { $0?.cancel(); $0 = nil }
        store.stop()
    }

    func fragment(_ index: Int) async throws -> Data {
        let jpeg = try await jpeg(index)
        let timescale = Double(MotionJPEGFragments.timescale)
        let start = startTime + UInt64(index) * UInt64(timescale)
        let duration = UInt32(max(1, (entryDuration(index) * timescale).rounded()))
        return MotionJPEGFragments.fragment(jpeg: jpeg, sequence: UInt32(index + 1), start: start, duration: duration)
    }

    func still(_ index: Int) async throws -> Data? { try await jpeg(index) }

    private func jpeg(_ index: Int) async throws -> Data {
        guard (0..<entryCount).contains(index) else { throw EnhancedPlayerError.segmentOutOfRange(index) }
        let slot = grid.slot(atFileSeconds: Double(index) + originSeconds)
        do {
            return try await store.payload(forSlot: slot.index)
        } catch let error where !(error is CancellationError) && !isSessionCancelled(error) {
            // Never hand AVPlayer an HTTP 500 when we have a nearby cached still: a single 500
            // on an I-frame segment makes AVPlayer abandon `iframe.m3u8` and freeze the preview.
            if let fallback = store.nearestCachedPayload(toSlot: slot.index) {
                return fallback
            }
            throw error
        }
    }

    func wantsHarvest(keyframeTimestamp: Int64) -> Bool {
        guard let slotIndex = grid.slotIndex(forIndexTimestamp: keyframeTimestamp) else { return false }
        return !store.hasSlot(slotIndex)
    }

    func harvest(keyframeTimestamp: Int64, packetData: Data) {
        guard let slotIndex = grid.slotIndex(forIndexTimestamp: keyframeTimestamp) else { return }
        store.harvest(slot: slotIndex, packetData: packetData)
    }

    func harvest(playlistTicks: Int64, pixelBuffer: CVPixelBuffer) {
        let fileSeconds = Double(playlistTicks) / 10_000_000 + originSeconds
        guard let slotIndex = grid.slotIndex(nearFileSeconds: fileSeconds) else { return }
        store.harvest(slot: slotIndex, pixelBuffer: pixelBuffer)
    }

    private func coarseAnchorOrder(fromPlaylistSeconds seconds: Double) -> [Int] {
        guard grid.count > 1 else { return [] }
        let anchorSlot = grid.slot(atFileSeconds: seconds + originSeconds).index
        let step = max(1, grid.count / Self.coarseAnchorCount)
        var slots: [Int] = []
        var i = 0
        while i < grid.count {
            slots.append(i)
            i += step
        }
        return slots.sorted { (abs($0 - anchorSlot), $0 < anchorSlot ? 1 : 0) < (abs($1 - anchorSlot), $1 < anchorSlot ? 1 : 0) }
    }

    private func isSessionCancelled(_ error: Error) -> Bool {
        if case EnhancedPlayerError.cancelled = error { return true }
        return false
    }

    /// Exposed for tests inspecting cache behavior.
    var cachedSlotCount: Int { store.cachedSlotCount }
    var cachedByteCount: Int { store.cachedByteCount }
}

/// Native single-sample I-frame rendition for Dolby Vision profile 5 (`dvh1`), whose IPT-PQ
/// colour space cannot be decoded to SDR JPEG without an RPU reshaping pipeline. AVPlayer decodes
/// the single `dvh1` keyframe natively on DV-capable displays. Uses a tiny bounded 4 MB LRU so
/// server memory stays minimal, and is omitted from `master_sdr.m3u8`.
final class DolbyVisionIFrameRendition: IFrameRendition, Sendable {
    static let maxCacheBytes = 4 << 20
    static let maxWorkers = 1

    let width: Int
    let height: Int
    let codecs: String
    let videoRange: VideoRange = .pq
    let duration: Double
    let originSeconds: Double
    let grid: TrickplaySlotGrid

    private let context: RemuxContext
    private let initStore = InitSegmentStore()
    private let store: RawKeyframeStore

    init?(context: RemuxContext, logger: Logger) {
        let video = context.media.video
        guard video.rendered == nil, video.emitsDolbyVision, video.dolbyVision?.profile == 5,
              !context.media.keyframes.timestamps.isEmpty else {
            return nil
        }
        let duration = context.plan.segments.reduce(0) { $0 + $1.duration }
        let originSeconds = Double(context.originTicks) / 10_000_000
        let grid = TrickplaySlotGrid(keyframes: context.media.keyframes, duration: duration, originSeconds: originSeconds)
        guard !grid.slots.isEmpty else { return nil }

        self.context = context
        self.width = video.width
        self.height = video.height
        self.codecs = CodecStrings.video(video)
        self.duration = duration
        self.originSeconds = originSeconds
        self.grid = grid
        self.store = RawKeyframeStore(
            file: context.file,
            media: context.media,
            grid: grid,
            maxCacheBytes: Self.maxCacheBytes,
            maxWorkers: Self.maxWorkers,
            token: context.token,
            logger: logger
        )
        logger.info("On-the-fly trickplay (Dolby Vision profile 5): \(grid.count) keyframe slots of \(width)x\(height)")
    }

    var entryCount: Int {
        max(1, Int((duration - 0.000_5).rounded(.up)))
    }

    func entryDuration(_ index: Int) -> Double {
        min(1, duration - Double(index))
    }

    var bandwidth: Int {
        600 * 1024 * 8
    }

    var averageBandwidth: Int {
        200 * 1024 * 8
    }

    func initSegmentData() async throws -> Data {
        let context = context
        return try await initStore.data(for: "iframe-dv5") {
            try InitSegmentBuilder.video(context, token: context.token)
        }
    }

    func prefetch(fromPlaylistSeconds seconds: Double) {}

    func stop() {
        store.stop()
    }

    func fragment(_ index: Int) async throws -> Data {
        guard (0..<entryCount).contains(index) else { throw EnhancedPlayerError.segmentOutOfRange(index) }
        let initData = try await initSegmentData()
        let timescale = UInt64(MotionJPEGFragments.trackTimescale(in: initData) ?? 1000)
        let slot = grid.slot(atFileSeconds: Double(index) + originSeconds)
        let packet: Data
        do {
            packet = try await store.payload(forSlot: slot.index)
        } catch let error where !(error is CancellationError) && !isSessionCancelled(error) {
            if let fallback = store.nearestCachedPayload(toSlot: slot.index) {
                packet = fallback
            } else {
                throw error
            }
        }
        let leadIn = UInt64(Timeline.leadInMicroseconds) * timescale / 1_000_000
        let start = leadIn + UInt64(index) * timescale
        let duration = UInt32(max(1, (entryDuration(index) * Double(timescale)).rounded()))
        return MotionJPEGFragments.singleSampleFragment(payload: packet, trackID: 1, sequence: UInt32(index + 1), start: start, duration: duration)
    }

    func wantsHarvest(keyframeTimestamp: Int64) -> Bool {
        guard let slotIndex = grid.slotIndex(forIndexTimestamp: keyframeTimestamp) else { return false }
        return !store.hasSlot(slotIndex)
    }

    func harvest(keyframeTimestamp: Int64, packetData: Data) {
        guard let slotIndex = grid.slotIndex(forIndexTimestamp: keyframeTimestamp) else { return }
        store.insertCached(slot: slotIndex, data: packetData)
    }

    private func isSessionCancelled(_ error: Error) -> Bool {
        if case EnhancedPlayerError.cancelled = error { return true }
        return false
    }
}

// MARK: - LIFO Coalesced Store & Worker Pool

/// LIFO + coalescing + scrub-direction prefetch + gentle coarse pre-warm + bounded LRU store
/// backed by a lazy pool of dedicated network worker threads.
///
/// Each active job runs with its own child `CancellationToken`: when a real scrub demand arrives
/// while workers are busy on lower-priority prefetch/pre-warm work (or when all waiters on a
/// demand cancel), the stale network fetch is aborted immediately so workers jump straight to
/// the user's current scrub position.
final class SlotPayloadScheduler: @unchecked Sendable {
    private static let idleExitSeconds: TimeInterval = 30
    private static let prefetchAheadCount = 2

    struct WorkerContext {
        let produce: (Int, CancellationToken) throws -> Data
        let close: () -> Void
    }

    private enum JobKind {
        case demand
        case prefetch
        case prewarm
    }

    private struct ActiveJob {
        let kind: JobKind
        let token: CancellationToken
    }

    private let slotCount: Int
    private let maxCacheBytes: Int
    private let maxWorkers: Int
    private let token: CancellationToken
    private let shouldPrefetch: @Sendable () -> Bool
    private let shouldPrewarm: @Sendable () -> Bool
    private let makeWorker: @Sendable () -> WorkerContext?

    private let condition = NSCondition()
    private var cache: [Int: Data] = [:]
    private var lruOrder: [Int] = []
    private var cachedBytes = 0
    private var waiters: [Int: [UUID: CheckedContinuation<Data, Error>]] = [:]
    /// LIFO: newest demanded slot sits at index 0.
    private var demandQueue: [Int] = []
    /// Lower-priority directional lookahead around the scrubber.
    private var prefetchQueue: [Int] = []
    /// Lowest-priority coarse background anchors (at most 1 worker at a time, yields to scrubbing).
    private var prewarmQueue: [Int] = []
    private var activeJobs: [Int: ActiveJob] = [:]
    /// Slots whose background prefetch failed recently (skipped by prefetch/prewarm only, never blocks explicit demand).
    private var prefetchSkip: Set<Int> = []
    private var lastDemandedSlot: Int?
    private var workersStarted = 0
    private var activeClosers: [UUID: () -> Void] = [:]
    private var stopped = false

    init(
        slotCount: Int,
        maxCacheBytes: Int,
        maxWorkers: Int,
        token: CancellationToken,
        shouldPrefetch: @escaping @Sendable () -> Bool = { true },
        shouldPrewarm: @escaping @Sendable () -> Bool = { true },
        makeWorker: @escaping @Sendable () -> WorkerContext?
    ) {
        self.slotCount = slotCount
        self.maxCacheBytes = maxCacheBytes
        self.maxWorkers = max(1, maxWorkers)
        self.token = token
        self.shouldPrefetch = shouldPrefetch
        self.shouldPrewarm = shouldPrewarm
        self.makeWorker = makeWorker
    }

    var cachedSlotCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return cache.count
    }

    var cachedByteCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return cachedBytes
    }

    func hasSlot(_ slot: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return cache[slot] != nil || activeJobs[slot] != nil
    }

    /// Returns the cached payload closest in slot distance to `slot`, or nil if cache is empty.
    func nearestCachedPayload(toSlot slot: Int) -> Data? {
        condition.lock()
        defer { condition.unlock() }
        if let exact = cache[slot] { return exact }
        var bestSlot: Int?
        var bestDistance = Int.max
        for cachedSlot in cache.keys {
            let distance = abs(cachedSlot - slot)
            if distance < bestDistance {
                bestDistance = distance
                bestSlot = cachedSlot
            }
        }
        return bestSlot.flatMap { cache[$0] }
    }

    /// Schedules low-priority coarse anchor slots to pre-warm while no scrubbing is happening.
    func schedulePrewarm(_ slots: [Int]) {
        condition.lock()
        defer { condition.unlock() }
        guard !stopped, !token.isCancelled else { return }
        prewarmQueue = slots.filter { candidate in
            candidate >= 0 && candidate < slotCount
                && cache[candidate] == nil
                && activeJobs[candidate] == nil
                && !prefetchSkip.contains(candidate)
        }
        if !prewarmQueue.isEmpty {
            ensureWorkerLocked()
            condition.signal()
        }
    }

    /// Inserts a pre-computed payload (e.g. from passive playback harvesting) into the LRU cache
    /// and fulfills any waiters currently awaiting that slot.
    func insertCached(slot: Int, data: Data) {
        let toResume: [CheckedContinuation<Data, Error>] = {
            condition.lock()
            defer { condition.unlock() }
            guard !stopped else { return [] }
            storeLocked(slot: slot, data: data)
            demandQueue.removeAll { $0 == slot }
            prefetchQueue.removeAll { $0 == slot }
            prewarmQueue.removeAll { $0 == slot }
            prefetchSkip.remove(slot)
            return Array((waiters.removeValue(forKey: slot) ?? [:]).values)
        }()
        for continuation in toResume {
            continuation.resume(returning: data)
        }
    }

    /// Returns the payload for `slot`, serving from cache when available, coalescing concurrent
    /// requests, prioritizing the newest scrub position (LIFO), preempting stale background work,
    /// and scheduling directional prefetch.
    func payload(forSlot slot: Int) async throws -> Data {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var tokensToCancel: [CancellationToken] = []
                condition.lock()
                if stopped || token.isCancelled {
                    condition.unlock()
                    continuation.resume(throwing: EnhancedPlayerError.cancelled)
                    return
                }
                if let cached = cache[slot] {
                    touchLocked(slot)
                    scheduleDirectionalPrefetchLocked(forDemanded: slot)
                    ensureWorkerLocked()
                    condition.broadcast()
                    condition.unlock()
                    continuation.resume(returning: cached)
                    return
                }
                waiters[slot, default: [:]][waiterID] = continuation
                if activeJobs[slot] == nil {
                    prefetchQueue.removeAll { $0 == slot }
                    prewarmQueue.removeAll { $0 == slot }
                    demandQueue.removeAll { $0 == slot }
                    demandQueue.insert(slot, at: 0) // LIFO: latest scrub position wins.
                }
                scheduleDirectionalPrefetchLocked(forDemanded: slot)
                // Preempt background prewarm right away, and only preempt stale prefetches when every
                // worker is busy so keep-alive sockets aren't torn down unnecessarily on every scrub tick.
                let newPrefetchSet = Set(prefetchQueue)
                let workersBusy = activeJobs.count >= maxWorkers
                for (activeSlot, job) in activeJobs where activeSlot != slot {
                    if job.kind == .prewarm || (workersBusy && job.kind == .prefetch && !newPrefetchSet.contains(activeSlot)) {
                        tokensToCancel.append(job.token)
                    }
                }
                ensureWorkerLocked()
                condition.broadcast()
                condition.unlock()

                for stale in tokensToCancel { stale.cancel() }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Data, Error>? = {
                condition.lock()
                defer { condition.unlock() }
                guard var slotWaiters = waiters[slot], let cont = slotWaiters.removeValue(forKey: waiterID) else {
                    return nil
                }
                if slotWaiters.isEmpty {
                    waiters.removeValue(forKey: slot)
                    demandQueue.removeAll { $0 == slot }
                    // Let an already-in-flight small range finish cleanly (~50 ms) instead of
                    // aborting its keep-alive socket and discarding its Demuxer.
                } else {
                    waiters[slot] = slotWaiters
                }
                return cont
            }()
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func stop() {
        let (pendingWaiters, closers, jobTokens): ([CheckedContinuation<Data, Error>], [() -> Void], [CancellationToken]) = {
            condition.lock()
            defer { condition.unlock() }
            guard !stopped else { return ([], [], []) }
            stopped = true
            let all = waiters.values.flatMap(\.values)
            waiters.removeAll()
            demandQueue.removeAll()
            prefetchQueue.removeAll()
            prewarmQueue.removeAll()
            let closers = Array(activeClosers.values)
            let tokens = activeJobs.values.map(\.token)
            condition.broadcast()
            return (all, closers, tokens)
        }()
        for jobToken in jobTokens { jobToken.cancel() }
        for close in closers { close() }
        for continuation in pendingWaiters {
            continuation.resume(throwing: EnhancedPlayerError.cancelled)
        }
    }

    // MARK: - Locked helpers

    private func scheduleDirectionalPrefetchLocked(forDemanded slot: Int) {
        let last = lastDemandedSlot
        lastDemandedSlot = slot
        guard shouldPrefetch() else {
            prefetchQueue.removeAll()
            return
        }
        let targets: [Int]
        if let last, last != slot {
            let step = slot > last ? 1 : -1
            targets = (1...Self.prefetchAheadCount).map { slot + $0 * step }
        } else {
            targets = [slot + 1, slot - 1]
        }
        prefetchQueue = targets.filter { candidate in
            candidate >= 0 && candidate < slotCount
                && cache[candidate] == nil
                && activeJobs[candidate] == nil
                && !demandQueue.contains(candidate)
                && !prefetchSkip.contains(candidate)
        }
    }

    private func ensureWorkerLocked() {
        let activeDemandOrPrefetch = activeJobs.values.filter { $0.kind != .prewarm }.count
        let desiredForScrub = activeDemandOrPrefetch + demandQueue.count + prefetchQueue.count
        let desiredForPrewarm = (prewarmQueue.isEmpty || !shouldPrewarm()) ? 0 : 1
        let desired = min(maxWorkers, max(desiredForScrub, desiredForPrewarm))
        while workersStarted < desired {
            workersStarted += 1
            Thread.detachNewThread { [weak self] in
                self?.workerLoop()
            }
        }
    }

    private func storeLocked(slot: Int, data: Data) {
        if let existing = cache[slot] {
            cachedBytes -= existing.count
        }
        cache[slot] = data
        cachedBytes += data.count
        touchLocked(slot)
        while cachedBytes > maxCacheBytes, lruOrder.count > 1 {
            let victim = lruOrder.removeFirst()
            if let removed = cache.removeValue(forKey: victim) {
                cachedBytes -= removed.count
            }
        }
    }

    private func touchLocked(_ slot: Int) {
        if let index = lruOrder.lastIndex(of: slot) {
            lruOrder.remove(at: index)
        }
        lruOrder.append(slot)
    }

    // MARK: - Worker thread

    private func workerLoop() {
        let workerID = UUID()
        guard let worker = makeWorker() else {
            let toFail: [CheckedContinuation<Data, Error>] = {
                condition.lock()
                defer { condition.unlock() }
                workersStarted = max(0, workersStarted - 1)
                if workersStarted == 0 {
                    let all = waiters.values.flatMap(\.values)
                    waiters.removeAll()
                    demandQueue.removeAll()
                    prefetchQueue.removeAll()
                    prewarmQueue.removeAll()
                    return all
                }
                return []
            }()
            for continuation in toFail {
                continuation.resume(throwing: EnhancedPlayerError.cancelled)
            }
            return
        }

        condition.lock()
        if stopped {
            workersStarted = max(0, workersStarted - 1)
            condition.unlock()
            worker.close()
            return
        }
        activeClosers[workerID] = worker.close
        condition.unlock()

        defer {
            condition.lock()
            activeClosers.removeValue(forKey: workerID)
            workersStarted = max(0, workersStarted - 1)
            condition.unlock()
            worker.close()
        }

        while true {
            let nextJob: (slot: Int, kind: JobKind, jobToken: CancellationToken)? = {
                condition.lock()
                defer { condition.unlock() }
                while true {
                    if stopped || token.isCancelled { return nil }
                    if let picked = popNextJobLocked() {
                        return picked
                    }
                    let signalled = condition.wait(until: Date().addingTimeInterval(Self.idleExitSeconds))
                    if !signalled, demandQueue.isEmpty, prefetchQueue.isEmpty, (prewarmQueue.isEmpty || !shouldPrewarm()) {
                        return nil
                    }
                }
            }()
            guard let job = nextJob else { return }

            let result: Result<Data, Error> = autoreleasepool {
                do {
                    return .success(try worker.produce(job.slot, job.jobToken))
                } catch {
                    return .failure(error)
                }
            }

            let toResume: [CheckedContinuation<Data, Error>] = {
                condition.lock()
                defer { condition.unlock() }
                activeJobs.removeValue(forKey: job.slot)
                switch result {
                case .success(let data):
                    storeLocked(slot: job.slot, data: data)
                    prefetchSkip.remove(job.slot)
                    return Array((waiters.removeValue(forKey: job.slot) ?? [:]).values)
                case .failure:
                    let preempted = job.jobToken.isCancelled && !token.isCancelled && !stopped
                    if preempted {
                        // A prefetch/prewarm job was preempted: if a real waiter arrived meanwhile,
                        // re-queue it at the front of `demandQueue` instead of failing that waiter!
                        if let slotWaiters = waiters[job.slot], !slotWaiters.isEmpty {
                            demandQueue.removeAll { $0 == job.slot }
                            demandQueue.insert(job.slot, at: 0)
                            ensureWorkerLocked()
                            condition.broadcast()
                            return []
                        }
                        if job.kind == .prewarm && cache[job.slot] == nil {
                            prewarmQueue.insert(job.slot, at: 0)
                        }
                        return []
                    }
                    if !stopped && !token.isCancelled {
                        prefetchSkip.insert(job.slot)
                    }
                    return Array((waiters.removeValue(forKey: job.slot) ?? [:]).values)
                }
            }()

            for continuation in toResume {
                continuation.resume(with: result)
            }
        }
    }

    private func popNextJobLocked() -> (slot: Int, kind: JobKind, jobToken: CancellationToken)? {
        while !demandQueue.isEmpty {
            let candidate = demandQueue.removeFirst()
            if cache[candidate] != nil || activeJobs[candidate] != nil { continue }
            let jobToken = CancellationToken(parent: token)
            activeJobs[candidate] = ActiveJob(kind: .demand, token: jobToken)
            return (candidate, .demand, jobToken)
        }
        if shouldPrefetch() {
            while !prefetchQueue.isEmpty {
                let candidate = prefetchQueue.removeFirst()
                if cache[candidate] != nil || activeJobs[candidate] != nil || prefetchSkip.contains(candidate) { continue }
                let jobToken = CancellationToken(parent: token)
                activeJobs[candidate] = ActiveJob(kind: .prefetch, token: jobToken)
                return (candidate, .prefetch, jobToken)
            }
        } else {
            prefetchQueue.removeAll()
        }
        // Only 1 worker runs gentle coarse pre-warm at a time, and only when the server is not throttled.
        if !prewarmQueue.isEmpty, shouldPrewarm(), !activeJobs.values.contains(where: { $0.kind == .prewarm }) {
            while !prewarmQueue.isEmpty {
                let candidate = prewarmQueue.removeFirst()
                if cache[candidate] != nil || activeJobs[candidate] != nil || prefetchSkip.contains(candidate) { continue }
                let jobToken = CancellationToken(parent: token)
                activeJobs[candidate] = ActiveJob(kind: .prewarm, token: jobToken)
                return (candidate, .prewarm, jobToken)
            }
        }
        return nil
    }
}

// MARK: - JPEG Thumbnail Store (VideoToolbox / FFmpeg + Passive Harvesting)

final class GeneratedThumbnailStore: @unchecked Sendable {
    private let scheduler: SlotPayloadScheduler
    private let decoder: SharedThumbnailDecoder
    private let ownsDecoder: Bool
    private let targetSize: (width: Int, height: Int)
    private let harvestQueue = DispatchQueue(label: "ENP.trickplay.harvest", qos: .utility)
    private let harvestLock = NSLock()
    private var harvestPendingPackets = 0
    private var harvestPendingBuffers = 0
    private var harvestStopped = false

    init(
        file: RemoteFile,
        media: MediaInfo,
        grid: TrickplaySlotGrid,
        targetSize: (width: Int, height: Int),
        decoder: SharedThumbnailDecoder,
        ownsDecoder: Bool,
        maxCacheBytes: Int,
        maxWorkers: Int,
        token: CancellationToken,
        logger: Logger
    ) {
        self.decoder = decoder
        self.ownsDecoder = ownsDecoder
        self.targetSize = targetSize
        let initialWindow = Self.mkvInitialWindow(for: media)
        self.scheduler = SlotPayloadScheduler(
            slotCount: grid.count,
            maxCacheBytes: maxCacheBytes,
            maxWorkers: maxWorkers,
            token: token,
            shouldPrefetch: { false },
            shouldPrewarm: { false },
            makeWorker: {
                guard let worker = KeyframeFetchWorker(
                    file: file,
                    media: media,
                    grid: grid,
                    targetSize: targetSize,
                    decoder: decoder,
                    initialWindow: initialWindow,
                    token: token
                ) else { return nil }
                return SlotPayloadScheduler.WorkerContext(
                    produce: { slot, jobToken in try worker.jpeg(forSlot: slot, token: jobToken) },
                    close: { worker.close() }
                )
            }
        )
    }

    var cachedSlotCount: Int { scheduler.cachedSlotCount }
    var cachedByteCount: Int { scheduler.cachedByteCount }
    func hasSlot(_ slot: Int) -> Bool { scheduler.hasSlot(slot) }
    func nearestCachedPayload(toSlot slot: Int) -> Data? { scheduler.nearestCachedPayload(toSlot: slot) }
    func schedulePrewarm(_ slots: [Int]) { scheduler.schedulePrewarm(slots) }

    func payload(forSlot slot: Int) async throws -> Data {
        try await scheduler.payload(forSlot: slot)
    }

    /// Opportunistically decodes a compressed keyframe already read by `VideoProducer`.
    /// Drops immediately if the slot is already cached/active or if the harvest queue is busy.
    func harvest(slot: Int, packetData: Data) {
        guard !packetData.isEmpty, !scheduler.hasSlot(slot) else { return }
        let accepted: Bool = harvestLock.withLock {
            guard !harvestStopped, harvestPendingPackets < 2 else { return false }
            harvestPendingPackets += 1
            return true
        }
        guard accepted else { return }
        harvestQueue.async { [weak self] in
            guard let self else { return }
            defer { self.harvestLock.withLock { self.harvestPendingPackets -= 1 } }
            guard !self.harvestLock.withLock({ self.harvestStopped }), !self.scheduler.hasSlot(slot) else { return }
            autoreleasepool {
                guard let jpeg = self.decoder.jpeg(from: packetData, targetSize: self.targetSize) else { return }
                self.scheduler.insertCached(slot: slot, data: jpeg)
            }
        }
    }

    /// Opportunistically encodes a `CVPixelBuffer` already decoded by `RenderedVideoDecoder`.
    /// Keeps at most 1 pixel buffer in flight so it never holds up the video display buffer pool.
    func harvest(slot: Int, pixelBuffer: CVPixelBuffer) {
        guard !scheduler.hasSlot(slot) else { return }
        let accepted: Bool = harvestLock.withLock {
            guard !harvestStopped, harvestPendingBuffers < 1 else { return false }
            harvestPendingBuffers += 1
            return true
        }
        guard accepted else { return }
        let boxed = SendablePixelBuffer(pixelBuffer)
        harvestQueue.async { [weak self] in
            guard let self else { return }
            defer { self.harvestLock.withLock { self.harvestPendingBuffers -= 1 } }
            guard !self.harvestLock.withLock({ self.harvestStopped }), !self.scheduler.hasSlot(slot) else { return }
            autoreleasepool {
                guard let jpeg = KeyframeThumbnailDecoder.encode(boxed.buffer, targetSize: self.targetSize) else { return }
                self.scheduler.insertCached(slot: slot, data: jpeg)
            }
        }
    }

    func stop() {
        harvestLock.withLock { harvestStopped = true }
        scheduler.stop()
        if ownsDecoder { decoder.stop() }
    }

    /// Adaptive initial range window for Matroska clusters: 128 KB for lower bitrates, 192–256 KB
    /// typical, up to 384 KB for high-bitrate 4K remuxes (minimizing WAN bytes per scrub jump).
    static func mkvInitialWindow(for media: MediaInfo) -> Int {
        let bytesPerSecond: Double
        if let bitRate = media.bitRate, bitRate > 0 {
            bytesPerSecond = Double(bitRate) / 8.0
        } else if media.durationSeconds > 0 {
            bytesPerSecond = Double(media.fileSize) / media.durationSeconds
        } else {
            return 192 << 10
        }
        let estimated = Int(bytesPerSecond / 12.0)
        let rounded = ((estimated + (64 << 10) - 1) / (64 << 10)) * (64 << 10)
        return min(384 << 10, max(128 << 10, rounded))
    }
}

/// One worker thread's network/demux resources; shares `SharedThumbnailDecoder` for decode.
private final class KeyframeFetchWorker {
    private let file: RemoteFile
    private let media: MediaInfo
    private let grid: TrickplaySlotGrid
    private let targetSize: (width: Int, height: Int)
    private let initialWindow: Int
    private let fetcher: SmallRangeFetcher
    private var demuxer: Demuxer?
    private let decoder: SharedThumbnailDecoder
    private let packet = Packet()
    private let usesDirectMP4: Bool

    init?(
        file: RemoteFile,
        media: MediaInfo,
        grid: TrickplaySlotGrid,
        targetSize: (width: Int, height: Int),
        decoder: SharedThumbnailDecoder,
        initialWindow: Int,
        token: CancellationToken
    ) {
        let fetcher = file.makeSmallRangeFetcher()
        let usesDirectMP4 = media.keyframes.usesDecodeTimestamps
            && media.keyframes.sizes.count == media.keyframes.timestamps.count
        var openedDemuxer: Demuxer?
        if !usesDirectMP4 {
            guard let demuxer = try? Demuxer(file: file, smallRange: fetcher, initialWindow: initialWindow, token: token) else {
                fetcher.close()
                return nil
            }
            demuxer.discardAll(except: [media.video.streamIndex])
            openedDemuxer = demuxer
        }

        self.file = file
        self.media = media
        self.grid = grid
        self.targetSize = targetSize
        self.initialWindow = initialWindow
        self.fetcher = fetcher
        self.demuxer = openedDemuxer
        self.decoder = decoder
        self.usesDirectMP4 = usesDirectMP4
    }

    func close() {
        fetcher.close()
    }

    func jpeg(forSlot slotIndex: Int, token: CancellationToken) throws -> Data {
        let slot = grid.slots[slotIndex]
        if let data = try decodeSlot(keyframeIndex: slot.keyframeIndex, pos: slot.position, size: slot.size, timestamp: slot.indexTimestamp, token: token) {
            return data
        }
        // Fallback: if a specific keyframe is damaged, try the very next keyframe in the index.
        let nextKf = slot.keyframeIndex + 1
        if nextKf < media.keyframes.timestamps.count {
            let nextPos = nextKf < media.keyframes.positions.count ? media.keyframes.positions[nextKf] : -1
            let nextSize = nextKf < media.keyframes.sizes.count ? media.keyframes.sizes[nextKf] : 0
            if let data = try decodeSlot(keyframeIndex: nextKf, pos: nextPos, size: nextSize, timestamp: media.keyframes.timestamps[nextKf], token: token) {
                return data
            }
        }
        throw EnhancedPlayerError.ffmpeg(operation: "trickplay_decode", code: -1, message: "could not decode keyframe \(slot.keyframeIndex)")
    }

    private static let maxDirectSampleBytes: Int32 = 32 << 20

    private func decodeSlot(keyframeIndex: Int, pos: Int64, size: Int32, timestamp: Int64, token: CancellationToken) throws -> Data? {
        if usesDirectMP4, pos >= 0, size > 0, size <= Self.maxDirectSampleBytes {
            let (end, overflow) = pos.addingReportingOverflow(Int64(size))
            if !overflow {
                let bytes = try fetcher.read(offset: pos, end: end, token: token)
                if let jpeg = decoder.jpeg(from: bytes, targetSize: targetSize) {
                    return jpeg
                }
            }
        }
        if demuxer == nil {
            let opened = try Demuxer(file: file, smallRange: fetcher, initialWindow: initialWindow, token: token)
            opened.discardAll(except: [media.video.streamIndex])
            demuxer = opened
        }
        guard let demuxer else { return nil }
        demuxer.setSmallRangeToken(token)
        do {
            try demuxer.seek(stream: media.video.streamIndex, timestamp: timestamp)
            var found = false
            for _ in 0..<64 {
                guard try demuxer.read(into: packet) else { break }
                if packet.streamIndex == media.video.streamIndex, packet.isKeyframe {
                    found = true
                    break
                }
            }
            guard found else { return nil }
            defer { packet.unref() }
            let codecParams = UnsafePointer((try demuxer.stream(media.video.streamIndex)).pointee.codecpar)
            return decoder.jpeg(from: packet, targetSize: targetSize, codecParameters: codecParams)
        } catch {
            // An I/O error or mid-cluster cancellation can poison libavformat's AVIOContext /
            // Matroska parser state; discard the demuxer so the next job opens cleanly from pinned cache.
            self.demuxer = nil
            throw error
        }
    }
}

// MARK: - Raw Keyframe Store (Dolby Vision Profile 5)

private final class RawKeyframeStore: @unchecked Sendable {
    private let scheduler: SlotPayloadScheduler

    init(
        file: RemoteFile,
        media: MediaInfo,
        grid: TrickplaySlotGrid,
        maxCacheBytes: Int,
        maxWorkers: Int,
        token: CancellationToken,
        logger: Logger
    ) {
        let initialWindow = GeneratedThumbnailStore.mkvInitialWindow(for: media)
        self.scheduler = SlotPayloadScheduler(
            slotCount: grid.count,
            maxCacheBytes: maxCacheBytes,
            maxWorkers: maxWorkers,
            token: token,
            shouldPrefetch: { false },
            shouldPrewarm: { false },
            makeWorker: {
                let worker = RawKeyframeFetchWorker(
                    file: file,
                    media: media,
                    grid: grid,
                    initialWindow: initialWindow,
                    token: token
                )
                return SlotPayloadScheduler.WorkerContext(
                    produce: { slot, jobToken in try worker.packetBytes(forSlot: slot, token: jobToken) },
                    close: { worker.close() }
                )
            }
        )
    }

    func hasSlot(_ slot: Int) -> Bool {
        scheduler.hasSlot(slot)
    }

    func nearestCachedPayload(toSlot slot: Int) -> Data? {
        scheduler.nearestCachedPayload(toSlot: slot)
    }

    func payload(forSlot slot: Int) async throws -> Data {
        try await scheduler.payload(forSlot: slot)
    }

    func insertCached(slot: Int, data: Data) {
        scheduler.insertCached(slot: slot, data: data)
    }

    func stop() {
        scheduler.stop()
    }
}

private final class RawKeyframeFetchWorker {
    private let file: RemoteFile
    private let media: MediaInfo
    private let grid: TrickplaySlotGrid
    private let initialWindow: Int
    private let fetcher: SmallRangeFetcher
    private var demuxer: Demuxer?
    private let packet = Packet()
    private let usesDirectMP4: Bool

    init(file: RemoteFile, media: MediaInfo, grid: TrickplaySlotGrid, initialWindow: Int, token: CancellationToken) {
        self.file = file
        self.media = media
        self.grid = grid
        self.initialWindow = initialWindow
        self.fetcher = file.makeSmallRangeFetcher()
        self.usesDirectMP4 = media.keyframes.usesDecodeTimestamps
            && media.keyframes.sizes.count == media.keyframes.timestamps.count
        if !usesDirectMP4, let opened = try? Demuxer(file: file, smallRange: fetcher, initialWindow: initialWindow, token: token) {
            opened.discardAll(except: [media.video.streamIndex])
            self.demuxer = opened
        }
    }

    func close() {
        fetcher.close()
    }

    private static let maxDirectSampleBytes: Int32 = 32 << 20

    func packetBytes(forSlot slotIndex: Int, token: CancellationToken) throws -> Data {
        let slot = grid.slots[slotIndex]
        if usesDirectMP4, slot.position >= 0, slot.size > 0, slot.size <= Self.maxDirectSampleBytes {
            let (end, overflow) = slot.position.addingReportingOverflow(Int64(slot.size))
            if !overflow {
                let bytes = try fetcher.read(offset: slot.position, end: end, token: token)
                if !bytes.isEmpty { return bytes }
            }
        }
        if demuxer == nil {
            let opened = try Demuxer(file: file, smallRange: fetcher, initialWindow: initialWindow, token: token)
            opened.discardAll(except: [media.video.streamIndex])
            demuxer = opened
        }
        guard let demuxer else {
            throw EnhancedPlayerError.ffmpeg(operation: "trickplay_demux", code: -1, message: "demuxer unavailable")
        }
        demuxer.setSmallRangeToken(token)
        do {
            try demuxer.seek(stream: media.video.streamIndex, timestamp: slot.indexTimestamp)
            for _ in 0..<64 {
                guard try demuxer.read(into: packet) else { break }
                if packet.streamIndex == media.video.streamIndex, packet.isKeyframe,
                   let ptr = packet.pointer.pointee.data, packet.pointer.pointee.size > 0 {
                    let bytes = Data(bytes: ptr, count: Int(packet.pointer.pointee.size))
                    packet.unref()
                    return bytes
                }
            }
            throw EnhancedPlayerError.ffmpeg(operation: "trickplay_read", code: -1, message: "keyframe \(slot.keyframeIndex) not found")
        } catch {
            self.demuxer = nil
            throw error
        }
    }
}

private final class SendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}
