import CoreVideo
import EPLibavcodec
import EPLibavutil
import Foundation
import Logging
import Network
import PixelInterleave
import Testing
@testable import EnhancedNativePlayer

@Suite(.serialized)
struct SecurityTests {
    // MARK: - 1. Cross-Origin Redirect Credential Stripping (RangeConnection + RemoteFile)

    @Test func remoteFileStripsCredentialsAcrossCachedCrossOriginRedirect() async throws {
        let blockSize = 64 << 10
        // 40 blocks (> reach=16) so lookup and small-range reads open fresh connections to cached `target`.
        let fileData = Data((0..<(blockSize * 40)).map { UInt8($0 % 251) })

        let targetServer = try await HeaderCapturingServer(mode: .serveFile(fileData))
        defer { targetServer.stop() }
        let originServer = try await HeaderCapturingServer(mode: .redirect(to: targetServer.url))
        defer { originServer.stop() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-sec-redirect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let headers = [
            "Authorization": "Bearer SUPER_SECRET_TOKEN",
            "Cookie": "session=SECRET_COOKIE",
            "X-Emby-Token": "SECRET_EMBY_TOKEN",
            "X-Plex-Token": "SECRET_PLEX_TOKEN",
            "User-Agent": "TestClient/1.0",
        ]

        // 1. Initial open hits originServer (with credentials), redirects to targetServer (without credentials).
        let remote = try await RemoteFile.open(
            url: originServer.url,
            headers: headers,
            directory: dir,
            blockSize: blockSize,
            diskBudget: 0,
            logger: Logger(label: "test")
        )
        defer { remote.close() }

        // 2. Subsequent RemoteFile block fetch goes directly to cached `target` (targetServer) — must still strip credentials!
        let reader = remote.makeReader(role: .lookup)
        defer { remote.closeReader(reader) }
        let block35 = try remote.block(35, for: reader, token: CancellationToken())
        #expect(block35 == fileData[(35 * blockSize)..<(36 * blockSize)])

        // 3. Subsequent SmallRangeFetcher read also uses cached `target` — must also strip credentials!
        let small = remote.makeSmallRangeFetcher()
        defer { small.close() }
        let smallSlice = try small.read(offset: Int64(blockSize * 25), end: Int64(blockSize * 25 + 1024), token: CancellationToken())
        #expect(smallSlice == fileData[(25 * blockSize)..<(25 * blockSize + 1024)])

        // Origin received credentials on initial request.
        #expect(originServer.capturedHeads.count >= 1)
        #expect(originServer.capturedHeads[0].contains("Bearer SUPER_SECRET_TOKEN"))

        // Target (cross-origin) must NEVER have received any credentials on ANY request (initial, cached RemoteFile, or SmallRangeFetcher).
        #expect(targetServer.capturedHeads.count >= 3)
        for head in targetServer.capturedHeads {
            #expect(!head.localizedCaseInsensitiveContains("SUPER_SECRET_TOKEN"))
            #expect(!head.localizedCaseInsensitiveContains("SECRET_COOKIE"))
            #expect(!head.localizedCaseInsensitiveContains("SECRET_EMBY_TOKEN"))
            #expect(!head.localizedCaseInsensitiveContains("SECRET_PLEX_TOKEN"))
            #expect(!head.localizedCaseInsensitiveContains("authorization:"))
            #expect(!head.localizedCaseInsensitiveContains("cookie:"))
            #expect(head.contains("User-Agent: TestClient/1.0"))
        }
    }

    @Test func headerSanitizerRejectsCRLFAndDowngrades() {
        let httpsOrigin = URL(string: "https://media.example.com/video.mkv")!
        let httpSameHost = URL(string: "http://media.example.com/video.mkv")!
        let httpsSameOrigin = URL(string: "https://media.example.com:443/sub.srt")!
        let otherOrigin = URL(string: "https://cdn.other.example/sub.srt")!

        let headers = [
            "Authorization": "Bearer SECRET",
            "X-Emby-Token": "TOKEN",
            "User-Agent": "Player/1.0",
            "Bad-Value": "ok\r\nX-Injected: evil",
            "Bad\r\nName": "value",
            "Bad:Name": "value",
        ]

        // Same origin keeps auth headers, drops CRLF/malformed headers.
        let same = HTTPHeaderSanitizer.filtered(headers, for: httpsSameOrigin, origin: httpsOrigin)
        let sameDict = Dictionary(uniqueKeysWithValues: same)
        #expect(sameDict["Authorization"] == "Bearer SECRET")
        #expect(sameDict["X-Emby-Token"] == "TOKEN")
        #expect(sameDict["User-Agent"] == "Player/1.0")
        #expect(sameDict["Bad-Value"] == nil)
        #expect(sameDict["Bad\r\nName"] == nil)
        #expect(sameDict["Bad:Name"] == nil)

        // Cross-origin drops auth/custom headers, keeps safe headers.
        let cross = Dictionary(uniqueKeysWithValues: HTTPHeaderSanitizer.filtered(headers, for: otherOrigin, origin: httpsOrigin))
        #expect(cross["Authorization"] == nil)
        #expect(cross["X-Emby-Token"] == nil)
        #expect(cross["User-Agent"] == "Player/1.0")

        // HTTPS -> HTTP downgrade drops auth/custom headers even on same host.
        let downgrade = Dictionary(uniqueKeysWithValues: HTTPHeaderSanitizer.filtered(headers, for: httpSameHost, origin: httpsOrigin))
        #expect(downgrade["Authorization"] == nil)
        #expect(downgrade["X-Emby-Token"] == nil)
        #expect(downgrade["User-Agent"] == "Player/1.0")
    }

    // MARK: - 2. AuxiliaryHTTP Cross-Origin, Redirect, Scheme & Streaming Size Enforcement

    @Test func auxiliaryHTTPStripsCrossOriginHeadersAndBlocksFileRedirects() async throws {
        let srtBody = Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
        let thirdParty = try await HeaderCapturingServer(mode: .serveOK(srtBody))
        defer { thirdParty.stop() }
        let redirectToThirdParty = try await HeaderCapturingServer(mode: .redirect(to: thirdParty.url))
        defer { redirectToThirdParty.stop() }

        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("enp-secret-\(UUID().uuidString).txt")
        try Data("LOCAL_SECRET".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let redirectToFile = try await HeaderCapturingServer(mode: .redirect(to: tempFile))
        defer { redirectToFile.stop() }

        let headers = [
            "Authorization": "Bearer MEDIA_SECRET",
            "X-Emby-Token": "EMBY_SECRET",
            "User-Agent": "Player/1.0",
        ]

        // Direct fetch to a different origin than `originURL` must not send auth headers.
        let data1 = try await AuxiliaryHTTP.fetch(thirdParty.url, headers: headers, originURL: redirectToThirdParty.url, maxBytes: 1024)
        #expect(data1 == srtBody)

        // Same-origin fetch that redirects to thirdParty must strip auth headers on the redirect hop.
        let data2 = try await AuxiliaryHTTP.fetch(redirectToThirdParty.url, headers: headers, originURL: redirectToThirdParty.url, maxBytes: 1024)
        #expect(data2 == srtBody)

        #expect(thirdParty.capturedHeads.count == 2)
        for head in thirdParty.capturedHeads {
            #expect(!head.localizedCaseInsensitiveContains("MEDIA_SECRET"))
            #expect(!head.localizedCaseInsensitiveContains("EMBY_SECRET"))
            #expect(!head.localizedCaseInsensitiveContains("authorization:"))
        }

        // HTTP redirect to file:// must be refused.
        await #expect(throws: (any Error).self) {
            _ = try await AuxiliaryHTTP.fetch(redirectToFile.url, headers: headers, originURL: redirectToFile.url, maxBytes: 1024)
        }

        // Unsupported schemes (e.g. data:) must be rejected.
        let dataURL = URL(string: "data:text/plain,hello")!
        await #expect(throws: AuxiliaryHTTP.FetchError.self) {
            _ = try await AuxiliaryHTTP.fetch(dataURL, headers: headers, originURL: nil, maxBytes: 1024)
        }

        // Streaming size limit rejects oversized response.
        let largeBody = Data(repeating: 0x41, count: 64 * 1024)
        let largeServer = try await HeaderCapturingServer(mode: .serveOK(largeBody))
        defer { largeServer.stop() }
        await #expect(throws: AuxiliaryHTTP.FetchError.self) {
            _ = try await AuxiliaryHTTP.fetch(largeServer.url, headers: [:], originURL: largeServer.url, maxBytes: 4096)
        }
    }

    // MARK: - 3. HLS Master Playlist Injection Prevention

    @Test func playlistBuilderSanitizesNewlinesAndControlCharactersInTrackMetadata() {
        let ms = Rational(num: 1, den: 1000)
        let video = VideoTrack(
            streamIndex: 0, codec: .h264, timeBase: ms, width: 1920, height: 1080, frameRate: 24,
            frameDuration: 42, reorderDepth: 0, bitRate: nil, range: .sdr, dolbyVision: nil,
            extradata: [], profile: 100, level: 40
        )
        let maliciousTitle = "English\"\r\n#EXT-X-STREAM-INF:BANDWIDTH=1\nhttps://attacker.example/evil.m3u8\u{2028}#EXT-X-KEY:METHOD=NONE\0"
        let audio = AudioTrack(
            index: 0, streamIndex: 1, codecID: 0, codecName: "aac", profile: 0, profileName: nil,
            timeBase: ms, startTime: 0, sampleRate: 48000, channels: 2, bitsPerRawSample: 0,
            language: "eng", title: maliciousTitle, bitRate: nil, isDefault: true, isAtmos: false,
            delivery: .copy, extradata: []
        )
        let media = MediaInfo(
            formatName: "matroska", fileSize: 1_000_000, durationSeconds: 12, bitRate: nil,
            video: video, audio: [audio], subtitles: [],
            keyframes: KeyframeIndex(timestamps: [0, 6000], positions: [0, 1], timeBase: ms, usesDecodeTimestamps: false, presentationOffset: 0),
            videoEndTimestamp: 12000
        )
        let plan = SegmentPlan(keyframes: media.keyframes.timestamps, timeBase: ms, hlsTime: 6, end: media.videoEndTimestamp)
        let builder = PlaylistBuilder(media: media, plan: plan, subtitleGrid: SubtitleGrid(totalTicks: 120_000_000))
        let master = builder.master()

        let lines = master.components(separatedBy: "\n")
        // Must have exactly one #EXT-X-MEDIA line and one #EXT-X-STREAM-INF line (the real video variant).
        #expect(lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") }.count == 1)
        #expect(lines.filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }.count == 1)
        #expect(!lines.contains { $0.hasPrefix("https://attacker.example") })
        #expect(!lines.contains { $0.hasPrefix("#EXT-X-KEY:") })
        #expect(!master.contains("\r"))
        #expect(!master.contains("\0"))
        #expect(!master.contains("\u{2028}"))
    }

    // MARK: - 4. URL Redaction in Errors and Logs

    @Test func errorDescriptionsRedactQueryTokensAndUserinfo() {
        let secretURL = URL(string: "https://alice:s3cr3t@media.example.com:8443/library/movie.mkv?api_key=TOP_SECRET_KEY&X-Plex-Token=PLEX123#frag")!

        let httpError = EnhancedPlayerError.http(status: 403, url: secretURL)
        let rangeError = EnhancedPlayerError.rangeRequestsUnsupported(secretURL)
        let subError = EnhancedPlayerError.subtitleTooLarge(secretURL)
        let urlError = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: secretURL])

        for text in [
            httpError.localizedDescription,
            "\(httpError)",
            httpError.logDescription,
            rangeError.localizedDescription,
            "\(rangeError)",
            subError.logDescription,
            urlError.logDescription,
        ] {
            #expect(!text.contains("TOP_SECRET_KEY"))
            #expect(!text.contains("PLEX123"))
            #expect(!text.contains("s3cr3t"))
            #expect(!text.contains("alice"))
            #expect(!text.contains("frag"))
        }
        #expect(httpError.logDescription.contains("https://media.example.com:8443/…/movie.mkv"))
    }

    // MARK: - 5. PixelBufferConverter & PixelInterleave Bounds / Stride / Odd Dimensions

    @Test func pixelBufferConverterRejectsMalformedStridesAndHandlesOddDimensions() {
        let source = RenderedVideoSource(
            codecID: AV_CODEC_ID_AV1.rawValue, codecName: "av1", pixelFormat: AV_PIX_FMT_YUV420P.rawValue,
            sampleAspect: Rational(num: 1, den: 1), colorPrimaries: 1, colorTransfer: 1, colorSpace: 1, colorRange: 1
        )
        let converter = PixelBufferConverter(source: source)

        // Overflow-safe bytesPerFrame.
        #expect(PixelBufferConverter.bytesPerFrame(width: Int.max, height: Int.max, pixelFormat: AV_PIX_FMT_YUV420P10LE.rawValue) == Int.max)
        #expect(PixelBufferConverter.bytesPerFrame(width: -10, height: 100, pixelFormat: AV_PIX_FMT_YUV420P.rawValue) == 0)

        // Negative linesize must be rejected safely (not cast to huge unsigned size_t).
        let frame = av_frame_alloc()!
        defer {
            var p: UnsafeMutablePointer<AVFrame>? = frame
            av_frame_free(&p)
        }
        frame.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        frame.pointee.width = 16
        frame.pointee.height = 16
        var dummy = [UInt8](repeating: 0x80, count: 1024)
        dummy.withUnsafeMutableBufferPointer { buf in
            frame.pointee.data.0 = buf.baseAddress
            frame.pointee.data.1 = buf.baseAddress
            frame.pointee.data.2 = buf.baseAddress
            frame.pointee.linesize.0 = -16
            frame.pointee.linesize.1 = 8
            frame.pointee.linesize.2 = 8
            #expect(converter.pixelBuffer(for: frame) == nil)

            // Too-small stride must be rejected.
            frame.pointee.linesize.0 = 4
            #expect(converter.pixelBuffer(for: frame) == nil)

            // Nil plane pointer must be rejected.
            frame.pointee.linesize.0 = 16
            frame.pointee.data.2 = nil
            #expect(converter.pixelBuffer(for: frame) == nil)
        }

        // Oversized dimensions must be rejected.
        let huge = av_frame_alloc()!
        defer {
            var p: UnsafeMutablePointer<AVFrame>? = huge
            av_frame_free(&p)
        }
        huge.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        huge.pointee.width = 32768
        huge.pointee.height = 32768
        #expect(converter.pixelBuffer(for: huge) == nil)

        // Odd-dimension 8-bit frame must convert cleanly without OOB write.
        let odd = av_frame_alloc()!
        defer {
            var p: UnsafeMutablePointer<AVFrame>? = odd
            av_frame_free(&p)
        }
        odd.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        odd.pointee.width = 17
        odd.pointee.height = 15
        #expect(av_frame_get_buffer(odd, 0) == 0)
        #expect(converter.pixelBuffer(for: odd) != nil)
    }

    @Test func pixelInterleaveGuardsInvalidBitsAndShortStrides() {
        var src = [UInt16](repeating: 0x0123, count: 32)
        var dst = [UInt16](repeating: 0xBEEF, count: 64)
        // Invalid bits (0 and 17) must be no-ops without UB or mutating dst.
        pi_shift_16(&src, 32, &dst, 32, 8, 2, 0)
        pi_shift_16(&src, 32, &dst, 32, 8, 2, 17)
        pi_interleave_16(&src, 32, &src, 32, &dst, 64, 8, 2, 0)
        pi_interleave_16(&src, 32, &src, 32, &dst, 64, 8, 2, 17)
        // Too-short dstStride must be a no-op.
        pi_shift_16(&src, 32, &dst, 4, 8, 2, 10)
        pi_interleave_16(&src, 32, &src, 32, &dst, 16, 8, 2, 10)
        #expect(dst.allSatisfy { $0 == 0xBEEF })
    }

    // MARK: - 6. HDRStaticMetadata Zero-Denominator Safety & Demuxer Stream Bounds

    @Test func hdrStaticMetadataHandlesZeroDenominatorWithoutCrashing() {
        var mastering = AVMasteringDisplayMetadata()
        mastering.has_primaries = 1
        mastering.has_luminance = 1
        // All denominators are 0 -> av_q2d returns NaN.
        #expect(HDRStaticMetadata.masteringDisplayBytes(mastering) == nil)
    }

    @Test func demuxerStreamRejectsOutOfRangeIndices() async throws {
        // Minimal valid fMP4 (init + 1 fragment) served over loopback to test Demuxer.stream bounds.
        let mp4 = MotionJPEGFragments.initSegment(width: 16, height: 16)
            + MotionJPEGFragments.fragment(jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), sequence: 1, start: 0, duration: 1000)
        let server = try await HeaderCapturingServer(mode: .serveFile(mp4))
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-sec-demux-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let remote = try await RemoteFile.open(url: server.url, headers: [:], directory: dir, blockSize: 64 << 10, diskBudget: 0, logger: Logger(label: "test"))
        defer { remote.close() }
        let demuxer = try Demuxer(file: remote, token: CancellationToken(), findStreamInfo: false)
        #expect(throws: EnhancedPlayerError.self) { _ = try demuxer.stream(-1) }
        #expect(throws: EnhancedPlayerError.self) { _ = try demuxer.stream(demuxer.streamCount) }
        #expect(throws: EnhancedPlayerError.self) { _ = try demuxer.stream(999) }
    }

    // MARK: - 7. Medium-Severity Hardening Tests

    @Test func httpRequestParserRejectsAmbiguousAndOversizedBodies() {
        // Duplicate Content-Length
        #expect(throws: HTTPRequestParser.Failure.malformed) {
            try HTTPRequestParser.parse(Data("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n".utf8))
        }
        // Duplicate Transfer-Encoding
        #expect(throws: HTTPRequestParser.Failure.malformed) {
            try HTTPRequestParser.parse(Data("GET / HTTP/1.1\r\nTransfer-Encoding: identity\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        }
        // GET with non-zero Content-Length
        #expect(throws: HTTPRequestParser.Failure.malformed) {
            try HTTPRequestParser.parse(Data("GET /master.m3u8 HTTP/1.1\r\nContent-Length: 10\r\n\r\n".utf8))
        }
        // Oversized Content-Length
        #expect(throws: HTTPRequestParser.Failure.bodyTooLarge) {
            try HTTPRequestParser.parse(Data("POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n".utf8))
        }
    }

    @Test func hlsServerEnforcesPerSessionTokenAndLoopbackHost() async throws {
        // Build a minimal valid fMP4 so EnhancedPlaybackSession.start succeeds end-to-end.
        let mp4 = try Self.makeTinyMP4()
        let server = try await HeaderCapturingServer(mode: .serveFile(mp4))
        defer { server.stop() }
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-sec-hls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        var config = EnhancedPlayerConfiguration()
        config.cacheDirectory = cacheDir
        let session = try await EnhancedPlaybackSession.start(url: server.url, configuration: config)
        defer { Task { await session.stop() } }

        let masterURL = session.masterPlaylistURL
        let port = try #require(masterURL.port)
        // Path must be /<32-hex-token>/master.m3u8
        let parts = masterURL.path.split(separator: "/")
        #expect(parts.count == 2)
        #expect(parts[0].count == 32)
        #expect(parts[1] == "master.m3u8")

        // Valid request with session token succeeds.
        let (_, okResp) = try await URLSession.shared.data(from: masterURL)
        #expect((okResp as? HTTPURLResponse)?.statusCode == 200)

        // Request without token returns 404.
        let noTokenURL = URL(string: "http://127.0.0.1:\(port)/master.m3u8")!
        let (_, noTokenResp) = try await URLSession.shared.data(from: noTokenURL)
        #expect((noTokenResp as? HTTPURLResponse)?.statusCode == 404)

        // Request with wrong token returns 404.
        let wrongTokenURL = URL(string: "http://127.0.0.1:\(port)/00000000000000000000000000000000/master.m3u8")!
        let (_, wrongTokenResp) = try await URLSession.shared.data(from: wrongTokenURL)
        #expect((wrongTokenResp as? HTTPURLResponse)?.statusCode == 404)

        // DNS rebinding Host header returns 403.
        let rebindStatus = try await Self.rawHTTPStatus(
            port: port,
            request: "GET \(masterURL.path) HTTP/1.1\r\nHost: attacker.example:\(port)\r\nConnection: close\r\n\r\n"
        )
        #expect(rebindStatus == 403)
    }

    @Test func rangeConnectionRejectsMalformedContentRangeWithoutCrashing() async throws {
        let badRanges = [
            "bytes /10-20",
            "bytes 0-99/0",
            "bytes 0-9223372036854775807/9223372036854775807",
            "bytes 0-100/50",
        ]
        for range in badRanges {
            let rawReply = Data("HTTP/1.1 206 Partial Content\r\nContent-Range: \(range)\r\nContent-Length: 4\r\nConnection: close\r\n\r\ntest".utf8)
            let server = try await HeaderCapturingServer(mode: .raw(rawReply))
            defer { server.stop() }
            let conn = RangeConnection(url: server.url, headers: [:], offset: 0, queue: DispatchQueue(label: "test.malformed"))
            defer { conn.cancel() }
            await #expect(throws: RangeConnection.Failure.self) {
                _ = try await withCheckedThrowingContinuation { continuation in
                    conn.start { continuation.resume(with: $0) }
                }
            }
        }
    }

    @Test func pgsRejectsOversizedObjectsAndNonOverlappingCrop() {
        // 11-byte PGS object segment declaring 65535 x 65535 dimensions must be rejected.
        var parser = PGSParser()
        // Presentation segment (0x16, 11 bytes)
        let pcs: [UInt8] = [0x16, 0x00, 0x0B, 0x07, 0x80, 0x04, 0x38, 0x10, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00]
        // Object definition segment (0x15, 11 bytes): id=1, ver=0, flags=0xC0 (first+last), len=4, w=65535, h=65535
        let ods: [UInt8] = [0x15, 0x00, 0x0B, 0x00, 0x01, 0x00, 0xC0, 0x00, 0x00, 0x04, 0xFF, 0xFF, 0xFF, 0xFF]
        let end: [UInt8] = [0x80, 0x00, 0x00]
        parser.append(payload: pcs + ods + end, ticks: 0)
        let sets = parser.finish()
        #expect(sets.count == 1)
        #expect(sets[0].objects[1] == nil)

        // Non-overlapping crop rect must return empty pixels rather than trapping on CGRect.null.
        let bitmap = PGSBitmap(
            object: PGSObject(width: 10, height: 10, rle: []),
            palette: [UInt32](repeating: 0xFFFFFFFF, count: 256),
            isHighDefinition: true,
            x: 0, y: 0,
            crop: CGRect(x: 50, y: 50, width: 10, height: 10)
        )
        #expect(bitmap.pixels().isEmpty)
        #expect(bitmap.makeImage() == nil)
    }

    @Test func webVTTSanitizerIsLinearOnRepeatedAngleBrackets() {
        let evil = String(repeating: "<", count: 200_000)
        let started = ContinuousClock.now
        let out = WebVTT.cueText(payload: Array(evil.utf8), format: .subRip)
        let elapsed = ContinuousClock.now - started
        #expect(out != nil)
        #expect(elapsed < .seconds(2))
    }

    @Test func parserOverflowAndDoSGuardsHold() async throws {
        // ExternalSubtitle timestamp overflow
        #expect(ExternalSubtitleParser.timestamp("999999999999:00:00.000") == nil)

        // SegmentPlan.rescale overflow and zero-denominator safety
        #expect(SegmentPlan.rescale(Int64.max, Rational(num: 1000, den: 1), Rational(num: 1, den: 10_000_000)) == Int64.max)
        #expect(SegmentPlan.rescale(Int64.min, Rational(num: 1000, den: 1), Rational(num: 1, den: 10_000_000)) == Int64.min)
        #expect(SegmentPlan.rescale(100, Rational(num: 1, den: 0), .ticks) == 0)

        // FLACFrameHeader extreme frame numbers
        #expect(FLACFrameHeader.utf8Coded(UInt64.max).count == 7)
        #expect(FLACFrameHeader.renumber([0xFF, 0xF8, 0x69, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], frameNumber: UInt64(1) << 40) == nil)

        // Trickplay dimension cap & out-of-order fragment index check
        let hugeTrickplay = Trickplay(width: 70_000, height: 180, tileWidth: 10, tileHeight: 10, interval: 1000, bandwidth: 0, sheets: [URL(string: "http://example.com/0.jpg")!])
        #expect(hugeTrickplay.problem != nil)
        let validTrickplay = Trickplay(width: 320, height: 180, tileWidth: 10, tileHeight: 10, interval: 1000, bandwidth: 0, sheets: [URL(string: "http://example.com/0.jpg")!])
        let rendition = try #require(TrickplayRendition(validTrickplay, duration: 10, originSeconds: 0, headers: [:], logger: Logger(label: "test")))
        await #expect(throws: EnhancedPlayerError.self) {
            _ = try await rendition.fragment(Int.max)
        }

        // TrickplaySlotGrid huge gap does not spin
        let started = ContinuousClock.now
        let kf = KeyframeIndex(timestamps: [-10_000_000_000, 0, 10_000], positions: [0, 100, 200], timeBase: Rational(num: 1, den: 1000), usesDecodeTimestamps: false, presentationOffset: 0)
        let grid = TrickplaySlotGrid(keyframes: kf, duration: 10, originSeconds: 0)
        #expect(grid.count == 3)
        #expect(ContinuousClock.now - started < .seconds(1))

        // KeyframeThumbnailDecoder.targetSize with extreme SAR & Int.max
        let target = KeyframeThumbnailDecoder.targetSize(width: 1920, height: 1080, sampleAspect: Rational(num: Int32.max, den: 1), maxWidth: Int.max, maxHeight: 360)
        #expect(target.width <= 4096 && target.height <= 360)

        // HEVCConfigurationRecord rejects > 256 parameter set NALs without UInt8 trap
        var emptyHVCC = [UInt8](repeating: 0, count: 23)
        emptyHVCC[0] = 1
        emptyHVCC[21] = 0 // lengthSize = 1
        emptyHVCC[22] = 0 // 0 arrays
        var sample: [UInt8] = []
        // 300 VPS (type 32 -> 0x40), 1 SPS (type 33 -> 0x42), 1 PPS (type 34 -> 0x44)
        for _ in 0..<300 { sample += [1, 0x40] }
        sample += [1, 0x42, 1, 0x44]
        let filled = sample.withUnsafeBufferPointer { HEVCConfigurationRecord.filling(emptyHVCC, from: $0) }
        #expect(filled == nil)
    }

    @Test func sessionCacheSetsPrivatePermissionsAndIgnoresLockSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-sec-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let session = try SessionDirectory(base: base)
        defer { session.remove() }

        let dirPerms = try FileManager.default.attributesOfItem(atPath: session.url.path)[.posixPermissions] as? Int
        #expect(dirPerms == 0o700)

        let lockPath = base.appendingPathComponent(session.url.lastPathComponent + SessionCache.lockSuffix).path
        let lockPerms = try FileManager.default.attributesOfItem(atPath: lockPath)[.posixPermissions] as? Int
        #expect(lockPerms == 0o600)

        // A planted symlink named <UUID>.lock must not be followed or modified by removeStale.
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-sec-target-\(UUID().uuidString)")
        try Data("UNTAMPERED".utf8).write(to: target)
        defer { try? FileManager.default.removeItem(at: target) }

        let fakeUUID = UUID().uuidString
        let fakeDir = base.appendingPathComponent(fakeUUID, isDirectory: true)
        try FileManager.default.createDirectory(at: fakeDir, withIntermediateDirectories: true)
        let symlinkLock = base.appendingPathComponent(fakeUUID + SessionCache.lockSuffix)
        try FileManager.default.createSymbolicLink(at: symlinkLock, withDestinationURL: target)

        _ = SessionCache.removeStale(in: base)
        #expect(try Data(contentsOf: target) == Data("UNTAMPERED".utf8))
        #expect(FileManager.default.fileExists(atPath: fakeDir.path))
    }

    // MARK: - Low-severity defensive hardening (#18–#22)

    @Test func webVTTSanitizesSettingsAndEscapesCueTimingArrows() {
        // #18: Newlines / injected blocks in WebVTT settings side data are dropped.
        #expect(WebVTT.sanitizedSettings("align:start\r\n\r\nSTYLE\n::cue { color: red }") == "align:start")
        #expect(WebVTT.sanitizedSettings("line:10% --> evil align:end") == "line:10% align:end")
        #expect(WebVTT.sanitizedSettings("\nSTYLE") == nil)

        // #18: Raw WebVTT cue bodies escape `-->` so forged timing lines cannot be injected.
        let body = WebVTT.cueText(payload: Array("hello\n00:00:01.000 --> 00:00:02.000\nforged".utf8), format: .webVTT)
        #expect(body != nil)
        #expect(body?.contains("-->") == false)
        #expect(body?.contains("--&gt;") == true)

        let doc = WebVTT.document([
            SubtitleCue(
                startTicks: 0,
                endTicks: 10_000_000,
                text: "a --> b\n\nforged",
                settings: "align:start\nSTYLE\n::cue {}"
            )
        ])
        #expect(!doc.contains("STYLE"))
        #expect(doc.components(separatedBy: "-->").count == 2) // exactly one timing line
    }

    @Test func loggingSanitizesControlCharsBoundsThrottleAndUnroutesFFmpegLog() {
        // #19: Control characters and Unicode line separators are neutralized.
        let clean = "hello\r\nFAKE\u{001B}[31m\u{2028}line".sanitizedForLog
        #expect(!clean.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0.value == 0x2028 })

        // #19: LogThrottle caps tracked keys under adversarial distinct messages.
        let throttle = LogThrottle(interval: .seconds(60), maxKeys: 8)
        let logger = Logger(label: "test.throttle") { _ in SwiftLogNoOpLogHandler() }
        for i in 0..<50 {
            throttle.log(logger, .warning, key: "unique-key-\(i)") { "msg \(i)" }
        }
        #expect(throttle.trackedKeyCount <= 8)

        // #19: FFmpegLog route tokens are individually unrouted without leaking or clobbering siblings.
        let baseline = FFmpegLog.activeRouteCount
        let tokenA = FFmpegLog.route(to: logger)
        let tokenB = FFmpegLog.route(to: logger)
        #expect(FFmpegLog.activeRouteCount == baseline + 2)
        FFmpegLog.unroute(tokenA)
        #expect(FFmpegLog.activeRouteCount == baseline + 1)
        FFmpegLog.unroute(tokenB)
        #expect(FFmpegLog.activeRouteCount == baseline)
    }

    @Test func segmentFileProgressRespondsToTaskCancellation() async throws {
        // #22: Cancelling a reader waiting on an unfinished SegmentFile unblocks promptly.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-seg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = try SegmentFile(segment: 0, url: dir.appendingPathComponent("seg_0.mp4"))
        defer { file.discard() }

        let started = ContinuousClock.now
        let waiter = Task { await file.progress(past: 0) }
        try await Task.sleep(for: .milliseconds(30))
        waiter.cancel()
        let result = await waiter.value
        let elapsed = ContinuousClock.now - started
        if case .ended(.abandoned) = result {
            // Expected on cancellation.
        } else {
            Issue.record("Expected .ended(.abandoned) after Task cancellation, got \(result)")
        }
        #expect(elapsed < .seconds(2))
    }

    private static func rawHTTPStatus(port: Int, request: String) async throws -> Int {
        let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        conn.start(queue: .global())
        defer { conn.cancel() }
        conn.send(content: Data(request.utf8), completion: .idempotent)
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
        let firstLine = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        return Int(firstLine.split(separator: " ").dropFirst().first ?? "0") ?? 0
    }

    private static func makeTinyMP4() throws -> Data {
        let video = VideoTrack(
            streamIndex: 0, codec: .h264, timeBase: Rational(num: 1, den: 1000),
            width: 64, height: 64, frameRate: 24, frameDuration: 42, reorderDepth: 0,
            bitRate: nil, range: .sdr, dolbyVision: nil, extradata: PlaceholderVideo.sdr.record,
            profile: PlaceholderVideo.sdr.profile, level: PlaceholderVideo.sdr.level
        )
        let writer = try FragmentedMP4Writer { try PlaceholderVideo.configure($0, video: video) }
        let pkt = try PlaceholderVideo.packet(for: video)
        pkt.pts = 0; pkt.dts = 0; pkt.duration = 42
        try writer.write(pkt)
        let initData = try writer.flush()
        let frag = try writer.flush()
        return initData + frag
    }
}

/// Minimal loopback HTTP server that records raw request heads.
private final class HeaderCapturingServer: @unchecked Sendable {
    enum Mode: Sendable {
        case serveFile(Data)
        case serveOK(Data)
        case redirect(to: URL)
        case raw(Data)
    }

    private let mode: Mode
    private let queue = DispatchQueue(label: "test.security.server")
    private let listener: NWListener
    private let lock = NSLock()
    private var heads: [String] = []
    private var open: [NWConnection] = []
    private(set) var url: URL!

    var capturedHeads: [String] { lock.withLock { heads } }

    init(mode: Mode) async throws {
        self.mode = mode
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let listener = listener
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        url = URL(string: "http://127.0.0.1:\(port)/resource")!
    }

    func stop() {
        listener.cancel()
        lock.withLock { open }.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { open.append(connection) }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer += data }
            guard error == nil, !(isComplete && buffer.isEmpty) else { return connection.cancel() }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return self.receive(on: connection, buffer: buffer) }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            self.lock.withLock { self.heads.append(head) }
            let reply = self.response(for: head)
            connection.send(content: reply, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func response(for head: String) -> Data {
        switch mode {
        case .redirect(let target):
            return Data("HTTP/1.1 302 Found\r\nLocation: \(target.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        case .serveOK(let body):
            return Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
        case .raw(let bytes):
            return bytes
        case .serveFile(let file):
            let line = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range: bytes=") } ?? "range: bytes=0-"
            let spec = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(spec.first ?? "0") ?? 0
            let last = (spec.count > 1 ? Int(spec[1]) : nil) ?? (file.count - 1)
            let stop = min(file.count, last + 1)
            let body = file[start..<stop]
            return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(stop - 1)/\(file.count)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
        }
    }
}
