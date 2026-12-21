import CoreImage
import CoreMedia
import CoreVideo
import EPLibavcodec
import EPLibavformat
import EPLibavutil
import Foundation
import ImageIO
import Logging
import VideoToolbox

/// Decodes single compressed video keyframes into scaled, tone-mapped SDR JPEGs.
///
/// Uses Apple's hardware `VTDecompressionSession` for H.264, HEVC (including 10-bit HDR10 /
/// HLG / Dolby Vision profile 7 & 8 base layers) and hardware-supported AV1, outputting an
/// explicit uncompressed NV12 (`420v`/`420f`) or P010 (`x420`/`xf20`) IOSurface directly to
/// Core Image for GPU downscaling, HDR→SDR tone mapping and hardware JPEG encoding.
///
/// Every standalone keyframe resets and flushes the decoder (`ResetDecoderBeforeDecoding` +
/// `VTDecompressionSessionFinishDelayedFrames`) so open-GOP / B-frame streams never leak DPB
/// state or mix reference frames across random seeks. Dolby Vision RPU / Enhancement Layer
/// NAL units (HEVC types 62 & 63) are stripped before VideoToolbox decode.
///
/// Falls back seamlessly to FFmpeg (`libavcodec` without loop filters) for software-rendered
/// codecs (AV1 on older chips, VC-1, MPEG-4 Part 2, MPEG-2, VP9, 10-bit H.264) or any packet
/// VideoToolbox rejects. Not thread-safe: wrap in `SharedThumbnailDecoder` for concurrent use.
final class KeyframeThumbnailDecoder {
    static let defaultQualities: [CGFloat] = [0.75, 0.55, 0.35]
    static let maxStillBytes = TrickplayRendition.maxStillBytes

    private let video: VideoTrack
    private let logger: Logger
    private let codecID: AVCodecID
    private let extradata: [UInt8]
    private let hevcLengthSize: Int
    private var vtFormat: CMVideoFormatDescription?
    private var vtSession: VTDecompressionSession?
    private var vtDisabled = false
    private var nextPTS: Int64 = 1

    private var swCodec: UnsafeMutablePointer<AVCodecContext>?
    private var swAttempted = false
    private var converter: PixelBufferConverter?
    private var swPacket: Packet?

    /// Serializes Core Image GPU rendering so at most one 4K HDR Metal working buffer is
    /// allocated at a time across all threads.
    private static let encodeLock = NSLock()
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Whether a file's video can be decoded into SDR JPEGs here. Dolby Vision profile 5 uses
    /// IPT-PQ without an HDR10/SDR base layer, so neither VideoToolbox nor FFmpeg gives valid
    /// colours without RPU reshaping.
    static func canDecode(_ video: VideoTrack) -> Bool {
        if video.dolbyVision?.profile == 5 { return false }
        let id = resolvedCodecID(for: video)
        if canUseVideoToolbox(video: video, codecID: id, extradata: resolvedExtradata(for: video)) {
            return true
        }
        return VideoRoute.decoder(for: id) != nil
    }

    /// Even pixel dimensions preserving display aspect (`sampleAspect`) inside `maxWidth × maxHeight`,
    /// never upscaling beyond the source display size.
    static func targetSize(width: Int, height: Int, sampleAspect: Rational, maxWidth: Int, maxHeight: Int) -> (width: Int, height: Int) {
        let boundedMaxW = min(max(2, maxWidth), 4096)
        let boundedMaxH = min(max(2, maxHeight), 4096)
        let rawSar = sampleAspect.isValid ? sampleAspect.doubleValue : 1.0
        let sar = rawSar.isFinite ? min(max(rawSar, 0.1), 10.0) : 1.0
        let displayWidth = max(2.0, Double(max(2, width)) * sar)
        let displayHeight = max(2.0, Double(max(2, height)))
        let scale = min(1.0, min(Double(boundedMaxW) / displayWidth, Double(boundedMaxH) / displayHeight))
        let outW = min(boundedMaxW, max(2, Int((displayWidth * scale / 2.0).rounded()) * 2))
        let outH = min(boundedMaxH, max(2, Int((displayHeight * scale / 2.0).rounded()) * 2))
        return (outW, outH)
    }

    /// Nil when `video` cannot be decoded to SDR JPEGs (Dolby Vision profile 5 or unsupported codec).
    init?(video: VideoTrack, codecParameters: UnsafePointer<AVCodecParameters>? = nil, logger: Logger) {
        guard Self.canDecode(video) else { return nil }
        self.video = video
        self.logger = logger
        self.codecID = Self.resolvedCodecID(for: video)
        self.extradata = Self.resolvedExtradata(for: video)
        self.hevcLengthSize = (self.codecID == AV_CODEC_ID_HEVC && self.extradata.count >= 23 && self.extradata[0] == 1)
            ? Int(self.extradata[21] & 3) + 1
            : 4

        if Self.canUseVideoToolbox(video: video, codecID: codecID, extradata: extradata) {
            setupVideoToolbox()
        }
        if vtSession == nil {
            setupSoftware(codecParameters: codecParameters)
            if swCodec == nil { return nil }
        }
    }

    deinit {
        invalidate()
    }

    /// Releases hardware and software decoder resources immediately.
    func invalidate() {
        if let vtSession {
            VTDecompressionSessionInvalidate(vtSession)
            self.vtSession = nil
        }
        vtFormat = nil
        avcodec_free_context(&swCodec)
        converter = nil
        swPacket = nil
    }

    var usesHardwareDecode: Bool { vtSession != nil && !vtDisabled }

    /// Decodes one compressed keyframe packet into a `CVPixelBuffer` with colour metadata attached.
    func decodePacket(_ data: Data, codecParameters: UnsafePointer<AVCodecParameters>? = nil) -> CVPixelBuffer? {
        guard !data.isEmpty else { return nil }
        if let buffer = decodeVideoToolbox(data) {
            return buffer
        }
        return decodeSoftware(data, codecParameters: codecParameters)
    }

    /// Decodes one `AVPacket` into a `CVPixelBuffer` with colour metadata attached.
    func decodePacket(_ packet: Packet, codecParameters: UnsafePointer<AVCodecParameters>? = nil) -> CVPixelBuffer? {
        guard let ptr = packet.pointer.pointee.data, packet.pointer.pointee.size > 0 else { return nil }
        if !vtDisabled, vtSession != nil {
            let data = Data(bytesNoCopy: ptr, count: Int(packet.pointer.pointee.size), deallocator: .none)
            if let buffer = decodeVideoToolbox(data) {
                return buffer
            }
        }
        return decodeSoftware(packet, codecParameters: codecParameters)
    }

    /// Decodes a keyframe packet and encodes it directly as an SDR JPEG of exact size `targetSize`.
    func jpeg(
        from packetData: Data,
        targetSize: (width: Int, height: Int),
        maxBytes: Int = maxStillBytes,
        qualities: [CGFloat] = defaultQualities,
        codecParameters: UnsafePointer<AVCodecParameters>? = nil
    ) -> Data? {
        autoreleasepool {
            guard let buffer = decodePacket(packetData, codecParameters: codecParameters) else { return nil }
            return Self.encode(buffer, targetSize: targetSize, maxBytes: maxBytes, qualities: qualities)
        }
    }

    /// Decodes an `AVPacket` and encodes it directly as an SDR JPEG of exact size `targetSize`.
    func jpeg(
        from packet: Packet,
        targetSize: (width: Int, height: Int),
        maxBytes: Int = maxStillBytes,
        qualities: [CGFloat] = defaultQualities,
        codecParameters: UnsafePointer<AVCodecParameters>? = nil
    ) -> Data? {
        autoreleasepool {
            guard let buffer = decodePacket(packet, codecParameters: codecParameters) else { return nil }
            return Self.encode(buffer, targetSize: targetSize, maxBytes: maxBytes, qualities: qualities)
        }
    }

    /// Scales, tone-maps (for HDR) and JPEG-encodes an already-decoded `CVPixelBuffer` on the GPU.
    /// Serialized and wrapped in an autoreleasepool so peak Metal working memory stays bounded to 1 frame.
    static func encode(
        _ buffer: CVPixelBuffer,
        targetSize: (width: Int, height: Int),
        maxBytes: Int = maxStillBytes,
        qualities: [CGFloat] = defaultQualities
    ) -> Data? {
        encodeLock.withLock {
            autoreleasepool {
                var image: CIImage
                if #available(iOS 18, tvOS 18, macOS 15, *) {
                    image = CIImage(cvPixelBuffer: buffer, options: [.toneMapHDRtoSDR: true])
                } else {
                    image = CIImage(cvPixelBuffer: buffer)
                }
                let extent = image.extent
                guard extent.width > 0, extent.height > 0 else { return nil }
                // Fast finite-extent GPU scale without `clampedToExtent()` (avoids both the
                // infinite-extent HDR tone-mapping bug and the 6-tap Lanczos cost on 4K inputs).
                let sx = CGFloat(targetSize.width) / extent.width
                let sy = CGFloat(targetSize.height) / extent.height
                let scaled = image
                    .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                    .cropped(to: CGRect(x: 0, y: 0, width: targetSize.width, height: targetSize.height))

                var smallest: Data?
                for quality in qualities {
                    let options: [CIImageRepresentationOption: Any] = [
                        CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
                    ]
                    guard let data = context.jpegRepresentation(of: scaled, colorSpace: sRGB, options: options) else { continue }
                    smallest = data
                    if data.count <= maxBytes { break }
                }
                return smallest
            }
        }
    }

    /// Average luma over a 64×36 sample grid, 0 at nominal black and 1 at nominal white.
    static func brightness(of buffer: CVPixelBuffer) -> Double {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let tenBit: Bool
        let fullRange: Bool
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            tenBit = false; fullRange = false
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            tenBit = false; fullRange = true
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            tenBit = true; fullRange = false
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            tenBit = true; fullRange = true
        default:
            return 0.5
        }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return 0.5 }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return 0.5 }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 0, height > 0 else { return 0 }

        var total = 0.0
        var count = 0.0
        for row in 0..<36 {
            let y = (row * 2 + 1) * height / 72
            let rowPtr = base.advanced(by: y * stride)
            for column in 0..<64 {
                let x = (column * 2 + 1) * width / 128
                let value: Double
                if tenBit {
                    // P010 stores 10-bit luma in the top bits of a UInt16 (shifted left 6).
                    let raw = rowPtr.assumingMemoryBound(to: UInt16.self)[x]
                    value = Double(raw >> 8)
                } else {
                    value = Double(rowPtr.assumingMemoryBound(to: UInt8.self)[x])
                }
                total += value
                count += 1
            }
        }
        let (black, white) = fullRange ? (0.0, 255.0) : (16.0, 235.0)
        return (total / count - black) / (white - black)
    }

    // MARK: - VideoToolbox

    private static func resolvedCodecID(for video: VideoTrack) -> AVCodecID {
        if video.sourceCodecID != 0 { return AVCodecID(video.sourceCodecID) }
        if let rendered = video.rendered { return AVCodecID(rendered.codecID) }
        switch video.codec {
        case .h264: return AV_CODEC_ID_H264
        case .hevc: return AV_CODEC_ID_HEVC
        }
    }

    private static func resolvedExtradata(for video: VideoTrack) -> [UInt8] {
        if !video.sourceExtradata.isEmpty { return video.sourceExtradata }
        if video.rendered == nil { return video.extradata }
        return []
    }

    private static func videoToolboxCodec(video: VideoTrack, codecID: AVCodecID, extradata: [UInt8]) -> (CMVideoCodecType, String)? {
        switch codecID {
        case AV_CODEC_ID_H264:
            // 10-bit H.264 (High 10) is not hardware-decoded by VideoToolbox.
            guard video.rendered == nil, extradata.count >= 7, extradata[0] == 1 else { return nil }
            return (kCMVideoCodecType_H264, "avcC")
        case AV_CODEC_ID_HEVC:
            guard video.rendered == nil, extradata.count >= 23, extradata[0] == 1 else { return nil }
            return (kCMVideoCodecType_HEVC, "hvcC")
        case AV_CODEC_ID_AV1:
            guard VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1), extradata.count >= 4, (extradata[0] & 0x80) != 0 else { return nil }
            return (kCMVideoCodecType_AV1, "av1C")
        default:
            return nil
        }
    }

    private static func canUseVideoToolbox(video: VideoTrack, codecID: AVCodecID, extradata: [UInt8]) -> Bool {
        videoToolboxCodec(video: video, codecID: codecID, extradata: extradata) != nil
    }

    private var isTenBit: Bool {
        if video.range != .sdr { return true }
        if codecID == AV_CODEC_ID_HEVC && video.profile == Int32(AV_PROFILE_HEVC_MAIN_10) { return true }
        if video.rendered?.pixelFormat == AV_PIX_FMT_YUV420P10LE.rawValue { return true }
        return false
    }

    private func setupVideoToolbox() {
        guard let (codecType, atomKey) = Self.videoToolboxCodec(video: video, codecID: codecID, extradata: extradata),
              video.width > 0, video.height > 0 else { return }

        let cleanExtradata = codecID == AV_CODEC_ID_HEVC ? Self.stripDolbyVisionFromHVCC(extradata) : extradata
        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atomKey: Data(cleanExtradata)],
        ]
        let sd = video.height <= 576
        let primaries = Self.resolvedPrimaries(video, standardDefinition: sd)
        let transfer = Self.resolvedTransfer(video, standardDefinition: sd)
        let matrix = Self.resolvedMatrix(video, standardDefinition: sd)
        if let p = CVColorPrimariesGetStringForIntegerCodePoint(primaries)?.takeUnretainedValue() {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = p
        }
        if let t = CVTransferFunctionGetStringForIntegerCodePoint(transfer)?.takeUnretainedValue() {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = t
        }
        if let m = CVYCbCrMatrixGetStringForIntegerCodePoint(matrix)?.takeUnretainedValue() {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = m
        }
        if video.colorRange == Int32(AVCOL_RANGE_JPEG.rawValue) {
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = true
        }
        if video.sampleAspect.isValid, video.sampleAspect.num != video.sampleAspect.den {
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: Int(video.sampleAspect.num),
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: Int(video.sampleAspect.den),
            ]
        }

        var format: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreate(
            allocator: nil,
            codecType: codecType,
            width: Int32(video.width),
            height: Int32(video.height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &format
        )
        guard formatStatus == noErr, let format else { return }

        var decoderSpec: [CFString: Any]?
        #if os(macOS)
        decoderSpec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        #endif

        // Explicitly request uncompressed NV12 (8-bit) or P010 (10-bit): omitting the pixel format
        // lets VideoToolbox pick Apple's hardware-compressed lossless format (`&xv0`), which
        // breaks luma inspection and causes green/corrupted HDR output on tvOS.
        let fullRange = video.colorRange == Int32(AVCOL_RANGE_JPEG.rawValue)
        let pixelFormat: OSType = isTenBit
            ? (fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            : (fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: format,
            decoderSpecification: decoderSpec as CFDictionary?,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else {
            logger.debug("Keyframe decoder: VideoToolbox unavailable (status \(status)); using software fallback")
            return
        }
        vtFormat = format
        vtSession = session
    }

    private func decodeVideoToolbox(_ rawData: Data, retrying: Bool = false) -> CVPixelBuffer? {
        guard !vtDisabled, let session = vtSession, let format = vtFormat else { return nil }
        // Strip Dolby Vision RPU (62) and Enhancement Layer (63) NAL units so Profile 7 / 8
        // packets feed a clean HEVC base-layer access unit to VideoToolbox.
        let data = codecID == AV_CODEC_ID_HEVC
            ? (Self.stripDolbyVisionFromHEVCPacket(rawData, lengthSize: hevcLengthSize) ?? rawData)
            : rawData
        guard !data.isEmpty else { return nil }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let replaceStatus = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var sampleSize = data.count
        let pts = CMTime(value: nextPTS, timescale: 1)
        nextPTS += 1
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        // Reset decoder state before each random-access keyframe so open-GOP / CRA frames
        // never mix reference buffers from an earlier seek target.
        CMSetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanFalse).toOpaque())
        }

        let box = PixelBufferBox()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            if status == noErr, let imageBuffer {
                box.set(imageBuffer)
            }
        }
        // Flush any reordered intra frame out of the DPB immediately so it neither gets
        // delayed into the next seek nor accumulates GPU surfaces in memory.
        _ = VTDecompressionSessionFinishDelayedFrames(session)
        _ = VTDecompressionSessionWaitForAsynchronousFrames(session)

        if decodeStatus == noErr, let buffer = box.take() {
            ensureColorAttachments(on: buffer)
            return buffer
        }
        // tvOS invalidates hardware sessions across display switches or media-server resets.
        // Recreate the session once instead of staying stuck on slow software fallback.
        if !retrying, decodeStatus == kVTInvalidSessionErr || decodeStatus == kVTVideoDecoderMalfunctionErr {
            VTDecompressionSessionInvalidate(session)
            vtSession = nil
            vtFormat = nil
            setupVideoToolbox()
            return decodeVideoToolbox(rawData, retrying: true)
        }
        return nil
    }

    private func ensureColorAttachments(on buffer: CVPixelBuffer) {
        let sd = video.height <= 576
        let primaries = Self.resolvedPrimaries(video, standardDefinition: sd)
        if let value = CVColorPrimariesGetStringForIntegerCodePoint(primaries)?.takeUnretainedValue() {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, value, .shouldPropagate)
        }
        let transfer = Self.resolvedTransfer(video, standardDefinition: sd)
        if let value = CVTransferFunctionGetStringForIntegerCodePoint(transfer)?.takeUnretainedValue() {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, value, .shouldPropagate)
        }
        let matrix = Self.resolvedMatrix(video, standardDefinition: sd)
        if let value = CVYCbCrMatrixGetStringForIntegerCodePoint(matrix)?.takeUnretainedValue() {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, value, .shouldPropagate)
        }
    }

    private static func resolvedPrimaries(_ video: VideoTrack, standardDefinition: Bool) -> Int32 {
        if video.colorPrimaries != 2 && video.colorPrimaries > 0 { return video.colorPrimaries }
        if video.range != .sdr { return 9 } // BT.2020
        return standardDefinition ? 6 : 1
    }

    private static func resolvedTransfer(_ video: VideoTrack, standardDefinition: Bool) -> Int32 {
        if video.colorTransfer != 2 && video.colorTransfer > 0 { return video.colorTransfer }
        switch video.range {
        case .pq: return 16
        case .hlg: return 18
        case .sdr: return 1
        }
    }

    private static func resolvedMatrix(_ video: VideoTrack, standardDefinition: Bool) -> Int32 {
        if video.colorSpace != 2 && video.colorSpace > 0 { return video.colorSpace }
        if video.range != .sdr { return 9 } // BT.2020 NCL
        return standardDefinition ? 6 : 1
    }

    /// Removes Dolby Vision RPU (62) and Enhancement Layer (63) arrays from an `hvcC` record.
    static func stripDolbyVisionFromHVCC(_ x: [UInt8]) -> [UInt8] {
        guard x.count >= 23, x[0] == 1 else { return x }
        var out = Array(x[0..<23])
        var offset = 23
        var arrays: UInt8 = 0
        var stripped = false
        for _ in 0..<x[22] {
            guard offset + 3 <= x.count else { return x }
            let header = x[offset]
            let count = Int(x[offset + 1]) << 8 | Int(x[offset + 2])
            let nalType = header & 0x3F
            let drop = nalType == 62 || nalType == 63
            if drop { stripped = true }
            let arrayStart = offset
            offset += 3
            for _ in 0..<count {
                guard offset + 2 <= x.count else { return x }
                let len = Int(x[offset]) << 8 | Int(x[offset + 1])
                offset += 2
                guard offset + len <= x.count else { return x }
                offset += len
            }
            if !drop {
                out.append(contentsOf: x[arrayStart..<offset])
                arrays += 1
            }
        }
        guard stripped else { return x }
        out[22] = arrays
        return out
    }

    /// Removes Dolby Vision RPU (62) and Enhancement Layer (63) NAL units from a length-prefixed
    /// HEVC access unit. Returns nil when nothing needed stripping (zero copy).
    static func stripDolbyVisionFromHEVCPacket(_ packet: Data, lengthSize: Int) -> Data? {
        guard lengthSize >= 1, lengthSize <= 4 else { return nil }
        return packet.withUnsafeBytes { raw -> Data? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var out: Data?
            var offset = 0
            while offset < bytes.count {
                guard offset + lengthSize <= bytes.count else { return nil }
                var length = 0
                for i in 0..<lengthSize { length = (length << 8) | Int(bytes[offset + i]) }
                let nalStart = offset + lengthSize
                guard length >= 0, nalStart + length <= bytes.count else { return nil }
                let nalType = length > 0 ? (bytes[nalStart] >> 1) & 0x3F : 0
                if nalType == 62 || nalType == 63 {
                    if out == nil {
                        var copy = Data()
                        copy.reserveCapacity(bytes.count)
                        if offset > 0 { copy.append(bytes.baseAddress!, count: offset) }
                        out = copy
                    }
                } else if out != nil {
                    out!.append(bytes.baseAddress!.advanced(by: offset), count: lengthSize + length)
                }
                offset = nalStart + length
            }
            return out
        }
    }

    // MARK: - Software FFmpeg fallback

    private func setupSoftware(codecParameters: UnsafePointer<AVCodecParameters>?) {
        guard !swAttempted else { return }
        swAttempted = true
        guard let decoder = VideoRoute.decoder(for: codecID) else { return }
        var ctx = avcodec_alloc_context3(decoder)
        guard let context = ctx else { return }

        if let codecParameters {
            guard avcodec_parameters_to_context(context, codecParameters) >= 0 else {
                avcodec_free_context(&ctx)
                return
            }
        } else {
            context.pointee.width = Int32(video.width)
            context.pointee.height = Int32(video.height)
            context.pointee.color_primaries = AVColorPrimaries(rawValue: UInt32(max(0, video.colorPrimaries)))
            context.pointee.color_trc = AVColorTransferCharacteristic(rawValue: UInt32(max(0, video.colorTransfer)))
            context.pointee.colorspace = AVColorSpace(rawValue: UInt32(max(0, video.colorSpace)))
            context.pointee.color_range = AVColorRange(rawValue: UInt32(max(0, video.colorRange)))
            if !extradata.isEmpty {
                guard let buf = av_mallocz(extradata.count + Int(AV_INPUT_BUFFER_PADDING_SIZE))?.assumingMemoryBound(to: UInt8.self) else {
                    avcodec_free_context(&ctx)
                    return
                }
                buf.update(from: extradata, count: extradata.count)
                context.pointee.extradata = buf
                context.pointee.extradata_size = Int32(extradata.count)
            }
        }

        // Single intra frame at a time: frame threads would add latency; loop filters are invisible at thumbnail scale.
        context.pointee.thread_count = 0
        context.pointee.thread_type = FF_THREAD_SLICE
        context.pointee.skip_loop_filter = AVDISCARD_ALL
        guard avcodec_open2(context, decoder, nil) >= 0 else {
            avcodec_free_context(&ctx)
            return
        }
        swCodec = context

        let source = video.rendered ?? RenderedVideoSource(
            codecID: codecID.rawValue,
            codecName: codecName(codecID),
            pixelFormat: Int32(AV_PIX_FMT_NONE.rawValue),
            sampleAspect: video.sampleAspect,
            colorPrimaries: video.colorPrimaries,
            colorTransfer: video.colorTransfer,
            colorSpace: video.colorSpace,
            colorRange: video.colorRange
        )
        converter = PixelBufferConverter(source: source)
        swPacket = Packet()
    }

    private func decodeSoftware(_ data: Data, codecParameters: UnsafePointer<AVCodecParameters>?) -> CVPixelBuffer? {
        if swCodec == nil { setupSoftware(codecParameters: codecParameters) }
        guard let packet = swPacket else { return nil }
        packet.unref()
        guard av_new_packet(packet.pointer, Int32(data.count)) >= 0 else { return nil }
        data.withUnsafeBytes { raw in
            packet.pointer.pointee.data.update(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: data.count)
        }
        packet.pointer.pointee.flags = AV_PKT_FLAG_KEY
        return decodeSoftware(packet, codecParameters: codecParameters)
    }

    private func decodeSoftware(_ packet: Packet, codecParameters: UnsafePointer<AVCodecParameters>?) -> CVPixelBuffer? {
        if swCodec == nil { setupSoftware(codecParameters: codecParameters) }
        guard let swCodec, let converter else { return nil }
        avcodec_flush_buffers(swCodec)
        guard avcodec_send_packet(swCodec, packet.pointer) >= 0 else { return nil }
        guard let frame = av_frame_alloc() else { return nil }
        defer {
            var ptr: UnsafeMutablePointer<AVFrame>? = frame
            av_frame_free(&ptr)
        }
        var received = avcodec_receive_frame(swCodec, frame)
        if received == FF.errorEAGAIN {
            avcodec_send_packet(swCodec, nil)
            received = avcodec_receive_frame(swCodec, frame)
        }
        guard received == 0 else { return nil }
        return converter.pixelBuffer(for: frame)
    }
}

/// Thread-safe, idle-releasing wrapper around a single `KeyframeThumbnailDecoder`.
///
/// Network workers fetch keyframes in parallel, while hardware VideoToolbox / FFmpeg decoding
/// and Core Image GPU encoding are serialized through ONE instance per playback session. This
/// prevents spawning multiple simultaneous 4K 10-bit hardware decode sessions on tvOS (which
/// exhausts GPU/IOSurface memory) and automatically frees the decoder after `idleReleaseSeconds`
/// of inactivity so steady playback holds zero extra decoder memory.
final class SharedThumbnailDecoder: @unchecked Sendable {
    private static let idleReleaseSeconds: TimeInterval = 8

    private let video: VideoTrack
    private let logger: Logger
    private let lock = NSLock()
    private let idleQueue = DispatchQueue(label: "ENP.thumbnail.idle", qos: .utility)
    private var decoder: KeyframeThumbnailDecoder?
    private var generation = 0
    private var stopped = false

    init?(video: VideoTrack, logger: Logger) {
        guard KeyframeThumbnailDecoder.canDecode(video) else { return nil }
        self.video = video
        self.logger = logger
    }

    deinit {
        stop()
    }

    func jpeg(
        from packetData: Data,
        targetSize: (width: Int, height: Int),
        maxBytes: Int = KeyframeThumbnailDecoder.maxStillBytes,
        qualities: [CGFloat] = KeyframeThumbnailDecoder.defaultQualities,
        codecParameters: UnsafePointer<AVCodecParameters>? = nil
    ) -> Data? {
        withDecoder(codecParameters: codecParameters) { decoder in
            decoder.jpeg(from: packetData, targetSize: targetSize, maxBytes: maxBytes, qualities: qualities, codecParameters: codecParameters)
        }
    }

    func jpeg(
        from packet: Packet,
        targetSize: (width: Int, height: Int),
        maxBytes: Int = KeyframeThumbnailDecoder.maxStillBytes,
        qualities: [CGFloat] = KeyframeThumbnailDecoder.defaultQualities,
        codecParameters: UnsafePointer<AVCodecParameters>? = nil
    ) -> Data? {
        withDecoder(codecParameters: codecParameters) { decoder in
            decoder.jpeg(from: packet, targetSize: targetSize, maxBytes: maxBytes, qualities: qualities, codecParameters: codecParameters)
        }
    }

    /// Decodes a packet and evaluates brightness + optional encode inside the same lock &
    /// autoreleasepool so the 4K pixel buffer is freed before returning.
    func decodeAndMeasure(_ packetData: Data, codecParameters: UnsafePointer<AVCodecParameters>? = nil) -> (buffer: CVPixelBuffer, brightness: Double)? {
        withDecoder(codecParameters: codecParameters) { decoder in
            guard let buffer = decoder.decodePacket(packetData, codecParameters: codecParameters) else { return nil }
            return (buffer, KeyframeThumbnailDecoder.brightness(of: buffer))
        }
    }

    func decodeAndMeasure(_ packet: Packet, codecParameters: UnsafePointer<AVCodecParameters>? = nil) -> (buffer: CVPixelBuffer, brightness: Double)? {
        withDecoder(codecParameters: codecParameters) { decoder in
            guard let buffer = decoder.decodePacket(packet, codecParameters: codecParameters) else { return nil }
            return (buffer, KeyframeThumbnailDecoder.brightness(of: buffer))
        }
    }

    func stop() {
        let old: KeyframeThumbnailDecoder? = lock.withLock {
            stopped = true
            generation += 1
            defer { decoder = nil }
            return decoder
        }
        old?.invalidate()
    }

    private func withDecoder<R>(
        codecParameters: UnsafePointer<AVCodecParameters>?,
        _ body: (KeyframeThumbnailDecoder) -> R?
    ) -> R? {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return nil
        }
        if decoder == nil {
            decoder = KeyframeThumbnailDecoder(video: video, codecParameters: codecParameters, logger: logger)
        }
        guard let active = decoder else {
            lock.unlock()
            return nil
        }
        generation += 1
        let gen = generation
        let result = autoreleasepool { body(active) }
        lock.unlock()

        idleQueue.asyncAfter(deadline: .now() + Self.idleReleaseSeconds) { [weak self] in
            guard let self else { return }
            let toRelease: KeyframeThumbnailDecoder? = self.lock.withLock {
                guard self.generation == gen else { return nil }
                defer { self.decoder = nil }
                return self.decoder
            }
            toRelease?.invalidate()
        }
        return result
    }
}

/// Thread-safe one-shot box for handing a `CVPixelBuffer` out of a VideoToolbox callback.
private final class PixelBufferBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?

    func set(_ buffer: CVPixelBuffer) {
        lock.withLock { self.buffer = buffer }
    }

    func take() -> CVPixelBuffer? {
        lock.withLock {
            defer { buffer = nil }
            return buffer
        }
    }
}
