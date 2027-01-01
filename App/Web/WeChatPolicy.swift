import Foundation

/// What Frequency knows about WeChat's own web page (WeChat Web): its addresses, and the two scripts that read it.
/// Nothing here sends, clicks or types. No AppKit, so the unit tests run the scripts on a page of their own.
enum WeChatPolicy {
    /// Signing in can move an account to another of WeChat's own servers, and the sign-in only counts there.
    static func isOwnHost(_ host: String?) -> Bool {
        host?.range(of: #"^(web[0-9]*\.wechat\.com|wx[0-9]*\.qq\.com)$"#, options: .regularExpression) != nil
    }

    static func home(host: String?, languages: [String] = Locale.preferredLanguages) -> URL {
        URL(string: "https://\(isOwnHost(host) ? host! : "web.wechat.com")/?lang=\(language(languages))")!
    }

    /// WeChat has its page in three languages, and doesn't pick the right one by itself.
    static func language(_ preferred: [String]) -> String {
        let first = preferred.first?.lowercased() ?? ""
        guard first.hasPrefix("zh") else { return "en_US" }
        return ["hant", "-tw", "-hk", "-mo"].contains { first.contains($0) } ? "zh_TW" : "zh_CN"
    }

    /// A file or picture someone sent. WeChat asks for a new window for these, which would stay empty.
    static func isFile(_ url: URL?) -> Bool {
        guard let url, let host = url.host, isOwnHost(host) || isOwnHost(String(host.drop { $0 != "." }.dropFirst())) else { return false }
        if url.path.hasSuffix("/webwxgetmedia") { return true }
        return url.path.hasSuffix("/webwxgetmsgimg")
            && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "fun" && $0.value == "download" } == true
    }

    /// How often a page is opened when WeChat's servers don't answer, and how long each try waits. See `WeChatPage.watch`.
    static let tries = 6
    static let secondsPerTry = 6.0
    /// A page that failed is tried again after this long, as often as it takes.
    static let secondsUntilLater = 300.0

    /// How far WeChat's page got. Its address always ends here; other pages are left alone.
    enum Progress: Int { case nothing, started, ready }

    static func isChatPage(_ url: URL?) -> Bool { ["http", "https"].contains(url?.scheme ?? "") && ["", "/"].contains(url?.path ?? "-") }

    /// Seconds after which a page that got no further is opened again. The last try gets longer than WebKit gives a script.
    static func patience(_ progress: Progress, lastTry: Bool) -> Double {
        switch progress {
        case .ready: return .infinity
        case .started: return lastTry ? 90 : 45
        case .nothing: return lastTry ? 75 : 20
        }
    }

    /// Runs in the page, only reads. WeChat marks its page as soon as its own scripts run, and knows whose account it is once it
    /// got the chats. Before that it needs a code to scan, which comes from yet another server.
    /// A page that can't be asked any more (WeChat renamed something) counts as ready: it is never opened again for that.
    static let progressJS = """
    (() => {
      const c = document.body ? document.body.classList : null;
      if (!c) return 0;
      if (c.contains('unlogin')) {
        if (document.querySelector('.broken_network.show')) return 0;
        const box = document.querySelector('.qrcode'), code = box && box.querySelector('img');
        if (!code || box.classList.contains('hide')) return 2; // signs in without a code
        return code.src.includes('/qrcode/') && code.complete && code.naturalWidth > 0 ? 2 : 0;
      }
      if (!c.contains('loaded')) return 0;
      try { return window.angular.element(document.body).injector().get('accountFactory').getUserName() ? 2 : 1; } catch (e) { return 2; }
    })()
    """

    /// WeChat's own words may be Chinese, and they don't say whose decision it is.
    static func refusal(_ message: String) -> String {
        message + "\n\nWeChat decides which accounts may use its web page, and it didn't let this one in. "
            + "If it says no again, this account can only be used in WeChat's own apps."
    }

    private static let later = "Frequency tries again every few minutes, or you can try now."
    static let notFinished = "WeChat's page opened, but the rest of it didn't arrive. " + later

    static func loadFailure(site: String, code: Int) -> String {
        switch code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed:
            return "Your Mac isn't online. The page opens by itself when it is."
        case NSURLErrorTimedOut:
            return "\(site) didn't answer in time. " + later
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorSecureConnectionFailed:
            return "A secure connection to \(site) couldn't be made, so nothing was loaded. " + later
        default:
            return "\(site) couldn't be reached. " + later
        }
    }

    /// Runs in the page, before its own scripts. It only reads, and tells the isolated script below through a DOM event.
    /// WeChat announces a message only while `isFocus` is false. It starts as true and changes only when the window gets or
    /// loses focus, so a page that opened in the background would never announce anything. Here it says what is really so.
    /// Muted chats and official accounts aren't counted: WeChat doesn't announce those either.
    static let pageJS = """
    (() => {
      try {
        Object.defineProperty(window, 'isFocus', { get: () => document.hasFocus() && !document.hidden, set: () => {}, enumerable: true });
      } catch (e) {}
      let timer = 0, listening = false;
      const say = (d) => document.dispatchEvent(new CustomEvent('__fq_wx', { detail: JSON.stringify(d) }));
      const look = () => {
        timer = 0;
        const body = document.body;
        if (!body) return;
        if (body.classList.contains('unlogin')) { say({ signedIn: false, unread: 0 }); return; }
        if (!body.classList.contains('loaded')) return; // still starting
        try {
          const get = window.angular.element(body).injector().get;
          const chats = get('chatFactory'), contacts = get('contactFactory');
          if (!listening) { get('$rootScope').$on('message:add:success', soon); listening = true; }
          let n = 0;
          for (const user of Object.keys(window._chatContent || {})) {
            const c = contacts.getContact(user, '', true);
            if (c && (c.isMuted() || c.isShieldUser() || c.isBrandContact())) continue;
            n += Number(chats.getUnreadMsgsCount(user)) || 0;
          }
          say({ signedIn: true, unread: n, quiet: !get('accountFactory').isNotifyOpen() });
        } catch (e) {
          say({ signedIn: true, error: String(e).slice(0, 200) });
        }
      };
      const soon = () => { if (!timer) timer = setTimeout(look, 300); };
      for (const e of ['__fq_n', 'visibilitychange', 'click', 'keyup']) document.addEventListener(e, soon, true);
      document.addEventListener('DOMContentLoaded', () => {
        new MutationObserver(soon).observe(document.body, { attributes: true, attributeFilter: ['class'] });
        soon();
      });
      setInterval(look, 15000);
    })();
    """

    /// Runs in Frequency's isolated world, like the other accounts' watcher: hands over what changed.
    static let watcherJS = """
    (() => {
      const post = (m) => { try { window.webkit.messageHandlers.fq.postMessage(m); } catch (e) {} };
      let last = '';
      document.addEventListener('__fq_wx', (e) => {
        if (e.detail === last) return;
        try { post({ wechat: JSON.parse(e.detail) }); last = e.detail; } catch (x) {}
      });
      document.addEventListener('__fq_n', (e) => { try { post({ notify: JSON.parse(e.detail || '{}') }); } catch (x) {} });
    })();
    """
}
