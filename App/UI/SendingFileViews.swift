import AVFoundation
import QuickLookThumbnailing
import SwiftUI

/// Under a file that is going up: how far it is, and Stop. One line, the same for every kind of file.
struct SendingFileLine: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let network: String
    @State private var progress = SendProgress.shared
    @State private var stopping = false

    var body: some View {
        let step = progress.steps[message.id]
        HStack(spacing: 8) {
            if message.status == "sending", let step, step.sent < step.total {
                ProgressView(value: Double(step.sent), total: Double(step.total))
                    .progressViewStyle(.linear).tint(Networks.color(network)).frame(width: CGFloat(110).z)
            } else {
                ProgressView().controlSize(.mini)
            }
            if message.status == "queued" {
                TimelineView(.periodic(from: .now, by: 1)) { c in label(step, at: c.date) }
            } else {
                label(step, at: .now)
            }
            Button(stopping ? "Stopping…" : "Stop") {
                stopping = true
                model.stopSending(message.id) { stopping = false }
            }
            .buttonStyle(.bordered).controlSize(.small).disabled(stopping)
            .help("Don't send this file. Nobody receives anything.")
            .accessibilityIdentifier("frequency.stopSending")
        }
        .padding(.trailing, 4).padding(.top, 2)
        .onDisappear { progress.forget(message.id) }
    }

    private func label(_ step: SendProgress.Step?, at now: Date) -> some View {
        let left = Int((Double(message.queuedUntil) / 1000 - now.timeIntervalSince1970).rounded(.up))
        return Text(SendProgressText.line(status: message.status, reason: message.error, networkName: Networks.name(network),
                                          secondsLeft: left, sent: step?.sent, total: step?.total))
            .font(.app(11)).monospacedDigit().foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.trailing)
    }
}

/// A file waiting in the message box, big enough to see whether it is the right one.
struct PendingFileTile: View {
    let url: URL
    let shrink: () -> Void
    let remove: () -> Void
    @State private var picture: NSImage?
    @State private var detail = ""
    @State private var bigVideo = false

    /// A GIF picked from the GIF search (the engine names those gif-<id>.gif or gif-<id>.mp4).
    private var isGIF: Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasPrefix("gif-") && (name.hasSuffix(".gif") || name.hasSuffix(".mp4"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary)
                if let picture {
                    Image(nsImage: picture).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous)).padding(3)
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: CGFloat(48).z, height: CGFloat(48).z)
                }
                if isGIF {
                    Text("GIF").font(.app(10, weight: .bold)).padding(4).background(.regularMaterial, in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(6)
                } else if ShrinkModel.isVideo(url) {
                    Image(systemName: "play.circle.fill").font(.app(26)).foregroundStyle(.white.opacity(0.92)).shadow(radius: 3)
                }
            }
            .frame(width: CGFloat(150).z, height: CGFloat(112).z)
            .overlay(alignment: .topTrailing) {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").font(.app(17)).symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.65))
                }
                .buttonStyle(.plain).padding(5).help("Remove this file")
            }
            Text(isGIF ? "GIF" : url.lastPathComponent).font(.app(11, weight: .medium)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Text(detail).font(.app(10)).foregroundStyle(.secondary).lineLimit(1)
                if bigVideo {
                    Button("Shrink", action: shrink).buttonStyle(.link).font(.app(10))
                        .help("Make this video much smaller before you send it")
                }
            }
        }
        .frame(width: CGFloat(150).z, alignment: .leading)
        .help(url.lastPathComponent)
        .task(id: url) {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let video = ShrinkModel.isVideo(url)
            bigVideo = bytes > 5_000_000 && video
            detail = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            picture = await Thumbnails.shared.preview(path: url.path, maxPixel: 400)
            if video, let d = try? await AVURLAsset(url: url).load(.duration), d.seconds.isFinite, d.seconds > 0 {
                let s = Int(d.seconds.rounded())
                detail += " · " + (s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60))
            }
        }
    }
}

extension Thumbnails {
    /// What a file looks like: the photo, a video's first frame, or a document's first page. nil = only its icon exists.
    func preview(path: String, maxPixel: Int) async -> NSImage? {
        let url = URL(fileURLWithPath: path)
        if ShrinkModel.isVideo(url) { return await videoFrame(path: path, maxPixel: maxPixel) }
        if let img = thumbnail(path: path, maxPixel: maxPixel) { return img }
        return await documentCard(path: path, maxPixel: maxPixel)
    }

    /// First page of a document for its card in the chat, cached like every other picture.
    func documentCard(path: String, maxPixel: Int) async -> NSImage? {
        if let img = cached("\(path)#d\(maxPixel)") { return img }
        guard let cg = await Self.documentPicture(URL(fileURLWithPath: path), maxPixel: maxPixel) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
        keep(img, "\(path)#d\(maxPixel)", bytes: cg.bytesPerRow * cg.height)
        return img
    }

    /// First page of a PDF, a Word file, a text file… drawn by macOS. nil when it has no picture of its own.
    nonisolated static func documentPicture(_ url: URL, maxPixel: Int) async -> CGImage? {
        let ask = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: maxPixel, height: maxPixel), scale: 1, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: ask).cgImage
    }
}
