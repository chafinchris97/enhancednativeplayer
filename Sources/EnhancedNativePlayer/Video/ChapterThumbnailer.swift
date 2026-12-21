import CoreVideo
import EPLibavcodec
import EPLibavformat
import EPLibavutil
import Foundation
import Logging

/// Pictures for chapters that have none: the video at each chapter's start, as a JPEG.
///
/// Only keyframes are decoded, each on its own, so a picture costs one packet read and one
/// frame decoded, never the frames between a keyframe and an exact time. Hardware VideoToolbox
/// handles H.264 / HEVC (and hardware AV1), with FFmpeg as fallback. The first keyframe at
/// or after the chapter's start is tried first; a nearly black one (a fade, a title card's lead-in)
/// gives way to a later keyframe of the same chapter, up to `attempts` in all, and the brightest
/// one tried is kept.
///
/// Reads through a cache-first small-range fetcher of its own, so playback's connection and block
/// cache are never disturbed. Not thread-safe: one thread uses it at a time.
final class ChapterThumbnailer {
    /// The picture's height in pixels, at most; its width follows the video's display aspect.
    static let height = 360
    /// Keyframes tried per chapter before the brightest one so far is kept.
    static let attempts = 3
    /// How far past the last keyframe tried the next one is looked for, in 100 ns ticks.
    static let retryStep: Int64 = 30_000_000
    /// Average luma below this share of the nominal range counts as black.
    static let darkLevel = 0.08

    private let file: RemoteFile
    private let fetcher: SmallRangeFetcher
    private var demuxer: Demuxer?
    private let decoder: SharedThumbnailDecoder
    private let ownsDecoder: Bool
    private let streamIndex: Int32
    private let packet = Packet()
    private let token: CancellationToken
    private let logger: Logger
    /// Index timestamps, byte positions, optional sample sizes (MP4) and presentation times (100 ns ticks).
    private let keyframes: [Int64]
    private let positions: [Int64]
    private let sizes: [Int32]
    private let usesDirectSamples: Bool
    private let keyframeTicks: [Int64]
    private let targetSize: (width: Int, height: Int)

    /// Nil when the video can't be pictured here: Dolby Vision profile 5 has no base layer
    /// a plain decoder shows in the right colours, and some codecs have no decoder in the build.
    init?(file: RemoteFile, media: MediaInfo, sharedDecoder: SharedThumbnailDecoder? = nil, token: CancellationToken, logger: Logger) {
        let video = media.video
        guard KeyframeThumbnailDecoder.canDecode(video) else {
            if video.dolbyVision?.profile != 5 {
                logger.notice("No decoder for \(video.rendered?.codecName ?? "\(video.codec)") video; chapters keep no pictures")
            }
            return nil
        }
        guard let decoder = sharedDecoder ?? SharedThumbnailDecoder(video: video, logger: logger) else {
            return nil
        }
        let fetcher = file.makeSmallRangeFetcher()
        let usesDirect = media.keyframes.usesDecodeTimestamps && media.keyframes.sizes.count == media.keyframes.timestamps.count
        var openedDemuxer: Demuxer?
        if !usesDirect {
            guard let demuxer = try? Demuxer(file: file, smallRange: fetcher, token: token) else {
                fetcher.close()
                if sharedDecoder == nil { decoder.stop() }
                return nil
            }
            demuxer.discardAll(except: [video.streamIndex])
            openedDemuxer = demuxer
        }

        self.file = file
        self.fetcher = fetcher
        self.demuxer = openedDemuxer
        self.decoder = decoder
        self.ownsDecoder = sharedDecoder == nil
        self.streamIndex = video.streamIndex
        self.token = token
        self.logger = logger
        let shift = media.keyframes.usesDecodeTimestamps ? media.keyframes.presentationOffset : 0
        let timeBase = media.keyframes.timeBase
        self.keyframes = media.keyframes.timestamps
        self.positions = media.keyframes.positions
        self.sizes = media.keyframes.sizes
        self.usesDirectSamples = usesDirect
        self.keyframeTicks = keyframes.map { timeBase.rescaleNearest($0 + shift, to: .ticks) }
        self.targetSize = KeyframeThumbnailDecoder.targetSize(
            width: video.width,
            height: video.height,
            sampleAspect: video.sampleAspect,
            maxWidth: Self.height * 4,
            maxHeight: Self.height
        )
    }

    deinit {
        fetcher.close()
        if ownsDecoder { decoder.stop() }
    }

    /// A JPEG of the chapter running over `range` (the file's timeline), nil when no keyframe
    /// in or before it decodes.
    func picture(for range: Range<Duration>) -> Data? {
        autoreleasepool {
            let startDouble = (range.lowerBound.timeInterval * 1e7).rounded()
            let endDouble = (range.upperBound.timeInterval * 1e7).rounded()
            guard startDouble.isFinite, endDouble.isFinite,
                  abs(startDouble) < Double(Int64.max / 2),
                  abs(endDouble) < Double(Int64.max / 2) else { return nil }
            let start = Int64(startDouble)
            let end = Int64(endDouble)
            var candidates: [Int] = []
            var from = start
            while candidates.count < Self.attempts {
                let index = firstKeyframe(atOrAfter: from)
                guard index < keyframeTicks.count, keyframeTicks[index] < end else { break }
                candidates.append(index)
                from = keyframeTicks[index] + Self.retryStep
            }
            // No keyframe inside the chapter: the one it starts in.
            if candidates.isEmpty, let before = keyframeTicks.lastIndex(where: { $0 <= start }) { candidates = [before] }

            var best: (buffer: CVPixelBuffer, brightness: Double)?
            for index in candidates {
                if token.isCancelled || file.isThrottled { return nil }
                guard let decoded = decodeKeyframe(index) else { continue }
                if best == nil || decoded.brightness > best!.brightness {
                    best = decoded
                }
                if decoded.brightness >= Self.darkLevel { break }
            }
            guard let best else { return nil }
            return KeyframeThumbnailDecoder.encode(best.buffer, targetSize: targetSize, maxBytes: Int.max, qualities: [0.8])
        }
    }

    private func firstKeyframe(atOrAfter ticks: Int64) -> Int {
        var low = 0, high = keyframeTicks.count
        while low < high {
            let mid = (low + high) / 2
            if keyframeTicks[mid] < ticks { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static let maxDirectSampleBytes: Int64 = 32 << 20

    /// Reads keyframe `index` (exact MP4 byte range or demuxer seek) and decodes it alone.
    private func decodeKeyframe(_ index: Int) -> (buffer: CVPixelBuffer, brightness: Double)? {
        if usesDirectSamples, index < positions.count, index < sizes.count {
            let pos = positions[index]
            let size = Int64(sizes[index])
            if pos >= 0, size > 0, size <= Self.maxDirectSampleBytes {
                let (end, overflow) = pos.addingReportingOverflow(size)
                if !overflow {
                    do {
                        let bytes = try fetcher.read(offset: pos, end: end, token: token)
                        if let decoded = decoder.decodeAndMeasure(bytes) { return decoded }
                    } catch {
                        if !token.isCancelled { logger.debug("Chapter picture: keyframe \(index) not read directly: \(error)") }
                        return nil
                    }
                }
            }
        }
        if demuxer == nil {
            guard let opened = try? Demuxer(file: file, smallRange: fetcher, token: token) else { return nil }
            opened.discardAll(except: [streamIndex])
            demuxer = opened
        }
        guard let demuxer else { return nil }
        do {
            try demuxer.seek(stream: streamIndex, timestamp: keyframes[index])
            var found = false
            for _ in 0..<64 {
                guard try demuxer.read(into: packet) else { break }
                if packet.streamIndex == streamIndex, packet.pointer.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                    found = true
                    break
                }
            }
            guard found else { return nil }
        } catch {
            self.demuxer = nil
            if !token.isCancelled { logger.debug("Chapter picture: keyframe \(index) not read: \(error)") }
            return nil
        }
        defer { packet.unref() }
        guard let stream = try? demuxer.stream(streamIndex) else { return nil }
        let codecParams = UnsafePointer(stream.pointee.codecpar)
        return decoder.decodeAndMeasure(packet, codecParameters: codecParams)
    }
}
