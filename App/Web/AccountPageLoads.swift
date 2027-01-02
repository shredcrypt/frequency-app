import AppKit
import WebKit

/// Watches the pages of accounts that use their own tunnel: a load that fails says so, and one that was cut off
/// by a reconnect is loaded again when the tunnel is back. `WeChatPage` passes WeChat's loads on to it, without a tunnel.
///
/// Deliberately not implemented: the policy callbacks (WebKit's own choices stay as they were) and
/// `webViewWebContentProcessDidTerminate` (without it WebKit reloads a crashed page by itself).
@MainActor
@Observable
final class AccountPageLoads: NSObject, WKNavigationDelegate {
    static let shared = AccountPageLoads()

    struct Failure: Equatable {
        let url: URL
        let message: String
    }

    /// What the card over the page says.
    private(set) var failed: [UUID: Failure] = [:]
    /// Pages whose site isn't answering yet and that are being opened again by themselves.
    private(set) var slow: Set<UUID> = []
    @ObservationIgnored private var interrupted: [UUID: URL] = [:]
    @ObservationIgnored private var loading: [UUID: URL] = [:]

    private override init() { super.init() }

    func isInterrupted(_ id: UUID) -> Bool { interrupted[id] != nil }

    /// This address could not be opened yet. It is opened as soon as the tunnel and its address are fine.
    func openLater(_ id: UUID, _ url: URL) { interrupted[id] = url }

    /// Nothing was loaded, for this reason.
    func say(_ id: UUID, _ url: URL, _ message: String) { failed[id] = Failure(url: url, message: message) }

    /// The site hasn't answered yet, and the page is being opened again.
    func stillTrying(_ web: WKWebView) { if let id = account(web) { slow.insert(id) } }
    func stopTrying(_ web: WKWebView) { if let id = account(web) { slow.remove(id) } }

    func say(_ web: WKWebView, _ message: String) { if let id = account(web), let url = web.url { say(id, url, message) } }
    func hasFailed(_ web: WKWebView) -> Bool { account(web).map { failed[$0] != nil } ?? false }
    /// Only what failed is opened again.
    func resume(_ web: WKWebView) { if let id = account(web), failed[id] != nil { resume(id) } }

    /// The tunnel dropped: a page that was still loading is stopped, and remembered.
    func pause(_ id: UUID, _ web: WKWebView) {
        if web.isLoading, let url = loading[id] ?? web.url { interrupted[id] = url }
        web.stopLoading()
        // A card covers the page now, so keys must not go into it any more.
        if let win = web.window, let view = win.firstResponder as? NSView, view.isDescendant(of: web) { win.makeFirstResponder(nil) }
    }

    /// Opens what was cut off or failed. A page that had finished loading is left alone, with whatever is typed in it.
    func resume(_ id: UUID) {
        let ig = InstagramProfiles.shared
        guard let web = ig.webViews[id], let p = ig.profiles.first(where: { $0.id == id }),
              let url = interrupted[id] ?? failed[id]?.url,
              ig.accessState(for: p, pageOpen: false) == .ready else { return }
        interrupted[id] = nil
        failed[id] = nil
        guard p.usesDedicatedTunnel else {
            AppLog.write("account: loading a \(p.siteName) page again")
            web.load(URLRequest(url: p.home))
            return
        }
        AppLog.write("vpn: loading \(p.name)'s page again after it was cut off")
        ig.loadChecked(id, web, url)
    }

    func forget(_ id: UUID) {
        interrupted[id] = nil
        loading[id] = nil
        failed[id] = nil
        slow.remove(id)
    }

    // MARK: What WebKit reports

    private func account(_ web: WKWebView) -> UUID? {
        guard let id = web.configuration.websiteDataStore.identifier, InstagramProfiles.shared.webViews[id] === web else { return nil }
        return id
    }

    func webView(_ web: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let id = account(web) else { return }
        loading[id] = web.url
        failed[id] = nil
        InstagramProfiles.shared.pageOpening(id)
    }

    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
        guard let id = account(web) else { return }
        loading[id] = nil
        interrupted[id] = nil
        failed[id] = nil
        InstagramProfiles.shared.noteAddress(id)
    }

    func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { stopped(web, error) }
    func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { stopped(web, error) }

    private static func siteName(_ url: URL, _ p: IGProfile) -> String {
        guard let host = url.host, let home = p.home.host?.replacingOccurrences(of: "www.", with: ""), host != home, !host.hasSuffix("." + home) else { return p.siteName }
        return host
    }

    private func stopped(_ web: WKWebView, _ error: Error) {
        guard let id = account(web) else { return }
        let url = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? loading[id] ?? web.url
        loading[id] = nil
        let code = (error as NSError).code, domain = (error as NSError).domain
        // Stopped on purpose, replaced by another page, or turned into a download: not a failure.
        if code == NSURLErrorCancelled { return }
        slow.remove(id)
        if domain == "WebKitErrorDomain" { return }
        let ig = InstagramProfiles.shared
        guard let url, let p = ig.profiles.first(where: { $0.id == id }) else { return }
        guard ig.accessState(for: p) == .ready else { interrupted[id] = url; return }
        guard p.usesDedicatedTunnel else {
            AppLog.write("account: a \(p.siteName) page didn't load host=\(url.host ?? "") error=\(domain) \(code)")
            failed[id] = Failure(url: url, message: WeChatPolicy.loadFailure(site: p.siteName, code: code))
            return
        }
        AppLog.write("vpn: \(p.name)'s page didn't load host=\(url.host ?? "") error=\(domain) \(code)")
        let tunnel = TunnelManager.shared.tunnels.first { $0.id == p.tunnelID }
        failed[id] = Failure(url: url, message: TunnelPolicy.loadFailure(site: Self.siteName(url, p), tunnel: tunnel?.name ?? "the VPN tunnel", code: code))
        // The tunnel itself may have just died. This finds out sooner than the regular look every 45 seconds,
        // and when it comes back the page is loaded again without a click.
        if let tid = p.tunnelID { Task { _ = try? await AppModel.shared.core.call("vpn.look", ["id": tid]) } }
    }
}
