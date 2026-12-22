import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Logging
import UniformTypeIdentifiers

/// An HLS `#EXT-X-I-FRAME-STREAM-INF` rendition backing `iframe.m3u8`, `init_iframe.mp4` and
/// `iframe_{n}.mp4`. Conformed to by `TrickplayRendition` (sprite sheets),
/// `GeneratedTrickplayRendition` (on-the-fly JPEGs from the video) and
/// `DolbyVisionIFrameRendition` (Dolby Vision profile 5 keyframes).
protocol IFrameRendition: Sendable {
    var width: Int { get }
    var height: Int { get }
    var codecs: String { get }
    var videoRange: VideoRange { get }
    var bandwidth: Int { get }
    var averageBandwidth: Int { get }
    var entryCount: Int { get }
    func entryDuration(_ index: Int) -> Double
    func initSegmentData() async throws -> Data
    func fragment(_ index: Int) async throws -> Data
    /// The JPEG `fragment(_:)` wraps, nil when it holds something else.
    func still(_ index: Int) async throws -> Data?
    func prefetch(fromPlaylistSeconds seconds: Double)
    func stop()
    /// Whether `harvest(keyframeTimestamp:packetData:)` wants a copy of this keyframe's bytes.
    func wantsHarvest(keyframeTimestamp: Int64) -> Bool
    /// Opportunistically hands over a compressed keyframe packet already read by `VideoProducer`.
    func harvest(keyframeTimestamp: Int64, packetData: Data)
    /// Opportunistically hands over a decoded keyframe buffer already produced by `RenderedVideoDecoder`.
    func harvest(playlistTicks: Int64, pixelBuffer: CVPixelBuffer)
}

extension IFrameRendition {
    func still(_ index: Int) async throws -> Data? { nil }
    func wantsHarvest(keyframeTimestamp: Int64) -> Bool { false }
    func harvest(keyframeTimestamp: Int64, packetData: Data) {}
    func harvest(playlistTicks: Int64, pixelBuffer: CVPixelBuffer) {}
}

/// The I-frame rendition built from trickplay sprite sheets: `iframe.m3u8` has one entry per
/// second of the playlist timeline, and `iframe_{n}.mp4` is the thumbnail showing at that second,
/// cut out of its sheet and served as a Motion JPEG fragment. A thumbnail standing for 10 s is
/// therefore served 10 times, each time stamped at its own second.
///
/// Sheets are fetched when a thumbnail in them is first asked for. A sheet is decoded once and all
/// of its thumbnails encoded as JPEG together; those stay in memory for the session (a few MB).
final class TrickplayRendition: IFrameRendition, Sendable {
    /// A JPEG over this is encoded again at a lower quality, so the master's BANDWIDTH holds.
    static let maxStillBytes = 64 * 1024
    static let qualities: [CGFloat] = [0.8, 0.6, 0.4]

    let trickplay: Trickplay
    let index: TrickplayIndex
    let initSegment: Data
    /// Seconds of the playlist timeline, as the media playlists add up.
    let duration: Double
    /// Where the playlist timeline starts in the file's timeline, in seconds.
    let originSeconds: Double
    /// The media playlists' clock: the `tfdt` of the playlist timeline's start, in `MotionJPEGFragments.timescale`.
    let startTime: UInt64
    private let tiles: TrickplayTileStore
    private let prefetching = Mutex<Task<Void, Never>?>(nil)

    /// Nil, logged, when `trickplay` doesn't add up: playback goes ahead without thumbnails.
    init?(_ trickplay: Trickplay, duration: Double, originSeconds: Double, headers: [String: String], originURL: URL? = nil, logger: Logger) {
        if let problem = trickplay.problem {
            logger.warning("Trickplay left out: \(problem)")
            return nil
        }
        let index = TrickplayIndex(trickplay: trickplay, count: trickplay.thumbnailCount(fileSeconds: originSeconds + duration))
        self.trickplay = trickplay
        self.index = index
        self.duration = duration
        self.originSeconds = originSeconds
        self.startTime = UInt64(Timeline.leadInMicroseconds / 1000)
        self.initSegment = MotionJPEGFragments.initSegment(width: trickplay.width, height: trickplay.height)
        self.tiles = TrickplayTileStore(index: index, headers: headers, originURL: originURL, logger: logger)
        logger.info("Trickplay: \(index.count) thumbnails of \(trickplay.width)x\(trickplay.height) every \(trickplay.interval) ms in \(trickplay.sheets.count) sheets of \(trickplay.tileWidth)x\(trickplay.tileHeight)")
    }

    var width: Int { trickplay.width }
    var height: Int { trickplay.height }
    var codecs: String { "mjpg" }
    var videoRange: VideoRange { .sdr }

    func initSegmentData() async throws -> Data { initSegment }

    /// One entry per second; the last one takes what is left.
    var entryCount: Int {
        max(1, Int((duration - 0.000_5).rounded(.up)))
    }

    func entryDuration(_ index: Int) -> Double {
        min(1, duration - Double(index))
    }

    /// The highest bit rate one entry can reach: the largest still, plus its boxes, in a second.
    var bandwidth: Int {
        (Self.maxStillBytes + 512) * 8
    }

    /// One thumbnail a second, each the size the sheets average one at: their bit rate over the
    /// file times the seconds a thumbnail stands for.
    var averageBandwidth: Int {
        let perThumbnail = Double(trickplay.bandwidth) * Double(trickplay.interval) / 1000
        return min(bandwidth, max(1, Int(perThumbnail.rounded(.up))))
    }

    /// Fetches and cuts every sheet in the background, one at a time: first the one holding
    /// `seconds` of the playlist timeline, then those around it, nearest first, so scrubbing
    /// finds its thumbnails ready. Only the first call starts it.
    func prefetch(fromPlaylistSeconds seconds: Double) {
        let first = index.thumbnail(atFileSeconds: seconds + originSeconds).sheet
        let sheets = (0..<trickplay.sheets.count).filter { index.count(ofSheet: $0) > 0 }
        // Ahead before behind at the same distance.
        let order = sheets.sorted { (abs($0 - first), $0 < first ? 1 : 0) < (abs($1 - first), $1 < first ? 1 : 0) }
        let tiles = tiles
        prefetching.withLock { task in
            guard task == nil else { return }
            task = Task(priority: .utility) { await tiles.prefetch(order) }
        }
    }

    /// Stops `prefetch` after the sheet it is on.
    func stop() {
        prefetching.withLock { $0?.cancel() }
    }

    /// `iframe_{index}.mp4`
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
        let (sheet, tile) = self.index.thumbnail(atFileSeconds: Double(index) + originSeconds)
        return try await tiles.jpeg(sheet: sheet, tile: tile)
    }
}

/// Every thumbnail of a sheet as its own JPEG, by sheet. A sheet is fetched and decoded on first
/// use or by `prefetch`, then all of its thumbnails encoded; a thumbnail asked for before that is
/// done is encoded on its own and answered right away.
actor TrickplayTileStore {
    private enum Sheet {
        /// Being fetched and decoded.
        case loading(Task<DecodedSheet, Error>)
        /// Decoded, its thumbnails being encoded.
        case cutting(DecodedSheet, Task<Void, Never>)
        case ready([Data])
    }

    private enum Available {
        case decoded(DecodedSheet)
        case ready([Data])
    }

    private static let maxCacheBytes = 32 << 20

    private let index: TrickplayIndex
    private let headers: [String: String]
    private let originURL: URL?
    private let logger: Logger
    private var sheets: [Int: Sheet] = [:]
    private var readyOrder: [Int] = []
    private var readyBytes = 0

    init(index: TrickplayIndex, headers: [String: String], originURL: URL? = nil, logger: Logger) {
        self.index = index
        self.headers = headers
        self.originURL = originURL
        self.logger = logger
    }

    func jpeg(sheet: Int, tile: Int) async throws -> Data {
        switch try await available(sheet) {
        case .ready(let stills):
            return stills[min(tile, stills.count - 1)]
        case .decoded(let decoded):
            return try await runBlocking(label: "ENP.trickplay") { try decoded.still(tile) }
        }
    }

    /// Readies `order`'s sheets one after another, until the task running it is cancelled. A
    /// sheet that fails is left for the next request for it.
    func prefetch(_ order: [Int]) async {
        for sheet in order {
            guard !Task.isCancelled else { return }
            do {
                if case .decoded = try await available(sheet), case .cutting(_, let cutting) = sheets[sheet] {
                    await cutting.value
                }
            } catch {
                logger.warning("Trickplay sheet \(sheet) not prefetched: \(error.logDescription)")
            }
        }
    }

    /// The sheet's thumbnails once encoded, or else the decoded sheet, fetched first if need be.
    private func available(_ sheet: Int) async throws -> Available {
        while true {
            switch sheets[sheet] {
            case .ready(let stills):
                if let pos = readyOrder.lastIndex(of: sheet) { readyOrder.remove(at: pos) }
                readyOrder.append(sheet)
                return .ready(stills)
            case .cutting(let decoded, _):
                return .decoded(decoded)
            case .loading(let task):
                // `load` has moved the sheet on by the time this returns, or removed it and thrown.
                _ = try await task.value
            case nil:
                sheets[sheet] = .loading(Task { try await self.load(sheet) })
            }
        }
    }

    private func load(_ sheet: Int) async throws -> DecodedSheet {
        let started = ContinuousClock.now
        let trickplay = index.trickplay
        let layout = SheetLayout(columns: trickplay.tileWidth, count: index.count(ofSheet: sheet), width: trickplay.width, height: trickplay.height)
        do {
            let data = try await Self.fetch(trickplay.sheets[sheet], headers: headers, originURL: originURL)
            let decoded = try await runBlocking(label: "ENP.trickplay") { try DecodedSheet(data, layout: layout) }
            sheets[sheet] = .cutting(decoded, Task { await self.cutAll(sheet, decoded, started: started) })
            return decoded
        } catch {
            sheets[sheet] = nil
            throw error
        }
    }

    private func cutAll(_ sheet: Int, _ decoded: DecodedSheet, started: ContinuousClock.Instant) async {
        do {
            let stills = try await runBlocking(label: "ENP.trickplay") { try decoded.stills() }
            let bytes = stills.reduce(0) { $0 + $1.count }
            sheets[sheet] = .ready(stills)
            if let pos = readyOrder.lastIndex(of: sheet) { readyOrder.remove(at: pos) }
            readyOrder.append(sheet)
            readyBytes += bytes
            while readyBytes > Self.maxCacheBytes, readyOrder.count > 1 {
                let oldest = readyOrder.removeFirst()
                if case .ready(let evicted) = sheets.removeValue(forKey: oldest) {
                    readyBytes -= evicted.reduce(0) { $0 + $1.count }
                }
            }
            logger.info("Trickplay sheet \(sheet): \(stills.count) thumbnails, \(bytes / 1024) KB, in \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])))")
        } catch {
            sheets[sheet] = nil
            logger.error("Trickplay sheet \(sheet): \(error.logDescription)")
        }
    }

    /// Where a sheet's thumbnails are.
    struct SheetLayout: Sendable {
        var columns: Int
        /// Thumbnails in this sheet.
        var count: Int
        /// One thumbnail's size in pixels.
        var width: Int
        var height: Int
    }

    enum CutError: Error {
        case undecodable
        case noThumbnailInSheet(width: Int, height: Int)
        case unencodable
    }

    /// A sheet decoded, and how many of its thumbnails it holds whole. Immutable.
    struct DecodedSheet: @unchecked Sendable {
        let image: CGImage
        let layout: SheetLayout
        /// Thumbnails there are: the layout's count, or fewer when a last sheet cut down to the
        /// rows it fills ends at its last whole thumbnail.
        let count: Int

        private static let maxSheetDimension = 16_384
        private static let maxSheetPixels = 64_000_000

        init(_ data: Data, layout: SheetLayout) throws {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw CutError.undecodable
            }
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let pixelW = properties[kCGImagePropertyPixelWidth] as? Int,
               let pixelH = properties[kCGImagePropertyPixelHeight] as? Int {
                guard pixelW > 0, pixelH > 0,
                      pixelW <= Self.maxSheetDimension, pixelH <= Self.maxSheetDimension,
                      pixelW * pixelH <= Self.maxSheetPixels else {
                    throw CutError.undecodable
                }
            }
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  image.width <= Self.maxSheetDimension, image.height <= Self.maxSheetDimension,
                  image.width * image.height <= Self.maxSheetPixels
            else { throw CutError.undecodable }
            var count = 0
            while count < layout.count, Self.rect(count, layout).maxX <= CGFloat(image.width), Self.rect(count, layout).maxY <= CGFloat(image.height) {
                count += 1
            }
            guard count > 0 else { throw CutError.noThumbnailInSheet(width: image.width, height: image.height) }
            self.image = image
            self.layout = layout
            self.count = count
        }

        private static func rect(_ tile: Int, _ layout: SheetLayout) -> CGRect {
            CGRect(x: tile % layout.columns * layout.width, y: tile / layout.columns * layout.height, width: layout.width, height: layout.height)
        }

        /// One thumbnail as a JPEG; past the last, the last.
        func still(_ tile: Int) throws -> Data {
            guard let still = image.cropping(to: Self.rect(min(max(0, tile), count - 1), layout)) else { throw CutError.unencodable }
            return try TrickplayTileStore.encode(still)
        }

        /// Every thumbnail as a JPEG, row by row.
        func stills() throws -> [Data] {
            try (0..<count).map(still)
        }
    }

    /// Decodes a sheet and encodes each of its thumbnails, row by row, as a JPEG of its own. A last
    /// sheet cut down to the rows it fills ends at its last whole thumbnail.
    static func cut(_ data: Data, layout: SheetLayout) throws -> [Data] {
        try DecodedSheet(data, layout: layout).stills()
    }

    fileprivate static func encode(_ image: CGImage) throws -> Data {
        var smallest: Data?
        for quality in TrickplayRendition.qualities {
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw CutError.unencodable }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw CutError.unencodable }
            smallest = out as Data
            if out.length <= TrickplayRendition.maxStillBytes { break }
        }
        return smallest!
    }

    private static let maxSheetBytes = 32 << 20

    private static func fetch(_ url: URL, headers: [String: String], originURL: URL?) async throws -> Data {
        do {
            return try await AuxiliaryHTTP.fetch(url, headers: headers, originURL: originURL, maxBytes: maxSheetBytes)
        } catch AuxiliaryHTTP.FetchError.httpStatus(let status) {
            throw EnhancedPlayerError.http(status: status, url: url)
        } catch AuxiliaryHTTP.FetchError.responseTooLarge {
            throw EnhancedPlayerError.network("trickplay sheet exceeds \(maxSheetBytes >> 20) MB")
        } catch AuxiliaryHTTP.FetchError.unsupportedScheme {
            throw EnhancedPlayerError.network("unsupported URL scheme")
        }
    }
}
