import AppKit
import SwiftUI
import WebKit

/// One WKWebView for reading one HTML email:
/// - page JavaScript disabled
/// - every remote load blocked until you click "Load images" (no tracking pixels)
/// - no cookies/storage (non-persistent data store)
/// - link clicks never navigate inside; you see the real URL and it opens in your browser
/// - reports the page's real height, so the email gets its own space in the conversation
///
/// One per open message: in the threaded reader two messages can be open at once, and a single
/// shared view would be pulled out of the first one and leave it blank. Created when a message is
/// opened, released 30 s after it is closed, so its WebKit process (~40–70 MB) goes away.
@MainActor
final class MailRenderer: NSObject, WKNavigationDelegate {
    private static var sharedBlockRules: WKContentRuleList?
    private static var blockRulesTask: Task<WKContentRuleList?, Never>?

    private(set) var webView: WKWebView?
    private var releaseWork: DispatchWorkItem?
    private var measureWorks: [DispatchWorkItem] = []
    private var remoteAllowed = false
    /// The height the page needs at the current width, reported after it lays out.
    var onContentHeight: ((CGFloat) -> Void)?
    /// The page itself failed to load (not a cancelled click), so the caller can show plain text.
    var onLoadFailed: ((String) -> Void)?

    private static func loadBlockRules() async -> WKContentRuleList? {
        if let sharedBlockRules { return sharedBlockRules }
        if let task = blockRulesTask { return await task.value }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            let json = #"[{"trigger":{"url-filter":"^(https?|ftp|wss?)://"},"action":{"type":"block"}}]"#
            return try? await ContentRuleCache.load(baseIdentifier: "frequency-block-remote", json: json)
        }
        blockRulesTask = task
        let result = await task.value
        if let result { sharedBlockRules = result }
        blockRulesTask = nil
        return result
    }

    func view() -> WKWebView {
        releaseWork?.cancel()
        if let webView { return webView }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        cfg.suppressesIncrementalRendering = true
        let wv = MailWebView(frame: .zero, configuration: cfg)
        WebZoom.configure(wv, key: nil) // pinch to read a large email; reset when the view is released
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        webView = wv
        return wv
    }

    func load(html: String, allowRemote: Bool) {
        let wv = view()
        Task {
            await applyRules(allowRemote: allowRemote)
            wv.loadHTMLString(Self.wrap(html), baseURL: nil)
        }
    }

    /// How tall the email actually is at its current width. WebKit lays the page out shortly
    /// *after* `didFinish`, so the page is asked a few times; otherwise the first, too-early
    /// answer would stick and leave a short empty strip.
    func measureContentHeight(reset: Bool = false) {
        cancelMeasurements()
        guard let wv = webView, wv.bounds.width > 1, onContentHeight != nil else { return }
        if reset {
            reportedHeight = 0
            lastMeasuredHeight = 0
            stableMeasureCount = 0
        }
        for delay in [0.0, 0.15, 0.5, 1.2] {
            let work = DispatchWorkItem { [weak self] in
                self?.readHeight()
            }
            measureWorks.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func cancelMeasurements() {
        for w in measureWorks { w.cancel() }
        measureWorks.removeAll(keepingCapacity: true)
    }

    private var reportedHeight: CGFloat = 0
    private var lastMeasuredHeight: CGFloat = 0
    private var stableMeasureCount = 0

    private func readHeight() {
        guard onContentHeight != nil, let wv = webView, wv.bounds.width > 1 else {
            cancelMeasurements()
            return
        }
        let script = "Math.max(document.body ? document.body.scrollHeight : 0,"
            + " document.documentElement ? document.documentElement.scrollHeight : 0)"
        wv.evaluateJavaScript(script) { [weak self] value, _ in
            guard let n = value as? NSNumber else { return }
            Task { @MainActor in self?.report(n.doubleValue) }
        }
    }

    private func report(_ height: CGFloat) {
        guard onContentHeight != nil, height.isFinite, height > 1 else { return }
        if abs(height - lastMeasuredHeight) <= 1 {
            stableMeasureCount += 1
            if stableMeasureCount >= 2 { cancelMeasurements() }
        } else {
            lastMeasuredHeight = height
            stableMeasureCount = 0
        }
        guard height > reportedHeight + 1 else { return }
        reportedHeight = height
        onContentHeight?(height)
    }

    private func applyRules(allowRemote: Bool) async {
        let rules = allowRemote ? nil : await Self.loadBlockRules()
        guard let wv = webView else { return }
        let ucc = wv.configuration.userContentController
        ucc.removeAllContentRuleLists()
        if !allowRemote, let r = rules { ucc.add(r) }
        remoteAllowed = allowRemote
    }

    /// Mail is designed for a light page; give it one, with readable defaults.
    private static func wrap(_ html: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="script-src 'none'; object-src 'none'; frame-src 'none'; form-action 'none'">
        <style>html{background:#fff;color:#1d1d1f;font:14px -apple-system,system-ui,sans-serif;word-wrap:break-word}
        body{margin:16px}img{max-width:100%;height:auto}blockquote{border-left:2px solid #ccc;margin:0;padding-left:10px;color:#555}
        pre{white-space:pre-wrap}</style></head><body>\(html)</body></html>
        """
    }

    func scheduleRelease() {
        cancelMeasurements()
        guard !FlowMode.shared.on else { return } // Keep Everything Loaded: keep the rendered email
        releaseWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            self?.cancelMeasurements()
            self?.webView?.removeFromSuperview()
            self?.webView = nil
        }
        releaseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: w)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        measureContentHeight()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(error)
    }

    /// A click we cancelled on purpose ("Frame load interrupted", 102) is not a broken email.
    private func reportLoadFailure(_ error: Error) {
        let e = error as NSError
        if e.code == 102 || e.code == NSURLErrorCancelled { return }
        let reason = e.localizedDescription
        AppLog.write("mail: the formatted email didn't load — \(reason)")
        onLoadFailed?(reason)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        // Only our own loadHTMLString (about:blank) may load. Everything else — clicks, meta refreshes,
        // form posts — is cancelled; clicks get a confirmation showing the real destination.
        if action.navigationType == .other, url?.scheme == "about" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        guard action.navigationType == .linkActivated, let url else { return }
        Task { @MainActor in Self.confirmOpen(url) }
    }

    /// Shows the real destination before opening anything from an email.
    static func confirmOpen(_ url: URL) {
        if url.scheme == "mailto" {
            NSWorkspace.shared.open(url)
            return
        }
        guard url.scheme == "https" || url.scheme == "http" else {
            // A phone, calendar or app link. It used to do nothing at all.
            let alert = NSAlert()
            guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
                alert.messageText = "Nothing on this Mac opens that link."
                alert.addButton(withTitle: "OK")
                AppLog.write("mail: a link in an email didn't match an app")
                alert.runModal()
                return
            }
            let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
            alert.messageText = "Open this in \(name)?"
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            AppLog.write("mail: a link in an email wants to open \(name)")
            if alert.runModal() == .alertFirstButtonReturn, !NSWorkspace.shared.open(url) {
                AppLog.write("mail: \(name) didn't open")
            }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Open this link?"
        alert.informativeText = "It goes to \(url.host ?? "?")\n\n\(url.absoluteString.prefix(300))"
        if url.scheme == "http" { alert.informativeText += "\n\n⚠️ Not encrypted (http)." }
        alert.addButton(withTitle: "Open in Browser")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { AppModel.shared.openLink(url) }
    }
}

/// An email page inside the conversation. The conversation is the one scroll view, so the wheel
/// belongs to it: a web view otherwise keeps the wheel for itself, and the thread looks stuck even
/// though its content is taller than the window.
final class MailWebView: FrequencyWebView {
    /// Test app only: how many wheel events were handed from an email to the conversation, so a
    /// background check can prove the handoff really happens.
    static var handedOff = 0

    override func scrollWheel(with event: NSEvent) {
        if let thread = enclosingScrollView {
            Self.handedOff += 1
            thread.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

/// Hosts one message's web view and keeps it exactly the size SwiftUI gives it.
final class MailHTMLContainer: NSView {
    var renderer: MailRenderer?
    private var lastWidth: CGFloat = 0
    private var layoutMeasureWork: DispatchWorkItem?

    override func layout() {
        super.layout()
        subviews.first?.frame = bounds
        guard abs(bounds.width - lastWidth) > 0.5 else { return }
        lastWidth = bounds.width
        // WebKit can only say how tall the page is once it has the new width. Ask next runloop.
        layoutMeasureWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let renderer = self.renderer else { return }
            renderer.measureContentHeight(reset: true)
        }
        layoutMeasureWork = work
        DispatchQueue.main.async(execute: work)
    }

    deinit {
        layoutMeasureWork?.cancel()
    }
}

struct MailHTMLView: NSViewRepresentable {
    let html: String
    let allowRemote: Bool
    /// The page's real height, handed back so the conversation can give it that much room.
    @Binding var contentHeight: CGFloat
    var onFailure: ((String) -> Void)? = nil

    func makeNSView(context: Context) -> MailHTMLContainer {
        let container = MailHTMLContainer()
        container.renderer = context.coordinator.renderer
        return container
    }

    func updateNSView(_ container: MailHTMLContainer, context: Context) {
        let renderer = context.coordinator.renderer
        container.renderer = renderer
        renderer.onContentHeight = { height in
            guard abs(height - contentHeight) > 1 else { return }
            contentHeight = height
        }
        renderer.onLoadFailed = onFailure
        let wv = renderer.view()
        if wv.superview !== container {
            wv.removeFromSuperview()
            wv.frame = container.bounds
            wv.autoresizingMask = [.width, .height]
            container.addSubview(wv)
        }
        if context.coordinator.loaded != html || context.coordinator.remote != allowRemote {
            context.coordinator.loaded = html
            context.coordinator.remote = allowRemote
            renderer.load(html: html, allowRemote: allowRemote)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        MainActor.assumeIsolated {
            coordinator.renderer.onContentHeight = nil
            coordinator.renderer.onLoadFailed = nil
            coordinator.renderer.scheduleRelease()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator {
        @MainActor lazy var renderer = MailRenderer()
        var loaded: String?
        var remote = false
    }
}
