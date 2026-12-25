import Foundation
import WebKit

/// A click that holds ⌘ opens the link in a new background Frequency page. WebKit does not tell
/// the app that the ⌘ key was down, so a capture-phase listener in every frame forwards the
/// address here before the page or macOS can handle the click. Normal clicks are never touched.
final class BrowserOpenTabRelay: NSObject, WKScriptMessageHandler {
    static let name = "frequencyOpenTab"

    var onOpen: ((String, WKWebView?) -> Void)?

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let href = message.body as? String, !href.isEmpty else { return }
        onOpen?(href, message.webView)
    }

    static let script = WKUserScript(source: """
    (function () {
      if (window.__frequencyOpenTab) return;
      window.__frequencyOpenTab = true;
      function findAnchor(e) {
        if (e.composedPath) {
          var path = e.composedPath();
          for (var i = 0; i < path.length; i++) {
            var node = path[i];
            if (!node || node.nodeType !== 1) continue;
            if (node.tagName === 'A' && (node.getAttribute('href') || node.href)) return node;
            if (node.classList && node.classList.contains('yt-simple-endpoint') && (node.getAttribute('href') || node.href)) return node;
          }
        }
        var el = e.target;
        if (el && el.nodeType !== 1) el = el.parentElement;
        return el && el.closest ? el.closest('a[href], .yt-simple-endpoint[href]') : null;
      }
      function resolveHref(a) {
        var raw = typeof a.href === 'string' ? a.href
          : (a.href && typeof a.href.baseVal === 'string' ? a.href.baseVal : a.getAttribute('href'));
        if (!raw) return '';
        try { return new URL(raw, location.href).href; } catch (_) { return raw; }
      }
      document.addEventListener('click', function (e) {
        if (!e.metaKey || e.defaultPrevented || e.button !== 0) return;
        var a = findAnchor(e);
        if (!a) return;
        var href = resolveHref(a);
        if (!/^https?:/i.test(href)) return;
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        try { window.webkit.messageHandlers.frequencyOpenTab.postMessage(href); } catch (_) {}
      }, true);
    })();
    """, injectionTime: .atDocumentStart, forMainFrameOnly: false)
}
