import Foundation
import Logging

/// Something that writes segments for one run, on the run's own thread.
protocol SegmentProducer: Sendable {
    func produce(_ run: RemuxRun) throws
}

/// One remux pass from `startSegment` forward. Lives on a dedicated thread.
final class RemuxRun: @unchecked Sendable {
    let id: UInt64
    let track: Int
    let startSegment: Int
    let directory: URL
    let token: CancellationToken
    private weak var pipeline: SegmentPipeline?

    fileprivate init(id: UInt64, track: Int, startSegment: Int, directory: URL, token: CancellationToken, pipeline: SegmentPipeline) {
        self.id = id
        self.track = track
        self.startSegment = startSegment
        self.directory = directory
        self.token = token
        self.pipeline = pipeline
    }

    /// Opens `segment` and hands it to any waiting request, which gets its bytes as they
    /// are written.
    func begin(segment: Int) throws -> SegmentFile {
        try token.throwIfCancelled()
        guard let pipeline else { throw EnhancedPlayerError.cancelled }
        let file = try SegmentFile(segment: segment, url: directory.appendingPathComponent(pipeline.fileName(segment: segment, track: track)))
        try pipeline.runDidBegin(self, file)
        return file
    }

    /// Ends a segment whose every byte has been written.
    func finish(_ file: SegmentFile) throws {
        try file.finish()
        pipeline?.runDidFinish(self, file)
    }

    /// Blocks while `segment` would be more than `segmentsAhead` past the newest request.
    func waitForWindow(before segment: Int) throws {
        guard let pipeline else { throw EnhancedPlayerError.cancelled }
        try pipeline.waitForWindow(self, segment: segment)
    }
}

/// Serves segments of one kind (video, or the selected audio track) and drives the
/// remux run behind them.
///
/// - A request for a segment that is ready or being written is answered from its file,
///   as it grows if need be; the file is deleted once all of it is sent.
/// - A request for the segment after the newest requested one, or one the run is about to
///   begin, waits for it and moves the window so a paused run resumes.
/// - Anything else (a seek past what is made, a segment already sent, a different
///   audio track) stops the run, deletes its segments and starts a new run there.
final class SegmentPipeline: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let track: Int
        let continuation: CheckedContinuation<SegmentFile, Error>
    }

    /// A segment of the current run, from its first fragment until it has been sent.
    private final class Entry {
        let file: SegmentFile
        /// The responses it is being sent in.
        var responses = 0
        /// A response has sent all of it.
        var delivered = false

        init(file: SegmentFile) { self.file = file }
    }

    let name: String
    private let directory: URL
    private let segmentCount: Int
    private let segmentsAhead: Int
    private let producer: @Sendable (Int) -> SegmentProducer
    private let fileNamer: @Sendable (Int, Int) -> String
    private let parentToken: CancellationToken
    private let logger: Logger
    /// Called with the segment a request moved the run to: the player seeked.
    private let onSeek: (@Sendable (Int) -> Void)?

    private let condition = NSCondition()
    private var run: RemuxRun?
    private var track = 0
    private var producing = 0
    private var latest = -1
    private var runEnded = false
    private var runError: Error?
    private var entries: [Int: Entry] = [:]
    private var waiters: [Int: [Waiter]] = [:]
    private var nextID: UInt64 = 0
    private var stopped = false

    init(
        name: String,
        directory: URL,
        segmentCount: Int,
        segmentsAhead: Int,
        token: CancellationToken,
        logger: Logger,
        fileName: @escaping @Sendable (_ segment: Int, _ track: Int) -> String,
        producer: @escaping @Sendable (_ track: Int) -> SegmentProducer,
        onSeek: (@Sendable (_ segment: Int) -> Void)? = nil
    ) {
        self.name = name
        self.directory = directory
        self.segmentCount = segmentCount
        self.segmentsAhead = segmentsAhead
        self.parentToken = token
        self.logger = logger
        self.fileNamer = fileName
        self.producer = producer
        self.onSeek = onSeek
    }

    func fileName(segment: Int, track: Int) -> String { fileNamer(segment, track) }

    /// Returns the file for `segment` once its first bytes are on their way, starting or
    /// restarting the remux as needed. The caller sends it and then calls `didFinishSending`.
    func segment(_ index: Int, track requestedTrack: Int = 0) async throws -> SegmentFile {
        guard index >= 0, index < segmentCount else { throw EnhancedPlayerError.segmentOutOfRange(index) }
        try Task.checkCancellation()
        let waiterID = nextWaiterID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SegmentFile, Error>) in
                var immediate: Result<SegmentFile, Error>?
                var dropped: [Waiter] = []
                var seeked = false
                condition.lock()
                if Task.isCancelled {
                    immediate = .failure(CancellationError())
                } else if stopped {
                    immediate = .failure(EnhancedPlayerError.cancelled)
                } else if run != nil, requestedTrack != track {
                    logger.notice("\(name): track \(track) → \(requestedTrack), restarting at \(index)")
                    dropped = restart(at: index, track: requestedTrack)
                    waiters[index, default: []].append(Waiter(id: waiterID, track: requestedTrack, continuation: continuation))
                } else if let entry = entries[index] {
                    advance(to: index)
                    entry.responses += 1
                    immediate = .success(entry.file)
                } else if needsRestart(for: index) {
                    logger.notice("\(name): segment \(index) is outside the window (producing \(producing)), restarting")
                    dropped = restart(at: index, track: requestedTrack)
                    seeked = true
                    waiters[index, default: []].append(Waiter(id: waiterID, track: requestedTrack, continuation: continuation))
                } else {
                    advance(to: index)
                    waiters[index, default: []].append(Waiter(id: waiterID, track: requestedTrack, continuation: continuation))
                }
                condition.unlock()
                // Resume continuations and fire callbacks strictly outside the lock.
                for waiter in dropped { waiter.continuation.resume(throwing: EnhancedPlayerError.cancelled) }
                if seeked { onSeek?(index) }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            cancelWaiter(waiterID, segment: index)
        }
    }

    /// Starts producing at `index` before anything is asked for, so the first segments are on
    /// their way while the player gets ready. Does nothing once a run exists.
    func prepare(at index: Int, track: Int = 0) {
        guard index >= 0, index < segmentCount else { return }
        condition.lock()
        let dropped: [Waiter]
        if !stopped, run == nil {
            logger.info("\(name): producing segment \(index) ahead of the player")
            dropped = restart(at: index, track: track)
        } else {
            dropped = []
        }
        condition.unlock()
        for waiter in dropped { waiter.continuation.resume(throwing: EnhancedPlayerError.cancelled) }
    }

    /// A segment response ended. Once the player has the bytes the file is deleted;
    /// if the send broke off, the segment stays for the retry.
    func didFinishSending(_ file: SegmentFile, delivered: Bool) {
        condition.lock()
        let entry = entries[file.segment].flatMap { $0.file === file ? $0 : nil }
        if let entry {
            entry.responses -= 1
            if delivered { entry.delivered = true }
            discardIfDone(entry)
        }
        condition.unlock()
        // Not this run's any more: a seek replaced it, and its files went with it.
        if entry == nil { file.discard() }
    }

    func stop() {
        condition.lock()
        stopped = true
        run?.token.cancel()
        run = nil
        discardEntries()
        let pending = waiters.values.flatMap { $0 }
        waiters.removeAll()
        condition.broadcast()
        condition.unlock()
        pending.forEach { $0.continuation.resume(throwing: EnhancedPlayerError.cancelled) }
    }

    // MARK: - Called by runs (run thread)

    fileprivate func runDidBegin(_ run: RemuxRun, _ file: SegmentFile) throws {
        condition.lock()
        guard run.id == self.run?.id, !stopped else {
            condition.unlock()
            file.discard()
            throw EnhancedPlayerError.cancelled
        }
        let entry = Entry(file: file)
        entries[file.segment] = entry
        producing = file.segment
        let pending = waiters.removeValue(forKey: file.segment) ?? []
        entry.responses = pending.count
        condition.unlock()
        // Duplicate requests for one segment share the file.
        pending.forEach { $0.continuation.resume(returning: file) }
    }

    fileprivate func runDidFinish(_ run: RemuxRun, _ file: SegmentFile) {
        condition.lock()
        guard run.id == self.run?.id, let entry = entries[file.segment], entry.file === file else {
            condition.unlock()
            file.discard()
            return
        }
        producing = file.segment + 1
        discardIfDone(entry)
        condition.broadcast()
        condition.unlock()
        logger.debug("\(name): segment \(file.segment) ready")
    }

    fileprivate func waitForWindow(_ run: RemuxRun, segment: Int) throws {
        condition.lock()
        defer { condition.unlock() }
        if run.id == self.run?.id { producing = segment }
        while !run.token.isCancelled, run.id == self.run?.id, segment > latest + segmentsAhead {
            _ = condition.wait(until: Date().addingTimeInterval(0.5))
        }
        try run.token.throwIfCancelled()
    }

    private func runDidEnd(_ run: RemuxRun, error: Error?) {
        condition.lock()
        var failed: [Waiter] = []
        if run.id == self.run?.id {
            runEnded = true
            if let error, !(error is CancellationError), !isCancellation(error) {
                runError = error
                logger.error("\(name): remux failed: \(error.localizedDescription)")
            }
            // Nothing will produce the segments still awaited from this run.
            failed = waiters.values.flatMap { $0 }
            waiters.removeAll()
            // A segment it broke off in ends its responses short, so the player asks again.
            for (segment, entry) in entries where entry.file.finishedSize == nil {
                entry.file.discard()
                entries[segment] = nil
            }
        } else {
            try? FileManager.default.removeItem(at: run.directory)
        }
        condition.broadcast()
        condition.unlock()
        let reason = error.flatMap { isCancellation($0) ? nil : $0 } ?? EnhancedPlayerError.segmentOutOfRange(-1)
        failed.forEach { $0.continuation.resume(throwing: reason) }
    }

    // MARK: - Private (condition locked)

    private func needsRestart(for index: Int) -> Bool {
        guard run != nil, !runEnded, runError == nil else { return true }
        if index < producing { return true }
        // A jump: what lies between would be downloaded and remuxed before the first byte of
        // what was asked for. Restarting skips it, and reads what is already cached of the rest.
        return index > producing && index > latest + 1
    }

    private func advance(to index: Int) {
        latest = max(latest, index)
        // Segments the player skipped over are stale; keep one behind for out-of-order fetches.
        for (segment, entry) in entries where segment < index - 1 && entry.responses == 0 && entry.file.finishedSize != nil {
            entry.file.discard()
            entries[segment] = nil
        }
        condition.broadcast()
    }

    /// Deletes a segment that has been sent and that no other response is reading.
    private func discardIfDone(_ entry: Entry) {
        guard entry.delivered, entry.responses == 0, entry.file.finishedSize != nil else { return }
        entry.file.discard()
        entries[entry.file.segment] = nil
    }

    private func discardEntries() {
        entries.values.forEach { $0.file.discard() }
        entries.removeAll()
    }

    private func restart(at index: Int, track newTrack: Int) -> [Waiter] {
        run?.token.cancel()
        discardEntries()

        // Requests that the new run will not answer are returned to be failed outside the lock.
        var keep: [Int: [Waiter]] = [:]
        var dropped: [Waiter] = []
        for (segment, list) in waiters {
            for waiter in list {
                if waiter.track == newTrack, segment >= index, segment <= index + segmentsAhead {
                    keep[segment, default: []].append(waiter)
                } else {
                    dropped.append(waiter)
                }
            }
        }
        waiters = keep

        nextID += 1
        let runDirectory = directory.appendingPathComponent("run-\(nextID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        let newRun = RemuxRun(id: nextID, track: newTrack, startSegment: index, directory: runDirectory, token: CancellationToken(parent: parentToken), pipeline: self)
        run = newRun
        track = newTrack
        producing = index
        latest = index
        runEnded = false
        runError = nil

        let producer = producer(newTrack)
        let thread = Thread { [weak self] in
            var failure: Error?
            do { try producer.produce(newRun) } catch { failure = error }
            self?.runDidEnd(newRun, error: failure)
        }
        thread.name = "ENP.\(name).run-\(nextID)"
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
        return dropped
    }

    private var waiterCounter: UInt64 = 0

    private func nextWaiterID() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        waiterCounter += 1
        return waiterCounter
    }

    private func cancelWaiter(_ id: UInt64, segment: Int) {
        condition.lock()
        var cancelled: Waiter?
        if var list = waiters[segment], let position = list.firstIndex(where: { $0.id == id }) {
            cancelled = list.remove(at: position)
            waiters[segment] = list.isEmpty ? nil : list
        }
        condition.unlock()
        cancelled?.continuation.resume(throwing: CancellationError())
    }

    private func isCancellation(_ error: Error) -> Bool {
        if case EnhancedPlayerError.cancelled = error { return true }
        return error is CancellationError
    }
}
