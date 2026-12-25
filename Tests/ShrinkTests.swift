import AVFoundation
import XCTest

/// Shrink Video: the size rules, and the real engine on a clip made on the spot.
final class ShrinkTests: XCTestCase {
    private func phone(_ w: Double = 2160, _ h: Double = 3840, fps: Double = 60, seconds: Double = 60,
                       rate: Double = 55_000_000, audio: Bool = true) -> ShrinkSource {
        ShrinkSource(width: w, height: h, fps: fps, seconds: seconds, videoBitrate: rate, hasAudio: audio,
                     bytes: Int64(rate * seconds / 8))
    }

    func testWhatsAppSizeMatchesWhatWhatsAppMakes() {
        let wide = ShrinkPlan.make(phone(3840, 2160, fps: 25), size: .whatsapp)
        XCTAssertEqual(wide.width, 848)
        XCTAssertEqual(wide.height, 478, "480 in WhatsApp's own files; 478 keeps the exact shape")
        XCTAssertEqual(wide.fps, 25)
        XCTAssertEqual(Double(wide.videoBitrate), 1_220_000, accuracy: 10_000)
        XCTAssertEqual(wide.audioBitrate, 64_000)
        XCTAssertFalse(wide.hevc)
        let tall = ShrinkPlan.make(phone(), size: .whatsapp)
        XCTAssertEqual([tall.width, tall.height], [478, 848])
    }

    func testAMinuteOfPhoneVideoBecomesTiny() {
        let source = phone() // 412 MB
        XCTAssertLessThan(ShrinkPlan.make(source, size: .whatsapp).estimatedBytes, 10_000_000)
        XCTAssertLessThan(ShrinkPlan.make(source, size: .tiny).estimatedBytes, 4_500_000)
        XCTAssertLessThan(ShrinkPlan.make(source, size: .hd).estimatedBytes, 19_000_000)
    }

    func testFastVideoDropsByAnEvenStep() {
        func fps(_ v: Double) -> Double { ShrinkPlan.make(phone(fps: v), size: .whatsapp).fps }
        XCTAssertEqual(fps(60), 30)
        XCTAssertEqual(fps(50), 25)
        XCTAssertEqual(fps(59.94), 29.97, accuracy: 0.01)
        XCTAssertEqual(fps(120), 30)
        XCTAssertEqual(fps(30), 30)
        XCTAssertEqual(fps(23.976), 23.976)
        XCTAssertEqual(fps(0), 30, "unknown speed")
    }

    func testNeverBiggerThanTheOriginal() {
        let small = phone(640, 360, fps: 30, rate: 300_000, audio: false)
        for size in ShrinkSize.allCases {
            let p = ShrinkPlan.make(small, size: size)
            XCTAssertEqual([p.width, p.height], [640, 360])
            XCTAssertLessThanOrEqual(p.videoBitrate, 300_000)
            XCTAssertEqual(p.audioBitrate, 0)
            XCTAssertFalse(p.isWorthIt(for: small))
        }
        XCTAssertTrue(ShrinkPlan.make(phone(), size: .hd).isWorthIt(for: phone()))
    }

    func testOddShapesGetEvenSizes() {
        let p = ShrinkPlan.make(phone(1179, 2556), size: .whatsapp)
        XCTAssertEqual(p.width % 2, 0); XCTAssertEqual(p.height, 848)
    }

    func testWords() {
        XCTAssertEqual(ShrinkText.saved(from: 100, to: 2), "98% smaller")
        XCTAssertNil(ShrinkText.saved(from: 100, to: 100))
        XCTAssertNil(ShrinkText.saved(from: 0, to: 5))
        XCTAssertEqual(ShrinkText.outputName(for: "Beach.MOV", flipped: false) { _ in false }, "Small Video.mp4")
        XCTAssertEqual(ShrinkText.outputName(for: "Beach.MOV", flipped: true) { $0 == "Small Video Flipped.mp4" }, "Small Video Flipped 2.mp4")
    }

    // MARK: the real engine

    /// Left half red, right half blue as you watch it. `turned` stores it on its side, like a phone.
    private func clip(turned: Bool) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shrink-test-\(UUID().uuidString).mov")
        let (w, h) = turned ? (720, 1280) : (1280, 720)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000]
        ])
        if turned { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(h), ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h
        ])
        let red = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096), blue = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        defer { red.deallocate(); blue.deallocate() }
        for i in 0..<4096 {
            red[i] = 0xFFC8_0000 | UInt32.random(in: 0...40) << 8
            blue[i] = 0xFF00_00C8 | UInt32.random(in: 0...40) << 8
        }
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        for i in 0..<60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let b = buffer!
            CVPixelBufferLockBaseAddress(b, [])
            let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt32.self)
            let row = CVPixelBufferGetBytesPerRow(b) / 4
            for y in 0..<h {
                // Turned a quarter clockwise on show: what is stored at the bottom is seen on the left.
                // The wandering starts make every picture different, so it isn't trivially small.
                let line = base + y * row, shift = Int.random(in: 0..<1024)
                if turned { memcpy(line, (y >= h / 2 ? red : blue) + shift, w * 4) }
                else { memcpy(line, red + shift, w * 2); memcpy(line + w / 2, blue + shift, w * 2) }
            }
            CVPixelBufferUnlockBaseAddress(b, [])
            adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 60))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func leftIsRed(_ url: URL) async throws -> Bool {
        let maker = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        maker.appliesPreferredTrackTransform = true
        let image = try await maker.image(at: CMTime(seconds: 0.4, preferredTimescale: 600)).image
        let rep = NSBitmapImageRep(cgImage: image)
        let y = image.height / 2
        let l = rep.colorAt(x: image.width / 4, y: y)!, r = rep.colorAt(x: image.width * 3 / 4, y: y)!
        XCTAssertNotEqual(l.redComponent > l.blueComponent, r.redComponent > r.blueComponent, "each half keeps one colour")
        return l.redComponent > l.blueComponent
    }

    func testEngineShrinksTurnsAndFlips() async throws {
        for turned in [false, true] {
            let source = try await clip(turned: turned)
            defer { try? FileManager.default.removeItem(at: source) }
            let before = try await leftIsRed(source)
            XCTAssertTrue(before, "turned=\(turned)")
            let info = try await ShrinkEngine.inspect(source)
            XCTAssertEqual([info.width, info.height], [1280, 720], "the size you see, not how it is stored")
            for size in ShrinkSize.allCases {
                for flip in [false, true] {
                    let out = source.deletingPathExtension().appendingPathExtension("\(size.rawValue)-\(flip).mp4")
                    defer { try? FileManager.default.removeItem(at: out) }
                    let plan = ShrinkPlan.make(info, size: size)
                    try await ShrinkEngine.shrink(source, to: out, plan: plan, flip: flip) { _ in }
                    let made = try await ShrinkEngine.inspect(out)
                    XCTAssertNoThrow(try CleanForensics.verify(Data(contentsOf: out), kind: .mp4))
                    XCTAssertEqual([Int(made.width), Int(made.height)], [plan.width, plan.height])
                    XCTAssertEqual(made.fps, 30, accuracy: 0.5)
                    XCTAssertEqual(made.seconds, 1, accuracy: 0.1)
                    XCTAssertLessThan(made.bytes, info.bytes / 2)
                    let red = try await leftIsRed(out)
                    XCTAssertEqual(red, !flip, "turned=\(turned) size=\(size) flip=\(flip)")
                }
            }
        }
    }

    func testStoppingLeavesNoHalfMadeFile() async throws {
        let source = try await clip(turned: false)
        defer { try? FileManager.default.removeItem(at: source) }
        let out = source.deletingPathExtension().appendingPathExtension("stopped.mp4")
        let plan = ShrinkPlan.make(try await ShrinkEngine.inspect(source), size: .whatsapp)
        // Stopped at many different moments: stopping in the middle of reading a picture used to crash.
        for moment in 0..<40 {
            let task = Task { try await ShrinkEngine.shrink(source, to: out, plan: plan, flip: false) { _ in } }
            try await Task.sleep(for: .milliseconds(moment * 3))
            task.cancel()
            do { try await task.value } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            if moment < 5 { XCTAssertFalse(FileManager.default.fileExists(atPath: out.path)) }
            try? FileManager.default.removeItem(at: out)
        }
    }

    func testAFileThatIsNotAVideoSaysSo() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-video-\(UUID().uuidString).mp4")
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do { _ = try await ShrinkEngine.inspect(url); XCTFail("should fail") } catch { XCTAssertEqual(error as? ShrinkError, .cantOpen) }
    }

    func testForensicsStripsVideoMetadataBoxesAndTrailingBytes() async throws {
        let source = try await clip(turned: false)
        defer { try? FileManager.default.removeItem(at: source) }
        let out = source.deletingPathExtension().appendingPathExtension("dirty.mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        let plan = ShrinkPlan.make(try await ShrinkEngine.inspect(source), size: .whatsapp)
        try await ShrinkEngine.shrink(source, to: out, plan: plan, flip: false) { _ in }
        var data = try Data(contentsOf: out)
        // Append a `udta` box with a hidden string and trailing bytes, as a third-party muxer might.
        let payload = Data("SECRET-LOCATION-42".utf8)
        var udta = Data([0, 0, 0, UInt8(8 + payload.count)]) + Data("udta".utf8) + payload
        XCTAssertThrowsError(try CleanForensics.verify(data + udta, kind: .mp4))
        data.append(udta)
        data.append(Data("TRAILING-HIDDEN-BYTES".utf8))
        let clean = try CleanForensics.sanitize(data, kind: .mp4)
        XCTAssertNoThrow(try CleanForensics.verify(clean, kind: .mp4))
        XCTAssertFalse(String(data: clean, encoding: .isoLatin1)?.contains("SECRET-LOCATION-42") ?? true)
        XCTAssertFalse(String(data: clean, encoding: .isoLatin1)?.contains("TRAILING-HIDDEN-BYTES") ?? true)
        func u32(_ d: Data, _ i: Int) -> Int { (Int(d[i]) << 24) | (Int(d[i + 1]) << 16) | (Int(d[i + 2]) << 8) | Int(d[i + 3]) }
        for type in ["mvhd", "tkhd", "mdhd", "hdlr"] {
            guard let at = clean.range(of: Data(type.utf8))?.lowerBound else { XCTFail("no \(type)"); continue }
            let start = at - 4, end = start + u32(clean, start), body = start + 8
            if type == "hdlr" {
                XCTAssertTrue(clean.subdata(in: (body + 24)..<end).allSatisfy { $0 == 0 }, "handler name \(type)")
            } else {
                let field = clean[body] == 1 ? 8 : 4
                XCTAssertTrue(clean.subdata(in: (body + 4)..<(body + 4 + field * 2)).allSatisfy { $0 == 0 }, "times \(type)")
            }
        }
        var dirtyTimes = clean
        if let at = dirtyTimes.range(of: Data("mvhd".utf8))?.lowerBound {
            dirtyTimes[dirtyTimes.index(at, offsetBy: 8)] = 1
            XCTAssertThrowsError(try CleanForensics.verify(dirtyTimes, kind: .mp4))
        }
        try clean.write(to: out)
        let made = try await ShrinkEngine.inspect(out)
        XCTAssertEqual([Int(made.width), Int(made.height)], [plan.width, plan.height])
    }
}
