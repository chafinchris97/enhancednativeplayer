import Foundation

/// Feeds packets (already on the output clock, in the writer's time base) to the
/// fMP4 writer and cuts a segment whenever the segment index changes.
///
/// Packets are held back by one so each one's duration is the distance to the next
/// packet's dts. A segment goes out as a fragment about every half second, each published
/// as it is written, so the player gets a segment's start without waiting for its end. The
/// fragments are cut by the segment's own decode times, so they are the same from any run.
/// The last sample of a segment therefore ends exactly where the first
/// sample of the next segment starts, instead of relying on container durations.
///
/// Every segment from the run's start to the end of the plan is published, empty where
/// the input has no samples for it: a track that starts late (an audio track whose
/// first frame is 30 s in) or ends early would otherwise leave requests that no
/// packet ever answers, and the player retries them until it gives up.
final class SegmentEmitter {
    private let writer: FragmentedMP4Writer
    private let run: RemuxRun
    private let segmentCount: Int
    private var pending: (packet: Packet, segment: Int)?
    private var lastDTS = Int64.min
    private var wroteInit = false
    private var lastPublished: Int?
    /// The segment being written, once its first fragment is out.
    private var open: SegmentFile?
    /// The decode time the current fragment starts at.
    private var fragmentStart: Int64?
    private var fragmentBytes = 0
    private var fragments = 0
    private static let fragmentSeconds = 0.5
    private static let maxFragmentBytes = 16 << 20

    init(writer: FragmentedMP4Writer, run: RemuxRun, segmentCount: Int) {
        self.writer = writer
        self.run = run
        self.segmentCount = segmentCount
    }

    var timeBase: Rational { writer.timeBase }

    func push(_ packet: Packet, segment: Int) throws {
        if packet.dts == FF.noPTS { packet.dts = packet.pts }
        if packet.dts <= lastDTS { packet.dts = lastDTS + 1 }
        if packet.pts == FF.noPTS || packet.pts < packet.dts { packet.pts = packet.dts }
        lastDTS = packet.dts

        if let (previous, previousSegment) = pending {
            previous.duration = packet.dts - previous.dts
            try write(previous)
            if segment != previousSegment {
                try finish(previousSegment, next: segment)
                try run.waitForWindow(before: segment)
            } else if fragmentBytes >= Self.maxFragmentBytes || (fragmentStart.map({ timeBase.seconds(packet.dts - $0) >= Self.fragmentSeconds }) ?? false) {
                try writeFragment(segment)
            }
        } else {
            try publishEmpty(run.startSegment..<segment)
        }
        pending = (packet, segment)
    }

    /// End of input: the last packet keeps its own duration, or `fallbackDuration`.
    func finish(fallbackDuration: Int64) throws {
        guard let (previous, segment) = pending else {
            if lastPublished == nil { try publishEmpty(run.startSegment..<segmentCount) }
            return
        }
        pending = nil
        if previous.duration <= 0 { previous.duration = max(1, fallbackDuration) }
        try write(previous)
        try finish(segment, next: nil)
        try publishEmpty((segment + 1)..<segmentCount)
    }

    private func write(_ packet: Packet) throws {
        try writer.write(packet)
        fragmentBytes += max(0, Int(packet.pointer.pointee.size))
        if fragmentStart == nil { fragmentStart = packet.dts }
        if !wroteInit {
            // The first flush with delay_moov emits ftyp+moov only. The init segment is
            // served from InitSegmentBuilder, so this copy is dropped.
            _ = try writer.flush()
            wroteInit = true
        }
    }

    private func finish(_ segment: Int, next: Int?) throws {
        try writeFragment(segment)
        if let open { try run.finish(open) }
        open = nil
        fragments = 0
        lastPublished = segment
        // A gap in the input longer than a segment leaves segments without samples.
        // Publish them empty so requests for them do not hang.
        if let next { try publishEmpty((segment + 1)..<next) }
    }

    /// Closes the fragment and appends it to the segment, which the first one opens.
    private func writeFragment(_ segment: Int) throws {
        var fragment = try writer.flush()
        Self.setSequenceNumber(&fragment, UInt32(truncatingIfNeeded: (segment + 1) << Self.sequenceBits + min(fragments, 1 << Self.sequenceBits - 1)))
        fragments += 1
        fragmentStart = nil
        fragmentBytes = 0
        if let open {
            try open.append(fragment)
        } else {
            let file = try run.begin(segment: segment)
            open = file
            try file.append(FragmentedMP4Writer.styp + fragment)
        }
    }

    private func publishEmpty(_ segments: Range<Int>) throws {
        for empty in segments {
            try run.waitForWindow(before: empty)
            let file = try run.begin(segment: empty)
            try file.append(FragmentedMP4Writer.styp)
            try run.finish(file)
            lastPublished = empty
        }
    }

    /// movenc numbers fragments from 1 in each muxer, so a run that started at segment k
    /// would restart the count. Pin `mfhd.sequence_number` to the segment number and the
    /// fragment's place in it instead, the same from any run and increasing across restarts.
    private static let sequenceBits = 10

    static func setSequenceNumber(_ fragment: inout Data, _ number: UInt32) {
        // moof header (8) → mfhd header (8) + version/flags (4) → sequence_number
        guard fragment.count >= 24,
              fragment[fragment.startIndex + 4..<fragment.startIndex + 8] == Data("moof".utf8),
              fragment[fragment.startIndex + 12..<fragment.startIndex + 16] == Data("mfhd".utf8) else { return }
        let offset = fragment.startIndex + 20
        fragment[offset] = UInt8(number >> 24)
        fragment[offset + 1] = UInt8(truncatingIfNeeded: number >> 16)
        fragment[offset + 2] = UInt8(truncatingIfNeeded: number >> 8)
        fragment[offset + 3] = UInt8(truncatingIfNeeded: number)
    }

}
