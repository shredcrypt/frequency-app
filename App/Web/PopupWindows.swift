import AppKit
import SwiftUI
import WebKit

/// Handles pop-up windows that sign-in pages open ("Sign in with Google/Apple/Facebook").
/// The pop-up shares the opener's session so the login completes back in the main page,
/// then it closes itself and is released.
@MainActor
final class PopupWindows: NSObject, WKUIDelegate, WKNavigationDelegate, NSWindowDelegate {
    static let shared = PopupWindows()
    private var open: [WKWebView: NSWindow] = [:]
    private var titles: [WKWebView: NSKeyValueObservation] = [:]
    private var closeHandlers: [WKWebView: () -> Void] = [:]

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let size = BrowserSitePolicy.requestedWindowSize(
            width: windowFeatures.width?.doubleValue ?? 480,
            height: windowFeatures.height?.doubleValue ?? 640
        )
        let isolated = !configuration.websiteDataStore.proxyConfigurations.isEmpty
        guard TunnelManager.hardenWebConfiguration(configuration, isolatedTunnel: isolated),
              (!isolated || (TunnelManager.runtimeHardeningError == nil && TunnelManager.runtimeHardeningVerified)) else {
            if isolated {
                AppLog.write("vpn: refused popup because isolated leak protection wasn't verified")
            }
            return nil
        }
        let popup = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                                     configuration: configuration)
        popup.customUserAgent = webView.customUserAgent
        popup.use = (webView as? FrequencyWebView)?.use ?? .yours
        // Without this a page that can't load (offline, refused, crashed) is just an empty dark box.
        popup.navigationDelegate = self
        WebZoom.configure(popup, key: nil) // sign-in pop-ups keep their own zoom while open
        let title = navigationAction.request.url?.host ?? "Sign in"
        AppLog.write("popup: opened for \(webView.url?.host ?? "?") → \(navigationAction.request.url?.host ?? "blank") \(Int(size.width))x\(Int(size.height))")
        present(popup, title: title, width: size.width, height: size.height,
                delegate: self, relativeTo: webView.window)
        return popup
    }

    /// Shows a window a page asked for, right away and in front. `delegate` keeps the browser in
    /// charge of what that window does next (more windows, questions, other apps). When `popupID`
    /// is provided, the window hosts Frequency's Touch ID-gated saved-login popup overlay too.
    func present(_ webView: WKWebView, title: String, width: Double = 480, height: Double = 640,
                 delegate: WKUIDelegate? = nil, relativeTo parentWindow: NSWindow? = nil,
                 popupID: String? = nil, onClose: (() -> Void)? = nil) {
        webView.uiDelegate = delegate ?? self
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = Snooper.windowTitle(title)
        let host = NSHostingView(rootView: PopupWindowView(webView: webView, popupID: popupID).snooped(12, keepsState: true))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        win.contentView = host
        win.contentMinSize = NSSize(width: 320, height: 240)
        win.isReleasedWhenClosed = false
        win.delegate = self
        let headlessCheck = AppHome.isTestApp(AppHome.bundleID)
            && CommandLine.arguments.contains(where: { $0.hasPrefix("--check-") })
        if headlessCheck {
            win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        } else {
            if let parent = parentWindow ?? NSApp.keyWindow ?? NSApp.mainWindow {
                let f = parent.frame
                win.setFrameOrigin(NSPoint(x: f.midX - width / 2, y: f.midY - height / 2))
            } else { win.center() }
            win.makeKeyAndOrderFront(nil)
        }
        open[webView] = win
        if let onClose { closeHandlers[webView] = onClose }
        // The page title is clearer than the host once it loads.
        titles[webView] = webView.observe(\.title) { view, _ in
            MainActor.assumeIsolated {
                if let t = view.title, !t.isEmpty { view.window?.title = Snooper.windowTitle(t) }
            }
        }
    }

    // MARK: Loading (pop-ups opened by pages)

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        (webView as? FrequencyWebView)?.finishNavigationAppearance()
        AppLog.write("popup: loaded \(webView.url?.host ?? "?")")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showFailure(error, in: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showFailure(error, in: webView)
    }

    /// A link that turns out to be a file is saved to Downloads, instead of leaving an empty window.
    /// A window of an account with its own VPN tunnel keeps WebKit's own choice, as before.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard webView.configuration.websiteDataStore.proxyConfigurations.isEmpty else {
            return decisionHandler(response.canShowMIMEType ? .allow : .cancel)
        }
        decisionHandler(WeChatPage.policy(for: response))
    }

    /// A Download button inside the window: save the file, don't open it in place of the page.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.shouldPerformDownload && webView.configuration.websiteDataStore.proxyConfigurations.isEmpty ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { BrowserDownloads.shared.take(download) }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        BrowserDownloads.shared.take(download)
        if webView.backForwardList.currentItem == nil { close(webView) } // it never showed a page
    }

    /// The page's process died: load it again instead of leaving an empty window.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        AppLog.write("popup: page stopped working, reloading \(webView.url?.host ?? "?")")
        if webView.url != nil { webView.reload() }
    }

    private func showFailure(_ error: Error, in webView: WKWebView) {
        let ns = error as NSError
        // Cancelled = another load replaced this one; 102 = WebKit handed the load to a download/other app.
        if ns.code == NSURLErrorCancelled || (ns.domain == "WebKitErrorDomain" && ns.code == 102) { return }
        let failed = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        AppLog.write("popup: couldn't load \(failed?.host ?? "?"): \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        guard let failed, failed.scheme == "https" || failed.scheme == "http" else { return }
        (webView as? FrequencyWebView)?.setDrawsPageBackground(true)
        let network = ns.domain == NSURLErrorDomain && [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut,
            NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
            NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed].contains(ns.code)
        webView.loadHTMLString(Self.failurePage(ns.localizedDescription, retry: failed, auto: network), baseURL: nil)
    }

    static func failurePage(_ reason: String, retry: URL, auto: Bool) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let link = esc(retry.absoluteString)
        return """
        <!doctype html><meta charset="utf-8"><meta name="color-scheme" content="light dark">
        <style>body{font:15px -apple-system,sans-serif;margin:0;display:flex;align-items:center;justify-content:center;height:100vh;background:Canvas;color:CanvasText}
        div{max-width:340px;text-align:center}a{display:inline-block;margin-top:14px;padding:9px 18px;border-radius:8px;background:#0a84ff;color:#fff;text-decoration:none}</style>
        <div><b>This page didn't load.</b><p>\(esc(reason))</p>\(auto ? "<p>It tries again by itself every few seconds.</p>" : "")<a href="\(link)">Try again now</a></div>
        \(auto ? "<script>setInterval(()=>{ if (navigator.onLine) location.href = \"\(link)\"; }, 5000)</script>" : "")
        """
    }

    /// True while this web view is one of the windows shown here.
    func isShowing(_ webView: WKWebView) -> Bool { open[webView] != nil }
    func isPopupWindow(_ window: NSWindow) -> Bool { open.values.contains { $0 === window } }

    /// Closes and removes every open pop-up window belonging to an isolated profile (`WKWebsiteDataStore.identifier`).
    func closeAll(forProfileID id: UUID) {
        let targets = open.keys.filter { $0.configuration.websiteDataStore.identifier == id }
        guard !targets.isEmpty else { return }
        for wv in targets { close(wv) }
        AppLog.write("vpn: closed \(targets.count) popup window(s) for isolated profile")
    }

    /// The page closed itself (window.close()).
    func close(_ webView: WKWebView) {
        cleanup(webView)?.close()
    }

    func webViewDidClose(_ webView: WKWebView) { close(webView) }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if let key = open.first(where: { $0.value === win })?.key {
            _ = cleanup(key)
        }
        DispatchQueue.main.async {
            win.contentView = nil
            win.delegate = nil
        }
    }

    @discardableResult
    private func cleanup(_ webView: WKWebView) -> NSWindow? {
        titles[webView] = nil
        let onClose = closeHandlers.removeValue(forKey: webView)
        let win = open.removeValue(forKey: webView)
        webView.stopLoading()
        if webView.uiDelegate === self { webView.uiDelegate = nil }
        onClose?()
        return win
    }

    // "OK", "Are you sure?" and "Type a name" boxes on sign-in pages.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let refused = InstagramProfiles.shared.isSignedOutWeChat(webView)
        if refused { AppLog.write("wechat: the sign-in page showed a message, most likely that this account isn't allowed in") }
        await WebDialogs.alert(refused ? WeChatPolicy.refusal(message) : message, from: webView, frame: frame, log: "window")
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await WebDialogs.confirm(message, from: webView, frame: frame, log: "window")
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await WebDialogs.prompt(prompt, defaultText: defaultText, from: webView, frame: frame, log: "window")
    }

    /// File inputs in sign-in pop-ups get the same picker as the browser pages.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        BrowserFilePicker.choose(from: webView, host: frame.securityOrigin.host,
                                 parameters: parameters, completion: completionHandler)
    }
}

/// Hosts a pop-up WKWebView alongside Frequency's Touch ID-gated login autofill card and save banner.
/// Whether a pop-up's page is still coming in, so the window says so instead of looking empty.
@MainActor
private final class PopupLoad: ObservableObject {
    @Published var loading = false
    @Published var progress = 0.0
    @Published var host = ""
    private var watchers: [NSKeyValueObservation] = []

    init(_ webView: WKWebView) {
        update(webView)
        watchers = [
            webView.observe(\.isLoading) { [weak self] v, _ in MainActor.assumeIsolated { self?.update(v) } },
            webView.observe(\.estimatedProgress) { [weak self] v, _ in MainActor.assumeIsolated { self?.update(v) } },
            webView.observe(\.url) { [weak self] v, _ in MainActor.assumeIsolated { self?.update(v) } },
        ]
    }

    private func update(_ v: WKWebView) {
        loading = v.isLoading
        progress = v.estimatedProgress
        host = v.url?.host ?? ""
    }
}

private struct PopupWindowView: View {
    let webView: WKWebView
    let popupID: String?
    @State private var model = BrowserModel.shared
    @StateObject private var load: PopupLoad

    init(webView: WKWebView, popupID: String?) {
        self.webView = webView
        self.popupID = popupID
        _load = StateObject(wrappedValue: PopupLoad(webView))
    }

    private var hasBanner: Bool {
        guard let popupID else { return false }
        return model.message != nil || model.saveOffer?.tabID == popupID
    }

    var body: some View {
        ZStack {
            PopupWebHost(webView: webView)
            if load.loading {
                VStack(spacing: 0) {
                    ProgressView(value: max(0.05, load.progress)).progressViewStyle(.linear).controlSize(.small)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
                if load.progress < 0.5 {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text(load.host.isEmpty ? "Opening sign-in…" : "Loading \(load.host)…")
                            .font(.app(13)).foregroundStyle(.secondary)
                    }
                    .allowsHitTesting(false)
                }
            }
            if let popupID {
                VStack(spacing: 8) {
                    if let note = model.message {
                        banner(symbol: "info.circle", text: note) {
                            Button("OK") { model.message = nil }
                                .buttonStyle(.borderless)
                        }
                    } else if let offer = model.saveOffer, offer.tabID == popupID {
                        banner(symbol: "key", text: "Save this login for \(BrowserPasswordStore.normalize(offer.site))?\nEmail: \(offer.username)") {
                            HStack(spacing: 8) {
                                Button("Not Now") { model.answerSaveOffer(offer.id, save: false) }
                                    .buttonStyle(.borderless)
                                Button("Never for This Site") {
                                    model.neverSaveLogin(for: offer.site)
                                }
                                .buttonStyle(.borderless)
                                Button("Save") { model.answerSaveOffer(offer.id, save: true) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                if !hasBanner, webView.configuration.websiteDataStore.isPersistent,
                   let otp = model.otpOffer, otp.tabID == popupID, !otp.candidates.isEmpty {
                    BrowserOTPPopup(
                        offer: otp,
                        scale: model.pageScale(for: popupID),
                        choose: { candidate in model.useMailOTP(candidate, for: otp) },
                        useSystem: otp.canFallbackToSystem ? { model.useSystemOTP(for: otp) } : nil
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !hasBanner, BrowserPasswordStore.enabled,
                   let offer = model.loginOffer, offer.tabID == popupID {
                    let saved = offer.logins.isEmpty ? BrowserPasswordStore.matches(offer.site, profile: model.profile(for: popupID)) : offer.logins
                    if !saved.isEmpty {
                        BrowserLoginPopup(offer: offer, logins: saved,
                                          scale: model.pageScale(for: popupID)) { login in
                            model.usePassword(login, for: offer)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func banner(symbol: String, text: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).font(.app(12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: 460, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 1))
        .shadow(radius: 4, y: 2)
        .padding(.horizontal, 10).padding(.top, 8)
        .allowsHitTesting(true)
    }
}

private struct PopupWebHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(webView, to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        attach(webView, to: container)
    }

    private func attach(_ webView: WKWebView, to container: NSView) {
        if webView.superview !== container {
            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.width, .height]
            container.addSubview(webView)
        }
    }
}
