import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

/// One picture in the Clean Photo window.
@MainActor
@Observable
final class CleanItem: Identifiable {
    /// What a finished copy was made with, so changing an option makes the row ready again.
    struct Choice: Equatable, Hashable { var format: CleanFormat; var metadata: CleanMetadataChoice; var scrub: Bool }
    struct Result {
        let url: URL
        let bytes: Int64
        let choice: Choice
        let formatName: String
        let camera: String?
    }
    enum Stage: Equatable { case reading, ready, working, failed(String) }

    let id = UUID()
    /// The picture as it came in. Never changed, moved or deleted.
    let original: URL
    var name: String { original.lastPathComponent }
    var source: CleanSource?
    var thumbnail: NSImage?
    /// Small previews of the finished copies, so the row shows what was actually made.
    var resultThumbnails: [Choice: NSImage] = [:]
    var stage = Stage.reading
    var results: [Result] = []

    init(_ url: URL) { original = url }

    /// A problem belongs to the options it happened with. A file that can't be opened stays failed.
    func forgetProblem() { if case .failed = stage, source != nil { stage = .ready } }
}

/// The list behind the Clean Photo window. It is emptied when the window closes, so the tool costs
/// no memory while it isn't being used.
@MainActor
@Observable
final class CleanModel {
    static let shared = CleanModel()

    private(set) var items: [CleanItem] = []
    private(set) var working = false

    var format = CleanFormat(rawValue: UserDefaults.standard.string(forKey: "clean.format") ?? "") ?? .smart {
        didSet {
            UserDefaults.standard.set(format.rawValue, forKey: "clean.format")
            for item in items { item.forgetProblem() }
        }
    }
    var metadata = CleanMetadataChoice(rawValue: UserDefaults.standard.string(forKey: "clean.metadata") ?? "") ?? .none {
        didSet {
            UserDefaults.standard.set(metadata.rawValue, forKey: "clean.metadata")
            for item in items { item.forgetProblem() }
        }
    }
    var scrub = (UserDefaults.standard.object(forKey: "clean.scrub") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(scrub, forKey: "clean.scrub")
            for item in items { item.forgetProblem() }
        }
    }
    /// A file that isn't a picture was dropped: one line, until the next thing is added.
    var dropProblem: String?

    private var task: Task<Void, Never>?
    /// Where clean copies go. Always Downloads. Changed only by the test app's own check.
    @ObservationIgnored var folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    /// The test app's check shows the view in a window of its own.
    @ObservationIgnored var windowIsOpen: @MainActor () -> Bool = { CleanWindow.shared.isOpen }

    // MARK: what each row shows

    func choice(_ item: CleanItem) -> CleanItem.Choice { .init(format: format, metadata: metadata, scrub: scrub) }

    func result(_ item: CleanItem) -> CleanItem.Result? {
        let now = choice(item)
        return item.results.last { $0.choice == now }
    }

    private func isWaiting(_ item: CleanItem) -> Bool {
        guard item.source != nil, result(item) == nil else { return false }
        if case .working = item.stage { return false }
        return true
    }

    var waiting: [CleanItem] { items.filter(isWaiting) }

    /// Plain words under the options, saying honestly what each setting does.
    var explanation: String {
        var parts = ["Makes a copy in Downloads with hidden file data removed: location, camera/software details, author info, IPTC, text, XMP and content-credential metadata. The original file is never changed."]
        if format == .smart {
            parts.append("Automatic keeps transparency as PNG and saves other photos as JPEG.")
        }
        if scrub {
            parts.append("Breaking pixel marks resamples and adds fine grain, which can disturb some pixel-level marks but can’t guarantee every invisible mark is removed.")
        } else {
            parts.append("Pixels aren’t resampled or grained (the image is still redrawn into a clean copy).")
        }
        parts.append("The copy has no camera details.")
        return parts.joined(separator: " ")
    }

    // MARK: adding and removing

    nonisolated static func isImage(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
        return type?.conforms(to: .image) ?? false
    }

    func add(_ urls: [URL]) {
        dropProblem = nil
        let pictures = urls.filter(Self.isImage)
        if pictures.count < urls.count {
            dropProblem = pictures.isEmpty ? "That isn't a picture." : "Some of those weren't pictures, so they were left out."
            AppLog.write("clean: \(urls.count - pictures.count) of \(urls.count) added files weren't pictures")
        }
        for url in pictures where !items.contains(where: { $0.original == url }) {
            let item = CleanItem(url)
            items.append(item)
            Task { await read(item) }
        }
    }

    private func read(_ item: CleanItem) async {
        do {
            let source = try await Task.detached(priority: .userInitiated) {
                try CleanEngine.inspect(item.original)
            }.value
            item.source = source
            item.stage = .ready
            AppLog.write("clean: added \(source.width)x\(source.height) \(source.typeName) \(source.bytes / 1000) KB found=\(source.found.joined(separator: ","))")
        } catch {
            fail(item, error)
        }
        item.thumbnail = await Self.thumbnail(item.original)
    }

    /// A small preview that is already turned upright.
    private static func thumbnail(_ url: URL) async -> NSImage? {
        await Task.detached(priority: .utility) { () -> NSImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 240
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: .zero)
        }.value
    }

    func remove(_ item: CleanItem) {
        if case .working = item.stage { return }
        items.removeAll { $0 === item }
    }

    func clear() {
        guard !working else { return }
        emptyList()
    }

    private func emptyList() {
        items = []
        dropProblem = nil
    }

    // MARK: doing it

    func start() {
        guard !working, !waiting.isEmpty else { return }
        working = true
        dropProblem = nil
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Cleaning photos")
        task = Task {
            var made = 0
            var tried = Set<UUID>()
            // Asks again each time, so a picture dropped in while it works is done too.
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

    private func make(_ item: CleanItem) async -> Bool {
        guard let source = item.source else { return false }
        let choice = choice(item)
        let tempExt = CleanEngine.fileExtension(hasAlpha: source.hasAlpha, format: choice.format)
        let plan = CleanPlan(format: choice.format, metadata: choice.metadata, scrub: choice.scrub)
        let began = Date()
        item.stage = .working
        // Made in the temporary folder first, so a half-made picture never sits in Downloads looking finished.
        let half = FileManager.default.temporaryDirectory.appendingPathComponent("clean-\(item.id.uuidString).\(tempExt)")
        try? FileManager.default.removeItem(at: half)
        defer { try? FileManager.default.removeItem(at: half) }
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try CleanEngine.clean(item.original, to: half, plan: plan)
            }.value
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: half)
                item.stage = .ready
                AppLog.write("clean: stopped by the person")
                return false
            }
            // The engine's real output format decides the name, so bytes and extension always match.
            let ext = CleanText.fileExtension(forFormatName: report.formatName)
            let name = CleanText.outputName(for: item.name, extension: ext) {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }
            CleanForensics.stripExtendedAttributes(half)
            let final = folder.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: half, to: final)
            let preview = await Self.thumbnail(final)
            item.results.append(.init(url: final, bytes: report.bytes, choice: choice,
                                      formatName: report.formatName, camera: report.camera))
            if let preview { item.resultThumbnails[choice] = preview }
            item.stage = .ready
            AppLog.write("clean: done \(choice.format.rawValue) scrub=\(choice.scrub) meta=\(choice.metadata.rawValue) "
                         + "\(report.width)x\(report.height) \(source.bytes / 1000) KB -> \(report.bytes / 1000) KB "
                         + "in \(String(format: "%.2f", Date().timeIntervalSince(began)))s")
            return true
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: half)
            item.stage = .ready
            AppLog.write("clean: stopped by the person")
            return false
        } catch {
            try? FileManager.default.removeItem(at: half)
            fail(item, error)
            return false
        }
    }

    private func fail(_ item: CleanItem, _ error: Error) {
        let why = (error as? CleanError)?.errorDescription ?? error.localizedDescription
        item.stage = .failed(why)
        AppLog.write("clean: FAILED \(item.original.pathExtension.lowercased()) \(why)")
    }

    // MARK: the window went away

    func windowClosed() { if !working { emptyList() } }

    /// The window was closed while it worked: say it's done in the main window, once.
    private func finishedInBackground(made: Int) {
        let failed = items.filter { if case .failed = $0.stage { return true } else { return false } }.count
        if made > 0 && failed == 0 {
            AppModel.shared.notice = made == 1 ? "Your clean picture is in Downloads." : "\(made) clean pictures are in Downloads."
        } else if failed > 0 {
            AppModel.shared.notice = made == 0 ? "The picture couldn't be cleaned. Open Clean Photo to try again."
                                               : "\(made) clean pictures are in Downloads. \(failed) didn't work."
        }
        items = []
    }
}
