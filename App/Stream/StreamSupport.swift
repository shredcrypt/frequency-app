import AppKit
import os
import Security

// MARK: - The old Stream app's settings live in their own suite.
// Reading that suite keeps the sign-in, volume and subtitle language after the move into Frequency.

enum StreamDefaults {
    static let shared: UserDefaults =
        UserDefaults(suiteName: AppHome.streamDefaultsSuite(bundleID: AppHome.bundleID)) ?? .standard
}

// MARK: - Lenient JSON access (add-ons send numbers as strings, strings as numbers, missing fields…)

typealias StreamJSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? {
        switch self[k] {
        case let s as String:
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }
    func num(_ k: String) -> Double? {
        switch self[k] {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }
    func int(_ k: String) -> Int? {
        guard let d = num(k), d.isFinite, abs(d) < 1e15 else { return nil }
        return Int(d)
    }
    func bool(_ k: String) -> Bool {
        if let n = self[k] as? NSNumber { return n.boolValue }
        if let s = self[k] as? String { return s == "true" || s == "1" }
        return false
    }
    func dict(_ k: String) -> StreamJSON? { self[k] as? StreamJSON }
    func dicts(_ k: String) -> [StreamJSON] { (self[k] as? [Any])?.compactMap { $0 as? StreamJSON } ?? [] }
    func strs(_ k: String) -> [String] { (self[k] as? [Any])?.compactMap { $0 as? String } ?? [] }
}

extension URL {
    /// An http(s) URL from loosely formatted add-on data, or nil.
    static func web(_ raw: String?) -> URL? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("//") { s = "https:" + s }
        let u = URL(string: s) ?? s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap { URL(string: $0) }
        guard let u, let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https", u.host != nil else { return nil }
        return u
    }
}

/// "1:02:03" or "2:03".
func clock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let t = Int(seconds)
    let h = t / 3600, m = (t % 3600) / 60, s = t % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

enum StreamISO {
    private static let lock = OSAllocatedUnfairLock()
    private nonisolated(unsafe) static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private nonisolated(unsafe) static let plain = ISO8601DateFormatter()
    static func string(_ d: Date = Date()) -> String {
        lock.withLock { frac.string(from: d) }
    }
    static func date(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let hasFraction = s.contains(".")
        return lock.withLock {
            if hasFraction {
                return frac.date(from: s) ?? plain.date(from: s)
            }
            return plain.date(from: s) ?? frac.date(from: s)
        }
    }
}

/// Human language name for an ISO 639-1/2 code ("eng" → "English").
func languageName(_ code: String?) -> String {
    guard let code, !code.isEmpty else { return "Unknown language" }
    let norm = normalizedLanguage(code)
    return Locale.current.localizedString(forLanguageCode: norm)?.capitalized ?? code
}

/// Two-letter code where possible, so "eng", "en" and "en-US" compare equal.
func normalizedLanguage(_ code: String) -> String {
    let c = code.lowercased().replacingOccurrences(of: "_", with: "-")
    let base = c.split(separator: "-").first.map(String.init) ?? c
    if base.count == 2 { return base }
    if let two = Locale.LanguageCode(base).identifier(.alpha2) { return two }
    // A few legacy/bibliographic codes some subtitle add-ons use.
    let extra = ["pob": "pt", "spn": "es", "ger": "de", "fre": "fr", "dut": "nl", "chi": "zh", "cze": "cs", "gre": "el", "per": "fa", "rum": "ro", "slo": "sk", "ze": "zh"]
    return extra[base] ?? base
}

// MARK: - Files

enum StreamPaths {
    static let support: URL = {
        // The real app keeps its old folder so saved responses are not lost. The empty test app
        // gets its own folder and can never touch the real one.
        let u = AppHome.streamSupportURL(bundleID: AppHome.bundleID)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let caches: URL = {
        let u = AppHome.streamCachesURL(bundleID: AppHome.bundleID)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
}

enum StreamDisk {
    private static let queue = DispatchQueue(label: "LeanStream.disk", qos: .utility)

    static func read(_ name: String) -> Any? {
        let url = StreamPaths.support.appendingPathComponent(name)
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
        catch { AppLog.write("stream: could not read \(name): \(error.localizedDescription)"); return nil }
        do { return try JSONSerialization.jsonObject(with: data) }
        catch {
            // Kept under another name, so the next save can't wipe it.
            let kept = StreamPaths.support.appendingPathComponent("damaged-\(Int(Date().timeIntervalSince1970))-\(name)")
            try? FileManager.default.moveItem(at: url, to: kept)
            AppLog.write("stream: saved \(name) is unreadable, kept as \(kept.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }
    /// Serializes now (so later mutations don't race), writes in the background.
    static func write(_ obj: Any, _ name: String) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else {
            AppLog.write("stream: could not prepare \(name) for saving")
            return
        }
        let url = StreamPaths.support.appendingPathComponent(name)
        queue.async {
            do { try d.write(to: url, options: .atomic) }
            catch { AppLog.write("stream: could not save \(name): \(error.localizedDescription)") }
        }
    }
    static func writeNow(_ obj: Any, _ name: String) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else {
            AppLog.write("stream: could not prepare \(name) for saving")
            return
        }
        let url = StreamPaths.support.appendingPathComponent(name)
        queue.sync {
            do { try d.write(to: url, options: .atomic) }
            catch { AppLog.write("stream: could not save \(name): \(error.localizedDescription)") }
        }
    }
    static func remove(_ name: String) {
        let url = StreamPaths.support.appendingPathComponent(name)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }
}

// MARK: - StreamKeychain (the Stremio sign-in key lives with Frequency's other saved keys)

enum StreamKeychain {
    private static func name(_ account: String) -> String { "stream." + account }

    /// The sign-in key is in the same single Keychain item as the database key, so a rebuilt app
    /// asks for the Mac password once instead of once per secret.
    static func read(_ account: String) -> (value: String?, status: OSStatus) {
        FrequencyKeychain.migrate(name(account), from: "LeanStream", account: account) {
            String(data: $0, encoding: .utf8)
        }
        return FrequencyKeychain.read(name(account))
    }
    static func get(_ account: String) -> String? { read(account).value }
    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        FrequencyKeychain.set(name(account), value)
        return FrequencyKeychain.value(name(account)) == value
    }
    static func delete(_ account: String) { FrequencyKeychain.set(name(account), nil) }
}

// MARK: - Network

enum StreamNetError: LocalizedError {
    case http(Int), badData, offline
    var errorDescription: String? {
        switch self {
        case .http(let c): return "The server answered with error \(c)."
        case .badData: return "The server sent something unreadable."
        case .offline: return "No internet connection."
        }
    }
}

enum StreamNet {
    /// Small in-memory cache, bigger disk cache: posters and add-on answers come back fast without living in RAM.
    static let cache = URLCache(memoryCapacity: 512 * 1024, diskCapacity: 300 << 20,
                                directory: StreamPaths.caches.appendingPathComponent("http", isDirectory: true))
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = cache
        c.requestCachePolicy = .useProtocolCachePolicy
        c.timeoutIntervalForRequest = 20
        c.httpMaximumConnectionsPerHost = 6
        c.httpAdditionalHeaders = ["User-Agent": "Stream/1.0 (Macintosh)"]
        return URLSession(configuration: c)
    }()

    static func getJSON(_ url: URL, timeout: TimeInterval = 20) async throws -> StreamJSON {
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: r)
        } catch {
            let failure = isOffline(error) ? StreamNetError.offline : error
            AppLog.write("stream: request failed: \(failure.localizedDescription)")
            throw failure
        }
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            AppLog.write("stream: server answered with error \(h.statusCode)")
            throw StreamNetError.http(h.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? StreamJSON else {
            AppLog.write("stream: server sent an unreadable answer")
            throw StreamNetError.badData
        }
        return obj
    }

    static func isOffline(_ error: Error) -> Bool {
        if case StreamNetError.offline = error { return true }
        guard let e = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                .dnsLookupFailed, .timedOut, .internationalRoamingOff, .dataNotAllowed].contains(e.code)
    }
}

// MARK: - Memory

enum StreamMem {
    /// Same number Activity Monitor shows in its Memory column.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
    /// Hand freed-but-cached heap pages back to macOS.
    static func relieve() {
        DispatchQueue.global(qos: .utility).async { malloc_zone_pressure_relief(nil, 0) }
    }
}

// MARK: - Look

enum StreamTheme {
    static let bg = NSColor(srgbRed: 0.075, green: 0.07, blue: 0.10, alpha: 1)
    static let panel = NSColor(srgbRed: 0.12, green: 0.115, blue: 0.16, alpha: 1)
    static let card = NSColor(srgbRed: 0.17, green: 0.16, blue: 0.22, alpha: 1)
    static let accent = NSColor(srgbRed: 0.53, green: 0.42, blue: 0.98, alpha: 1)
    static let dim = NSColor(white: 1, alpha: 0.6)
    static let faint = NSColor(white: 1, alpha: 0.4)

    static func label(_ s: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor, lines: Int = 1) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.maximumNumberOfLines = lines
        l.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        l.cell?.truncatesLastVisibleLine = true
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    static func button(_ title: String, primary: Bool = false, target: AnyObject?, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .push
        b.controlSize = .large
        if primary { b.bezelColor = accent; b.keyEquivalent = "" }
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    static func symbol(_ name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }
}

class StreamFlippedView: NSView { override var isFlipped: Bool { true } }

/// Solid background without drawRect overhead.
class StreamColorView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(_ color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
}

/// Poster/artwork view: a CALayer with aspect-fill contents (no NSImageView machinery).
final class StreamArtView: NSView {
    var image: NSImage? { didSet { layer?.contents = image } }
    var radius: CGFloat = 8 { didSet { layer?.cornerRadius = radius } }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.masksToBounds = true
        layer?.cornerRadius = radius
        layer?.backgroundColor = StreamTheme.card.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
}

/// Thin progress strip (continue watching / episode progress).
final class StreamProgressStrip: NSView {
    var value: Double = 0 { didSet { needsLayout = true } }
    private let fill = CALayer()
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.55).cgColor
        layer?.cornerRadius = 1.5
        fill.backgroundColor = StreamTheme.accent.cgColor
        fill.cornerRadius = 1.5
        layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * max(0, min(1, value)), height: bounds.height)
        CATransaction.commit()
    }
}

extension NSView {
    func streamPin(_ child: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            child.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
    }
}

/// Status line with an optional spinner and button, used for loading / empty / error states.
final class StreamStatusView: NSView {
    let spinner = NSProgressIndicator()
    let text = StreamTheme.label("", size: 14, color: StreamTheme.dim, lines: 0)
    let action = NSButton(title: "", target: nil, action: nil)
    private var handler: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        text.alignment = .center
        action.bezelStyle = .push
        action.target = self
        action.action = #selector(tap)
        let stack = NSStackView(views: [spinner, text, action])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .centerX
        streamPin(stack)
        text.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        hide()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ message: String, spinning: Bool = false, button: String? = nil, _ onTap: (() -> Void)? = nil) {
        isHidden = false
        text.stringValue = message
        text.isHidden = message.isEmpty
        spinner.isHidden = !spinning
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        action.isHidden = button == nil
        action.title = button ?? ""
        handler = onTap
    }
    func hide() {
        isHidden = true
        spinner.stopAnimation(nil)
        handler = nil
    }
    @objc private func tap() { handler?() }
}
