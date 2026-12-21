import EPLibavcodec
import EPLibavformat
import EPLibavutil
import Foundation

/// Lossless video remux into `video_{n}.mp4` segments cut at the planned keyframes.
struct VideoProducer: SegmentProducer {
    let context: RemuxContext
    /// Set for the `video_sdr_{n}.mp4` rendition.
    var rewriter: SDRBitstreamRewriter?
    /// Takes the PGS display sets in the stretch a run reads.
    var pgs: PGSFrameStore?
    /// Takes the Matroska text subtitle cues in the stretch a run reads.
    var textSubtitles: CollectedTextCues?
    /// Passively receives copied keyframes for on-the-fly trickplay without extra I/O.
    var trickplay: (any IFrameRendition)?

    func produce(_ run: RemuxRun) throws {
        let media = context.media
        let plan = context.plan
        let video = rewriter == nil ? media.video : media.video.sdrVariant
        let usesDTS = media.keyframes.usesDecodeTimestamps

        let demuxer = try Demuxer(file: context.file, token: run.token, findStreamInfo: false, role: .playback)
        let input = try demuxer.stream(video.streamIndex)
        var collector = pgs.flatMap { PGSCollector(store: $0, context: context) }
        var textCollector = textSubtitles.flatMap { TextSubtitleCollector(store: $0, context: context) }
        var keep: Set<Int32> = [video.streamIndex]
        if let collector { keep.formUnion(collector.streamIndices) }
        if let textCollector { keep.formUnion(textCollector.streamIndices) }
        demuxer.discardAll(except: keep)

        let start = run.startSegment
        let target = plan.segments[start].start
        if start > 0 {
            // Seek straight to the segment's keyframe as listed in the index. The
            // demuxer lands on the index entry at or before it, never after, and the
            // loop below drops anything earlier, so no nudge past the keyframe is
            // needed (and none could land on the following keyframe instead).
            try demuxer.seek(stream: video.streamIndex, timestamp: target)
        }

        let writer = try FragmentedMP4Writer { try Self.configure($0, from: input, video: video, rewriter: rewriter) }
        let emitter = SegmentEmitter(writer: writer, run: run, segmentCount: context.plan.count)
        let inTB = video.timeBase
        let outTB = emitter.timeBase
        let offset = context.timeline.offset(in: inTB)

        // Matroska stores presentation times only; decode times are assigned per segment.
        let assigner: DecodeTimestampAssigner? = usesDTS ? nil : DecodeTimestampAssigner(
            shift: Int64(max(video.reorderDepth, 2)) * video.frameDuration,
            // HEVC always states its depth. H.264 may not, and then it is a guess from the frames probed.
            window: video.codec == .hevc ? min(max(video.reorderDepth, 4), 16) : 16
        )

        func emit(_ packet: Packet, segment: Int) throws {
            if packet.pts != FF.noPTS { packet.pts = inTB.rescale(packet.pts + offset, to: outTB) }
            if packet.dts != FF.noPTS { packet.dts = inTB.rescale(packet.dts + offset, to: outTB) }
            packet.duration = 0
            try emitter.push(packet, segment: segment)
        }

        let packet = Packet()
        var current = start
        var started = false
        while try demuxer.read(into: packet) {
            guard packet.streamIndex == video.streamIndex else {
                collector?.subtitle(packet)
                textCollector?.subtitle(packet)
                continue
            }
            collector?.video(packet, timeBase: video.timeBase, fromStart: start == 0)
            textCollector?.video(packet, timeBase: video.timeBase, fromStart: start == 0)
            let ts = usesDTS ? packet.dts : packet.pts
            if !started {
                guard ts != FF.noPTS, packet.isKeyframe, ts >= target else { continue }
                started = true
            } else if packet.isKeyframe, ts != FF.noPTS {
                while current + 1 < plan.count, ts >= plan.segments[current + 1].start {
                    current += 1
                }
            }
            let copy = try packet.clone()
            if packet.isKeyframe, ts != FF.noPTS, let trickplay, trickplay.wantsHarvest(keyframeTimestamp: ts),
               let data = packet.pointer.pointee.data, packet.pointer.pointee.size > 0 {
                trickplay.harvest(keyframeTimestamp: ts, packetData: Data(bytes: data, count: Int(packet.pointer.pointee.size)))
            }
            if let rewriter { try copy.rewrite(with: rewriter) }
            if let assigner {
                for (assigned, segment) in assigner.push(copy, segment: current) {
                    try emit(assigned, segment: segment)
                }
            } else {
                try emit(copy, segment: current)
            }
        }
        collector?.finish()
        textCollector?.finish()
        if let assigner {
            for (assigned, segment) in assigner.drain() {
                try emit(assigned, segment: segment)
            }
        }
        try emitter.finish(fallbackDuration: inTB.rescale(video.frameDuration, to: outTB))
    }

    /// Stream copy with the sample entry AVPlayer needs: `hvc1` for HEVC, `dvh1` for
    /// Dolby Vision profiles 5 and 8 (with their dvcC/dvvC). Profile 7, and Dolby
    /// Vision on H.264, lose the configuration record and play as the base layer.
    /// With a rewriter the track also leaves here labeled as Rec. 709, without HDR metadata.
    static func configure(_ output: UnsafeMutablePointer<AVStream>, from input: UnsafeMutablePointer<AVStream>, video: VideoTrack, rewriter: SDRBitstreamRewriter? = nil) throws {
        try FF.check(avcodec_parameters_copy(output.codecpar, input.codecpar), "avcodec_parameters_copy")
        output.codecpar.pointee.codec_tag = FF.tag(video.sampleEntry)
        if !video.emitsDolbyVision {
            av_packet_side_data_remove(output.codecpar.pointee.coded_side_data, &output.codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF)
        }
        if let rewriter {
            let par = output.codecpar
            for type in [AV_PKT_DATA_MASTERING_DISPLAY_METADATA, AV_PKT_DATA_CONTENT_LIGHT_LEVEL, AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT] {
                av_packet_side_data_remove(par.pointee.coded_side_data, &par.pointee.nb_coded_side_data, type)
            }
            par.pointee.color_primaries = AVCOL_PRI_BT709
            par.pointee.color_trc = AVCOL_TRC_BT709
            par.pointee.color_space = AVCOL_SPC_BT709
        }
        // The probe's record, not the container's, which may lack the parameter sets.
        let record = rewriter?.extradata ?? video.extradata
        let par = output.codecpar
        av_freep(&par.pointee.extradata)
        guard let extradata = av_mallocz(record.count + Int(AV_INPUT_BUFFER_PADDING_SIZE))?.assumingMemoryBound(to: UInt8.self) else {
            par.pointee.extradata_size = 0
            throw EnhancedPlayerError.ffmpeg(operation: "av_mallocz", code: -ENOMEM, message: "out of memory")
        }
        extradata.update(from: record, count: record.count)
        par.pointee.extradata = extradata
        par.pointee.extradata_size = Int32(record.count)
        output.pointee.time_base = input.pointee.time_base
    }
}

/// Gives a pts-only stream (Matroska) decode timestamps that depend on nothing but the
/// segment's own packets: the i-th packet of a segment in decode order gets the i-th
/// smallest pts of that segment, minus a fixed reorder shift. This is the dts the
/// encoder had, and it is the same whether a run reached the segment from the start
/// of the file or seeked to it.
final class DecodeTimestampAssigner {
    private let shift: Int64
    /// Packets held back to find the smallest pts among them. H.264 and HEVC let at most 16
    /// pictures precede another in decode order and follow it in output order, and a stream
    /// that states its reorder depth no more than that. Each one held
    /// delays a segment's first fragment by a frame.
    private let window: Int
    private var queue: [(Packet, Int)] = []
    private var sortedPTS: [Int64] = []

    init(shift: Int64, window: Int = 16) {
        self.shift = shift
        self.window = window
    }

    func push(_ packet: Packet, segment: Int) -> [(Packet, Int)] {
        var out: [(Packet, Int)] = []
        if let last = queue.last, last.1 != segment {
            out = drain()
        }
        queue.append((packet, segment))
        insert(packet.pts == FF.noPTS ? (sortedPTS.last ?? 0) : packet.pts)
        while queue.count > window {
            out.append(popHead())
        }
        return out
    }

    func drain() -> [(Packet, Int)] {
        var out: [(Packet, Int)] = []
        while !queue.isEmpty { out.append(popHead()) }
        return out
    }

    private func popHead() -> (Packet, Int) {
        let (packet, segment) = queue.removeFirst()
        packet.dts = sortedPTS.removeFirst() - shift
        if packet.pts == FF.noPTS { packet.pts = packet.dts + shift }
        return (packet, segment)
    }

    private func insert(_ value: Int64) {
        var low = 0
        var high = sortedPTS.count
        while low < high {
            let mid = (low + high) / 2
            if sortedPTS[mid] <= value { low = mid + 1 } else { high = mid }
        }
        sortedPTS.insert(value, at: low)
    }
}
