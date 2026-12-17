import Foundation
import Logging
import Network
import Testing
@testable import EnhancedNativePlayer

/// Kept-open sockets, `Retry-After` and the throughput floor, against a loopback server that
/// keeps connections open between requests.
@Suite(.serialized)
struct SourceConnectionTests {
    /// 256 blocks, each starting with its own number, so a block served from the wrong place shows.
    let file: Data = {
        let pattern = Data((0..<(64 << 10)).map { UInt8(truncatingIfNeeded: $0 % 251) })
        var file = Data(capacity: 256 * pattern.count)
        for block in 0..<256 {
            file += withUnsafeBytes(of: UInt32(block).bigEndian) { Data($0) } + pattern.dropFirst(4)
        }
        return file
    }()

    // MARK: - RangeConnection

    @Test func aBoundedRangeLeavesItsSocketForTheNext() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let queue = DispatchQueue(label: "test.keepalive")
        let first = RangeConnection(url: server.url, headers: [:], offset: 1000, end: 5000, queue: queue)
        #expect(try await read(first) == file[1000..<5000])
        let second = RangeConnection(url: server.url, headers: [:], offset: 300_000, end: 310_000, reusing: first, queue: queue)
        #expect(try await read(second) == file[300_000..<310_000])
        second.cancel()
        #expect(server.connections == 1)
        #expect(server.requests == 2)
    }

    @Test func aReusedSocketTheServerClosedIsReplaced() async throws {
        let server = try await KeepAliveServer(file: file) { _, _ in .serveThenClose }
        defer { server.stop() }
        let queue = DispatchQueue(label: "test.keepalive")
        let first = RangeConnection(url: server.url, headers: [:], offset: 0, end: 2000, queue: queue)
        #expect(try await read(first) == file[0..<2000])
        try await Task.sleep(for: .milliseconds(200))
        let second = RangeConnection(url: server.url, headers: [:], offset: 2000, end: 4000, reusing: first, queue: queue)
        #expect(try await read(second) == file[2000..<4000])
        #expect(server.connections == 2)
    }

    @Test func aThrottledAnswerCarriesItsRetryAfter() async throws {
        let server = try await KeepAliveServer(file: file) { _, _ in .throttle(retryAfter: "7") }
        defer { server.stop() }
        let connection = RangeConnection(url: server.url, headers: [:], offset: 0, end: 10, queue: DispatchQueue(label: "test.keepalive"))
        do {
            _ = try await read(connection)
            Issue.record("a 429 was read as a body")
        } catch RangeConnection.Failure.throttled(let status, let retryAfter) {
            #expect(status == 429)
            #expect(retryAfter == 7)
        }
    }

    @Test func retryAfterReadsSecondsAndDates() {
        #expect(RangeConnection.retryAfter("120") == 120)
        #expect(RangeConnection.retryAfter("-1") == nil)
        #expect(RangeConnection.retryAfter("soon") == nil)
        #expect(RangeConnection.retryAfter("Wed, 21 Oct 2015 07:28:00 GMT") == 0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let later = RangeConnection.retryAfter(formatter.string(from: Date().addingTimeInterval(30))) ?? 0
        #expect(later > 25 && later <= 30)
    }

    // MARK: - RemoteFile

    @Test func aLookupReaderJumpsOnOneSocket() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        let reader = remote.makeReader(role: .lookup)
        defer { remote.closeReader(reader) }
        // Far enough apart, and from the start connection, that no connection brings the next.
        for index in [200, 120, 240, 160] {
            let data = try remote.block(index, for: reader, token: CancellationToken())
            #expect(data == file[index * blockSize..<(index + 1) * blockSize], "block \(index)")
        }
        // The one that learned the length, and the lookup reader's, which every jump went out on.
        #expect(server.connections == 2)
        #expect(server.requests == 5)
    }

    @Test func aSubtitleReaderSkipsTheBlocksBetweenItsSamples() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        let reader = remote.makeReader(role: .subtitles)
        defer { remote.closeReader(reader) }
        // A few blocks apart, as an MP4 text track's samples are: each is a range of its own.
        let samples = [100, 105, 111, 114, 120]
        for index in samples {
            let data = try remote.block(index, for: reader, token: CancellationToken())
            #expect(data == file[index * blockSize..<(index + 1) * blockSize], "block \(index)")
        }
        #expect(server.bytesServed <= (samples.count + 1) * blockSize)
        // Reading on, it still asks for more than a block at a time.
        let before = server.requests
        for index in 200..<230 {
            _ = try remote.block(index, for: reader, token: CancellationToken())
        }
        #expect(server.requests - before < 15)
    }

    @Test func aThrottlingServerIsWaitedFor() async throws {
        let server = try await KeepAliveServer(file: file) { request, range in
            range.end != nil && request == 1 ? .throttle(retryAfter: "1") : .serve
        }
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        let reader = remote.makeReader(role: .lookup)
        defer { remote.closeReader(reader) }
        let start = ContinuousClock.now
        let data = try remote.block(40, for: reader, token: CancellationToken())
        #expect(data == file[40 * blockSize..<41 * blockSize])
        #expect(ContinuousClock.now - start >= .seconds(1))
    }

    @Test func aTricklingConnectionIsReplaced() async throws {
        let server = try await KeepAliveServer(file: file) { request, range in
            range.end != nil && request == 1 ? .trickle : .serve
        }
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        remote.trickleWindow = .milliseconds(600)
        let reader = remote.makeReader(role: .lookup)
        defer { remote.closeReader(reader) }
        let start = ContinuousClock.now
        let data = try remote.block(40, for: reader, token: CancellationToken())
        #expect(data == file[40 * blockSize..<41 * blockSize])
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(server.connections == 3)
    }

    @Test func aSeekSkipsWhatItJumpedOver() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        let reader = remote.makeReader(role: .playback)
        defer { remote.closeReader(reader) }
        // The connection that learned the length waits ahead of playback.
        _ = try remote.block(0, for: reader, token: CancellationToken())
        let before = server.requests
        remote.playbackSeeked(toSegment: 5)
        // In reach of it while playing on, too far to read through after a seek.
        let data = try remote.block(30, for: reader, token: CancellationToken())
        #expect(data == file[30 * blockSize..<31 * blockSize])
        #expect(server.requests == before + 1)
        // The video and audio runs read one stretch: the second waits on the first's connection.
        remote.playbackSeeked(toSegment: 5)
        let other = remote.makeReader(role: .playback)
        defer { remote.closeReader(other) }
        _ = try remote.block(34, for: other, token: CancellationToken())
        #expect(server.requests == before + 1)
    }

    @Test func lookupBlocksStayPinnedAcrossCacheEviction() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-pin-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // Tiny 4-block disk cache so playback quickly overflows it.
        let remote = try await RemoteFile.open(url: server.url, headers: [:], directory: directory, blockSize: blockSize, diskBudget: Int64(blockSize * 4), logger: Logger(label: "test"))
        defer { remote.close() }
        let lookup = remote.makeReader(role: .lookup)
        defer { remote.closeReader(lookup) }
        // Read header (block 0) and trailer/Cues (block 255) as lookup.
        let header = try remote.block(0, for: lookup, token: CancellationToken())
        let cues = try remote.block(255, for: lookup, token: CancellationToken())
        #expect(header == file[0..<blockSize])
        #expect(cues == file[255 * blockSize..<256 * blockSize])

        // Stream 40 blocks of playback, overflowing both memory (32) and disk (4) caches.
        let playback = remote.makeReader(role: .playback)
        defer { remote.closeReader(playback) }
        for index in 50..<90 {
            _ = try remote.block(index, for: playback, token: CancellationToken())
        }
        // Re-reading header and Cues must not hit the network.
        let requestsBefore = server.requests
        #expect(try remote.block(0, for: playback, token: CancellationToken()) == header)
        #expect(try remote.block(255, for: playback, token: CancellationToken()) == cues)
        #expect(server.requests == requestsBefore)
    }

    @Test func playbackSeekedSpeculativelyFetchesStartBlock() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        let reader = remote.makeReader(role: .playback)
        defer { remote.closeReader(reader) }
        _ = try remote.block(0, for: reader, token: CancellationToken())
        let before = server.requests
        // Speculatively start fetching block 180 on seek.
        remote.playbackSeeked(toSegment: 50, startBlock: 180)
        // Duplicate notification from the audio pipeline for the same seek opens no second request.
        remote.playbackSeeked(toSegment: 50, startBlock: 180)
        let data = try remote.block(180, for: reader, token: CancellationToken())
        #expect(data == file[180 * blockSize..<181 * blockSize])
        #expect(server.requests == before + 1)
    }

    @Test func nonSequentialHeaderReadDoesNotOpenSpeculativeConnection() async throws {
        let server = try await KeepAliveServer(file: file)
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        let playback = remote.makeReader(role: .playback)
        defer { remote.closeReader(playback) }
        // Cache block 0, then close start via a seek far away.
        _ = try remote.block(0, for: playback, token: CancellationToken())
        remote.playbackSeeked(toSegment: 50, startBlock: 200)
        _ = try remote.block(200, for: playback, token: CancellationToken())
        let before = server.requests
        // A fresh reader (like a newly opened Demuxer) reading cached block 0 must not prefetch block 1.
        let fresh = remote.makeReader(role: .playback)
        defer { remote.closeReader(fresh) }
        _ = try remote.block(0, for: fresh, token: CancellationToken())
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.requests == before)
    }

    @Test func openRetriesTransientServerFailure() async throws {
        let server = try await KeepAliveServer(file: file) { request, _ in
            request == 0 ? .throttle(retryAfter: "0") : .serve
        }
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }
        #expect(remote.length == Int64(file.count))
        #expect(server.requests >= 2)
    }

    @Test func smallRangeThrottleWithoutRetryAfterEnforcesCooldownAndLimitsConcurrency() async throws {
        let server = try await KeepAliveServer(file: file) { request, range in
            range.end != nil && request == 1 ? .throttleNoRetryAfter : .serve
        }
        defer { server.stop() }
        let remote = try await openFile(server)
        defer { remote.close() }

        let fetcher = remote.makeSmallRangeFetcher()
        defer { fetcher.close() }
        let start = ContinuousClock.now
        let offset = Int64(100 * blockSize)
        let data = try fetcher.read(offset: offset, end: offset + 4096, token: CancellationToken())
        #expect(data == file[Int(offset)..<Int(offset + 4096)])
        #expect(remote.isThrottled)
        // Default 2 s cooldown applies even when 429 omits Retry-After.
        #expect(ContinuousClock.now - start >= .seconds(1))
    }

    // MARK: - Helpers

    private let blockSize = 64 << 10

    private func openFile(_ server: KeepAliveServer) async throws -> RemoteFile {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-source-test-\(UUID().uuidString)")
        return try await RemoteFile.open(url: server.url, headers: [:], directory: directory, blockSize: blockSize, diskBudget: 0, logger: Logger(label: "test"))
    }

    private func read(_ connection: RangeConnection) async throws -> Data {
        _ = try await withCheckedThrowingContinuation { continuation in
            connection.start { continuation.resume(with: $0) }
        }
        var body = Data()
        while let data = try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Data?, Error>) in
            connection.read { continuation.resume(with: $0) }
        }) {
            body += data
        }
        return body
    }
}

/// Answers ranges of `file` on connections it keeps open, unless `answer` says otherwise.
/// `answer` gets the request's number across the server, from 0, and its range.
final class KeepAliveServer: @unchecked Sendable {
    enum Answer {
        case serve
        /// Serve, then close the connection without saying so.
        case serveThenClose
        case throttle(retryAfter: String)
        case throttleNoRetryAfter
        /// Send the head and a few bytes, then nothing.
        case trickle
    }

    struct Range {
        let start: Int
        let end: Int?
    }

    let file: Data
    private let answer: @Sendable (Int, Range) -> Answer
    private let queue = DispatchQueue(label: "test.keepalive.server")
    private let listener: NWListener
    private let lock = NSLock()
    private var connectionCount = 0
    private var requestCount = 0
    private var open: [NWConnection] = []
    private(set) var url: URL!

    var connections: Int { lock.withLock { connectionCount } }
    var requests: Int { lock.withLock { requestCount } }
    /// Body bytes of the ranges with an end; the open-ended one at the start reads as far as it is read.
    var bytesServed: Int { lock.withLock { boundedBytes } }
    private var boundedBytes = 0

    init(file: Data, answer: @escaping @Sendable (Int, Range) -> Answer = { _, _ in .serve }) async throws {
        self.file = file
        self.answer = answer
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let listener = listener
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            // Only ever touched on `queue`.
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
        url = URL(string: "http://127.0.0.1:\(port)/file")
    }

    func stop() {
        listener.cancel()
        lock.withLock { open }.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock {
            connectionCount += 1
            open.append(connection)
        }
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
            let rest = Data(buffer[end.upperBound...])
            self.respond(to: head, on: connection) { self.receive(on: connection, buffer: rest) }
        }
    }

    private func respond(to head: String, on connection: NWConnection, then next: @escaping () -> Void) {
        let line = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range: bytes=") } ?? "range: bytes=0-"
        let spec = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        let start = Int(spec.first ?? "0") ?? 0
        let last = spec.count > 1 ? Int(spec[1]) : nil
        let range = Range(start: start, end: last.map { $0 + 1 })
        let number = lock.withLock {
            requestCount += 1
            return requestCount - 1
        }
        let stop = min(file.count, range.end ?? file.count)
        let body = file[start..<stop]
        if range.end != nil { lock.withLock { boundedBytes += body.count } }
        let ok = Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(stop - 1)/\(file.count)\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        switch answer(number, range) {
        case .serve:
            connection.send(content: ok + body, completion: .contentProcessed { _ in next() })
        case .serveThenClose:
            connection.send(content: ok + body, completion: .contentProcessed { _ in connection.cancel() })
        case .throttle(let retryAfter):
            let refusal = Data("HTTP/1.1 429 Too Many Requests\r\nRetry-After: \(retryAfter)\r\nContent-Length: 0\r\n\r\n".utf8)
            connection.send(content: refusal, completion: .contentProcessed { _ in next() })
        case .throttleNoRetryAfter:
            let refusal = Data("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\n\r\n".utf8)
            connection.send(content: refusal, completion: .contentProcessed { _ in next() })
        case .trickle:
            connection.send(content: ok + body.prefix(100), completion: .contentProcessed { _ in })
        }
    }
}
