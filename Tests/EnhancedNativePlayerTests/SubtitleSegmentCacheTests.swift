import Foundation
import Logging
import Testing
@testable import EnhancedNativePlayer

struct SubtitleSegmentCacheTests {
    /// After a seek, reads for segments away from the new position stop; the others finish.
    @Test func aSeekStopsTheReadsItLeftBehind() async throws {
        let cache = SubtitleSegmentCache<Int>()
        let parent = CancellationToken()

        func load(_ segment: Int) -> Task<Int, Error> {
            let token = CancellationToken(parent: parent)
            return Task {
                try await cache.value(track: 0, segment: segment, token: token) {
                    // Stands in for a read that walks the file until it is done or stopped.
                    let deadline = Date().addingTimeInterval(2)
                    while Date() < deadline {
                        try token.throwIfCancelled()
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    return segment
                }
            }
        }

        let old = load(150)
        let near = load(200)
        try await Task.sleep(for: .milliseconds(100))
        await cache.cancelLoads(outside: 199...206)

        await #expect(throws: EnhancedPlayerError.self) { try await old.value }
        #expect(try await near.value == 200)
    }

    /// Turning subtitles off and on again: the new read neither joins the stopped one, nor is
    /// forgotten when the stopped one ends.
    @Test func aStoppedReadIsReplaced() async throws {
        let cache = SubtitleSegmentCache<Int>()
        let token = CancellationToken()
        let old = Task {
            try await cache.value(track: 0, segment: 1, token: token) {
                while !token.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
                Thread.sleep(forTimeInterval: 0.2)
                throw EnhancedPlayerError.cancelled
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        await cache.cancelLoads(outside: -1...(-1))
        let new = Task {
            try await cache.value(track: 0, segment: 1, token: CancellationToken()) {
                Thread.sleep(forTimeInterval: 0.5)
                return 1
            }
        }
        await #expect(throws: EnhancedPlayerError.self) { try await old.value }
        let joined = try await cache.value(track: 0, segment: 1) { 2 }
        #expect(joined == 1)
        #expect(try await new.value == 1)
    }

    @Test func markLoadedCachesEmptyRangeWithoutReReading() async throws {
        let cache = SubtitleSegmentCache<[SubtitleCue]>()
        await cache.markLoaded(track: 0, segments: 1...5, value: [])
        let reads = Mutex(0)
        for segment in 1...5 {
            let cues = try await cache.value(track: 0, segment: segment) {
                reads.withLock { $0 += 1 }
                return [SubtitleCue(startTicks: 0, endTicks: 1, text: "unexpected")]
            }
            #expect(cues.isEmpty)
        }
        #expect(reads.withLock { $0 } == 0)
    }

    @Test func webVTTEmptySegmentProducesTwoInsetKeepaliveCues() {
        let full = WebVTT.emptySegment(startTicks: 3_600_000_000, endTicks: 3_700_000_000)
        #expect(full.hasPrefix(WebVTT.header))
        #expect(full.contains("00:06:00.100 --> 00:06:04.900\n<b></b>"))
        #expect(full.contains("00:06:05.100 --> 00:06:09.900\n<b></b>"))

        let short = WebVTT.emptySegment(startTicks: 100_000_000, endTicks: 104_000_000)
        #expect(short.contains("00:00:10.100 --> 00:00:10.300\n<b></b>"))

        #expect(WebVTT.emptySegment(startTicks: 100, endTicks: 100) == WebVTT.header)
    }

    @Test func collectedTextCuesStoresCompleteSegmentsSorted() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("enp-text-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try await KeepAliveServer(file: Data(repeating: 0, count: 4096))
        defer { server.stop() }
        let file = try await RemoteFile.open(url: server.url, headers: [:], directory: dir, blockSize: 1024, diskBudget: 4 << 20, logger: Logger(label: "test"))
        defer { file.close() }

        let ms = Rational(num: 1, den: 1000)
        let video = VideoTrack(
            streamIndex: 0, codec: .hevc, timeBase: ms, width: 1920, height: 1080, frameRate: 24,
            frameDuration: 42, reorderDepth: 2, bitRate: 10_000_000, range: .sdr, dolbyVision: nil,
            extradata: [], profile: 1, level: 120
        )
        let sub = SubtitleTrack(
            index: 0, streamIndex: 1, codecName: "subrip", timeBase: ms,
            language: "eng", title: "Forced", isDefault: true, isForced: true, textFormat: .subRip
        )
        let media = MediaInfo(
            formatName: "matroska,webm",
            fileSize: 4096,
            durationSeconds: 30,
            bitRate: 10_000_000,
            video: video,
            audio: [],
            subtitles: [sub],
            keyframes: KeyframeIndex(timestamps: [0, 4000, 8000, 12000], positions: [0, 512, 1024, 1536], timeBase: ms, usesDecodeTimestamps: false, presentationOffset: 0),
            videoEndTimestamp: 30000
        )
        let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: ms, hlsTime: 4, end: media.videoEndTimestamp)
        let context = RemuxContext(file: file, media: media, plan: plan, token: CancellationToken())
        let store = CollectedTextCues(context: context)

        #expect(store.collectedTracks.count == 1)
        #expect(store.cues(track: 0, segment: 0) == nil)

        let late = SubtitleCue(startTicks: 50_000_000, endTicks: 70_000_000, text: "Second")
        let early = SubtitleCue(startTicks: 10_000_000, endTicks: 30_000_000, text: "First")
        store.collect(segment: 0, cues: [0: [late, early]])
        #expect(store.cues(track: 0, segment: 0) == [early, late])
    }
}
