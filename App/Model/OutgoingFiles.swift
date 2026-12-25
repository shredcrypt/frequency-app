@preconcurrency import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Gets a file ready right before it is sent: its size in pixels, its length, and a small preview the
/// other side sees while it downloads. Only what other phones can't open is changed, in a temporary
/// copy: iPhone photos (HEIC) become JPEG, and an H.264 .mov gets an .mp4 wrapper (nothing is
/// re-compressed). The file you picked is only ever read.
enum OutgoingFiles {
    struct Ready: Sendable {
        var url: URL
        var width = 0
        var height = 0
        var seconds = 0.0
        var preview: URL?
        /// Temporary files to delete once the engine has its own copy.
        var temporary: URL?

        var info: [String: Any] {
            var d: [String: Any] = ["path": url.path, "width": width, "height": height, "duration_ms": Int(seconds * 1000)]
            if let preview { d["thumb"] = preview.path }
            return d
        }
    }

    /// Networks whose other devices need photos and videos in the common formats.
    static func wantsCommonFormats(_ network: String) -> Bool { ["whatsapp", "signal", "telegram"].contains(network) }

    static func prepare(_ original: URL, network: String) async -> Ready {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyOutgoing/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out = Ready(url: original, temporary: dir)
        let type = UTType(filenameExtension: original.pathExtension.lowercased())
        let base = original.deletingPathExtension().lastPathComponent
        if type?.conforms(to: .image) == true {
            if wantsCommonFormats(network), let type, ![.jpeg, .png, .gif].contains(type),
               let jpeg = convertToJPEG(original, to: dir.appendingPathComponent(base + ".jpg")) {
                out.url = jpeg
            }
            if let (w, h) = pixelSize(out.url) { out.width = w; out.height = h }
            if let cg = decode(out.url, maxPixel: 200) { out.preview = writePreview(cg, in: dir) }
        } else if type?.conforms(to: .movie) == true {
            let asset = AVURLAsset(url: original)
            guard let (tracks, duration) = try? await asset.load(.tracks, .duration) else { return out }
            if duration.seconds.isFinite { out.seconds = max(0, duration.seconds) }
            guard let video = tracks.first(where: { $0.mediaType == .video }) else { return out }
            if let (size, transform) = try? await video.load(.naturalSize, .preferredTransform) {
                let upright = CGRect(origin: .zero, size: size).applying(transform)
                out.width = Int(upright.width.rounded()); out.height = Int(upright.height.rounded())
            }
            if let cg = await frame(asset, maxPixel: 200) { out.preview = writePreview(cg, in: dir) }
            let bytes = (try? original.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if wantsCommonFormats(network), original.pathExtension.lowercased() != "mp4", bytes < 100 << 20, await isH264(video),
               let mp4 = await rewrap(asset, to: dir.appendingPathComponent(base + ".mp4")) {
                out.url = mp4
            }
        } else if type?.conforms(to: .audio) == true {
            if let d = try? await AVURLAsset(url: original).load(.duration), d.seconds.isFinite { out.seconds = max(0, d.seconds) }
        } else if let cg = await Thumbnails.documentPicture(original, maxPixel: 200) {
            out.preview = writePreview(cg, in: dir)
        }
        return out
    }

    static func cleanUp(_ r: Ready) {
        if let t = r.temporary { try? FileManager.default.removeItem(at: t) }
    }

    /// Where Frequency puts its own copy of a dragged-in file (from Photos and the like) or a pasted picture.
    static let copyFolders = ["FrequencyDrops", "FrequencyPastes"]

    /// Deletes such a copy as soon as nothing needs it: sent (the engine has its own copy by then) or
    /// taken out. Any other file, such as one dragged from Finder, is never touched.
    @MainActor static func discardCopy(_ url: URL) {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL
        guard copyFolders.contains(parent.lastPathComponent), parent.deletingLastPathComponent().path == temp.path,
              !AppModel.shared.pendingFiles.values.contains(where: { $0.contains(url) }),
              !ShrinkModel.shared.items.contains(where: { $0.original == url }) else { return }
        do {
            try FileManager.default.removeItem(at: folder)
            AppLog.write("files: removed a temporary copy")
        } catch {
            AppLog.write("files: a temporary copy couldn't be removed: \(error.localizedDescription)")
        }
    }

    static func pixelSize(_ url: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        // 5…8 are the sideways orientations: width and height swap when it is shown upright.
        let turned = ((p[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        return turned ? (h, w) : (w, h)
    }

    private static func decode(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary)
    }

    static func convertToJPEG(_ url: URL, to output: URL) -> URL? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
              let dst = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(dst, src, 0, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else {
            AppLog.write("send: a \(url.pathExtension) photo couldn't be turned into JPEG, so it goes as it is")
            return nil
        }
        return output
    }

    private static func writePreview(_ cg: CGImage, in dir: URL) -> URL? {
        let url = dir.appendingPathComponent("preview.jpg")
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? url : nil
    }

    static func frame(_ asset: AVAsset, maxPixel: Int) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        return try? await gen.image(at: .zero).image
    }

    private static func isH264(_ track: AVAssetTrack) async -> Bool {
        let kinds = ((try? await track.load(.formatDescriptions)) ?? []).map { CMFormatDescriptionGetMediaSubType($0) }
        return !kinds.isEmpty && kinds.allSatisfy { $0 == kCMVideoCodecType_H264 }
    }

    private static func rewrap(_ asset: AVAsset, to output: URL) async -> URL? {
        guard let s = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough), s.supportedFileTypes.contains(.mp4) else { return nil }
        s.outputURL = output
        s.outputFileType = .mp4
        s.shouldOptimizeForNetworkUse = true
        await s.export()
        guard s.status == .completed else {
            AppLog.write("send: a video couldn't be put into an MP4, so it goes as it is: \(s.error?.localizedDescription ?? "no reason given")")
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        return output
    }
}

/// How far each file being sent has got. Filled by the engine a few times a second, only while a file goes up.
@MainActor @Observable
final class SendProgress {
    static let shared = SendProgress()
    struct Step: Equatable { var sent: Int64; var total: Int64 }
    private(set) var steps: [Int64: Step] = [:]

    func update(_ data: [String: Any]) {
        guard let id = (data["message_id"] as? NSNumber)?.int64Value, let sent = (data["sent"] as? NSNumber)?.int64Value,
              let total = (data["total"] as? NSNumber)?.int64Value, total > 0 else { return }
        steps[id] = Step(sent: min(sent, total), total: total)
    }

    func forget(_ id: Int64) { steps[id] = nil }
}
