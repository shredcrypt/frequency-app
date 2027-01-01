import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ImageStudioModelOption: Identifiable, Hashable {
    let id: String
    let name: String
    let supportsEdit: Bool
    let maxRefs: Int
    let priceHint: String

    static let defaults: [ImageStudioModelOption] = [
        .init(id: "bytedance-seed/seedream-4.5", name: "Seedream 4.5", supportsEdit: true, maxRefs: 14, priceHint: "$0.04"),
        .init(id: "bytedance-seed/seedream-5.0-pro", name: "Seedream 5.0 Pro", supportsEdit: true, maxRefs: 14, priceHint: "$0.045"),
        .init(id: "bytedance-seed/seedream-5.0-lite", name: "Seedream 5.0 Lite", supportsEdit: true, maxRefs: 14, priceHint: "$0.035"),
        .init(id: "bytedance-seed/seedream-5.0-flash", name: "Seedream 5.0 Flash", supportsEdit: true, maxRefs: 14, priceHint: "$0.018"),
        .init(id: "google/gemini-3.1-flash-image-preview", name: "Gemini 3.1 Flash Image", supportsEdit: true, maxRefs: 14, priceHint: "Token"),
        .init(id: "openai/gpt-image-2", name: "GPT Image 2", supportsEdit: true, maxRefs: 16, priceHint: "Token"),
    ]
}

struct ImageStudioRef: Identifiable {
    let id = UUID()
    let dataURL: String
    let preview: NSImage?
    let label: String
}

/// Session-only generated image record. Outputs are cleaned through CleanEngine and saved directly
/// to ~/Downloads; nothing is ever stored inside Frequency's Application Support folder.
struct ImageStudioHistoryItem: Identifiable {
    let id: String
    let downloadsURL: URL
    let prompt: String
    let model: String
    let aspectRatio: String
    let resolution: String
    let cost: Double?
    let createdAt: Date
    let image: NSImage?
    let sourceImage: NSImage?
    let cleanedFormat: String

    /// A made-up picture for the test app's checks.
    static var forCheck: ImageStudioHistoryItem {
        let picture = NSImage(size: NSSize(width: 320, height: 200), flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
        return .init(id: "check", downloadsURL: URL(fileURLWithPath: "/tmp/check.png"), prompt: "Check", model: "bytedance-seed/seedream-4.5",
                     aspectRatio: "auto", resolution: "1K", cost: nil, createdAt: Date(), image: picture, sourceImage: picture, cleanedFormat: "PNG")
    }
}

@MainActor
@Observable
final class ImageStudioStore {
    static let shared = ImageStudioStore()

    static let keychainName = "openrouter_image_api_key"
    static let aspectRatios = ["auto", "1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3"]
    static let resolutions = ["1K", "2K", "4K"]

    var models: [ImageStudioModelOption] = ImageStudioModelOption.defaults
    var selectedModelID: String = UserDefaults.standard.string(forKey: "imageStudio.model") ?? "bytedance-seed/seedream-4.5" {
        didSet { UserDefaults.standard.set(selectedModelID, forKey: "imageStudio.model") }
    }
    var aspectRatio: String = UserDefaults.standard.string(forKey: "imageStudio.aspect") ?? "9:16" {
        didSet { UserDefaults.standard.set(aspectRatio, forKey: "imageStudio.aspect") }
    }
    var resolution: String = UserDefaults.standard.string(forKey: "imageStudio.resolution") ?? "2K" {
        didSet { UserDefaults.standard.set(resolution, forKey: "imageStudio.resolution") }
    }

    var prompt: String = ""
    var seedText: String = ""
    var refs: [ImageStudioRef] = []

    var running = false
    var statusText = ""
    var elapsedSeconds: Double = 0
    var errorMessage: String?
    var errorAction: ErrorAction?
    var compareMode = false
    var showKeySheet = false

    var hasKey = false
    var keyStatusText = ""
    var syncingModels = false

    var history: [ImageStudioHistoryItem] = []
    var selectedItemID: String?
    var currentImage: NSImage?
    var currentSourceImage: NSImage?

    /// Destination folder for generated & cleaned images. Always ~/Downloads (overridable in tests).
    @ObservationIgnored var downloadsFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var imageLoadTask: Task<Void, Never>?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var imageLoadGen = 0
    @ObservationIgnored private var inFlightRefCount = 0
    nonisolated private static let maxRefFileBytes = 20 * 1024 * 1024

    enum ErrorAction: Equatable {
        case openKeySettings
        case topUpCredits
    }

    var selectedModel: ImageStudioModelOption {
        models.first(where: { $0.id == selectedModelID })
            ?? .init(id: selectedModelID, name: selectedModelID, supportsEdit: true, maxRefs: 14, priceHint: "")
    }

    var isEditMode: Bool { !refs.isEmpty }
    var selectedHistoryItem: ImageStudioHistoryItem? {
        guard let id = selectedItemID else { return nil }
        return history.first(where: { $0.id == id })
    }

    private init() {}

    /// Removes any legacy copies stored inside Frequency's Application Support folder.
    nonisolated static func purgeLegacyStorage() {
        let legacyDir = AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("image-studio", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacyDir.path) {
            try? FileManager.default.removeItem(at: legacyDir)
            AppLog.write("image-studio: purged legacy storage folder in Application Support")
        }
    }

    func windowOpened() {
        Task.detached(priority: .utility) { Self.purgeLegacyStorage() }
        refreshKeyPresence()
        if models.count == ImageStudioModelOption.defaults.count {
            Task { await syncModels() }
        }
    }

    func windowClosed() {
        runTask?.cancel()
        runTask = nil
        imageLoadTask?.cancel()
        imageLoadTask = nil
        imageLoadGen &+= 1
        stopTimer()
        running = false
        statusText = ""
        refs.removeAll()
        history.removeAll()
        currentImage = nil
        currentSourceImage = nil
        selectedItemID = nil
        errorMessage = nil
        errorAction = nil
    }

    /// Caps session history under memory pressure while keeping the selected item.
    func trimMemory() {
        guard history.count > 20 else { return }
        var kept = Array(history.prefix(20))
        if let sel = selectedItemID,
           !kept.contains(where: { $0.id == sel }),
           let selected = history.first(where: { $0.id == sel }) {
            kept[kept.count - 1] = selected
        }
        history = kept
    }

    // MARK: - Keychain (single shared FrequencyKeychain item; test app uses test-keys.json)

    func refreshKeyPresence() {
        let saved = FrequencyKeychain.value(Self.keychainName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasKey = !saved.isEmpty
    }

    func saveKey(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            FrequencyKeychain.set(Self.keychainName, nil)
            hasKey = false
            keyStatusText = "Key removed."
            AppLog.write("image-studio: api key removed")
        } else {
            FrequencyKeychain.set(Self.keychainName, trimmed)
            hasKey = FrequencyKeychain.value(Self.keychainName) == trimmed
            keyStatusText = hasKey ? "Saved in Keychain." : "Couldn't save the key."
            AppLog.write("image-studio: api key saved=\(hasKey)")
        }
    }

    func testKey(_ candidate: String?) async {
        let key = (candidate?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? FrequencyKeychain.value(Self.keychainName)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        guard !key.isEmpty else {
            keyStatusText = "Paste an OpenRouter API key first."
            return
        }
        keyStatusText = "Checking key…"
        guard let url = URL(string: "https://openrouter.ai/api/v1/key") else { return }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 20
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if code < 200 || code >= 300 {
                let err = (json["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(code)"
                keyStatusText = "Key rejected: \(err)"
                AppLog.write("image-studio: key test failed status=\(code)")
                return
            }
            let d = json["data"] as? [String: Any] ?? [:]
            let usage = (d["usage"] as? NSNumber)?.doubleValue
            let limit = (d["limit"] as? NSNumber)?.doubleValue
            var parts: [String] = ["Connected"]
            if let usage { parts.append(String(format: "Used $%.4f", usage)) }
            if let limit { parts.append(String(format: "Limit $%.2f", limit)) }
            keyStatusText = parts.joined(separator: " · ")
            AppLog.write("image-studio: key test ok")
        } catch {
            keyStatusText = "Couldn't reach OpenRouter: \(error.localizedDescription)"
            AppLog.write("image-studio: key test error: \(error.localizedDescription)")
        }
    }

    // MARK: - Reference images

    func addFileURLs(_ urls: [URL]) {
        let maxRefs = selectedModel.maxRefs
        let remaining = max(0, maxRefs - refs.count - inFlightRefCount)
        guard remaining > 0 else { return }
        let batch = Array(urls.prefix(remaining))
        inFlightRefCount += batch.count
        Task { @MainActor [weak self] in
            var pending = batch.count
            defer { self?.inFlightRefCount = max(0, (self?.inFlightRefCount ?? 0) - pending) }
            for url in batch {
                guard let self, !Task.isCancelled else { return }
                let entry = await Task.detached(priority: .userInitiated) { () -> (dataURL: String?, previewCG: CGImage?, label: String, errorText: String?) in
                    let name = url.lastPathComponent
                    switch BoundedFileRead.read(url, maxBytes: Self.maxRefFileBytes) {
                    case .tooLarge:
                        return (nil, nil, name, "\(name) is too large (max 20 MB).")
                    case .unreadable:
                        return (nil, nil, name, "Couldn't read \(name).")
                    case .ok(let data):
                        let mime = Self.mimeType(for: url)
                        let dataURL = "data:\(mime);base64,\(data.base64EncodedString())"
                        let previewCG = Self.makeDownsampledCGImage(from: data, maxPixel: 320)
                        return (dataURL, previewCG, name, nil)
                    }
                }.value
                pending -= 1
                self.inFlightRefCount = max(0, self.inFlightRefCount - 1)
                guard !Task.isCancelled else { return }
                if let dataURL = entry.dataURL {
                    guard self.refs.count < self.selectedModel.maxRefs else { break }
                    let preview = entry.previewCG.map(Self.previewImage(from:))
                    self.refs.append(ImageStudioRef(dataURL: dataURL, preview: preview, label: entry.label))
                } else if let errorText = entry.errorText {
                    self.errorMessage = errorText
                    self.errorAction = nil
                    AppLog.write("image-studio: failed to read dropped file")
                }
            }
        }
    }

    func addImageData(_ data: Data, mime: String = "image/png", label: String = "Image") {
        guard refs.count + inFlightRefCount < selectedModel.maxRefs else { return }
        guard data.count <= Self.maxRefFileBytes else {
            errorMessage = "\(label) is too large (max 20 MB)."
            errorAction = nil
            return
        }
        inFlightRefCount += 1
        Task { @MainActor [weak self] in
            defer { self?.inFlightRefCount = max(0, (self?.inFlightRefCount ?? 0) - 1) }
            let prepared = await Task.detached(priority: .userInitiated) { () -> (dataURL: String, previewCG: CGImage?) in
                let dataURL = "data:\(mime);base64,\(data.base64EncodedString())"
                let previewCG = Self.makeDownsampledCGImage(from: data, maxPixel: 320)
                return (dataURL, previewCG)
            }.value
            guard let self, !Task.isCancelled, self.refs.count < self.selectedModel.maxRefs else { return }
            let preview = prepared.previewCG.map(Self.previewImage(from:))
            self.refs.append(ImageStudioRef(dataURL: prepared.dataURL, preview: preview, label: label))
        }
    }

    func addImageURLString(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://") else {
            errorMessage = "Enter a valid https:// image URL, or drop a file from your Mac."
            errorAction = nil
            return
        }
        guard refs.count < selectedModel.maxRefs else { return }
        refs.append(ImageStudioRef(dataURL: trimmed, preview: nil, label: trimmed))
        if let url = URL(string: trimmed) {
            let refID = refs.last?.id
            Task { @MainActor [weak self] in
                if let (data, _) = try? await URLSession.shared.data(from: url) {
                    let cg = await Task.detached(priority: .utility) {
                        Self.makeDownsampledCGImage(from: data, maxPixel: 320)
                    }.value
                    guard let self, let cg, let idx = self.refs.firstIndex(where: { $0.id == refID }) else { return }
                    self.refs[idx] = ImageStudioRef(dataURL: trimmed, preview: Self.previewImage(from: cg), label: trimmed)
                }
            }
        }
    }

    func pasteImageFromClipboard() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            addFileURLs(urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) ?? false })
            return
        }
        if let png = pb.data(forType: .png) {
            addImageData(png, mime: "image/png", label: "Pasted image")
            return
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            addImageData(png, mime: "image/png", label: "Pasted image")
        }
    }

    func removeRef(_ id: UUID) {
        refs.removeAll { $0.id == id }
    }

    func useCurrentAsSource() {
        guard let item = selectedHistoryItem else { return }
        let itemID = item.id
        let beforeRefIDs = refs.map(\.id)
        let fileURL = item.downloadsURL
        Task { @MainActor [weak self] in
            var prepared = await Task.detached(priority: .userInitiated) { () -> (dataURL: String, previewCG: CGImage?)? in
                guard !Task.isCancelled else { return nil }
                if case .ok(let data) = BoundedFileRead.read(fileURL, maxBytes: Self.maxRefFileBytes) {
                    let mime = Self.mimeType(for: fileURL)
                    let previewCG = Self.makeDownsampledCGImage(from: data, maxPixel: 320)
                    return ("data:\(mime);base64,\(data.base64EncodedString())", previewCG)
                }
                return nil
            }.value
            guard let self, !Task.isCancelled,
                  self.selectedItemID == itemID,
                  self.refs.map(\.id) == beforeRefIDs else { return }
            if prepared == nil, let fallbackCG = self.selectedHistoryItem?.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                prepared = await Task.detached(priority: .userInitiated) { () -> (dataURL: String, previewCG: CGImage?)? in
                    guard !Task.isCancelled, let png = Self.encodePNG(from: fallbackCG), png.count <= Self.maxRefFileBytes else { return nil }
                    let previewCG = max(fallbackCG.width, fallbackCG.height) <= 320 ? fallbackCG : Self.makeDownsampledCGImage(from: png, maxPixel: 320)
                    return ("data:image/png;base64,\(png.base64EncodedString())", previewCG)
                }.value
            }
            guard !Task.isCancelled, let prepared,
                  self.selectedItemID == itemID,
                  self.refs.map(\.id) == beforeRefIDs else { return }
            let preview = prepared.previewCG.map(Self.previewImage(from:))
            self.refs = [ImageStudioRef(dataURL: prepared.dataURL, preview: preview, label: "Previous output")]
        }
    }

    func resetInputs() {
        prompt = ""
        seedText = ""
        refs.removeAll()
        errorMessage = nil
        errorAction = nil
    }

    // MARK: - Live OpenRouter catalog

    func syncModels() async {
        guard !syncingModels else { return }
        syncingModels = true
        defer { syncingModels = false }
        guard let url = URL(string: "https://openrouter.ai/api/v1/images/models") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json["data"] as? [[String: Any]], !rows.isEmpty else {
                AppLog.write("image-studio: model sync returned empty list")
                return
            }
            var fetched: [ImageStudioModelOption] = rows.compactMap { row in
                guard let id = row["id"] as? String else { return nil }
                let sp = row["supported_parameters"] as? [String: Any] ?? [:]
                let arch = row["architecture"] as? [String: Any] ?? [:]
                let inputs = arch["input_modalities"] as? [String] ?? []
                let refSpec = sp["input_references"] as? [String: Any]
                let supportsEdit = refSpec != nil || inputs.contains("image")
                let maxRefs = (refSpec?["max"] as? NSNumber)?.intValue ?? 14
                let known = ImageStudioModelOption.defaults.first(where: { $0.id == id })
                let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                return ImageStudioModelOption(id: id, name: name, supportsEdit: supportsEdit, maxRefs: maxRefs, priceHint: known?.priceHint ?? "")
            }
            fetched.sort { a, b in
                if a.id == "bytedance-seed/seedream-4.5" { return true }
                if b.id == "bytedance-seed/seedream-4.5" { return false }
                let aSeed = a.id.contains("seedream"), bSeed = b.id.contains("seedream")
                if aSeed != bSeed { return aSeed }
                return a.id < b.id
            }
            models = fetched
            AppLog.write("image-studio: synced \(fetched.count) image models")
        } catch {
            AppLog.write("image-studio: model sync failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Run generation / edit -> auto Clean Photo -> save directly to ~/Downloads

    func run() {
        guard !running else { return }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key = FrequencyKeychain.value(Self.keychainName)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            errorMessage = "Add your OpenRouter API key first. It is stored securely in your Mac's Keychain."
            errorAction = .openKeySettings
            showKeySheet = true
            return
        }
        guard !trimmedPrompt.isEmpty else {
            errorMessage = "Write a prompt describing what to generate or how to edit your image."
            errorAction = nil
            return
        }

        errorMessage = nil
        errorAction = nil
        compareMode = false
        running = true
        statusText = "Generating with \(selectedModelID)…"
        startedAt = Date()
        elapsedSeconds = 0
        startTimer()

        let modelID = selectedModelID
        let aspect = aspectRatio
        let res = resolution
        let seedVal = Int(seedText.trimmingCharacters(in: .whitespacesAndNewlines))
        let refSnapshot = refs
        let cleanModel = CleanModel.shared
        let cleanPlan = CleanPlan(format: cleanModel.format, metadata: cleanModel.metadata, scrub: cleanModel.scrub)
        let targetFolder = downloadsFolder

        runTask = Task {
            defer {
                self.running = false
                self.statusText = ""
                self.stopTimer()
                self.runTask = nil
            }
            var payload: [String: Any] = [
                "model": modelID,
                "prompt": trimmedPrompt,
                "resolution": res,
                "response_format": "b64_json",
            ]
            if aspect != "auto" { payload["aspect_ratio"] = aspect }
            if let seedVal { payload["seed"] = seedVal }
            if !refSnapshot.isEmpty {
                payload["input_references"] = refSnapshot.map { ref in
                    ["type": "image_url", "image_url": ["url": ref.dataURL]]
                }
            }

            guard let url = URL(string: "https://openrouter.ai/api/v1/images"),
                  let body = try? JSONSerialization.data(withJSONObject: payload) else {
                self.errorMessage = "Couldn't build the request."
                return
            }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Frequency Image Studio", forHTTPHeaderField: "X-Title")
            req.httpBody = body
            req.timeoutInterval = 180

            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                if Task.isCancelled { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]

                if status < 200 || status >= 300 {
                    let msg = ((json["error"] as? [String: Any])?["message"] as? String)
                        ?? (json["message"] as? String)
                        ?? "Request failed with status \(status)."
                    if status == 401 {
                        self.errorMessage = "[401] Your OpenRouter key was rejected. \(msg)"
                        self.errorAction = .openKeySettings
                    } else if status == 402 {
                        self.errorMessage = "[402] Not enough OpenRouter credits. OpenRouter requires a balance above $1 for image requests. \(msg)"
                        self.errorAction = .topUpCredits
                    } else {
                        self.errorMessage = "[\(status)] \(msg)"
                        self.errorAction = nil
                    }
                    AppLog.write("image-studio: request failed status=\(status) model=\(modelID)")
                    return
                }

                guard let arr = json["data"] as? [[String: Any]], let first = arr.first else {
                    self.errorMessage = "OpenRouter replied without an image. Make sure this model outputs images."
                    AppLog.write("image-studio: empty data array model=\(modelID)")
                    return
                }

                let imageBytes: Data
                let rawExt: String
                if let b64 = first["b64_json"] as? String, let decoded = Data(base64Encoded: b64) {
                    imageBytes = decoded
                    let mime = (first["media_type"] as? String) ?? "image/png"
                    rawExt = Self.fileExtension(for: mime)
                } else if let urlStr = first["url"] as? String, let imgURL = URL(string: urlStr) {
                    let (dlData, _) = try await URLSession.shared.data(from: imgURL)
                    imageBytes = dlData
                    rawExt = "png"
                } else {
                    self.errorMessage = "OpenRouter didn't include image data in the reply."
                    return
                }

                self.statusText = "Cleaning metadata & SynthID, saving to Downloads…"
                let id = "gen-\(Int(Date().timeIntervalSince1970 * 1000))"

                // Clean in temp dir, move straight to ~/Downloads, and delete all temp copies.
                let cleaned = try await Task.detached(priority: .userInitiated) { () -> (url: URL, formatName: String) in
                    let fm = FileManager.default
                    let rawTemp = fm.temporaryDirectory.appendingPathComponent("img-raw-\(UUID().uuidString).\(rawExt)")
                    defer { try? fm.removeItem(at: rawTemp) }
                    try imageBytes.write(to: rawTemp, options: .atomic)

                    let source = try CleanEngine.inspect(rawTemp)
                    let tempExt = CleanEngine.fileExtension(hasAlpha: source.hasAlpha, format: cleanPlan.format)
                    let cleanedTemp = fm.temporaryDirectory.appendingPathComponent("img-clean-\(UUID().uuidString).\(tempExt)")
                    defer { try? fm.removeItem(at: cleanedTemp) }

                    let report = try CleanEngine.clean(rawTemp, to: cleanedTemp, plan: cleanPlan)
                    let finalExt = CleanText.fileExtension(forFormatName: report.formatName)
                    let baseName = "image-\(id).\(finalExt)"
                    let finalName = CleanText.outputName(for: baseName, extension: finalExt) {
                        fm.fileExists(atPath: targetFolder.appendingPathComponent($0).path)
                    }
                    try fm.createDirectory(at: targetFolder, withIntermediateDirectories: true)
                    let finalURL = targetFolder.appendingPathComponent(finalName)
                    try? fm.removeItem(at: finalURL)
                    try fm.moveItem(at: cleanedTemp, to: finalURL)
                    return (finalURL, report.formatName)
                }.value

                if Task.isCancelled { return }
                let cost = ((json["usage"] as? [String: Any])?["cost"] as? NSNumber)?.doubleValue
                let outputURL = cleaned.url
                let (fullImage, thumbImage) = await Self.loadImageAndThumb(at: outputURL, maxThumbPixel: 480)
                if Task.isCancelled { return }
                let item = ImageStudioHistoryItem(
                    id: id,
                    downloadsURL: outputURL,
                    prompt: trimmedPrompt,
                    model: modelID,
                    aspectRatio: aspect,
                    resolution: res,
                    cost: cost,
                    createdAt: Date(),
                    image: thumbImage ?? fullImage,
                    sourceImage: refSnapshot.first?.preview,
                    cleanedFormat: cleaned.formatName
                )
                self.history.insert(item, at: 0)
                self.selectHistoryItem(item, fullImage: fullImage)
                AppLog.write("image-studio: generated & auto-cleaned to Downloads model=\(modelID) refs=\(refSnapshot.count) cost=\(cost ?? -1)")
            } catch {
                if !Task.isCancelled {
                    self.errorMessage = "Request failed: \(error.localizedDescription)"
                    self.errorAction = nil
                    AppLog.write("image-studio: error: \(error.localizedDescription)")
                }
            }
        }
    }

    nonisolated private static func decodeFullImage(from src: CGImageSource) -> NSImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orient = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orient != 1,
           let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           max(w, h) > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(w, h),
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        let opts: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    nonisolated private static func loadImageAndThumb(at url: URL, maxThumbPixel: Int) async -> (full: NSImage?, thumb: NSImage?) {
        guard !Task.isCancelled else { return (nil, nil) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            guard !Task.isCancelled else { return (nil, nil) }
            let img = NSImage(contentsOf: url)
            return (img, img)
        }
        let full = decodeFullImage(from: src)
        guard !Task.isCancelled else { return (nil, nil) }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxThumbPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let thumb: NSImage?
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
            thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else {
            thumb = full
        }
        return (full, thumb)
    }

    nonisolated private static func loadImage(at url: URL) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), !Task.isCancelled,
           let img = decodeFullImage(from: src) {
            return img
        }
        guard !Task.isCancelled else { return nil }
        return NSImage(contentsOf: url)
    }

    // MARK: - In-memory session history

    func selectHistoryItem(_ item: ImageStudioHistoryItem, fullImage: NSImage? = nil) {
        selectedItemID = item.id
        errorMessage = nil
        errorAction = nil
        imageLoadTask?.cancel()
        imageLoadTask = nil
        imageLoadGen &+= 1
        let gen = imageLoadGen
        if let fullImage {
            currentImage = fullImage
        } else {
            currentImage = item.image
            let url = item.downloadsURL
            let itemID = item.id
            imageLoadTask = Task(priority: .userInitiated) { @MainActor [weak self] in
                let loaded = await Self.loadImage(at: url)
                guard !Task.isCancelled, let self, self.imageLoadGen == gen, self.selectedItemID == itemID, let loaded else { return }
                self.currentImage = loaded
            }
        }
        currentSourceImage = item.sourceImage
        if currentSourceImage == nil {
            compareMode = false
        }
    }

    func thumbnail(for item: ImageStudioHistoryItem) -> NSImage? {
        item.image
    }

    func fileURL(for item: ImageStudioHistoryItem) -> URL {
        item.downloadsURL
    }

    func deleteHistoryItem(_ item: ImageStudioHistoryItem) {
        try? FileManager.default.removeItem(at: item.downloadsURL)
        history.removeAll { $0.id == item.id }
        if selectedItemID == item.id {
            if let first = history.first {
                selectHistoryItem(first)
            } else {
                selectedItemID = nil
                currentImage = nil
                currentSourceImage = nil
            }
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let started = self.startedAt else { return }
                self.elapsedSeconds = Date().timeIntervalSince(started)
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private static func previewImage(from cg: CGImage) -> NSImage {
        NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2.0, height: CGFloat(cg.height) / 2.0))
    }

    nonisolated private static func makeDownsampledCGImage(from data: Data, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    nonisolated private static func encodePNG(from cg: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    nonisolated private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        default: return "image/png"
        }
    }

    private static func fileExtension(for mime: String) -> String {
        let lower = mime.lowercased()
        if lower.contains("jpeg") || lower.contains("jpg") { return "jpg" }
        if lower.contains("webp") { return "webp" }
        if lower.contains("gif") { return "gif" }
        return "png"
    }
}
