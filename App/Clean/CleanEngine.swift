import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Why a picture could not be cleaned, in words for the person.
enum CleanError: LocalizedError, Equatable {
    case notImage
    case cantDecode
    case tooLarge
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notImage: return "This file isn't a picture Frequency can open."
        case .cantDecode: return "This picture is damaged or in a format that can't be opened here."
        case .tooLarge: return "This picture is too large to clean on this Mac."
        case .writeFailed(let why): return "The clean copy could not be saved: \(why)"
        }
    }
}

/// What kind of file to make.
enum CleanFormat: String, CaseIterable, Identifiable {
    case smart, jpeg, png, heic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: return "Automatic"
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .heic: return "HEIC"
        }
    }
}

/// What to write in the new file's camera details.
enum CleanMetadataChoice: String, CaseIterable, Identifiable {
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        }
    }
}

/// Everything that controls how a clean copy is made.
struct CleanPlan: Equatable, Sendable {
    var format: CleanFormat
    var metadata: CleanMetadataChoice
    var scrub: Bool
    /// Tests fix this so the same result can be checked twice.
    var seed: UInt64?

    init(format: CleanFormat = .smart, metadata: CleanMetadataChoice = .none, scrub: Bool = true, seed: UInt64? = nil) {
        self.format = format
        self.metadata = metadata
        self.scrub = scrub
        self.seed = seed
    }
}

/// What the original file holds, shown before cleaning.
struct CleanSource: Equatable, Sendable {
    /// The picture as you see it (already turned upright).
    var width: Int
    var height: Int
    var hasAlpha: Bool
    var bytes: Int64
    var typeName: String
    /// Hidden things found in the original, in plain words.
    var found: [String]
}

/// What a finished clean copy is.
struct CleanReport: Equatable, Sendable {
    var url: URL
    var bytes: Int64
    var width: Int
    var height: Int
    var formatName: String
    /// Always nil: no camera details are written into a clean copy.
    var camera: String?
}

/// Makes a brand-new picture from the pixels of the original: container metadata from the original
/// does not carry over, and the pixels can be resampled and grained so some pixel-level marks are
/// disturbed. Removal of every invisible watermark cannot be guaranteed. The original is only read.
enum CleanEngine {
    // MARK: reading

    static func inspect(_ url: URL) throws -> CleanSource {
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as NSDictionary?
        else { throw CleanError.notImage }
        let pixelW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard pixelW > 0, pixelH > 0 else { throw CleanError.notImage }
        let pixels = Int64(pixelW) * Int64(pixelH)
        guard pixels > 0, pixels <= 120_000_000 else { throw CleanError.tooLarge }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let upright = (5...8).contains(orientation)
        let hasAlpha = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false
        let type = (CGImageSourceGetType(src) as String?).flatMap { UTType($0)?.preferredFilenameExtension?.uppercased() } ?? "PICTURE"
        return CleanSource(width: upright ? pixelH : pixelW, height: upright ? pixelW : pixelH,
                           hasAlpha: hasAlpha, bytes: fileBytes, typeName: type,
                           found: metadataKinds(source: src, props: props, data: data))
    }

    /// Hidden kinds the original carries. `data` is only scanned for text markers; nothing is decoded twice.
    private static func metadataKinds(source: CGImageSource, props: NSDictionary, data: Data) -> [String] {
        var found = Set<String>()
        if let exif = props[kCGImagePropertyExifDictionary] as? [String: Any] {
            let identifying: [String] = [
                kCGImagePropertyExifDateTimeOriginal as String, kCGImagePropertyExifDateTimeDigitized as String,
                kCGImagePropertyExifLensModel as String, kCGImagePropertyExifLensMake as String,
                kCGImagePropertyExifExposureTime as String, kCGImagePropertyExifFNumber as String,
                kCGImagePropertyExifISOSpeedRatings as String, kCGImagePropertyExifFocalLength as String,
                kCGImagePropertyExifFocalLenIn35mmFilm as String, kCGImagePropertyExifUserComment as String,
                kCGImagePropertyExifMakerNote as String, kCGImagePropertyExifBodySerialNumber as String,
                kCGImagePropertyExifCameraOwnerName as String, kCGImagePropertyExifLensSerialNumber as String
            ]
            if identifying.contains(where: { exif[$0] != nil }) { found.insert("camera info") }
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [String: Any] {
            let identifying = [kCGImagePropertyTIFFMake as String, kCGImagePropertyTIFFModel as String,
                               kCGImagePropertyTIFFSoftware as String, kCGImagePropertyTIFFDateTime as String,
                               kCGImagePropertyTIFFImageDescription as String]
            if identifying.contains(where: { tiff[$0] != nil }) { found.insert("camera info") }
            if tiff[kCGImagePropertyTIFFArtist as String] != nil || tiff[kCGImagePropertyTIFFHostComputer as String] != nil {
                found.insert("author info")
            }
        }
        if let gps = props[kCGImagePropertyGPSDictionary] as? [String: Any], !gps.isEmpty { found.insert("location") }
        if let iptc = props[kCGImagePropertyIPTCDictionary] as? [String: Any], !iptc.isEmpty { found.insert("IPTC") }
        if let png = props[kCGImagePropertyPNGDictionary] as? [String: Any] {
            let textKeys = [kCGImagePropertyPNGDescription as String, kCGImagePropertyPNGSoftware as String,
                            kCGImagePropertyPNGAuthor as String, kCGImagePropertyPNGTitle as String,
                            kCGImagePropertyPNGComment as String, kCGImagePropertyPNGCreationTime as String,
                            kCGImagePropertyPNGCopyright as String]
            if textKeys.contains(where: { png[$0] != nil }) { found.insert("text") }
        }
        scanByteMarkers(in: data, found: &found)
        let order = ["location", "camera info", "author info", "IPTC", "XMP", "content credentials", "text", "SynthID label"]
        return order.filter { found.contains($0) }
    }

    private static let xmpMarkers: [[UInt8]] = [
        Array("http://ns.adobe.com/xap/1.0/".utf8),
        Array("<x:xmpmeta".utf8),
        Array("adobe:ns:meta/".utf8),
    ]
    private static let c2paMarkers: [[UInt8]] = [
        Array("c2pa".utf8),
        Array("C2PA".utf8),
        Array("jumb".utf8),
        Array("JUMBF".utf8),
        Array("contentcredentials".utf8),
    ]
    private static let pngTextMarkers: [[UInt8]] = [
        Array("tEXt".utf8),
        Array("iTXt".utf8),
        Array("zTXt".utf8),
    ]
    private static let synthIDMarkers: [[UInt8]] = [
        Array("SynthID".utf8),
        Array("synthid".utf8),
        Array("SYNTHID".utf8),
    ]

    /// Single-pass zero-allocation scan across the raw file bytes for XMP, C2PA, PNG text, and SynthID markers.
    private static func scanByteMarkers(in data: Data, found: inout Set<String>) {
        var needXMP = !found.contains("XMP")
        var needC2PA = !found.contains("content credentials")
        var needText = !found.contains("text")
        var needSynth = !found.contains("SynthID label")
        guard needXMP || needC2PA || needText || needSynth else { return }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            @inline(__always)
            func matches(_ pos: Int, _ pattern: [UInt8]) -> Bool {
                let n = pattern.count
                guard pos + n <= count else { return false }
                return pattern.withUnsafeBufferPointer { p in
                    memcmp(base.advanced(by: pos), p.baseAddress!, n) == 0
                }
            }
            var i = 0
            while i < count {
                let b = base[i]
                switch b {
                case 0x68, 0x3C, 0x61: // 'h', '<', 'a'
                    if needXMP {
                        for m in xmpMarkers where m[0] == b && matches(i, m) {
                            found.insert("XMP")
                            needXMP = false
                            break
                        }
                    }
                case 0x63, 0x43, 0x6A, 0x4A: // 'c', 'C', 'j', 'J'
                    if needC2PA {
                        for m in c2paMarkers where m[0] == b && matches(i, m) {
                            found.insert("content credentials")
                            needC2PA = false
                            break
                        }
                    }
                case 0x74, 0x69, 0x7A: // 't', 'i', 'z'
                    if needText {
                        for m in pngTextMarkers where m[0] == b && matches(i, m) {
                            found.insert("text")
                            needText = false
                            break
                        }
                    }
                case 0x53, 0x73: // 'S', 's'
                    if needSynth {
                        for m in synthIDMarkers where m[0] == b && matches(i, m) {
                            found.insert("SynthID label")
                            needSynth = false
                            break
                        }
                    }
                default:
                    break
                }
                if !needXMP && !needC2PA && !needText && !needSynth { break }
                i += 1
            }
        }
    }

    // MARK: making the clean copy

    /// Writes a brand-new file at `output`, which should not exist yet. Throws `CleanError`.
    @discardableResult
    static func clean(_ url: URL, to output: URL, plan: CleanPlan) throws -> CleanReport {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as NSDictionary?
        else { throw CleanError.notImage }
        let pixelW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard pixelW > 0, pixelH > 0 else { throw CleanError.notImage }
        let pixels = Int64(pixelW) * Int64(pixelH)
        guard pixels > 0, pixels <= 120_000_000 else { throw CleanError.tooLarge }

        // Full decode, turned upright, so orientation is baked into the pixels.
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(pixelW, pixelH),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw CleanError.cantDecode
        }
        let hasAlpha = ((props[kCGImagePropertyHasAlpha] as? Bool) ?? false) || {
            switch decoded.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return false
            default: return true
            }
        }()

        let type = outputType(format: plan.format, hasAlpha: hasAlpha)
        let keepAlpha = hasAlpha && type != .jpeg
        let seed = plan.seed ?? UInt64.random(in: UInt64.min...UInt64.max)

        // Always draw through a fresh sRGB bitmap so the original color profile, thumbnail and
        // embedded metadata never carry over. Scrub additionally resamples and adds fine grain.
        let finalCG = try render(decoded, keepAlpha: keepAlpha, scrub: plan.scrub, seed: seed)

        // Encode, scrub container bytes, and verify fail-closed BEFORE writing to `output` once.
        // JPEG and PNG encode directly in memory (zero intermediate disk I/O); HEIC requires a file URL
        // destination in macOS ImageIO, so encode HEIC to a private temp file and clean it up immediately.
        var outProps: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyDPIWidth: 72,
            kCGImagePropertyDPIHeight: 72,
            kCGImageDestinationEmbedThumbnail: false
        ]
        if type == .jpeg || type == .heic {
            outProps[kCGImageDestinationLossyCompressionQuality] = 0.90
        }
        let cameraName: String? = nil
        let encodedData: Data
        if type == .heic {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("freq-clean-\(UUID().uuidString).heic")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type.identifier as CFString, 1, nil) else {
                throw CleanError.writeFailed("this Mac can't write a HEIC file.")
            }
            CGImageDestinationAddImage(dest, finalCG, outProps as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw CleanError.writeFailed("the picture couldn't be written.")
            }
            do {
                encodedData = try Data(contentsOf: tmp)
            } catch {
                throw CleanError.writeFailed(error.localizedDescription)
            }
        } else {
            let encoded = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(encoded as CFMutableData, type.identifier as CFString, 1, nil) else {
                throw CleanError.writeFailed("this Mac can't write a \(type.preferredFilenameExtension?.uppercased() ?? "picture") file.")
            }
            // Only the properties we set are written; GPS/IPTC/XMP/profile/thumbnail/camera details from the original are not copied.
            CGImageDestinationAddImage(dest, finalCG, outProps as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw CleanError.writeFailed("the picture couldn't be written.")
            }
            encodedData = encoded as Data
        }
        let bytes: Int64
        do {
            let fileKind = kind(for: type)
            let clean = try CleanForensics.sanitize(encodedData, kind: fileKind)
            try CleanForensics.verify(clean, kind: fileKind)
            try clean.write(to: output, options: .atomic)
            CleanForensics.stripExtendedAttributes(output)
            bytes = Int64(clean.count)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw CleanError.writeFailed(error.localizedDescription)
        }
        let name: String
        switch type {
        case .jpeg: name = "JPEG"
        case .png: name = "PNG"
        case .heic: name = "HEIC"
        default: name = "PICTURE"
        }
        return CleanReport(url: output, bytes: bytes, width: finalCG.width, height: finalCG.height,
                           formatName: name, camera: cameraName)
    }

    /// The extension a clean copy will have for this source and format.
    static func fileExtension(hasAlpha: Bool, format: CleanFormat) -> String {
        switch outputType(format: format, hasAlpha: hasAlpha) {
        case .png: return "png"
        case .heic: return "heic"
        default: return "jpg"
        }
    }

    private static func kind(for type: UTType) -> CleanForensics.Kind {
        switch type {
        case .png: return .png
        case .heic: return .heic
        default: return .jpeg
        }
    }

    private static func outputType(format: CleanFormat, hasAlpha: Bool) -> UTType {
        switch format {
        case .smart: return hasAlpha ? .png : .jpeg
        case .jpeg: return .jpeg
        case .png: return .png
        case .heic: return .heic
        }
    }

    /// Draws the pixels through a fresh sRGB bitmap. When scrubbing is on it resamples down and
    /// back and adds very fine grain, which can disturb some pixel-level marks (but cannot guarantee
    /// every invisible mark is removed). When scrubbing is off it still redraws into a clean bitmap
    /// so the original profile/metadata container is not reused. Transparent pixels keep their alpha
    /// unless the output is JPEG.
    private static func render(_ cg: CGImage, keepAlpha: Bool, scrub: Bool, seed: UInt64) throws -> CGImage {
        let w = cg.width, h = cg.height
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = keepAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue

        if !scrub {
            // Only flattening transparent pixels onto white for JPEG.
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: info) else { throw CleanError.tooLarge }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let out = ctx.makeImage() else { throw CleanError.cantDecode }
            return out
        }
        var r = SplitMix64(seed: seed)

        // Down to 90% and back up: high-quality resampling breaks fine hidden patterns.
        let smallW = max(1, Int((Double(w) * 0.88).rounded()))
        let smallH = max(1, Int((Double(h) * 0.88).rounded()))
        let middle: CGImage
        do {
            guard let small = CGContext(data: nil, width: smallW, height: smallH, bitsPerComponent: 8, bytesPerRow: smallW * 4,
                                        space: space, bitmapInfo: info) else { throw CleanError.tooLarge }
            small.interpolationQuality = .high
            let area = CGRect(x: 0, y: 0, width: smallW, height: smallH)
            small.clear(area)
            if !keepAlpha {
                small.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                small.fill(area)
            }
            small.draw(cg, in: area)
            guard let image = small.makeImage() else { throw CleanError.cantDecode }
            middle = image
        }

        guard let full = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                   space: space, bitmapInfo: info) else { throw CleanError.tooLarge }
        full.interpolationQuality = .high
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)
        full.clear(canvas)
        if !keepAlpha {
            full.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            full.fill(canvas)
        }
        full.draw(middle, in: canvas)

        // Fine grain of 2 to 4 levels per channel disturbs hidden LSB/stego payloads without
        // changing how the picture looks. Fully transparent pixels have their hidden RGB zeroed,
        // and semi-transparent alpha is grained too, so nothing can hide behind transparency.
        if let base = full.data {
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let count = w * h * 4
            let channels = keepAlpha ? 4 : 3
            var i = 0
            while i < count {
                if keepAlpha && ptr[i + 3] == 0 {
                    ptr[i] = 0; ptr[i + 1] = 0; ptr[i + 2] = 0
                } else {
                    // One 64-bit SplitMix64 draw supplies 16 independent bits per channel (4x-8x fewer RNG calls).
                    let rnd = r.next()
                    for c in 0..<channels {
                        let bits = (rnd >> (c &* 16)) & 0xFFFF
                        let magnitude = Int((bits & 0x7FFF) % 3) + 2
                        let n = (bits & 0x8000) == 0 ? magnitude : -magnitude
                        ptr[i + c] = UInt8(clamping: Int(ptr[i + c]) + n)
                    }
                }
                i += 4
            }
        }
        guard let out = full.makeImage() else { throw CleanError.cantDecode }
        return out
    }
}

/// Small deterministic random number generator, so a seed reproduces the same details.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[Int(next() % UInt64(items.count))]
    }
}

/// Words for the Clean Photo window.
enum CleanText {
    private static let lock = NSLock()
    private static let kbFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB]
        return f
    }()
    private static let mbFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB]
        return f
    }()

    /// "412 KB", "2.4 MB": the same numbers Finder shows.
    static func size(_ bytes: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return (bytes < 1_000_000 ? kbFormatter : mbFormatter).string(fromByteCount: bytes)
    }

    /// A neutral name so the original filename never leaks a place, date, person or device.
    /// "Beach.jpg" → "Clean Photo.jpg", then "Clean Photo 2.jpg" when that name is taken.
    static func outputName(for original: String, extension ext: String, taken: (String) -> Bool) -> String {
        let stem = "Clean Photo"
        var name = "\(stem).\(ext)"
        var n = 2
        while taken(name) { name = "\(stem) \(n).\(ext)"; n += 1 }
        return name
    }

    /// The file extension for a format name from a clean report.
    static func fileExtension(forFormatName name: String) -> String {
        switch name.uppercased() {
        case "PNG": return "png"
        case "HEIC": return "heic"
        default: return "jpg"
        }
    }

    /// What was found in the original, for the row under the name.
    static func foundLine(_ found: [String]) -> String {
        found.isEmpty ? "No hidden info found in the parts Frequency can read" : "Found: " + found.joined(separator: ", ")
    }
}
