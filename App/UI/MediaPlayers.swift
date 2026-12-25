import AVFoundation
import AVKit
import SwiftUI

/// One shared voice-note player. Holds a player only while something is playing.
@MainActor
@Observable
final class AudioPlayback: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioPlayback()
    private var player: AVAudioPlayer?
    private(set) var currentID: Int64?
    private(set) var isPlaying = false
    /// 1×, 1.5×, 2× — remembered across voice notes.
    var rate: Float = Float(UserDefaults.standard.double(forKey: "voiceRate") == 0 ? 1 : UserDefaults.standard.double(forKey: "voiceRate")) {
        didSet { player?.rate = rate; UserDefaults.standard.set(Double(rate), forKey: "voiceRate") }
    }
    func cycleRate() { rate = rate < 1.25 ? 1.5 : (rate < 1.75 ? 2 : 1) }
    var duration: TimeInterval { player?.duration ?? 0 }
    var position: TimeInterval { player?.currentTime ?? 0 }

    func toggle(id: Int64, url: URL) {
        if currentID == id, let p = player {
            if p.isPlaying { p.pause(); isPlaying = false } else { p.play(); isPlaying = true }
            return
        }
        stop()
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.delegate = self
        p.enableRate = true
        p.prepareToPlay()
        p.rate = rate
        p.play()
        VideoPlayback.shared.stop()
        player = p
        currentID = id
        isPlaying = true
    }

    func seek(to fraction: Double) {
        guard let p = player else { return }
        p.currentTime = p.duration * fraction
    }

    func stop() {
        player?.stop()
        player = nil
        currentID = nil
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

struct VoiceNoteView: View {
    @Environment(AppModel.self) private var model
    let attachment: AttachmentRow
    let tint: Color
    @State private var loading = false
    @State private var playback = AudioPlayback.shared

    var body: some View {
        let mine = playback.currentID == attachment.id
        HStack(spacing: 10) {
            Button { play() } label: {
                ZStack {
                    Circle().fill(tint).frame(width: 30, height: 30)
                    if loading { ProgressView().controlSize(.mini).tint(.white) }
                    else { Image(systemName: mine && playback.isPlaying ? "pause.fill" : "play.fill").foregroundStyle(.white).font(.app(12)) }
                }
            }
            .buttonStyle(.plain)
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let frac = mine && playback.duration > 0 ? playback.position / playback.duration : 0
                VStack(alignment: .leading, spacing: 3) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.quaternary).frame(height: 4)
                            Capsule().fill(tint).frame(width: g.size.width * frac, height: 4)
                        }
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { loc in if mine { playback.seek(to: loc.x / g.size.width) } }
                    }
                    .frame(height: 10)
                    HStack {
                        Text(mine ? "\(fmt(playback.position)) / \(fmt(playback.duration))" : "Voice message")
                            .font(.app(10)).foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        Button { playback.cycleRate() } label: {
                            Text(playback.rate == 1 ? "1×" : (playback.rate == 1.5 ? "1.5×" : "2×"))
                                .font(.app(10, weight: .semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                        .buttonStyle(.plain).help("Playback speed")
                    }
                }
            }
        }
        .frame(width: 220)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func fmt(_ t: TimeInterval) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }

    private func play() {
        if playback.currentID == attachment.id, let p = attachment.localPath {
            playback.toggle(id: attachment.id, url: URL(fileURLWithPath: p)); return
        }
        guard !loading else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let r = try await model.core.call("attachment.open", ["attachment_id": attachment.id]) as? [String: Any]
                if let p = r?["path"] as? String { playback.toggle(id: attachment.id, url: URL(fileURLWithPath: p)) }
            } catch {
                model.notice = "Couldn't load the voice message: \(error.localizedDescription)"
                AppLog.write("voice note: attachment=\(attachment.id) download failed: \(error.localizedDescription)")
            }
        }
    }
}

/// Video plays in its own small window-sheet; the player (and its memory) goes away when you close it.
struct VideoPlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    var body: some View {
        VStack(spacing: 0) {
            if let player { VideoPlayer(player: player).snooped(20, keepsState: true) } else { ProgressView() }
            HStack {
                Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).snooped(9)
                Spacer()
                Button("Open in QuickTime") { NSWorkspace.shared.open(url) }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { let p = AVPlayer(url: url); player = p; p.play() }
        .onDisappear { player?.pause(); player = nil }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

// MARK: - Inline video (one at a time; the player exists only while a video is playing)

@MainActor
@Observable
final class VideoPlayback {
    static let shared = VideoPlayback()
    private(set) var currentID: Int64?
    private(set) var player: AVPlayer?

    func play(id: Int64, url: URL) {
        stop()
        AudioPlayback.shared.stop()
        let p = AVPlayer(url: url)
        player = p
        currentID = id
        p.play()
    }

    func stop() {
        player?.pause()
        player = nil
        currentID = nil
    }
}

/// AVKit's player view with the playback-speed menu (1×, 1.5×, 2×).
struct InlinePlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.speeds = [AVPlaybackSpeed(rate: 1, localizedName: "1×"),
                    AVPlaybackSpeed(rate: 1.5, localizedName: "1.5×"),
                    AVPlaybackSpeed(rate: 2, localizedName: "2×")]
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}

struct InlineVideoView: View {
    @Environment(AppModel.self) private var model
    let attachment: AttachmentRow
    @State private var playback = VideoPlayback.shared
    @State private var poster: NSImage?
    @State private var loading = false

    var body: some View {
        Group {
            if playback.currentID == attachment.id, let player = playback.player {
                InlinePlayerView(player: player)
                    .frame(width: 300, height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                ZStack {
                    if let poster {
                        Image(nsImage: poster).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Color.black.opacity(0.85))
                        Image(systemName: "film").font(.app(28)).foregroundStyle(.white.opacity(0.4))
                    }
                    if loading { ProgressView().tint(.white) }
                    else { Image(systemName: "play.circle.fill").font(.app(40)).foregroundStyle(.white.opacity(0.92)).shadow(radius: 4) }
                }
                .frame(width: 300, height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { start() }
            }
        }
        .onDisappear { if playback.currentID == attachment.id { playback.stop() } }
        .task(id: attachment.id) { poster = await loadPoster() }
    }

    private func loadPoster() async -> NSImage? {
        // The video itself gives a sharp picture; the small preview is for videos not downloaded yet.
        if let p = attachment.localPath, let img = await Thumbnails.shared.videoFrame(path: p, maxPixel: 600) { return img }
        if let t = attachment.thumbPath { return await Thumbnails.shared.thumbnail(path: t, maxPixel: 600) }
        return nil
    }

    private func start() {
        // Always ask the engine: it downloads if needed and fixes old files' extensions.
        guard !loading else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let r = try await model.core.call("attachment.open", ["attachment_id": attachment.id]) as? [String: Any]
                if let p = r?["path"] as? String {
                    if poster == nil { poster = await Thumbnails.shared.videoFrame(path: p, maxPixel: 600) }
                    playback.play(id: attachment.id, url: URL(fileURLWithPath: p))
                }
            } catch {
                model.notice = "Couldn't load the video: \(error.localizedDescription)"
                AppLog.write("video: attachment=\(attachment.id) download failed: \(error.localizedDescription)")
            }
        }
    }
}
