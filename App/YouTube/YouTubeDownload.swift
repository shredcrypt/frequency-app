import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Downloads a YouTube video or its audio with yt-dlp, inside Frequency.
/// Everything runs on this Mac: yt-dlp and ffmpeg do the work, nothing goes through a server.
@MainActor
@Observable
final class YouTubeDownloader {
    enum Format: String, CaseIterable, Identifiable {
        case video1080, video720, videoBest, mp3, m4a, opus
        var id: String { rawValue }
        var label: String {
            switch self {
            case .video1080: return "Video · MP4 up to 1080p (H.264)"
            case .video720: return "Video · MP4 up to 720p (smaller)"
            case .videoBest: return "Video · best MP4 available"
            case .mp3: return "Audio · MP3 (best quality)"
            case .m4a: return "Audio · M4A (AAC, plays everywhere)"
            case .opus: return "Audio · Opus (smallest)"
            }
        }
        var isAudio: Bool { self != .video1080 && self != .video720 && self != .videoBest }
        var ext: String {
            switch self {
            case .mp3: return "mp3"
            case .m4a: return "m4a"
            case .opus: return "opus"
            default: return "mp4"
            }
        }
    }

    var running = false
    var progress: Double? // nil while preparing/extracting
    var status = ""
    var failure: String?
    var savedPath: String?
    /// Set when the file finished but yt-dlp didn't tell us its name (very rare): the folder it's in.
    var savedFolder: String?
    /// A calm note under a finished download (e.g. YouTube only offered a lower quality).
    var note: String?

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var outBuffer = ""
    @ObservationIgnored private var errText = ""
    @ObservationIgnored private var destination: String?
    @ObservationIgnored private var lastFolder = ""
    @ObservationIgnored private var cancelled = false
    @ObservationIgnored private var finished = false

    static let ffmpegFolder: String? = {
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
            .first { FileManager.default.isExecutableFile(atPath: $0 + "/ffmpeg") }
    }()

    /// yt-dlp is not bundled; Homebrew's copy is what people normally have.
    static var binary: String? {
        let candidates = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp", "/usr/bin/yt-dlp",
                          NSHomeDirectory() + "/bin/yt-dlp"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start(url: String, format: Format, folder: URL) {
        guard !running else { return }
        failure = nil
        savedPath = nil
        savedFolder = nil
        note = nil
        progress = nil
        errText = ""
        outBuffer = ""
        destination = nil
        cancelled = false
        finished = false

        guard let address = Self.cleanURL(url) else {
            failure = "That doesn't look like a YouTube link. Paste a video address like youtube.com/watch?v=…"
            return
        }
        // A channel, search or playlist page has nothing to download; say so before yt-dlp's error.
        if let u = URL(string: address), let host = u.host?.lowercased(),
           host == "youtu.be" || host.hasSuffix("youtube.com") || host.hasSuffix("youtube-nocookie.com"),
           Self.videoID(from: u) == nil {
            failure = "Open a video first, then press Download. A channel, search or playlist page isn't a video."
            return
        }
        guard let binary = Self.binary else {
            failure = "yt-dlp isn't installed on this Mac.\n\nOpen Terminal and run:\nbrew install yt-dlp\n\nThen come back and press Download again."
            AppLog.write("youtube download: yt-dlp not found")
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            failure = "Couldn't use that folder: \(error.localizedDescription)"
            AppLog.write("youtube download: folder failed: \(error.localizedDescription)")
            return
        }
        lastFolder = folder.path

        var args = [
            address,
            "--no-playlist",
            "--newline",
            "--progress",
            "--no-quiet",
            "--no-mtime",
            "--print", "after_move:filepath",
            "-o", folder.appendingPathComponent("%(title).200B [%(id)s].%(ext)s").path,
        ]
        if let ff = Self.ffmpegFolder {
            args += ["--ffmpeg-location", ff]
        }
        switch format {
        case .video1080:
            args += ["-f", "bv*[vcodec^=avc1][height<=1080]+ba[acodec^=mp4a]/b[ext=mp4]/bv*[height<=1080]+ba/b",
                     "--merge-output-format", "mp4"]
        case .video720:
            args += ["-f", "bv*[vcodec^=avc1][height<=720]+ba[acodec^=mp4a]/b[ext=mp4]/bv*[height<=720]+ba/b",
                     "--merge-output-format", "mp4"]
        case .videoBest:
            args += ["-f", "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4]/bv*+ba/b",
                     "--merge-output-format", "mp4"]
        case .mp3:
            args += ["-x", "--audio-format", "mp3", "--audio-quality", "0"]
        case .m4a:
            args += ["-x", "--audio-format", "m4a", "--audio-quality", "0"]
        case .opus:
            args += ["-x", "--audio-format", "opus", "--audio-quality", "0"]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = args
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err

        out.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            guard !d.isEmpty else {
                fh.readabilityHandler = nil
                return
            }
            let s = String(decoding: d, as: UTF8.self)
            Task { @MainActor in self?.consume(s) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            guard !d.isEmpty else {
                fh.readabilityHandler = nil
                return
            }
            let s = String(decoding: d, as: UTF8.self)
            Task { @MainActor in
                guard let self else { return }
                self.errText = String((self.errText + s).suffix(6000))
                self.noteProgress(from: s)
            }
        }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                // The last lines (including the final file path) can still be in the pipe when the
                // process exits. Give the readers a moment, then finish with everything collected.
                try? await Task.sleep(for: .milliseconds(200))
                self?.finish(code: proc.terminationStatus)
            }
        }

        process = p
        running = true
        status = "Getting the video…"
        AppLog.write("youtube download: start \(format.rawValue) \(URL(string: address)?.host ?? "?")")
        do {
            try p.run()
        } catch {
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            running = false
            process = nil
            failure = "Couldn't start yt-dlp: \(error.localizedDescription)"
            AppLog.write("youtube download: could not start: \(error.localizedDescription)")
        }
    }

    func cancel() {
        guard running, let p = process else { return }
        status = "Stopping…"
        cancelled = true
        p.terminate()
        AppLog.write("youtube download: stopping (you pressed Stop)")
    }

    private func consume(_ chunk: String) {
        outBuffer += chunk
        // Lines, plus anything yt-dlp prints without a newline (progress bars with --newline still line up).
        while let i = outBuffer.firstIndex(of: "\n") {
            let line = String(outBuffer[..<i]).trimmingCharacters(in: .whitespaces)
            outBuffer.removeSubrange(...i)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("/") || line.hasPrefix("~") {
                destination = line
            }
            noteProgress(from: line)
        }
        if outBuffer.count > 4000 { outBuffer = String(outBuffer.suffix(2000)) }
    }

    private func noteProgress(from text: String) {
        if let r = text.range(of: #"\[download\]\s+([0-9]+(?:\.[0-9]+)?)%"#, options: .regularExpression) {
            let digits = text[r].filter { $0.isNumber || $0 == "." }
            if let v = Double(digits) { progress = min(max(v / 100, 0), 1) }
            status = "Downloading…"
        } else if text.contains("[Merger]") || text.contains("[ExtractAudio]") || text.contains("[Fixup") || text.contains("Destination:") {
            progress = nil
            status = text.contains("[ExtractAudio]") ? "Converting the audio…" : "Putting the file together…"
        } else if text.contains("[youtube]") && text.contains("Downloading") {
            status = "Getting the video…"
        }
        if let r = text.range(of: #"(?:Destination|Merging formats into): ?"?(.+?)"?$"#, options: .regularExpression) {
            var p = String(text[r])
            for prefix in ["Destination: ", "Merging formats into: "] {
                if p.hasPrefix(prefix) { p = String(p.dropFirst(prefix.count)) }
            }
            // Last one wins: a video+audio download names the intermediate files first, then the
            // merged file. The final "--print after_move:filepath" line is the answer.
            destination = p.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        }
    }

    private func finish(code: Int32) {
        guard !finished else { return }
        finished = true
        running = false
        progress = nil

        // Collect whatever the readers hadn't delivered yet, then close the pipes.
        if let p = process {
            if let outPipe = p.standardOutput as? Pipe {
                let fh = outPipe.fileHandleForReading
                fh.readabilityHandler = nil
                // After Stop nothing more is needed, and a helper that is still closing could hold the pipe open.
                if !cancelled, let rest = try? fh.readToEnd(), !rest.isEmpty {
                    consume(String(decoding: rest, as: UTF8.self))
                }
            }
            if let errPipe = p.standardError as? Pipe {
                let fh = errPipe.fileHandleForReading
                fh.readabilityHandler = nil
                if !cancelled, let rest = try? fh.readToEnd(), !rest.isEmpty {
                    errText = String((errText + String(decoding: rest, as: UTF8.self)).suffix(6000))
                }
            }
            // Never set p.standardOutput/standardError here: a Process that has run throws "task already launched",
            // and that skipped cleanup crashes the whole app at the next mouse move. Letting go of `process` closes them.
        }
        if !outBuffer.isEmpty { consume("\n") }
        process = nil

        if cancelled {
            status = "Stopped"
            failure = nil
            savedPath = nil
            savedFolder = nil
            AppLog.write("youtube download: stopped")
            return
        }
        if code == 0 {
            status = "Done"
            if let d = destination, FileManager.default.fileExists(atPath: d) {
                savedPath = d
                savedFolder = nil
            } else {
                savedPath = nil
                savedFolder = lastFolder
            }
            // YouTube's JavaScript challenge can fail (yt-dlp must run the player's own code). Then
            // YouTube only offers low-quality streams, even though the download "worked".
            let err = errText.lowercased()
            if err.contains("n challenge solving failed") || err.contains("some formats may be missing") {
                note = "The download finished, but YouTube only offered a lower quality than you picked. If this Mac's yt-dlp is older than 2026.11.23, run: brew upgrade yt-dlp. If it is already current, this video may not offer a higher format."
                AppLog.write("youtube download: note — quality may be lower; check yt-dlp version and offered formats")
            }
            AppLog.write("youtube download: done" + (savedPath.map { " file=\(($0 as NSString).lastPathComponent)" } ?? " (path not reported)"))
        } else {
            let tail = errText.split(separator: "\n").suffix(6).joined(separator: "\n")
            let detail = tail.isEmpty ? "yt-dlp stopped (exit \(code))." : tail
            failure = "The download didn't finish.\n\n\(detail)"
            status = ""
            AppLog.write("youtube download: failed exit=\(code) \(tail.replacingOccurrences(of: "\n", with: " | "))")
        }
    }

    /// Accepts a full URL or a bare video id, and rejects anything that isn't http(s).
    static func cleanURL(_ text: String) -> String? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil {
            return "https://www.youtube.com/watch?v=" + s
        }
        let withScheme = s.contains("://") ? s : "https://" + s
        guard let u = URL(string: withScheme), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = u.host, !host.isEmpty else { return nil }
        return u.absoluteString
    }

    /// The 11-character video id in a YouTube watch / shorts / live / youtu.be link, if there is one.
    static func videoID(from u: URL) -> String? {
        let host = (u.host ?? "").lowercased()
        let parts = u.path.split(separator: "/").map(String.init)
        func valid(_ s: String) -> String? {
            s.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil ? s : nil
        }
        if host == "youtu.be" { return parts.first.flatMap(valid) }
        guard host.hasSuffix("youtube.com") || host.hasSuffix("youtube-nocookie.com") else { return nil }
        if let v = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value,
           let id = valid(v) { return id }
        if parts.count >= 2, ["shorts", "live", "embed", "v"].contains(parts[0]) { return valid(parts[1]) }
        return nil
    }
}

struct YouTubeDownloadSheet: View {
    @Environment(\.dismiss) private var dismiss
    let initialURL: String

    @State private var download = YouTubeDownloader()
    @State private var url = ""
    @State private var format: YouTubeDownloader.Format = .video1080
    @State private var folder: URL = YouTubeDownloadSheet.defaultFolder
    @State private var showFolderPicker = false

    static var defaultFolder: URL {
        if let p = UserDefaults.standard.string(forKey: "yt.downloadFolder"), !p.isEmpty {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").font(.app(22)).foregroundStyle(Networks.color("youtube"))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Download").font(.app(16, weight: .semibold))
                    Text("Saves on this Mac with yt-dlp. Nothing is uploaded anywhere.")
                        .font(.app(11)).foregroundStyle(.secondary)
                }
                Spacer()
            }

            TextField("YouTube link", text: $url)
                .textFieldStyle(.roundedBorder)
                .disabled(download.running)

            Picker("Format", selection: $format) {
                Section("Video") {
                    ForEach([YouTubeDownloader.Format.video1080, .video720, .videoBest]) { f in Text(f.label).tag(f) }
                }
                Section("Audio") {
                    ForEach([YouTubeDownloader.Format.mp3, .m4a, .opus]) { f in Text(f.label).tag(f) }
                }
            }
            .disabled(download.running)

            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(folder.path).font(.app(12)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") { showFolderPicker = true }.disabled(download.running)
                Button("Show in Finder") { revealURL(folder) }
            }

            if download.running {
                if let p = download.progress {
                    ProgressView(value: p) { Text(download.status).font(.app(11)) }
                        .progressViewStyle(.linear)
                } else {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(download.status).font(.app(11)).foregroundStyle(.secondary) }
                }
            } else if let f = download.failure {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Download didn't finish", systemImage: "exclamationmark.triangle.fill")
                        .font(.app(12, weight: .semibold)).foregroundStyle(.orange)
                    Text(f).font(.app(11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Text("You can copy the message above. The same details are in the log.")
                        .font(.app(10)).foregroundStyle(.tertiary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if let p = download.savedPath {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Saved \((p as NSString).lastPathComponent)").font(.app(12)).lineLimit(2)
                        Spacer()
                        Button("Show") { revealURL(URL(fileURLWithPath: p), fallback: folder) }
                    }
                    if let note = download.note {
                        Text(note).font(.app(11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if let f = download.savedFolder {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Download finished. It's in \(f)").font(.app(12)).lineLimit(2)
                        Spacer()
                        Button("Show") { revealURL(URL(fileURLWithPath: f, isDirectory: true), fallback: folder) }
                    }
                    if let note = download.note {
                        Text(note).font(.app(11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if download.status == "Stopped" {
                Text("Stopped. The download is not finished.")
                    .font(.app(11)).foregroundStyle(.secondary)
            } else if YouTubeDownloader.binary == nil {
                Text("yt-dlp isn't installed. In Terminal: brew install yt-dlp")
                    .font(.app(11)).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                if download.running {
                    Button("Stop", role: .destructive) { download.cancel() }
                } else {
                    Button("Close") { dismiss() }
                    Button(download.savedPath == nil ? "Download" : "Download Again") { begin() }
                        .buttonStyle(.borderedProminent)
                        .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(18)
        .frame(width: 560)
        .interactiveDismissDisabled(download.running) // ⌘W/Esc while it runs would orphan yt-dlp
        .onAppear { if url.isEmpty { url = initialURL } }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let u = urls.first {
                    folder = u
                    UserDefaults.standard.set(u.path, forKey: "yt.downloadFolder")
                }
            case .failure(let e):
                AppLog.write("youtube download: folder picker failed: \(e.localizedDescription)")
            }
        }
    }

    private func begin() {
        UserDefaults.standard.set(folder.path, forKey: "yt.downloadFolder")
        download.start(url: url, format: format, folder: folder)
    }

    private func revealURL(_ target: URL, fallback: URL? = nil) {
        let resolved = FileManager.default.fileExists(atPath: target.path) ? target : fallback
        guard let resolved else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.activateFileViewerSelecting([resolved])
        }
    }
}
