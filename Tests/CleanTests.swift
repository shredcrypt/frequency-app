#if canImport(Darwin)
import Darwin
#endif
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Clean Photo: the names and words, byte-level container scrubbing, and the real engine on pictures made on the spot.
final class CleanTests: XCTestCase {
    func testOutputNames() {
        XCTAssertEqual(CleanText.outputName(for: "Beach.JPG", extension: "jpg") { _ in false }, "Clean Photo.jpg")
        XCTAssertEqual(CleanText.outputName(for: "Beach.JPG", extension: "jpg") { $0 == "Clean Photo.jpg" }, "Clean Photo 2.jpg")
        XCTAssertEqual(CleanText.outputName(for: ".png", extension: "png") { _ in false }, "Clean Photo.png")
        XCTAssertEqual(CleanText.foundLine([]), "No hidden info found in the parts Frequency can read")
        XCTAssertEqual(CleanText.foundLine(["location", "camera info"]), "Found: location, camera info")
    }

    func testExtensionsFollowFormatAndAlpha() {
        XCTAssertEqual(CleanEngine.fileExtension(hasAlpha: false, format: .smart), "jpg")
        XCTAssertEqual(CleanEngine.fileExtension(hasAlpha: true, format: .smart), "png")
        XCTAssertEqual(CleanEngine.fileExtension(hasAlpha: false, format: .png), "png")
        XCTAssertEqual(CleanEngine.fileExtension(hasAlpha: true, format: .jpeg), "jpg")
        XCTAssertEqual(CleanEngine.fileExtension(hasAlpha: false, format: .heic), "heic")
    }

    func testMetadataChoiceIsNoneOnly() {
        XCTAssertEqual(CleanMetadataChoice.allCases.map(\.rawValue), ["none"])
        XCTAssertEqual(CleanMetadataChoice.none.title, "None")
    }

    // MARK: the real engine

    private func makeJPEG(_ url: URL, metadata: Bool) throws {
        let ctx = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 80 * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if metadata {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: "SECRET-COMMENT"]
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: NSNumber(value: 1.5),
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: NSNumber(value: 2.5),
                kCGImagePropertyGPSLongitudeRef: "E"
            ]
            props[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFMake: "SECRETCAM", kCGImagePropertyTIFFArtist: "SECRET-AUTHOR"
            ]
        }
        CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    func testInspectFindsHiddenInfoAndRefusesNonPictures() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let photo = dir.appendingPathComponent("secret.jpg")
        try makeJPEG(photo, metadata: true)
        var data = try Data(contentsOf: photo)
        data.append(Data("<x:xmpmeta>SECRET-XMP</x:xmpmeta> c2pa jumb SECRET-C2PA SynthID".utf8))
        try data.write(to: photo)
        let info = try CleanEngine.inspect(photo)
        XCTAssertEqual(info.width, 80)
        XCTAssertEqual(info.height, 60)
        XCTAssertTrue(info.found.contains("location"))
        XCTAssertTrue(info.found.contains("camera info"))
        XCTAssertTrue(info.found.contains("author info"))
        XCTAssertTrue(info.found.contains("XMP"))
        XCTAssertTrue(info.found.contains("content credentials"))
        XCTAssertTrue(info.found.contains("SynthID label"))
        let text = dir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: text)
        XCTAssertThrowsError(try CleanEngine.inspect(text)) { XCTAssertEqual($0 as? CleanError, .notImage) }
    }

    func testCleanStripsEverythingAndWritesNoDetails() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let photo = dir.appendingPathComponent("secret.jpg")
        try makeJPEG(photo, metadata: true)
        var sourceData = try Data(contentsOf: photo)
        sourceData.append(Data("<x:xmpmeta>SECRET-XMP</x:xmpmeta> c2pa jumb SECRET-C2PA SynthID".utf8))
        try sourceData.write(to: photo)
        let beforeAttrs = try FileManager.default.attributesOfItem(atPath: photo.path)
        let out = dir.appendingPathComponent("clean.jpg")
        let report = try CleanEngine.clean(photo, to: out, plan: CleanPlan(format: .smart, metadata: .none, scrub: true, seed: 7))
        XCTAssertEqual(report.width, 80)
        XCTAssertEqual(report.height, 60)
        XCTAssertNil(report.camera)
        let bytes = try Data(contentsOf: out)
        let text = String(data: bytes, encoding: .isoLatin1) ?? ""
        XCTAssertFalse(text.contains("SECRET"))
        XCTAssertFalse(text.contains("x:xmpmeta"))
        XCTAssertFalse(text.contains("c2pa"))
        XCTAssertFalse(text.contains("jumb"))
        XCTAssertFalse(text.contains("SynthID"))
        let after = try CleanEngine.inspect(out)
        XCTAssertEqual(after.found, [])
        XCTAssertEqual(after.width, 80)
        XCTAssertEqual(after.height, 60)
        let src = CGImageSourceCreateWithURL(out as CFURL, nil)!
        let outProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        XCTAssertTrue((outProps?[kCGImagePropertyThumbnailImages] as? [Any])?.isEmpty ?? true)
        XCTAssertNil(outProps?[kCGImagePropertyGPSDictionary])
        XCTAssertNil(outProps?[kCGImagePropertyIPTCDictionary])
        let exif = outProps?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = outProps?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifUserComment])
        XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil(exif?[kCGImagePropertyExifLensModel])
        XCTAssertNil(tiff?[kCGImagePropertyTIFFMake])
        XCTAssertNil(tiff?[kCGImagePropertyTIFFModel])
        XCTAssertNil(tiff?[kCGImagePropertyTIFFSoftware])
        XCTAssertNil(tiff?[kCGImagePropertyTIFFArtist])
        let afterAttrs = try FileManager.default.attributesOfItem(atPath: photo.path)
        XCTAssertEqual(beforeAttrs[.size] as? NSNumber, afterAttrs[.size] as? NSNumber)
        XCTAssertEqual(beforeAttrs[.modificationDate] as? Date, afterAttrs[.modificationDate] as? Date)

        let none = dir.appendingPathComponent("none.jpg")
        _ = try CleanEngine.clean(photo, to: none, plan: CleanPlan(format: .smart, metadata: .none, scrub: true, seed: 9))
        XCTAssertEqual(try CleanEngine.inspect(none).found, [])
        let noneSrc = CGImageSourceCreateWithURL(none as CFURL, nil)!
        let noneProps = CGImageSourceCopyPropertiesAtIndex(noneSrc, 0, nil) as? [CFString: Any]
        XCTAssertNil(noneProps?[kCGImagePropertyGPSDictionary])
        XCTAssertNil(noneProps?[kCGImagePropertyIPTCDictionary])
    }

    func testByteLevelForensicsJPEGPNGHEIC() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let photo = dir.appendingPathComponent("secret.jpg")
        try makeJPEG(photo, metadata: true)
        for format in [CleanFormat.jpeg, .png, .heic] {
            let ext = CleanEngine.fileExtension(hasAlpha: false, format: format)
            let out = dir.appendingPathComponent("out-\(format.rawValue).\(ext)")
            let report = try CleanEngine.clean(photo, to: out, plan: CleanPlan(format: format, metadata: .none, scrub: true, seed: 11))
            XCTAssertEqual(report.formatName, format == .jpeg ? "JPEG" : ext.uppercased())
            let bytes = try Data(contentsOf: out)
            let kind: CleanForensics.Kind = format == .png ? .png : (format == .heic ? .heic : .jpeg)
            XCTAssertNoThrow(try CleanForensics.verify(bytes, kind: kind), "format=\(format.rawValue)")
            XCTAssertFalse(String(data: bytes, encoding: .isoLatin1)?.contains("SECRET") ?? true)
            XCTAssertEqual(try CleanEngine.inspect(out).found, [])
            // Finished copy still decodes to the same picture.
            let decoded = CGImageSourceCreateWithURL(out as CFURL, nil)
            XCTAssertNotNil(decoded)
            XCTAssertEqual(CGImageSourceGetCount(decoded!), 1)
        }
    }

    func testForensicsRejectsDirtyAndTrailingDataAndStripsXattrs() throws {
        let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("raw.jpg")
        let dest = CGImageDestinationCreateWithURL(raw as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [:] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let data = try Data(contentsOf: raw)
        let clean = try CleanForensics.sanitize(data, kind: .jpeg)
        XCTAssertNoThrow(try CleanForensics.verify(clean, kind: .jpeg))
        XCTAssertThrowsError(try CleanForensics.verify(data, kind: .jpeg)) // ImageIO's own EXIF/IRB
        var trailing = clean
        trailing.append(Data("HIDDEN-PAYLOAD".utf8))
        XCTAssertThrowsError(try CleanForensics.verify(trailing, kind: .jpeg))
        let png = dir.appendingPathComponent("dirty.png")
        let pngDest = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(pngDest, ctx.makeImage()!, [:] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(pngDest))
        XCTAssertThrowsError(try CleanForensics.verify(Data(contentsOf: png), kind: .png))
        XCTAssertNoThrow(try CleanForensics.verify(CleanForensics.sanitize(Data(contentsOf: png), kind: .png), kind: .png))
        // macOS extended attributes are removed too.
        setxattr(raw.path, "com.apple.metadata:FrequencySecret", "SECRET", 6, 0, 0)
        var names = [CChar](repeating: 0, count: 512)
        _ = listxattr(raw.path, &names, 512, 0)
        XCTAssertTrue(String(cString: names).contains("FrequencySecret"))
        CleanForensics.stripExtendedAttributes(raw)
        let after = listxattr(raw.path, &names, 512, 0)
        // macOS 15+ re-attaches its own kernel `com.apple.provenance` marker, which carries no user data.
        let remaining = after > 0 ? String(cString: names) : ""
        XCTAssertFalse(remaining.contains("FrequencySecret"))
        XCTAssertTrue(remaining.isEmpty || remaining == "com.apple.provenance")
    }
}
