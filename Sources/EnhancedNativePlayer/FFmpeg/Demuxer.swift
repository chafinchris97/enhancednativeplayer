import EPLibavcodec
import EPLibavformat
import EPLibavutil
import Foundation

private protocol DemuxerIO: AnyObject {
    var token: CancellationToken { get }
    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int32
    func seek(offset: Int64, whence: Int32) -> Int64
}

extension RemoteCursor: DemuxerIO {}

/// `AVIOContext` cursor backed by `SmallRangeFetcher`: serves pinned headers/indexes from
/// `RemoteFile`'s cache and fetches uncached seeks in small bounded windows (starting at
/// `initialWindow` and growing only if a large frame overflows it).
final class SmallRangeCursor: DemuxerIO {
    let fetcher: SmallRangeFetcher
    private let tokenBox: Mutex<CancellationToken>
    var token: CancellationToken { tokenBox.withLock { $0 } }
    private let initialWindow: Int
    private let maxWindow: Int
    private(set) var position: Int64 = 0
    private var bufferStart: Int64 = -1
    private var buffer = Data()
    private var window: Int

    init(fetcher: SmallRangeFetcher, token: CancellationToken, initialWindow: Int = 256 << 10, maxWindow: Int = 1 << 20) {
        self.fetcher = fetcher
        self.tokenBox = Mutex(token)
        self.initialWindow = max(64 << 10, initialWindow)
        self.maxWindow = max(self.initialWindow, maxWindow)
        self.window = self.initialWindow
    }

    func setToken(_ newToken: CancellationToken) {
        tokenBox.withLock { $0 = newToken }
    }

    func read(into target: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int32 {
        let currentToken = token
        if currentToken.isCancelled { return FF.errorExit }
        let length = fetcher.fileLength
        if position >= length { return FF.errorEOF }

        let bufferEnd = bufferStart >= 0 ? bufferStart + Int64(buffer.count) : -1
        if position < bufferStart || position >= bufferEnd {
            let sequential = bufferEnd >= 0 && position == bufferEnd
            window = sequential ? min(window * 2, maxWindow) : initialWindow
            let fetchSize = max(window, capacity)
            let remaining = max(0, length - position)
            let end = position + min(remaining, Int64(fetchSize))
            do {
                buffer = try fetcher.read(offset: position, end: end, token: currentToken)
                bufferStart = position
            } catch EnhancedPlayerError.cancelled {
                return FF.errorExit
            } catch {
                return -EIO
            }
        }

        let offset = Int(position - bufferStart)
        let available = buffer.count - offset
        guard available > 0 else { return FF.errorEOF }
        let count = min(capacity, available)
        buffer.withUnsafeBytes { raw in
            target.update(from: raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count)
        }
        position += Int64(count)
        return Int32(count)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        let mode = whence & ~FF.seekForce
        if mode == FF.seekSize { return fetcher.fileLength }
        let target: Int64
        switch mode {
        case SEEK_SET:
            target = offset
        case SEEK_CUR:
            let (sum, overflow) = position.addingReportingOverflow(offset)
            guard !overflow else { return -1 }
            target = sum
        case SEEK_END:
            let (sum, overflow) = fetcher.fileLength.addingReportingOverflow(offset)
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

private final class CursorBox {
    let io: any DemuxerIO
    init(_ io: any DemuxerIO) { self.io = io }
}

private func remoteRead(_ opaque: UnsafeMutableRawPointer?, _ buffer: UnsafeMutablePointer<UInt8>?, _ size: Int32) -> Int32 {
    guard let opaque, let buffer, size > 0 else { return FF.errorEOF }
    return Unmanaged<CursorBox>.fromOpaque(opaque).takeUnretainedValue().io.read(into: buffer, capacity: Int(size))
}

private func remoteSeek(_ opaque: UnsafeMutableRawPointer?, _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let opaque else { return -1 }
    return Unmanaged<CursorBox>.fromOpaque(opaque).takeUnretainedValue().io.seek(offset: offset, whence: whence)
}

private func remoteInterrupt(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    return Unmanaged<CursorBox>.fromOpaque(opaque).takeUnretainedValue().io.token.isCancelled ? 1 : 0
}

/// An `AVFormatContext` reading the remote file through a `RemoteCursor` or `SmallRangeCursor`.
/// Each producer owns its own demuxer; they share the `RemoteFile` block cache.
final class Demuxer {
    private(set) var context: UnsafeMutablePointer<AVFormatContext>?
    private var avio: UnsafeMutablePointer<AVIOContext>?
    private let cursor: Unmanaged<CursorBox>

    convenience init(file: RemoteFile, token: CancellationToken, findStreamInfo: Bool = true, role: ReadRole = .lookup) throws {
        try self.init(
            io: RemoteCursor(file: file, token: token, role: role),
            name: file.url.lastPathComponent,
            bufferSize: 256 * 1024,
            findStreamInfo: findStreamInfo
        )
    }

    convenience init(file: RemoteFile, smallRange: SmallRangeFetcher, initialWindow: Int = 256 << 10, token: CancellationToken) throws {
        try self.init(
            io: SmallRangeCursor(fetcher: smallRange, token: token, initialWindow: initialWindow),
            name: file.url.lastPathComponent,
            bufferSize: 64 * 1024,
            findStreamInfo: false
        )
    }

    private init(io: any DemuxerIO, name: String, bufferSize: Int32, findStreamInfo: Bool) throws {
        cursor = Unmanaged.passRetained(CursorBox(io))
        guard let buffer = av_malloc(Int(bufferSize))?.assumingMemoryBound(to: UInt8.self) else {
            cursor.release()
            throw EnhancedPlayerError.ffmpeg(operation: "av_malloc", code: -ENOMEM, message: "out of memory")
        }
        guard let avioCtx = avio_alloc_context(buffer, bufferSize, 0, cursor.toOpaque(), remoteRead, nil, remoteSeek) else {
            av_free(buffer)
            cursor.release()
            throw EnhancedPlayerError.ffmpeg(operation: "avio_alloc_context", code: -ENOMEM, message: "out of memory")
        }
        avio = avioCtx

        guard let allocated = avformat_alloc_context() else {
            close()
            throw EnhancedPlayerError.ffmpeg(operation: "avformat_alloc_context", code: -ENOMEM, message: "out of memory")
        }
        var ctx: UnsafeMutablePointer<AVFormatContext>? = allocated
        allocated.pointee.pb = avioCtx
        allocated.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        allocated.pointee.interrupt_callback = AVIOInterruptCB(callback: remoteInterrupt, opaque: cursor.toOpaque())
        let opened = avformat_open_input(&ctx, name.isEmpty ? "remote" : name, nil, nil)
        guard opened >= 0, let ctx else {
            close()
            throw EnhancedPlayerError.ffmpeg(operation: "avformat_open_input", code: opened, message: FF.errorString(opened))
        }
        context = ctx
        if findStreamInfo {
            let found = avformat_find_stream_info(ctx, nil)
            if found < 0 {
                close()
                throw EnhancedPlayerError.ffmpeg(operation: "avformat_find_stream_info", code: found, message: FF.errorString(found))
            }
        }
    }

    deinit { close() }

    var formatContext: UnsafeMutablePointer<AVFormatContext> { context! }

    func stream(_ index: Int32) throws -> UnsafeMutablePointer<AVStream> {
        let count = streamCount
        guard index >= 0, index < count,
              let streams = formatContext.pointee.streams,
              let stream = streams[Int(index)] else {
            throw EnhancedPlayerError.ffmpeg(
                operation: "stream(\(index))",
                code: -EINVAL,
                message: "stream index \(index) out of range (stream count \(count))"
            )
        }
        return stream
    }

    var streamCount: Int32 {
        Int32(min(formatContext.pointee.nb_streams, UInt32(Int32.max)))
    }

    /// Switches the active cancellation token for a `SmallRangeCursor`-backed demuxer between jobs.
    func setSmallRangeToken(_ token: CancellationToken) {
        (cursor.takeUnretainedValue().io as? SmallRangeCursor)?.setToken(token)
    }

    /// Tells the demuxer to drop every stream but `keep`, which skips their payload parsing.
    func discardAll(except keep: Set<Int32>) {
        for index in 0..<streamCount {
            if let stream = try? stream(index) {
                stream.pointee.discard = keep.contains(index) ? AVDISCARD_DEFAULT : AVDISCARD_ALL
            }
        }
    }

    /// Seeks `stream` to the index entry at or before `timestamp` (in that stream's time base).
    func seek(stream: Int32, timestamp: Int64) throws {
        try FF.check(av_seek_frame(formatContext, stream, timestamp, AVSEEK_FLAG_BACKWARD), "av_seek_frame")
    }

    /// Reads the next packet. Returns `false` at end of file.
    func read(into packet: Packet) throws -> Bool {
        packet.unref()
        let result = av_read_frame(formatContext, packet.pointer)
        if result == FF.errorEOF { return false }
        if result == FF.errorExit { throw EnhancedPlayerError.cancelled }
        try FF.check(result, "av_read_frame")
        return true
    }

    private func close() {
        if context != nil {
            avformat_close_input(&context)
        }
        if avio != nil {
            av_freep(&avio!.pointee.buffer)
            avio_context_free(&avio)
            cursor.release()
        }
    }
}
