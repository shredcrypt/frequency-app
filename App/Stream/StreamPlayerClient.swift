import AppKit
import IOSurface

// The app side of playback. The engine (libmpv) runs in the StreamPlayer process inside Frequency.app,
// started when a video opens and ended when it closes or sleeps, so its memory goes back to macOS in full.

/// Shows the frames the engine draws into shared IOSurfaces.
final class StreamVideoView: NSView {
    private let lock = NSLock()
    nonisolated(unsafe) private var surfaces: [IOSurface] = []
    nonisolated(unsafe) private var current: IOSurface?
    /// AppKit can replace a view's backing layer when the Stream pane is moved between the sidebar,
    /// the main pane and a separate window. Holding the old layer made sound work with a black
    /// picture: frames kept arriving, but they were drawn into a layer nobody could see.
    nonisolated(unsafe) private var surfaceLayer: CALayer?
    nonisolated(unsafe) private var warnedMissingLayer = false
    var onResize: ((Int, Int) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        configureLayer()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Re-find the live layer and put the latest frame back on it.
    private func configureLayer() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        if layer == nil { layer = CALayer() }
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resize
        layer?.isOpaque = true
        lock.lock()
        surfaceLayer = layer
        lock.unlock()
    }

    private func redisplay() {
        lock.lock()
        let s = current
        let targetLayer = surfaceLayer
        lock.unlock()
        guard let s else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        targetLayer?.contents = s
        CATransaction.commit()
        CATransaction.flush()
    }

    var pixelSize: (Int, Int) {
        let scale = window?.backingScaleFactor ?? 2
        return (Int(bounds.width * scale), Int(bounds.height * scale))
    }
    private func sizeChanged() { let (w, h) = pixelSize; if w > 0 && h > 0 { onResize?(w, h) } }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); sizeChanged() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); configureLayer(); sizeChanged(); redisplay() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); configureLayer(); sizeChanged(); redisplay() }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Called from the XPC queue (not main), so video keeps moving while a menu is open.
    nonisolated func setSurfaces(_ s: [IOSurface]) { lock.lock(); surfaces = s; lock.unlock() }
    nonisolated func show(_ index: Int) {
        lock.lock()
        let s = index < surfaces.count ? surfaces[index] : nil
        current = s
        let targetLayer = surfaceLayer
        lock.unlock()
        guard let s else { return }
        guard let targetLayer else {
            if !warnedMissingLayer {
                warnedMissingLayer = true
                AppLog.write("stream: a video frame arrived before the display layer was ready")
            }
            return
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        targetLayer.contents = s
        CATransaction.commit()
        CATransaction.flush()
    }
    func clear() {
        configureLayer()
        lock.lock()
        surfaces = []
        current = nil
        let targetLayer = surfaceLayer
        lock.unlock()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        targetLayer?.contents = nil
        CATransaction.commit()
    }

    /// Test hook: the frame on screen as a PNG.
    func snapshot(to url: URL) -> Bool {
        lock.lock(); let s = current; lock.unlock()
        guard let s else { return false }
        IOSurfaceLock(s, .readOnly, nil)
        defer { IOSurfaceUnlock(s, .readOnly, nil) }
        guard let ctx = CGContext(data: IOSurfaceGetBaseAddress(s), width: IOSurfaceGetWidth(s), height: IOSurfaceGetHeight(s),
                                  bitsPerComponent: 8, bytesPerRow: IOSurfaceGetBytesPerRow(s), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let img = ctx.makeImage() else { return false }
        return (try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)) != nil
    }
}

struct StreamTrack {
    let id: Int
    let type: String
    let title: String?
    let lang: String?
    let codec: String?
    let selected: Bool
    let external: Bool
    let externalFile: String?

    var label: String {
        var parts: [String] = []
        if let l = lang { parts.append(languageName(l)) }
        if let t = title, !t.isEmpty, t != lang { parts.append(t) }
        if parts.isEmpty { parts.append("StreamTrack \(id)") }
        if let c = codec, type == "audio" { parts.append(c.uppercased()) }
        return parts.joined(separator: " — ")
    }
}

/// Proxy for one playback in the engine process.
@MainActor
final class StreamPlayerClient: NSObject, StreamPlayerClientProtocol {
    enum Event {
        case loaded, restarted, pause(Bool), buffering(Bool), cache(Int), eof(Bool), duration(Double)
        case failed(String), engineFailed(String), tracksChanged, subFailed
    }

    let view: StreamVideoView
    var onEvent: ((Event) -> Void)?
    private var connection: NSXPCConnection?
    private var service: StreamPlayerServiceProtocol?
    private var st: StreamJSON = [:]
    static let subAddReply: UInt64 = 7001

    init(view: StreamVideoView, volume: Double, muted: Bool, overrides: String?) {
        self.view = view
        super.init()
        let c = NSXPCConnection(serviceName: streamPlayerServiceName)
        c.remoteObjectInterface = NSXPCInterface(with: StreamPlayerServiceProtocol.self)
        c.exportedInterface = streamPlayerClientInterface()
        c.exportedObject = self
        c.interruptionHandler = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.lost("The video player stopped unexpectedly.") } }
        }
        c.resume()
        connection = c
        service = c.remoteObjectProxyWithErrorHandler { [weak self] e in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.lost(e.localizedDescription) } }
        } as? StreamPlayerServiceProtocol
        let (w, h) = view.pixelSize
        var cfg: StreamJSON = ["volume": Int(volume), "muted": muted, "width": w, "height": h]
        if let overrides { cfg["overrides"] = overrides }
        service?.open(try! JSONSerialization.data(withJSONObject: cfg)) { err in
            guard let err else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.onEvent?(.engineFailed(err)) } }
        }
        view.onResize = { [weak self] w, h in self?.service?.resize(width: w, height: h) }
    }

    private func lost(_ why: String) {
        guard connection != nil else { return }
        onEvent?(.engineFailed(why))
    }

    var isAlive: Bool { connection != nil }

    func load(_ url: URL, start: Double, headers: [String: String]) {
        let r: StreamJSON = ["url": url.absoluteString, "start": start, "headers": headers]
        service?.load(try! JSONSerialization.data(withJSONObject: r))
        st["time-pos"] = start
    }
    func command(_ args: [String], reply: UInt64 = 0) {
        service?.command(args, reply: reply)
        if args.first == "seek", args.count > 1, let t = Double(args[1]) { st["time-pos"] = t }
    }
    func set(_ name: String, _ value: String) {
        service?.setProperty(name, value: value)
        if value == "yes" || value == "no" { st[name] = value == "yes" }
    }

    func string(_ n: String) -> String? { st[n] as? String }
    func double(_ n: String) -> Double? { (st[n] as? NSNumber)?.doubleValue }
    func int(_ n: String) -> Int? { (st[n] as? NSNumber)?.intValue }
    func flag(_ n: String) -> Bool? { (st[n] as? NSNumber)?.boolValue }
    var position: Double? { double("time-pos") }
    var cachedAhead: Double? { double("demuxer-cache-duration") }
    var log: [String] { st.strs("log") }

    func tracks() -> [StreamTrack] {
        st.dicts("tracks").compactMap { t in
            guard let id = t.int("id"), let type = t.str("type") else { return nil }
            return StreamTrack(id: id, type: type, title: t.str("title"), lang: t.str("lang"), codec: t.str("codec"),
                         selected: t.bool("selected"), external: t.bool("external"), externalFile: t.str("externalFile"))
        }
    }

    /// Ends the engine process (all decoders, buffers and GPU surfaces go with it).
    func destroy(_ done: (() -> Void)? = nil) {
        guard let c = connection else { done?(); return }
        connection = nil
        onEvent = nil
        view.onResize = nil
        var finished = false
        let finish = { [weak self] in
            guard !finished else { return }
            finished = true
            c.invalidate()
            self?.view.clear()
            self?.service = nil
            done?()
        }
        service?.shutdown {
            DispatchQueue.main.async { MainActor.assumeIsolated { finish() } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish() }
    }

    // MARK: messages from the engine (XPC queue)

    nonisolated func event(_ json: Data) {
        guard let j = (try? JSONSerialization.jsonObject(with: json)) as? StreamJSON, let type = j["type"] as? String else { return }
        let v = j["value"]
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let e: Event?
                switch type {
                case "loaded": e = .loaded
                case "restarted": e = .restarted
                case "pause": e = .pause((v as? Bool) ?? false)
                case "buffering": e = .buffering((v as? Bool) ?? false)
                case "cache": e = .cache((v as? Int) ?? 0)
                case "eof": e = .eof((v as? Bool) ?? false)
                case "duration": e = .duration((v as? Double) ?? 0)
                case "failed": e = .failed((v as? String) ?? "error")
                case "tracks": e = .tracksChanged
                case "commandFailed": e = (v as? Int).map { UInt64($0) } == StreamPlayerClient.subAddReply ? .subFailed : nil
                default: e = nil
                }
                if let e { self.onEvent?(e) }
            }
        }
    }

    nonisolated func state(_ json: Data) {
        guard let j = (try? JSONSerialization.jsonObject(with: json)) as? StreamJSON else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { if self.connection != nil { self.st = j } } }
    }

    nonisolated func surfaces(_ list: [IOSurface]) {
        view.setSurfaces(list)
    }

    nonisolated func frame(_ index: Int) {
        view.show(index)
    }
}
