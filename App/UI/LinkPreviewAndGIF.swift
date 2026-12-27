import AVFoundation
import AppKit
import SwiftUI

struct LinkPreviewData: Hashable {
    let url: String
    let title: String
    let description: String
    let site: String
    let imagePath: String
}

/// A small card under messages that contain a link. Fetched once (on first display) and cached.
struct LinkPreviewView: View {
    @Environment(AppModel.self) private var model
    let text: String
    let messageID: Int64
    @State private var image: NSImage?

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let noURLSentinel = "" as NSString
    private static let urlCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 256
        return c
    }()

    private var url: String? {
        guard text.contains("http") else { return nil }
        let key = text as NSString
        if let cached = Self.urlCache.object(forKey: key) {
            return cached == Self.noURLSentinel ? nil : (cached as String)
        }
        guard let det = Self.linkDetector,
              let m = det.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let u = m.url,
              u.scheme == "https" || u.scheme == "http" else {
            if text.utf8.count <= 8192 {
                Self.urlCache.setObject(Self.noURLSentinel, forKey: key)
            }
            return nil
        }
        let abs = u.absoluteString
        if text.utf8.count <= 8192 {
            Self.urlCache.setObject(abs as NSString, forKey: key)
        }
        return abs
    }

    var body: some View {
        if let url {
            Group {
                if case .some(.some(let p)) = model.previews[url] {
                    Button { if let parsed = URL(string: url) { MailRenderer.confirmOpen(parsed) } } label: {
                        HStack(alignment: .top, spacing: 8) {
                            if let image {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                                    .frame(width: CGFloat(56).z, height: CGFloat(56).z).clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.site).font(.app(10)).foregroundStyle(.secondary).lineLimit(1)
                                if !p.title.isEmpty { Text(p.title).font(.app(12, weight: .semibold)).lineLimit(2) }
                                if !p.description.isEmpty { Text(p.description).font(.app(11)).foregroundStyle(.secondary).lineLimit(2) }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .frame(maxWidth: CGFloat(300).z, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .task(id: p.imagePath) {
                        if !p.imagePath.isEmpty { image = await Thumbnails.shared.thumbnail(path: p.imagePath, maxPixel: 160) }
                    }
                    .snooped(9)
                }
            }
            .onAppear { model.requestPreview(url) }
        }
    }
}

/// GIFs: real .gif files animate with NSImageView; WhatsApp/Signal "GIFs" are silent MP4s that loop.
/// Both only run while on screen (the list releases them when you scroll away).
struct GIFView: View {
    @Environment(AppModel.self) private var model
    let attachment: AttachmentRow
    @State private var path: String?
    /// Why the GIF couldn't load (nil = loading or fine).
    @State private var failed: String?
    @State private var attempt = 0
    /// Too big to play inside the chat (a full-size animated GIF can take hundreds of MB): opens in Preview.
    @State private var tooBig = false
    static let inlineLimit: Int64 = 8_000_000

    var body: some View {
        Group {
            if let path {
                if attachment.mime == "image/gif" { AnimatedImage(path: path) }
                else { LoopingVideo(url: URL(fileURLWithPath: path)) }
            } else if let reason = failed {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark").font(.app(18)).foregroundStyle(.secondary)
                    Text(reason).font(.app(11)).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Button(tooBig ? "Open" : "Try Again") { if tooBig { openOutside() } else { failed = nil; attempt += 1 } }.controlSize(.small)
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                    ProgressView().controlSize(.small)
                    Text("GIF").font(.app(10, weight: .bold)).padding(4).background(.regularMaterial, in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(6)
                }
            }
        }
        .frame(width: CGFloat(220).z, height: CGFloat(160).z)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: "\(attachment.id)|\(attempt)") { await load() }
    }

    /// Big GIFs play in Preview instead of in the chat.
    private func openOutside() {
        Task {
            do {
                let r = try await model.core.call("attachment.open", ["attachment_id": attachment.id]) as? [String: Any]
                if let p = r?["path"] as? String, !p.isEmpty { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
            } catch {
                failed = "Couldn't download this GIF: \(error.localizedDescription)"
                AppLog.write("gif: attachment=\(attachment.id) open failed: \(error.localizedDescription)")
            }
        }
    }

    private func load() async {
        if attachment.mime == "image/gif", attachment.size >= Self.inlineLimit {
            tooBig = true
            failed = "Large GIF (\(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))). Click Open to play it in Preview."
            return
        }
        if let p = attachment.localPath, FileManager.default.fileExists(atPath: p) { path = p; return }
        guard attachment.id > 0 else { failed = "This GIF isn't on this Mac."; return }
        guard attachment.size < Self.inlineLimit else {
            tooBig = true
            failed = "Large GIF (\(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))). Click Open to play it in Preview."
            return
        }
        do {
            let r = try await model.core.call("attachment.open", ["attachment_id": attachment.id]) as? [String: Any]
            if let p = r?["path"] as? String, !p.isEmpty { path = p } else { failed = "Couldn't load this GIF: no file came back." }
        } catch is CancellationError {
        } catch {
            if Task.isCancelled { return }
            failed = "Couldn't load this GIF: \(error.localizedDescription)"
            AppLog.write("gif: attachment=\(attachment.id) download failed: \(error.localizedDescription)")
        }
    }
}

struct AnimatedImage: NSViewRepresentable {
    let path: String

    final class OcclusionAwareImageView: NSImageView {
        var onWindowChange: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?()
        }
    }

    final class Coordinator {
        var task: Task<Void, Never>?
        var loadedPath: String?
        weak var view: NSImageView?
        var observers: [NSObjectProtocol] = []

        @MainActor
        func installObservers(for view: NSImageView) {
            self.view = view
            removeObservers()
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateAnimationState() }
            })
            observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateAnimationState() }
            })
            observers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let win = self.view?.window, note.object as? NSWindow === win else { return }
                    self.updateAnimationState()
                }
            })
            updateAnimationState()
        }

        @MainActor
        func updateAnimationState() {
            guard let view else { return }
            let windowVisible = view.window?.occlusionState.contains(.visible) ?? false
            view.animates = NSApp.isActive && windowVisible
        }

        func removeObservers() {
            let nc = NotificationCenter.default
            for obs in observers { nc.removeObserver(obs) }
            observers.removeAll()
        }

        deinit { removeObservers() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> OcclusionAwareImageView {
        let v = OcclusionAwareImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        v.canDrawSubviewsIntoLayer = true
        v.onWindowChange = { [weak coordinator = context.coordinator] in
            coordinator?.updateAnimationState()
        }
        context.coordinator.installObservers(for: v)
        load(path: path, into: v, coordinator: context.coordinator)
        return v
    }

    func updateNSView(_ v: OcclusionAwareImageView, context: Context) {
        context.coordinator.updateAnimationState()
        if context.coordinator.loadedPath != path {
            v.animates = false
            v.image = nil
            load(path: path, into: v, coordinator: context.coordinator)
        }
    }

    static func dismantleNSView(_ v: OcclusionAwareImageView, coordinator: Coordinator) {
        v.onWindowChange = nil
        coordinator.task?.cancel()
        coordinator.task = nil
        coordinator.loadedPath = nil
        coordinator.removeObservers()
        coordinator.view = nil
        v.animates = false
        v.image = nil
    }

    private func load(path: String, into view: NSImageView, coordinator: Coordinator) {
        coordinator.task?.cancel()
        coordinator.loadedPath = path
        coordinator.task = Task(priority: .userInitiated) { @MainActor [weak view, weak coordinator] in
            let img = await Self.decodeImage(at: path)
            guard !Task.isCancelled, coordinator?.loadedPath == path, let view else { return }
            view.image = img
            coordinator?.updateAnimationState()
        }
    }

    // Uses NSImage(contentsOfFile:) to preserve multi-frame GIF animation via NSBitmapImageRep.
    nonisolated private static func decodeImage(at path: String) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        return NSImage(contentsOfFile: path)
    }
}

struct LoopingVideo: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> LoopingPlayerView { LoopingPlayerView(url: url) }
    func updateNSView(_ v: LoopingPlayerView, context: Context) {
        v.setURL(url)
        v.updatePlaybackState()
    }
    static func dismantleNSView(_ v: LoopingPlayerView, coordinator: ()) { v.stop() }
}

final class LoopingPlayerView: NSView {
    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var currentURL: URL
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(url: URL) {
        self.currentURL = url
        super.init(frame: .zero)
        wantsLayer = true
        let pl = AVPlayerLayer(player: player)
        pl.videoGravity = .resizeAspectFill
        layer = pl
        player.isMuted = true
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        installObservers()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        let nc = NotificationCenter.default
        for obs in observers { nc.removeObserver(obs) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePlaybackState()
    }

    func setURL(_ url: URL) {
        guard url != currentURL else { return }
        currentURL = url
        player.pause()
        looper = nil
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        updatePlaybackState()
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePlaybackState() }
        })
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePlaybackState() }
        })
        observers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let win = self.window, note.object as? NSWindow === win else { return }
                self.updatePlaybackState()
            }
        })
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        for obs in observers { nc.removeObserver(obs) }
        observers.removeAll()
    }

    func updatePlaybackState() {
        let windowVisible = window?.occlusionState.contains(.visible) ?? false
        if NSApp?.isActive == true && windowVisible {
            if player.rate == 0 { player.play() }
        } else {
            if player.rate != 0 { player.pause() }
        }
    }

    func stop() {
        removeObservers()
        player.pause()
        looper = nil
        player.removeAllItems()
    }
}
