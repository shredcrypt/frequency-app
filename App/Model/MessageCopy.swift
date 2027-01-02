import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Copies a message so it can be pasted anywhere: the words as text; photos, videos, voice messages and files as the
/// real file, and a single picture as a picture too, for apps that don't take files.
/// The clipboard is only replaced once there is something to put on it, so a copy that fails leaves it as it was.
@MainActor @Observable
final class MessageCopy {
    static let shared = MessageCopy()

    enum Phase { case working, done }
    /// Shown next to the message for a moment.
    private(set) var shown: (message: Int64, phase: Phase)?
    /// A check copies to a clipboard of its own, never to yours.
    @ObservationIgnored var board: NSPasteboard = .general
    @ObservationIgnored var secondsShown = 1.5
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var fading: Task<Void, Never>?

    /// What "Copy" means for this message.
    static func canCopyText(_ m: MessageRow) -> Bool { !m.deleted && !m.body.isEmpty }
    static func canCopyFiles(_ m: MessageRow) -> Bool { !m.deleted && !m.attachments.isEmpty }

    /// The message itself: its photo or file when it has one, else its words.
    func copy(_ m: MessageRow) {
        if Self.canCopyFiles(m) { copyFiles(m) } else if Self.canCopyText(m) { copyText(m) }
    }

    func copyText(_ m: MessageRow) { copy(text: m.body, of: m.id, kind: "text") }

    func copy(text: String, of message: Int64, kind: String) {
        job?.cancel()
        board.clearContents()
        guard board.setString(text, forType: .string) else { return failed(message, "text", "the clipboard didn't take it") }
        finished(message, kind)
    }

    func copyFiles(_ m: MessageRow) {
        let engine = AppModel.shared.core
        copyFiles(of: m.id, kind: m.attachments.count == 1 ? m.attachments[0].mime : "\(m.attachments.count) files") {
            var out: [URL] = []
            for a in m.attachments {
                if a.id > 0 {
                    let r = try await engine.call("attachment.open", ["attachment_id": a.id]) as? [String: Any]
                    if let p = r?["path"] as? String, !p.isEmpty { out.append(URL(fileURLWithPath: p)); continue }
                } else if let p = a.localPath, !p.isEmpty {
                    out.append(URL(fileURLWithPath: p)); continue
                }
                throw Problem("the file isn't on this Mac")
            }
            return out
        }
    }

    /// `find` gets the files onto this Mac; that can take a while for one that isn't downloaded yet.
    func copyFiles(of message: Int64, kind: String, _ find: @escaping () async throws -> [URL]) {
        job?.cancel()
        job = Task {
            // Only said when it takes long enough to notice.
            let slow = Task { try await Task.sleep(for: .milliseconds(250)); show(message, .working) }
            defer { slow.cancel() }
            do {
                let files = try await find()
                let ready = try await Task.detached(priority: .userInitiated) { try Self.prepare(files) }.value
                try Task.checkCancellation() // something else was copied meanwhile: that one counts
                let items = ready.map { f in
                    let item = NSPasteboardItem()
                    item.setString(f.url.absoluteString, forType: .fileURL)
                    for p in f.picture { item.setData(p.data, forType: NSPasteboard.PasteboardType(p.type)) }
                    return item
                }
                guard !items.isEmpty else { throw Problem("there is no file in it") }
                board.clearContents()
                guard board.writeObjects(items) else { throw Problem("the clipboard didn't take it") }
                slow.cancel()
                finished(message, kind)
            } catch {
                slow.cancel()
                if Task.isCancelled { return }
                failed(message, kind, error.localizedDescription)
            }
        }
    }

    // MARK: saying so

    private func finished(_ message: Int64, _ kind: String) {
        AppLog.write("copy: message=\(message) kind=\(kind)")
        UsageTelemetry.shared.noteAction("copy_message", detail: kind == "text" || kind == "email" ? kind : "file")
        show(message, .done)
        fading = Task {
            try? await Task.sleep(for: .seconds(secondsShown))
            if !Task.isCancelled { shown = nil }
        }
    }

    private func failed(_ message: Int64, _ kind: String, _ why: String) {
        // "Copied" on another message goes away by itself; "Copying…" belongs to this copy or one it replaced.
        if let now = shown, now.message == message || now.phase == .working { fading?.cancel(); shown = nil }
        AppLog.write("copy: message=\(message) kind=\(kind) failed: \(why)")
        AppModel.shared.notice = "Couldn't copy that: \(why). Your clipboard is as it was."
    }

    private func show(_ message: Int64, _ phase: Phase) {
        fading?.cancel()
        shown = (message, phase)
    }

    // MARK: the files

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    struct Ready: Sendable {
        let url: URL
        var picture: [(type: String, data: Data)] = []
    }

    /// Checks the files are really there and reads a single picture, so it can be pasted into a document too.
    nonisolated static func prepare(_ files: [URL]) throws -> [Ready] {
        try files.map { url in
            let size: Int
            do {
                let v = try url.resourceValues(forKeys: [.fileSizeKey, .isReadableKey])
                guard v.isReadable != false else { throw Problem("macOS doesn't let Frequency read this file") }
                size = v.fileSize ?? 0
            } catch let e as Problem { throw e } catch { throw Problem("the file isn't on this Mac any more") }
            return Ready(url: reachable(url), picture: files.count == 1 && size < 40_000_000 ? picture(url) : [])
        }
    }

    /// The picture as it is, plus a PNG when it's a kind many apps can't paste (WebP stickers, iPhone HEIC photos, JPEG).
    nonisolated private static func picture(_ url: URL) -> [(type: String, data: Data)] {
        guard let data = try? Data(contentsOf: url),
              let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let kind = CGImageSourceGetType(src) as String?, let type = UTType(kind), type.conforms(to: .image) else { return [] }
        var out = [(type: kind, data: data)]
        guard type != .png, type != .gif,
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0, w * h <= 25_000_000 else { return out }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: max(w, h)]
        let png = NSMutableData()
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
           let dst = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dst, cg, nil)
            if CGImageDestinationFinalize(dst) { out.append((UTType.png.identifier, png as Data)) }
        }
        return out
    }

    /// Other apps may not open files inside Messages' own folder, so those are handed over as a copy. It takes no extra
    /// space (the disk shares the two), and macOS clears the temporary folder by itself.
    nonisolated private static func reachable(_ url: URL) -> URL {
        guard url.path.contains("/Library/Messages/") else { return url }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyCopies/\(UUID().uuidString)", isDirectory: true)
        let to = dir.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: to)
            return to
        } catch {
            AppLog.write("copy: couldn't make a copy of a Messages file: \(error.localizedDescription)")
            return url
        }
    }
}
