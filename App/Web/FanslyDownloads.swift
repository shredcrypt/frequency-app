import AppKit
import SwiftUI
import WebKit

/// Downloads Fansly videos you pick on your Bookmarks page or in your own vault. The page script (below) puts a select
/// circle and a ↓ button on each video tile; it already knows each video's file link from the data
/// Fansly loads for the page, so nothing extra is asked of Fansly. Files are fetched straight to disk
/// (no memory spike) into ~/Downloads/Fansly/ (one flat folder; the creator is in each file name), two at a time. A video that Fansly
/// only offers as a stream, or that is sharper as one (common in the vault), is saved with ffmpeg (Homebrew) if it's installed.
@MainActor
@Observable
final class FanslyDownloads {
    static let shared = FanslyDownloads()

    enum State: Equatable { case waiting, running, done, skipped, failed(String) }

    struct Job: Identifiable {
        let id: String          // Fansly media id
        let name: String
        let file: URL?          // direct video file (signed link)
        let stream: URL?        // HLS playlist, when there's no direct file
        let cookie: String?     // CloudFront cookies for the stream
        var state: State = .waiting
        var progress: Double = 0
        var saved: URL?
    }

    private(set) var jobs: [Job] = []
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var procs: [String: Process] = [:]
    @ObservationIgnored private var stoppedBecause: [String: String] = [:]
    @ObservationIgnored private var ticker: Timer?
    private let maxRunning = 2

    var active: Bool { jobs.contains { $0.state == .waiting || $0.state == .running } }
    var root: URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        return downloads.appendingPathComponent("Fansly", isDirectory: true)
    }

    // MARK: from the page

    func enqueue(_ body: [String: Any]) {
        let items = body["items"] as? [[String: Any]] ?? []
        let failed = body["failed"] as? [String] ?? []
        var added = 0
        for it in items {
            guard let id = Self.clean(it["id"] as? String ?? ""), !id.isEmpty,
                  !jobs.contains(where: { $0.id == id && ($0.state == .waiting || $0.state == .running) }) else { continue }
            let stream = Self.allowed(it["hls"] as? String)
            // Without ffmpeg the plain file is still there, just less sharp.
            let useStream = it["streamIsBetter"] as? Bool == true && stream != nil && Self.ffmpeg != nil
            let file = useStream ? nil : Self.allowed(it["url"] as? String)
            guard file != nil || stream != nil else {
                record(Job(id: id, name: id, file: nil, stream: nil, cookie: nil, state: .failed("No file link")))
                continue
            }
            var cookie: String?
            if let c = it["cookies"] as? [String: String] {
                let parts = ["CloudFront-Key-Pair-Id", "CloudFront-Policy", "CloudFront-Signature"].compactMap { k in
                    c[k].flatMap { v in v.allSatisfy { $0.isLetter || $0.isNumber || "-_~=.".contains($0) } ? "\(k)=\(v)" : nil }
                }
                if parts.count == 3 { cookie = parts.joined(separator: "; ") }
            }
            let ext = (file?.pathExtension.lowercased()).flatMap { ["mp4", "mov", "m4v", "webm"].contains($0) ? $0 : nil } ?? "mp4"
            let base = Self.clean(it["name"] as? String ?? "") ?? id
            record(Job(id: id, name: base + "." + ext, file: file, stream: stream, cookie: cookie))
            added += 1
        }
        for raw in failed {
            guard let id = Self.clean(raw), !jobs.contains(where: { $0.id == id }) else { continue }
            record(Job(id: id, name: id, file: nil, stream: nil, cookie: nil,
                       state: .failed("Fansly didn't give a link — scroll to it or reload, then try again")))
        }
        if added > 0 { pump() }
    }

    private func record(_ j: Job) {
        jobs.removeAll { $0.id == j.id && $0.state != .running }
        jobs.append(j)
    }

    /// Only https links on Fansly's own servers are fetched; anything else the page hands over is ignored.
    nonisolated static func allowed(_ s: String?) -> URL? {
        guard let s, let u = URL(string: s), u.scheme == "https", let h = u.host?.lowercased() else { return nil }
        let ok = h == "fansly.com" || h.hasSuffix(".fansly.com") || h.hasSuffix(".fanslycdn.com")
        if !ok { NSLog("Frequency: Fansly download refused host %@", h) }
        return ok ? u : nil
    }

    /// File/folder-safe: letters, digits, - _ . only, no leading dots, 120 chars max.
    nonisolated static func clean(_ s: String) -> String? {
        let t = String(s.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "_" }.prefix(120))
        let trimmed = t.drop { $0 == "." }
        return trimmed.isEmpty ? nil : String(trimmed)
    }

    // MARK: running

    private func pump() {
        while jobs.filter({ $0.state == .running }).count < maxRunning, let i = jobs.firstIndex(where: { $0.state == .waiting }) {
            start(i)
        }
        if active && ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                Task { @MainActor in FanslyDownloads.shared.tick() }
            }
        } else if !active {
            ticker?.invalidate(); ticker = nil
        }
    }

    private func tick() {
        for (id, t) in tasks {
            if let i = jobs.firstIndex(where: { $0.id == id }) { jobs[i].progress = t.progress.fractionCompleted }
        }
        if !active { ticker?.invalidate(); ticker = nil }
    }

    private func destination(_ j: Job) -> URL {
        root.appendingPathComponent(j.name)
    }

    private func start(_ i: Int) {
        let j = jobs[i]
        let dest = destination(j)
        if FileManager.default.fileExists(atPath: dest.path) {
            jobs[i].state = .skipped; jobs[i].saved = dest
            return
        }
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        jobs[i].state = .running
        if let file = j.file {
            var req = URLRequest(url: file)
            req.setValue("https://fansly.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://fansly.com", forHTTPHeaderField: "Origin")
            req.setValue(SafariIdentity.userAgent, forHTTPHeaderField: "User-Agent")
            let id = j.id
            let task = URLSession.shared.downloadTask(with: req) { tmp, resp, err in
                // Runs off the main thread; the temp file is gone once this returns, so move it now.
                var result: State = .done
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if let err { result = (err as NSError).code == NSURLErrorCancelled ? .failed("Cancelled") : .failed(err.localizedDescription) }
                else if code == 403 || code == 401 { result = .failed("Link expired — reload the page and try again") }
                else if !(200..<300).contains(code) { result = .failed("Fansly said \(code)") }
                else if let tmp {
                    do { try FileManager.default.moveItem(at: tmp, to: dest) } catch { result = .failed(error.localizedDescription) }
                } else {
                    result = .failed("No file received")
                }
                Task { @MainActor in FanslyDownloads.shared.finish(id, result, dest) }
            }
            tasks[id] = task
            task.resume()
        } else if let stream = j.stream {
            saveStream(j, stream, dest)
        }
    }

    nonisolated static let ffmpeg: String? = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }

    /// Stream-only videos: ffmpeg copies the stream into an .mp4 (no re-encoding, so it's quick and light).
    private func saveStream(_ j: Job, _ url: URL, _ dest: URL) {
        guard let ff = Self.ffmpeg else {
            finish(j.id, .failed("This one is a stream; install ffmpeg (brew install ffmpeg) to save it"), dest)
            return
        }
        let part = dest.deletingPathExtension().appendingPathExtension("part.mp4")
        try? FileManager.default.removeItem(at: part)
        var headers = "Referer: https://fansly.com/\r\nOrigin: https://fansly.com\r\n"
        if let c = j.cookie { headers += "Cookie: \(c)\r\n" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ff)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-user_agent", SafariIdentity.userAgent,
                       "-headers", headers, "-i", url.absoluteString, "-c", "copy", "-movflags", "+faststart", part.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        let id = j.id
        p.terminationHandler = { proc in
            let errData = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            let msg = String(data: errData, encoding: .utf8) ?? ""
            var result: State = .done
            if proc.terminationStatus != 0 {
                try? FileManager.default.removeItem(at: part)
                result = proc.terminationReason == .uncaughtSignal ? .failed("Cancelled")
                    : .failed(msg.contains("403") ? "Link expired — reload the page and try again" : "ffmpeg couldn't save it")
                NSLog("Frequency: Fansly stream save failed: %@", String(msg.suffix(400)))
            } else {
                do { try FileManager.default.moveItem(at: part, to: dest) } catch { result = .failed(error.localizedDescription) }
            }
            Task { @MainActor in FanslyDownloads.shared.finish(id, result, dest) }
        }
        do { try p.run(); procs[id] = p } catch { finish(id, .failed(error.localizedDescription), dest) }
    }

    private func finish(_ id: String, _ outcome: State, _ dest: URL) {
        let why = stoppedBecause.removeValue(forKey: id)
        var result = outcome
        if let why, case .failed = outcome { result = .failed(why) } // ffmpeg reports a stop as an error of its own
        tasks[id] = nil
        procs[id] = nil
        if case .failed(let why) = result { AppLog.write("fansly download \(id) FAILED: \(why)") } else { AppLog.write("fansly download \(id) saved") }
        if let i = jobs.firstIndex(where: { $0.id == id }) {
            jobs[i].state = result
            jobs[i].progress = result == .done ? 1 : jobs[i].progress
            if result == .done { jobs[i].saved = dest }
        }
        pump()
        if !active {
            let done = jobs.filter { $0.state == .done }.count
            let bad = jobs.filter { if case .failed = $0.state { return true } else { return false } }.count
            if done + bad > 0 && !NSApp.isActive {
                Notifier.shared.postSimple(title: "Fansly downloads finished",
                                           body: "\(done) saved" + (bad > 0 ? ", \(bad) failed" : ""), tag: "fansly-dl",
                                           work: false, network: "fansly")
            }
        }
    }

    func cancelAll(_ why: String = "Cancelled") {
        for id in Array(tasks.keys) + Array(procs.keys) { stoppedBecause[id] = why }
        for t in tasks.values { t.cancel() }
        for p in procs.values where p.isRunning { p.terminate() }
        for i in jobs.indices where jobs[i].state == .waiting { jobs[i].state = .failed(why) }
    }

    func clearFinished() { jobs.removeAll { $0.state != .waiting && $0.state != .running } }

    func showInFinder() {
        let saved = jobs.compactMap(\.saved).filter { FileManager.default.fileExists(atPath: $0.path) }
        let rootDir = root
        DispatchQueue.main.async {
            if saved.isEmpty {
                try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
                NSWorkspace.shared.open(rootDir)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(saved)
            }
        }
    }

    // MARK: page script

    static var pageJS: String { FanslyPage.js }

}

/// Bottom-left of a Fansly profile: what's downloading, with Show in Finder.
struct FanslyDownloadsOverlay: View {
    @State private var dl = FanslyDownloads.shared

    var body: some View {
        if !dl.jobs.isEmpty {
            let running = dl.jobs.filter { $0.state == .running || $0.state == .waiting }
            let done = dl.jobs.filter { $0.state == .done || $0.state == .skipped }.count
            let failed = dl.jobs.filter { if case .failed = $0.state { return true } else { return false } }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: running.isEmpty ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                        .foregroundStyle(running.isEmpty ? .green : .blue)
                    Text(running.isEmpty ? "\(done) saved" + (failed.isEmpty ? "" : ", \(failed.count) failed")
                                         : "Downloading \(running.count) · \(done) saved")
                        .font(.app(12, weight: .semibold))
                    Spacer(minLength: 6)
                    Button("Show") { dl.showInFinder() }.controlSize(.small)
                    if running.isEmpty {
                        Button { dl.clearFinished() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss")
                    } else {
                        Button("Stop") { dl.cancelAll() }.controlSize(.small)
                    }
                }
                ForEach(running.prefix(3)) { j in
                    HStack(spacing: 6) {
                        Text(j.name).font(.app(10)).lineLimit(1).truncationMode(.middle).frame(width: 170, alignment: .leading)
                        if j.state == .running && j.file != nil { ProgressView(value: j.progress).frame(width: 80) }
                        else if j.state == .running { ProgressView().controlSize(.mini) }
                        else { Text("waiting").font(.app(10)).foregroundStyle(.secondary) }
                    }
                }
                ForEach(failed.prefix(2)) { j in
                    if case .failed(let why) = j.state {
                        Text("\(j.name): \(why)").font(.app(10)).foregroundStyle(.orange).lineLimit(2)
                    }
                }
            }
            .padding(10)
            .frame(width: 300, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(14)
        }
    }
}
