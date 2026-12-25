import SwiftUI
import UserNotifications
import WebKit

/// Fansly runs right on the iPhone (works while the Mac sleeps). One web view, created when you open
/// the tab and thrown away a few minutes after you leave it (or when the app goes to the background),
/// so it costs no memory when you're not using it. Its own cookies, separate from Safari.
@MainActor
final class FanslyWeb: NSObject, WKScriptMessageHandler {
    static let shared = FanslyWeb()
    private(set) var view: WKWebView?
    private var unload: Task<Void, Never>?
    private let store = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "6F1C2E1A-6B0D-4D7B-9E55-2F7C1A3B9D10")!)

    func webView() -> WKWebView {
        unload?.cancel()
        if let v = view { return v }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        let world = WKContentWorld.world(name: "frequency")
        cfg.userContentController.add(self, contentWorld: world, name: "fq")
        cfg.userContentController.addUserScript(WKUserScript(source: Self.isolatedJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        cfg.userContentController.addUserScript(WKUserScript(source: "window.__fqNoDownloads = true;\n" + FanslyPage.js,
                                                             injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.allowsBackForwardNavigationGestures = true
        v.load(URLRequest(url: URL(string: "https://fansly.com/messages")!))
        view = v
        return v
    }

    /// Left the tab: unload after 3 minutes (coming back sooner is instant).
    func hidden() {
        unload?.cancel()
        unload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(180))
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    func backgrounded() { release() }

    private func release() {
        guard let v = view else { return }
        v.stopLoading()
        v.configuration.userContentController.removeAllScriptMessageHandlers()
        v.removeFromSuperview()
        view = nil
    }

    func signOut() {
        release()
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let n = body["notify"] as? [String: Any] else { return }
        let title = (n["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (n["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(title.isEmpty && text.isEmpty), PhoneNav.shared.tab != "fansly" || UIApplication.shared.applicationState != .active else { return }
        let c = UNMutableNotificationContent()
        c.title = title.isEmpty ? "Fansly" : title
        c.body = text.isEmpty ? "New Fansly message" : text
        c.threadIdentifier = "fansly-\(c.title)"
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// Isolated from the page: passes the page's notification events to the app, and keeps videos from autoplaying.
    static let isolatedJS = """
    (() => {
      const post = (m) => { try { window.webkit.messageHandlers.fq.postMessage(m); } catch (e) {} };
      document.addEventListener('__fq_n', (e) => { try { post({ notify: JSON.parse(e.detail || '{}') }); } catch (x) {} });
      const tame = (v) => { if (v.__fq) return; v.__fq = 1; v.preload = 'none'; v.autoplay = false; v.removeAttribute('autoplay'); };
      new MutationObserver(() => document.querySelectorAll('video').forEach(tame)).observe(document.documentElement, { subtree: true, childList: true });
    })();
    """
}

struct FanslyTab: View {
    var body: some View {
        FanslyHost()
            .ignoresSafeArea(edges: .bottom)
            .onDisappear { FanslyWeb.shared.hidden() }
    }
}

private struct FanslyHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ container: UIView, context: Context) {
        let wv = FanslyWeb.shared.webView()
        if wv.superview !== container {
            wv.removeFromSuperview()
            wv.frame = container.bounds
            wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(wv)
        }
    }
}
