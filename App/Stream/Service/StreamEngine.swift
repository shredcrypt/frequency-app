import Foundation
import OpenGL.GL3
import IOSurface

// The video engine process: libmpv + an offscreen OpenGL renderer drawing into shared IOSurfaces.

final class StreamMPVLib {
    typealias Handle = OpaquePointer
    typealias Callback = @convention(c) (UnsafeMutableRawPointer?) -> Void

    let create: @convention(c) () -> Handle?
    let initialize: @convention(c) (Handle?) -> Int32
    let terminateDestroy: @convention(c) (Handle?) -> Void
    let setOptionString: @convention(c) (Handle?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    let setPropertyString: @convention(c) (Handle?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    let getPropertyString: @convention(c) (Handle?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    let getProperty: @convention(c) (Handle?, UnsafePointer<CChar>?, mpv_format, UnsafeMutableRawPointer?) -> Int32
    let free: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let commandAsync: @convention(c) (Handle?, UInt64, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
    let observeProperty: @convention(c) (Handle?, UInt64, UnsafePointer<CChar>?, mpv_format) -> Int32
    let waitEvent: @convention(c) (Handle?, Double) -> UnsafeMutablePointer<mpv_event>?
    let setWakeupCallback: @convention(c) (Handle?, Callback?, UnsafeMutableRawPointer?) -> Void
    let requestLogMessages: @convention(c) (Handle?, UnsafePointer<CChar>?) -> Int32
    let errorString: @convention(c) (Int32) -> UnsafePointer<CChar>?
    let renderCreate: @convention(c) (UnsafeMutablePointer<OpaquePointer?>?, Handle?, UnsafeMutablePointer<mpv_render_param>?) -> Int32
    let renderSetUpdateCallback: @convention(c) (OpaquePointer?, Callback?, UnsafeMutableRawPointer?) -> Void
    let renderRender: @convention(c) (OpaquePointer?, UnsafeMutablePointer<mpv_render_param>?) -> Int32
    let renderFree: @convention(c) (OpaquePointer?) -> Void
    let renderReportSwap: @convention(c) (OpaquePointer?) -> Void

    nonisolated(unsafe) private static var cached: StreamMPVLib??
    nonisolated(unsafe) private(set) static var loadError: String?

    static var shared: StreamMPVLib? {
        if let c = cached { return c }
        let lib = StreamMPVLib()
        cached = .some(lib)
        return lib
    }

    private init?() {
        var candidates: [String] = []
        // Frequency.app/Contents/XPCServices/StreamPlayer.xpc → Frequency.app/Contents/Frameworks
        let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(contents.appendingPathComponent("Frameworks/libmpv.2.dylib").path)
        var handle: UnsafeMutableRawPointer?
        for p in candidates where FileManager.default.fileExists(atPath: p) {
            handle = dlopen(p, RTLD_NOW | RTLD_LOCAL)
            if handle != nil { break }
            StreamMPVLib.loadError = dlerror().map { String(cString: $0) }
        }
        guard let h = handle else {
            if StreamMPVLib.loadError == nil { StreamMPVLib.loadError = "libmpv not found in the app bundle" }
            return nil
        }
        func sym<T>(_ name: String) -> T? {
            guard let p = dlsym(h, name) else { StreamMPVLib.loadError = "missing \(name)"; return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let a: @convention(c) () -> Handle? = sym("mpv_create"),
              let b: @convention(c) (Handle?) -> Int32 = sym("mpv_initialize"),
              let c: @convention(c) (Handle?) -> Void = sym("mpv_terminate_destroy"),
              let d: @convention(c) (Handle?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = sym("mpv_set_option_string"),
              let e: @convention(c) (Handle?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = sym("mpv_set_property_string"),
              let f: @convention(c) (Handle?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? = sym("mpv_get_property_string"),
              let g: @convention(c) (Handle?, UnsafePointer<CChar>?, mpv_format, UnsafeMutableRawPointer?) -> Int32 = sym("mpv_get_property"),
              let i: @convention(c) (UnsafeMutableRawPointer?) -> Void = sym("mpv_free"),
              let j: @convention(c) (Handle?, UInt64, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32 = sym("mpv_command_async"),
              let k: @convention(c) (Handle?, UInt64, UnsafePointer<CChar>?, mpv_format) -> Int32 = sym("mpv_observe_property"),
              let l: @convention(c) (Handle?, Double) -> UnsafeMutablePointer<mpv_event>? = sym("mpv_wait_event"),
              let m: @convention(c) (Handle?, Callback?, UnsafeMutableRawPointer?) -> Void = sym("mpv_set_wakeup_callback"),
              let n: @convention(c) (Handle?, UnsafePointer<CChar>?) -> Int32 = sym("mpv_request_log_messages"),
              let o: @convention(c) (Int32) -> UnsafePointer<CChar>? = sym("mpv_error_string"),
              let p: @convention(c) (UnsafeMutablePointer<OpaquePointer?>?, Handle?, UnsafeMutablePointer<mpv_render_param>?) -> Int32 = sym("mpv_render_context_create"),
              let q: @convention(c) (OpaquePointer?, Callback?, UnsafeMutableRawPointer?) -> Void = sym("mpv_render_context_set_update_callback"),
              let r: @convention(c) (OpaquePointer?, UnsafeMutablePointer<mpv_render_param>?) -> Int32 = sym("mpv_render_context_render"),
              let s: @convention(c) (OpaquePointer?) -> Void = sym("mpv_render_context_free"),
              let t: @convention(c) (OpaquePointer?) -> Void = sym("mpv_render_context_report_swap")
        else { return nil }
        create = a; initialize = b; terminateDestroy = c; setOptionString = d; setPropertyString = e
        getPropertyString = f; getProperty = g; free = i; commandAsync = j; observeProperty = k; waitEvent = l
        setWakeupCallback = m; requestLogMessages = n; errorString = o; renderCreate = p
        renderSetUpdateCallback = q; renderRender = r; renderFree = s; renderReportSwap = t
    }
}


/// mpv draws into 2 (at most 3) IOSurfaces at the window's pixel size; the app shows the finished one.
final class StreamRenderer {
    let glQueue = DispatchQueue(label: "StreamPlayer.gl", qos: .userInteractive)
    private let pixelFormat: CGLPixelFormatObj
    private let cgl: CGLContextObj
    private let lock = NSLock()
    private var rc: OpaquePointer?
    private var lib: StreamMPVLib?
    private struct Buffer { let surface: IOSurface; let tex: GLuint; let fbo: GLuint }
    private var buffers: [Buffer] = []
    private var bufW = 0, bufH = 0, next = 0, front = -1
    private var pixelW = 0, pixelH = 0
    var onSurfaces: (([IOSurface]) -> Void)?
    var onFrame: ((Int) -> Void)?

    init() {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(UInt32(kCGLOGLPVersion_3_2_Core.rawValue)),
            kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, kCGLPFASupportsAutomaticGraphicsSwitching,
            CGLPixelFormatAttribute(0),
        ]
        var pix: CGLPixelFormatObj?
        var n: GLint = 0
        CGLChoosePixelFormat(attrs, &pix, &n)
        pixelFormat = pix!
        var ctx: CGLContextObj?
        CGLCreateContext(pixelFormat, nil, &ctx)
        cgl = ctx!
        CGLEnable(cgl, kCGLCEMPEngine)
    }

    func setPixelSize(_ w: Int, _ h: Int) {
        lock.lock(); pixelW = w; pixelH = h; lock.unlock()
        glQueue.async { self.render() }
    }

    func attach(_ lib: StreamMPVLib, _ mpv: OpaquePointer) -> Bool {
        glQueue.sync {
            lock.lock(); defer { lock.unlock() }
            CGLLockContext(cgl); defer { CGLUnlockContext(cgl) }
            CGLSetCurrentContext(cgl)
            let getProc: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? = { _, name in
                guard let name else { return nil }
                let sym = CFStringCreateWithCString(kCFAllocatorDefault, name, CFStringBuiltInEncodings.ASCII.rawValue)
                guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString) else { return nil }
                return CFBundleGetFunctionPointerForName(bundle, sym)
            }
            var initParams = mpv_opengl_init_params(get_proc_address: getProc, get_proc_address_ctx: nil)
            let api = strdup("opengl")
            defer { free(api) }
            var ctx: OpaquePointer?
            let r: Int32 = withUnsafeMutablePointer(to: &initParams) { ip in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(api)),
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(ip)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                return lib.renderCreate(&ctx, mpv, &params)
            }
            guard r >= 0, let ctx else { return false }
            self.lib = lib
            rc = ctx
            lib.renderSetUpdateCallback(ctx, { p in
                guard let p else { return }
                let me = Unmanaged<StreamRenderer>.fromOpaque(p).takeUnretainedValue()
                me.glQueue.async { me.render() }
            }, Unmanaged.passUnretained(self).toOpaque())
            return true
        }
    }

    func detach() {
        glQueue.sync {
            lock.lock(); defer { lock.unlock() }
            CGLLockContext(cgl); defer { CGLUnlockContext(cgl) }
            CGLSetCurrentContext(cgl)
            if let rc, let lib { lib.renderSetUpdateCallback(rc, nil, nil); lib.renderFree(rc) }
            rc = nil; lib = nil
            freeBuffers()
        }
    }

    private func freeBuffers() {
        for b in buffers { var t = b.tex, f = b.fbo; glDeleteFramebuffers(1, &f); glDeleteTextures(1, &t) }
        buffers = []; bufW = 0; bufH = 0; next = 0; front = -1
    }

    private func makeBuffer(_ w: Int, _ h: Int) -> Buffer? {
        let props: [CFString: Any] = [kIOSurfaceWidth: w, kIOSurfaceHeight: h, kIOSurfaceBytesPerElement: 4,
                                      kIOSurfacePixelFormat: 0x42475241 /* 'BGRA' */]
        guard let s = IOSurfaceCreate(props as CFDictionary) else { return nil }
        var tex: GLuint = 0, fbo: GLuint = 0
        glGenTextures(1, &tex)
        glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), tex)
        let err = CGLTexImageIOSurface2D(cgl, GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_RGBA), GLsizei(w), GLsizei(h),
                                         GLenum(GL_BGRA), GLenum(GL_UNSIGNED_INT_8_8_8_8_REV), s, 0)
        guard err == kCGLNoError else { glDeleteTextures(1, &tex); return nil }
        glGenFramebuffers(1, &fbo)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_RECTANGLE), tex, 0)
        glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), 0)
        return Buffer(surface: s, tex: tex, fbo: fbo)
    }

    private func render() {
        lock.lock(); defer { lock.unlock() }
        guard let rc, let lib, pixelW > 0, pixelH > 0 else { return }
        CGLLockContext(cgl); defer { CGLUnlockContext(cgl) }
        CGLSetCurrentContext(cgl)
        if bufW != pixelW || bufH != pixelH { freeBuffers(); bufW = pixelW; bufH = pixelH }
        var pick: Int?
        for k in 0..<buffers.count {
            let i = (next + k) % buffers.count
            if i != front && !IOSurfaceIsInUse(buffers[i].surface) { pick = i; break }
        }
        if pick == nil, buffers.count < 3, let b = makeBuffer(bufW, bufH) {
            buffers.append(b)
            pick = buffers.count - 1
            onSurfaces?(buffers.map(\.surface))
        }
        guard let i = pick ?? (buffers.count > 1 ? (front + 1) % buffers.count : nil) else { return }
        next = i + 1
        let b = buffers[i]
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), b.fbo)
        glViewport(0, 0, GLsizei(bufW), GLsizei(bufH))
        var fbo = mpv_opengl_fbo(fbo: Int32(b.fbo), w: Int32(bufW), h: Int32(bufH), internal_format: 0)
        var flip: Int32 = 0   // IOSurface row 0 is the top of the picture
        withUnsafeMutablePointer(to: &fbo) { f in
            withUnsafeMutablePointer(to: &flip) { fl in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(f)),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(fl)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                _ = lib.renderRender(rc, &params)
            }
        }
        glFlush()
        lib.renderReportSwap(rc)
        front = i
        onFrame?(i)
    }
}

/// One playback. All calls run on `queue`.
final class StreamEngine: NSObject, StreamPlayerServiceProtocol {
    weak var connection: NSXPCConnection?
    private let queue = DispatchQueue(label: "StreamPlayer.engine", qos: .userInitiated)
    private var lib: StreamMPVLib?
    private var ctx: OpaquePointer?
    private let renderer = StreamRenderer()
    private var timer: DispatchSourceTimer?
    private var log: [String] = []
    private var lastState = Data()

    private var client: StreamPlayerClientProtocol? { connection?.remoteObjectProxy as? StreamPlayerClientProtocol }

    override init() {
        super.init()
        renderer.onSurfaces = { [weak self] s in self?.client?.surfaces(s) }
        renderer.onFrame = { [weak self] i in self?.client?.frame(i) }
    }

    private func send(_ type: String, _ value: Any? = nil) {
        var j: [String: Any] = ["type": type]
        if let value { j["value"] = value }
        if let d = try? JSONSerialization.data(withJSONObject: j) { client?.event(d) }
    }

    func open(_ config: Data, reply: @escaping (String?) -> Void) {
        queue.async { reply(self.openNow(config)) }
    }

    private func openNow(_ config: Data) -> String? {
        let cfg = (try? JSONSerialization.jsonObject(with: config)) as? [String: Any] ?? [:]
        guard let lib = StreamMPVLib.shared else { return StreamMPVLib.loadError ?? "libmpv missing" }
        guard let h = lib.create() else { return "mpv_create failed" }
        let volume = (cfg["volume"] as? NSNumber)?.intValue ?? 100
        let muted = (cfg["muted"] as? NSNumber)?.boolValue ?? false
        let opts: [(String, String)] = [
            ("vo", "libmpv"), ("hwdec", "videotoolbox"), ("config", "no"), ("terminal", "no"),
            ("input-default-bindings", "no"), ("input-vo-keyboard", "no"), ("input-builtin-bindings", "no"),
            ("osc", "no"), ("load-scripts", "no"), ("ytdl", "no"), ("load-stats-overlay", "no"), ("load-console", "no"),
            ("load-auto-profiles", "no"), ("load-select", "no"), ("load-commands", "no"), ("load-positioning", "no"),
            ("load-context-menu", "no"), ("idle", "yes"), ("keep-open", "yes"), ("audio-client-name", "Stream"),
            // Memory: a modest read-ahead cache instead of mpv's 150 MB + 50 MB default.
            ("cache", "yes"), ("demuxer-max-bytes", "48MiB"), ("demuxer-max-back-bytes", "4MiB"), ("cache-secs", "90"),
            // Simple scaling: no full-window intermediate render buffers (~90 MB less GPU memory).
            ("profile", "fast"),
            ("network-timeout", "30"), ("sub-auto", "no"), ("audio-file-auto", "no"), ("cover-art-auto", "no"),
            ("user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"),
            ("volume", String(volume)), ("volume-max", "100"), ("mute", muted ? "yes" : "no"),
            ("sub-font-size", "44"), ("sub-border-size", "2.5"), ("sub-shadow-offset", "1"),
            ("screenshot-format", "png"),
        ]
        for (k, v) in opts { _ = lib.setOptionString(h, k, v) }
        for kv in ((cfg["overrides"] as? String) ?? "").split(separator: ";") {
            let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
            if p.count == 2 { _ = lib.setOptionString(h, p[0], p[1]) }
        }
        guard lib.initialize(h) >= 0 else { lib.terminateDestroy(h); return "mpv_initialize failed" }
        guard renderer.attach(lib, h) else { lib.terminateDestroy(h); return "couldn't set up video drawing" }
        self.lib = lib
        ctx = h
        if let w = (cfg["width"] as? NSNumber)?.intValue, let hh = (cfg["height"] as? NSNumber)?.intValue { renderer.setPixelSize(w, hh) }
        _ = lib.requestLogMessages(h, "warn")
        for (name, fmt) in [("pause", MPV_FORMAT_FLAG), ("paused-for-cache", MPV_FORMAT_FLAG),
                            ("cache-buffering-state", MPV_FORMAT_INT64), ("eof-reached", MPV_FORMAT_FLAG),
                            ("duration", MPV_FORMAT_DOUBLE), ("track-list/count", MPV_FORMAT_INT64)] {
            _ = lib.observeProperty(h, 0, name, fmt)
        }
        lib.setWakeupCallback(h, { p in
            guard let p else { return }
            let me = Unmanaged<StreamEngine>.fromOpaque(p).takeUnretainedValue()
            me.queue.async { me.drain() }
        }, Unmanaged.passUnretained(self).toOpaque())
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.pushState() }
        t.resume()
        timer = t
        return nil
    }

    func load(_ request: Data) {
        queue.async {
            guard let lib = self.lib, let h = self.ctx,
                  let r = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any], let url = r["url"] as? String else { return }
            var fields: [String] = []
            for (k, v) in (r["headers"] as? [String: String]) ?? [:] {
                if k.lowercased() == "user-agent" { _ = lib.setPropertyString(h, "user-agent", v) }
                else { fields.append("\(k): \(v)".replacingOccurrences(of: ",", with: "\\,")) }
            }
            _ = lib.setPropertyString(h, "http-header-fields", fields.joined(separator: ","))
            let start = (r["start"] as? NSNumber)?.doubleValue ?? 0
            _ = lib.setPropertyString(h, "start", start > 1 ? String(format: "%.2f", start) : "none")
            self.commandNow(["loadfile", url, "replace"], 0)
        }
    }

    func command(_ args: [String], reply: UInt64) { queue.async { self.commandNow(args, reply) } }

    private func commandNow(_ args: [String], _ reply: UInt64) {
        guard let lib, let h = ctx else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer { for p in cargs where p != nil { free(UnsafeMutablePointer(mutating: p)) } }
        _ = cargs.withUnsafeMutableBufferPointer { lib.commandAsync(h, reply, $0.baseAddress) }
    }

    func setProperty(_ name: String, value: String) {
        queue.async {
            guard let lib = self.lib, let h = self.ctx else { return }
            _ = lib.setPropertyString(h, name, value)
            self.pushState()
        }
    }

    func resize(width: Int, height: Int) { renderer.setPixelSize(width, height) }

    func shutdown(reply: @escaping () -> Void) {
        queue.async {
            self.timer?.cancel()
            if let lib = self.lib, let h = self.ctx {
                lib.setWakeupCallback(h, nil, nil)
                self.renderer.detach()
                lib.terminateDestroy(h)
            }
            self.ctx = nil
            reply()
            // Nothing is reused: the process ends and macOS takes back every page.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { exit(0) }
        }
    }

    // MARK: properties

    private func string(_ n: String) -> String? {
        guard let lib, let h = ctx, let p = lib.getPropertyString(h, n) else { return nil }
        defer { lib.free(p) }
        return String(cString: p)
    }
    private func double(_ n: String) -> Double? {
        guard let lib, let h = ctx else { return nil }
        var v: Double = 0
        return lib.getProperty(h, n, MPV_FORMAT_DOUBLE, &v) >= 0 ? v : nil
    }
    private func int(_ n: String) -> Int? {
        guard let lib, let h = ctx else { return nil }
        var v: Int64 = 0
        return lib.getProperty(h, n, MPV_FORMAT_INT64, &v) >= 0 ? Int(v) : nil
    }
    private func flag(_ n: String) -> Bool? {
        guard let lib, let h = ctx else { return nil }
        var v: Int32 = 0
        return lib.getProperty(h, n, MPV_FORMAT_FLAG, &v) >= 0 ? v != 0 : nil
    }

    private func pushState() {
        guard ctx != nil else { return }
        var s: [String: Any] = [:]
        for n in ["time-pos", "duration", "demuxer-cache-duration"] { if let v = double(n) { s[n] = v } }
        for n in ["width", "height", "track-list/count"] { if let v = int(n) { s[n] = v } }
        for n in ["mute", "pause"] { if let v = flag(n) { s[n] = v } }
        if let v = string("hwdec-current") { s["hwdec-current"] = v }
        let n = int("track-list/count") ?? 0
        s["tracks"] = (0..<n).compactMap { i -> [String: Any]? in
            let p = "track-list/\(i)/"
            guard let id = int(p + "id"), let type = string(p + "type") else { return nil }
            var t: [String: Any] = ["id": id, "type": type, "selected": flag(p + "selected") ?? false, "external": flag(p + "external") ?? false]
            if let v = string(p + "title") { t["title"] = v }
            if let v = string(p + "lang") { t["lang"] = v }
            if let v = string(p + "codec") { t["codec"] = v }
            if let v = string(p + "external-filename") { t["externalFile"] = v }
            return t
        }
        s["log"] = Array(log.suffix(8))
        guard let d = try? JSONSerialization.data(withJSONObject: s) else { return }
        client?.state(d)
    }

    private func drain() {
        guard let lib, let h = ctx else { return }
        while let evp = lib.waitEvent(h, 0) {
            let ev = evp.pointee
            if ev.event_id == MPV_EVENT_NONE { break }
            switch ev.event_id {
            case MPV_EVENT_FILE_LOADED: pushState(); send("loaded")
            case MPV_EVENT_PLAYBACK_RESTART: send("restarted")
            case MPV_EVENT_END_FILE:
                if let d = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee, d.reason == MPV_END_FILE_REASON_ERROR {
                    let msg = lib.errorString(d.error).map { String(cString: $0) } ?? "error"
                    send("failed", msg + (log.last.map { " — \($0)" } ?? ""))
                }
            case MPV_EVENT_COMMAND_REPLY:
                if ev.error < 0, ev.reply_userdata != 0 { send("commandFailed", Int(ev.reply_userdata)) }
            case MPV_EVENT_LOG_MESSAGE:
                if let m = ev.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee, let t = m.text {
                    log.append("[\(m.prefix.map { String(cString: $0) } ?? "")] \(String(cString: t).trimmingCharacters(in: .whitespacesAndNewlines))")
                    if log.count > 40 { log.removeFirst(log.count - 40) }
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let p = ev.data?.assumingMemoryBound(to: mpv_event_property.self).pointee, let cname = p.name, let data = p.data else { break }
                switch (String(cString: cname), p.format) {
                case ("pause", MPV_FORMAT_FLAG): send("pause", data.load(as: Int32.self) != 0)
                case ("paused-for-cache", MPV_FORMAT_FLAG): send("buffering", data.load(as: Int32.self) != 0)
                case ("cache-buffering-state", MPV_FORMAT_INT64): send("cache", Int(data.load(as: Int64.self)))
                case ("eof-reached", MPV_FORMAT_FLAG): send("eof", data.load(as: Int32.self) != 0)
                case ("duration", MPV_FORMAT_DOUBLE): send("duration", data.load(as: Double.self))
                case ("track-list/count", MPV_FORMAT_INT64): pushState(); send("tracks")
                default: break
                }
            default: break
            }
        }
    }
}
