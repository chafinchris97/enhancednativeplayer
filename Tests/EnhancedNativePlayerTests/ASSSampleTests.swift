import CoreGraphics
import CoreMedia
import CoreVideo
import Testing
@testable import EnhancedNativePlayer

struct ASSSampleTests {
    private func solid(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @Test func runsJoinFramesWithTheSameImage() {
        let a = ASSRenderedFrame(image: solid(width: 2, height: 2), rect: .zero)
        let b = ASSRenderedFrame(image: solid(width: 2, height: 2), rect: .zero)
        let empty = ASSRenderedFrame(image: nil, rect: .zero)
        let frames: [Int64] = [0, 417_083, 834_167, 1_251_250, 1_668_333]
        let runs = ASSSamples.runs(frames: frames, images: [empty, a, a, b, empty], end: 2_085_417)
        #expect(runs == [
            ASSSampleRun(start: 0, duration: 417_083, index: 0),
            ASSSampleRun(start: 417_083, duration: 834_167, index: 1),
            ASSSampleRun(start: 1_251_250, duration: 417_083, index: 3),
            ASSSampleRun(start: 1_668_333, duration: 417_084, index: 4),
        ])
    }

    @Test func sampleCarriesTheFrameTimingAndImageInPlace() throws {
        let factory = ASSSampleBufferFactory()
        // A 20×10 block 30 px from the left, 40 px from the top of a 100×80 canvas.
        let frame = ASSRenderedFrame(image: solid(width: 20, height: 10), rect: CGRect(x: 30, y: 40, width: 20, height: 10))
        let sample = try #require(factory.sample(for: frame, width: 100, height: 80, start: 100_417_083, duration: 417_084))
        #expect(CMSampleBufferGetPresentationTimeStamp(sample) == CMTime(value: 100_417_083, timescale: 10_000_000))
        #expect(CMSampleBufferGetDuration(sample) == CMTime(value: 417_084, timescale: 10_000_000))
        let buffer = try #require(CMSampleBufferGetImageBuffer(sample))
        #expect(CVPixelBufferGetWidth(buffer) == 100 && CVPixelBufferGetHeight(buffer) == 80)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        func pixel(_ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
            let p = base + y * row + x * 4
            return (p[0], p[1], p[2], p[3])
        }
        // Rows in memory run top to bottom, as the rect is given.
        func isGreen(_ p: (b: UInt8, g: UInt8, r: UInt8, a: UInt8)) -> Bool { p.a == 255 && p.g > 240 && p.r < 8 && p.b < 8 }
        #expect(isGreen(pixel(35, 45)))
        #expect(isGreen(pixel(49, 49)))
        // Everything else is fully transparent.
        #expect(pixel(35, 35).a == 0)
        #expect(pixel(35, 55).a == 0)
        #expect(pixel(0, 0) == (0, 0, 0, 0))
    }

    @Test func emptyFramesShareOneTransparentBuffer() throws {
        let factory = ASSSampleBufferFactory()
        let empty = ASSRenderedFrame(image: nil, rect: .zero)
        let first = try #require(factory.sample(for: empty, width: 64, height: 32, start: 0, duration: 1))
        let second = try #require(factory.sample(for: empty, width: 64, height: 32, start: 1, duration: 1))
        #expect(CMSampleBufferGetImageBuffer(first) === CMSampleBufferGetImageBuffer(second))
        // A new canvas size gets buffers of that size.
        let resized = try #require(factory.sample(for: empty, width: 32, height: 16, start: 2, duration: 1))
        #expect(CVPixelBufferGetWidth(try #require(CMSampleBufferGetImageBuffer(resized))) == 32)
    }

    @Test func chunksAreConsecutiveAndEven() {
        let frames: [Int64] = Array(0..<10)
        let chunks = ASSSamples.chunks(of: frames, count: 4)
        #expect(chunks == [[0, 1], [2, 3, 4], [5, 6], [7, 8, 9]])
        #expect(ASSSamples.chunks(of: [1, 2], count: 4) == [[1], [2]])
        #expect(ASSSamples.chunks(of: frames, count: 1) == [frames])
    }

    @Test func mergedMakesAStillImageAcrossChunksOne() {
        // Two workers each composed the same still subtitle.
        let rect = CGRect(x: 0, y: 0, width: 4, height: 4)
        let a = ASSRenderedFrame(image: solid(width: 4, height: 4), rect: rect)
        let b = ASSRenderedFrame(image: solid(width: 4, height: 4), rect: rect)
        let other = ASSRenderedFrame(image: solid(width: 4, height: 4), rect: CGRect(x: 8, y: 0, width: 4, height: 4))
        let pieces = ASSSamples.merged([
            [ASSSamples.Piece(start: 0, duration: 2, frame: a)],
            [ASSSamples.Piece(start: 2, duration: 2, frame: b), ASSSamples.Piece(start: 4, duration: 1, frame: other)],
        ])
        #expect(pieces.count == 2)
        #expect(pieces[0].start == 0 && pieces[0].duration == 4 && pieces[0].retimed)
        #expect(pieces[1].frame.image === other.image && !pieces[1].retimed)
        // Different pictures stay apart, and so do empty and drawn frames.
        let empty = ASSRenderedFrame(image: nil, rect: .zero)
        #expect(ASSSamples.merged([[ASSSamples.Piece(start: 0, duration: 1, frame: a)], [ASSSamples.Piece(start: 1, duration: 1, frame: other)]]).count == 2)
        #expect(ASSSamples.merged([[ASSSamples.Piece(start: 0, duration: 1, frame: empty)], [ASSSamples.Piece(start: 1, duration: 1, frame: a)]]).count == 2)
        #expect(ASSSamples.merged([[ASSSamples.Piece(start: 0, duration: 1, frame: empty)], [ASSSamples.Piece(start: 1, duration: 1, frame: empty)]]).count == 1)
    }

    private func solidBGRA(width: Int, height: Int, b: UInt8, g: UInt8, r: UInt8, a: UInt8) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        context.setFillColor(CGColor(
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            components: [CGFloat(r) / 255, CGFloat(g) / 255, CGFloat(b) / 255, CGFloat(a) / 255]
        )!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @Test func reusedPooledBufferClearsPreviousDirtyRect() throws {
        let factory = ASSSampleBufferFactory()
        let firstImage = solidBGRA(width: 20, height: 10, b: 0, g: 255, r: 0, a: 255)
        let secondImage = solidBGRA(width: 16, height: 12, b: 255, g: 0, r: 0, a: 255)
        // Release the first sample so the pool can recycle its pixel buffer for the second one.
        do {
            let first = try #require(factory.sample(
                for: ASSRenderedFrame(image: firstImage, rect: CGRect(x: 10, y: 10, width: 20, height: 10)),
                width: 100, height: 80, start: 0, duration: 1
            ))
            _ = first
        }
        let second = try #require(factory.sample(
            for: ASSRenderedFrame(image: secondImage, rect: CGRect(x: 50, y: 40, width: 16, height: 12)),
            width: 100, height: 80, start: 1, duration: 1
        ))
        let buffer = try #require(CMSampleBufferGetImageBuffer(second))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        func pixel(_ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
            let p = base + y * row + x * 4
            return (p[0], p[1], p[2], p[3])
        }
        // New rect has opaque blue pixels; old rect is completely cleared.
        #expect(pixel(55, 45) == (255, 0, 0, 255))
        #expect(pixel(15, 15) == (0, 0, 0, 0))
    }

    @Test func streamSamplesEmitsAnimatedFramesAndCoalescesStillRuns() async throws {
        let header = Array("""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        YCbCr Matrix: None

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,36,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """.utf8)
        let engine = try #require(ASSRenderEngine(header: header, fonts: [], videoMatrix: .bt709, workerCount: 1))
        engine.set(layout: .init(frameWidth: 320, frameHeight: 180, video: CGRect(x: 0, y: 0, width: 320, height: 180), storageWidth: 320, storageHeight: 180))
        // Animated move for the first 3 frames (0..125 ms), then nothing (empty) for the last 3 frames.
        engine.add([
            ASSEvent(startMilliseconds: 0, durationMilliseconds: 120, data: Array("0,0,Default,,0,0,0,,{\\move(40,90,280,90)}X".utf8)),
        ])
        let frames: [Int64] = [0, 417_083, 834_167, 1_251_250, 1_668_333, 2_085_417]
        let end: Int64 = 2_502_500
        let delivered = await withCheckedContinuation { (done: CheckedContinuation<[(Int64, Int64)], Never>) in
            let spans = Mutex<[(Int64, Int64)]>([])
            engine.streamSamples(
                frames, end: end, width: 320, height: 180,
                onSample: { _, item in
                    spans.withLock { $0.append((item.start, item.end)) }
                },
                completion: { _ in
                    done.resume(returning: spans.withLock { $0 })
                }
            )
        }
        // First 3 frames each moved -> 3 separate samples; last 3 empty frames coalesced -> 1 sample.
        #expect(delivered.count == 4)
        #expect(delivered[0] == (0, 417_083))
        #expect(delivered[1] == (417_083, 834_167))
        #expect(delivered[2] == (834_167, 1_251_250))
        #expect(delivered[3] == (1_251_250, 2_502_500))
    }

    @Test func streamSamplesStopsEarlyWhenCancelled() async throws {
        let header = Array("""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        YCbCr Matrix: None

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,36,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """.utf8)
        let engine = try #require(ASSRenderEngine(header: header, fonts: [], videoMatrix: .bt709, workerCount: 1))
        engine.set(layout: .init(frameWidth: 320, frameHeight: 180, video: CGRect(x: 0, y: 0, width: 320, height: 180), storageWidth: 320, storageHeight: 180))
        engine.add([
            ASSEvent(startMilliseconds: 0, durationMilliseconds: 5000, data: Array("0,0,Default,,0,0,0,,{\\move(40,90,280,90)}X".utf8)),
        ])
        let frames: [Int64] = (0..<12).map { Int64($0) * 417_083 }
        let checks = Mutex(0)
        let count = await withCheckedContinuation { (done: CheckedContinuation<Int, Never>) in
            let received = Mutex(0)
            engine.streamSamples(
                frames, end: 5_005_000, width: 320, height: 180,
                shouldStop: { _ in
                    checks.withLock { n in
                        n += 1
                        return n > 3
                    }
                },
                onSample: { _, _ in
                    received.withLock { $0 += 1 }
                },
                completion: { _ in
                    done.resume(returning: received.withLock { $0 })
                }
            )
        }
        #expect(count == 2)
    }
}
