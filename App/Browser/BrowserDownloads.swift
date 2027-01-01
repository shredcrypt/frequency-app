import AppKit
import Foundation
import Observation
import SwiftUI
import WebKit

/// What one saved file is doing. Kept small so a download never loads the file into memory.
enum BrowserDownloadState: String {
    case downloading
    case done
    case failed
    case stopped
}

struct BrowserDownloadItem: Identifiable {
    let id: UUID
    var name: String
    var received: Int64 = 0
    var expected: Int64 = 0
    var state: BrowserDownloadState = .downloading
    var detail: String?
    var destination: URL?

    var text: String {
        switch state {
        case .downloading:
            if expected > 0 {
                let percent = Int(min(100, (Double(received) / Double(expected) * 100).rounded()))
                return "Downloading \(name)… \(percent)%"
            }
            return "Downloading \(name)…"
        case .done:
            return "Saved \(name) in Downloads."
        case .failed:
            return "\(name) didn't download. \(detail ?? "Press Download on the page again.")"
        case .stopped:
            return "Stopped downloading \(name)."
        }
    }

    var symbol: String {
        switch state {
        case .downloading: return "arrow.down.circle"
        case .done: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        case .stopped: return "xmark.circle"
        }
    }
}

/// WebKit hands downloads to its navigation delegate. One place owns them, writes them straight to
/// Downloads, and says plainly when one fails — no page ever has to show a blank card.
@MainActor
@Observable
final class BrowserDownloads: NSObject, WKDownloadDelegate {
    static let shared = BrowserDownloads()

    /// Newest first. The browser page shows only the newest one at a time.
    private(set) var items: [BrowserDownloadItem] = []

    private(set) var justFinished = false

    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var tick: Task<Void, Never>?
    private var active: [UUID: WKDownload] = [:]
    private var ids: [ObjectIdentifier: UUID] = [:]
    /// Downloads something else runs: how to stop each one.
    @ObservationIgnored private var stoppers: [UUID: (UUID) -> Void] = [:]

    private override init() {
        super.init()
        loadFinished()
    }

    /// Called when a page asks WebKit to save a file. Keeping the download objects is required;
    /// WebKit cancels one if its delegate goes away.
    func take(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        guard ids[key] == nil else { return }
        let id = UUID()
        let item = BrowserDownloadItem(id: id, name: "Download")
        items.insert(item, at: 0)
        active[id] = download
        ids[key] = id
        download.delegate = self
        watchProgress()
        AppLog.write("browser download: a page asked to save a file")
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard let id = ids[ObjectIdentifier(download)] else {
            completionHandler(nil)
            return
        }
        let safe = Self.sanitizedFilename(suggestedFilename)
        update(id) { $0.name = safe }

        do {
            let dir = try Self.downloadDirectory()
            let file = Self.availableFile(named: safe, in: dir)
            update(id) { $0.destination = file }
            AppLog.write("browser download: saving a file")
            completionHandler(file)
        } catch {
            let plain = "Couldn't make a folder for downloads. Check that your Downloads folder is available."
            fail(id, plain)
            AppLog.write("browser download: folder failed \(error.localizedDescription)")
            completionHandler(nil)
        }
    }

    /// WebKit never calls back with progress (WKDownloadDelegate has no such method); the numbers are
    /// only on `WKDownload.progress`. Read them while something is downloading, and only then.
    private func watchProgress() {
        guard watcher == nil else { return }
        watcher = Task { @MainActor [weak self] in
            while let self, self.activeCount > 0 {
                for (id, download) in self.active { self.readProgress(id, download.progress) }
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.watcher = nil
        }
    }

    private func readProgress(_ id: UUID, _ progress: Progress) {
        guard let item = items.first(where: { $0.id == id }), item.state == .downloading else { return }
        var new = item
        new.received = max(0, progress.completedUnitCount)
        new.expected = max(0, progress.totalUnitCount)
        // Only when the shown percent changes, so an open Downloads menu isn't rebuilt all the time.
        guard new.text != item.text else { return }
        update(id) { $0 = new }
    }

    /// What the ring on the Downloads button shows.
    var ring: BrowserDownloadRing.Phase {
        let running = items.filter { $0.state == .downloading }
        if !running.isEmpty {
            let sized = running.filter { $0.expected > 0 }
            guard !sized.isEmpty else { return .waiting }
            let got = sized.reduce(0.0) { $0 + Double($1.received) }
            let all = sized.reduce(0.0) { $0 + Double($1.expected) }
            return .moving(min(1, got / all))
        }
        if items.first?.state == .failed { return .failed }
        return justFinished ? .done : .idle
    }

    /// A small file can be saved before anyone sees the ring move, so the tick stays for a moment.
    private func showTick() {
        justFinished = true
        tick?.cancel()
        tick = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.justFinished = false
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let id = ids[ObjectIdentifier(download)] else { return }
        releaseDownload(download, id: id)
        update(id) { $0.state = .done }
        showTick()
        rememberFinished()
        AppLog.write("browser download: finished")
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let id = ids[ObjectIdentifier(download)] else { return }
        releaseDownload(download, id: id)
        // Stopping a download or a folder-setup failure already set the final state.
        let current = items.first(where: { $0.id == id })?.state
        if current == .stopped || current == .failed { return }
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled {
            update(id) { $0.state = .stopped }
            return
        }
        fail(id, "Press Download on the page again.")
        AppLog.write("browser download: failed \(error.localizedDescription)")
    }

    func stop(_ id: UUID) {
        if let stopper = stoppers.removeValue(forKey: id) {
            update(id) { $0.state = .stopped }
            stopper(id)
            AppLog.write("browser download: stopped")
            return
        }
        guard items.first(where: { $0.id == id })?.state == .downloading,
              let download = active[id] else { return }
        update(id) { $0.state = .stopped }
        releaseDownload(download, id: id)
        download.cancel { _ in
            _ = download
        }
        AppLog.write("browser download: stopped")
    }

    func dismiss(_ id: UUID) { items.removeAll { $0.id == id } }

    func reveal(_ id: UUID) {
        guard let path = existingFile(for: id) else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.activateFileViewerSelecting([path])
        }
    }

    /// Opens the saved file. The row stays in the list.
    func openFile(_ id: UUID) {
        guard let path = existingFile(for: id) else { return }
        DispatchQueue.main.async { [weak self] in
            if NSWorkspace.shared.open(path) {
                AppLog.write("browser download: opened a saved file")
            } else {
                Task { @MainActor [weak self] in
                    self?.fail(id, "The file could not be opened.")
                    AppLog.write("browser download: a saved file could not be opened")
                }
            }
        }
    }

    private func releaseDownload(_ download: WKDownload, id: UUID) {
        ids.removeValue(forKey: ObjectIdentifier(download))
        download.delegate = nil
        DispatchQueue.main.async { [weak self] in
            // Keep `download` alive until WebKit's delegate call frame and autorelease pool unwind.
            _ = download
            Task { @MainActor [weak self] in
                if self?.active[id] === download {
                    self?.active.removeValue(forKey: id)
                }
            }
        }
    }

    private func existingFile(for id: UUID) -> URL? {
        guard let path = items.first(where: { $0.id == id })?.destination else { return nil }
        guard FileManager.default.fileExists(atPath: path.path) else {
            fail(id, "The file is no longer on disk.")
            rememberFinished()
            AppLog.write("browser download: saved file missing on disk")
            return nil
        }
        return path
    }

    nonisolated static func sanitizedFilename(_ suggestedFilename: String) -> String {
        let clean = suggestedFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (clean as NSString).lastPathComponent
        return name.isEmpty || name == "." || name == ".." || name == "/" ? "download" : name
    }

    /// A file fetched through the DNS rescue path already exists on disk. Show the same banner as
    /// a WebKit download so the person can reveal it immediately.
    func noteSavedExternally(_ file: URL, name: String) {
        let item = BrowserDownloadItem(id: UUID(), name: name, state: .done, destination: file)
        items.insert(item, at: 0)
        showTick()
        rememberFinished()
    }

    /// A file something else in Frequency fetches (InstagramSave). It shows here like any other download;
    /// `stop` is called when the person presses Stop.
    func begin(name: String, stop: @escaping (UUID) -> Void) -> UUID {
        let item = BrowserDownloadItem(id: UUID(), name: name)
        items.insert(item, at: 0)
        stoppers[item.id] = stop
        return item.id
    }

    func progress(_ id: UUID, received: Int64, expected: Int64) {
        guard let item = items.first(where: { $0.id == id }), item.state == .downloading else { return }
        var new = item
        new.received = received
        new.expected = expected
        if new.text != item.text { update(id) { $0 = new } }
    }

    func finish(_ id: UUID, file: URL) {
        stoppers[id] = nil
        update(id) { $0.name = file.lastPathComponent; $0.destination = file; $0.state = .done }
        showTick()
        rememberFinished()
    }

    func fail(_ id: UUID, because why: String) {
        stoppers[id] = nil
        fail(id, why)
    }

    var activeCount: Int { items.filter { $0.state == .downloading }.count }

    private static let finishedKey = "browser.downloads.finished"

    private func rememberFinished() {
        let rows: [[String: String]] = items.compactMap { item in
            guard item.state == .done, let path = item.destination?.path else { return nil }
            return ["name": item.name, "path": path]
        }
        UserDefaults.standard.set(rows, forKey: Self.finishedKey)
    }

    private func loadFinished() {
        guard let rows = UserDefaults.standard.array(forKey: Self.finishedKey) as? [[String: String]] else { return }
        // Only looking at a file in the real Downloads makes macOS ask for permission, so the test app skips those.
        let only = AppHome.isTestApp(AppHome.bundleID) ? AppHome.downloadsURL.path + "/" : ""
        for row in rows {
            guard let name = row["name"], let path = row["path"], only.isEmpty || path.hasPrefix(only),
                  FileManager.default.fileExists(atPath: path) else { continue }
            items.append(BrowserDownloadItem(id: UUID(), name: name, state: .done,
                                             destination: URL(fileURLWithPath: path)))
        }
    }

    static func downloadDirectory() throws -> URL {
        let dir = AppHome.downloadsURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fail(_ id: UUID, _ detail: String) {
        update(id) { $0.state = .failed; $0.detail = detail }
    }

    private func update(_ id: UUID, _ change: (inout BrowserDownloadItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    static func availableFile(named name: String, in dir: URL) -> URL {
        let file = dir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return file }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for n in 2...999 {
            let leaf = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = dir.appendingPathComponent(leaf)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent(UUID().uuidString)
    }
}

/// The Downloads control. Click a finished file to open it. Show in Finder leaves the row in place.
struct BrowserDownloadsMenu: View {
    /// The word next to the button, for toolbars that use words.
    var titled = false
    @State private var downloads = BrowserDownloads.shared

    var body: some View {
        Menu {
            if downloads.items.isEmpty {
                Text("No downloads yet")
            } else {
                ForEach(downloads.items) { item in
                    if item.state == .done {
                        Button { downloads.openFile(item.id) } label: {
                            Label(item.name, systemImage: "doc")
                        }
                        Button("Show in Finder") { downloads.reveal(item.id) }
                    } else {
                        Text(item.text)
                        if item.state == .downloading {
                            Button("Stop") { downloads.stop(item.id) }
                        }
                        if item.state == .failed || item.state == .stopped {
                            Button("OK") { downloads.dismiss(item.id) }
                        }
                    }
                    Divider()
                }
            }
        } label: {
            HStack(spacing: 5) {
                BrowserDownloadRing(phase: downloads.ring)
                if titled { Text("Downloads") }
            }
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(summary)
        .accessibilityLabel(summary)
    }

    private var summary: String {
        switch downloads.ring {
        case .idle: return "Downloads"
        case .waiting, .moving:
            let running = downloads.items.filter { $0.state == .downloading }
            return running.count == 1 ? running[0].text : "Downloading \(running.count) files…"
        case .done, .failed: return downloads.items.first?.text ?? "Downloads"
        }
    }
}

/// The arrow in a circle. While a file downloads, the circle's edge fills up; a file whose size the
/// site doesn't tell gets a piece of the edge going round instead.
struct BrowserDownloadRing: View {
    enum Phase: Equatable { case idle, waiting, moving(Double), done, failed }
    let phase: Phase

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(phase == .idle ? 0.75 : 0.18), lineWidth: phase == .idle ? 1.2 : 2.5)
            switch phase {
            case .idle:
                EmptyView()
            case .waiting:
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { time in
                    edge(0.28, .accentColor)
                        .rotationEffect(.degrees(time.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 1.2) / 1.2 * 360))
                }
            case .moving(let part):
                // Never fully empty: the start must be visible at 0%.
                edge(max(0.04, part), .accentColor).animation(.linear(duration: 0.2), value: part)
            case .done:
                edge(1, .green)
            case .failed:
                edge(1, .orange)
            }
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(tint)
        }
        .frame(width: phase == .idle ? 15 : 18, height: phase == .idle ? 15 : 18)
        .frame(width: 22, height: 22)
    }

    private func edge(_ part: Double, _ color: Color) -> some View {
        Circle().trim(from: 0, to: part)
            .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }

    private var symbol: String {
        switch phase {
        case .done: return "checkmark"
        case .failed: return "exclamationmark"
        default: return "arrow.down"
        }
    }

    private var tint: Color {
        switch phase {
        case .idle: return .primary.opacity(0.85)
        case .waiting, .moving: return .accentColor
        case .done: return .green
        case .failed: return .orange
        }
    }
}
