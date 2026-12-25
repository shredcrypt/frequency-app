import AppKit
import WebKit

/// An invisible panel. It cannot become the active window, so a background page cannot take the keys
/// you are typing or cover what you are looking at.
final class AgentPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AgentPage: NSObject {
    private var panel: AgentPanel?
    /// The offscreen home of the web view. Always 1100×800, so the page lays out the same wherever you look at it.
    private var home: NSView?
    var web: WKWebView?
    private weak var run: AgentRun?
    /// Set while the Background task window is showing this page.
    private(set) weak var viewer: NSView?

    /// True once this page was handed to the browser as a tab ("your turn" for Profile 3 / Profile 4).
    /// From then on the tab owns the view: this object only reads it, and never moves or closes it.
    private(set) var adopted = false

    /// likeATab: built with everything a browser tab's page has, so it can become one as it is.
    func load(_ url: URL, for run: AgentRun, store: WKWebsiteDataStore, timeout: TimeInterval, likeATab: Bool = false, isolatedTunnel: Bool = false) async throws {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        let isolated = isolatedTunnel || run.target.isolatedTunnel || !store.proxyConfigurations.isEmpty
        if !TunnelManager.hardenWebConfiguration(cfg, isolatedTunnel: isolated) {
            throw NSError(domain: "Frequency.VPN", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Frequency can't switch off the parts of web pages that could show your Mac's address on this macOS version, so this account wasn't opened."
            ])
        }
        if likeATab {
            // Its own pool, like every tab: when the tab goes, its processes go with it.
            cfg.processPool = WKProcessPool()
            BrowserModel.shared.prepareTabConfiguration(cfg)
        }
        func blank() -> FrequencyWebView {
            let w = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), configuration: cfg)
            w.customUserAgent = SafariIdentity.userAgent
            return w
        }
        var web = blank()
        if isolated {
            var leaks = await TunnelManager.verifyRuntimeIsolation(on: web)
            if leaks == .noAnswer { // that page's process died: once more with a new one
                web = blank()
                leaks = await TunnelManager.verifyRuntimeIsolation(on: web)
            }
            if leaks != .safe {
                close()
                throw NSError(domain: "Frequency.VPN", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: leaks == .exposed
                        ? "Frequency can't switch off the parts of web pages that could show your Mac's address on this macOS version, so this account wasn't opened."
                        : "The page stopped before Frequency could check that it stays inside the VPN tunnel, so nothing was loaded. Try again."
                ])
            }
        }
        // That took a moment. A pause, or a tunnel that dropped or clashed meanwhile, still stops it here, before anything is loaded.
        if isolated { try await run.gate() }
        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let panel = AgentPanel(contentRect: NSRect(x: screen.minX, y: screen.minY, width: 1100, height: 800),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.alphaValue = 0
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        let home = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800))
        web.autoresizingMask = [.width, .height]
        home.addSubview(web)
        panel.contentView = home
        self.home = home
        // On screen but invisible, and a nonactivating panel, so WebKit can load without Frequency coming forward.
        panel.orderFrontRegardless()
        self.panel = panel
        self.web = web
        self.run = run
        run.task.setPage(self)
        web.navigationDelegate = run
        web.uiDelegate = run
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // Stored before the load, so a fast page cannot finish first.
            run.beginLoad(cont, timeout: timeout)
            if let html = Self.checkHTML, AppHome.isTestApp(AppHome.bundleID) { web.loadHTMLString(html, baseURL: Self.checkURL ?? url) }
            else { web.load(isolated ? TunnelManager.makeIsolatedRequest(url: url) : URLRequest(url: url)) }
        }
    }

    /// Checks only (the test app): this page is shown instead of the real site, so no check touches Instagram.
    static var checkHTML: String?
    static var checkURL: URL?
    /// Checks only: the next address never arrives, like a connection that stalls.
    static var checkStall = false

    /// Loads another address in the same page. `fresh`: from the site itself, not from a saved copy.
    func navigate(_ url: URL, timeout: TimeInterval, fresh: Bool = false) async throws {
        guard let web, let run else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let check = AppHome.isTestApp(AppHome.bundleID) ? Self.checkHTML : nil, stall = check != nil && Self.checkStall
            run.beginLoad(cont, timeout: stall ? 1 : timeout)
            if stall { return }
            let isolated = run.target.isolatedTunnel || !web.configuration.websiteDataStore.proxyConfigurations.isEmpty
            if let check { web.loadHTMLString(check, baseURL: url) }
            else {
                let policy: URLRequest.CachePolicy = fresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
                web.load(isolated ? TunnelManager.makeIsolatedRequest(url: url, cachePolicy: policy) : URLRequest(url: url, cachePolicy: policy))
            }
        }
    }

    /// What the page shows, for deciding whether only a person can get past it.
    func signs() async -> AgentJob.PageSigns {
        var signs = AgentJob.PageSigns(url: web?.url?.absoluteString ?? "",
                                       title: (try? await title()) ?? "",
                                       text: (try? await text()) ?? "")
        let js = """
        (() => {
          const seen = (sel, w, h) => Array.from(document.querySelectorAll(sel)).some(e => {
            const r = e.getBoundingClientRect(), s = getComputedStyle(e);
            return r.width >= w && r.height >= h && s.visibility !== 'hidden' && s.display !== 'none'
              && !e.closest('.grecaptcha-badge');
          });
          return JSON.stringify({
            password: seen('input[type="password"]', 20, 10),
            code: seen('input[autocomplete="one-time-code"]', 10, 10),
            captcha: seen('iframe[src*="recaptcha/api2/anchor"], iframe[src*="recaptcha/api2/bframe"], iframe[src*="recaptcha/enterprise"], iframe[src*="hcaptcha.com"], iframe[src*="challenges.cloudflare.com"], iframe[src*="arkoselabs"], iframe[src*="funcaptcha"]', 200, 40)
          });
        })()
        """
        if let raw = try? await web?.evaluateJavaScript(js) as? String, let data = raw.data(using: .utf8),
           let found = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] {
            signs.passwordBox = found["password"] ?? false
            signs.codeBox = found["code"] ?? false
            signs.captchaBox = found["captcha"] ?? false
        }
        return signs
    }

    func click(_ label: String, until deadline: Date) async throws -> Bool {
        let js = Self.clickJS(label)
        var deadline = deadline
        while Date() < deadline {
            deadline += try await run?.gate() ?? 0
            try run?.mayPress(self)
            if let raw = try? await web?.evaluateJavaScript(js) as? String, raw == "ok" { return true }
            try await Task.sleep(for: .milliseconds(400))
        }
        return false
    }

    /// A real mouse click in the middle of the element, sent straight to the web view. WebKit treats it as the
    /// person's own click (event.isTrusted), which some sites require. The panel stays invisible and never
    /// becomes active, and the person's mouse is not moved. Returns nil on success, or a short reason.
    /// `about`: called once, right before the click and after every check. If it says no, nothing is clicked.
    func nativeClick(_ raw: String, until deadline: Date, about: (() -> Bool)? = nil) async throws -> String? {
        guard let web else { return "the page is gone" }
        let target = AgentJob.clickTarget(raw)
        let data = try? JSONSerialization.data(withJSONObject: [target.selector, target.text])
        let args = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\",\"\"]"
        let js = """
        (() => {
          const [sel, want] = \(args);
          let list;
          try { list = Array.from(document.querySelectorAll(sel)); } catch (e) { return 'bad selector'; }
          const el = list.find(e => {
            if (want && (e.innerText || '').trim() !== want) return false;
            const r = e.getBoundingClientRect();
            return r.width >= 2 && r.height >= 2;
          });
          if (!el) return 'missing';
          if (el.disabled || el.getAttribute('aria-disabled') === 'true') return 'disabled';
          el.scrollIntoView({block: 'center', inline: 'center'});
          let r = el.getBoundingClientRect();
          if (r.top < 0 || r.bottom > innerHeight) {
            // Some pages ignore scrollIntoView; move the page itself, then any scrolling box around the element.
            window.scrollBy(0, r.top + r.height / 2 - innerHeight / 2);
            for (let p = el.parentElement; p; p = p.parentElement) {
              if (p.scrollHeight > p.clientHeight + 4) p.scrollTop += el.getBoundingClientRect().top - innerHeight / 2;
            }
            r = el.getBoundingClientRect();
          }
          const x = r.left + r.width / 2, y = r.top + r.height / 2;
          if (x < 0 || y < 0 || x > innerWidth || y > innerHeight) return 'offscreen';
          const hit = document.elementFromPoint(x, y);
          if (!hit || !(el === hit || el.contains(hit) || hit.contains(el))) return 'covered';
          return JSON.stringify({x, y});
        })()
        """
        var last = "missing"
        var deadline = deadline
        while Date() < deadline {
            deadline += try await run?.gate() ?? 0
            let raw = (try? await web.evaluateJavaScript(js) as? String) ?? "missing"
            if raw.hasPrefix("{"), let d = raw.data(using: .utf8),
               let p = try? JSONSerialization.jsonObject(with: d) as? [String: Double],
               let x = p["x"], let y = p["y"] {
                // Paused while the button was being looked up: nothing is clicked until Done.
                if run?.held == true { continue }
                try run?.mayPress(self)   // the page may have moved to Instagram while this waited
                if let about, !about() { return "Frequency couldn't save that it was about to" }
                return sendClick(web, cssX: x, cssY: y) ? nil : "the page has no window"
            }
            last = raw
            if raw == "bad selector" { return raw }
            try await Task.sleep(for: .milliseconds(400))
        }
        switch last {
        case "disabled": return "the button stayed greyed out"
        case "offscreen": return "it couldn't be scrolled into view"
        case "covered": return "something else was on top of it"
        default: return "it was not on the page"
        }
    }

    private func sendClick(_ web: WKWebView, cssX: Double, cssY: Double) -> Bool {
        guard let window = web.window else { return false }
        let zoom = web.pageZoom * web.magnification
        let vx = cssX * zoom
        let vy = web.isFlipped ? cssY * zoom : web.bounds.height - cssY * zoom
        let point = web.convert(NSPoint(x: vx, y: vy), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseUp ? 0 : 1)
        }
        guard let move = event(.mouseMoved), let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return false }
        web.mouseMoved(with: move)
        web.mouseDown(with: down)
        web.mouseUp(with: up)
        return true
    }

    func text() async throws -> String {
        let raw = try await web?.evaluateJavaScript("(document.body && document.body.innerText || '').slice(0, 80000)") as? String
        return raw ?? ""
    }

    func title() async throws -> String {
        (try await web?.evaluateJavaScript("document.title || ''") as? String) ?? ""
    }

    func script(_ source: String) async throws -> String {
        let wrapped = "(() => { try { const v = (\(source)); const s = JSON.stringify(v === undefined ? null : v); return (s || 'null').slice(0, 80000); } catch (e) { return JSON.stringify({error: String(e)}); } })()"
        return (try await web?.evaluateJavaScript(wrapped) as? String) ?? ""
    }

    /// "Your turn" in a tab: the page leaves its invisible home for good. The caller gives the
    /// view to the browser next. Returns nil if there is no page to hand over.
    func handToTab() -> FrequencyWebView? {
        guard let view = web as? FrequencyWebView, !adopted else { return nil }
        if let viewer = viewer as? AgentViewerView { detach(from: viewer) }
        adopted = true
        view.removeFromSuperview()
        view.pageZoom = 1
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        home = nil
        run?.task.setPage(self)   // the Background task window stops showing it
        return view
    }

    /// Stops using a page that is now a tab. The tab and its page stay exactly as they are.
    func letGo() {
        guard adopted else { return }
        adopted = false
        web = nil
        viewer = nil
        run?.task.setPage(nil)
        run = nil
    }

    /// The tab was closed or put to sleep: there is nothing left to read.
    func tabPageGone() {
        guard adopted else { return }
        web = nil
    }

    func close() {
        if adopted { return letGo() }
        web?.stopLoading()
        web?.navigationDelegate = nil
        web?.uiDelegate = nil
        web?.removeFromSuperview()
        web?.pageZoom = 1
        panel?.orderOut(nil)
        panel?.contentView = nil
        home = nil
        viewer = nil
        web = nil
        panel = nil
        run?.task.setPage(nil)
    }

    // MARK: Watching

    /// Lets the Background task window show this page. The page keeps its 1100×800 layout: the view is
    /// shrunk with page zoom, so the job's clicks and reads see the same page as before.
    func attach(to viewer: AgentViewerView) {
        // A page that became a tab stays in its tab: showing it here would pull it out of there.
        guard let web, !adopted else { return }
        self.viewer = viewer
        web.removeFromSuperview()
        web.autoresizingMask = []
        viewer.host(web)
        viewer.page = self
    }

    /// Puts the page back offscreen. Safe to call twice, or after the job has ended.
    func detach(from viewer: AgentViewerView) {
        guard self.viewer === viewer else { return }
        self.viewer = nil
        viewer.page = nil
        guard let web, let home else { return }
        web.removeFromSuperview()
        web.pageZoom = 1
        web.frame = home.bounds
        web.autoresizingMask = [.width, .height]
        home.addSubview(web)
    }

    /// A small still of the page. Nil if the page does not answer within 2 seconds.
    func snapshotImage(width: CGFloat) async -> NSImage? {
        guard let web else { return nil }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(width))
        return await withCheckedContinuation { (cont: CheckedContinuation<NSImage?, Never>) in
            let once = SnapshotOnce(cont)
            web.takeSnapshot(with: config) { img, _ in
                MainActor.assumeIsolated { once.finish(img) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                once.finish(nil)
            }
        }
    }

    /// The same still as JPEG bytes (about 40 KB), for keeping after the page is gone.
    func snapshotJPEG(width: CGFloat) async -> Data? {
        guard let image = await snapshotImage(width: width),
              let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else {
            AppLog.write("agent: no picture of the page this time")
            return nil
        }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    private static func clickJS(_ label: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [label])
        let encoded = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return """
        (() => {
          const want = \(encoded)[0].trim().toLowerCase();
          const all = Array.from(document.querySelectorAll('a,button,[role="tab"],[role="button"],label,span,div,li'));
          let best = null, bestLen = 100000, exact = false;
          for (const el of all) {
            const t = (el.innerText || '').trim().toLowerCase();
            if (!t || t.length > 80) continue;
            const r = el.getClientRects();
            if (!r.length || r[0].width < 2 || r[0].height < 2) continue;
            const isExact = t === want;
            const isPart = !isExact && t.includes(want);
            if (!isExact && !isPart) continue;
            if (exact && !isExact) continue;
            if (isExact && !exact) { best = el; bestLen = t.length; exact = true; continue; }
            if (t.length < bestLen) { best = el; bestLen = t.length; }
          }
          if (!best) return 'missing';
          best.click();
          return 'ok';
        })()
        """
    }
}

@MainActor
private final class SnapshotOnce {
    private var cont: CheckedContinuation<NSImage?, Never>?
    init(_ cont: CheckedContinuation<NSImage?, Never>) { self.cont = cont }
    func finish(_ image: NSImage?) {
        cont?.resume(returning: image)
        cont = nil
    }
}

enum AgentPageError: LocalizedError {
    case timedOut
    var errorDescription: String? { "the page took too long" }
}
