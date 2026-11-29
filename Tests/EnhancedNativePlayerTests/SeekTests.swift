import Foundation
import Logging
import Testing
@testable import EnhancedNativePlayer

@Suite struct SeekTests {
    /// Begins every segment but writes the segment it started at only, so a request that waits
    /// for the run to get further never returns.
    private struct FirstSegmentOnly: SegmentProducer {
        let starts: Mutex<[Int]>

        func produce(_ run: RemuxRun) throws {
            starts.withLock { $0.append(run.startSegment) }
            let file = try run.begin(segment: run.startSegment)
            try file.append(Data([1]))
            while !run.token.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aJumpWithinTheWindowDoesNotWaitForWhatLiesBetween() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ENP-seek-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let starts = Mutex<[Int]>([])
        let seeks = Mutex<[Int]>([])
        let pipeline = SegmentPipeline(
            name: "test", directory: directory, segmentCount: 20, segmentsAhead: 5, token: CancellationToken(),
            logger: Logger(label: "test"), fileName: { segment, _ in "\(segment).mp4" },
            producer: { _ in FirstSegmentOnly(starts: starts) },
            onSeek: { segment in seeks.withLock { $0.append(segment) } }
        )
        defer { pipeline.stop() }
        let first = try await pipeline.segment(0)
        let jumped = try await pipeline.segment(3)
        #expect(first.segment == 0)
        #expect(jumped.segment == 3)
        #expect(starts.withLock { $0 } == [0, 3])
        #expect(seeks.withLock { $0 }.contains(3))
    }

    /// Four B-frames in a pyramid, the deepest reordering HEVC encoders use.
    @Test func decodeTimesAreTheSameFromAShorterHold() {
        func times(window: Int) -> [Int64] {
            let assigner = DecodeTimestampAssigner(shift: 160, window: window)
            var out: [(Packet, Int)] = []
            for group in 0..<12 {
                for offset in [8, 4, 2, 1, 3, 6, 5, 7] {
                    let packet = Packet()
                    packet.pts = Int64(group * 8 + offset) * 40
                    out += assigner.push(packet, segment: group / 4)
                }
            }
            return (out + assigner.drain()).map(\.0.dts)
        }
        #expect(times(window: 4) == times(window: 16))
    }
}
