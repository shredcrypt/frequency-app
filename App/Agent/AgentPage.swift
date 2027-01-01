import AppKit
import WebKit

/// An invisible panel. It cannot become the active window, so a background page cannot take the keys
/// you are typing or cover what you are looking at.
final class AgentPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// WebKit passes mouse moves on only to a page in an active window. This lets the page react to the AI's mouse;
    /// macOS still gives every key you type to the window you are using.
    var hearsTheMouse = false
    override var isKeyWindow: Bool { hearsTheMouse || super.isKeyWindow }
}

/// The AI's mouse arrow on a page you watch. Your own clicks go straight through it.
final class AgentPointer: NSImageView {
    init() {
        super.init(frame: NSRect(origin: .zero, size: NSCursor.arrow.image.size))
        image = NSCursor.arrow.image
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class AgentPage: NSObject {
    private var panel: AgentPanel?
    /// The offscreen home of the web view. Always 1100×800, so the page lays out the same wherever you look at it.
    private var home: NSView?
    var web: WKWebView?
    private weak var run: AgentRun?
    /// Set while this page loads on the low-power cores.
    private(set) var quiet: QuietLoad?
    /// Set while the Background task window is showing this page.
    private(set) weak var viewer: NSView?

    /// True once this page was handed to the browser as a tab ("your turn" for Profile 3 / Profile 4).
    /// From then on the tab owns the view: this object only reads it, and never moves or closes it.
    private(set) var adopted = false

    /// likeATab: built with everything a browser tab's page has, so it can become one as it is.
    /// gently: on the low-power cores until the page has drawn itself (QuietLoad).
    /// mayBeSlow: a plain read, so EnergyBudget may slow it too. Anything that sends or waits for you never is.
    func load(_ url: URL, for run: AgentRun, store: WKWebsiteDataStore, timeout: TimeInterval, likeATab: Bool = false, isolatedTunnel: Bool = false, gently: Bool = false, mayBeSlow: Bool = false) async throws {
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
            w.use = mayBeSlow ? .taskReads : .taskActs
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
        panel.hearsTheMouse = AgentRules.current.glide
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
        let gentle = gently && viewer == nil ? QuietLoad(web) : nil
        quiet = gentle
        if gentle == nil { QuietLoad.noteFastLoad(); web.loadsAtFullSpeed = true }
        // The gentle seconds are on top: a page never has less time to load than it had before.
        let timeout = timeout + (gentle == nil ? 0 : QuietLoad.most)
        defer { endQuiet("the load was over"); web.loadsAtFullSpeed = false }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // Stored before the load, so a fast page cannot finish first.
            run.beginLoad(cont, timeout: timeout)
            if let html = Self.checkHTML, AppHome.isTestApp(AppHome.bundleID) { web.loadHTMLString(html, baseURL: Self.checkURL ?? url) }
            else { web.load(isolated ? TunnelManager.makeIsolatedRequest(url: url) : URLRequest(url: url)) }
        }
        await gentle?.settle { self.web === web && !self.adopted }
    }

    /// Someone sees a small picture of this page (the toolbar's preview, the task card): full speed from now on.
    func someoneIsLooking() { endQuiet("you are looking at it") }

    private func endQuiet(_ why: String) {
        quiet?.end(why)
        quiet = nil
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

    /// Presses the button or tab that shows `label`, with the same real click as everything else. Something that is
    /// there but can't be reached with the mouse for 4 seconds (under a banner, outside the page) is pressed by the
    /// page itself (unless that is switched off in Settings). Returns nil on success, or a short reason.
    func click(_ label: String, until deadline: Date) async throws -> String? {
        try await pressWhenReady(Self.labelJS(label, aim: Self.aimJS()), until: deadline, pageMayPress: AgentRules.current.covered)
    }

    /// A real mouse click on the element (in the middle, or near it with "Move like a real hand"), sent straight to the web view. WebKit treats it as the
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
          \(Self.aimJS())
          const [sel, want] = \(args);
          let list;
          try { list = Array.from(document.querySelectorAll(sel)); } catch (e) { return 'bad selector'; }
          const el = list.find(e => {
            if (want && (e.innerText || '').trim() !== want) return false;
            const r = e.getBoundingClientRect();
            return r.width >= 2 && r.height >= 2;
          });
          return el ? aim(el) : 'missing';
        })()
        """
        return try await pressWhenReady(js, until: deadline, about: about)
    }

    /// The one place that presses anything on a page. `find` is JavaScript that answers with the point to click, or
    /// with a word for why it can't be clicked yet.
    private func pressWhenReady(_ find: String, until deadline: Date, pageMayPress: Bool = false, about: (() -> Bool)? = nil) async throws -> String? {
        guard let web else { return "the page is gone" }
        var last = "missing"
        var deadline = deadline
        var unreachable = 0, trips = 0
        while Date() < deadline {
            deadline += try await run?.gate() ?? 0
            let raw = (try? await web.evaluateJavaScript(find) as? String) ?? "missing"
            if raw.hasPrefix("{"), let d = raw.data(using: .utf8),
               let p = try? JSONSerialization.jsonObject(with: d) as? [String: Double],
               let x = p["x"], let y = p["y"] {
                // Paused while the button was being looked up: nothing is clicked until Done.
                if run?.held == true { continue }
                try run?.mayPress(self)   // the page may have moved to Instagram while this waited
                // First the mouse goes there, then the button is looked up again: it can have moved, gone, or been
                // paused on the way. A button that keeps moving is followed three times.
                // The way there doesn't count as time the button had to show up.
                let left = Date(), size = CGSize(width: p["w"] ?? 0, height: p["h"] ?? 0)
                let button = CGRect(x: (p["cx"] ?? x) - size.width / 2, y: (p["cy"] ?? y) - size.height / 2, width: size.width, height: size.height)
                if trips < 3, try await glide(web, to: CGPoint(x: x, y: y), button: button) {
                    trips += 1
                    deadline += Date().timeIntervalSince(left)
                    continue
                }
                if let about, !about() { return "Frequency couldn't save that it was about to" }
                return await sendClick(web, cssX: x, cssY: y) ? nil : "the page has no window"
            }
            if raw == "scrolling" {
                last = "offscreen"
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            last = raw
            if raw == "bad selector" { return raw }
            unreachable = raw == "covered" || raw == "offscreen" ? unreachable + 1 : 0
            if pageMayPress, unreachable >= 10, run?.held != true {
                try run?.mayPress(self)
                let done = try? await web.evaluateJavaScript("(() => { const el = window.__fqStep; if (!el || !el.isConnected) return 'gone'; el.click(); return 'ok'; })()") as? String
                if done == "ok" {
                    AppLog.write("agent: a step was \(raw), so the page pressed it itself")
                    return nil
                }
                unreachable = 0
            }
            stayThere(web)
            try await Task.sleep(for: .milliseconds(400))
        }
        switch last {
        case "disabled": return "the button stayed greyed out"
        case "offscreen": return "it couldn't be scrolled into view"
        case "covered": return "something else was on top of it"
        default: return Self.notThere
        }
    }

    static let notThere = "it was not on the page"

    /// Scrolls to an element and answers with where to click, or with why the mouse can't reach it.
    /// "Move like a real hand": not always the exact middle, but only where the same button is under the mouse.
    /// "Scroll smoothly": the page scrolls like with a finger, and only when the button isn't in view yet. If the
    /// page doesn't follow, it is moved there at once, as without it.
    private static func aimJS() -> String {
        let rules = AgentRules.current, hand = rules.glide && rules.wobble
        func off(_ most: Double) -> Double { hand ? (Double.random(in: -most...most) + Double.random(in: -most...most)) / 2 : 0 }
        return "const SPOT = [\(off(0.6)), \(off(0.5))], SMOOTH = \(rules.scroll);\n" + aimSource
    }

    private static let aimSource = """
    const reach = el => {
      const r = el.getBoundingClientRect(), cx = r.left + r.width / 2, cy = r.top + r.height / 2;
      if (cx < 0 || cy < 0 || cx > innerWidth || cy > innerHeight) return 'offscreen';
      const hit = document.elementFromPoint(cx, cy);
      if (!hit || !(el === hit || el.contains(hit) || hit.contains(el))) return 'covered';
      let x = cx, y = cy;
      const part = e => e && (e.closest('button,a,input,textarea,label,[role="tab"],[role="button"],[contenteditable="true"]') || e);
      const nx = cx + Math.max(-60, Math.min(60, SPOT[0] * r.width / 2)), ny = cy + Math.max(-30, Math.min(30, SPOT[1] * r.height / 2));
      if (nx > 0 && ny > 0 && nx < innerWidth && ny < innerHeight) {
        const near = document.elementFromPoint(nx, ny);
        if (near && part(near) === part(hit)) { x = nx; y = ny; }
      }
      return JSON.stringify({x, y, cx, cy, w: r.width, h: r.height});
    };
    const aim = el => {
      // The words of a greyed-out button can be an element of their own.
      const button = el.closest('button,a,[role="tab"],[role="button"]');
      for (const e of [el, button]) if (e && (e.disabled || e.getAttribute('aria-disabled') === 'true')) return 'disabled';
      if (SMOOTH) {
        const at = el.getBoundingClientRect(), now = Date.now(), s = window.__fqScroll, seen = reach(el);
        // A page that draws the button anew while it scrolls has the same button.
        if (s && (s.el === el || (!s.el.isConnected && now - s.from < 5000))) {
          s.el = el;
          const still = Math.abs(s.x - at.left) < 1 && Math.abs(s.y - at.top) < 1;
          s.x = at.left; s.y = at.top;
          if (now - s.from < 300 || (!still && now - s.from < 2500)) return 'scrolling';
        } else if (seen[0] !== '{') {
          window.__fqScroll = {el, x: at.left, y: at.top, from: now};
          el.scrollIntoView({behavior: 'smooth', block: 'center', inline: 'center'});
          return 'scrolling';
        }
        if (seen[0] === '{') return seen;
      }
      el.scrollIntoView({block: 'center', inline: 'center'});
      const r = el.getBoundingClientRect();
      if (r.top < 0 || r.bottom > innerHeight) {
        // Some pages ignore scrollIntoView; move the page itself, then any scrolling box around the element.
        window.scrollBy(0, r.top + r.height / 2 - innerHeight / 2);
        for (let p = el.parentElement; p; p = p.parentElement) {
          if (p.scrollHeight > p.clientHeight + 4) p.scrollTop += el.getBoundingClientRect().top - innerHeight / 2;
        }
      }
      return reach(el);
    };
    """

    /// The one way anything is typed on a page: into the box that has the cursor, as real key input, so the page
    /// hears it like typing. Letter by letter, or all at once when that is switched off in Settings. `still` is
    /// JavaScript that says whether the cursor is in the right box; it is asked before every letter, and a pause
    /// holds the next letter. False when the cursor or the page has gone; some of the text can be there then.
    func typeText(_ text: String, still: String) async throws -> Bool {
        func here() async -> Bool { (try? await web?.evaluateJavaScript(still) as? Bool) == true }
        guard takeCursor(), await here() else { return false }
        let rules = AgentRules.current
        guard rules.letters, text.count > 1 else {
            web?.insertText(text)
            return web != nil
        }
        if rules.pauses { try await Task.sleep(for: .milliseconds(Int.random(in: 150...450))) }
        var rng = SystemRandomNumberGenerator()
        let began = Date()
        var due = 0.0
        for (letter, wait) in zip(text, TypingRhythm.waits(text, using: &rng)) {
            repeat {
                due += try await run?.gate() ?? 0
                guard await here() else { return false }
            } while run?.held == true
            guard let web else { return false }
            web.insertText(String(letter))
            due += wait
            let left = began.addingTimeInterval(due).timeIntervalSinceNow
            if left > 0 { try await Task.sleep(for: .seconds(left)) }
        }
        return true
    }

    /// Keys go to the page from here on. False when the page has gone.
    func takeCursor() -> Bool {
        guard let web else { return false }
        // In the Background task window you may be typing a note; that keeps the cursor.
        if !(web.window?.firstResponder is NSText) { web.window?.makeFirstResponder(web) }
        return true
    }

    /// Clicks a text box, replaces what is in it and looks whether the page kept it. `shown` is what the box holds
    /// afterwards (a page may write 1000 as 1,000); `problem` is a short reason, with nothing else pressed.
    func type(_ text: String, into selector: String, until deadline: Date) async throws -> (shown: String, problem: String?) {
        if let why = try await nativeClick(selector + "|", until: deadline) { return ("", why) }
        // Finds the box that has the cursor, and only if it is the one that was asked for.
        let quoted = (try? JSONSerialization.data(withJSONObject: [selector])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        let box = """
          const a = document.activeElement, want = \(quoted)[0];
          const mine = a && a !== document.body && (a.closest(want) || (a.isContentEditable && a.querySelector(want)));
          const plain = a && (a.tagName === 'TEXTAREA' || a.tagName === 'INPUT');
          const kinds = ['text', 'search', 'email', 'tel', 'url', 'number'];
        """
        let ready = """
        (() => { \(box)
          if (!mine) return 'no cursor';
          if (a.type === 'password') return 'password';
          if (a.readOnly || !(a.isContentEditable || a.tagName === 'TEXTAREA' || (a.tagName === 'INPUT' && kinds.includes(a.type)))) return 'not text';
          if (plain) a.select(); else if ((a.innerText || '').trim()) getSelection().selectAllChildren(a);
          return 'ok';
        })()
        """
        var state = "no cursor"
        for _ in 0..<12 {
            _ = try await run?.gate()
            state = (try? await web?.evaluateJavaScript(ready) as? String) ?? "no cursor"
            if state != "no cursor" { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        switch state {
        case "ok": break
        case "password": return ("", "it is a password box, and only you type passwords")
        case "not text": return ("", "it is not a box for text")
        default: return ("", "the box didn't take the cursor")
        }
        try await Task.sleep(for: .milliseconds(100))   // the page hears about a selection a moment later
        _ = try await run?.gate()
        try run?.mayPress(self)
        var shown = ""
        // The cursor can have moved while this waited; then nothing more is typed.
        guard try await typeText(text, still: "(() => { \(box) return !!mine; })()") else {
            shown = (try? await web?.evaluateJavaScript("(() => { const b = document.querySelector(\(quoted)[0]); return b ? (b.value ?? b.innerText ?? '') : ''; })()") as? String) ?? ""
            return (shown, web == nil ? "the page is gone" : "the box lost the cursor")
        }
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(150))
            shown = (try? await web?.evaluateJavaScript("(() => { \(box) return mine ? (plain ? a.value : a.innerText) : ''; })()") as? String) ?? ""
            if AgentJob.typedOK(text, shown: shown) { return (shown, nil) }
        }
        return (shown, shown.isEmpty ? "the page didn't keep the text" : "the box shows something else after typing")
    }

    /// Where the mouse is on this page (in the page's own points), and the arrow drawn there.
    private var mouse: CGPoint?
    private var pointer: AgentPointer?

    private func glides(_ web: WKWebView) -> Bool {
        AgentRules.current.glide && web.window != nil
    }

    /// The AI's mouse is still where it was. When your own mouse moves, macOS can tell the page that the mouse has
    /// left, and a menu that is open under the AI's mouse closes before its button is found.
    private func stayThere(_ web: WKWebView) {
        guard glides(web), run?.held != true, let mouse, let move = mouseEvent(.mouseMoved, web, mouse) else { return }
        moveMouse(web, move)
    }

    /// Moves the mouse over the page to a point, so the page reacts to it on the way (menus that open under the
    /// mouse do). True when it had to move. The same on every site; not when it is switched off in Settings.
    private func glide(_ web: WKWebView, to end: CGPoint, button: CGRect) async throws -> Bool {
        guard glides(web) else { return false }
        let rules = AgentRules.current, zoom = web.pageZoom * web.magnification
        let page = CGSize(width: web.bounds.width / zoom, height: web.bounds.height / zoom)
        func somewhere(_ all: CGFloat) -> CGFloat { all * (rules.wobble ? .random(in: 0.25...0.75) : 0.5) }
        let start = mouse ?? CGPoint(x: somewhere(page.width), y: somewhere(page.height))
        guard mouse == nil || hypot(end.x - start.x, end.y - start.y) >= 3 else { return false }
        var rng = SystemRandomNumberGenerator()
        let way = rules.wobble ? MousePath.natural(from: start, to: end, target: button, page: page, using: &rng) : MousePath.points(from: start, to: end)
        let began = Date()
        for (i, p) in way.enumerated() {
            // Pause stops the mouse where it is.
            if run?.held == true || web.window == nil { return true }
            if let move = mouseEvent(.mouseMoved, web, p) { moveMouse(web, move) }
            mouse = p
            showPointer(web, p)
            let next = began.addingTimeInterval(Double(i + 1) / MousePath.perSecond).timeIntervalSinceNow
            if next > 0 { try await Task.sleep(for: .seconds(next)) }
        }
        // A short stop on the button before the press. The button is looked up again after it.
        if rules.pauses { try await Task.sleep(for: .milliseconds(Int.random(in: 80...280))) }
        return true
    }

    /// The arrow is drawn by Frequency on top of the page, for you, when you watch a task. It is not part of the page.
    private func showPointer(_ web: WKWebView, _ p: CGPoint) {
        let arrow = pointer ?? AgentPointer()
        if arrow.superview !== web { web.addSubview(arrow) }
        pointer = arrow
        let at = viewPoint(web, p)
        arrow.setFrameOrigin(NSPoint(x: at.x - NSCursor.arrow.hotSpot.x,
                                     y: web.isFlipped ? at.y - NSCursor.arrow.hotSpot.y : at.y - arrow.frame.height + NSCursor.arrow.hotSpot.y))
    }

    private func viewPoint(_ web: WKWebView, _ p: CGPoint) -> NSPoint {
        let zoom = web.pageZoom * web.magnification
        return NSPoint(x: p.x * zoom, y: web.isFlipped ? p.y * zoom : web.bounds.height - p.y * zoom)
    }

    /// Hands a move to whoever listens for the mouse on this page, as macOS does. WebKit listens with an object of its
    /// own, so `web.mouseMoved` alone reaches nobody (measured on macOS 27: 0 of 30 moves arrived, this way 30).
    private func moveMouse(_ web: WKWebView, _ move: NSEvent) {
        let moved = #selector(NSResponder.mouseMoved(with:))
        for area in web.trackingAreas where area.options.contains(.mouseMoved) {
            if let owner = area.owner as? NSObject, owner.responds(to: moved) { owner.perform(moved, with: move) }
        }
    }

    private func mouseEvent(_ type: NSEvent.EventType, _ web: WKWebView, _ p: CGPoint) -> NSEvent? {
        guard let window = web.window else { return nil }
        return NSEvent.mouseEvent(with: type, location: web.convert(viewPoint(web, p), to: nil), modifierFlags: [],
                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                  eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseUp ? 0 : 1)
    }

    private func sendClick(_ web: WKWebView, cssX: Double, cssY: Double) async -> Bool {
        let p = CGPoint(x: cssX, y: cssY)
        guard let move = mouseEvent(.mouseMoved, web, p), let down = mouseEvent(.leftMouseDown, web, p),
              let up = mouseEvent(.leftMouseUp, web, p) else { return false }
        moveMouse(web, move)
        web.mouseDown(with: down)
        mouse = p
        // Held for a moment, like a finger on the button. Whatever happens meanwhile, it is always let go again.
        if AgentRules.current.pauses {
            try? await Task.sleep(for: .milliseconds(Int.random(in: 55...125)))
            web.mouseUp(with: mouseEvent(.leftMouseUp, web, p) ?? up)
        } else { web.mouseUp(with: up) }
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
        endQuiet("it became a tab")
        if let viewer = viewer as? AgentViewerView { detach(from: viewer) }
        adopted = true
        pointer?.removeFromSuperview()   // it is your tab now, with your own mouse
        view.removeFromSuperview()
        view.pageZoom = 1
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        home = nil
        run?.task.setPage(self)   // the Background task window stops showing it
        return view
    }

    /// The task is about to click, type or run a script here, or someone has to do something on this page: it is never
    /// slowed from here on, so what it sends is sent as fast as ever, however long that takes.
    func acts() { (web as? FrequencyWebView)?.use = .taskActs }

    /// Stops using a page that is now a tab. The tab and its page stay exactly as they are.
    func letGo() {
        guard adopted else { return }
        adopted = false
        (web as? FrequencyWebView)?.use = .yours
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
        endQuiet("the page was closed")
        web?.stopLoading()
        web?.setAllMediaPlaybackSuspended(true)
        web?.configuration.userContentController.removeAllUserScripts()
        web?.configuration.userContentController.removeAllScriptMessageHandlers()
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
        MemoryTrim.soon(after: 0.5)
    }

    // MARK: Watching

    /// Lets the Background task window show this page. The page keeps its 1100×800 layout: the view is
    /// shrunk with page zoom, so the job's clicks and reads see the same page as before.
    func attach(to viewer: AgentViewerView) {
        // A page that became a tab stays in its tab: showing it here would pull it out of there.
        guard let web, !adopted else { return }
        endQuiet("you are watching it")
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

    /// Finds the button or tab with this text: the exact text first, then the shortest text that has it in it.
    private static func labelJS(_ label: String, aim: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [label])
        let encoded = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return """
        (() => {
          \(aim)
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
            // A wide box around a small button shows the same words; its middle can be empty. So the inner one counts.
            if (t.length < bestLen || (t.length === bestLen && best.contains(el))) { best = el; bestLen = t.length; }
          }
          if (!best) return 'missing';
          window.__fqStep = best;
          return aim(best);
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
