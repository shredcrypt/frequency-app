import AppKit
import AVFoundation
import Observation
import UniformTypeIdentifiers

/// One video in the Shrink window.
@MainActor
@Observable
final class ShrinkItem: Identifiable {
    /// What a finished copy was made with, so changing Flip or the size makes the row ready again.
    struct Choice: Equatable { var size: ShrinkSize; var flip: Bool }
    struct Result { let url: URL; let bytes: Int64; let choice: Choice }
    enum Stage: Equatable { case reading, ready, working(Double), failed(String) }

    let id = UUID()
    /// The video as it came in. Never changed, moved or deleted.
    let original: URL
    /// Set when this came from a message box: the small copy takes the original's place there.
    let chat: Int64?
    var name: String { original.lastPathComponent }
    var source: ShrinkSource?
    var thumbnail: NSImage?
    var flip = false { didSet { if flip != oldValue { forgetProblem() } } }
    var stage = Stage.reading
    var results: [Result] = []
    /// The small copy really is in the message box now.
    var inMessageBox = false

    init(_ url: URL, chat: Int64?) { original = url; self.chat = chat }

    /// A problem belongs to the size and flip it happened with. A file that can't be opened stays so.
    func forgetProblem() { if case .failed = stage, source != nil { stage = .ready } }
}

/// The list behind the Shrink window. It is emptied when the window closes (after the running video
/// finishes), so the feature costs no memory while it isn't being used.
@MainActor
@Observable
final class ShrinkModel {
    static let shared = ShrinkModel()

    private(set) var items: [ShrinkItem] = []
    private(set) var working = false
    var size = ShrinkSize(rawValue: UserDefaults.standard.string(forKey: "shrink.size") ?? "") ?? .whatsapp {
        didSet {
            UserDefaults.standard.set(size.rawValue, forKey: "shrink.size")
            for item in items { item.forgetProblem() }
        }
    }
    /// A file that isn't a video was dropped: one line, until the next thing is added.
    var dropProblem: String?

    private var task: Task<Void, Never>?
    /// Where small copies go. Always the same place. Changed only by the test app's own check.
    @ObservationIgnored var folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

    /// The test app's check shows the view in a window of its own.
    @ObservationIgnored var windowIsOpen: @MainActor () -> Bool = { ShrinkWindow.shared.isOpen }

    // MARK: what each row shows

    func choice(_ item: ShrinkItem) -> ShrinkItem.Choice { .init(size: size, flip: item.flip) }

    /// The finished copy for the size and flip chosen now, if it has been made.
    func result(_ item: ShrinkItem) -> ShrinkItem.Result? {
        let now = choice(item)
        return item.results.last { $0.choice == now }
    }

    func plan(_ item: ShrinkItem) -> ShrinkPlan? { item.source.map { ShrinkPlan.make($0, size: size) } }

    /// This size would hardly save anything, and there is no flip to do either.
    func alreadySmall(_ item: ShrinkItem) -> Bool {
        guard !item.flip, let source = item.source, let plan = plan(item) else { return false }
        return !plan.isWorthIt(for: source)
    }

    private func isWaiting(_ item: ShrinkItem) -> Bool {
        guard item.source != nil, result(item) == nil, !alreadySmall(item) else { return false }
        if case .working = item.stage { return false }
        return true
    }

    var waiting: [ShrinkItem] { items.filter(isWaiting) }

    // MARK: adding and removing

    nonisolated static func isVideo(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
        return type?.conforms(to: .movie) ?? false
    }

    func add(_ urls: [URL], chat: Int64? = nil) {
        dropProblem = nil
        let videos = urls.filter(Self.isVideo)
        if videos.count < urls.count {
            dropProblem = videos.isEmpty ? "That isn't a video." : "Some of those weren't videos, so they were left out."
            AppLog.write("shrink: \(urls.count - videos.count) of \(urls.count) added files weren't videos")
        }
        for url in videos where !items.contains(where: { $0.original == url && $0.chat == chat }) {
            let item = ShrinkItem(url, chat: chat)
            items.append(item)
            Task { await read(item) }
        }
    }

    private func read(_ item: ShrinkItem) async {
        do {
            let source = try await ShrinkEngine.inspect(item.original)
            item.source = source
            item.stage = .ready
            AppLog.write("shrink: added \(Int(source.width))x\(Int(source.height)) \(Int(source.seconds))s \(source.bytes / 1000) KB")
        } catch {
            fail(item, error)
        }
        item.thumbnail = await Self.thumbnail(item.original)
    }

    /// A small still near the start (the very first picture is often black).
    private static func thumbnail(_ url: URL) async -> NSImage? {
        let maker = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: 360, height: 360)
        maker.requestedTimeToleranceBefore = .positiveInfinity
        maker.requestedTimeToleranceAfter = .positiveInfinity
        guard let image = try? await maker.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    func remove(_ item: ShrinkItem) {
        if case .working = item.stage { return } // Stop first
        items.removeAll { $0 === item }
        OutgoingFiles.discardCopy(item.original)
    }

    func clear() {
        guard !working else { return }
        emptyList()
    }

    private func emptyList() {
        let originals = items.map(\.original)
        items = []
        dropProblem = nil
        originals.forEach(OutgoingFiles.discardCopy)
    }

    // MARK: doing it

    func start() {
        guard !working, !waiting.isEmpty else { return }
        working = true
        dropProblem = nil
        // Keeps macOS from slowing this down, or the Mac from dozing off, half-way through.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Shrinking videos")
        task = Task {
            var made = 0
            var tried = Set<UUID>()
            // Asks again each time, so a video dropped in while it works is done too.
            while !Task.isCancelled, let next = waiting.first(where: { !tried.contains($0.id) }) {
                tried.insert(next.id)
                if await make(next) { made += 1 }
            }
            ProcessInfo.processInfo.endActivity(awake)
            working = false
            task = nil
            if !windowIsOpen() { finishedInBackground(made: made) }
        }
    }

    func stop() { task?.cancel() }

    /// Test app only: wait for the running work.
    func finished() async { await task?.value }

    private func make(_ item: ShrinkItem) async -> Bool {
        guard let source = item.source, let plan = plan(item) else { return false }
        let choice = choice(item)
        let began = Date()
        item.stage = .working(0)
        // Made in the temporary folder first, so a half-made video never sits in Downloads looking finished.
        let half = FileManager.default.temporaryDirectory.appendingPathComponent("shrink-\(item.id.uuidString).mp4")
        try? FileManager.default.removeItem(at: half)
        defer { try? FileManager.default.removeItem(at: half) }
        do {
            try await ShrinkEngine.shrink(item.original, to: half, plan: plan, flip: choice.flip) { value in
                Task { @MainActor in
                    // Late updates must not turn a finished or stopped row back into a busy one.
                    if case .working(let old) = item.stage, value - old >= 0.01 { item.stage = .working(value) }
                }
            }
            let bytes = (try FileManager.default.attributesOfItem(atPath: half.path)[.size] as? NSNumber)?.int64Value ?? 0
            if !choice.flip, source.bytes > 0, bytes >= source.bytes {
                try? FileManager.default.removeItem(at: half)
                item.stage = .failed("The small copy came out no smaller, so it wasn't kept. Use the original.")
                AppLog.write("shrink: already small \(source.bytes / 1000) KB, would be \(bytes / 1000) KB")
                return false
            }
            let name = ShrinkText.outputName(for: item.name, flipped: choice.flip) {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }
            CleanForensics.stripExtendedAttributes(half)
            let final = folder.appendingPathComponent(name)
            try FileManager.default.moveItem(at: half, to: final)
            item.results.append(.init(url: final, bytes: bytes, choice: choice))
            item.stage = .ready
            AppLog.write("shrink: done \(choice.size.rawValue) flip=\(choice.flip) \(plan.width)x\(plan.height) "
                         + "\(source.bytes / 1000) KB -> \(bytes / 1000) KB in \(String(format: "%.1f", Date().timeIntervalSince(began)))s")
            if let chat = item.chat {
                // Made again with another size or flip: the earlier small copy is the one to swap.
                let mine = [item.original] + item.results.map(\.url)
                item.inMessageBox = AppModel.shared.replacePending(mine, with: final, chat: chat)
            }
            return true
        } catch is CancellationError {
            item.stage = .ready
            AppLog.write("shrink: stopped by the person")
            return false
        } catch {
            try? FileManager.default.removeItem(at: half)
            fail(item, error)
            return false
        }
    }

    private func fail(_ item: ShrinkItem, _ error: Error) {
        let why = (error as? ShrinkError)?.errorDescription ?? error.localizedDescription
        item.stage = .failed(why)
        AppLog.write("shrink: FAILED \(item.original.pathExtension.lowercased()) \(why)")
    }

    // MARK: the window went away

    func windowClosed() { if !working { emptyList() } }

    /// The window was closed while it worked: say it's done in the main window, once.
    private func finishedInBackground(made: Int) {
        let failed = items.filter { if case .failed = $0.stage { return true } else { return false } }.count
        if made > 0 && failed == 0 {
            AppModel.shared.notice = made == 1 ? "Your smaller video is in Downloads." : "\(made) smaller videos are in Downloads."
        } else if failed > 0 {
            AppModel.shared.notice = made == 0 ? "The video couldn't be made smaller. Open Shrink Video to try again."
                                               : "\(made) smaller videos are in Downloads. \(failed) didn't work."
        }
        items = []
    }
}
