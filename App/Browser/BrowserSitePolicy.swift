import Foundation

/// Decisions the browser can make without a web view. The test bundle compiles this file on its
/// own, so a check never opens the Frequency app you are using.
enum BrowserNavigationChoice: Equatable {
    case allow
    case download
}

/// What a click that asks for a new window turns into.
enum BrowserNewWindowChoice: Equatable {
    case refuse
    case newTab
    /// A page a script opened with no size: a new tab that keeps the opener link (like Safari).
    case liveTab
    case window
}

struct BrowserPopupFrame: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

enum BrowserSitePolicy {
    /// Picture and sound may start on their own. This is what the YouTube tab already does.
    static let autoplayAllow = 1
    /// Picture may start. Sound waits for a click. Used for X and Twitter.
    static let autoplayQuiet = 2

    // MARK: a page on this Mac that doesn't answer

    static let signInEnded = "This sign-in couldn't finish: the app that asked for it has stopped waiting.\n\n"
        + "Go back to that app and start the sign-in again. If you didn't start one, you can close this tab."

    static func isThisMac(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "0.0.0.0", "::1"].contains(host.lowercased())
    }

    /// The last step of "sign in with your browser": the site sends the page back to an app that
    /// listens on this Mac for a short time.
    static func isSignInReturn(_ url: URL) -> Bool {
        guard isThisMac(url.host ?? ""),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let names = Set((parts.queryItems ?? []).map { $0.name.lowercased() })
        guard names.contains("code") || names.contains("error") else { return false }
        let path = parts.path.lowercased()
        return names.contains("state") || path.contains("callback") || path.contains("oauth")
    }

    /// Why nothing answered at an address on this Mac. `failed` is the address that failed, never the
    /// tab's own: a sign-in page can still be showing Google's address. Only the name and port are
    /// shown, because the rest can hold a one-time sign-in code.
    static func nothingRunning(at failed: URL) -> String {
        if isSignInReturn(failed) { return signInEnded }
        let place = (failed.host ?? "this Mac") + (failed.port.map { ":\($0)" } ?? "")
        return "Nothing is running at \(place). Start your local site, then press Reload."
    }

    static func isYouTube(_ address: String) -> Bool {
        guard let host = host(of: address) else { return false }
        let exact: Set<String> = ["youtube.com", "youtu.be", "youtube-nocookie.com"]
        return exact.contains(host)
            || host.hasSuffix(".youtube.com")
            || host.hasSuffix(".youtu.be")
            || host.hasSuffix(".youtube-nocookie.com")
    }

    /// Sites whose videos may start quietly (picture, no sound). X autoplays muted videos, so its
    /// sound waits for a click.
    static func isQuietVideoSite(_ address: String) -> Bool {
        guard let host = host(of: address) else { return false }
        return host == "x.com" || host.hasSuffix(".x.com")
            || host == "twitter.com" || host.hasSuffix(".twitter.com")
    }

    /// Reddit's click-first player. It asks the video to play a moment after your click, once a
    /// fetch has finished, and by then WebKit no longer sees the click. Its videos carry sound, so
    /// a quiet-only choice was refused and the player snapped back to paused. Reddit therefore has
    /// to be allowed picture *and* sound; it still only starts from its own play button.
    static func isClickFirstSoundSite(_ address: String) -> Bool {
        guard let host = host(of: address) else { return false }
        return host == "reddit.com" || host.hasSuffix(".reddit.com")
            || host == "redd.it" || host.hasSuffix(".redd.it")
    }

    /// A player can live in an iframe (Reddit's does). A choice set only on the top page never
    /// reaches that iframe, so every frame is offered the choice. Proved in PlaybackPolicyTests.
    static let handsVideoChoiceToFrame = true

    // MARK: per-site choices (keep loaded, never save a login, private pages, PDF)

    /// A host as Frequency stores it: lowercase, no `www.`, no port, no path.
    static func normalizedHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.contains("://"), let u = URL(string: s), let host = u.host {
            s = host
        } else {
            s = s.split(separator: "/").first.map(String.init) ?? s
        }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        if let colon = s.firstIndex(of: ":") { s = String(s[..<colon]) }
        return s
    }

    /// True when `host` is one of the saved hosts or a subdomain of one. A saved `cloudflare.com`
    /// therefore covers `developers.cloudflare.com` and `dash.cloudflare.com`.
    static func host(_ host: String, matchesAny saved: [String]) -> Bool {
        let h = normalizedHost(host)
        guard !h.isEmpty else { return false }
        return saved.contains { entry in
            let e = normalizedHost(entry)
            return !e.isEmpty && (h == e || h.hasSuffix("." + e))
        }
    }

    /// A host Frequency can actually match: letters, digits, dots and hyphens, with at least one dot
    /// (or `localhost`). A typo with a space is rejected instead of silently doing nothing.
    static func isUsableHost(_ raw: String) -> Bool {
        let h = normalizedHost(raw)
        if h == "localhost" { return true }
        guard !h.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard h.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return h.contains(".") && !h.hasPrefix(".") && !h.hasSuffix(".") && !h.contains("..")
    }

    /// The address's host is on the person's Keep list.
    static func keepListMatches(address: String, list: [String]) -> Bool {
        guard let host = host(of: address) else { return false }
        return self.host(host, matchesAny: list)
    }

    /// Saving a login is turned off for this address's host.
    static func neverSaveMatches(address: String, list: [String]) -> Bool {
        guard let host = host(of: address) else { return false }
        return self.host(host, matchesAny: list)
    }

    /// Dedicated persistent WebKit data store for Profile 2, so a second account
    /// there never switches the account in your main tabs.
    static let profile2StoreID = UUID(uuidString: "5B0E7C1A-2D64-4F0B-8C35-91A7E3D6F402")!

    /// Dedicated persistent store for Profile 3. Never shared with the main browser, the other profiles, YouTube, Instagram, Fansly or
    /// private pages.
    static let profile3StoreID = UUID(uuidString: "C83F19D2-6A47-4E8D-B1F6-0D25A9E47B13")!
    /// Dedicated persistent store for Profile 4. Never shared with the main browser, the other profiles,
    /// YouTube, Instagram, Fansly or private pages.
    static let profile4StoreID = UUID(uuidString: "17A6D4F8-93BE-4C21-A5E0-6F48C2B70D9E")!
    /// The main YouTube tabs' own store (see `YouTubeBrowser`).
    static let youtubeStoreID = UUID(uuidString: "B7C2A5E8-4A3D-4F19-9A6E-60C1F2D4E8B1")!

    /// True when `address` is on the same site as `home`.
    static func isOnSite(_ address: String, of home: String) -> Bool {
        guard let page = host(of: address), let base = host(of: home) else { return false }
        let strip = { (h: String) in h.hasPrefix("www.") ? String(h.dropFirst(4)) : h }
        var wanted = [strip(base)]
        if wanted == ["x.com"] { wanted.append("twitter.com") }
        let h = strip(page)
        return wanted.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// A link that says which profile it belongs to: `https://x.com/home#fq=profile2`. A page can mark
    /// its links this way, so each opens with the right account already signed in. The mark is taken off before the
    /// page loads. nil: no mark, or an unknown profile.
    static func profileLink(_ address: String) -> (address: String, profile: String)? {
        guard var parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(), scheme == "https",
              let mark = parts.fragment, mark.hasPrefix("fq=") else { return nil }
        let profile = String(mark.dropFirst(3))
        guard ["main", "profile2", "profile3", "profile4"].contains(profile) || accountMark(profile) != nil else { return nil } // the names in BrowserProfile
        parts.fragment = nil
        guard let clean = parts.string else { return nil }
        return (clean, profile)
    }

    /// `fansly`, `fansly-2`, `instagram`…: an account of the sidebar, counted in its order. Its own tab is shown; no address is loaded.
    static func accountMark(_ profile: String) -> (site: String, number: Int)? {
        let parts = profile.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard let site = parts.first, ["fansly", "instagram"].contains(site), parts.count <= 2 else { return nil }
        guard parts.count == 2 else { return (site, 1) }
        guard let number = Int(parts[1]), (1...20).contains(number) else { return nil }
        return (site, number)
    }

    /// Only Claude's own pages may pick a profile. Any other site could otherwise open a page inside one of the extra profiles.
    static func mayPickProfile(host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return ["claude.ai", "claudeusercontent.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Which saved-site store a page uses. A private page gets a brand-new empty store of its own;
    /// a Profile 2 page uses its own persistent store isolated from normal/main YouTube tabs;
    /// changing one tab's choice can therefore never touch another tab, even on the same site.
    enum BrowserDataScope: Equatable {
        case privatePage
        case profile4
        case profile3
        case profile2
        case separate
        case shared
    }

    static func dataScope(privatePage: Bool, profile2: Bool = false, profile3: Bool = false,
                          profile4: Bool = false, separateData: Bool) -> BrowserDataScope {
        if privatePage { return .privatePage }
        if profile4 { return .profile4 }
        if profile3 { return .profile3 }
        if profile2 { return .profile2 }
        if separateData { return .separate }
        return .shared
    }

    /// A safe, readable file name for "Download page as PDF".
    static func pdfFileName(for title: String) -> String {
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // A page title can contain a slash, colon or a very long tail. Keep it short and legal.
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        name = name.components(separatedBy: bad).joined(separator: " ")
        name = name.replacingOccurrences(of: "\n", with: " ")
        name = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if name.count > 80 { name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces) }
        if name.lowercased().hasSuffix(".pdf") { name = String(name.dropLast(4)) }
        if name.isEmpty { name = "Page" }
        return name + ".pdf"
    }

    /// A player page (the YouTube tab's kind of page). Studio and YouTube's account page stay
    /// normal browser pages, because opening Studio has to pass through them.
    static func isLeanTube(_ address: String) -> Bool {
        guard isYouTube(address), let host = host(of: address) else { return false }
        return !isStudioHost(host) && !isYouTubeAccountHost(host)
    }

    /// A redirect from Studio, YouTube's account page, or Google sign-in is part of opening that
    /// page. It stays in the browser tab instead of becoming a new YouTube tab.
    static func keepsYouTubeRedirect(_ address: String) -> Bool {
        guard let host = host(of: address) else { return false }
        return isStudioHost(host) || isYouTubeAccountHost(host)
            || host == "google.com" || host.hasSuffix(".google.com")
    }

    /// The address YouTube would end up at, without the server redirect. YouTube marks its redirects
    /// as binary files, and a player that follows one can end up treating the page as a download.
    /// youtube.com and m.youtube.com become www.youtube.com; youtu.be/ID becomes the watch page.
    static func canonicalYouTube(_ address: String) -> String {
        guard var parts = URLComponents(string: address), let host = parts.host?.lowercased() else { return address }
        if host == "youtu.be" || host == "www.youtu.be" {
            let id = parts.path.split(separator: "/").first.map(String.init) ?? ""
            var items = (parts.queryItems ?? []).filter { $0.name != "si" }
            var out = URLComponents()
            out.scheme = "https"
            out.host = "www.youtube.com"
            if id.isEmpty {
                out.path = "/"
            } else {
                out.path = "/watch"
                items.insert(URLQueryItem(name: "v", value: id), at: 0)
            }
            out.queryItems = items.isEmpty ? nil : items
            return out.string ?? address
        }
        if host == "youtube.com" || host == "m.youtube.com" {
            parts.host = "www.youtube.com"
            parts.scheme = "https"
            if parts.path.isEmpty { parts.path = "/" }
            return parts.string ?? address
        }
        return address
    }

    /// A YouTube page that should go back to being an ordinary browser page: only Studio.
    /// YouTube's account page is part of signing in, so a YouTube page keeps its player through it.
    static func leavesLeanTube(_ address: String) -> Bool {
        guard isYouTube(address), let host = host(of: address) else { return false }
        return isStudioHost(host)
    }

    private static func isStudioHost(_ host: String) -> Bool {
        host == "studio.youtube.com" || host.hasSuffix(".studio.youtube.com")
    }

    private static func isYouTubeAccountHost(_ host: String) -> Bool {
        host == "accounts.youtube.com" || host.hasSuffix(".accounts.youtube.com")
    }

    /// Ad and tracker hosts. A window opened to one of these is an ad popup. A normal redirect is not.
    static let adHosts: [String] = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "googletagservices.com", "google-analytics.com", "analytics.google.com", "googletagmanager.com",
        "adservice.google.com", "amazon-adsystem.com", "adnxs.com", "adsrvr.org",
        "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
        "rubiconproject.com", "pubmatic.com", "openx.net", "casalemedia.com",
        "smartadserver.com", "sharethrough.com", "indexww.com", "bidswitch.net",
        "33across.com", "teads.tv", "moatads.com", "adroll.com",
        "scorecardresearch.com", "quantserve.com", "chartbeat.com",
        "hotjar.com", "mouseflow.com", "fullstory.com", "clarity.ms",
        "mixpanel.com", "amplitude.com", "segment.com", "segment.io",
        "branch.io", "appsflyer.com", "adjust.com", "analytics.tiktok.com",
        "connect.facebook.net", "facebook.net", "ads-twitter.com", "analytics.twitter.com",
        "intergient.com", "btloader.com", "ad-delivery.net", "mentorsticks.com",
        "dns-finder.com", "confiant-integrations.net", "cloudflareinsights.com",
    ]

    static func isAdPopup(_ address: String) -> Bool {
        guard let host = host(of: address) else { return false }
        return adHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    /// A page's "Sign in with Apple / Google / Microsoft" login page. These must open as a real
    /// window that shares the opener's cookies and can report back. A separate page tab breaks the
    /// handshake: the site never hears that the sign-in finished and asks for the email and
    /// password all over again even though the person is already signed in.
    static func isSignInFlow(_ address: String?) -> Bool {
        guard let address, let url = URL(string: address),
              let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        if host == "appleid.apple.com" || host == "idmsa.apple.com" { return true }
        if host == "accounts.google.com" { return true }
        if host == "login.microsoftonline.com" || host == "login.live.com" { return true }
        if host == "auth.openai.com" { return true }
        if host == "github.com", path.hasPrefix("/login/oauth") { return true }
        if host == "www.facebook.com", path.hasPrefix("/dialog/oauth") { return true }
        if (host == "x.com" || host == "twitter.com"), path.contains("/oauth") { return true }
        return false
    }

    /// What happens when a click on a page asks for a new window. Something always happens:
    /// a page you clicked never silently does nothing.
    ///
    /// - An ad is refused (and logged).
    /// - A page that asks for a sized window (sign-in, payment, chat pop-outs) gets a real window,
    ///   so it can talk back to the page that opened it.
    /// - An ordinary link click ("Message a Mod", target=_blank) opens as a new page tab. There is
    ///   no page limit, so a click never has to fall back to a window just because tabs are full.
    /// - Anything else (a script that opened a page with no size, like Agoda's Search button) becomes
    ///   a new page tab that still belongs to the page that opened it, the way Safari does it.
    ///
    /// WebKit only lets a page open a window from a real click, so a page can't open windows by itself.
    static func newWindowChoice(address: String?, linkClick: Bool, hasSize: Bool) -> BrowserNewWindowChoice {
        let address = address ?? ""
        if isAdPopup(address) { return .refuse }
        // A sign-in flow needs the window it opened, even when the page used a plain link click.
        if isSignInFlow(address) { return .window }
        if hasSize { return .window }
        let scheme = URL(string: address)?.scheme?.lowercased()
        if linkClick, scheme == "http" || scheme == "https" { return .newTab }
        // A script that opened a plain page (Agoda's Search, a blank page it fills in later):
        // Safari shows it as a new tab, not a separate window. It keeps the link to its page.
        return .liveTab
    }

    /// The window size a page asked for, kept on screen. No size means a normal page-sized window.
    static func requestedWindowSize(width: Double?, height: Double?) -> (width: Double, height: Double) {
        let w = width.map { min(max($0, 320), 1600) } ?? 1000
        let h = height.map { min(max($0, 240), 1200) } ?? 760
        return (w, h)
    }

    /// A ⌘-clicked link becomes a new page only when it is a real web address. Anything else
    /// (javascript:, a file, an app link) is left to the page itself.
    static func metaClickAddress(_ href: String) -> String? {
        let raw = unwrapRedirect(href)
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url.absoluteString
    }

    /// YouTube sends outside links through youtube.com/redirect?q=… . The new page opens the real
    /// address, so it doesn't turn into a YouTube tab by mistake.
    static func unwrapRedirect(_ address: String) -> String {
        guard isYouTube(address), let parts = URLComponents(string: address),
              parts.path == "/redirect",
              let target = parts.queryItems?.first(where: { $0.name == "q" })?.value,
              let scheme = URL(string: target)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return address }
        return target
    }

    /// Which saved text goes in which box. The email box gets the email. The password box gets
    /// the password. The first email box wins when a page has more than one.
    static func loginFillPairs(fields: [(id: String, isPassword: Bool)],
                               username: String, password: String) -> [[String]] {
        var pairs: [[String]] = []
        if let user = fields.first(where: { !$0.isPassword }) {
            pairs.append([user.id, username])
        }
        if let pass = fields.first(where: { $0.isPassword }) {
            pairs.append([pass.id, password])
        }
        return pairs
    }

    /// Where the saved-login card sits. It prefers the space under the field that was clicked,
    /// and moves above that field when the card would otherwise run off the bottom.
    static func loginPopupFrame(containerWidth: Double, containerHeight: Double,
                                fieldX: Double, fieldY: Double, fieldWidth: Double, fieldHeight: Double,
                                loginCount: Int) -> BrowserPopupFrame {
        let count = max(loginCount, 1)
        let width = min(300, max(160, containerWidth - 16))
        _ = fieldWidth
        let height = min(Double(42 + 46 * count), max(80, containerHeight - 16))
        let x = min(max(8, fieldX), max(8, containerWidth - width - 8))
        let below = fieldY + fieldHeight + 6
        let y = below + height <= containerHeight - 8
            ? below
            : max(8, fieldY - height - 6)
        return BrowserPopupFrame(x: x, y: y, width: width, height: height)
    }

    /// nil leaves WebKit's normal rule: a click starts the video. YouTube itself is not played
    /// in the generic browser; it becomes its own LeanTube tab.
    static func autoplayPolicy(for address: String) -> Int? {
        // Reddit first: it used to share X's quiet choice, which is what refused its unmuted player.
        if isClickFirstSoundSite(address) { return autoplayAllow }
        if isQuietVideoSite(address) { return autoplayQuiet }
        return nil
    }

    /// Where a link clicked inside Frequency should open. When Frequency is already macOS's
    /// default browser, sending an http(s) link through NSWorkspace bounces through LaunchServices
    /// back into Frequency and makes the window blink off/on; opening it directly in-process avoids
    /// that round-trip completely.
    enum InternalLinkTarget: Equatable {
        case inAppBrowser
        case externalWorkspace
    }

    static func linkOpenTarget(scheme: String?, isDefaultBrowser: Bool) -> InternalLinkTarget {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .externalWorkspace
        }
        return isDefaultBrowser ? .inAppBrowser : .externalWorkspace
    }

    static func isPageScheme(_ scheme: String) -> Bool {
        ["http", "https", "about", "file", "data", "blob"].contains(scheme.lowercased())
    }

    /// File types the browser draws itself. Other local files stay with the app that owns them.
    static let localPageExtensions: Set<String> = ["html", "htm", "xhtml", "svg"]

    static func isLocalPageFile(_ path: String) -> Bool {
        localPageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A page saved on this Mac. Accepts a `file://` link or a path
    /// (`/Users/…/page.html`, `~/Desktop/page.html`) when that file exists.
    /// A web address, a missing file, or a file the browser cannot draw returns nil.
    static func localPageAddress(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let path: String
        if s.contains("://") {
            guard let url = URL(string: s), url.isFileURL else { return nil }
            path = url.path
        } else if s == "~" {
            path = NSHomeDirectory()
        } else if s.hasPrefix("~/") {
            path = (NSHomeDirectory() as NSString).appendingPathComponent(String(s.dropFirst(2)))
        } else if s.hasPrefix("/") {
            path = s
        } else {
            return nil
        }
        guard isLocalPageFile(path), FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).absoluteString
    }

    /// The old Image Studio web page. It is now part of Frequency and the file is gone,
    /// so saved links to it open that instead of a "not found" page.
    static func isOldImageStudioPage(_ address: String) -> Bool {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        guard url.isFileURL || (url.scheme == nil && url.path.hasPrefix("/")) else { return false }
        return url.path.hasSuffix("/Frequency/tools/openrouter-image-studio/index.html")
            && !FileManager.default.fileExists(atPath: url.path)
    }

    /// A redirect is followed. A file is saved. A page WebKit can show is shown.
    /// A file WebKit cannot show is saved only when it is the whole page, not a frame inside it.
    static func responseChoice(mainFrame: Bool, statusCode: Int?, contentDisposition: String?,
                               canShowMIMEType: Bool) -> BrowserNavigationChoice {
        if let statusCode, (300...399).contains(statusCode) { return .allow }
        if let contentDisposition {
            let value = contentDisposition.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value.hasPrefix("attachment") { return .download }
        }
        if mainFrame, !canShowMIMEType { return .download }
        return .allow
    }

    /// Lean mode hides comments unless you ask to see them. With lean mode off, comments stay.
    static func hidesComments(lean: Bool, showComments: Bool) -> Bool { lean && !showComments }

    static func commentHideCSS(lean: Bool, showComments: Bool) -> String {
        guard hidesComments(lean: lean, showComments: showComments) else { return "" }
        return "#comments, ytd-comments, ytd-comment-section-renderer, ytd-comments-header-renderer { display: none !important; }\n"
    }

    // MARK: YouTube defaults that never depend on a setting

    /// Ambient mode (the coloured glow YouTube paints around the video) is never drawn, whatever
    /// the lean setting, layout or Studio mode. YouTube keeps that choice in its own account
    /// preferences with no page call to change it (its `updateCinematicSettings` only shows or hides
    /// the menu row), so the glow's layers are taken off the page instead.
    static let youTubeDefaultsCSS = "#cinematics, #cinematics-container, #cinematics-full-bleed-container, .ytp-cinematics { display: none !important; } " + youTubeWideVideoCSS

    /// Cinema-shaped videos (about 2.4:1): YouTube keeps the player at least 380 px tall, so it asks for
    /// a left column over 900 px wide. Next to the queue that is wider than the tab: the title was cut
    /// off on the left and the page scrolled sideways (2026-12-26). A lower smallest height lets the
    /// column shrink, and YouTube sizes the player from the same number. Other shapes are left alone.
    static let youTubeWideVideoCSS = "html body ytd-watch-flexy[is-extra-wide-video_] { --ytd-watch-flexy-min-player-height: 240px !important; } "
        + "html body ytd-watch-flexy[is-extra-wide-video_][is-two-columns_] #columns, html body ytd-watch-flexy[is-extra-wide-video_][is-two-columns_] #primary { min-width: 0 !important; }"

    /// Runs on every YouTube page, in every mode:
    /// 1. keeps the ambient glow off (the style above, put back if YouTube's page swap drops it);
    /// 2. captions start OFF on every video. YouTube turns them on by itself from a remembered
    ///    choice, an account setting or a muted start; that is switched back off with the player's
    ///    own calls (`isSubtitlesOn` / `toggleSubtitles`, read from YouTube's player on 14 Dec 2026).
    ///    If YOU turn captions on (the CC button, the `c` key, or the Subtitles row of the gear menu)
    ///    they stay on for that video; the next video starts with them off again.
    static let youTubeDefaultsJS: String = """
    (() => {
      if (window.__frequencyYTDefaults) return;
      const state = window.__frequencyYTDefaults = { turnedOff: 0, wantedFor: '', checks: 0 };
      const css = \(String(reflecting: youTubeDefaultsCSS));
      const addStyle = () => {
        if (document.getElementById('frequency-yt-defaults')) return;
        const el = document.createElement('style');
        el.id = 'frequency-yt-defaults';
        el.textContent = css;
        (document.head || document.documentElement).appendChild(el);
      };
      const player = () => document.getElementById('movie_player') || document.querySelector('.html5-video-player');
      const videoID = () => {
        try { const d = player().getVideoData(); if (d && d.video_id) return d.video_id; } catch (e) {}
        try { return new URLSearchParams(location.search).get('v') || location.pathname; } catch (e) { return ''; }
      };
      const captionsOff = () => {
        state.checks++;
        const p = player();
        if (!p || typeof p.isSubtitlesOn !== 'function') return;
        const id = videoID();
        if (id && state.wantedFor === id) return;      // you turned them on for this video
        let on = false;
        try { on = !!p.isSubtitlesOn(); } catch (e) { return; }
        if (!on) return;
        try { p.toggleSubtitles(); } catch (e) {}
        try { if (p.isSubtitlesOn()) p.setOption('captions', 'track', {}); } catch (e) {}
        try { if (!p.isSubtitlesOn()) state.turnedOff++; } catch (e) {}
      };
      // Captions arrive a moment after a video starts, so look a few times, then stop: no timer
      // runs while a video simply plays.
      let timer = 0, left = 0;
      const watch = () => {
        addStyle();
        left = 16;                                   // 16 looks, half a second apart = 8 seconds
        if (timer) return;
        timer = setInterval(() => {
          captionsOff();
          if (--left <= 0) { clearInterval(timer); timer = 0; }
        }, 500);
      };
      const typing = (t) => !!t && (t.isContentEditable || /^(input|textarea|select)$/i.test(t.tagName || ''));
      // Your own choice: a real click on CC or in the gear menu, or the `c` key outside a text box.
      document.addEventListener('click', (e) => {
        if (!e.isTrusted || !e.target || !e.target.closest) return;
        if (e.target.closest('.ytp-subtitles-button, .ytp-settings-menu, .ytp-popup')) state.wantedFor = videoID();
      }, true);
      document.addEventListener('keydown', (e) => {
        if (!e.isTrusted || e.metaKey || e.ctrlKey || e.altKey || typing(e.target)) return;
        if (e.key === 'c' || e.key === 'C') state.wantedFor = videoID();
      }, true);
      document.addEventListener('yt-navigate-finish', watch, true);
      document.addEventListener('loadeddata', (e) => { if (e.target && e.target.tagName === 'VIDEO') watch(); }, true);
      document.addEventListener('playing', (e) => { if (e.target && e.target.tagName === 'VIDEO') watch(); }, true);
      watch();
    })();
    """

    /// The CSS the YouTube page actually receives. One copy, shared by the YouTube tab and a
    /// YouTube page opened in the browser, so the two cannot drift.
    static func leanCSS(showQueue: Bool, showComments: Bool) -> String {
        let base = """
        #cinematics, #cinematics-container, .ytp-cinematics { display: none !important; }
        \(commentHideCSS(lean: true, showComments: showComments))\
        #chat, ytd-live-chat-frame, ytd-watch-flexy #chat-container, ytd-watch-flexy #chat { display: none !important; }
        #related, ytd-watch-next-secondary-results-renderer ytd-compact-video-renderer, ytd-watch-next-secondary-results-renderer yt-lockup-view-model { display: none !important; }
        ytd-reel-shelf-renderer, ytd-rich-shelf-renderer[is-shorts], ytd-shorts, #shorts-container { display: none !important; }
        ytd-video-preview, #inline-preview-player, .ytp-inline-preview-scrim, #video-preview-container { display: none !important; }
        #masthead-ad, #player-ads, ytd-display-ad-renderer, ytd-ad-slot-renderer, ytd-promoted-sparkles-web-renderer, .ytp-ad-module, ytd-merch-shelf-renderer { display: none !important; }
        """
        guard showQueue else {
            return base + """
            #secondary, #related, ytd-watch-next-secondary-results-renderer, ytd-item-section-renderer#related { display: none !important; }
            /* With the right column gone, let the player use the window instead of leaving a gap. */
            ytd-watch-flexy #primary { max-width: 100% !important; }
            ytd-watch-flexy #primary-inner { max-width: 1280px; margin-left: auto !important; margin-right: auto !important; }
            """
        }
        return base + """
        body:not(.frequency-has-queue) #secondary { display: none !important; }
        /* In a narrow window YouTube moves the queue under the video; an empty right column would push the page sideways. */
        body.frequency-has-queue ytd-watch-flexy[is-two-columns_] #secondary { display: block !important; }
        ytd-watch-flexy:not([is-two-columns_]) #secondary { display: none !important; }
        #secondary ytd-watch-next-secondary-results-renderer,
        #secondary ytd-compact-video-renderer,
        #secondary yt-lockup-view-model,
        #secondary ytd-item-section-renderer#related,
        #secondary ytd-reel-shelf-renderer,
        #secondary ytd-rich-shelf-renderer { display: none !important; }
        body.frequency-has-queue #secondary ytd-playlist-panel-renderer,
        body.frequency-has-queue #below ytd-playlist-panel-renderer { display: block !important; }
        ytd-watch-flexy #primary { max-width: none !important; }
        ytd-watch-flexy #primary-inner { max-width: 1280px; margin-left: 0 !important; margin-right: 0 !important; }
        """
    }

    /// The codec YouTube actually chose, read from the video stream's `itag`. This is how "Prefer
    /// H.264" is checked against facts instead of the switch's position. YouTube only offers H.264
    /// up to 1080p; 1440p and 4K are VP9 or AV1, so those stay software-decoded by design.
    static func youTubeCodecName(itag: Int) -> String? {
        switch itag {
        case 160: return "H.264 144p"
        case 133, 5: return "H.264 240p"
        case 134, 18: return "H.264 360p"
        case 135: return "H.264 480p"
        case 136, 22: return "H.264 720p"
        case 137: return "H.264 1080p"
        case 278: return "VP9 144p"
        case 242, 331: return "VP9 240p"
        case 243, 332: return "VP9 360p"
        case 244, 333: return "VP9 480p"
        case 247, 334: return "VP9 720p"
        case 248, 335: return "VP9 1080p"
        case 271, 336: return "VP9 1440p"
        case 272, 313, 337: return "VP9 2160p"
        case 394: return "AV1 144p"
        case 395: return "AV1 240p"
        case 396: return "AV1 360p"
        case 397: return "AV1 480p"
        case 398: return "AV1 720p"
        case 399: return "AV1 1080p"
        case 400: return "AV1 1440p"
        case 401: return "AV1 2160p"
        case 402: return "AV1 4320p"
        default: return nil
        }
    }

    /// A one-line, plain-words summary of a measured YouTube memory check. A pass that used more
    /// memory says so; it is never rounded up to "saved 0".
    static func youTubeMemorySummary(normalMB: Int, h264MB: Int, leanMB: Int) -> String {
        func change(_ saved: Int, _ what: String) -> String {
            if saved > 0 { return "\(what) saved \(saved) MB" }
            if saved < 0 { return "\(what) used \(-saved) MB more" }
            return "\(what) changed nothing"
        }
        return "normal \(normalMB) MB, H.264 \(h264MB) MB, lean \(leanMB) MB. "
            + change(normalMB - h264MB, "H.264") + "; "
            + change(h264MB - leanMB, "lean mode") + "."
    }

    // MARK: YouTube watch history

    /// YouTube saves a video to your watch history from `/api/stats/playback` when a video starts
    /// and `/api/stats/watchtime` every few seconds after, and verifies the session via
    /// `/ptracking`, `/api/stats/atr` (anti-tamper XHR), `/api/stats/qoe`, and `/youtubei/v1/att/`
    /// (attestation). They sit next to real tracking under `/api/stats/`; when
    /// `atr` or `qoe` is blocked, YouTube still answers 204 to `playback`/`watchtime` but silently
    /// discards watch history server-side (2026-12-07).
    static let youTubeHistoryKinds = ["playback", "watchtime", "atr"]
    /// Everything let through for history and session verification. `/ptracking` fires together
    /// with `playback` when a video starts (2026-12-02); `/api/stats/atr` and `/api/stats/qoe`
    /// verify the playback session (2026-12-07).
    static let youTubeHistoryPaths = [
        "/api/stats/playback",
        "/api/stats/watchtime",
        "/api/stats/atr",
        "/api/stats/qoe",
        "/ptracking",
    ]
    /// Attestation endpoints (`/youtubei/v1/att/get`, `/youtubei/v1/att/log_event`, etc.) must
    /// also reach YouTube so `atr` tokens validate the session.
    static let youTubeAttestationPrefix = "/youtubei/v1/att/"

    /// How YouTube learns which recommendations were on your screen and ignored: `visualElementShown`
    /// and `scrollEvent` go out in `log_event` (read from the live page, 2026-12-17: thousands per
    /// minute of scrolling). Blocked as "tracking" until then, so videos you had skipped again and
    /// again looked brand new to YouTube and kept coming back. Ads and other trackers stay blocked.
    static let youTubeSeenPath = "/youtubei/v1/log_event"

    static func isYouTubeHistoryPing(_ address: String) -> Bool {
        guard let url = URL(string: address), let host = url.host?.lowercased(),
              host == "youtube.com" || host.hasSuffix(".youtube.com") else { return false }
        let path = url.path.lowercased()
        return youTubeHistoryPaths.contains(path) || path.hasPrefix(youTubeAttestationPrefix)
    }

    /// The same test the page script makes before it answers a request locally. Used by the tests
    /// (through JavaScriptCore) and by the YouTube tab's injected script, so the two cannot differ.
    static let youTubeTelemetryFilterJS = #"""
    const __frequencyYTKeepPath = /^\/(api\/stats\/(playback|watchtime|atr|qoe)|ptracking|youtubei\/v1\/(log_event|att(\/.*)?))([?#]|$)/i;
    const __frequencyYTKeep = u => {
      const s = String(u || '');
      // In the page, let the browser read the address (full, "//host/…" or "/…" all work).
      if (typeof URL === 'function' && typeof location !== 'undefined') {
        try {
          const x = new URL(s, location.href);
          return /(^|\.)youtube\.com$/i.test(x.hostname) && __frequencyYTKeepPath.test(x.pathname);
        } catch (e) { return false; }
      }
      // Outside a page (the tests): the same rule written out. Relative addresses are YouTube's own.
      const m = /^(?:(?:https?:)?\/\/([a-z0-9.-]+)(?::\d+)?)?(\/[^?#]*)/i.exec(s);
      if (!m) return false;
      if (m[1] && !/(^|\.)youtube\.com$/i.test(m[1])) return false;
      return __frequencyYTKeepPath.test(m[2]);
    };
    const __frequencyYTBlocked = u => !__frequencyYTKeep(u) &&
      /\/api\/stats\/|\/ptracking|\/pagead\/|\/get_midroll_info|log_event|google-analytics|googletagmanager|doubleclick|googlesyndication|googleadservices|play\.google\.com\/log/i.test(String(u || ''));
    """#

    /// WebKit's own blocklist for the YouTube tab: tracking and ads never leave the Mac. The final
    /// `ignore-previous-rules` rules let watch-history, session-attestation and seen-video requests through
    /// again; WebKit's rule syntax has no "a|b", so each one is its own rule.
    static let youTubePrivacyRules = #"""
    [
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/api/stats/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/ptracking"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/pagead/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/get_midroll_info"},"action":{"type":"block"}},
      {"trigger":{"url-filter":".*/youtubei/v1/log_event"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*googlevideo\\.com/api/stats/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://play\\.google\\.com/log"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*google-analytics\\.com/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*googletagmanager\\.com/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*doubleclick\\.net/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*googlesyndication\\.com/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*googleadservices\\.com/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/api/stats/playback"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/api/stats/watchtime"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/api/stats/atr"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/api/stats/qoe"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/ptracking"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/youtubei/v1/att/"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*youtube\\.com/youtubei/v1/log_event"},"action":{"type":"ignore-previous-rules"}}
    ]
    """#

    /// Storyboard scrubbing frames and animated WebP hover previews are never downloaded. Static
    /// JPEG thumbnails still load, as they should. Applied with or without lean mode: they are not
    /// a layout choice, only wasted memory and bandwidth.
    static let youTubeThumbnailRules = #"""
    [
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*ytimg\\.com/sb/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*ytimg\\.com/an_webp/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([a-z0-9-]+\\.)*ytimg\\.com/(vi/)?[^?]*storyboard[^?]*"},"action":{"type":"block"}}
    ]
    """#

    /// What one watch-history request's answer means, in plain words. `status` is the HTTP status
    /// the page saw; -1 means the page couldn't tell (the request still went out).
    enum YouTubeHistoryResult: Equatable {
        case saved
        case unknown
        case failed(String)
    }

    static func youTubeHistoryResult(status: Int) -> YouTubeHistoryResult {
        switch status {
        case 200..<400: return .saved
        case -1: return .unknown
        case 0: return .failed("The request to save it didn't get an answer.")
        case 401, 403: return .failed("YouTube refused it (error \(status)). Signing in to YouTube again usually fixes this.")
        default: return .failed("YouTube answered with error \(status).")
        }
    }

    /// YouTube sends a history report every few seconds while a video plays, and one lost request
    /// is retried straight away. A card must not appear on that single blip (2026-12-07: one
    /// `status=0`, then a successful report 75 seconds later). Only a run of failures is worth
    /// telling anyone about; one success clears the run.
    struct HistoryAlarm {
        static let threshold = 3
        private(set) var failures = 0
        private(set) var showing = false

        enum Action: Equatable { case none, show, clear }

        mutating func report(_ result: YouTubeHistoryResult) -> Action {
            switch result {
            case .saved:
                failures = 0
                guard showing else { return .none }
                showing = false
                return .clear
            case .unknown:
                return .none
            case .failed:
                failures += 1
                guard failures >= Self.threshold, !showing else { return .none }
                showing = true
                return .show
            }
        }
    }

    private static func host(of address: String) -> String? {
        // "reddit.com." is the same site as "reddit.com".
        guard var host = URL(string: address)?.host?.lowercased() else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }
}

/// A YouTube queue ("Add to queue") lives only inside the open page: YouTube forgets it on every fresh
/// load, even though its temporary list id stays in the address. So Frequency remembers the video ids and
/// puts them back with YouTube's own "add to queue" command (`pageJS`).
struct YouTubeQueue: Equatable {
    static let maxVideos = 200
    /// Video ids in the queue's order.
    var ids: [String]
    /// The place of the video being watched.
    var current: Int

    /// Nil unless it is worth remembering: two or more videos with real ids.
    init?(ids: [String], current: Int) {
        guard ids.count > 1, ids.indices.contains(current), ids.allSatisfy(Self.isVideoID) else { return nil }
        // A huge queue keeps the part around the current video, never just the start.
        let from = min(max(0, current - 50), max(0, ids.count - Self.maxVideos))
        self.ids = Array(ids[from..<min(ids.count, from + Self.maxVideos)])
        self.current = current - from
    }

    init?(record: Any?) {
        guard let d = record as? [String: Any], let ids = d["ids"] as? [String], let at = d["current"] as? Int else { return nil }
        self.init(ids: ids, current: at)
    }

    var record: [String: Any] { ["ids": ids, "current": current] }

    static func isVideoID(_ id: String) -> Bool {
        id.count == 11 && id.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }
    }

    /// The video a watch page is on.
    static func video(in address: String) -> String? {
        guard BrowserSitePolicy.isLeanTube(address), let parts = URLComponents(string: BrowserSitePolicy.canonicalYouTube(address)),
              parts.path == "/watch" else { return nil }
        return parts.queryItems?.first { $0.name == "v" }?.value
    }

    /// Where this page is in the queue, or nil when its video isn't part of it. The address can be one
    /// video ahead of the last report, and a queue may hold a video twice: the nearest place wins.
    func place(of address: String) -> Int? {
        guard let video = Self.video(in: address) else { return nil }
        return ids.indices.filter { ids[$0] == video }.min { abs($0 - current) < abs($1 - current) }
    }

    /// The page to open when a tab comes back on a page without the video (a search with the small player).
    var currentAddress: String { "https://www.youtube.com/watch?v=\(ids[current])" }

    static let handler = "frequencyYouTubeQueue"

    /// Reports every change of the queue, and puts a remembered one back when the app answers `ask`.
    /// One page event covers add, remove, reorder, next and clear, so nothing polls while a video plays.
    static let pageJS = #"""
    (() => {
      if (window.__frequencyQueue || location.hostname !== 'www.youtube.com') return;
      const post = (m) => { try { window.webkit.messageHandlers.frequencyYouTubeQueue.postMessage(m); } catch (e) {} };
      const nap = (ms) => new Promise(r => setTimeout(r, ms));
      const until = async (test, ms) => {
        const end = Date.now() + ms;
        for (;;) {
          let v = null; try { v = test(); } catch (e) {}
          if (v) return v;
          if (Date.now() > end) return null;
          await nap(250);
        }
      };
      const data = () => { try { return document.querySelector('yt-playlist-manager').getPlaylistData() || null; } catch (e) { return null; } };
      const read = () => {
        const d = data();
        // TLPQ is YouTube's own mark for the queue. Saved playlists come back by themselves.
        if (!d || !Array.isArray(d.contents) || !String(d.playlistId || '').startsWith('TLPQ')) return null;
        const ids = [], all = d.contents;
        let current = 0;
        all.forEach((c, i) => {
          const id = c && c.playlistPanelVideoRenderer && c.playlistPanelVideoRenderer.videoId;
          if (i === d.currentIndex) current = ids.length;
          if (id) ids.push(id);
        });
        return ids.length ? { ids: ids, current: Math.min(current, ids.length - 1) } : null;
      };
      const videoNow = () => new URLSearchParams(location.search).get('v') || '';
      let had = false, busy = false, timer = 0;
      const report = () => {
        timer = 0;
        if (busy) return;
        const q = read();
        if (q) { had = true; post({ kind: 'queue', ids: q.ids, current: q.current }); return; }
        if (!had) return;                       // an empty page that is still loading is not a cleared queue
        timer = setTimeout(() => {
          timer = 0;
          if (read()) { report(); return; }
          had = false; post({ kind: 'cleared' });
        }, 1200);
      };
      // After a restore YouTube sometimes moves on to the next video but then marks the one before it
      // again in the list (its own `currentIndex` stays right). Put the mark where YouTube's index says.
      // Once per video at most, and only when they disagree.
      let straightened = '', looks = 0;
      const straighten = () => {
        clearTimeout(looks);
        looks = setTimeout(() => {
          try {
            const q = read(), panel = document.querySelector('ytd-playlist-panel-renderer#playlist');
            const rows = [...panel.querySelectorAll('ytd-playlist-panel-video-renderer')];
            if (busy || !q || q.ids[q.current] !== videoNow() || rows.length !== q.ids.length || straightened === videoNow()) return;
            if (rows[q.current].selected && rows.filter(x => x.selected).length === 1) return;
            straightened = videoNow();
            const at = panel.data.currentIndex;
            panel.data = Object.assign({}, panel.data, { contents: panel.data.contents.map((c, i) => c.playlistPanelVideoRenderer
              ? Object.assign({}, c, { playlistPanelVideoRenderer: Object.assign({}, c.playlistPanelVideoRenderer, { selected: i === at }) }) : c) });
            setTimeout(() => post({ kind: 'straightened', ok: !!([...panel.querySelectorAll('ytd-playlist-panel-video-renderer')][q.current] || {}).selected }), 600);
          } catch (e) {}
        }, 1200);
      };
      document.addEventListener('yt-page-data-updated', straighten, true);
      document.addEventListener('yt-playlist-data-updated', straighten, true);
      document.addEventListener('yt-navigate-start', () => { straightened = ''; }, true);
      document.addEventListener('yt-playlist-data-updated', () => { clearTimeout(timer); timer = setTimeout(report, 150); }, true);

      const add = (ids) => {
        const app = document.querySelector('ytd-app');
        app.dispatchEvent(new CustomEvent('yt-action', { bubbles: true, composed: true, detail: {
          actionName: 'yt-service-request', returnValue: [], optionalAction: false,
          args: [app, { clickTrackingParams: '', commandMetadata: { webCommandMetadata: { sendPost: true } },
            signalServiceEndpoint: { signal: 'CLIENT_SIGNAL', actions: [{ clickTrackingParams: '', addToPlaylistCommand: {
              openMiniplayer: false, openListPanel: true, videoId: ids[0], videoIds: ids, listType: 'PLAYLIST_EDIT_LIST_TYPE_QUEUE',
              onCreateListCommand: { clickTrackingParams: '', commandMetadata: { webCommandMetadata: { sendPost: true, apiUrl: '/youtubei/v1/playlist/create' } },
                createPlaylistServiceEndpoint: { videoIds: ids, params: 'CAQ%3D' } } } }] } }] } }));
      };
      // YouTube starts a new queue with the video on screen, then the added ones. Moving that first
      // row down past the videos you had already watched is what a drag in the list does.
      const moveCurrentAfter = async (before) => {
        const now = read().ids;
        let n = 0;
        before.forEach(id => { if (now[n + 1] === id) n++; });   // a deleted video is simply not there
        if (!n) return true;
        const panel = document.querySelector('ytd-playlist-panel-renderer#playlist');
        const rows = await until(() => {
          const r = [...panel.querySelectorAll('ytd-playlist-panel-video-renderer')];
          return r.length >= now.length ? r : null;
        }, 6000);
        if (!rows || typeof panel.handleDrop !== 'function') return false;
        rows[n].after(rows[0]);
        panel.handleDrop({ currDragItem: rows[0] });
        return !!(await until(() => read().ids[n] === now[0] && read().current === n, 3000));
      };
      const restore = async (video, before, after) => {
        if (busy) return;
        busy = true;
        let result = 'page not ready';
        try {
          const ready = await until(() => videoNow() !== video
            || (document.querySelector('yt-playlist-manager') && document.querySelector('ytd-watch-flexy').data
                && document.querySelector('ytd-playlist-panel-renderer#playlist')), 30000);
          // Normally the player is there within a second. A video that can't play (removed, or YouTube
          // wants a check first) never gets one, and its queue must come back all the same.
          await until(() => videoNow() !== video || document.querySelector('#movie_player').getVideoData().video_id, 6000);
          const d = data();
          if (ready && videoNow() !== video) result = 'left';
          else if (ready && d && d.contents && d.contents.length > 1) result = 'left';   // a queue is already here
          else if (ready) {
            result = 'YouTube did not take the videos';
            add(before.concat(after));
            if (await until(() => read() && read().ids.length > 1, 15000)) {
              await nap(300);
              result = await moveCurrentAfter(before) ? 'ok' : 'order';
            }
          }
        } catch (e) { result = 'error ' + String(e).slice(0, 120); }
        busy = false;
        const q = read();
        post({ kind: 'restored', result: result, have: q ? q.ids.length : 0 });
        report();
      };
      window.__frequencyQueue = { restore: restore };
      post({ kind: 'ask' });
    })();
    """#
}
