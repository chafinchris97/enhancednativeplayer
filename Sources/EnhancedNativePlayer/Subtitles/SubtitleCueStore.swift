import EPLibavcodec
import EPLibavformat
import EPLibavutil
import Compression
import Foundation

/// Reads and keeps what each requested subtitle segment holds. Reads don't wait on one
/// another, so a seek starts right away even while the segment it abandoned is still being read.
actor SubtitleSegmentCache<Value: Sendable> {
    private struct Key: Hashable {
        let track: Int
        let segment: Int
    }

    private var loaded: [Key: Value] = [:]
    private var loading: [Key: Task<Value, Error>] = [:]
    private var tokens: [Key: CancellationToken] = [:]

    /// With `token`, the read can be stopped by `cancelLoads(outside:)`; `read` has to
    /// pass it on to what it reads with.
    func value(track: Int, segment: Int, token: CancellationToken? = nil, read: @escaping @Sendable () throws -> Value) async throws -> Value {
        let key = Key(track: track, segment: segment)
        if let value = loaded[key] { return value }
        // A read told to stop only fails, so it is replaced rather than joined.
        if let task = loading[key], tokens[key]?.isCancelled != true { return try await task.value }
        try Task.checkCancellation()
        let task = Task {
            try await runBlocking(label: "ENP.subtitle", read)
        }
        loading[key] = task
        tokens[key] = token
        defer {
            if loading[key] == task {
                loading[key] = nil
                tokens[key] = nil
            }
        }
        let value = try await task.value
        loaded[key] = value
        return value
    }

    /// Stops the reads still running for segments outside `segments`, of any track. After a
    /// seek they are for the position the player left, and would take bandwidth from the
    /// one it is going to.
    func cancelLoads(outside segments: ClosedRange<Int>) {
        for (key, token) in tokens where !segments.contains(key.segment) {
            token.cancel()
        }
    }

    /// What a finished read found, without starting one.
    func loadedValue(track: Int, segment: Int) -> Value? {
        loaded[Key(track: track, segment: segment)]
    }

    /// Forgets all but `segments` of `track`.
    func retain(track: Int, segments: ClosedRange<Int>) {
        loaded = loaded.filter { $0.key.track == track && segments.contains($0.key.segment) }
    }
}

/// Finds a segment's packets the way a remux run finds its own: seek on the video's
/// keyframe index, then read forward over just that stretch of the file. A packet belongs
/// to the segment its start lands in, wherever it ends.
enum SubtitlePacketReader {
    /// Muxers place a cue near its time, not exactly on it, so the read overlaps the
    /// segment by this much on both sides.
    static let marginTicks: Int64 = 10_000_000

    /// Calls `body` with each of the segment's packets and its position in the playlist timeline.
    /// Where the read walks the video too (Matroska), `videoFrame` gets the position of each
    /// video frame that starts in the segment, in demux order.
    static func forEachPacket(context: RemuxContext, track: SubtitleTrack, segment: Int, token: CancellationToken? = nil, videoFrame: ((Int64) -> Void)? = nil, body: (Packet, Int64) throws -> Void) throws {
        let grid = context.subtitleGrid
        let start = grid.startTicks(of: segment)
        let end = grid.endTicks(of: segment)
        let stop = end + marginTicks
        let video = context.media.video
        let originTicks = video.timeBase.rescaleNearest(context.timeline.originPresentation, to: .ticks)

        // MP4 sample tables jump straight from one cue to the next. Matroska has to walk
        // the clusters, and a sparse track could have no next cue for most of the file,
        // so the video stays on there: its packets say when the segment has been passed.
        let demuxer = try Demuxer(file: context.file, token: token ?? context.token, findStreamInfo: false, role: .subtitles)
        let walksFile = !context.media.keyframes.usesDecodeTimestamps
        demuxer.discardAll(except: walksFile ? [track.streamIndex, video.streamIndex] : [track.streamIndex])
        if segment > 0 {
            let target = Rational.ticks.rescaleNearest(originTicks + start - marginTicks, to: video.timeBase)
            try demuxer.seek(stream: video.streamIndex, timestamp: max(context.timeline.originPresentation, target))
        }

        let packet = Packet()
        while try demuxer.read(into: packet) {
            let ts = packet.pts != FF.noPTS ? packet.pts : packet.dts
            guard ts != FF.noPTS else { continue }
            if packet.streamIndex == video.streamIndex {
                let position = video.timeBase.rescaleNearest(ts, to: .ticks) - originTicks
                if position >= stop { break }
                if position >= start, position < end { videoFrame?(position) }
                continue
            }
            guard packet.streamIndex == track.streamIndex else { continue }
            let position = track.timeBase.rescaleNearest(ts, to: .ticks) - originTicks
            if position >= stop { break }
            // Cues from before the first keyframe count toward the first segment.
            guard position < end, position >= start || segment == 0 else { continue }
            try body(packet, position)
        }
    }
}

extension Packet {
    var subtitlePayload: [UInt8] {
        MatroskaCompression.inflated(Array(UnsafeBufferPointer(start: pointer.pointee.data, count: Int(pointer.pointee.size))))
    }
}

/// mkvmerge zlib-compresses PGS tracks by default, and this FFmpeg build has no zlib: the
/// demuxer logs "Unsupported encoding type" and hands over the blocks still compressed.
/// libavformat doesn't say which tracks those are, so the payload itself has to.
enum MatroskaCompression {
    private static let maxInflatedBytes = 64 << 20

    /// The inflated bytes of a zlib stream, or `payload` as it is if it isn't one.
    static func inflated(_ payload: [UInt8]) -> [UInt8] {
        // CMF says deflate, and CMF and FLG together are a multiple of 31. No preset dictionary.
        guard payload.count > 2, payload[0] & 0x0F == 8, (Int(payload[0]) << 8 | Int(payload[1])) % 31 == 0, payload[1] & 0x20 == 0 else { return payload }
        var capacity = max(payload.count * 8, 64 << 10)
        while capacity <= maxInflatedBytes {
            var output = [UInt8](repeating: 0, count: capacity)
            // COMPRESSION_ZLIB is raw deflate, without the two-byte header.
            let count = payload.withUnsafeBufferPointer { input in
                compression_decode_buffer(&output, capacity, input.baseAddress! + 2, input.count - 2, nil, COMPRESSION_ZLIB)
            }
            if count == 0 { return payload }
            if count < capacity { return Array(output[..<count]) }
            capacity *= 2
        }
        return payload
    }
}

/// Reads a segment's cues straight from its packets, without a decoder.
enum SubtitleCueReader {
    /// For a packet with no duration.
    private static let fallbackDurationTicks: Int64 = 30_000_000

    static func read(context: RemuxContext, track: SubtitleTrack, format: SubtitleTextFormat, segment: Int, token: CancellationToken? = nil) throws -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        try SubtitlePacketReader.forEachPacket(context: context, track: track, segment: segment, token: token) { packet, position in
            guard let text = WebVTT.cueText(payload: packet.subtitlePayload, format: format) else { return }
            let duration = packet.duration > 0 ? track.timeBase.rescaleNearest(packet.duration, to: .ticks) : fallbackDurationTicks
            let cueEnd = position + duration
            guard cueEnd > 0 else { return }
            cues.append(SubtitleCue(
                startTicks: max(0, position),
                endTicks: cueEnd,
                text: text,
                settings: format == .webVTT ? settings(of: packet) : nil
            ))
        }
        return cues.sorted { $0.startTicks < $1.startTicks }
    }

    private static func settings(of packet: Packet) -> String? {
        var size = 0
        guard let data = av_packet_get_side_data(packet.pointer, AV_PKT_DATA_WEBVTT_SETTINGS, &size), size > 0 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: data, count: size), as: UTF8.self)
    }
}

/// Turns a PGS track into frames around the playhead. Unlike cues, a segment's frames
/// can't stand alone and its bitmaps aren't small, so earlier segments are looked at as
/// needed and only the ones near the playhead are kept.
///
/// A Matroska video remux reads the subtitles' bytes anyway, so it hands over the display
/// sets of every segment it passes (`PGSCollector`), and only a segment it hasn't passed is
/// read from the file. Elsewhere every segment is.
final class PGSFrameStore: Sendable {
    /// How far back, in segments, a read looks for what is on screen as a segment starts
    /// and for the objects its display sets lean on.
    static let lookback = 3
    /// How much of the bitmaps handed over is kept, the latest handed over.
    static let collectedBytes = 32 << 20

    private struct Key: Hashable {
        let track: Int
        let segment: Int
    }

    private struct Collected {
        var sets: [Key: [PGSDisplaySet]] = [:]
        var sizes: [Int: Int] = [:]
        /// The segments in `sets`, the latest handed over last.
        var order: [Int] = []
        var bytes = 0
    }

    private let context: RemuxContext
    private let cache = SubtitleSegmentCache<[PGSDisplaySet]>()
    private let collected = Mutex(Collected())

    init(context: RemuxContext) {
        self.context = context
    }

    /// The tracks a video remux hands over: none where the engine draws the video, whose
    /// placeholder doesn't read the file, or in MP4, where a read skips the video.
    var collectedTracks: [SubtitleTrack] {
        guard context.media.video.rendered == nil, !context.media.keyframes.usesDecodeTimestamps else { return [] }
        return context.media.subtitles.filter { $0.isPGS && !$0.isExternal }
    }

    /// Every frame known to matter from the start of `segment` to its end, in order. The
    /// last one at or before a time in the segment is what shows then.
    func frames(track: SubtitleTrack, segment: Int) async throws -> [PGSFrame] {
        let first = max(0, segment - Self.lookback)
        await cache.retain(track: track.index, segments: first...(segment + 1))
        await cache.cancelLoads(outside: first...(segment + 1))
        let segmentStart = context.subtitleGrid.startTicks(of: segment)
        let looksBackInFile = collectedTracks.isEmpty
        var sets = try await displaySets(track: track, segment: segment)
        var earliest = segment
        while earliest > first {
            let hasEarlierState = sets.first.map { $0.startTicks <= segmentStart } ?? false
            if hasEarlierState, PGSCompositor.replay(sets).isComplete { break }
            earliest -= 1
            if looksBackInFile {
                sets = try await displaySets(track: track, segment: earliest) + sets
            } else if let earlier = await knownSets(track: track.index, segment: earliest) {
                sets = earlier + sets
            } else {
                // A read of it would download as much as playing it does, so right after a
                // seek a subtitle that began before this segment isn't shown.
                break
            }
        }
        return PGSCompositor.replay(sets).frames
    }

    /// Stops the reads from the file still running.
    func cancelReads() async {
        await cache.cancelLoads(outside: -1...(-1))
    }

    /// A segment's display sets of every collected track, from a run that read all of it.
    func collect(segment: Int, sets: [Int: [PGSDisplaySet]]) {
        let size = sets.values.joined().reduce(0) { total, set in
            total + set.objects.values.reduce(0) { $0 + $1.rle.count }
        }
        collected.withLock { state in
            if let old = state.sizes[segment] {
                state.bytes -= old
                state.order.removeAll { $0 == segment }
            }
            for (track, list) in sets { state.sets[Key(track: track, segment: segment)] = list }
            state.sizes[segment] = size
            state.order.append(segment)
            state.bytes += size
            while state.bytes > Self.collectedBytes, state.order.count > 1 {
                let oldest = state.order.removeFirst()
                state.bytes -= state.sizes.removeValue(forKey: oldest) ?? 0
                for track in sets.keys { state.sets[Key(track: track, segment: oldest)] = nil }
            }
        }
    }

    func collectedSets(track: Int, segment: Int) -> [PGSDisplaySet]? {
        collected.withLock { $0.sets[Key(track: track, segment: segment)] }
    }

    func readSets(track: Int, segment: Int) async -> [PGSDisplaySet]? {
        await cache.loadedValue(track: track, segment: segment)
    }

    private func knownSets(track: Int, segment: Int) async -> [PGSDisplaySet]? {
        if let sets = collectedSets(track: track, segment: segment) { return sets }
        return await cache.loadedValue(track: track, segment: segment)
    }

    private func displaySets(track: SubtitleTrack, segment: Int) async throws -> [PGSDisplaySet] {
        if let sets = collectedSets(track: track.index, segment: segment) { return sets }
        let context = context
        let token = CancellationToken(parent: context.token)
        return try await cache.value(track: track.index, segment: segment, token: token) {
            var parser = PGSParser()
            try SubtitlePacketReader.forEachPacket(context: context, track: track, segment: segment, token: token) { packet, position in
                parser.append(payload: packet.subtitlePayload, ticks: position)
            }
            return parser.finish()
        }
    }
}

/// Gathers the PGS display sets in the stretch a video remux run reads, a segment at a time.
/// A segment is handed over once the run has read from `marginTicks` before it to as far
/// past it, which is what a read of the segment on its own would see.
struct PGSCollector {
    private let store: PGSFrameStore
    private let grid: SubtitleGrid
    private let tracks: [Int32: SubtitleTrack]
    private let originTicks: Int64
    private var parsers: [Int: [Int: PGSParser]] = [:]
    /// The next segment to hand over; nil before the first video packet.
    private var next: Int?

    /// Nil when there is nothing to collect.
    init?(store: PGSFrameStore, context: RemuxContext) {
        let tracks = store.collectedTracks
        guard !tracks.isEmpty else { return nil }
        self.store = store
        self.tracks = Dictionary(uniqueKeysWithValues: tracks.map { ($0.streamIndex, $0) })
        grid = context.subtitleGrid
        originTicks = context.originTicks
    }

    var streamIndices: Set<Int32> { Set(tracks.keys) }

    mutating func subtitle(_ packet: Packet) {
        guard let track = tracks[packet.streamIndex] else { return }
        let ts = packet.pts != FF.noPTS ? packet.pts : packet.dts
        guard ts != FF.noPTS else { return }
        let position = track.timeBase.rescaleNearest(ts, to: .ticks) - originTicks
        let segment = max(0, Int(position / SubtitleGrid.segmentTicks))
        guard segment < grid.count, segment >= next ?? 0 else { return }
        parsers[segment, default: [:]][track.index, default: PGSParser()].append(payload: packet.subtitlePayload, ticks: position)
    }

    /// Takes a video packet and hands over the segments it shows the run has passed.
    /// `fromStart` says the run reads the file from its beginning.
    mutating func video(_ packet: Packet, timeBase: Rational, fromStart: Bool) {
        let ts = packet.pts != FF.noPTS ? packet.pts : packet.dts
        guard ts != FF.noPTS else { return }
        let position = timeBase.rescaleNearest(ts, to: .ticks) - originTicks
        if next == nil {
            var first = 0
            if !fromStart {
                while first < grid.count, grid.startTicks(of: first) - SubtitlePacketReader.marginTicks < position { first += 1 }
            }
            next = first
            parsers = parsers.filter { $0.key >= first }
        }
        while let segment = next, segment < grid.count, grid.endTicks(of: segment) + SubtitlePacketReader.marginTicks <= position {
            handOver(segment)
        }
    }

    /// The run reached the end of the file.
    mutating func finish() {
        while let segment = next, segment < grid.count { handOver(segment) }
    }

    private mutating func handOver(_ segment: Int) {
        var sets: [Int: [PGSDisplaySet]] = [:]
        for track in tracks.values {
            var parser = parsers[segment]?[track.index] ?? PGSParser()
            sets[track.index] = parser.finish()
        }
        parsers[segment] = nil
        store.collect(segment: segment, sets: sets)
        next = segment + 1
    }
}
