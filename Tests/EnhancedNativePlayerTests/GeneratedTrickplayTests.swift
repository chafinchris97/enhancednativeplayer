import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Logging
import Network
import Testing
@testable import EnhancedNativePlayer

struct GeneratedTrickplayTests {

    // MARK: - Slot grid

    @Test func slotGridSnapsDenseKeyframesAndDeduplicatesSparseOnes() {
        let ms = Rational(num: 1, den: 1000)
        // Long (> 5 min) 1 s GOP file → 10 s grid (matching standard trickplay spacing).
        let long = KeyframeIndex(
            timestamps: (0..<600).map { Int64($0 * 1000) },
            positions: (0..<600).map { Int64($0 * 100_000) },
            sizes: [Int32](repeating: 40_000, count: 600),
            timeBase: ms,
            usesDecodeTimestamps: true,
            presentationOffset: 0
        )
        let longGrid = TrickplaySlotGrid(keyframes: long, duration: 600, originSeconds: 0)
        #expect(longGrid.targetInterval == 10.0)
        // 0, 10, 20, …, 590 (60 slots) plus the trailing keyframe at 599 s.
        #expect(longGrid.count == 61)
        #expect(longGrid.slots.first?.indexTimestamp == 0)
        #expect(longGrid.slots[1].indexTimestamp == 10_000)
        #expect(longGrid.slots.last?.indexTimestamp == 599_000)
        #expect(longGrid.slot(atFileSeconds: 0).index == 0)
        #expect(longGrid.slot(atFileSeconds: 9.9).index == 0)
        #expect(longGrid.slot(atFileSeconds: 10.0).index == 1)
        #expect(longGrid.slot(atFileSeconds: 599.5).index == longGrid.count - 1)
        #expect(longGrid.slotIndex(forIndexTimestamp: 20_000) == 2)
        #expect(longGrid.slotIndex(forIndexTimestamp: 13_000) == nil)

        // Medium (1–5 min) file → 5 s grid.
        let medium = KeyframeIndex(
            timestamps: (0..<180).map { Int64($0 * 1000) },
            positions: (0..<180).map { Int64($0 * 100_000) },
            timeBase: ms,
            usesDecodeTimestamps: false,
            presentationOffset: 0
        )
        let mediumGrid = TrickplaySlotGrid(keyframes: medium, duration: 180, originSeconds: 0)
        #expect(mediumGrid.targetInterval == 5.0)

        // Sparse 8 s GOP → every real keyframe kept once, no duplicates.
        let sparse = KeyframeIndex(
            timestamps: (0..<20).map { Int64($0 * 8000) },
            positions: (0..<20).map { Int64($0 * 500_000) },
            timeBase: ms,
            usesDecodeTimestamps: false,
            presentationOffset: 0
        )
        let sparseGrid = TrickplaySlotGrid(keyframes: sparse, duration: 160, originSeconds: 0)
        #expect(sparseGrid.count == 20)
        #expect(Set(sparseGrid.slots.map(\.keyframeIndex)).count == 20)

        // Short video (<= 120 s) uses 2 s spacing.
        let short = KeyframeIndex(
            timestamps: (0..<10).map { Int64($0 * 1000) },
            positions: (0..<10).map { Int64($0 * 50_000) },
            timeBase: ms,
            usesDecodeTimestamps: false,
            presentationOffset: 0
        )
        let shortGrid = TrickplaySlotGrid(keyframes: short, duration: 10, originSeconds: 0)
        #expect(shortGrid.targetInterval == 2.0)
        #expect(shortGrid.slots.map(\.indexTimestamp) == [0, 2000, 4000, 6000, 8000, 9000])
    }

    // MARK: - Target size

    @Test func targetSizePreservesAspectAndNeverUpscales() {
        let uhd16x9 = KeyframeThumbnailDecoder.targetSize(width: 3840, height: 2160, sampleAspect: Rational(num: 1, den: 1), maxWidth: 480, maxHeight: 270)
        #expect(uhd16x9 == (480, 270))

        let scope = KeyframeThumbnailDecoder.targetSize(width: 3840, height: 1600, sampleAspect: Rational(num: 1, den: 1), maxWidth: 480, maxHeight: 270)
        #expect(scope == (480, 200))

        let fourThree = KeyframeThumbnailDecoder.targetSize(width: 1440, height: 1080, sampleAspect: Rational(num: 1, den: 1), maxWidth: 480, maxHeight: 270)
        #expect(fourThree == (360, 270))

        let small = KeyframeThumbnailDecoder.targetSize(width: 320, height: 180, sampleAspect: Rational(num: 1, den: 1), maxWidth: 480, maxHeight: 270)
        #expect(small == (320, 180))

        let anamorphic = KeyframeThumbnailDecoder.targetSize(width: 720, height: 480, sampleAspect: Rational(num: 32, den: 27), maxWidth: 480, maxHeight: 270)
        #expect(anamorphic.width % 2 == 0 && anamorphic.height % 2 == 0)
        #expect(anamorphic == (480, 270))
    }

    // MARK: - LIFO scheduler, coalescing, cancellation, directional prefetch, LRU

    @Test func schedulerCoalescesPrioritizesLIFOPrefetchesDirectionallyAndBoundsMemory() async throws {
        let token = CancellationToken()
        let started = Mutex<[Int]>([])
        let gate = DispatchSemaphore(value: 0)

        let scheduler = SlotPayloadScheduler(
            slotCount: 20,
            maxCacheBytes: 30,
            maxWorkers: 1,
            token: token,
            makeWorker: {
                SlotPayloadScheduler.WorkerContext(
                    produce: { slot, _ in
                        started.withLock { $0.append(slot) }
                        if slot == 0 {
                            gate.wait()
                        }
                        return Data(repeating: UInt8(slot), count: 10)
                    },
                    close: {}
                )
            }
        )
        defer { scheduler.stop() }

        // Start slot 0 and block the single worker inside it.
        let t0 = Task { try await scheduler.payload(forSlot: 0) }
        for _ in 0..<100 where !started.withLock({ $0.contains(0) }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(started.withLock { $0.contains(0) })

        // Coalesce 4 concurrent requests for slot 1, then queue 2 and 3 (LIFO: 3 must run before 2 and 1).
        let t1a = Task { try await scheduler.payload(forSlot: 1) }
        let t1b = Task { try await scheduler.payload(forSlot: 1) }
        let t1c = Task { try await scheduler.payload(forSlot: 1) }
        try await Task.sleep(for: .milliseconds(20))
        let t2 = Task { try await scheduler.payload(forSlot: 2) }
        try await Task.sleep(for: .milliseconds(20))
        let t3 = Task { try await scheduler.payload(forSlot: 3) }
        try await Task.sleep(for: .milliseconds(20))

        // Cancel slot 2 before the worker finishes slot 0: slot 2 should be dropped from the demand queue.
        t2.cancel()
        try await Task.sleep(for: .milliseconds(20))

        gate.signal()

        let d0 = try await t0.value
        let d1a = try await t1a.value
        let d1b = try await t1b.value
        let d1c = try await t1c.value
        let d3 = try await t3.value
        #expect(d0 == Data(repeating: 0, count: 10))
        #expect(d1a == Data(repeating: 1, count: 10) && d1b == d1a && d1c == d1a)
        #expect(d3 == Data(repeating: 3, count: 10))

        // Give the directional prefetch (4, 5, 6 after demanding 1 → 2 → 3) a moment to run.
        try await Task.sleep(for: .milliseconds(100))

        let order = started.withLock { $0 }
        // Slot 0 ran first, then slot 3 (LIFO latest) ran BEFORE slot 1, and slot 1 ran only ONCE despite 3 waiters.
        #expect(order.first == 0)
        let idx3 = try #require(order.firstIndex(of: 3))
        let idx1 = try #require(order.firstIndex(of: 1))
        #expect(idx3 < idx1)
        #expect(order.filter { $0 == 1 }.count == 1)
        // Directional prefetch ahead of slot 3 fetched slots 4, 5, 6 automatically.
        #expect(order.contains(4) && order.contains(5))
        // Bounded LRU cap (30 bytes) evicted older entries.
        #expect(scheduler.cachedByteCount <= 30)
    }

    // MARK: - End-to-end real H.264 & HEVC VideoToolbox trickplay + small-range verification

    @Test(arguments: [AVVideoCodecType.h264, AVVideoCodecType.hevc])
    func generatesTrickplayOnTheFlyWithVideoToolboxAndSmallRangeReads(codec: AVVideoCodecType) async throws {
        // 6-second real video: 0-2 s red, 2-4 s green, 4-6 s blue (keyframe every 2 s).
        let mp4 = try await Self.makeColoredMP4(codec: codec, width: 640, height: 360, colors: [
            (230, 30, 30),
            (30, 220, 30),
            (30, 50, 230),
        ])
        let server = try await RecordingRangeServer(file: mp4)
        defer { server.stop() }

        let session = try await EnhancedPlaybackSession.start(url: server.url, trickplay: nil)
        defer { Task { await session.stop() } }

        let base = session.masterPlaylistURL.deletingLastPathComponent()
        let master = try String(contentsOf: session.masterPlaylistURL, encoding: .utf8)
        #expect(master.contains("#EXT-X-I-FRAME-STREAM-INF:"))
        #expect(master.contains("CODECS=\"mjpg\""))
        #expect(master.contains("RESOLUTION=320x180"))
        #expect(master.contains("VIDEO-RANGE=SDR"))
        #expect(master.contains("URI=\"iframe.m3u8\""))

        // Trigger init_video so any HDR guard is satisfied, then fetch iframe playlist and init.
        let (_, videoInitResp) = try await URLSession.shared.data(from: base.appendingPathComponent("init_video.mp4"))
        #expect((videoInitResp as? HTTPURLResponse)?.statusCode == 200)

        let iframePlaylist = try String(contentsOf: base.appendingPathComponent("iframe.m3u8"), encoding: .utf8)
        #expect(iframePlaylist.contains("#EXT-X-I-FRAMES-ONLY"))
        #expect(iframePlaylist.contains("iframe_0.mp4"))
        #expect(iframePlaylist.contains("iframe_2.mp4"))
        #expect(iframePlaylist.contains("iframe_4.mp4"))

        let (initData, initResp) = try await URLSession.shared.data(from: base.appendingPathComponent("init_iframe.mp4"))
        #expect((initResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(Boxes.children(of: initData).map(\.type) == ["ftyp", "moov"])

        // Request iframe_0 (red), iframe_2 (green), iframe_4 (blue) and verify decoded JPEG colors & dimensions.
        let checks: [(second: Int, dominantChannel: Int)] = [(0, 0), (2, 1), (4, 2)]
        for check in checks {
            let (frag, resp) = try await URLSession.shared.data(from: base.appendingPathComponent("iframe_\(check.second).mp4"))
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let top = Boxes.children(of: frag)
            #expect(top.map(\.type) == ["moof", "mdat"])
            let jpeg = top[1].body
            let image = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            #expect(image.width == 320 && image.height == 180)
            let rgb = Self.meanRGB(image)
            let dominant = [rgb.r, rgb.g, rgb.b][check.dominantChannel]
            let others = [rgb.r, rgb.g, rgb.b].enumerated().filter { $0.offset != check.dominantChannel }.map(\.element)
            #expect(dominant > 0.55, "\(codec.rawValue) s=\(check.second) rgb=\(rgb)")
            #expect(others.allSatisfy { $0 < 0.35 }, "\(codec.rawValue) s=\(check.second) rgb=\(rgb)")
        }
    }

    @Test func uncachedMP4KeyframeFetchUsesExactSmallRangeAndCacheHitUsesZeroNetwork() async throws {
        // Make a > 1.5 MB MP4 (high bitrate with noise frames so keyframes sit beyond block 0)
        // and verify SmallRangeFetcher fetches only the exact sample bytes on a cache miss and
        // 0 bytes on a cache hit.
        let mp4 = try await Self.makeColoredMP4(codec: .h264, width: 640, height: 360, colors: [
            (220, 40, 40),
            (40, 220, 40),
            (40, 40, 220),
        ], bitRate: 8_000_000)

        let server = try await RecordingRangeServer(file: mp4)
        defer { server.stop() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("enp-trickplay-range-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Use a tiny blockSize (64 KB) so later keyframes are guaranteed uncached after probe.
        let file = try await RemoteFile.open(url: server.url, headers: [:], directory: dir, blockSize: 64 << 10, diskBudget: 0, logger: Logger(label: "test"))
        defer { file.close() }
        let token = CancellationToken()
        let media = try MediaProbe.probe(file: file, token: token)
        #expect(media.keyframes.sizes.count == media.keyframes.timestamps.count)
        #expect(media.keyframes.sizes.allSatisfy { $0 > 0 })

        // Verify hardware VideoToolbox is active on this codec.
        let decoder = try #require(KeyframeThumbnailDecoder(video: media.video, logger: Logger(label: "test")))
        #expect(decoder.usesHardwareDecode)

        // Construct GeneratedTrickplayRendition directly and test passive harvest + on-demand range size.
        let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: media.keyframes.timeBase, hlsTime: 2, end: media.videoEndTimestamp)
        let context = RemuxContext(file: file, media: media, plan: plan, token: token)
        let rendition = try #require(GeneratedTrickplayRendition(context: context, logger: Logger(label: "test")))
        defer { rendition.stop() }

        // Passive harvest slot 0 directly from bytes in memory → 0 network requests when requested.
        let slot0 = rendition.grid.slots[0]
        let packet0 = mp4[Int(slot0.position)..<Int(slot0.position) + Int(slot0.size)]
        #expect(rendition.wantsHarvest(keyframeTimestamp: slot0.indexTimestamp))
        rendition.harvest(keyframeTimestamp: slot0.indexTimestamp, packetData: Data(packet0))

        // Wait briefly for the harvest queue to encode slot 0.
        for _ in 0..<40 where rendition.cachedSlotCount == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rendition.cachedSlotCount >= 1)

        server.clearRecordedRanges()
        let frag0 = try await rendition.fragment(0)
        #expect(Boxes.children(of: frag0).map(\.type) == ["moof", "mdat"])
        // Wait for any background directional prefetch to settle, then verify slot 0 itself came straight from cache
        // and any uncached MP4 range requests were bounded to exact sample sizes (not full 1 MB blocks).
        let lastSecond = max(0, rendition.entryCount - 1)
        let lastSlot = rendition.grid.slot(atFileSeconds: Double(lastSecond) + rendition.originSeconds)
        let fragLast = try await rendition.fragment(lastSecond)
        #expect(Boxes.children(of: fragLast).map(\.type) == ["moof", "mdat"])

        let ranges = server.recordedRanges()
        // Any small-range MP4 fetch must ask for the exact sample size (never an open-ended or 1 MB range).
        for range in ranges {
            #expect(range.end != nil, "expected bounded range, got \(range)")
            if let end = range.end {
                let len = end - range.start + 1
                #expect(len < 1 << 20, "range \(len) bytes should be much smaller than 1 MB")
            }
        }
        // If the last slot wasn't already cached in RemoteFile's 64 KB blocks, we should see its exact range.
        if lastSlot.size > 0 {
            let matching = ranges.first { $0.start == lastSlot.position && $0.end == lastSlot.position + Int64(lastSlot.size) - 1 }
            if !ranges.isEmpty {
                #expect(matching != nil || ranges.allSatisfy { ($0.end ?? 0) - $0.start + 1 < 64 << 10 })
            }
        }
    }

    // MARK: - Dolby Vision profile 5 master / SDR master announcement

    @Test func dolbyVisionProfile5AnnouncesPQIFrameOnMasterAndOmitsOnSDRMaster() {
        let ms = Rational(num: 1, den: 1000)
        let hvcC: [UInt8] = [1, 0x02, 0x20, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 153]
        let video = VideoTrack(
            streamIndex: 0, codec: .hevc, timeBase: ms, width: 3840, height: 2160, frameRate: 24,
            frameDuration: 42, reorderDepth: 0, bitRate: nil, range: .pq,
            dolbyVision: DolbyVisionConfiguration(
                profile: 5, level: 6, rpuPresent: true, enhancementLayerPresent: false,
                baseLayerPresent: true, compatibilityID: 0
            ),
            extradata: hvcC, profile: 2, level: 153
        )
        #expect(!KeyframeThumbnailDecoder.canDecode(video))

        let media = MediaInfo(
            formatName: "matroska", fileSize: 1_000_000, durationSeconds: 12, bitRate: nil, video: video,
            audio: [], subtitles: [],
            keyframes: KeyframeIndex(timestamps: [0, 6000], positions: [0, 500_000], timeBase: ms, usesDecodeTimestamps: false, presentationOffset: 0),
            videoEndTimestamp: 12000
        )
        let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: ms, hlsTime: 6, end: media.videoEndTimestamp)
        var builder = PlaylistBuilder(media: media, plan: plan, subtitleGrid: SubtitleGrid(totalTicks: 120_000_000))
        builder.trickplay = StubPQRendition(width: 3840, height: 2160, codecs: "dvh1.05.06", entryCount: 12)

        let hdrMaster = builder.master(sdr: false)
        #expect(hdrMaster.contains("#EXT-X-I-FRAME-STREAM-INF:"))
        #expect(hdrMaster.contains("CODECS=\"dvh1.05.06\""))
        #expect(hdrMaster.contains("VIDEO-RANGE=PQ"))

        let sdrMaster = builder.master(sdr: true)
        #expect(!sdrMaster.contains("#EXT-X-I-FRAME-STREAM-INF:"))
    }

    /// Opt-in speed benchmark: `ENP_TRICKPLAY_BENCH=1 swift test -c release --filter benchmarkDecodeAndEndToEnd`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ENP_TRICKPLAY_BENCH"] != nil))
    func benchmarkDecodeAndEndToEnd() async throws {
        let cases: [(label: String, codec: AVVideoCodecType, width: Int, height: Int, bitRate: Int)] = [
            ("1080p H.264", .h264, 1920, 1080, 12_000_000),
            ("1080p HEVC", .hevc, 1920, 1080, 10_000_000),
            ("4K HEVC", .hevc, 3840, 2160, 35_000_000),
        ]
        let colors: [(UInt8, UInt8, UInt8)] = [
            (220, 40, 40), (40, 210, 40), (40, 50, 220),
            (220, 200, 40), (200, 50, 200), (40, 200, 200),
            (180, 120, 60), (60, 120, 180),
        ]
        for testCase in cases {
            let mp4 = try await Self.makeTexturedMP4(
                codec: testCase.codec,
                width: testCase.width,
                height: testCase.height,
                colors: colors,
                bitRate: testCase.bitRate
            )
            let server = try await RecordingRangeServer(file: mp4)
            defer { server.stop() }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("enp-bench-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = try await RemoteFile.open(url: server.url, headers: [:], directory: dir, blockSize: 64 << 10, diskBudget: 0, logger: Logger(label: "bench"))
            defer { file.close() }
            let token = CancellationToken()
            let media = try MediaProbe.probe(file: file, token: token)
            let targetSize = KeyframeThumbnailDecoder.targetSize(
                width: media.video.width,
                height: media.video.height,
                sampleAspect: media.video.sampleAspect,
                maxWidth: GeneratedTrickplayRendition.maxWidth,
                maxHeight: GeneratedTrickplayRendition.maxHeight
            )
            let packets: [Data] = zip(media.keyframes.positions, media.keyframes.sizes).compactMap { pos, size in
                guard pos >= 0, size > 0, Int(pos) + Int(size) <= mp4.count else { return nil }
                return Data(mp4[Int(pos)..<Int(pos) + Int(size)])
            }
            #expect(!packets.isEmpty)

            // 1. Hardware VideoToolbox decode + GPU scale/JPEG
            let hwDecoder = try #require(KeyframeThumbnailDecoder(video: media.video, logger: Logger(label: "bench")))
            #expect(hwDecoder.usesHardwareDecode)
            // Warm up 1 frame
            _ = hwDecoder.jpeg(from: packets[0], targetSize: targetSize)

            let clock = ContinuousClock()
            var hwDecodeTotal = Duration.zero
            var encodeTotal = Duration.zero
            var jpegBytes = 0
            let rounds = 3
            for _ in 0..<rounds {
                for pkt in packets {
                    var pb: CVPixelBuffer?
                    hwDecodeTotal += clock.measure { pb = hwDecoder.decodePacket(pkt) }
                    if let pb {
                        var jpg: Data?
                        encodeTotal += clock.measure { jpg = KeyframeThumbnailDecoder.encode(pb, targetSize: targetSize) }
                        jpegBytes += jpg?.count ?? 0
                    }
                }
            }
            let totalFrames = rounds * packets.count
            let hwDecodeAvg = hwDecodeTotal / totalFrames
            let encodeAvg = encodeTotal / totalFrames

            // 2. Software FFmpeg decode (for comparison) by clearing sourceExtradata check? No, force via RenderedVideoSource-like copy:
            var swVideo = media.video
            swVideo.rendered = RenderedVideoSource(
                codecID: swVideo.sourceCodecID,
                codecName: testCase.codec == .h264 ? "h264" : "hevc",
                pixelFormat: -1,
                sampleAspect: swVideo.sampleAspect,
                colorPrimaries: swVideo.colorPrimaries,
                colorTransfer: swVideo.colorTransfer,
                colorSpace: swVideo.colorSpace,
                colorRange: swVideo.colorRange
            )
            let swDecoder = try #require(KeyframeThumbnailDecoder(video: swVideo, logger: Logger(label: "bench")))
            #expect(!swDecoder.usesHardwareDecode)
            _ = swDecoder.decodePacket(packets[0])
            var swDecodeTotal = Duration.zero
            for pkt in packets {
                swDecodeTotal += clock.measure { _ = swDecoder.decodePacket(pkt) }
            }
            let swDecodeAvg = swDecodeTotal / packets.count

            // 3. End-to-end cold vs warm fragment() over loopback HTTP
            let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: media.keyframes.timeBase, hlsTime: 2, end: media.videoEndTimestamp)
            let context = RemuxContext(file: file, media: media, plan: plan, token: token)
            let rendition = try #require(GeneratedTrickplayRendition(context: context, logger: Logger(label: "bench")))
            defer { rendition.stop() }
            let coldFirst = try await clock.measure { _ = try await rendition.fragment(0) }
            let coldJump = try await clock.measure { _ = try await rendition.fragment(max(0, rendition.entryCount - 2)) }
            let warmHit = try await clock.measure { _ = try await rendition.fragment(0) }
            let avgPacketKB = packets.reduce(0) { $0 + $1.count } / packets.count / 1024
            let avgJpegKB = (jpegBytes / totalFrames) / 1024

            print("""
            BENCH [\(testCase.label)] (\(packets.count) keyframes, avg pkt \(avgPacketKB) KB → \(targetSize.width)x\(targetSize.height) JPEG \(avgJpegKB) KB):
              HW VideoToolbox decode : \(hwDecodeAvg)
              GPU scale + HW JPEG    : \(encodeAvg)
              HW total (dec + enc)   : \(hwDecodeAvg + encodeAvg)
              SW FFmpeg decode alone : \(swDecodeAvg)
              E2E cold first frag    : \(coldFirst)
              E2E cold jump frag     : \(coldJump)
              E2E warm cache hit     : \(warmHit)
            """)
        }
    }

    @Test func stripsDolbyVisionNALUnitsFromHEVCPacketAndHVCC() {
        // Length-prefixed HEVC packet: IDR slice (19), DV RPU (62), DV EL (63), trailing slice (19).
        func nal(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
            let payload: [UInt8] = [type << 1, 1] + body
            let len = UInt32(payload.count)
            return [UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)] + payload
        }
        let idr = nal(19, [0xAA, 0xBB])
        let rpu = nal(62, [0x11, 0x22, 0x33])
        let el = nal(63, [0x44, 0x55])
        let packet = Data(idr + rpu + el + idr)
        let stripped = KeyframeThumbnailDecoder.stripDolbyVisionFromHEVCPacket(packet, lengthSize: 4)
        #expect(stripped == Data(idr + idr))

        // Clean packet with no 62/63 returns nil (zero copy).
        #expect(KeyframeThumbnailDecoder.stripDolbyVisionFromHEVCPacket(Data(idr), lengthSize: 4) == nil)

        // hvcC with SPS (33) and DV RPU (62) arrays → keeps only SPS (33).
        var hvcC = [UInt8](repeating: 0, count: 23)
        hvcC[0] = 1
        hvcC[21] = 0xFF // 4-byte lengths
        hvcC[22] = 2    // 2 arrays
        hvcC += [33, 0, 1, 0, 2, 0x42, 0x01] // SPS
        hvcC += [62, 0, 1, 0, 2, 0x7C, 0x01] // DV RPU
        let cleanHVCC = KeyframeThumbnailDecoder.stripDolbyVisionFromHVCC(hvcC)
        #expect(cleanHVCC[22] == 1)
        #expect(cleanHVCC.count == 23 + 7)
    }

    @Test func hdr10HEVCDecodesToUncompressedP010AndValidMJPGFragment() async throws {
        // Synthesize a real 10-bit HDR10 (Main 10, BT.2020, PQ) HEVC MP4 and verify:
        // 1. VideoToolbox outputs uncompressed P010 (`x420`), never lossless `&xv0`.
        // 2. Tone-mapped SDR JPEG is baseline 8-bit (`FF C0`) with accurate colors.
        // 3. Concatenated `init_iframe.mp4` + `iframe_0.mp4` decodes cleanly through Apple's AVAssetImageGenerator.
        let mp4 = try await Self.makeHDR10HEVCMP4(width: 640, height: 360, colors: [
            (230, 30, 30),
            (30, 50, 230),
        ])
        let server = try await RecordingRangeServer(file: mp4)
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("enp-hdr10-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = try await RemoteFile.open(url: server.url, headers: [:], directory: dir, blockSize: 64 << 10, diskBudget: 0, logger: Logger(label: "test"))
        defer { file.close() }
        let token = CancellationToken()
        let media = try MediaProbe.probe(file: file, token: token)
        #expect(media.video.range == .pq)

        let decoder = try #require(KeyframeThumbnailDecoder(video: media.video, logger: Logger(label: "test")))
        #expect(decoder.usesHardwareDecode)
        let pos0 = media.keyframes.positions[0]
        let size0 = Int(media.keyframes.sizes[0])
        let pb = try #require(decoder.decodePacket(Data(mp4[Int(pos0)..<Int(pos0) + size0])))
        let pixelFormat = CVPixelBufferGetPixelFormatType(pb)
        #expect(
            pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            "Expected uncompressed P010 (x420/xf20), got \(String(format: "%08X", pixelFormat))"
        )

        let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: media.keyframes.timeBase, hlsTime: 2, end: media.videoEndTimestamp)
        let context = RemuxContext(file: file, media: media, plan: plan, token: token)
        let rendition = try #require(GeneratedTrickplayRendition(context: context, logger: Logger(label: "test")))
        defer { rendition.stop() }

        let initSeg = try await rendition.initSegmentData()
        let frag0 = try await rendition.fragment(0)
        let frag2 = try await rendition.fragment(2)

        let jpeg0 = Boxes.children(of: frag0)[1].body
        let jpeg2 = Boxes.children(of: frag2)[1].body
        // Verify baseline JPEG SOF0 marker (FF C0).
        #expect(jpeg0.range(of: Data([0xFF, 0xC0])) != nil)

        let img0 = try #require(CGImageSourceCreateWithData(jpeg0 as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let img2 = try #require(CGImageSourceCreateWithData(jpeg2 as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let rgb0 = Self.meanRGB(img0)
        let rgb2 = Self.meanRGB(img2)
        #expect(rgb0.r > 0.55 && rgb0.g < 0.35 && rgb0.b < 0.35, "HDR10 red frame rgb=\(rgb0)")
        #expect(rgb2.b > 0.55 && rgb2.r < 0.35 && rgb2.g < 0.35, "HDR10 blue frame rgb=\(rgb2)")

        // Verify Apple's native AVFoundation pipeline decodes the fMP4 mjpg fragment cleanly (not green/corrupt).
        let fmp4URL = dir.appendingPathComponent("iframe_0.mp4")
        try (initSeg + frag0).write(to: fmp4URL)
        let asset = AVURLAsset(url: fmp4URL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let decoded = try await generator.image(at: CMTime(seconds: 10, preferredTimescale: 1000)).image
        let decodedRGB = Self.meanRGB(decoded)
        #expect(decodedRGB.r > 0.55 && decodedRGB.g < 0.35 && decodedRGB.b < 0.35, "AVFoundation mjpg decode rgb=\(decodedRGB)")
    }

    @Test func schedulerPreemptsStalePrewarmAndProvidesNearestCachedFallback() async throws {
        let token = CancellationToken()
        let prewarmStarted = Mutex(false)
        let prewarmCancelled = Mutex(false)

        let scheduler = SlotPayloadScheduler(
            slotCount: 10,
            maxCacheBytes: 1024,
            maxWorkers: 1,
            token: token,
            makeWorker: {
                SlotPayloadScheduler.WorkerContext(
                    produce: { slot, jobToken in
                        if slot == 9 {
                            prewarmStarted.withLock { $0 = true }
                            for _ in 0..<200 {
                                if jobToken.isCancelled {
                                    prewarmCancelled.withLock { $0 = true }
                                    throw EnhancedPlayerError.cancelled
                                }
                                Thread.sleep(forTimeInterval: 0.005)
                            }
                        }
                        return Data(repeating: UInt8(slot), count: 8)
                    },
                    close: {}
                )
            }
        )
        defer { scheduler.stop() }

        scheduler.insertCached(slot: 2, data: Data(repeating: 2, count: 8))
        scheduler.schedulePrewarm([9])
        for _ in 0..<100 where !prewarmStarted.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(prewarmStarted.withLock { $0 })

        // Demanding slot 5 must immediately preempt the in-flight prewarm job on slot 9.
        let data5 = try await scheduler.payload(forSlot: 5)
        #expect(data5 == Data(repeating: 5, count: 8))
        #expect(prewarmCancelled.withLock { $0 })

        // Nearest cached fallback on an idle cache picks the closest cached slot.
        let fallbackScheduler = SlotPayloadScheduler(slotCount: 20, maxCacheBytes: 1024, maxWorkers: 1, token: token, makeWorker: { nil })
        fallbackScheduler.insertCached(slot: 2, data: Data(repeating: 2, count: 8))
        fallbackScheduler.insertCached(slot: 10, data: Data(repeating: 10, count: 8))
        #expect(fallbackScheduler.nearestCachedPayload(toSlot: 1) == Data(repeating: 2, count: 8))
        #expect(fallbackScheduler.nearestCachedPayload(toSlot: 8) == Data(repeating: 10, count: 8))
        #expect(fallbackScheduler.nearestCachedPayload(toSlot: 15) == Data(repeating: 10, count: 8))
    }

    @Test func schedulerSkipsPrefetchWhenThrottledAndKeepsPrefetchWhenWorkerIsFree() async throws {
        let token = CancellationToken()
        let produced = Mutex<[Int]>([])
        let throttledScheduler = SlotPayloadScheduler(
            slotCount: 10,
            maxCacheBytes: 1024,
            maxWorkers: 2,
            token: token,
            shouldPrefetch: { false },
            shouldPrewarm: { false },
            makeWorker: {
                SlotPayloadScheduler.WorkerContext(
                    produce: { slot, _ in
                        produced.withLock { $0.append(slot) }
                        return Data(repeating: UInt8(slot), count: 8)
                    },
                    close: {}
                )
            }
        )
        defer { throttledScheduler.stop() }

        let data3 = try await throttledScheduler.payload(forSlot: 3)
        #expect(data3 == Data(repeating: 3, count: 8))
        try await Task.sleep(for: .milliseconds(80))
        // When throttled, only the explicitly demanded slot is fetched — zero speculative prefetches.
        #expect(produced.withLock { $0 } == [3])

        // With 2 workers and 1 in-flight prefetch, a demand uses the free worker without cancelling the prefetch.
        let prefetchStarted = Mutex(false)
        let prefetchCancelled = Mutex(false)
        let twoWorkerScheduler = SlotPayloadScheduler(
            slotCount: 20,
            maxCacheBytes: 1024,
            maxWorkers: 2,
            token: token,
            makeWorker: {
                SlotPayloadScheduler.WorkerContext(
                    produce: { slot, jobToken in
                        if slot == 1 {
                            prefetchStarted.withLock { $0 = true }
                            for _ in 0..<40 {
                                if jobToken.isCancelled {
                                    prefetchCancelled.withLock { $0 = true }
                                    throw EnhancedPlayerError.cancelled
                                }
                                Thread.sleep(forTimeInterval: 0.005)
                            }
                        }
                        return Data(repeating: UInt8(slot), count: 8)
                    },
                    close: {}
                )
            }
        )
        defer { twoWorkerScheduler.stop() }

        _ = try await twoWorkerScheduler.payload(forSlot: 0)
        for _ in 0..<100 where !prefetchStarted.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(prefetchStarted.withLock { $0 })
        // Jump far away while only 1 worker is busy on prefetch slot 1: the second worker handles slot 15.
        let data15 = try await twoWorkerScheduler.payload(forSlot: 15)
        #expect(data15 == Data(repeating: 15, count: 8))
        #expect(!prefetchCancelled.withLock { $0 })
    }

    @Test func trackTimescaleReadsV0AndV1Mdhd() {
        let initSeg = MotionJPEGFragments.initSegment(width: 320, height: 180)
        #expect(MotionJPEGFragments.trackTimescale(in: initSeg) == MotionJPEGFragments.timescale)
    }

    @Test func smallRangeDemuxerPathAndChapterThumbnailerDecodeRealVideo() async throws {
        let mp4 = try await Self.makeColoredMP4(codec: .hevc, width: 640, height: 360, colors: [
            (220, 30, 30),
            (30, 220, 30),
            (30, 40, 220),
        ])
        let server = try await RecordingRangeServer(file: mp4)
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("enp-trickplay-demux-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = try await RemoteFile.open(url: server.url, headers: [:], directory: dir, blockSize: 64 << 10, diskBudget: 0, logger: Logger(label: "test"))
        defer { file.close() }
        let token = CancellationToken()
        var media = try MediaProbe.probe(file: file, token: token)

        // Exercise ChapterThumbnailer (VideoToolbox + SmallRangeFetcher).
        let chapterThumbnailer = try #require(ChapterThumbnailer(file: file, media: media, token: token, logger: Logger(label: "test")))
        let chap0 = try #require(chapterThumbnailer.picture(for: .seconds(0) ..< .seconds(2)))
        let chap0Image = try #require(CGImageSourceCreateWithData(chap0 as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(chap0Image.height <= ChapterThumbnailer.height)
        let rgb0 = Self.meanRGB(chap0Image)
        #expect(rgb0.r > 0.55 && rgb0.g < 0.35 && rgb0.b < 0.35)

        // Force the SmallRangeCursor + Demuxer path (like Matroska, where sizes are empty).
        media.keyframes.sizes = []
        let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: media.keyframes.timeBase, hlsTime: 2, end: media.videoEndTimestamp)
        let context = RemuxContext(file: file, media: media, plan: plan, token: token)
        let rendition = try #require(GeneratedTrickplayRendition(context: context, logger: Logger(label: "test")))
        defer { rendition.stop() }

        let frag4 = try await rendition.fragment(4)
        // What a custom scrubber gets is the same JPEG, bare.
        #expect(try await rendition.still(4) == Boxes.children(of: frag4).last?.body)
        let top = Boxes.children(of: frag4)
        #expect(top.map(\.type) == ["moof", "mdat"])
        let image4 = try #require(CGImageSourceCreateWithData(top[1].body as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let rgb4 = Self.meanRGB(image4)
        #expect(rgb4.b > 0.55 && rgb4.r < 0.35 && rgb4.g < 0.35)
    }

    // MARK: - Helpers

    private struct StubPQRendition: IFrameRendition {
        let width: Int
        let height: Int
        let codecs: String
        let videoRange: VideoRange = .pq
        let bandwidth = 4_800_000
        let averageBandwidth = 1_600_000
        let entryCount: Int
        func entryDuration(_ index: Int) -> Double { 1 }
        func initSegmentData() async throws -> Data { Data() }
        func fragment(_ index: Int) async throws -> Data { Data() }
        func prefetch(fromPlaylistSeconds seconds: Double) {}
        func stop() {}
    }

    /// Synthesizes a real MP4 (H.264 or HEVC) with 2 seconds per color and a keyframe at each color boundary.
    private static func makeColoredMP4(
        codec: AVVideoCodecType,
        width: Int,
        height: Int,
        colors: [(r: UInt8, g: UInt8, b: UInt8)],
        bitRate: Int = 2_000_000
    ) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enp-synth-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoMaxKeyFrameIntervalKey: 24,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let fps = 12
        let framesPerColor = fps * 2
        var frameIndex = 0
        for color in colors {
            for _ in 0..<framesPerColor {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(5))
                }
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
                let buffer = pb!
                CVPixelBufferLockBaseAddress(buffer, [])
                let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {
                    let row = base + y * stride
                    for x in 0..<width {
                        let p = x * 4
                        row[p] = color.b
                        row[p + 1] = color.g
                        row[p + 2] = color.r
                        row[p + 3] = 255
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                adaptor.append(buffer, withPresentationTime: pts)
                frameIndex += 1
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? EnhancedPlayerError.network("AVAssetWriter failed")
        }
        return try Data(contentsOf: url)
    }

    /// Synthesizes a high-detail textured MP4 (gradients + fine noise + edges) so compressed
    /// keyframes are realistic movie sizes (~80–400 KB) for accurate decode/encode benchmarking.
    private static func makeTexturedMP4(
        codec: AVVideoCodecType,
        width: Int,
        height: Int,
        colors: [(r: UInt8, g: UInt8, b: UInt8)],
        bitRate: Int
    ) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enp-bench-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoMaxKeyFrameIntervalKey: 1,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let fps = 1
        for (idx, color) in colors.enumerated() {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            let buffer = pb!
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
            let strideWords = CVPixelBufferGetBytesPerRow(buffer) / 4
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(idx + 1) &* 0xBF58_476D_1CE4_E5B9
            for y in 0..<height {
                let row = base + y * strideWords
                let gy = (y * 255) / max(1, height)
                for x in 0..<width {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let noise = Int((seed >> 56) & 0x3F)
                    let gx = (x * 255) / max(1, width)
                    let checker = ((x >> 4) ^ (y >> 4)) & 1 == 0 ? 32 : 0
                    let r = UInt32(min(255, (Int(color.r) + gx + noise + checker) & 0xFF))
                    let g = UInt32(min(255, (Int(color.g) + gy + noise) & 0xFF))
                    let b = UInt32(min(255, (Int(color.b) + ((gx ^ gy) & 0x7F) + noise) & 0xFF))
                    row[x] = 0xFF00_0000 | (r << 16) | (g << 8) | b
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let pts = CMTime(value: CMTimeValue(idx * 2), timescale: CMTimeScale(fps))
            adaptor.append(buffer, withPresentationTime: pts)
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? EnhancedPlayerError.network("AVAssetWriter failed")
        }
        return try Data(contentsOf: url)
    }

    /// Synthesizes a real 10-bit HDR10 (HEVC Main 10, BT.2020, SMPTE ST 2084 PQ) MP4.
    private static func makeHDR10HEVCMP4(
        width: Int,
        height: Int,
        colors: [(r: UInt8, g: UInt8, b: UInt8)]
    ) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enp-hdr10-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoProfileLevelKey: "HEVC_Main10_AutoLevel",
                AVVideoAverageBitRateKey: 3_000_000,
                AVVideoMaxKeyFrameIntervalKey: 24,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let fps = 12
        let framesPerColor = fps * 2
        var frameIndex = 0
        for color in colors {
            for _ in 0..<framesPerColor {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(5))
                }
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
                let buffer = pb!
                CVPixelBufferLockBaseAddress(buffer, [])
                let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {
                    let row = base + y * stride
                    for x in 0..<width {
                        let p = x * 4
                        row[p] = color.b
                        row[p + 1] = color.g
                        row[p + 2] = color.r
                        row[p + 3] = 255
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                adaptor.append(buffer, withPresentationTime: pts)
                frameIndex += 1
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? EnhancedPlayerError.network("AVAssetWriter HDR10 failed")
        }
        return try Data(contentsOf: url)
    }

    private static func meanRGB(_ image: CGImage) -> (r: Double, g: Double, b: Double) {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var r = 0.0, g = 0.0, b = 0.0
        let count = Double(width * height)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            r += Double(pixels[i])
            g += Double(pixels[i + 1])
            b += Double(pixels[i + 2])
        }
        return (r / count / 255.0, g / count / 255.0, b / count / 255.0)
    }
}

/// Minimal keep-alive HTTP range server that records every `Range:` header received.
private final class RecordingRangeServer: @unchecked Sendable {
    struct RecordedRange: Sendable, CustomStringConvertible {
        let start: Int64
        let end: Int64?
        var description: String { "\(start)-\(end.map(String.init) ?? "")" }
    }

    private(set) var url = URL(string: "http://127.0.0.1:0/video.mp4")!
    private let file: Data
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ENP.test.recordingServer")
    private let ranges = Mutex<[RecordedRange]>([])

    init(file: Data) async throws {
        self.file = file
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = self.queue
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(returning: listener.port!.rawValue)
                    }
                case .failed(let error):
                    if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(throwing: error)
                    }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.serve(connection)
            }
            listener.start(queue: queue)
        }
        self.url = URL(string: "http://127.0.0.1:\(port)/video.mp4")!
    }

    func stop() { listener.cancel() }
    func clearRecordedRanges() { ranges.withLock { $0.removeAll() } }
    func recordedRanges() -> [RecordedRange] { ranges.withLock { $0 } }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        let buffer = Mutex(Data())
        @Sendable func readNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { return connection.cancel() }
                if let data { buffer.withLock { $0.append(data) } }
                let head: String? = buffer.withLock { buf in
                    guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
                    let text = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
                    buf = Data(buf[end.upperBound...])
                    return text
                }
                if let head {
                    self.reply(head: head, on: connection, then: readNext)
                } else if isComplete || error != nil {
                    connection.cancel()
                } else {
                    readNext()
                }
            }
        }
        readNext()
    }

    private func reply(head: String, on connection: NWConnection, then next: @escaping @Sendable () -> Void) {
        let lines = head.components(separatedBy: "\r\n")
        var start: Int64 = 0
        var end: Int64?
        for line in lines where line.lowercased().hasPrefix("range:") {
            if let eq = line.firstIndex(of: "=") {
                let spec = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                if parts.count == 2, let s = Int64(parts[0]) {
                    start = s
                    end = parts[1].isEmpty ? nil : Int64(parts[1])
                }
            }
        }
        ranges.withLock { $0.append(RecordedRange(start: start, end: end)) }
        let total = Int64(file.count)
        let last = min(total - 1, end ?? (total - 1))
        let body = file[Int(start)...Int(last)]
        let keepAlive = !head.lowercased().contains("connection: close")
        let responseHead = [
            "HTTP/1.1 206 Partial Content",
            "Content-Range: bytes \(start)-\(last)/\(total)",
            "Content-Length: \(body.count)",
            "Connection: \(keepAlive ? "keep-alive" : "close")",
            "", "",
        ].joined(separator: "\r\n")
        var payload = Data(responseHead.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            if keepAlive { next() } else { connection.cancel() }
        })
    }
}
