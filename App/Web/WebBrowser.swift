import SwiftUI
import WebKit

/// A small browser inside Frequency (default: your local dev site, http://localhost:3000), so you
/// don't need Safari open for it. One web view, created when you open the page and thrown away
/// 3 minutes after you leave it, so it costs nothing while you're elsewhere. Own cookies, not Safari's.
@MainActor
@Observable
final class WebBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = WebBrowser()

    var home: String {
        get { UserDefaults.standard.string(forKey: "web.home") ?? "http://localhost:3000" }
        set { UserDefaults.standard.set(newValue, forKey: "web.home") }
    }
    var address = ""
    private(set) var title = ""
    private(set) var canBack = false
    private(set) var canForward = false
    private(set) var loading = false
    private(set) var failure: String?

    @ObservationIgnored private(set) var view: WKWebView?
    @ObservationIgnored private var unload: Task<Void, Never>?
    @ObservationIgnored private var watchers: [NSKeyValueObservation] = []

    func webView() -> WKWebView {
        unload?.cancel()
        if let v = view { return v }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "3C1B5B7E-0E5A-4E61-9B4C-6B7C2A1D0F42")!)
        cfg.preferences.isElementFullscreenEnabled = true
        let v = FrequencyWebView(frame: .zero, configuration: cfg)
        v.navigationDelegate = self
        v.uiDelegate = self
        v.allowsBackForwardNavigationGestures = true
        v.isInspectable = true // right-click → Inspect Element, for your dev site
        WebZoom.configure(v, key: "web")
        watchers = [
            v.observe(\.canGoBack) { w, _ in MainActor.assumeIsolated { WebBrowser.shared.canBack = w.canGoBack } },
            v.observe(\.canGoForward) { w, _ in MainActor.assumeIsolated { WebBrowser.shared.canForward = w.canGoForward } },
            v.observe(\.isLoading) { w, _ in MainActor.assumeIsolated { WebBrowser.shared.loading = w.isLoading } },
            v.observe(\.title) { w, _ in MainActor.assumeIsolated { WebBrowser.shared.title = w.title ?? "" } },
            v.observe(\.url) { w, _ in MainActor.assumeIsolated { if let u = w.url?.absoluteString { WebBrowser.shared.address = u } } },
            v.observe(\.magnification) { w, _ in
                MainActor.assumeIsolated { WebZoom.save(w.magnification, for: "web") }
            },
        ]
        view = v
        go(address.isEmpty ? home : address)
        return v
    }

    /// Typed address: "localhost:3000", "example.com" or a full URL.
    func go(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if !s.contains("://") {
            let local = s.hasPrefix("localhost") || s.hasPrefix("127.") || s.hasPrefix("0.0.0.0") || s.range(of: #"^[\w.-]+:\d+"#, options: .regularExpression) != nil
            s = (local ? "http://" : "https://") + s
        }
        if let local = BrowserSitePolicy.localPageAddress(s), let file = URL(string: local) {
            address = local
            failure = nil
            stopPlayback()
            (view ?? webView()).loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
            return
        }
        guard let url = URL(string: s) else { return }
        address = s
        failure = nil
        stopPlayback()
        (view ?? webView()).load(URLRequest(url: url))
    }

    func reload() { failure = nil; if let v = view, v.url != nil { v.reload() } else { go(address.isEmpty ? home : address) } }

    func shown() {
        unload?.cancel()
        view?.unlockPageMedia()
        // Only un-mute what we muted when the tab was left; a video you muted stays muted.
        view?.evaluateJavaScript("""
        (() => {
          const ours = window.__frequencyMutedByUs;
          if (!ours) return;
          document.querySelectorAll('video,audio').forEach(m => {
            try { if (ours.has(m)) { m.muted = false; ours.delete(m); } } catch (e) {}
          });
        })();
        """, completionHandler: nil)
    }

    func hidden() {
        unload?.cancel()
        // Leaving the page stops its sound at once. Under Keep Everything Loaded the page itself stays
        // (so it's instant next time) but it is muted and paused, never playing in the background.
        stopPlayback()
        guard !FlowMode.shared.on else { return }
        unload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(180))
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    /// Pauses every video/audio element and drops its buffered media (stops audio immediately).
    func stopPlayback() {
        guard let v = view else { return }
        // Stops the sound now; the lock only goes on once the page is really off screen, so typing
        // a new address in a page you are looking at never leaves its videos frozen.
        v.lockMediaIfOffScreen()
        v.evaluateJavaScript("""
        (() => {
          window.__frequencyMutedByUs = window.__frequencyMutedByUs || new WeakSet();
          const ours = window.__frequencyMutedByUs;
          document.querySelectorAll('video,audio').forEach(m => {
            try {
              m.pause();
              if (!m.muted) { m.muted = true; ours.add(m); }
            } catch (e) {}
          });
        })();
        """, completionHandler: nil)
    }

    private func release() {
        guard let v = view else { return }
        stopPlayback()
        watchers = []
        v.stopLoading()
        v.navigationDelegate = nil
        v.uiDelegate = nil
        v.removeFromSuperview()
        view = nil
    }

    // MARK: delegates

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) {
        (w as? FrequencyWebView)?.prepareForNavigation()
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { failed(e) }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { failed(e) }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        (w as? FrequencyWebView)?.finishNavigationAppearance()
        failure = nil
    }

    private func failed(_ e: Error) {
        let ns = e as NSError
        if ns.code == NSURLErrorCancelled { return }
        if let failing = BrowserModel.failingURL(in: ns) ?? URL(string: address),
           BrowserSitePolicy.isThisMac(failing.host ?? ""), ns.code == NSURLErrorCannotConnectToHost {
            failure = BrowserSitePolicy.nothingRunning(at: failing)
        } else {
            failure = e.localizedDescription
        }
    }

    // Links that open a new window open here instead.
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures f: WKWindowFeatures) -> WKWebView? {
        if let u = a.request.url { w.load(URLRequest(url: u)) }
        return nil
    }

    // "OK", "Are you sure?" and "Type a name" boxes on the dev page.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        await WebDialogs.alert(message, from: webView, frame: frame, log: "web")
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await WebDialogs.confirm(message, from: webView, frame: frame, log: "web")
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await WebDialogs.prompt(prompt, defaultText: defaultText, from: webView, frame: frame, log: "web")
    }

    /// "Choose File" buttons on the local dev page open the normal macOS file picker.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        BrowserFilePicker.choose(from: webView, host: frame.securityOrigin.host,
                                 parameters: parameters, completion: completionHandler)
    }
}

struct WebPane: View {
    @State private var web = WebBrowser.shared
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { web.view?.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!web.canBack).help("Back")
                Button { web.view?.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!web.canForward).help("Forward")
                Button { web.reload() } label: { Image(systemName: web.loading ? "xmark" : "arrow.clockwise") }
                    .help(web.loading ? "Stop" : "Reload (⌘R)").keyboardShortcut("r", modifiers: .command)
                TextField("Address", text: $web.address)
                    .textFieldStyle(.roundedBorder).focused($addressFocused)
                    .onSubmit { web.go(web.address) }
                Button { web.go(web.home) } label: { Image(systemName: "house") }.help("Home: \(web.home)")
                Menu {
                    Button("Make This Page Home") { web.home = web.address }
                    Button("Open in Safari") { if let u = URL(string: web.address) { NSWorkspace.shared.open(u) } }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            ZStack {
                WebHost()
                if let f = web.failure {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").font(.app(30)).foregroundStyle(.orange)
                        Text(f).multilineTextAlignment(.center).frame(maxWidth: 420)
                        if f == BrowserSitePolicy.signInEnded {
                            Button("Home") { web.go(web.home) }.buttonStyle(.borderedProminent)
                        } else {
                            Button("Reload") { web.reload() }.buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                }
            }
        }
        .navigationTitle(Snooper.windowTitle(web.title.isEmpty ? "Browser" : web.title))
        .onAppear { web.shown() }
        .onDisappear { web.hidden() }
    }
}

private struct WebHost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        PageMount.applyDarkSafeBackground(to: v)
        return v
    }
    func updateNSView(_ container: NSView, context: Context) {
        let wv = MainActor.assumeIsolated { WebBrowser.shared.webView() }
        PageMount.place(wv, in: container)
    }
}
