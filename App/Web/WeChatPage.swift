import AppKit
import WebKit

/// Looks after a WeChat account's page: files people sent go to Downloads, and a page that doesn't load says why.
/// A crashed page isn't handled here on purpose: WebKit then loads it again by itself.
@MainActor
final class WeChatPage: NSObject, WKNavigationDelegate {
    static let shared = WeChatPage()

    /// The page being opened, and how often it was tried.
    private final class Opening {
        var url: URL?
        var tries = 0
        var again = false
        weak var navigation: WKNavigation?
        var timer: Task<Void, Never>?
        var following = false
        var progress = WeChatPolicy.Progress.nothing
        /// The person was told that this page is down. Once, until it works again.
        var told = false
    }
    /// The check in the test app doesn't wait as long.
    var patienceScale = 1.0
    private let openings = NSMapTable<WKWebView, Opening>.weakToStrongObjects()

    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        if action.targetFrame?.isMainFrame == true { opening(web).url = action.request.httpMethod == "GET" ? url : nil }
        if action.shouldPerformDownload || (action.targetFrame == nil && WeChatPolicy.isFile(url)) { return decisionHandler(.download) }
        if let url, let scheme = url.scheme?.lowercased(), !["http", "https", "about", "blob", "data", "javascript"].contains(scheme) {
            if action.navigationType == .linkActivated { WebDialogs.openOtherApp(url, from: web, log: "wechat") }
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    func webView(_ web: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(Self.policy(for: response))
    }

    /// The same choice browser pages make: a file is saved, a page is shown.
    static func policy(for response: WKNavigationResponse) -> WKNavigationResponsePolicy {
        let http = response.response as? HTTPURLResponse
        return BrowserSitePolicy.responseChoice(mainFrame: response.isForMainFrame, statusCode: http?.statusCode,
                                                contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
                                                canShowMIMEType: response.canShowMIMEType) == .download ? .download : .allow
    }

    func webView(_ web: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { BrowserDownloads.shared.take(download) }
    func webView(_ web: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { BrowserDownloads.shared.take(download) }

    // MARK: Loading. The same card the other accounts get.

    private func opening(_ web: WKWebView) -> Opening {
        if let known = openings.object(forKey: web) { return known }
        let new = Opening()
        openings.setObject(new, forKey: web)
        return new
    }

    /// From some places WeChat's servers leave about half of all new connections without any answer, and then the page would stay
    /// empty for a minute and fail. A new connection usually works at once, so a page that gets no answer is opened again.
    /// The last try waits as long as WebKit does, for a connection that is just slow.
    private func watch(_ web: WKWebView, _ navigation: WKNavigation?) {
        let now = opening(web)
        now.navigation = navigation
        stopTimer(now)
        now.tries = now.again ? now.tries + 1 : 1
        now.again = false
        guard now.tries < WeChatPolicy.tries else { return }
        now.timer = Task { [weak self, weak web] in
            try? await Task.sleep(for: .seconds(WeChatPolicy.secondsPerTry))
            guard !Task.isCancelled, let self, let web, let url = self.opening(web).url else { return }
            AccountPageLoads.shared.stillTrying(web)
            self.openAgain(web, url, why: "no answer from \(url.host ?? "its server") yet")
        }
    }

    /// The page itself arrived, but its scripts come over connections of their own, and WebKit reports nothing when those get no answer.
    /// So this looks once a second until WeChat's page says it is ready, and opens it again when it gets stuck. A ready page is left alone.
    private func follow(_ web: WKWebView) {
        let now = opening(web)
        stopTimer(now)
        now.progress = .nothing
        now.following = true
        let clock = SuspendingClock(), start = clock.now
        now.timer = Task { [weak self, weak web] in
            while true {
                // Asked first, so a page is never opened again on an old answer, however late this runs.
                if let now = web.flatMap({ self?.opening($0) }) {
                    web?.evaluateJavaScript(WeChatPolicy.progressJS, in: nil, in: .page) { [weak now] result in
                        if case .success(let value) = result, let n = value as? Int, let p = WeChatPolicy.Progress(rawValue: n) { now?.progress = p }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let web, web.navigationDelegate === self else { return }
                let now = self.opening(web), loads = AccountPageLoads.shared, lastTry = now.tries >= WeChatPolicy.tries
                let waited = start.duration(to: clock.now)
                if now.progress != .nothing { loads.stopTrying(web) } else if waited > .seconds(WeChatPolicy.secondsPerTry) { loads.stillTrying(web) }
                if now.progress == .ready {
                    now.following = false
                    now.tries = 1
                    now.told = false
                    return
                }
                if waited > .seconds(WeChatPolicy.patience(now.progress, lastTry: lastTry) * self.patienceScale) {
                    now.following = false
                    if !lastTry, let url = web.url { return self.openAgain(web, url, why: "the page didn't finish loading") }
                    AppLog.write("wechat: the page didn't finish loading after \(now.tries) tries")
                    loads.stopTrying(web)
                    loads.say(web, WeChatPolicy.notFinished)
                    return self.tryLater(web, offline: false)
                }
            }
        }
    }

    /// Someone signed in on a page that was open already: it gets the chats now.
    func signedIn(_ web: WKWebView) {
        if !opening(web).following { follow(web) }
    }

    private func openAgain(_ web: WKWebView, _ url: URL, why: String) {
        guard web.navigationDelegate === self else { return }
        let now = opening(web)
        AppLog.write("wechat: \(why), opening the page again (try \(now.tries + 1) of \(WeChatPolicy.tries))")
        now.again = true
        web.load(URLRequest(url: url))
    }

    /// The card says what is wrong. Messages only arrive while the page works, so it is also tried again later without a click.
    private func tryLater(_ web: WKWebView, offline: Bool) {
        let now = opening(web)
        if !offline, !now.told { now.told = InstagramProfiles.shared.tellWeChatIsDown(web) }
        stopTimer(now)
        now.timer = Task { [weak self, weak web] in
            try? await Task.sleep(for: .seconds(WeChatPolicy.secondsUntilLater))
            guard !Task.isCancelled, let self, let web, web.navigationDelegate === self else { return }
            AccountPageLoads.shared.resume(web)
        }
    }

    private func stopTimer(_ now: Opening) {
        now.timer?.cancel()
        now.following = false
    }

    /// An earlier try that ends because the next one started changes nothing.
    private func ended(_ web: WKWebView, _ navigation: WKNavigation?) {
        let now = opening(web)
        if now.navigation === navigation { stopTimer(now) }
    }

    func webView(_ web: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        watch(web, navigation)
        AccountPageLoads.shared.webView(web, didStartProvisionalNavigation: navigation)
    }
    func webView(_ web: WKWebView, didCommit navigation: WKNavigation!) {
        ended(web, navigation)
        if WeChatPolicy.isChatPage(web.url) { follow(web) } else { AccountPageLoads.shared.stopTrying(web) }
    }
    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) { AccountPageLoads.shared.webView(web, didFinish: navigation) }
    func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        ended(web, navigation)
        AccountPageLoads.shared.webView(web, didFail: navigation, withError: error)
        failed(web, error)
    }
    func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        ended(web, navigation)
        AccountPageLoads.shared.webView(web, didFailProvisionalNavigation: navigation, withError: error)
        failed(web, error)
    }

    private func failed(_ web: WKWebView, _ error: Error) {
        guard AccountPageLoads.shared.hasFailed(web) else { return }
        tryLater(web, offline: [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed].contains((error as NSError).code))
    }
}
