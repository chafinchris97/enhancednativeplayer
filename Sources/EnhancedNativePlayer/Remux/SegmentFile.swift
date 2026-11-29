import Foundation

/// A segment's file, which can be read while it is still being written.
///
/// The run appends fragments and then finishes it, or abandons it if the segment will not
/// be completed (a seek, an error). Each reader follows the file from its start: it gets
/// what is there, waits for more, and learns whether the segment ended or was cut short.
final class SegmentFile: @unchecked Sendable {
    enum Ending: Sendable {
        case finished, abandoned
    }

    /// What a reader at some offset can do next.
    enum Progress: Sendable {
        /// This many more bytes are there.
        case available(Int)
        case ended(Ending)
    }

    let segment: Int
    private let url: URL
    private let lock = NSLock()
    private let writer: FileHandle
    private var written = 0
    private var ending: Ending?
    private var removed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Creates the file under a name that marks it unfinished; `finish()` moves it to `url`.
    init(segment: Int, url: URL) throws {
        self.segment = segment
        self.url = url
        let partial = url.appendingPathExtension("partial")
        try Data().write(to: partial)
        writer = try FileHandle(forWritingTo: partial)
    }

    /// The whole segment's size once it is finished; nil while it is written.
    var finishedSize: Int? {
        lock.withLock { ending == .finished ? written : nil }
    }

    func append(_ data: Data) throws {
        // Only the run's thread writes, so the write itself needs no lock.
        guard lock.withLock({ ending == nil }) else { throw EnhancedPlayerError.cancelled }
        try writer.write(contentsOf: data)
        wake { written += data.count }
    }

    func finish() throws {
        lock.lock()
        defer { lock.unlock() }
        guard ending == nil else { throw EnhancedPlayerError.cancelled }
        try FileManager.default.moveItem(at: url.appendingPathExtension("partial"), to: url)
        ending = .finished
        try? writer.close()
        resumeWaiters()
    }

    /// Ends the segment where it is, unless it is finished, and deletes it. Readers of a
    /// finished one still get all of it: an open file stays readable after unlink.
    func discard() {
        lock.lock()
        defer { lock.unlock() }
        removed = true
        if ending == nil {
            ending = .abandoned
            resumeWaiters()
            try? FileManager.default.removeItem(at: url.appendingPathExtension("partial"))
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// A handle of its own for a reader, from the segment's start.
    func reader() throws -> FileHandle {
        try lock.withLock {
            guard !removed else { throw EnhancedPlayerError.cancelled }
            return try FileHandle(forReadingFrom: ending == .finished ? url : url.appendingPathExtension("partial"))
        }
    }

    /// Waits until there is something past `offset` or the segment has ended.
    func progress(past offset: Int) async -> Progress {
        while true {
            if let progress = lock.withLock({ available(past: offset) }) { return progress }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                defer { lock.unlock() }
                if available(past: offset) != nil {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }
    }

    private func available(past offset: Int) -> Progress? {
        if ending == .abandoned { return .ended(.abandoned) }
        if written > offset { return .available(written - offset) }
        return ending.map { .ended($0) }
    }

    private func wake(_ change: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change()
        resumeWaiters()
    }

    private func resumeWaiters() {
        let waiting = waiters
        waiters.removeAll()
        waiting.forEach { $0.resume() }
    }
}
