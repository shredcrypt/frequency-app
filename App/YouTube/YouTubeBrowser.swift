import AppKit
import SwiftUI
import WebKit

/// YouTube inside Frequency: one web view, tuned for RAM and privacy.
///
/// • Tracking/ad requests (stats, pagead, doubleclick) are blocked by WebKit itself,
///   except the watch-history and session-verification requests (/api/stats/playback, /watchtime,
///   /ptracking, /api/stats/atr, /api/stats/qoe, and /youtubei/v1/att/) and /youtubei/v1/log_event,
///   which tells YouTube which recommendations you saw and skipped.
/// • H.264/AVC is preferred by hiding AV1/VP9 from MediaSource/canPlayType, so the Mac's hardware video
///   engine decodes it instead of keeping big software-decoder buffers in RAM.
/// • The ambient canvas (#cinematics), comments, live chat, recommendations, Shorts shelves, hover
///   previews and animated WebP/storyboard thumbnails are removed or blocked (lean mode).
/// • Leaving the tab keeps the sound playing. The page is freed after three minutes only when nothing
///   is playing. Closing YouTube always stops playback and unloads the page.
@MainActor
@Observable
final class YouTubeBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = YouTubeBrowser(zoomKey: "youtube")
    /// Extra LeanTube tabs opened from the browser. The permanent tab is `shared` and is not in here.
    /// Observable, so a YouTube page that appears before its player exists (after a restart, for
    /// example) redraws once the player is made instead of staying blank with dead buttons.
    private static var extras: [String: YouTubeBrowser] {
        get { LeanTubePlayers.shared.players }
        set { LeanTubePlayers.shared.players = newValue }
    }
    static let homeURL = URL(string: "https://www.youtube.com/")!
    /// A stable, separate cookie store so your YouTube sign-in survives (and stays out of the other browser).
    private static let storeID = BrowserSitePolicy.youtubeStoreID
    private static let rulesVersion = "v5" // v2: watch history let through; v3: + ptracking; v4: + atr, qoe, att; v5: + log_event (seen videos)

    var address = ""
    private(set) var title = ""
    private(set) var canBack = false
    private(set) var canForward = false
    private(set) var loading = false
    private(set) var closed = false
    private(set) var failure: String?
    /// One card when a watched video can't reach your YouTube watch history (signed out, or YouTube
    /// refused the request). Nil when history is being saved.
    private(set) var historyProblem: String?
    /// The card's button: sign in, or just look at the history page.
    private(set) var historyNeedsSignIn = false

    /// One card when the remembered queue couldn't be put back. Nil when all is well.
    private(set) var queueProblem: String?

    @ObservationIgnored private(set) var view: WKWebView?
    @ObservationIgnored private var unload: Task<Void, Never>?
    @ObservationIgnored private var watchers: [NSKeyValueObservation] = []
    @ObservationIgnored private var lastHost = ""
    @ObservationIgnored private var lastRemount = Date.distantPast
    @ObservationIgnored private static var rules: [String: WKContentRuleList] = [:]
    @ObservationIgnored private static var ruleTasks: [String: Task<WKContentRuleList?, Never>] = [:]
    @ObservationIgnored private let pageRelay = BrowserFormRelay()
    /// Hears each watch-history request the page sends (see `historyWatchJS`).
    @ObservationIgnored private let historyRelay = BrowserFormRelay()
    /// Hears every change of the queue (see `YouTubeQueue`).
    @ObservationIgnored private let queueRelay = BrowserFormRelay()
    /// A ⌘-click on a YouTube link opens it as a new Frequency page.
    @ObservationIgnored private let openTabRelay = BrowserOpenTabRelay()
    @ObservationIgnored private var historyCounts: [String: Int] = [:]
    /// One lost request is normal; only a run of them is worth a card. See `HistoryAlarm`.
    @ObservationIgnored private var historyAlarm = BrowserSitePolicy.HistoryAlarm()
    @ObservationIgnored private var historyCardClosed = false
    @ObservationIgnored private var historyWatchLogged = false
    static let historyHandler = "frequencyYouTubeHistory"
    @ObservationIgnored private let zoomKey: String
    /// The browser tab that owns this player. The permanent tab uses "youtube".
    @ObservationIgnored var onUpdate: ((String, String) -> Void)?
    @ObservationIgnored var popupOwner = "youtube"
    @ObservationIgnored private var retiring = false
    /// The view on screen that holds this player's page. A page made again (Home, a link pasted
    /// in, memory freed and woken) goes straight back into it, so it never stays blank.
    @ObservationIgnored weak var host: NSView?
    /// "youtube" for the permanent tab, "youtube page" for a YouTube page opened from the browser.
    @ObservationIgnored var logName = "youtube"
    /// True while another tab is in front. Leaving is reported by both the tab switch and the view
    /// going away; this keeps it to one timer and one log line.
    @ObservationIgnored private var away = false
    /// This page alone is private: it uses a fresh empty store and is not added to history.
    @ObservationIgnored var privatePage = false
    /// This page uses the isolated persistent Profile 2 store instead of the main YouTube store.
    @ObservationIgnored var profile2Page = false
    /// This page uses the isolated "Profile 3" store instead of the main YouTube store.
    @ObservationIgnored var profile3Page = false
    /// This page uses the isolated "Profile 4" store instead of the main YouTube store.
    @ObservationIgnored var profile4Page = false

    /// One player for one browser tab. Sign-in and settings stay shared with the permanent tab
    /// unless this tab is Private or Profile 2.
    static func player(for tabID: String, onUpdate: @escaping (String, String) -> Void) -> YouTubeBrowser {
        let player = extras[tabID] ?? YouTubeBrowser(zoomKey: "browser:" + tabID)
        player.popupOwner = tabID
        player.logName = "youtube page \(tabID.prefix(4))"
        player.privatePage = BrowserModel.shared.isPrivatePage(tabID)
        player.profile2Page = BrowserModel.shared.isProfile2Page(tabID)
        player.profile3Page = BrowserModel.shared.isProfile3Page(tabID)
        player.profile4Page = BrowserModel.shared.isProfile4Page(tabID)
        player.onUpdate = onUpdate
        extras[tabID] = player
        return player
    }

    static func existing(_ tabID: String) -> YouTubeBrowser? { extras[tabID] }

    static var activeExtraPlayers: [(tabID: String, player: YouTubeBrowser)] {
        extras.map { ($0.key, $0.value) }
    }

    static func discard(_ tabID: String) {
        extras.removeValue(forKey: tabID)?.close()
    }

    static func discardAll() {
        for id in Array(extras.keys) { discard(id) }
    }

    /// Settings changed on every YouTube tab, permanent and extra.
    static func reloadAllForSettings() {
        shared.settingsChanged()
        for player in extras.values { player.settingsChanged() }
    }

    static func cancelAllUnloadTimers() {
        shared.unload?.cancel()
        shared.unload = nil
        for player in extras.values {
            player.unload?.cancel()
            player.unload = nil
        }
    }

    /// Shown as a speaker button on the YouTube tab even when the tab is not selected.
    var audioPlaying = false

    private init(zoomKey: String) {
        self.zoomKey = zoomKey
        super.init()
        pageRelay.onMessage = { [weak self] body, _ in
            MainActor.assumeIsolated {
                guard let self, let kind = body["kind"] as? String else { return }
                if kind == "audio" {
                    let playing = body["playing"] as? Bool ?? false
                    if playing {
                        StudioMode.shared.lastMediaFilter = (self === YouTubeBrowser.shared) ? .youtube : .webPage(self.popupOwner)
                    }
                    guard self.audioPlaying != playing else { return }
                    self.audioPlaying = playing
                    AppLog.write("\(self.logName): sound \(playing ? "started" : "stopped")")
                } else if kind == "favicon", let site = body["site"] as? String,
                          let href = body["href"] as? String {
                    BrowserFaviconStore.shared.remember(host: site, href: href)
                }
            }
        }
        openTabRelay.onOpen = { [weak self] href, webView in
            MainActor.assumeIsolated {
                guard self != nil else { return }
                BrowserModel.shared.openMetaClickedLink(href, from: webView)
            }
        }
        queueRelay.onMessage = { [weak self] body, webView in
            MainActor.assumeIsolated {
                guard let self, let webView, webView === self.view else { return }
                self.queueMessage(body, from: webView)
            }
        }
        historyRelay.onMessage = { [weak self] body, _ in
            MainActor.assumeIsolated {
                guard let self, let kind = body["kind"] as? String else { return }
                if kind == "ready" {
                    if !self.historyWatchLogged {
                        self.historyWatchLogged = true
                        AppLog.write("\(self.logName): watch history watcher on")
                    }
                    return
                }
                if kind == "seen" {
                    // Path only (host's last two parts + path), once per path and way: never the address.
                    AppLog.write("\(self.logName): page request \(body["path"] as? String ?? "?") via=\(body["how"] as? String ?? "?")")
                    return
                }
                if kind == "seenStatus" {
                    let status = (body["status"] as? NSNumber)?.intValue ?? -1
                    AppLog.write("\(self.logName): page response \(body["path"] as? String ?? "?") status=\(status < 0 ? "unknown" : String(status)) via=\(body["how"] as? String ?? "?")")
                    return
                }
                guard BrowserSitePolicy.youTubeHistoryKinds.contains(kind) else { return }
                let status = (body["status"] as? NSNumber)?.intValue ?? -1
                self.historyPing(kind: kind, status: status, how: body["how"] as? String ?? "?")
            }
        }
    }

    // MARK: the queue

    private static let queuesKey = "yt.queues"

    /// The queue remembered for this tab. Written at every change, so a restart, an update, ⌘R or
    /// freed memory all find it. A Private page never leaves one behind.
    private(set) var savedQueue: YouTubeQueue? {
        get {
            guard !privatePage else { return nil }
            return YouTubeQueue(record: UserDefaults.standard.dictionary(forKey: Self.queuesKey)?[popupOwner])
        }
        set {
            var all = UserDefaults.standard.dictionary(forKey: Self.queuesKey) ?? [:]
            guard newValue != nil || all[popupOwner] != nil else { return }
            all[popupOwner] = privatePage ? nil : newValue?.record
            // Tabs that are gone take their queue with them.
            let open = Set(BrowserModel.shared.tabs.map(\.id))
            all = all.filter { $0.key == "youtube" || open.contains($0.key) }
            UserDefaults.standard.set(all, forKey: Self.queuesKey)
        }
    }

    private func queueMessage(_ body: [String: Any], from v: WKWebView) {
        switch body["kind"] as? String {
        case "queue":
            guard let ids = body["ids"] as? [String], let at = (body["current"] as? NSNumber)?.intValue else { return }
            let queue = YouTubeQueue(ids: ids, current: at)
            if queue?.ids.count != savedQueue?.ids.count { AppLog.write("\(logName): queue remembered videos=\(queue?.ids.count ?? 0)") }
            savedQueue = queue
            queueProblem = nil
        case "cleared":
            savedQueue = nil
            AppLog.write("\(logName): queue cleared")
        case "ask":
            guard let queue = savedQueue else { return }
            guard let at = queue.place(of: v.url?.absoluteString ?? "") else {
                // Another page was opened on purpose; an old queue must not turn up there later.
                savedQueue = nil
                AppLog.write("\(logName): queue forgotten, another page was opened")
                return
            }
            AppLog.write("\(logName): putting the queue back videos=\(queue.ids.count) place=\(at + 1)")
            v.callAsyncJavaScript("window.__frequencyQueue.restore(video, before, after); return 1",
                                  arguments: ["video": queue.ids[at], "before": Array(queue.ids[..<at]),
                                              "after": Array(queue.ids[(at + 1)...])],
                                  in: nil, in: .page) { [weak self] result in
                guard case .failure(let e) = result else { return }
                MainActor.assumeIsolated {
                    guard let self, self.view === v else { return }
                    AppLog.write("\(self.logName): queue NOT put back: \(e.localizedDescription)")
                    self.queueProblem = "Your YouTube queue didn't come back. Your videos are still remembered."
                }
            }
        case "straightened":
            AppLog.write("\(logName): queue list marked the wrong video; corrected=\((body["ok"] as? Bool) == true ? "yes" : "no")")
        case "restored":
            let result = body["result"] as? String ?? "?"
            let have = (body["have"] as? NSNumber)?.intValue ?? 0
            AppLog.write("\(logName): queue put back result=\(result) videos=\(have) of \(savedQueue?.ids.count ?? 0)")
            // `order`: every video is there, only the place of the current one is off.
            queueProblem = ["ok", "order", "left"].contains(result) ? nil
                : "Your YouTube queue didn't come back. Your videos are still remembered."
        default: break
        }
    }

    /// The card's button: load the page again, which asks for the queue again.
    func retryQueue() {
        AppLog.write("\(logName): queue card button pressed (try again)")
        queueProblem = nil
        reload()
    }

    func closeQueueCard() {
        AppLog.write("\(logName): queue card closed")
        queueProblem = nil
    }

    // MARK: watch history

    /// One watch-history request went out. Logged without addresses or video ids: kind, answer, count.
    private func historyPing(kind: String, status: Int, how: String) {
        historyCounts[kind, default: 0] += 1
        let n = historyCounts[kind] ?? 0
        let result = BrowserSitePolicy.youTubeHistoryResult(status: status)
        let action = historyAlarm.report(result)
        switch result {
        case .failed(let why):
            AppLog.write("\(logName): watch history NOT saved kind=\(kind) status=\(status) via=\(how) count=\(n) failures=\(historyAlarm.failures)")
            if action == .show {
                showHistoryProblem("This video wasn't saved to your YouTube watch history. \(why)", signIn: status == 401 || status == 403)
            } else {
                AppLog.write("\(logName): watch history will retry; no card until \(BrowserSitePolicy.HistoryAlarm.threshold) failures in a row")
            }
            return
        case .saved, .unknown:
            // A video start, session verification (`atr`), and the first progress report after it
            // are worth a line. The rest (`watchtime` every few seconds) would flood the log.
            if kind == "playback" || kind == "atr" || n == 1 || n % 50 == 0 {
                AppLog.write("\(logName): watch history ping kind=\(kind) status=\(status < 0 ? "unknown" : String(status)) via=\(how) count=\(n)")
            }
            // A later report got through: the earlier blip is over. Leave a sign-in card alone.
            if action == .clear, !historyNeedsSignIn {
                historyProblem = nil
                AppLog.write("\(logName): watch history is being saved again; card cleared")
            }
        }
        if kind == "playback" { checkSignedIn() }
    }

    /// YouTube only keeps history for a signed-in account. Looks at cookie names only.
    private func checkSignedIn() {
        guard let v = view else { return }
        v.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let signedIn = cookies.contains { c in
                    (c.name == "SAPISID" || c.name == "__Secure-3PAPISID" || c.name == "LOGIN_INFO")
                        && c.domain.lowercased().hasSuffix("youtube.com")
                }
                AppLog.write("\(self.logName): watch history signed_in=\(signedIn ? "yes" : "no")")
                if signedIn {
                    if self.historyNeedsSignIn { self.historyProblem = nil; self.historyNeedsSignIn = false }
                } else {
                    self.showHistoryProblem("You're not signed in to YouTube here, so the videos you watch aren't saved to your watch history.", signIn: true)
                }
            }
        }
    }

    private func showHistoryProblem(_ text: String, signIn: Bool) {
        guard !historyCardClosed, historyProblem != text else { return }
        AppLog.write("\(logName): watch history card shown: \(text)")
        historyProblem = text
        historyNeedsSignIn = signIn
    }

    /// The card's main button.
    func fixHistory() {
        let target = historyNeedsSignIn
            ? "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2Ffeed%2Fhistory"
            : "https://www.youtube.com/feed/history"
        AppLog.write("\(logName): watch history card button pressed (\(historyNeedsSignIn ? "sign in" : "open history"))")
        historyProblem = nil
        go(target)
    }

    /// The card's close button: no more history cards until Frequency is opened again.
    func closeHistoryCard() {
        AppLog.write("\(logName): watch history card closed")
        historyProblem = nil
        historyCardClosed = true
    }

    // MARK: settings (turn off in Settings → Privacy if a video ever misbehaves)

    static var lean: Bool { UserDefaults.standard.object(forKey: "yt.lean") as? Bool ?? true }
    static var blockTelemetry: Bool { UserDefaults.standard.object(forKey: "yt.blockTelemetry") as? Bool ?? true }
    static var forceH264: Bool { UserDefaults.standard.object(forKey: "yt.forceH264") as? Bool ?? true }
    /// The queue is part of watching, not a recommendation. On by default; lean mode still hides
    /// comments, live chat, Shorts, hover previews and the up-next/recommendations list.
    static var showQueue: Bool { UserDefaults.standard.object(forKey: "yt.showQueue") as? Bool ?? true }
    /// Off with lean mode, so comments stay out of memory until you ask for them.
    static var showComments: Bool { UserDefaults.standard.object(forKey: "yt.showComments") as? Bool ?? false }

    // MARK: lifecycle

    func webView() -> WKWebView {
        if retiring { return view ?? WKWebView() }
        unload?.cancel()
        closed = false
        if let v = view { return v }

        let cfg = WKWebViewConfiguration()
        // A private YouTube page gets a brand-new empty store; a Profile 2 YouTube page gets the
        // dedicated Profile 2 store; normal YouTube tabs keep the main YouTube Premium sign-in.
        if privatePage {
            cfg.websiteDataStore = WKWebsiteDataStore.nonPersistent()
        } else if profile4Page {
            cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile4StoreID)
        } else if profile3Page {
            cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile3StoreID)
        } else if profile2Page {
            cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile2StoreID)
        } else {
            cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.storeID)
        }
        // A fresh process pool: when this view is released, its WebContent processes go with it
        // instead of hanging around with a cached copy of the page (cookies stay in the store).
        cfg.processPool = WKProcessPool()
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        // The memory check starts the video itself; without this, WebKit refuses the programmatic
        // play and the measurement would only count an idle page. The real app keeps `.all`.
        if CommandLine.arguments.contains("--youtube-memory-check")
            || (AppHome.isTestApp(AppHome.bundleID) && CommandLine.arguments.contains("--check-youtube-defaults")) {
            cfg.mediaTypesRequiringUserActionForPlayback = []
        }
        cfg.preferences.isElementFullscreenEnabled = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Reports sound/favicon without touching the page's own scripts.
        cfg.userContentController.add(pageRelay, contentWorld: BrowserFormRelay.world,
                                      name: BrowserFormRelay.name)
        cfg.userContentController.addUserScript(BrowserFormRelay.script)
        cfg.userContentController.add(openTabRelay, name: BrowserOpenTabRelay.name)
        cfg.userContentController.addUserScript(BrowserOpenTabRelay.script)
        // Watch-history reports come from YouTube's own page, so this one listens in the page world.
        cfg.userContentController.add(historyRelay, contentWorld: .page, name: Self.historyHandler)
        cfg.userContentController.add(queueRelay, contentWorld: .page, name: YouTubeQueue.handler)

        let v = FrequencyWebView(frame: .zero, configuration: cfg)
        v.customUserAgent = SafariIdentity.userAgent
        v.navigationDelegate = self
        v.uiDelegate = self
        v.allowsBackForwardNavigationGestures = true
        WebZoom.configure(v, key: zoomKey)
        let browser = self
        watchers = [
            v.observe(\.canGoBack) { w, _ in MainActor.assumeIsolated { browser.canBack = w.canGoBack } },
            v.observe(\.canGoForward) { w, _ in MainActor.assumeIsolated { browser.canForward = w.canGoForward } },
            v.observe(\.isLoading) { w, _ in MainActor.assumeIsolated { browser.loading = w.isLoading } },
            v.observe(\.title) { w, _ in
                MainActor.assumeIsolated {
                    browser.title = w.title ?? ""
                    browser.onUpdate?(browser.title, browser.address)
                    // YouTube visits count for the address bar suggestions ("y" → youtube.com).
                    if let url = w.url?.absoluteString, !browser.title.isEmpty,
                       !BrowserModel.shared.isPrivatePage(browser.popupOwner) {
                        let profile = browser.profile4Page ? BrowserProfile.profile4
                            : browser.profile3Page ? BrowserProfile.profile3
                            : browser.profile2Page ? BrowserProfile.profile2 : BrowserProfile.main
                        BrowserHistory.forProfile(profile).record(url: url, title: browser.title)
                    }
                }
            },
            v.observe(\.url) { w, _ in
                MainActor.assumeIsolated {
                    guard let u = w.url?.absoluteString else { return }
                    browser.address = u
                    browser.onUpdate?(browser.title, u)
                }
            },
            v.observe(\.magnification) { w, _ in
                MainActor.assumeIsolated { WebZoom.save(w.magnification, for: browser.zoomKey) }
            },
        ]
        view = v
        if let host { Self.mount(v, in: host, log: logName) }

        // Scripts and content rules must be in place before the first byte of the page loads.
        Task { [weak self, weak v] in
            guard let self, let v else { return }
            await self.applyProtection(to: v)
            guard self.view === v else { return }
            var target = self.address.isEmpty ? Self.homeURL
                : (URL(string: BrowserSitePolicy.canonicalYouTube(self.address)) ?? Self.homeURL)
            // The page went away while the queue played in the small player (or this tab doesn't keep
            // its address): come back on the queue's video. `go` has dropped the queue already when
            // the person asked for some other page.
            if let queue = self.savedQueue, queue.place(of: target.absoluteString) == nil,
               let video = URL(string: queue.currentAddress) { target = video }
            self.failure = nil
            v.load(URLRequest(url: target))
            AppLog.write("\(self.logName): loading (lean \(Self.lean ? "on" : "off"), queue \(Self.showQueue ? "on" : "off"), tracking \(Self.blockTelemetry ? "blocked" : "allowed"), h264 \(Self.forceH264 ? "forced" : "auto"))")
        }
        return v
    }

    /// `waking`: the tab comes back where it was (after a restart), rather than being sent somewhere.
    func go(_ text: String, waking: Bool = false) {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        var full = s
        if !s.contains("://") {
            full = s.contains(".") && !s.contains(" ") ? "https://\(s)" : "https://www.youtube.com/results?search_query=\(s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s)"
        }
        full = BrowserSitePolicy.canonicalYouTube(full)
        guard URL(string: full) != nil else { return }
        address = full
        failure = nil
        queueProblem = nil
        if !waking, let queue = savedQueue, queue.place(of: full) == nil { savedQueue = nil }
        // Each watched video would otherwise leave the old page cached in its own WebContent
        // process (hundreds of MB). A new view/pool drops all of them; cookies stay in the store.
        if view != nil { release(keepAddress: true) }
        _ = webView()
    }

    func reload() {
        failure = nil
        if let v = view, v.url != nil {
            v.reload()
        } else if view == nil {
            // A freed page comes back where it was. It used to jump to the home page.
            _ = webView()
            AppLog.write("\(logName): woke the page where it was")
        } else {
            view?.load(URLRequest(url: URL(string: address) ?? Self.homeURL))
        }
    }

    /// Puts the page in its holder. Used by the holder itself and when the page is made again.
    static func mount(_ wv: WKWebView, in container: NSView, log name: String) {
        let already = wv.superview === container
        PageMount.place(wv, in: container)
        guard !already else { return }
        // SwiftUI sizes the container a moment later; report what the page really got.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak wv] in
            guard let wv else { return }
            if wv.window != nil, wv.bounds.width > 0 {
                AppLog.write("\(name): page shown in its tab (\(Int(wv.bounds.width))x\(Int(wv.bounds.height)))")
            } else if wv.superview === container {
                AppLog.write("\(name): page is in its tab but not on screen yet (window=\(wv.window != nil ? "yes" : "no") width=\(Int(wv.bounds.width)))")
            }
        }
    }

    /// The speaker button on the tab mutes this page without closing or unloading it.
    func muteAudio() {
        guard let v = view else { return }
        let script = """
        (() => {
          document.querySelectorAll('video,audio').forEach(function (m) {
            try { m.pause(); m.muted = true; } catch (e) {}
          });
          return true;
        })()
        """
        v.evaluateJavaScript(script, in: nil, in: .page) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .success = result {
                    self.audioPlaying = false
                    AppLog.write("\(self.logName): muted from the tab speaker button")
                } else {
                    failure = "Couldn't mute YouTube. Nothing was changed."
                    AppLog.write("\(self.logName): couldn't mute from the tab speaker button")
                }
            }
        }
    }

    func togglePlayPause() {
        guard let v = view else { return }
        v.unlockPageMedia()
        let script = """
        (() => {
          const media = [...document.querySelectorAll('video,audio')].filter(m => m.readyState > 0 || m.src || m.currentSrc);
          if (!media.length) return null;
          const anyPlaying = media.some(m => !m.paused && !m.ended);
          media.forEach(m => {
            try {
              if (anyPlaying) { m.pause(); }
              else { m.muted = false; m.play(); }
            } catch (e) {}
          });
          return !anyPlaying;
        })()
        """
        v.evaluateJavaScript(script, in: nil, in: .page) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .success(let value) = result, let nowPlaying = value as? Bool {
                    self.audioPlaying = nowPlaying
                    if nowPlaying {
                        StudioMode.shared.lastMediaFilter = (self === YouTubeBrowser.shared) ? .youtube : .webPage(self.popupOwner)
                    }
                    AppLog.write("\(self.logName): studio media \(nowPlaying ? "resumed" : "paused")")
                }
            }
        }
    }

    func seek(by seconds: Double) {
        guard let v = view, seconds.isFinite else { return }
        let script = """
        (() => {
          const v = document.querySelector('video');
          if (!v) return false;
          const next = Math.max(0, (v.currentTime || 0) + (\(seconds)));
          v.currentTime = Number.isFinite(v.duration) ? Math.min(v.duration, next) : next;
          return true;
        })()
        """
        v.evaluateJavaScript(script, in: nil, in: .page, completionHandler: nil)
    }

    func shown() {
        unload?.cancel()
        away = false
        guard let v = view else { return }
        v.unlockPageMedia()
        // Sound is allowed again, but nothing is resumed automatically. Only un-mute what we muted
        // ourselves, so a video you had muted on purpose stays muted.
        v.evaluateJavaScript("""
        (() => {
          const ours = window.__frequencyMutedByUs;
          if (!ours) return 0;
          let n = 0;
          document.querySelectorAll('video,audio').forEach(m => {
            try { if (ours.has(m)) { m.muted = false; ours.delete(m); n++; } } catch (e) {}
          });
          return n;
        })();
        """) { [weak self] result, _ in
            guard let self else { return }
            if let n = result as? Int, n > 0 {
                AppLog.write("\(self.logName): sound restored for \(n) media element(s)")
            }
        }
    }

    /// Leaving the YouTube tab: the sound keeps playing, so switching to chats does not cut the video.
    /// With Keep Everything Loaded the page stays. Otherwise it is released after three minutes away,
    /// but only once nothing is playing — freeing the page would otherwise stop the sound anyway.
    func hidden() {
        let myFilter: InboxFilter = (self === YouTubeBrowser.shared) ? .youtube : .webPage(popupOwner)
        guard !StudioMode.shared.isVisibleOnScreen(myFilter) else { return }
        guard !away else { return }
        away = true
        unload?.cancel()
        AppLog.write("\(self.logName): tab left (anything playing keeps playing)")
        guard !FlowMode.shared.on else { return }
        unload = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(180))
                guard let self, !Task.isCancelled else { return }
                if FlowMode.shared.on { return }
                let visibleFilter: InboxFilter = (self === YouTubeBrowser.shared) ? .youtube : .webPage(self.popupOwner)
                if StudioMode.shared.isVisibleOnScreen(visibleFilter) { return }
                if await self.hasPlayingMedia() {
                    AppLog.write("\(self.logName): kept page loaded while sound is playing")
                    continue
                }
                self.release(keepAddress: true)
                AppLog.write("\(self.logName): page released after 3 minutes away with nothing playing")
                return
            }
        }
    }

    private func hasPlayingMedia() async -> Bool {
        guard let v = view else { return false }
        return await withCheckedContinuation { continuation in
            v.evaluateJavaScript(
                "(() => [...document.querySelectorAll('video,audio')].some(m => !m.paused && !m.ended))()"
            ) { result, _ in
                continuation.resume(returning: (result as? Bool) ?? false)
            }
        }
    }

    /// Free the page's memory without closing YouTube. Sign-in and address stay, so clicking the tab
    /// loads it again. Used by the tab's right-click menu and the memory panel.
    func unloadNow() {
        pausePlayback()
        release(keepAddress: true)
        AppLog.write("\(self.logName): memory freed on request (page unloaded, sign-in kept)")
    }

    /// A link that is not a new window stays in this player, including redirects.
    /// Only an ad popup is refused, and that happens when the page asks for a new window.
    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, BrowserSitePolicy.isAdPopup(url.absoluteString),
           action.targetFrame == nil || action.targetFrame?.isMainFrame == true,
           action.navigationType != .other && action.navigationType != .formSubmitted
            && action.navigationType != .backForward && action.navigationType != .reload {
            decisionHandler(.cancel)
            AppLog.write("\(self.logName): blocked an ad popup")
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ w: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        AppLog.write("\(self.logName): redirected to \(w.url?.host ?? "?")")
    }

    /// The ✕ / "Close YouTube": stop the sound now and drop the page.
    func close() {
        retiring = true
        pausePlayback()
        release(keepAddress: false)
        closed = true
        address = ""
        title = ""
        failure = nil
        queueProblem = nil
        // Closing the YouTube tab ends its queue. Pages in the browser also get here when Frequency
        // quits, so theirs is dropped only once the tab itself is gone (see `savedQueue`).
        if self === YouTubeBrowser.shared { savedQueue = nil }
        AppLog.write("\(self.logName): closed (playback stopped)")
    }

    func open() {
        retiring = false
        closed = false
        address = ""
        _ = webView()
    }

    /// Pauses every media element and drops its buffered data. The position is kept; sound stops.
    func pausePlayback() {
        guard let v = view else { return }
        // Count what was actually playing before we stop it, then report the result in app.log —
        // that is how we can tell "sound stopped" from "there was nothing playing anyway".
        v.evaluateJavaScript("""
        (() => {
          const media = [...document.querySelectorAll('video,audio')];
          const before = media.filter(m => !m.paused && !m.ended).length;
          window.__frequencyMutedByUs = window.__frequencyMutedByUs || new WeakSet();
          const ours = window.__frequencyMutedByUs;
          media.forEach(m => {
            try {
              m.pause();
              if (!m.muted) { m.muted = true; ours.add(m); }
            } catch (e) {}
          });
          document.querySelectorAll('#cinematics canvas').forEach(c => { c.width = 0; c.height = 0; });
          const paused = media.filter(m => m.paused).length;
          const muted = media.filter(m => m.muted).length;
          return 'media=' + media.length + ' playing=' + before + ' paused=' + paused + ' muted=' + muted;
        })();
        """) { [weak self] result, _ in
            guard let self else { return }
            AppLog.write("\(self.logName): playback stopped \(result as? String ?? "no answer")")
        }
        // Stop Sound on a page you are looking at must not freeze it: lock only once it is off screen.
        v.lockMediaIfOffScreen()
    }

    /// Drops the view, its cached back/forward pages and its WebContent processes. The next mount
    /// gets a fresh WKProcessPool; the cookie store (and sign-in) is untouched.
    private func release(keepAddress: Bool) {
        guard let v = view else { return }
        unload?.cancel()
        watchers = []
        audioPlaying = false
        v.stopLoading()
        v.setAllMediaPlaybackSuspended(true)
        let ucc = v.configuration.userContentController
        ucc.removeScriptMessageHandler(
            forName: BrowserFormRelay.name, contentWorld: BrowserFormRelay.world
        )
        ucc.removeScriptMessageHandler(
            forName: Self.historyHandler, contentWorld: .page
        )
        ucc.removeScriptMessageHandler(
            forName: YouTubeQueue.handler, contentWorld: .page
        )
        ucc.removeScriptMessageHandler(
            forName: BrowserOpenTabRelay.name
        )
        ucc.removeAllUserScripts()
        ucc.removeAllContentRuleLists()
        v.navigationDelegate = nil
        v.uiDelegate = nil
        v.removeFromSuperview()
        view = nil
        if !keepAddress { address = "" }
    }

    /// Settings changed: rebuild the injected scripts/rules, then reload so they take effect.
    func settingsChanged() {
        guard let v = view else { return }
        Task { [weak self, weak v] in
            guard let self, let v else { return }
            await self.applyProtection(to: v)
            guard self.view === v else { return }
            v.reload()
        }
    }

    // MARK: injected protection

    private func applyProtection(to v: WKWebView) async {
        let ucc = v.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.removeAllContentRuleLists()
        // Reinstall after removeAllUserScripts(); this is what reports sound and the favicon.
        ucc.addUserScript(BrowserFormRelay.script)
        ucc.addUserScript(BrowserOpenTabRelay.script)
        if Self.forceH264 {
            ucc.addUserScript(WKUserScript(source: Self.codecJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        if Self.blockTelemetry {
            ucc.addUserScript(WKUserScript(source: Self.telemetryJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        if Self.lean {
            ucc.addUserScript(WKUserScript(source: Self.leanJS(showQueue: Self.showQueue, showComments: Self.showComments),
                                           injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        }
        // Always, whatever the lean setting: no ambient glow, and captions start off on every video.
        ucc.addUserScript(WKUserScript(source: BrowserSitePolicy.youTubeDefaultsJS,
                                       injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        if Self.blockTelemetry, let r = await Self.ruleList(id: "frequency-yt-privacy-\(Self.rulesVersion)", json: Self.privacyRules) {
            ucc.add(r)
        }
        // Storyboard scrub frames and animated WebP hover previews are never needed, so they are
        // blocked even when lean mode is off: they only cost memory and bandwidth.
        if let r = await Self.ruleList(id: "frequency-yt-thumbs-\(Self.rulesVersion)", json: BrowserSitePolicy.youTubeThumbnailRules) {
            ucc.add(r)
        }
        ucc.addUserScript(WKUserScript(source: YouTubeQueue.pageJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        // Last, so it wraps the tracking filter and sees every request the page tries to send.
        ucc.addUserScript(WKUserScript(source: Self.historyWatchJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    /// The same lean layout, codec choice and tracking rules as the YouTube tab. The caller has
    /// already cleared scripts and put the login script back, so this only adds YouTube's own pieces.
    static func addPageProtection(to ucc: WKUserContentController) async {
        if forceH264 {
            ucc.addUserScript(WKUserScript(source: codecJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        if blockTelemetry {
            ucc.addUserScript(WKUserScript(source: telemetryJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        if lean {
            ucc.addUserScript(WKUserScript(source: leanJS(showQueue: showQueue, showComments: showComments),
                                           injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        }
        if blockTelemetry, let r = await ruleList(id: "frequency-yt-privacy-\(rulesVersion)", json: privacyRules) { ucc.add(r) }
        // Thumbnail rules are not a layout choice: they always apply, lean mode or not.
        if let r = await ruleList(id: "frequency-yt-thumbs-\(rulesVersion)", json: BrowserSitePolicy.youTubeThumbnailRules) { ucc.add(r) }
    }

    private static func ruleList(id: String, json: String) async -> WKContentRuleList? {
        if let r = rules[id] { return r }
        if let inFlight = ruleTasks[id] { return await inFlight.value }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            do {
                let r = try await ContentRuleCache.load(baseIdentifier: id, json: json)
                rules[id] = r
                return r
            } catch {
                AppLog.write("youtube: could not compile \(id): \(error.localizedDescription)")
                return nil
            }
        }
        ruleTasks[id] = task
        let r = await task.value
        ruleTasks[id] = nil
        return r
    }

    // MARK: delegates

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) {
        (w as? FrequencyWebView)?.prepareForNavigation()
        failure = nil
    }

    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { failed(e) }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { failed(e) }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        (w as? FrequencyWebView)?.finishNavigationAppearance()
        failure = nil
        AppLog.write("\(self.logName): loaded \(w.url?.host ?? "?") lean=\(Self.lean) tracking=\(Self.blockTelemetry)")
        // Google sign-in leaves the previous YouTube page cached in its own WebContent process
        // (hundreds of MB). Once, after coming back to YouTube, remount the view on a fresh pool.
        let host = w.url?.host ?? ""
        if host == "www.youtube.com", lastHost != host, lastHost == "accounts.google.com",
           Date().timeIntervalSince(lastRemount) > 5, !FlowMode.shared.on {
            lastRemount = Date()
            let url = w.url
            Task { [weak self, weak w] in
                guard let self, let w, self.view === w, let url else { return }
                self.release(keepAddress: true)
                self.address = url.absoluteString
                _ = self.webView()
                AppLog.write("\(self.logName): dropped cached pages after sign-in")
            }
        }
        lastHost = host
        // A few seconds later the player exists: record what the lean rules actually did, so a
        // "YouTube looks wrong" report can be checked against facts instead of guesses.
        Task { [weak self, weak w] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, let v = w, !self.closed, !self.retiring, self.view === v else { return }
            await self.logPageCheck(v)
        }
    }

    private func logPageCheck(_ v: WKWebView) async {
        guard !closed, !retiring, view === v else { return }
        let js = """
        (() => {
          const disp = el => el ? getComputedStyle(el).display : 'absent';
          const video = document.querySelector('video');
          let player = 'none';
          if (video) {
            try {
              const r = video.getBoundingClientRect();
              player = Math.round(r.width) + 'x' + Math.round(r.height);
            } catch (e) {}
          }
          let itag = 'none';
          if (video) {
            try {
              const entries = performance.getEntriesByType('resource');
              for (let i = entries.length - 1; i >= 0; i--) {
                const name = entries[i].name;
                if (name.indexOf('googlevideo.com/videoplayback') !== -1) {
                  itag = new URL(name).searchParams.get('itag') || '?';
                  break;
                }
              }
            } catch (e) {}
          }
          return [
            'url=' + String(location.host || '?'),
            'css=' + (document.getElementById('frequency-lean-css') ? 'yes' : 'no'),
            'cinematics=' + disp(document.querySelector('#cinematics')),
            'related=' + disp(document.querySelector('#secondary')),
            'queue=' + disp(document.querySelector('ytd-playlist-panel-renderer')),
            'queueItems=' + document.querySelectorAll('ytd-playlist-panel-video-renderer').length,
            'shorts=' + disp(document.querySelector('ytd-reel-shelf-renderer')),
            'comments=' + disp(document.querySelector('ytd-comments')),
            'player=' + player,
            'itag=' + itag,
            'playing=' + (video && !video.paused ? 'yes' : 'no'),
            'feed=' + (document.querySelector('ytd-rich-grid-renderer') ? 'yes' : 'no'),
            'signin=' + (document.querySelector('ytd-consent-bump-v2-renderer') ? 'yes' : 'no'),
            'title=' + String(document.title || '').slice(0, 60)
          ].join(' ');
        })()
        """
        let text = (try? await v.evaluateJavaScript(js)) as? String ?? "no answer"
        guard !closed, !retiring, view === v else { return }
        let shown = v.window != nil ? "yes \(Int(v.bounds.width))x\(Int(v.bounds.height))" : "no"
        AppLog.write("\(self.logName): check \(text) shown=\(shown)")
        let itag = Int(text.split(separator: " ").first { $0.hasPrefix("itag=") }?
            .dropFirst("itag=".count) ?? "") ?? 0
        if let codec = BrowserSitePolicy.youTubeCodecName(itag: itag) {
            AppLog.write("\(self.logName): video codec is \(codec) (itag \(itag))")
            if Self.forceH264, !codec.hasPrefix("H.264") {
                AppLog.write("\(self.logName): this video is not H.264. YouTube has no H.264 above 1080p, so 1440p and 4K always use VP9 or AV1.")
            }
        }
        let onWatchPage = (v.url?.pathExtension.isEmpty ?? true) && (v.url?.path == "/watch")
        let items = Int(text.split(separator: " ").first { $0.hasPrefix("queueItems=") }?.dropFirst("queueItems=".count) ?? "") ?? 0
        if Self.lean, Self.showQueue, onWatchPage, items == 0 {
            AppLog.write("\(self.logName): this video has no queue to show. Recommendations stay hidden so the video keeps the room.")
        }
    }

    private func failed(_ e: Error) {
        let ns = e as NSError
        let host = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.host
            ?? (ns.userInfo["NSErrorFailingURLKey"] as? URL)?.host ?? "?"
        if ns.code == NSURLErrorCancelled { return }
        // "Frame load interrupted": the page handed the load to something else (a file, another
        // load). Not a broken page, so no error card. Same rule as the browser.
        if ns.domain == "WebKitErrorDomain", ns.code == 102 || ns.code == 204 {
            AppLog.write("\(self.logName): a load at \(host) was handed off (\(ns.domain) \(ns.code)); not an error")
            return
        }
        failure = "YouTube didn't load. Check your internet, then press Reload.\n\n\(e.localizedDescription)"
        AppLog.write("\(self.logName): load failed at \(host) (\(ns.domain) \(ns.code)): \(e.localizedDescription)")
    }

    /// Logged so a page that "does nothing" can be traced: which main page was refused and why.
    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        // Same rule as the browser: a redirect is followed even though YouTube labels it a binary
        // file. Without this, typing youtube.com saved a file instead of showing YouTube.
        let http = response.response as? HTTPURLResponse
        let choice = BrowserSitePolicy.responseChoice(
            mainFrame: response.isForMainFrame, statusCode: http?.statusCode,
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            canShowMIMEType: response.canShowMIMEType)
        if choice == .download {
            AppLog.write("\(self.logName): a reply from \(response.response.url?.host ?? "?") (status \(http?.statusCode ?? 0), \(response.response.mimeType ?? "no type")) is a file; saved as a download")
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        BrowserDownloads.shared.take(download)
    }

    /// A link that asks for a new window (a link in a description, Share, sign-in) opens right away:
    /// as a new browser page, or as a window when the page needs one. An ad is refused.
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures f: WKWindowFeatures) -> WKWebView? {
        BrowserModel.shared.openRequestedWindow(from: w, owner: popupOwner, configuration: c,
                                                action: a, features: f, log: "youtube")
    }

    // "OK", "Are you sure?" and "Type a name" boxes. Without these, "Are you sure?" quietly
    // answered Cancel (for example when removing a video from a playlist).
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        await WebDialogs.alert(message, from: webView, frame: frame, log: "youtube")
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await WebDialogs.confirm(message, from: webView, frame: frame, log: "youtube")
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await WebDialogs.prompt(prompt, defaultText: defaultText, from: webView, frame: frame, log: "youtube")
    }

    /// "Choose File" buttons (for example on a sign-in page) open the normal macOS file picker.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        BrowserFilePicker.choose(from: webView, host: frame.securityOrigin.host,
                                 parameters: parameters, completion: completionHandler)
    }

    // MARK: scripts and rules

    /// Hide the big software codecs from the page, so YouTube offers H.264 — which macOS decodes on
    /// the media engine for far less RAM than AV1/VP9.
    private static let codecJS = """
    (() => {
      try {
        const bad = /(av01|av1|vp09|vp9|vp8|theora)/i;
        const ok = t => !bad.test(String(t || ''));
        if (window.MediaSource && MediaSource.isTypeSupported) {
          const orig = MediaSource.isTypeSupported.bind(MediaSource);
          MediaSource.isTypeSupported = t => ok(t) && orig(t);
        }
        if (window.ManagedMediaSource && ManagedMediaSource.isTypeSupported) {
          const orig = ManagedMediaSource.isTypeSupported.bind(ManagedMediaSource);
          ManagedMediaSource.isTypeSupported = t => ok(t) && orig(t);
        }
        const origCanPlay = HTMLMediaElement.prototype.canPlayType;
        HTMLMediaElement.prototype.canPlayType = function (t) { return ok(t) ? origCanPlay.call(this, t) : ''; };
        if (navigator.mediaCapabilities && navigator.mediaCapabilities.decodingInfo) {
          const origInfo = navigator.mediaCapabilities.decodingInfo.bind(navigator.mediaCapabilities);
          navigator.mediaCapabilities.decodingInfo = async c => {
            try {
              const t = (c && ((c.video && c.video.contentType) || (c.audio && c.audio.contentType))) || '';
              if (!ok(t)) return { supported: false, smooth: false, powerEfficient: false };
            } catch (e) {}
            return origInfo(c);
          };
        }
      } catch (e) {}
    })();
    """

    /// Quiet the telemetry that YouTube fires while you watch (stats, ads).
    /// The visible player doesn't need any of it; requests are answered locally instead of leaving the Mac.
    /// Watch history and session verification (playback, watchtime, ptracking, atr, qoe, att)
    /// and the list of videos you saw (log_event) are let through: see BrowserSitePolicy.
    private static let telemetryJS = """
    (() => {
      \(BrowserSitePolicy.youTubeTelemetryFilterJS)
      const blocked = __frequencyYTBlocked;
      try {
        const beacon = navigator.sendBeacon && navigator.sendBeacon.bind(navigator);
        if (beacon) navigator.sendBeacon = (u, d) => blocked(u) ? true : beacon(u, d);
      } catch (e) {}
      try {
        const fetchOrig = window.fetch;
        window.fetch = function (input, init) {
          const u = typeof input === 'string' ? input : (input && input.url) || '';
          if (blocked(u)) return Promise.resolve(new Response(null, { status: 204, statusText: 'No Content' }));
          return fetchOrig.apply(this, arguments);
        };
      } catch (e) {}
      try {
        const openOrig = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          this.__frequencyBlocked = blocked(url);
          return openOrig.apply(this, arguments);
        };
        const sendOrig = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function () {
          if (this.__frequencyBlocked) { try { this.abort(); } catch (e) {} return; }
          return sendOrig.apply(this, arguments);
        };
      } catch (e) {}
    })();
    """

    /// Reports each watch-history and session-verification request (kind and HTTP answer only) so a
    /// failure is never silent. Resource timing sees requests however the player sends them;
    /// sendBeacon, fetch, and XHR are watched directly so status codes (and local aborts) are exact.
    private static let historyWatchJS = """
    (() => {
      if (window.__frequencyHistoryWatch) return;
      window.__frequencyHistoryWatch = true;
      const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(historyHandler);
      if (!h) return;
      const urlOf = input => typeof input === 'string' ? input : (input && (input.url || (typeof input.href === 'string' ? input.href : ''))) || '';
      const statsPath = u => {
        try {
          const x = new URL(String(u || ''), location.href);
          return /\\/api\\/stats\\/|\\/ptracking|\\/youtubei\\/v1\\/(att\\/|log_event$)/i.test(x.pathname) ? x.hostname.split('.').slice(-2).join('.') + x.pathname : null;
        } catch (e) { return null; }
      };
      const told = new Set();
      const seenPath = (u, how) => {
        const p = statsPath(u);
        if (!p || told.has(p + how)) return;
        told.add(p + how);
        try { h.postMessage({ kind: 'seen', path: p, how }); } catch (e) {}
      };
      const toldStatus = new Set();
      const seenStatus = (u, status, how) => {
        const p = statsPath(u);
        const key = p + ':' + status + ':' + how;
        if (!p || toldStatus.has(key)) return;
        toldStatus.add(key);
        try { h.postMessage({ kind: 'seenStatus', path: p, status, how }); } catch (e) {}
      };
      const kindOf = u => {
        try {
          const x = new URL(String(u || ''), location.href);
          if (!/(^|\\.)youtube\\.com$/i.test(x.hostname)) return null;
          const m = /^\\/api\\/stats\\/(playback|watchtime|atr)$/i.exec(x.pathname);
          return m ? m[1].toLowerCase() : null;
        } catch (e) { return null; }
      };
      const report = (kind, status, how) => { try { h.postMessage({ kind, status, how }); } catch (e) {} };
      const seen = new WeakSet();
      try { h.postMessage({ kind: 'ready' }); } catch (e) {}
      try {
        new PerformanceObserver(list => {
          for (const e of list.getEntries()) {
            seenPath(e.name, 'timing:' + (e.initiatorType || '?'));
            const kind = kindOf(e.name);
            // fetch, sendBeacon, and xmlhttprequest are reported by their own hooks below, with a better answer.
            if (!kind || seen.has(e) || e.initiatorType === 'fetch' || e.initiatorType === 'beacon' || e.initiatorType === 'xmlhttprequest') continue;
            seen.add(e);
            report(kind, typeof e.responseStatus === 'number' && e.responseStatus > 0 ? e.responseStatus : -1, 'timing:' + (e.initiatorType || '?'));
          }
        }).observe({ type: 'resource', buffered: true });
      } catch (e) {}
      try {
        const beacon = navigator.sendBeacon && navigator.sendBeacon.bind(navigator);
        if (beacon) navigator.sendBeacon = function (u, d) {
          seenPath(u, 'beacon');
          const ok = beacon(u, d);
          const kind = kindOf(u);
          if (kind) report(kind, ok ? -1 : 0, 'beacon');
          return ok;
        };
      } catch (e) {}
      try {
        const fetchOrig = window.fetch;
        window.fetch = function (input) {
          const url = urlOf(input);
          const kind = kindOf(url);
          seenPath(url, 'fetch');
          const p = fetchOrig.apply(this, arguments);
          // r.type 'basic' = YouTube's real answer; 'default' = made up inside the page (not sent).
          if (kind) {
            p.then(r => report(kind, r.type === 'opaque' ? -1 : (r.type === 'default' ? 0 : r.status), 'fetch:' + r.type),
                   () => report(kind, 0, 'fetch'));
          } else if (statsPath(url)) {
            p.then(r => seenStatus(url, r.type === 'opaque' ? -1 : (r.type === 'default' ? 0 : r.status), 'fetch:' + r.type),
                   () => seenStatus(url, 0, 'fetch'));
          }
          return p;
        };
      } catch (e) {}
      try {
        const openOrig = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          this.__frequencyWatchURL = url;
          this.__frequencyWatchKind = kindOf(url);
          seenPath(url, 'xhr');
          return openOrig.apply(this, arguments);
        };
        const sendOrig = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function () {
          const watchURL = this.__frequencyWatchURL;
          const watchKind = this.__frequencyWatchKind;
          const track = !!(watchKind || statsPath(watchURL));
          if (track && !this.__frequencyWatchHooked) {
            this.__frequencyWatchHooked = true;
            this.addEventListener('loadend', () => {
              try {
                const k = this.__frequencyWatchKind;
                const u = this.__frequencyWatchURL;
                const st = typeof this.status === 'number' ? this.status : 0;
                if (k) report(k, st, 'xhr');
                else if (statsPath(u)) seenStatus(u, st, 'xhr');
              } catch (e) {}
            });
          }
          const res = sendOrig.apply(this, arguments);
          if (track && this.__frequencyBlocked) {
            if (watchKind) report(watchKind, 0, 'xhr:blocked');
            else seenStatus(watchURL, 0, 'xhr:blocked');
          }
          return res;
        };
      } catch (e) {}
      try {
        const desc = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'src');
        if (desc && desc.set) Object.defineProperty(HTMLImageElement.prototype, 'src', {
          configurable: true, enumerable: desc.enumerable, get: desc.get,
          set(v) { seenPath(v, 'img'); return desc.set.call(this, v); }
        });
      } catch (e) {}
    })();
    """

    /// Also inject the CSS (the requirement is explicit) and keep it alive across YouTube's SPA navigation.
    private static func leanJS(showQueue: Bool, showComments: Bool) -> String {
        let css = BrowserSitePolicy.leanCSS(showQueue: showQueue, showComments: showComments)
        return """
        (() => {
          const css = \(String(reflecting: css));
          const showQueue = \(showQueue ? "true" : "false");
          let styleEl = null;
          let hasQueueClass = false;
          let rafQueued = false;
          let mutTimer = 0;
          let lastQueueTry = 0;
          const onWatch = () => location.pathname.startsWith('/watch');
          const add = () => {
            if (!styleEl || !styleEl.isConnected) {
              styleEl = document.getElementById('frequency-lean-css');
              if (!styleEl) {
                styleEl = document.createElement('style');
                styleEl.id = 'frequency-lean-css';
                styleEl.textContent = css;
                (document.head || document.documentElement).appendChild(styleEl);
                return;
              }
            }
            if (styleEl.textContent !== css) styleEl.textContent = css;
          };
          const badQueue = /add to queue|save to queue|play next|queue this/i;
          const queueWord = /\\bqueue\\b/i;
          const openQueueIfNeeded = () => {
            if (!showQueue || !onWatch()) return false;
            const panel = document.querySelector('ytd-playlist-panel-renderer');
            if (panel) {
              const hasItem = !!panel.querySelector('ytd-playlist-panel-video-renderer');
              if (hasItem) {
                const flexy = document.querySelector('ytd-watch-flexy');
                if (flexy) {
                  if (flexy.hasAttribute('playlist-collapsed')) flexy.removeAttribute('playlist-collapsed');
                  if (!flexy.hasAttribute('playlist')) flexy.setAttribute('playlist', '');
                  if (!flexy.hasAttribute('show-playlist')) flexy.setAttribute('show-playlist', '');
                  if (!flexy.hasAttribute('playlist-panel-expanded')) flexy.setAttribute('playlist-panel-expanded', '');
                }
                if (panel.hasAttribute('hidden')) panel.removeAttribute('hidden');
                if (panel.hasAttribute('collapsed')) panel.removeAttribute('collapsed');
              }
              return hasItem;
            }
            const now = Date.now();
            if (now - lastQueueTry < 1500) return false;
            lastQueueTry = now;
            const buttons = document.querySelectorAll('button, yt-icon-button, ytd-button-renderer, [role="button"]');
            let toggle = null;
            for (let i = 0; i < buttons.length; i++) {
              const el = buttons[i];
              const aria = el.getAttribute('aria-label') || '';
              const title = el.getAttribute('title') || '';
              let label = aria && title ? aria + ' ' + title : (aria || title);
              if (!label && el.childElementCount <= 3) label = el.textContent || '';
              if (!label || !queueWord.test(label) || badQueue.test(label)) continue;
              if (el.closest('ytd-playlist-panel-renderer')) continue;
              const r = el.getBoundingClientRect();
              if (r.width > 0 && r.height > 0) { toggle = el; break; }
            }
            if (toggle) { try { toggle.click(); } catch (e) {} }
            return false;
          };
          const syncQueue = () => {
            const body = document.body || document.documentElement;
            if (!body) return;
            if (!showQueue || !onWatch()) {
              if (hasQueueClass) {
                body.classList.remove('frequency-has-queue');
                hasQueueClass = false;
              }
              return;
            }
            const found = openQueueIfNeeded();
            if (found !== hasQueueClass) {
              body.classList.toggle('frequency-has-queue', found);
              hasQueueClass = found;
            }
          };
          const runNow = () => {
            rafQueued = false;
            add();
            syncQueue();
          };
          const refresh = () => {
            if (rafQueued) return;
            rafQueued = true;
            requestAnimationFrame(runNow);
          };
          const onMutation = () => {
            if (styleEl && styleEl.isConnected && !onWatch() && !hasQueueClass) return;
            if (mutTimer) return;
            mutTimer = setTimeout(() => { mutTimer = 0; refresh(); }, 250);
          };
          add(); syncQueue();
          window.addEventListener('yt-navigate-finish', refresh, true);
          try { new MutationObserver(onMutation).observe(document.documentElement, { childList: true, subtree: true }); } catch (e) {}
        })();
        """
    }

    /// WebKit's own blocklist (see BrowserSitePolicy): tracking/ads never leave the Mac, while
    /// watch-history and session-verification requests do.
    private static let privacyRules = BrowserSitePolicy.youTubePrivacyRules
}

// MARK: - The tab

struct YouTubePane: View {
    @State private var browser = YouTubeBrowser.shared
    @State private var download: YouTubeDownloadRequest?
    @State private var focus = PageFocus.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { browser.view?.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canBack).help("Back")
                Button { browser.view?.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!browser.canForward).help("Forward")
                Button { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload (⌘R)")
                Button { browser.go("https://www.youtube.com/") } label: { Image(systemName: "house") }
                    .help("YouTube home")
                Spacer()
                Button { browser.pausePlayback() } label: { Image(systemName: "speaker.slash") }
                    .help("Stop the sound")
                Button { download = YouTubeDownloadRequest(url: browser.address) } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .disabled(browser.address.isEmpty)
                .help("Download this video or its audio with yt-dlp")
                BrowserDownloadsMenu(titled: true)
                Button { AppModel.shared.closeYouTubeTab() } label: { Image(systemName: "xmark.circle") }
                    .help("Close the YouTube tab (stops playback and frees its memory; ⌘⇧Y opens it again)")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            ZStack {
                if browser.closed {
                    VStack(spacing: 12) {
                        Image(systemName: "play.rectangle").font(.app(38)).foregroundStyle(.secondary)
                        Text("YouTube is closed").font(.app(15, weight: .semibold))
                        Text("Its sound is stopped and its memory is free.").font(.app(12)).foregroundStyle(.secondary)
                        Button("Open YouTube") { browser.open() }.buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
                } else {
                    YouTubeHost(browser: browser, focusToken: focus.token, focusKey: "youtube")
                    YouTubeHistoryCard(browser: browser)
                    if let f = browser.failure {
                        VStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle").font(.app(30)).foregroundStyle(.orange)
                            Text(f).multilineTextAlignment(.center).frame(maxWidth: 460)
                            Button("Reload") { browser.reload() }.buttonStyle(.borderedProminent)
                        }
                        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
                    }
                }
            }
            .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
        }
        .navigationTitle(Snooper.windowTitle(browser.title.isEmpty ? "YouTube" : browser.title))
        .onAppear { browser.shown() }
        .onDisappear { browser.hidden() }
        .sheet(item: $download) { d in YouTubeDownloadSheet(initialURL: d.url).environment(AppModel.shared) }
    }
}

private struct YouTubeDownloadRequest: Identifiable {
    let id = UUID()
    let url: String
}

struct YouTubeHost: NSViewRepresentable {
    var browser: YouTubeBrowser
    let focusToken: Int
    var focusKey: String

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.setAccessibilityLabel("YouTube")
        PageMount.applyDarkSafeBackground(to: v)
        return v
    }

    func updateNSView(_ container: NSView, context: Context) {
        // A closed player hands back a blank stand-in; that is never put on screen.
        let picked = MainActor.assumeIsolated { () -> (WKWebView, String)? in
            browser.host = container
            let v = browser.webView()
            return browser.view === v ? (v, browser.logName) : nil
        }
        guard let (wv, name) = picked else { return }
        YouTubeBrowser.mount(wv, in: container, log: name)
        if PageFocus.shared.isCurrent(focusKey, token: focusToken) {
            (wv as? FrequencyWebView)?.focusInWindow()
        }
    }
}

/// The YouTube pages opened from the browser, by tab. Kept apart from the players themselves so
/// SwiftUI notices when one is made or thrown away.
@MainActor
@Observable
final class LeanTubePlayers {
    static let shared = LeanTubePlayers()
    var players: [String: YouTubeBrowser] = [:]
    private init() {}
}

/// The one card for "what you watch isn't reaching your YouTube history". Sits at the bottom of the
/// player so a video keeps playing above it. Nothing is shown while history is saved normally.
struct YouTubeHistoryCard: View {
    let browser: YouTubeBrowser

    var body: some View {
        // One card at a time. The queue goes first: it is what you are looking at.
        if let text = browser.queueProblem {
            YouTubeCard(symbol: "list.triangle", text: text, button: "Try again", closeHelp: "Hide this",
                        action: { browser.retryQueue() }, close: { browser.closeQueueCard() })
        } else if let text = browser.historyProblem {
            YouTubeCard(symbol: "clock.badge.exclamationmark", text: text,
                        button: browser.historyNeedsSignIn ? "Sign in to YouTube" : "Open watch history",
                        closeHelp: "Hide this until Frequency is opened again",
                        action: { browser.fixHistory() }, close: { browser.closeHistoryCard() })
        }
    }
}

private struct YouTubeCard: View {
    let symbol: String
    let text: String
    let button: String
    let closeHelp: String
    let action: () -> Void
    let close: () -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).foregroundStyle(.orange)
                Text(text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(button, action: action).buttonStyle(.borderedProminent)
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(closeHelp)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding(14)
            .frame(maxWidth: 720)
        }
    }
}
