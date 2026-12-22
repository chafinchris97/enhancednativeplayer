import EPLibavutil
import Foundation
import Logging

/// One playback of one remote file: probe, plan, local HLS server and the remux
/// pipelines behind it.
///
/// Internal: the only way to play is `EnhancedPlayer`, since PGS and ASS drawing,
/// forced-subtitle selection, display-mode matching and the SDR fallback all live there.
/// `stop()` stops the server and deletes every cached file.
final class EnhancedPlaybackSession: Sendable {
    /// `http://127.0.0.1:{port}/master.m3u8`
    let masterPlaylistURL: URL
    /// `http://127.0.0.1:{port}/master_sdr.m3u8`: the same stream with the video relabeled
    /// as Rec. 709 and its HDR metadata removed, for playing HDR on an SDR display; for video
    /// the player draws, the SDR placeholder under the same frames. Nil when the file is
    /// not HDR, or its codec configuration cannot be rewritten.
    let sdrMasterPlaylistURL: URL?
    /// Whether the file's video is HDR10, HLG or Dolby Vision.
    let isHDR: Bool
    /// Duration of the playlist timeline in seconds.
    let duration: TimeInterval
    /// The `NAME` of each audio rendition, in `audio_{n}` order.
    let audioTrackNames: [String]
    /// The `NAME` of each subtitle rendition, in `subtitle_{n}` order.
    let subtitleTrackNames: [String]
    /// The audio tracks as the player reports them, in `audio_{n}` order.
    let audioTracks: [MediaTrack]
    /// The subtitle tracks as the player reports them, in `subtitle_{n}` order.
    let subtitleTracks: [MediaTrack]
    /// Where the playlist timeline starts in the file's timeline, in seconds. AVPlayer's
    /// time plus this is the file's time.
    let originSeconds: TimeInterval
    /// The container's chapters, in seconds of the file's timeline.
    let fileChapters: [Chapter]

    /// The session's logger: every line carries its `session` ID. Tag lines with `category(_:)`.
    let logger: Logger

    private let core: PlaybackSessionCore
    private let server: HLSServer
    private let ffmpegLogToken: FFmpegLog.RouteToken
    private let renderedKeyframeTicks = Mutex<[Int64]?>(nil)

    private init(masterPlaylistURL: URL, core: PlaybackSessionCore, server: HLSServer, logger: Logger, ffmpegLogToken: FFmpegLog.RouteToken) {
        self.masterPlaylistURL = masterPlaylistURL
        self.logger = logger
        self.ffmpegLogToken = ffmpegLogToken
        self.sdrMasterPlaylistURL = !core.context.hasSDRMaster ? nil : masterPlaylistURL.deletingLastPathComponent().appendingPathComponent("master_sdr.m3u8")
        self.isHDR = core.context.media.video.isHDR
        self.core = core
        self.server = server
        self.duration = core.context.plan.segments.reduce(0) { $0 + $1.duration }
        self.audioTrackNames = core.playlists.audioNames()
        self.subtitleTrackNames = core.playlists.subtitleNames()
        let audioNames = audioTrackNames
        let subtitleNames = subtitleTrackNames
        self.audioTracks = core.context.media.audio.map { track in
            MediaTrack(index: track.index, name: audioNames[track.index], language: track.language)
        }
        self.subtitleTracks = core.context.media.subtitles.map { track in
            MediaTrack(index: track.index, name: subtitleNames[track.index], language: track.language, isForced: track.isForced, isExternal: track.isExternal)
        }
        self.originSeconds = Double(core.context.originTicks) / 10_000_000
        self.fileChapters = core.context.media.chapters
    }

    /// - Parameters:
    ///   - externalSubtitles: Fetched while the file is probed. One that fails is logged and left out.
    ///   - trickplay: Sprite sheets of thumbnails, served as the master's I-frame rendition.
    ///     Left out, logged, when its description doesn't add up.
    ///   - logger: The session's logger, carrying its `session` ID. Nil makes one from the
    ///     configuration's logger with a new ID.
    static func start(url: URL, configuration: EnhancedPlayerConfiguration = .init(), externalSubtitles: [ExternalSubtitle] = [], trickplay: Trickplay? = nil, logger: Logger? = nil) async throws -> EnhancedPlaybackSession {
        let logger = logger ?? {
            var logger = configuration.logger ?? .systemDefault
            logger[metadataKey: LogMetadata.session] = .string(LogMetadata.newSessionID())
            return logger
        }()
        let ffmpegLogToken = FFmpegLog.route(to: logger)
        logger.category(.player).notice("\(SessionDescription.environment(configuration: configuration))")
        let started = Date()

        let base = SessionCache.base(for: configuration)
        let sessionDirectory: SessionDirectory
        do {
            sessionDirectory = try SessionDirectory(base: base)
        } catch {
            FFmpegLog.unroute(ffmpegLogToken)
            throw error
        }
        let directory = sessionDirectory.url
        let sweepLogger = logger.category(.player)
        Task.detached(priority: .utility) { SessionCache.removeStale(in: base, logger: sweepLogger) }

        let headers = configuration.httpHeaders
        let externalTask = Task { await loadExternalSubtitles(externalSubtitles, headers: headers, originURL: url, logger: logger.category(.subtitles)) }
        defer { externalTask.cancel() }

        let token = CancellationToken()
        let file: RemoteFile
        do {
            file = try await RemoteFile.open(
                url: url,
                headers: configuration.httpHeaders,
                directory: directory.appendingPathComponent("source", isDirectory: true),
                diskBudget: configuration.sourceCacheBytes,
                logger: logger.category(.source)
            )
        } catch {
            sessionDirectory.remove()
            FFmpegLog.unroute(ffmpegLogToken)
            throw error
        }

        let core: PlaybackSessionCore
        do {
            var media = try await runBlocking(label: "ENP.probe") { try MediaProbe.probe(file: file, token: token) }
            let external = await externalTask.value
            media.subtitles = externalTracks(external) + media.subtitles.map { track in
                var track = track
                track.index += external.count
                return track
            }
            let plan = SegmentPlan(
                keyframes: media.keyframes.timestamps,
                timeBase: media.keyframes.timeBase,
                hlsTime: configuration.segmentDuration,
                end: media.videoEndTimestamp
            )
            let context = RemuxContext(file: file, media: media, plan: plan, token: token)
            let trickplayLogger = logger.category(.trickplay)
            let sharedThumbnailDecoder = SharedThumbnailDecoder(video: context.media.video, logger: trickplayLogger)
            let trickplayRendition: (any IFrameRendition)? = trickplay.flatMap {
                TrickplayRendition(
                    $0,
                    duration: plan.segments.reduce(0) { $0 + $1.duration },
                    originSeconds: Double(context.originTicks) / 10_000_000,
                    headers: headers,
                    originURL: url,
                    logger: trickplayLogger
                )
            } ?? GeneratedTrickplayRendition(context: context, sharedDecoder: sharedThumbnailDecoder, logger: trickplayLogger)
              ?? DolbyVisionIFrameRendition(context: context, logger: trickplayLogger)
            let player = logger.category(.player)
            player.notice("Probed in \(String(format: "%.0f", Date().timeIntervalSince(started) * 1000)) ms: \(media.keyframes.timestamps.count) keyframes, \(plan.count) segments")
            for line in SessionDescription.media(media, file: url) { player.notice("\(line)") }
            core = PlaybackSessionCore(
                context: context,
                directory: sessionDirectory,
                segmentsAhead: configuration.segmentsAhead,
                externalFonts: external.flatMap(\.fonts),
                trickplay: trickplayRendition,
                thumbnailDecoder: sharedThumbnailDecoder,
                logger: logger
            )
        } catch {
            file.close()
            sessionDirectory.remove()
            FFmpegLog.unroute(ffmpegLogToken)
            throw error
        }

        let server = HLSServer(session: core, logger: logger.category(.server))
        do {
            let port = try await server.start()
            let master = URL(string: "http://127.0.0.1:\(port)/\(server.token)/master.m3u8")!
            logger.category(.server).info("Serving http://127.0.0.1:\(port)/…/master.m3u8")
            return EnhancedPlaybackSession(masterPlaylistURL: master, core: core, server: server, logger: logger, ffmpegLogToken: ffmpegLogToken)
        } catch {
            await server.stop()
            core.shutdown()
            FFmpegLog.unroute(ffmpegLogToken)
            throw error
        }
    }

    /// Fetches every external subtitle at once. One that fails is logged and left out.
    private static func loadExternalSubtitles(_ subtitles: [ExternalSubtitle], headers: [String: String], originURL: URL, logger: Logger) async -> [LoadedExternalSubtitle] {
        await withTaskGroup(of: (Int, LoadedExternalSubtitle?).self) { group in
            for (index, subtitle) in subtitles.enumerated() {
                group.addTask {
                    do {
                        return (index, try await ExternalSubtitleLoader.load(subtitle, headers: headers, originURL: originURL))
                    } catch {
                        logger.warning("External subtitle \(subtitle.url.lastPathComponent) left out: \(error.logDescription)")
                        return (index, nil)
                    }
                }
            }
            var loaded: [(Int, LoadedExternalSubtitle)] = []
            for await case let (index, subtitle?) in group { loaded.append((index, subtitle)) }
            return loaded.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private static func externalTracks(_ loaded: [LoadedExternalSubtitle]) -> [SubtitleTrack] {
        loaded.enumerated().map { index, external in
            // "pt-BR" → "pt": the menu labels by language.
            let language = external.subtitle.language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
            var header: [UInt8] = []
            var codec = "subrip"
            if case .ass(let scriptHeader, _) = external.content {
                header = scriptHeader
                codec = "ass"
            }
            return SubtitleTrack(
                index: index,
                streamIndex: -1,
                codecName: codec,
                timeBase: .ticks,
                language: language,
                title: nil,
                isDefault: false,
                isForced: external.subtitle.isForced,
                textFormat: nil,
                extradata: header,
                external: external.content
            )
        }
    }

    /// Which tracks the master marks DEFAULT from now on. Set before the player reads it.
    func setStartSelection(_ selection: StartSelection) {
        core.startSelection.withLock { $0 = selection }
    }

    /// Where the media playlists say playback begins, in seconds of the playlist timeline;
    /// nil for the beginning. Set before the player reads them.
    func setStartOffset(_ seconds: TimeInterval?) {
        core.startOffset.withLock { $0 = seconds }
    }

    /// Starts producing the video and default audio segments playback starts in, `seconds`
    /// into the playlist, before the player asks for them: they are made while the display
    /// switches mode instead of after.
    func prepareSegments(at seconds: TimeInterval, selection: StartSelection) {
        core.prepareSegments(at: seconds, audioTrack: defaultAudioIndex(selection) ?? 0)
    }

    /// The audio track playback starts with for `selection`, which the player selects itself.
    func defaultAudioIndex(_ selection: StartSelection) -> Int? {
        core.playlists.defaultAudioIndex(selection)
    }

    /// The subtitle track playback starts with for `selection`, nil for none.
    func defaultSubtitleIndex(_ selection: StartSelection) -> Int? {
        core.playlists.defaultSubtitleIndex(selection)
    }

    /// The PGS track behind a subtitle rendition's name, nil for any other kind of track.
    func pgsTrack(named name: String) -> Int? {
        guard let track = subtitleTrackNames.firstIndex(of: name), core.context.media.subtitles[track].isPGS else { return nil }
        return track
    }

    /// The forced subtitle rendition for the language of an audio rendition, by name.
    func forcedSubtitleName(forAudioNamed name: String) -> String? {
        let media = core.context.media
        guard let audio = audioTrackNames.firstIndex(of: name),
              let language = media.audio[audio].language.flatMap(Languages.tag),
              let track = media.subtitles.first(where: { $0.isForced && $0.language.flatMap(Languages.tag) == language })
        else { return nil }
        return subtitleTrackNames[track.index]
    }

    /// The regular subtitle rendition in the system's preferred language, by name, for when
    /// the audio rendition `name` has no forced track. Nil if the audio is already in that
    /// language or the file has no track in it.
    func preferredSubtitleName(forAudioNamed name: String) -> String? {
        guard let audio = audioTrackNames.firstIndex(of: name),
              let track = core.playlists.preferredSubtitleIndex(forAudio: audio, preferredLanguages: Locale.preferredLanguages)
        else { return nil }
        return subtitleTrackNames[track]
    }

    func isForcedSubtitle(named name: String) -> Bool {
        guard let track = subtitleTrackNames.firstIndex(of: name) else { return false }
        return core.context.media.subtitles[track].isForced
    }

    var hasForcedSubtitles: Bool { core.context.media.subtitles.contains(where: \.isForced) }

    /// See `PlaylistBuilder.menuSubtitleLanguages()`.
    var menuSubtitleLanguages: [String] { core.playlists.menuSubtitleLanguages() }

    var hasPGSTracks: Bool { core.context.media.subtitles.contains(where: \.isPGS) }

    var hasASSTracks: Bool { core.context.media.subtitles.contains(where: \.isASS) }

    /// The ASS track behind a subtitle rendition's name, nil for any other kind of track.
    func assTrack(named name: String) -> Int? {
        guard let track = subtitleTrackNames.firstIndex(of: name), core.context.media.subtitles[track].isASS else { return nil }
        return track
    }

    /// The script header of an ASS track: script info and styles.
    func assHeader(track: Int) -> [UInt8] {
        core.context.media.subtitles[track].extradata
    }

    func assSegment(track: Int, segment: Int) async throws -> ASSSegment {
        let context = core.context
        guard (0..<context.subtitleGrid.count).contains(segment),
              context.media.subtitles.indices.contains(track) else {
            return ASSSegment(events: [], frameTicks: [])
        }
        let subtitle = context.media.subtitles[track]
        if case .ass(_, let events)? = subtitle.external {
            // Every event that shows in the segment, wherever it starts: the whole script is
            // in memory, so nothing needs looking back for. ReadOrder drops repeats in libass.
            let start = context.subtitleGrid.startTicks(of: segment) + context.originTicks
            let end = context.subtitleGrid.endTicks(of: segment) + context.originTicks
            let shown = events.filter { $0.startTicks < end && $0.endTicks > start }.compactMap { event -> ASSEvent? in
                let startMilliseconds = ASSTime.milliseconds(ticks: event.startTicks - context.originTicks)
                let endMilliseconds = ASSTime.milliseconds(ticks: event.endTicks - context.originTicks)
                guard endMilliseconds > startMilliseconds else { return nil }
                return ASSEvent(startMilliseconds: startMilliseconds, durationMilliseconds: endMilliseconds - startMilliseconds, data: event.data)
            }
            return ASSSegment(events: shown, frameTicks: [])
        }
        return try await core.assEvents.segment(track: subtitle, segment: segment)
    }

    /// Start and end of a subtitle segment in playlist ticks.
    func subtitleSegmentRange(_ segment: Int) -> Range<Int64> {
        let grid = core.context.subtitleGrid
        return grid.startTicks(of: segment)..<grid.endTicks(of: segment)
    }

    /// The file's attached fonts and those of external ASS tracks.
    func assFonts() async throws -> [ASSFont] {
        try await core.assEvents.fonts() + core.externalFonts
    }

    /// The video's coded size in pixels.
    var videoSize: CGSize {
        CGSize(width: core.context.media.video.width, height: core.context.media.video.height)
    }

    /// Whether the player decodes and draws the video itself, above a placeholder rendition.
    var rendersVideo: Bool { core.context.media.video.rendered != nil }

    /// The colour `master_sdr.m3u8` relabeled away, which the player puts back on AVPlayer's
    /// frames so they are tone mapped. Nil when the SDR master isn't a relabel.
    var sdrMasterSourceColor: SourceHDRColor? {
        let video = core.context.media.video
        guard core.context.sdrRewriter != nil else { return nil }
        return SourceHDRColor(range: video.range, metadata: video.hdrMetadata)
    }

    /// Whether `iframe.m3u8` was answered 404 because no video was asked for: the display
    /// refused the HDR variant, and the item failing on the missing playlist stands for that.
    var iFramePlaylistWithheld: Bool { core.iFramePlaylistWithheld.withLock { $0 } }

    /// The rendered video's shape on screen: its size with the pixel aspect applied. Nil when
    /// AVPlayer draws the video, whose `presentationSize` says the same.
    var renderedDisplaySize: CGSize? {
        guard let source = core.context.media.video.rendered else { return nil }
        return CGSize(width: videoSize.width * source.sampleAspect.doubleValue, height: videoSize.height)
    }

    /// Where a seek the user made in the system controls lands, playlist ticks: on a nearby
    /// keyframe for AV1 the player decodes itself (see `KeyframeSnap`), nil to keep it exact.
    func keyframeLanding(target: Int64, current: Int64) -> Int64? {
        guard let source = core.context.media.video.rendered, source.codecName == "av1" else { return nil }
        let keyframes = renderedKeyframeTicks.withLock { cached in
            if cached == nil { cached = core.context.keyframeTicks }
            return cached!
        }
        return KeyframeSnap.landing(target: target, current: current, keyframes: keyframes)
    }

    /// Bytes of one decoded frame of the rendered video, as the display layer gets it.
    var videoFrameBytes: Int {
        let video = core.context.media.video
        let pixelFormat = video.range == .sdr ? video.rendered?.pixelFormat ?? -1 : AV_PIX_FMT_YUV420P10LE.rawValue
        return PixelBufferConverter.bytesPerFrame(width: video.width, height: video.height, pixelFormat: pixelFormat)
    }

    /// A decoder for the rendered video, reading the file through the session's block cache.
    /// It stops reading when the session stops or `token` is cancelled.
    func makeVideoDecoder(token: CancellationToken) throws -> RenderedVideoDecoder {
        let context = core.context
        return try RenderedVideoDecoder(file: context.file, media: context.media, originTicks: context.originTicks, trickplay: core.playlists.trickplay, token: token, logger: logger.category(.video))
    }

    /// Chapter pictures made at once. Kept at 1 kept-alive socket so startup doesn't burst
    /// extra parallel connections alongside playback on connection-limited CDNs.
    static let chapterPictureWorkers = 1

    /// A JPEG of the video at each chapter's start, keyed by the chapter's start (file timeline),
    /// for chapters that have no picture of their own. Makes `chapterPictureWorkers` at once on
    /// utility threads; when `token` is cancelled, returns what is done. A chapter whose picture
    /// can't be made is left out.
    func chapterPictures(for chapters: [Range<Duration>], token: CancellationToken) async -> [Duration: Data] {
        let context = core.context
        let logger = logger.category(.video)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let started = ContinuousClock.now
                let state = Mutex((next: 0, pictures: [Duration: Data]()))
                let sharedDecoder = self.core.thumbnailDecoder
                DispatchQueue.concurrentPerform(iterations: min(Self.chapterPictureWorkers, chapters.count)) { _ in
                    guard let thumbnailer = ChapterThumbnailer(file: context.file, media: context.media, sharedDecoder: sharedDecoder, token: token, logger: logger) else { return }
                    while !token.isCancelled, !context.file.isThrottled {
                        let index = state.withLock { state in
                            defer { state.next += 1 }
                            return state.next
                        }
                        guard index < chapters.count else { return }
                        let chapter = chapters[index]
                        guard let picture = thumbnailer.picture(for: chapter) else { continue }
                        state.withLock { $0.pictures[chapter.lowerBound] = picture }
                    }
                }
                let pictures = state.withLock { $0.pictures }
                let elapsed = ContinuousClock.now - started
                logger.info("Made \(pictures.count) of \(chapters.count) chapter pictures in \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000) ms\(token.isCancelled ? " (stopped)" : "")")
                continuation.resume(returning: pictures)
            }
        }
    }

    /// The scrubbing thumbnail at a time in the file's timeline, as a JPEG.
    func thumbnail(at time: Duration) async -> Data? {
        guard let trickplay = core.playlists.trickplay else { return nil }
        let seconds = min(max(0, time.timeInterval - originSeconds), duration)
        return try? await trickplay.still(min(Int(seconds), trickplay.entryCount - 1))
    }

    /// Holds the first video segment of a seek until the player has decoded its frame; nil
    /// unless the player draws the video.
    var videoStartGate: VideoStartGate? { core.videoGate }

    /// The session's own cancellation, for a token that should also end with the session.
    var cancellationToken: CancellationToken { core.context.token }

    /// The length of one video frame in 100 ns ticks, nil unless the video has a standard
    /// constant rate. The demuxer's average rate is often a little off (23.98 for 24000/1001),
    /// and frame starts are counted from 0, so only the exact rate keeps a 2 h film on its frames.
    var videoFrameTicks: Double? {
        ASSTime.frameTicks(forRate: core.context.media.video.frameRate)
    }

    /// The matrix the video's YCbCr is in, for ASS colour mangling. Nil for HDR.
    var videoColorMatrix: ColorMangling.Matrix? {
        let video = core.context.media.video
        guard !video.isHDR else { return nil }
        return video.height > 576 ? .bt709 : .bt601
    }

    /// The subtitle segment holding a position in the playlist timeline.
    func subtitleSegment(atTicks ticks: Int64) -> Int {
        let maxIndex = max(0, core.context.subtitleGrid.count - 1)
        return min(max(0, Int(ticks / SubtitleGrid.segmentTicks)), maxIndex)
    }

    func pgsFrames(track: Int, segment: Int) async throws -> [PGSFrame] {
        guard (0..<core.context.subtitleGrid.count).contains(segment),
              core.context.media.subtitles.indices.contains(track) else { return [] }
        return try await core.pgsFrames.frames(track: core.context.media.subtitles[track], segment: segment)
    }

    /// The segment's display sets, if the video remux handed them over.
    func collectedPGS(track: Int, segment: Int) -> [PGSDisplaySet]? {
        core.pgsFrames.collectedSets(track: track, segment: segment)
    }

    /// The segment's display sets, if a read of the file found them.
    func readPGS(track: Int, segment: Int) async -> [PGSDisplaySet]? {
        await core.pgsFrames.readSets(track: track, segment: segment)
    }

    /// Stops the PGS reads still running, for a track that is no longer drawn.
    func cancelPGSReads() async {
        await core.pgsFrames.cancelReads()
    }

    /// What returning from a suspension does: a fresh listener on the same port.
    func rebindServer() async {
        await server.rebind()
    }

    /// Cancels all remote network work immediately without blocking on disk or server cleanup,
    /// so re-opening the same item right after teardown never collides with old connections.
    func cancelConnections() {
        core.cancelConnections()
    }

    /// Stops the server and the remux, and deletes every segment and cached block.
    func stop() async {
        // First: cancel remote connections and stop pipelines so in-flight HTTP handlers unblock.
        core.cancelConnections()
        core.stopSegments()
        await server.stop()
        core.shutdown()
        FFmpegLog.unroute(ffmpegLogToken)
    }

    deinit {
        FFmpegLog.unroute(ffmpegLogToken)
    }
}

/// Routes requests to playlists, inits and the two pipelines.
final class PlaybackSessionCore: Sendable {
    let context: RemuxContext
    let playlists: PlaylistBuilder
    private let directory: SessionDirectory
    private let video: SegmentPipeline
    /// Idle unless the player was given `master_sdr.m3u8`.
    private let sdrVideo: SegmentPipeline
    private let audio: SegmentPipeline
    private let inits = InitSegmentStore()
    private let subtitleCues: SubtitleSegmentCache<[SubtitleCue]>
    let pgsFrames: PGSFrameStore
    let textSubtitles: CollectedTextCues
    let assEvents: ASSEventStore
    let externalFonts: [ASSFont]
    /// One shared hardware/software thumbnail decoder across chapter pictures, scrubbing and harvesting.
    let thumbnailDecoder: SharedThumbnailDecoder?
    /// Which tracks the master marks DEFAULT.
    let startSelection = Mutex(StartSelection())
    /// Where the media playlists say playback begins, in seconds of the playlist timeline.
    let startOffset = Mutex<TimeInterval?>(nil)
    /// Holds a run's first video segment until the player has decoded its frame; nil unless the
    /// player draws the video.
    let videoGate: VideoStartGate?
    /// Set by the first request for a video init or segment, of either master.
    private let videoRequested = Mutex(false)
    let iFramePlaylistWithheld = Mutex(false)
    /// The `server` category: what goes wrong answering a request.
    private let logger: Logger

    /// How long `iframe.m3u8` waits for a video request before it is withheld.
    static let iFramePlaylistWaitSeconds: Double = 3

    init(context: RemuxContext, directory: SessionDirectory, segmentsAhead: Int, externalFonts: [ASSFont] = [], trickplay: (any IFrameRendition)? = nil, thumbnailDecoder: SharedThumbnailDecoder? = nil, logger: Logger) {
        self.context = context
        self.directory = directory
        self.externalFonts = externalFonts
        self.thumbnailDecoder = thumbnailDecoder
        self.logger = logger.category(.server)
        self.videoGate = context.media.video.rendered == nil ? nil : VideoStartGate()
        var playlists = PlaylistBuilder(media: context.media, plan: context.plan, subtitleGrid: context.subtitleGrid)
        playlists.trickplay = trickplay
        self.playlists = playlists
        let pgsFrames = PGSFrameStore(context: context)
        self.pgsFrames = pgsFrames
        let textSubtitles = CollectedTextCues(context: context)
        self.textSubtitles = textSubtitles
        assEvents = ASSEventStore(context: context)
        // A seek stops the subtitle reads still running for the position it left. Those
        // from one segment before the new position to a minute after it stay.
        let subtitleCues = SubtitleSegmentCache<[SubtitleCue]>()
        self.subtitleCues = subtitleCues
        let grid = context.subtitleGrid
        let onSeek: @Sendable (Int) -> Void = { segment in
            context.file.playbackSeeked(toSegment: segment, startBlock: context.startBlock(ofSegment: segment))
            guard context.plan.segments.indices.contains(segment), grid.count > 0 else { return }
            let current = min(Int(context.plan.segments[segment].runtimeTicks / SubtitleGrid.segmentTicks), grid.count - 1)
            Task { await subtitleCues.cancelLoads(outside: max(0, current - 1)...(current + 6)) }
        }
        video = SegmentPipeline(
            name: "video",
            directory: directory.url.appendingPathComponent("video", isDirectory: true),
            segmentCount: context.plan.count,
            segmentsAhead: segmentsAhead,
            token: context.token,
            logger: logger.category(.remux),
            fileName: { segment, _ in "video_\(segment).mp4" },
            producer: { _ -> SegmentProducer in
                context.media.video.rendered == nil ? VideoProducer(context: context, pgs: pgsFrames, textSubtitles: textSubtitles, trickplay: trickplay) : PlaceholderVideoProducer(context: context)
            },
            onSeek: onSeek
        )
        sdrVideo = SegmentPipeline(
            name: "video_sdr",
            directory: directory.url.appendingPathComponent("video_sdr", isDirectory: true),
            segmentCount: context.plan.count,
            segmentsAhead: segmentsAhead,
            token: context.token,
            logger: logger.category(.remux),
            fileName: { segment, _ in "video_sdr_\(segment).mp4" },
            producer: { _ -> SegmentProducer in
                context.media.video.rendered == nil ? VideoProducer(context: context, rewriter: context.sdrRewriter, pgs: pgsFrames, textSubtitles: textSubtitles, trickplay: trickplay) : PlaceholderVideoProducer(context: context, sdr: true)
            },
            onSeek: onSeek
        )
        audio = SegmentPipeline(
            name: "audio",
            directory: directory.url.appendingPathComponent("audio", isDirectory: true),
            segmentCount: context.plan.count,
            segmentsAhead: segmentsAhead,
            token: context.token,
            logger: logger.category(.remux),
            fileName: { segment, track in "audio_\(track)_\(segment).mp4" },
            producer: { track in
                let audio = context.media.audio[track]
                switch audio.delivery {
                case .copy: return AudioCopyProducer(context: context, track: audio)
                case .flac: return FLACTranscodeProducer(context: context, track: audio)
                }
            },
            onSeek: { context.file.playbackSeeked(toSegment: $0, startBlock: context.startBlock(ofSegment: $0)) }
        )
    }

    func prepareSegments(at seconds: TimeInterval, audioTrack: Int) {
        let index = context.plan.segmentIndex(forRuntimeTicks: Int64(max(0, seconds) * 10_000_000))
        video.prepare(at: index)
        if context.media.audio.indices.contains(audioTrack) { audio.prepare(at: index, track: audioTrack) }
    }

    func respond(to fileName: String, runtimeTicks: Int64?) async -> Response {
        guard let route = HLSRoute(fileName: fileName) else { return Response(status: .notFound) }
        let context = context
        switch route {
        case .videoInit, .videoSegment, .sdrVideoInit, .sdrVideoSegment:
            videoRequested.withLock { $0 = true }
        default:
            break
        }
        do {
            switch route {
            case .master:
                return .playlist(playlists.master(start: startSelection.withLock { $0 }))
            case .videoPlaylist:
                return .playlist(playlists.videoPlaylist(start: startOffset.withLock { $0 }))
            case .audioPlaylist(let track):
                guard context.media.audio.indices.contains(track) else { return Response(status: .notFound) }
                return .playlist(playlists.audioPlaylist(track: track, start: startOffset.withLock { $0 }))
            case .videoInit:
                let token = context.token
                let logger = logger
                return .mp4(try await inits.data(for: "video") {
                    let data = try InitSegmentBuilder.video(context, token: token)
                    logger.category(.remux).info("init_video.mp4: \(InitSegmentBuilder.describeVideo(data))")
                    return data
                }, audio: false)
            case .audioInit(let track):
                guard context.media.audio.indices.contains(track) else { return Response(status: .notFound) }
                let token = context.token
                let audio = context.media.audio[track]
                return .mp4(try await inits.data(for: "audio-\(track)") { try InitSegmentBuilder.audio(context, track: audio, token: token) }, audio: true)
            case .videoSegment(let index):
                checkTicks(runtimeTicks, index: index, file: fileName)
                if let gate = videoGate, context.plan.segments.indices.contains(index) {
                    let segments = context.plan.segments
                    let start = segments[index].runtimeTicks
                    let end = index + 1 < segments.count ? segments[index + 1].runtimeTicks : start + Int64(segments[index].duration * 10_000_000)
                    let startsRun = gate.startsRun(index)
                    let logger = logger
                    return try await serve(index, track: 0, from: video, audio: false) {
                        await gate.hold(segment: index, range: start..<end, startsRun: startsRun, logger: logger)
                    }
                }
                return try await serve(index, track: 0, from: video, audio: false)
            case .audioSegment(let track, let index):
                guard context.media.audio.indices.contains(track) else { return Response(status: .notFound) }
                checkTicks(runtimeTicks, index: index, file: fileName)
                return try await serve(index, track: track, from: audio, audio: true)
            case .sdrMaster:
                guard context.hasSDRMaster else { return Response(status: .notFound) }
                return .playlist(playlists.master(sdr: true, start: startSelection.withLock { $0 }))
            case .sdrVideoPlaylist:
                guard context.hasSDRMaster else { return Response(status: .notFound) }
                return .playlist(playlists.sdrVideoPlaylist(start: startOffset.withLock { $0 }))
            case .sdrVideoInit:
                guard context.hasSDRMaster else { return Response(status: .notFound) }
                let token = context.token
                return .mp4(try await inits.data(for: "video-sdr") {
                    guard let rewriter = context.sdrRewriter else { return try PlaceholderVideo.initSegment(context, sdr: true) }
                    return try InitSegmentBuilder.video(context, rewriter: rewriter, token: token)
                }, audio: false)
            case .sdrVideoSegment(let index):
                guard context.hasSDRMaster else { return Response(status: .notFound) }
                checkTicks(runtimeTicks, index: index, file: fileName)
                return try await serve(index, track: 0, from: sdrVideo, audio: false)
            case .subtitlePlaylist(let track):
                guard context.media.subtitles.indices.contains(track) else { return Response(status: .notFound) }
                return .playlist(playlists.subtitlePlaylist(track: track))
            case .subtitleSegment(let track, let index):
                guard context.media.subtitles.indices.contains(track), (0..<context.subtitleGrid.count).contains(index) else { return Response(status: .notFound) }
                let subtitle = context.media.subtitles[track]
                if let external = subtitle.external {
                    guard index == 0 else { return Response(status: .notFound) }
                    guard case .text(let cues) = external else { return .webVTT(WebVTT.document([])) }
                    let origin = context.originTicks
                    let shifted = cues.compactMap { cue -> SubtitleCue? in
                        var cue = cue
                        cue.startTicks = max(0, cue.startTicks - origin)
                        cue.endTicks -= origin
                        return cue.endTicks > cue.startTicks ? cue : nil
                    }
                    return .webVTT(WebVTT.document(shifted))
                }
                guard let format = subtitle.textFormat else { return .webVTT(WebVTT.document([])) }
                let cues: [SubtitleCue]
                if let collected = textSubtitles.cues(track: track, segment: index) {
                    cues = collected
                } else {
                    let token = CancellationToken(parent: context.token)
                    let emptyAfter = Mutex<ClosedRange<Int>?>(nil)
                    cues = try await subtitleCues.value(track: track, segment: index, token: token) {
                        let result = try SubtitleCueReader.readDetailed(context: context, track: subtitle, format: format, segment: index, token: token)
                        emptyAfter.withLock { $0 = result.emptyAfter }
                        return result.cues
                    }
                    if let range = emptyAfter.withLock({ $0 }) {
                        await subtitleCues.markLoaded(track: track, segments: range, value: [])
                    }
                }
                if cues.isEmpty {
                    let grid = context.subtitleGrid
                    return .webVTT(WebVTT.emptySegment(startTicks: grid.startTicks(of: index), endTicks: grid.endTicks(of: index)))
                }
                return .webVTT(WebVTT.document(cues))
            case .iFramePlaylist:
                guard let trickplay = playlists.trickplay, let text = playlists.iFramePlaylist() else { return Response(status: .notFound) }
                // SDR JPEGs in an HDR master on an SDR display are the one thing left, so
                // AVPlayer would play the stills as the video instead of refusing the master.
                // Held until a video file is asked for, which says the video variant was taken;
                // without one the item fails on the 404.
                if context.hasSDRMaster, trickplay.videoRange == .sdr, !(await waitForVideoRequest()) {
                    iFramePlaylistWithheld.withLock { $0 = true }
                    logger.info("iframe.m3u8 withheld: no video asked for within \(Self.iFramePlaylistWaitSeconds) s, so the video variant was refused")
                    return Response(status: .notFound)
                }
                trickplay.prefetch(fromPlaylistSeconds: startOffset.withLock { $0 } ?? 0)
                return .playlist(text)
            case .iFrameInit:
                guard let trickplay = playlists.trickplay else { return Response(status: .notFound) }
                return .mp4(try await trickplay.initSegmentData(), audio: false)
            case .iFrameSegment(let index):
                guard let trickplay = playlists.trickplay else { return Response(status: .notFound) }
                return .mp4(try await trickplay.fragment(index), audio: false)
            }
        } catch EnhancedPlayerError.segmentOutOfRange {
            return Response(status: .notFound)
        } catch EnhancedPlayerError.cancelled {
            logger.debug("\(fileName): cancelled")
            return Response(status: .internalServerError)
        } catch {
            if !(error is CancellationError) {
                logger.error("\(fileName): \(error.logDescription)")
            }
            return Response(status: .internalServerError)
        }
    }

    private func waitForVideoRequest() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(Self.iFramePlaylistWaitSeconds)
        while !videoRequested.withLock({ $0 }) {
            guard ContinuousClock.now < deadline, !context.token.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    /// The segment's file, sent once `hold` (if any) has returned; the two run side by side.
    private func serve(_ index: Int, track: Int, from pipeline: SegmentPipeline, audio: Bool, hold: (@Sendable () async -> Void)? = nil) async throws -> Response {
        async let file = pipeline.segment(index, track: track)
        if let hold { await hold() }
        let segment = try await file
        do {
            return try Response.segment(segment, audio: audio) { delivered in
                pipeline.didFinishSending(segment, delivered: delivered)
            }
        } catch {
            pipeline.didFinishSending(segment, delivered: false)
            throw error
        }
    }

    /// `runtimeTicks` is the segment's start in the playlist timeline. A restart seeks
    /// to exactly that keyframe through the plan, which is where the ticks came from,
    /// so the two can only disagree for a stale or hand-written URL.
    private func checkTicks(_ ticks: Int64?, index: Int, file: String) {
        guard let ticks, context.plan.segments.indices.contains(index) else { return }
        let expected = context.plan.segments[index].runtimeTicks
        if ticks != expected {
            logger.warning("\(file): runtimeTicks \(ticks) does not match the plan (\(expected)); using the segment index")
        }
    }

    func stopSegments() {
        video.stop()
        sdrVideo.stop()
        audio.stop()
    }

    func cancelConnections() {
        context.token.cancel()
        playlists.trickplay?.stop()
        context.file.closeConnections()
    }

    func shutdown() {
        cancelConnections()
        thumbnailDecoder?.stop()
        stopSegments()
        context.file.close()
        directory.remove()
    }
}
