import AppKit
import Foundation
import LocalAuthentication
import WebKit

/// Bounded snapshot cache for sleeping browser tabs so switching back renders immediately in 1 frame
/// while the WKWebView rehydrates underneath.
@MainActor
@Observable
final class TabSnapshotCache {
    static let shared = TabSnapshotCache()
    private(set) var clearGeneration: UInt64 = 0
    private var versions: [String: UInt64] = [:]
    @ObservationIgnored private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 24 << 20
        return c
    }()

    private init() {}

    func version(for id: String) -> UInt64 {
        (clearGeneration << 32) | ((versions[id] ?? 0) & 0xFFFF_FFFF)
    }

    func image(for id: String) -> NSImage? {
        cache.object(forKey: id as NSString)
    }

    func set(_ img: NSImage, for id: String, cost: Int) {
        cache.setObject(img, forKey: id as NSString, cost: max(1, cost))
        versions[id] = (versions[id] ?? 0) &+ 1
    }

    func remove(_ id: String) {
        cache.removeObject(forKey: id as NSString)
        versions.removeValue(forKey: id)
    }

    func clear() {
        cache.removeAllObjects()
        versions.removeAll()
        clearGeneration &+= 1
    }
}

/// Login fields a page just showed. The popup is anchored to the field's real position.
struct BrowserLoginOffer: Identifiable {
    let id = UUID()
    let tabID: String
    let site: String
    let fields: [BrowserLoginField]
    let activeID: String
    let logins: [BrowserPassword]

    init(tabID: String, site: String, fields: [BrowserLoginField], activeID: String,
         logins: [BrowserPassword] = []) {
        self.tabID = tabID
        self.site = site
        self.fields = fields
        self.activeID = activeID
        self.logins = logins
    }
}

/// Recent verification codes extracted from Frequency Mail for a focused one-time-code box.
struct BrowserOTPOffer: Identifiable {
    let id = UUID()
    let tabID: String
    let site: String
    let fields: [BrowserLoginField]
    let activeID: String
    let split: Int
    let candidates: [MailOTPCandidate]
    let canFallbackToSystem: Bool
}

/// A username and password a page just submitted. Nothing is stored until you press Save.
struct BrowserSaveOffer: Identifiable {
    let id = UUID()
    /// Changes when a sign-in window closes itself: the question moves to the page that opened it.
    var tabID: String
    let site: String
    let username: String
    let password: String
}

struct BrowserAppLinkOffer: Identifiable {
    let id = UUID()
    let tabID: String
    let url: URL
    let name: String
}

/// One tab in Frequency's browser. `idleSeconds` is kept as a legacy field for test fixtures;
/// unloading runs on a single sleep timer so background tabs never mutate the observable `tabs` array.
struct BrowserTab: Identifiable, Hashable {
    let id: String
    var title: String
    var address: String
    var pinned = false
    var unloaded = false
    /// Off by default: a new page uses the same saved sign-ins as the other tabs. Turn it on for
    /// one page when you want a private history for that site only.
    var separateData = false
    /// This page alone is private: its own empty store, no history, no saved logins, no save offer.
    /// It is deliberately not saved with the session, so it never comes back private by surprise.
    var privatePage = false
    /// Profile 2: its own cookies and sign-ins, so a second account there never switches the main one.
    var profile2 = false
    /// Profile 3: its own cookies and sign-ins.
    /// Never on together with Profile 2, Private or a separate-for-this-tab store.
    var profile3 = false
    /// Profile 4: its own cookies and sign-ins. Never on together with Profile 2, Profile 3, Private or a separate-for-this-tab store.
    var profile4 = false
    var idleSeconds: Int = 0
    /// This page is a LeanTube tab: the YouTube player, not the generic browser.
    var leanTube = false
}

/// The browser's pages. Each tab owns a real WKWebView, its own WebKit process pool and its own
/// saved site data (so sign-ins stay in Frequency, not Safari). Pages go idle when you leave them:
/// five minutes normally, ten if pinned, and never while Keep Everything Loaded is on.
@MainActor
@Observable
final class BrowserModel: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = BrowserModel()

    var tabs: [BrowserTab] = []

    func tab(for id: String) -> BrowserTab? { tabs.first { $0.id == id } }
    func tabIndex(for id: String) -> Int? { tabs.firstIndex { $0.id == id } }
    var activeID: String?
    /// Ads and trackers are stopped inside WebKit before the request leaves the Mac. On by default;
    /// Settings → Privacy can turn it off without touching YouTube's own protection.
    var blockAds: Bool = UserDefaults.standard.object(forKey: "browser.blockAds") as? Bool ?? true {
        didSet {
            guard oldValue != blockAds else { return }
            UserDefaults.standard.set(blockAds, forKey: "browser.blockAds")
            AppLog.write("browser: ad and tracker blocking \(blockAds ? "on" : "off")")
            settingsChanged()
        }
    }
    /// Set by ⌘T/⌘L. The pane consumes it once and focuses the address field before the page loads.
    var addressFocusToken = 0
    @ObservationIgnored private var addressFocusID: String?

    /// Sites that stay in memory when you leave them. A saved `cloudflare.com` also covers
    /// `developers.cloudflare.com` and `dash.cloudflare.com`.
    var keepHosts: [String] = UserDefaults.standard.stringArray(forKey: "browser.keepHosts") ?? [] {
        didSet {
            UserDefaults.standard.set(keepHosts, forKey: "browser.keepHosts")
            // Turning Keep on must stop a timer that is already running.
            for tab in tabs where isKept(tab.address) { cancelIdle(tab.id) }
        }
    }
    /// Sites where Frequency never asks to save a login. Existing saved logins still fill.
    var neverSaveHosts: [String] = UserDefaults.standard.stringArray(forKey: "browser.neverSaveHosts") ?? [] {
        didSet { UserDefaults.standard.set(neverSaveHosts, forKey: "browser.neverSaveHosts") }
    }

    /// A single plain-words card in the pane. Never used for a failure that needs a URL.
    var message: String?
    /// Full, untruncated error text per tab (shown in the failure card).
    var failures: [String: String] = [:]
    var canBack: [String: Bool] = [:]
    var canForward: [String: Bool] = [:]
    var loading: [String: Bool] = [:]
    /// Saved logins offered for a focused email/password field, and a login a page just submitted.
    /// Nothing is written to Keychain until you press Save.
    var loginOffer: BrowserLoginOffer?
    var saveOffer: BrowserSaveOffer?
    /// The name typed on the first step of a sign-in, for the password step on the next page.
    /// By tab, in memory only, for ten minutes.
    @ObservationIgnored private var firstStepNames: [String: (name: String, at: Date)] = [:]
    /// Recent verification codes extracted from Frequency Mail for a focused one-time-code box.
    var otpOffer: BrowserOTPOffer?
    @ObservationIgnored private var otpLookupGen = 0
    /// One Touch ID prompt at a time, even if the person clicks several saved logins quickly.
    @ObservationIgnored private var authenticatingAutofill = false
    /// Set when a page wants another app. The site stays on screen until you press Open or Not Now.
    var appLinkOffer: BrowserAppLinkOffer?
    /// True while a page's own media is playing, so the tab can show a speaker button without hovering.
    var audioPlaying: [String: Bool] = [:]
    /// Bumped when a page's web view is built or thrown away. SwiftUI watches this, so the pane
    /// attaches a view created by an address-bar search immediately instead of waiting for a tab switch.
    var renderGeneration: [String: Int] = [:]

    @ObservationIgnored private let formRelay = BrowserFormRelay()
    /// A ⌘-click on a link, forwarded by the page so it opens as a new Frequency page.
    @ObservationIgnored private let openTabRelay = BrowserOpenTabRelay()
    /// Windows pages opened, and the tab that opened each. Weak: a closed window drops out by itself.
    @ObservationIgnored private let windowOwners = NSMapTable<WKWebView, NSString>.weakToStrongObjects()
    /// Pop-up windows keyed weakly so Touch ID-gated autofill can target pop-ups as well as tabs.
    @ObservationIgnored private var popupViews: [String: WeakWebView] = [:]
    /// The sign-in windows open right now, for checks.
    var openPopups: [String: WKWebView] { popupViews.compactMapValues(\.view) }
    @ObservationIgnored private var viewToPopup: [ObjectIdentifier: String] = [:]
    private struct WeakWebView { weak var view: WKWebView? }
    /// New tabs opened by a link on a page of "Your turn": that page, until the tab has its own (`FrequencyWebView.openedBy`).
    @ObservationIgnored private var taskOpeners: [String: WeakWebView] = [:]
    @ObservationIgnored private var views: [String: WKWebView] = [:]
    @ObservationIgnored private var pools: [String: WKProcessPool] = [:]
    @ObservationIgnored private var lastShownAt: [String: Date] = [:]
    private static let maxLiveTabs = 4
    @ObservationIgnored private var watchers: [String: [NSKeyValueObservation]] = [:]
    @ObservationIgnored private var idleTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tokens: [String: Int] = [:]
    @ObservationIgnored private var viewToTab: [ObjectIdentifier: String] = [:]
    @ObservationIgnored private var started: Set<String> = []
    @ObservationIgnored private var rescues: Set<String> = []
    @ObservationIgnored private var memorySource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var quitObserver: NSObjectProtocol?
    @ObservationIgnored private var configuredBlockAds: [ObjectIdentifier: Bool] = [:]
    @ObservationIgnored private var sessionSaveWork: DispatchWorkItem?
    @ObservationIgnored private var sessionDirty = false
    /// Each private page gets its own empty store, so two private tabs never share a sign-in and
    /// a normal tab on the same site is untouched.
    @ObservationIgnored private var privateStores: [String: WKWebsiteDataStore] = [:]
    @ObservationIgnored private static var blocker: WKContentRuleList?
    @ObservationIgnored private static var blockerTask: Task<WKContentRuleList?, Never>?

    private static let storeListKey = "browser.storeIDs"
    private static let sessionKey = "browser.session.v1"
    private static let sessionSaveDebounce: TimeInterval = 0.4

    private override init() {
        super.init()
        formRelay.onMessage = { [weak self] body, webView in
            MainActor.assumeIsolated {
                self?.receivedPasswordMessage(body, from: webView)
            }
        }
        openTabRelay.onOpen = { [weak self] href, webView in
            MainActor.assumeIsolated {
                self?.openMetaClickedLink(href, from: webView)
            }
        }
        // Restore page records only. No web view is built until you click the tab, so twenty
        // restored pages cost twenty small structs, not twenty WebKit processes.
        tabs = Self.loadSession()
        if tabs.isEmpty {
            let id = UUID().uuidString
            tabs = [BrowserTab(id: id, title: "New page", address: "", unloaded: false)]
        }
        activeID = tabs.first?.id
        installMemoryPressure()
        if blockAds {
            Task(priority: .utility) { @MainActor [weak self] in
                guard let self, self.blockAds else { return }
                _ = await self.ruleList()
            }
        }
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flushSession()
                self.clearIdleTimers()
                for id in self.tabs.map(\.id) { self.unload(id, reason: "app quit") }
                YouTubeBrowser.discardAll()
            }
            Task { @MainActor [weak self] in
                await self?.clearPrivateStores()
            }
        }
    }

    // MARK: tabs

    @discardableResult
    func newTab(address: String? = nil, activate: Bool = true, profile2: Bool = false, profile3: Bool = false,
                profile4: Bool = false) -> String {
        if activate, let address, openedImageStudio(address) { return "" }
        let id = UUID().uuidString
        // A blank tab is already "open" — nothing to reload. Only a page with an address can be asleep.
        var tab = BrowserTab(id: id, title: "New page", address: "", unloaded: false,
                             profile2: profile2 && !profile3 && !profile4, profile3: profile3 && !profile4,
                             profile4: profile4)
        tabs.append(tab)
        renderGeneration[id] = 0
        AppModel.shared.placeNewTab("web:" + id)
        AppLog.write(activate ? "browser: opened a page" : "browser: opened a background page")
        if let address, !address.isEmpty {
            let normalized = BrowserSitePolicy.localPageAddress(address) ?? Self.normalize(address)
            if BrowserSitePolicy.isLeanTube(normalized) {
                let youtube = BrowserSitePolicy.canonicalYouTube(normalized)
                if activate {
                    tab.address = youtube
                    if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i] = tab }
                    becomeLeanTube(id, youtube)
                } else {
                    // Background YouTube links stay unloaded until clicked so audio never plays
                    // unexpectedly in the background and no WebContent process is spawned yet.
                    tab.address = youtube
                    tab.title = "YouTube"
                    tab.leanTube = true
                    tab.unloaded = true
                    if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i] = tab }
                }
            } else {
                tab.address = normalized
                if !activate {
                    tab.unloaded = true
                    if let host = URL(string: normalized)?.host, !host.isEmpty {
                        tab.title = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                    }
                }
                if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i] = tab }
            }
        }
        saveSession()
        return id
    }

    /// Tabs you closed, newest last, for ⌘⇧T. Addresses only; forgotten when Frequency quits.
    var closedTabs = ClosedTabs()

    func close(_ id: String) {
        AgentActivity.shared.handoff(inTab: id)?.finish(.closed)
        // Decided before the tab is gone: the tab next to it where it was drawn (top bar or sidebar).
        let showing: Bool = { if case .webPage(let selected) = AppModel.shared.filter { return selected == id }; return false }()
        let nextTab = showing ? AppModel.shared.tabAfterClosing(page: id) : nil
        if let tab = tabs.first(where: { $0.id == id }) {
            closedTabs.push(ClosedTab(kind: .page(address: tab.address, title: tab.title,
                                                  pinned: tab.pinned, separateData: tab.separateData,
                                                  profile2: tab.profile2, profile3: tab.profile3,
                                                  profile4: tab.profile4)))
        }
        if tabs.first(where: { $0.id == id })?.leanTube == true { YouTubeBrowser.discard(id) }
        if StudioMode.shared.splitFilter == .webPage(id) { StudioMode.shared.closeSplit() }
        unload(id, reason: "closed")
        TabSnapshotCache.shared.remove(id)
        tabs.removeAll { $0.id == id }
        failures[id] = nil
        if appLinkOffer?.tabID == id { appLinkOffer = nil }
        canBack[id] = nil
        canForward[id] = nil
        loading[id] = nil
        tokens[id] = nil
        lastShownAt[id] = nil
        renderGeneration[id] = nil
        AppModel.shared.sidebarTabIDs.removeAll { $0 == "web:" + id }
        AppLog.write("browser: closed a page")
        if activeID == id {
            activeID = tabs.last?.id
            if let next = activeID { focus(next) }
        }
        // A top-level tab must never keep pointing at a page that no longer exists. The next tab
        // is the neighbour where the closed one was drawn (it used to be the last page opened,
        // which jumped to the other end of the bar).
        if case .webPage(let selected) = AppModel.shared.filter, selected == id {
            if let nextTab {
                if case .webPage(let page) = nextTab.filter { focus(page) }
                AppModel.shared.filter = nextTab.filter
            } else {
                AppModel.shared.filter = activeID.map { .webPage($0) } ?? .all
            }
        }
        // Closing the last page really closes it — no replacement tab appears just to fill the gap.
        saveSession()
        flushSession()
    }

    /// ⌘⇧T: open a closed page again at its last address, pinned and isolated as it was.
    func reopen(address: String, title: String, pinned: Bool, separateData: Bool, profile2: Bool = false,
                profile3: Bool = false, profile4: Bool = false) -> String {
        let id = newTab(address: address, profile2: profile2, profile3: profile3, profile4: profile4)
        guard !id.isEmpty, let i = tabs.firstIndex(where: { $0.id == id }) else { return "" }
        if !title.isEmpty, tabs[i].title == "New page" { tabs[i].title = title }
        tabs[i].pinned = pinned
        tabs[i].separateData = separateData && !profile3 && !profile4
        tabs[i].profile2 = profile2 && !profile3 && !profile4
        tabs[i].profile3 = profile3 && !profile4
        tabs[i].profile4 = profile4
        saveSession()
        focus(id)
        return id
    }

    func focus(_ id: String) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        let previous = activeID
        if previous != id {
            if let previous, views[previous] != nil { lastShownAt[previous] = Date() }
            activeID = id
            if loginOffer?.tabID != id { loginOffer = nil }
            otpLookupGen &+= 1
            if otpOffer?.tabID != id { otpOffer = nil }
            if let previous, !StudioMode.shared.isVisibleOnScreen(.webPage(previous)) { hidden(previous) }
        }
        shown(id)
    }

    /// The next pane that shows this page focuses its address field. Used by ⌘T/⌘L, so switching
    /// back to an old tab never grabs the keyboard by surprise.
    func focusAddress(for id: String) {
        addressFocusID = id
        addressFocusToken &+= 1
    }

    func takeAddressFocus(for id: String) -> Bool {
        guard addressFocusID == id else { return false }
        let token = addressFocusToken
        DispatchQueue.main.async { [weak self] in
            guard let self, self.addressFocusToken == token else { return }
            self.addressFocusID = nil
        }
        return true
    }

    /// Bring a page back: make its web view again if its memory was freed, then load its address.
    func wake(_ id: String) {
        cancelIdle(id)
        TabSnapshotCache.shared.remove(id)
        guard let i = tabIndex(for: id) else { return }
        let address = tabs[i].address
        if tabs[i].unloaded { tabs[i].unloaded = false }
        guard !address.isEmpty else { return }
        if views[id] == nil {
            makeView(id: id, address: address)
        } else if let v = views[id] {
            prepareAndLoad(id, v, address: address)
        }
    }

    /// The page is visible again: cancel its unload timer and let sound play.
    /// A YouTube address is this tab's own LeanTube player, not the generic page.
    func shown(_ id: String) {
        guard let tab = tab(for: id) else { return }
        if tab.leanTube, BrowserSitePolicy.leavesLeanTube(tab.address) {
            YouTubeBrowser.discard(id)
            if let i = tabIndex(for: id), tabs[i].leanTube { tabs[i].leanTube = false }
        } else if tab.leanTube || BrowserSitePolicy.isLeanTube(tab.address) {
            cancelIdle(id)
            if !tab.leanTube {
                becomeLeanTube(id, BrowserSitePolicy.canonicalYouTube(tab.address))
            } else {
                if let i = tabIndex(for: id), tabs[i].unloaded {
                    tabs[i].unloaded = false
                }
                let player = YouTubeBrowser.player(for: id, onUpdate: { [weak self] title, address in
                    self?.noteLean(id, title: title, address: address)
                })
                if player.view == nil, !player.closed {
                    let address = tab.address.isEmpty ? YouTubeBrowser.homeURL.absoluteString : tab.address
                    player.go(address, waking: true)
                }
                player.shown()
            }
            return
        }
        cancelIdle(id)
        if tab.address.isEmpty {
            if let i = tabIndex(for: id), tabs[i].unloaded {
                tabs[i].unloaded = false
            }
            return
        }
        if views[id] == nil { wake(id); return }
        lastShownAt[id] = Date()
        enforceLiveTabLimit(excluding: id)
        guard let v = views[id] else { return }
        v.unlockPageMedia()
        v.evaluateJavaScript(BrowserMediaRestore.resume) { [weak self] result, _ in
            guard let self else { return }
            if let count = result as? Int, count > 0 {
                Task { @MainActor in
                    AppLog.write("browser: restarted \(count) video(s) when the tab came back")
                }
            }
        }
    }

    /// The page was left: silence it now, then free its memory after five/ten minutes.
    /// A LeanTube tab keeps its own timer inside its player.
    func hidden(_ id: String) {
        guard !StudioMode.shared.isVisibleOnScreen(.webPage(id)) else { return }
        guard let i = tabIndex(for: id) else { return }
        if tabs[i].leanTube {
            cancelIdle(id)
            YouTubeBrowser.existing(id)?.hidden()
            return
        }
        if let v = views[id] {
            captureSnapshot(for: id, webView: v)
        }
        pause(id)
        cancelIdle(id)
        guard !FlowMode.shared.on else { return }
        // A background task is waiting for you on this page: it is never put to sleep meanwhile
        // (that would throw away the half-finished step, and the task could not read the result).
        guard AgentActivity.shared.handoff(inTab: id) == nil else { return }
        // A site on the Keep list never loses its memory, even after a long time away.
        guard !isKept(tabs[i].address) else { return }
        let pinned = tabs[i].pinned
        let limit = pinned ? 600 : 300
        let token = bumpToken(id)
        // Single sleep avoids waking every 15s and mutating the @Observable `tabs` array for every hidden tab.
        idleTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, !Task.isCancelled, self.tokens[id] == token,
                  self.activeID != id, !StudioMode.shared.isVisibleOnScreen(.webPage(id)), !FlowMode.shared.on else { return }
            self.unload(id, reason: pinned ? "10 min away (pinned)" : "5 min away")
        }
    }

    func clearIdleTimers() {
        for task in idleTasks.values { task.cancel() }
        idleTasks.removeAll()
        for id in Array(tokens.keys) { tokens[id, default: 0] += 1 }
    }

    func setPinned(_ id: String, _ on: Bool) {
        guard let i = tabIndex(for: id) else { return }
        tabs[i].pinned = on
        AppLog.write("browser: page \(on ? "pinned (kept for 10 min)" : "unpinned")")
        saveSession()
        if activeID == id { cancelIdle(id) } else { hidden(id) }
        if !on { enforceLiveTabLimit(excluding: activeID ?? "") }
    }

    // MARK: per-page choices

    /// Only this page is private. Another page on the same site keeps its own saved sign-ins.
    func isPrivatePage(_ id: String) -> Bool {
        tab(for: id)?.privatePage ?? false
    }

    /// True when this tab uses the dedicated isolated Profile 2 cookie/account store.
    func isProfile2Page(_ id: String) -> Bool {
        tab(for: id)?.profile2 ?? false
    }

    /// Turns private on or off for one page. Only that page is rebuilt; every other tab is left
    /// exactly as it was. A private page gets a brand-new empty store.
    func setPrivatePage(_ on: Bool, for id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].privatePage != on else { return }
        tabs[i].privatePage = on
        if on {
            tabs[i].profile2 = false
            tabs[i].profile3 = false
            tabs[i].profile4 = false
            TabSnapshotCache.shared.remove(id)
        }
        if loginOffer?.tabID == id { loginOffer = nil }
        clearOTPOffer(for: id)
        if saveOffer?.tabID == id { saveOffer = nil }
        saveSession()
        if tabs[i].leanTube {
            YouTubeBrowser.discard(id)
            shown(id)
        } else {
            unload(id, reason: on ? "this page is private now" : "this page saves sign-ins again")
            if !tabs[i].address.isEmpty { wake(id) }
            else { tabs[i].unloaded = false }
        }
        AppLog.write("browser: one page is now \(on ? "private (nothing is saved)" : "not private")")
    }

    /// Switches this tab into or out of the isolated Profile 2 account container. Cookies and sign-in
    /// stay persistent for Profile 2 tabs without touching your main YouTube or normal browser tabs.
    func setProfile2(_ on: Bool, for id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].profile2 != on else { return }
        tabs[i].profile2 = on
        if on {
            tabs[i].privatePage = false
            tabs[i].profile3 = false
            tabs[i].profile4 = false
        }
        rebuildForAccountChange(i, reason: on ? "this page now uses the Profile 2 account" : "this page returned to the main account")
        AppLog.write("browser: one page is now \(on ? "using the isolated Profile 2 account" : "back on the main account")")
    }

    /// True when this tab uses the dedicated Profile 3 store.
    func isProfile3Page(_ id: String) -> Bool {
        tab(for: id)?.profile3 ?? false
    }

    /// Switches this tab into or out of the "Profile 3" account. It is never on together with
    /// Profile 2, Private or a separate-for-this-tab store.
    func setProfile3(_ on: Bool, for id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].profile3 != on else { return }
        tabs[i].profile3 = on
        if on {
            tabs[i].profile2 = false
            tabs[i].profile4 = false
            tabs[i].privatePage = false
            tabs[i].separateData = false
        }
        rebuildForAccountChange(i, reason: on ? "this page now uses the Profile 3 account" : "this page returned to the main account")
        AppLog.write("browser: one page is now \(on ? "using the isolated Profile 3 account" : "back on the main account")")
    }

    /// True when this tab uses the dedicated Profile 4 store.
    func isProfile4Page(_ id: String) -> Bool {
        tab(for: id)?.profile4 ?? false
    }

    /// Switches this tab into or out of the "Profile 4" profile. It is never on together with
    /// Profile 2, Profile 3, Private or a separate-for-this-tab store.
    func setProfile4(_ on: Bool, for id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].profile4 != on else { return }
        tabs[i].profile4 = on
        if on {
            tabs[i].profile2 = false
            tabs[i].profile3 = false
            tabs[i].privatePage = false
            tabs[i].separateData = false
        }
        rebuildForAccountChange(i, reason: on ? "this page now uses the Profile 4 profile" : "this page returned to the main account")
        AppLog.write("browser: one page is now \(on ? "using the isolated Profile 4 profile" : "back on the main account")")
    }

    /// The page is thrown away and built again so the new account's store is used right away.
    private func rebuildForAccountChange(_ i: Int, reason: String) {
        let id = tabs[i].id
        if loginOffer?.tabID == id { loginOffer = nil }
        clearOTPOffer(for: id)
        if saveOffer?.tabID == id { saveOffer = nil }
        saveSession()
        if tabs[i].leanTube {
            YouTubeBrowser.discard(id)
            shown(id)
        } else {
            unload(id, reason: reason)
            if !tabs[i].address.isEmpty { wake(id) }
            else { tabs[i].unloaded = false }
        }
    }

    // MARK: bookmarks

    /// The profile a bookmark opens in.
    private func wantedProfile(_ favorite: Favorite) -> String? {
        favorite.profile
    }

    /// A saved link to the old Image Studio page opens the built-in one. True when it did.
    private func openedImageStudio(_ address: String) -> Bool {
        guard BrowserSitePolicy.isOldImageStudioPage(address) else { return false }
        AppLog.write("browser: an old Image Studio link opened the built-in one")
        ImageStudioWindow.show()
        return true
    }

    /// Opens a bookmark in this tab, in the profile it was saved in. The tab changes profile before the
    /// page loads, so neither the old page nor the new one is ever asked for with the wrong sign-ins.
    func open(_ favorite: Favorite, in id: String) {
        if openedImageStudio(favorite.url) { return }
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        switch BookmarkProfiles.opening(wantedProfile(favorite), tabProfile: profile(for: id),
                                        tabIsPrivate: tabs[i].privatePage) {
        case .here:
            break
        case .newTab(let wanted):
            openInNewTab(favorite, tabProfile: wanted)
            return
        case .switchTab(let wanted):
            if loginOffer?.tabID == id { loginOffer = nil }
            clearOTPOffer(for: id)
            if saveOffer?.tabID == id { saveOffer = nil }
            if tabs[i].leanTube {
                YouTubeBrowser.discard(id)
                tabs[i].leanTube = false
            }
            unload(id, reason: "a bookmark of another profile opens here")
            tabs[i].profile2 = wanted == BrowserProfile.profile2
            tabs[i].profile3 = wanted == BrowserProfile.profile3
            tabs[i].profile4 = wanted == BrowserProfile.profile4
            if wanted != BrowserProfile.main { tabs[i].separateData = false }
            AppLog.write("browser: a bookmark switched this page to profile=\(wanted)")
        }
        go(id, favorite.url)
    }

    /// Opens a bookmark in a new tab and shows it. `tabProfile` is used when the bookmark names none.
    func openInNewTab(_ favorite: Favorite, tabProfile: String) {
        let wanted = wantedProfile(favorite) ?? tabProfile
        let id = newTab(address: favorite.url, profile2: wanted == BrowserProfile.profile2,
                        profile3: wanted == BrowserProfile.profile3, profile4: wanted == BrowserProfile.profile4)
        guard !id.isEmpty else { return }
        focus(id)
        AppModel.shared.filter = .webPage(id)
        AppLog.write("browser: a bookmark opened in a new page, profile=\(wanted)")
    }

    /// The page's site is on the Keep list, so leaving it never frees its memory.
    func isKept(_ address: String) -> Bool {
        BrowserSitePolicy.keepListMatches(address: address, list: keepHosts)
    }

    /// Adds or removes a site from the Keep list. A saved `cloudflare.com` covers its subdomains.
    func setKept(_ on: Bool, for address: String) {
        let host = URL(string: address)?.host ?? BrowserSitePolicy.normalizedHost(address)
        guard BrowserSitePolicy.isUsableHost(host) else {
            message = "That doesn't look like a website address. Try something like cloudflare.com."
            return
        }
        var list = keepHosts
        if on {
            guard !BrowserSitePolicy.host(host, matchesAny: list) else { return }
            list.append(host)
        } else {
            list.removeAll { BrowserSitePolicy.normalizedHost($0) == host }
        }
        keepHosts = list
        if on {
            for tab in tabs where isKept(tab.address) { cancelIdle(tab.id) }
            AppLog.write("browser: this site will stay loaded (and its subdomains)")
        } else {
            for tab in tabs where tab.id != activeID && !isKept(tab.address) { hidden(tab.id) }
            enforceLiveTabLimit(excluding: activeID ?? "")
            AppLog.write("browser: this site may be freed again after 5 minutes away")
        }
    }

    /// Never ask to save a login on this site. Existing saved logins still fill.
    func neverSaveLogin(for site: String) {
        let host = BrowserSitePolicy.normalizedHost(site)
        guard BrowserSitePolicy.isUsableHost(host) else {
            message = "That doesn't look like a website address. Try something like example.com."
            return
        }
        if !BrowserSitePolicy.host(host, matchesAny: neverSaveHosts) {
            neverSaveHosts.append(host)
        }
        saveOffer = nil
        AppLog.write("browser passwords: will not offer to save on this site")
    }

    func allowSavingLogin(for site: String) {
        let host = BrowserSitePolicy.normalizedHost(site)
        neverSaveHosts.removeAll { BrowserSitePolicy.normalizedHost($0) == host }
        AppLog.write("browser passwords: may offer to save on this site again")
    }

    // MARK: navigation

    func go(_ id: String, _ address: String) {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !openedImageStudio(raw) else { return }
        // Plain words are a Google search, not a broken URL. A real address keeps its old behaviour.
        let target = BrowserSitePolicy.localPageAddress(raw) ?? Self.searchURL(for: raw) ?? Self.normalize(raw)
        guard URL(string: target) != nil else {
            failures[id] = "That address doesn't look right. Check it, then try again."
            AppLog.write("browser: an address couldn't be understood")
            return
        }
        failures[id] = nil
        if appLinkOffer?.tabID == id { appLinkOffer = nil }
        if Self.searchURL(for: raw) != nil { AppLog.write("browser: search opened in Google") }
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        if BrowserSitePolicy.isLeanTube(target) {
            let youtube = BrowserSitePolicy.canonicalYouTube(target)
            if tabs[i].leanTube {
                // Already a YouTube tab: just go there. Starting over would log it as new and
                // throw away the page twice.
                tabs[i].address = youtube
                saveSession()
                let player = YouTubeBrowser.player(for: id) { [weak self] title, next in
                    self?.noteLean(id, title: title, address: next)
                }
                player.go(youtube)
                player.shown()
            } else {
                becomeLeanTube(id, youtube)
            }
            return
        }
        if tabs[i].leanTube {
            YouTubeBrowser.discard(id)
            tabs[i].leanTube = false
        }
        tabs[i].address = target
        tabs[i].unloaded = false
        saveSession()
        if views[id] == nil {
            makeView(id: id, address: target)
        } else {
            prepareAndLoad(id, views[id]!, address: target)
        }
    }

    /// This browser tab becomes its own LeanTube. The selection stays on this tab.
    func becomeLeanTube(_ id: String, _ address: String) {
        unload(id, reason: "this page is now YouTube")
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[i].leanTube = true
        tabs[i].unloaded = false
        tabs[i].address = address
        if tabs[i].title == "New page" { tabs[i].title = "YouTube" }
        saveSession()
        let player = YouTubeBrowser.player(for: id) { [weak self] title, next in
            self?.noteLean(id, title: title, address: next)
        }
        player.go(address)
        player.shown()
        AppLog.write("browser: this page is now a YouTube tab")
    }

    /// A YouTube link from somewhere else opens another LeanTube tab. This page stays put.
    @discardableResult
    func openLeanTubeTab(_ address: String, profile2: Bool = false, profile3: Bool = false,
                         profile4: Bool = false) -> String {
        let id = newTab(profile2: profile2, profile3: profile3, profile4: profile4)
        guard !id.isEmpty else { return "" }
        becomeLeanTube(id, address)
        return id
    }

    private func noteLean(_ id: String, title: String, address: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].leanTube else { return }
        var changed = false
        if !title.isEmpty, tabs[i].title != title { tabs[i].title = title; changed = true }
        if !address.isEmpty, tabs[i].address != address { tabs[i].address = address; changed = true }
        if changed { saveSession() }
    }

    func back(_ id: String) {
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            YouTubeBrowser.existing(id)?.view?.goBack()
            return
        }
        if views[id] == nil { wake(id) } else { views[id]?.goBack() }
    }

    func forward(_ id: String) {
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            YouTubeBrowser.existing(id)?.view?.goForward()
            return
        }
        if views[id] == nil { wake(id) } else { views[id]?.goForward() }
    }

    func reload(_ id: String) {
        if let tab = tabs.first(where: { $0.id == id }), openedImageStudio(tab.address) { return }
        failures[id] = nil
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            YouTubeBrowser.existing(id)?.reload()
            return
        }
        if let v = views[id], v.url != nil {
            v.reload()
        } else {
            wake(id)
        }
    }

    func failure(for id: String) -> String? { failures[id] }
    /// The page's live web view. A YouTube page's view belongs to its own player.
    func view(for id: String) -> WKWebView? {
        if tabs.first(where: { $0.id == id })?.leanTube == true { return YouTubeBrowser.existing(id)?.view }
        return views[id]
    }

    /// Frees a page's web view, its process pool and its page cache. The saved site data stays.
    /// Manual unload always works, even for a pinned page or with Keep Everything Loaded on.
    func unloadNow(_ id: String) {
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            // Free Memory used to do nothing on a YouTube page: its page lives in its own player.
            YouTubeBrowser.existing(id)?.unloadNow()
            return
        }
        unload(id, reason: "manual")
    }

    /// Removes only Frequency's own saved site data. Safari is never touched.
    func clearSiteData() async {
        clearIdleTimers()
        TabSnapshotCache.shared.clear()
        for id in tabs.map(\.id) { unload(id, reason: "clearing saved sites") }
        let savedStores = UserDefaults.standard.stringArray(forKey: Self.storeListKey) ?? []
        let uuids = savedStores.compactMap { UUID(uuidString: $0) }
        let stores = [WKWebsiteDataStore.default()] + uuids.map { WKWebsiteDataStore(forIdentifier: $0) }
            + Array(privateStores.values)
        let kinds: Set<String> = [
            WKWebsiteDataTypeCookies, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
            WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeWebSQLDatabases,
            WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeServiceWorkerRegistrations,
        ]
        for store in stores { await store.removeData(ofTypes: kinds, modifiedSince: Date.distantPast) }
        message = "Saved sites were cleared. Saved passwords are unchanged. Safari was not touched."
        AppLog.write("browser: cleared Frequency's saved site data (passwords unchanged, Safari untouched)")
        MemoryTrim.soon(after: 0.5)
    }

    // MARK: website passwords

    private func offerTargetID(for w: WKWebView) -> String? {
        tabID(for: w) ?? viewToPopup[ObjectIdentifier(w)]
    }

    private func targetWebView(for id: String) -> WKWebView? {
        views[id] ?? popupViews[id]?.view
    }

    private func isPrivateTarget(_ targetID: String, webView: WKWebView) -> Bool {
        if tabs.contains(where: { $0.id == targetID }) { return isPrivatePage(targetID) }
        if let owner = popupOwner(of: webView), isPrivatePage(owner) { return true }
        return !webView.configuration.websiteDataStore.isPersistent
    }

    /// The page told us about a login field, its favicon, or a media element starting/stopping.
    private func receivedPasswordMessage(_ body: [String: Any], from webView: WKWebView?) {
        guard let webView, let targetID = offerTargetID(for: webView),
              let kind = body["kind"] as? String else { return }
        switch kind {
        case "focus", "code":
            // Private pages get no AutoFill at all: not Frequency's list, not Apple's.
            guard !isPrivateTarget(targetID, webView: webView) else {
                // Only this page's: a question about a login on another page stays.
                let kept = saveOffer?.tabID == targetID ? nil : saveOffer
                clearPasswordOffers()
                saveOffer = kept
                return
            }
            guard let site = body["site"] as? String,
                  let active = body["active"] as? String,
                  let raw = body["fields"] as? [[String: Any]] else { return }
            let fields = raw.compactMap(BrowserLoginField.init(dict:))
            guard !fields.isEmpty else {
                if loginOffer?.tabID == targetID { loginOffer = nil }
                return
            }
            let trigger = body["trigger"] as? String ?? "focusin"
            // The person's own click on the box (as opposed to the page giving it focus).
            let byPointer = (body["byPointer"] as? Bool) ?? (trigger == "click")
            let traits = AutoFillFieldTraits(dict: body["attrs"] as? [String: Any] ?? [:])
            let activeField = fields.first(where: { $0.id == active })
            let relayKind = kind == "code" ? "code" : (activeField?.kind ?? "user")
            let fieldKind = AutoFillLogic.classify(traits, relayKind: relayKind)
            var saved: [BrowserPassword] = []
            if kind == "focus", fieldKind != .oneTimeCode, BrowserPasswordStore.enabled {
                saved = BrowserPasswordStore.matches(site, profile: profile(for: targetID))
                if let problem = BrowserPasswordStore.lastReadError {
                    loginOffer = nil
                    message = "Couldn't read saved logins on this Mac (\(problem)). Nothing was filled."
                    return
                }
            }
            let allowSystem = SystemAutoFill.enabled && profile(for: targetID) == BrowserProfile.main
            // Apple Passwords is one list for the whole Mac, so only the main profile offers it.
            // Frequency Mail OTP autofill is available on all non-private profiles, so `.oneTimeCode`
            // always routes through `AutoFillLogic.popup` (preserving trigger rules) into `.systemCode`.
            switch AutoFillLogic.popup(kind: fieldKind, frequencySaved: saved.count,
                                       systemEnabled: fieldKind == .oneTimeCode ? true : allowSystem,
                                       privatePage: false,
                                       trigger: trigger) {
            case .frequencyLogins:
                clearOTPOffer(for: targetID)
                SystemAutoFill.shared.dismiss()
                loginOffer = BrowserLoginOffer(tabID: targetID, site: site, fields: fields,
                                               activeID: active, logins: saved)
            case .systemPasswords:
                if loginOffer?.tabID == targetID { loginOffer = nil }
                clearOTPOffer(for: targetID)
                // Closed by a click elsewhere: it stays closed until this box is clicked.
                guard SystemAutoFill.shared.mayOpen(on: webView, activeID: active, byPointer: byPointer, trigger: trigger) else { return }
                showSystemPasswords(fields: fields, activeID: active, activeKind: fieldKind, in: webView, trigger: trigger)
            case .systemCode:
                if loginOffer?.tabID == targetID { loginOffer = nil }
                let codeFields = kind == "code" ? fields : (activeField.map { [$0] } ?? [])
                offerMailOrSystemOTP(targetID: targetID, site: site, fields: codeFields, activeID: active,
                                     split: traits.splitCount, in: webView, byPointer: byPointer,
                                     trigger: trigger, allowSystemFallback: allowSystem)
            case .none:
                if loginOffer?.tabID == targetID { loginOffer = nil }
                clearOTPOffer(for: targetID)
            }
        case "dismiss":
            if loginOffer?.tabID == targetID { loginOffer = nil }
            clearOTPOffer(for: targetID)
            SystemAutoFill.shared.pageMoved(webView)
        case "away":
            // A click on the page outside a login box closes Frequency's saved-login list. (The
            // native Apple Passwords field closes itself on any click elsewhere in the window.)
            if loginOffer?.tabID == targetID {
                loginOffer = nil
                AppLog.write("browser passwords: saved-login list closed (click elsewhere on the page)")
            }
            let hadOTPOffer = otpOffer?.tabID == targetID
            clearOTPOffer(for: targetID)
            if hadOTPOffer {
                AppLog.write("browser otp: Frequency Mail code list closed (click elsewhere on the page)")
            }
        case "username":
            guard BrowserPasswordStore.enabled, !isPrivateTarget(targetID, webView: webView),
                  let name = body["username"] as? String, !name.isEmpty else { return }
            firstStepNames[targetID] = (name, Date())
        case "saveSkipped":
            AppLog.write("browser passwords: didn't ask to save a login (it was filled in, not typed)")
        case "submit":
            offerToSave(body, targetID: targetID, webView: webView)
        case "favicon":
            guard let site = body["site"] as? String, let href = body["href"] as? String else { return }
            BrowserFaviconStore.shared.remember(host: site, href: href)
        case "audio":
            guard let tabID = tabID(for: webView) else { return }
            let playing = body["playing"] as? Bool ?? false
            if playing { StudioMode.shared.lastMediaFilter = .webPage(tabID) }
            guard audioPlaying[tabID] != playing else { return }
            audioPlaying[tabID] = playing
            if !playing { enforceLiveTabLimit(excluding: activeID ?? "") }
            AppLog.write("browser: sound \(playing ? "started" : "stopped") in a tab")
        default:
            break
        }
    }

    /// Fill the focused login box(es) with one saved login. Before anything is filled — for BOTH
    /// email and password fields, on every single autofill attempt — macOS requires Touch ID (or
    /// the Mac password) via a fresh `LAContext`. The fill runs in the same isolated world as the
    /// relay so the page cannot read our script and we don't offer to save a password we filled.
    func usePassword(_ login: BrowserPassword, for offer: BrowserLoginOffer) {
        guard loginOffer?.id == offer.id, targetWebView(for: offer.tabID) != nil else { return }
        guard !authenticatingAutofill else { return }
        authenticatingAutofill = true
        let site = BrowserPasswordStore.normalize(offer.site)
        let reason = "fill your saved login for \(site)"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.authenticatingAutofill = false }
            let context = LAContext()
            context.localizedFallbackTitle = "Use Mac Password"
            var authError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
                AppLog.write("browser passwords: autofill cancelled or failed authentication")
                self.loginOffer = nil
                self.message = "This Mac can't ask for Touch ID right now, so nothing was filled. Type your login yourself."
                return
            }
            let (ok, evalError) = await withCheckedContinuation { (cont: CheckedContinuation<(Bool, Error?), Never>) in
                context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, error in
                    cont.resume(returning: (ok, error))
                }
            }
            guard ok else {
                AppLog.write("browser passwords: autofill cancelled or failed authentication")
                self.loginOffer = nil
                if let laError = evalError as? LAError,
                   laError.code != .userCancel && laError.code != .appCancel && laError.code != .systemCancel {
                    self.message = "Nothing was filled. You can try again, or type your login yourself."
                }
                return
            }
            guard self.loginOffer?.id == offer.id, self.targetWebView(for: offer.tabID) != nil else {
                self.loginOffer = nil
                return
            }
            AppLog.write("browser passwords: Touch ID confirmed, filling a saved login")
            self.fillPassword(login, for: offer)
        }
    }

    /// Runs only after `LAContext.evaluatePolicy(.deviceOwnerAuthentication, ...)` succeeded.
    private func fillPassword(_ login: BrowserPassword, for offer: BrowserLoginOffer) {
        guard let web = targetWebView(for: offer.tabID) else {
            loginOffer = nil
            return
        }
        let pairs = BrowserSitePolicy.loginFillPairs(
            fields: offer.fields.map { (id: $0.id, isPassword: $0.isPassword) },
            username: login.username, password: login.password)
        guard !pairs.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: pairs),
              let json = String(data: data, encoding: .utf8) else {
            loginOffer = nil
            message = "Couldn't fill that login. Click the email or password box and try again."
            AppLog.write("browser passwords: couldn't prepare a saved login for filling")
            return
        }
        let script = "window.__frequencyFillLogin && window.__frequencyFillLogin(\(json)) === true"
        web.evaluateJavaScript(script, in: nil, in: BrowserFormRelay.world) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loginOffer = nil
                if case .success(let value) = result, (value as? Bool) == true {
                    AppLog.write("browser passwords: filled 1 saved login")
                } else {
                    self.message = "Couldn't fill that login. Click the email or password box and try again."
                    AppLog.write("browser passwords: couldn't fill a saved login")
                }
            }
        }
    }

    // MARK: Apple Passwords and one-time codes (SystemAutoFill)

    /// The "Apple Passwords…" row in Frequency's own list: close the list and open the native
    /// field over the same boxes, so the Passwords app's menu appears instead. One popup at a time.
    func useSystemPasswords(for offer: BrowserLoginOffer) {
        guard loginOffer?.id == offer.id else { return }
        loginOffer = nil
        guard let web = targetWebView(for: offer.tabID) else {
            message = "That page is gone, so Apple Passwords couldn't open. Click the email or password box again."
            AppLog.write("browser autofill: Apple Passwords asked for a page that is gone")
            return
        }
        let active = offer.fields.first(where: { $0.id == offer.activeID }) ?? offer.fields.first
        let activeKind: AutoFillFieldKind = active?.isPassword == true
            ? (active?.autocomplete.lowercased().contains("new-password") == true ? .newPassword : .password)
            : .username
        // The person asked for it, so the native field opens even if the click moved the keyboard.
        showSystemPasswords(fields: offer.fields, activeID: offer.activeID, activeKind: activeKind,
                            in: web, requireKeyboard: false)
    }

    /// Native fields over the email and password boxes of one form (at most one of each), so
    /// macOS can fill both from one choice in its Passwords menu.
    private func showSystemPasswords(fields: [BrowserLoginField], activeID: String,
                                     activeKind: AutoFillFieldKind, in web: WKWebView,
                                     requireKeyboard: Bool = true, trigger: String = "asked") {
        var targets: [SystemAutoFillTarget] = []
        let user = fields.first(where: { $0.id == activeID && !$0.isPassword })
            ?? fields.first(where: { !$0.isPassword })
        let pass = fields.first(where: { $0.id == activeID && $0.isPassword })
            ?? fields.first(where: { $0.isPassword })
        for field in [user, pass].compactMap({ $0 }) {
            let kind: AutoFillFieldKind
            if field.id == activeID {
                kind = activeKind == .oneTimeCode ? .username : activeKind
            } else if field.isPassword {
                kind = field.autocomplete.lowercased().contains("new-password") ? .newPassword : .password
            } else {
                kind = .username
            }
            targets.append(SystemAutoFillTarget(fieldID: field.id, kind: kind, cssX: field.x, cssY: field.y,
                                                cssWidth: field.width, cssHeight: field.height,
                                                splitIDs: [], value: field.value))
        }
        SystemAutoFill.shared.show(on: web, targets: targets, activeID: activeID,
                                   requireKeyboard: requireKeyboard, trigger: trigger) { [weak self] problem in
            self?.message = problem
        }
    }

    /// Scans recent Frequency Mail (last 15 minutes) for verification codes matching the current
    /// site first, falling back to Apple's Messages / Mail AutoFill when no recent Frequency Mail
    /// code is found.
    /// Invalidates any in-flight Frequency Mail OTP lookup and clears any visible OTP offer
    /// matching `tabID` (or any offer when `tabID` is `nil`).
    private func clearOTPOffer(for tabID: String? = nil) {
        otpLookupGen &+= 1
        if let tabID {
            if otpOffer?.tabID == tabID { otpOffer = nil }
        } else {
            otpOffer = nil
        }
    }

    private func offerMailOrSystemOTP(targetID: String, site: String, fields: [BrowserLoginField],
                                      activeID: String, split: Int, in web: WKWebView,
                                      byPointer: Bool, trigger: String, allowSystemFallback: Bool) {
        guard !fields.isEmpty else {
            clearOTPOffer(for: targetID)
            return
        }
        otpLookupGen &+= 1
        let gen = otpLookupGen
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        let cutoffMS = nowMS - MailOTPLogic.maxAgeMS
        guard let db = AppModel.shared.db else {
            clearOTPOffer(for: targetID)
            guard allowSystemFallback,
                  SystemAutoFill.shared.mayOpen(on: web, activeID: activeID, byPointer: byPointer, trigger: trigger) else { return }
            showSystemCode(fields: fields, activeID: activeID, split: split, in: web, trigger: trigger)
            return
        }
        Task { @MainActor [weak self, weak web] in
            let sources = await db.read { $0.recentMailOTPSources(sinceMS: cutoffMS, limit: 60) }
            // Run HTML/regex extraction off the main actor so large recent emails never hitch the UI.
            let candidates = await Task.detached(priority: .userInitiated) {
                MailOTPLogic.extractCandidates(from: sources, site: site, nowMS: nowMS)
            }.value
            guard let self, let web, self.otpLookupGen == gen,
                  self.targetWebView(for: targetID) === web,
                  (self.popupViews[targetID] != nil || self.activeID == targetID),
                  !self.isPrivateTarget(targetID, webView: web) else { return }
            if !candidates.isEmpty {
                SystemAutoFill.shared.dismiss()
                self.otpOffer = BrowserOTPOffer(
                    tabID: targetID, site: site, fields: fields, activeID: activeID,
                    split: split, candidates: Array(candidates.prefix(3)),
                    canFallbackToSystem: allowSystemFallback
                )
                AppLog.write("browser otp: offered \(candidates.count) code(s) from Frequency Mail")
                return
            }
            if self.otpOffer?.tabID == targetID { self.otpOffer = nil }
            guard allowSystemFallback,
                  SystemAutoFill.shared.mayOpen(on: web, activeID: activeID, byPointer: byPointer, trigger: trigger) else { return }
            self.showSystemCode(fields: fields, activeID: activeID, split: split, in: web, trigger: trigger)
        }
    }

    /// Fills a single or split OTP input with a code picked from Frequency Mail.
    func useMailOTP(_ candidate: MailOTPCandidate, for offer: BrowserOTPOffer) {
        guard otpOffer?.id == offer.id else { return }
        clearOTPOffer()
        guard let web = targetWebView(for: offer.tabID) else {
            message = AppLanguageManager.shared.tr("That page is gone, so the code couldn't be filled. Click the code box again.")
            return
        }
        let isSplit = AutoFillLogic.splitRange.contains(offer.split) && offer.fields.count > 1
        let script: String?
        if isSplit {
            let ids = offer.fields.map(\.id)
            let chars = Array(candidate.code.map(String.init).prefix(ids.count))
            if let idsJSON = Self.jsonLiteral(ids), let charsJSON = Self.jsonLiteral(chars) {
                script = "window.__frequencyBridgeSpread && window.__frequencyBridgeSpread(\(idsJSON), \(charsJSON)) === true"
            } else {
                script = nil
            }
        } else {
            let targetID = offer.fields.first(where: { $0.id == offer.activeID })?.id ?? offer.fields[0].id
            if let idJSON = Self.jsonLiteral(targetID), let valJSON = Self.jsonLiteral(candidate.code) {
                script = "window.__frequencyBridgeSet && window.__frequencyBridgeSet(\(idJSON), \(valJSON), true) === true"
            } else {
                script = nil
            }
        }
        guard let script else {
            message = AppLanguageManager.shared.tr("Couldn't fill that verification code. Click the code box and try again.")
            return
        }
        web.evaluateJavaScript(script, in: nil, in: BrowserFormRelay.world) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .success(let value) = result, (value as? Bool) == true {
                    AppLog.write("browser otp: filled verification code from Frequency Mail")
                } else {
                    self.message = AppLanguageManager.shared.tr("Couldn't fill that verification code. Click the code box and try again.")
                    AppLog.write("browser otp: couldn't fill verification code from Frequency Mail")
                }
            }
        }
    }

    /// Switches from Frequency Mail's OTP popup to Apple's native Messages / Apple Mail AutoFill.
    func useSystemOTP(for offer: BrowserOTPOffer) {
        guard otpOffer?.id == offer.id else { return }
        clearOTPOffer()
        guard let web = targetWebView(for: offer.tabID) else {
            message = AppLanguageManager.shared.tr("That page is gone, so Messages AutoFill couldn't open. Click the code box again.")
            return
        }
        showSystemCode(fields: offer.fields, activeID: offer.activeID, split: offer.split,
                       in: web, requireKeyboard: false, trigger: "asked")
    }

    private static func jsonLiteral(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// One native field over a code box, or over the whole row of a split code input, so macOS
    /// offers the code it just got in Messages or Mail.
    private func showSystemCode(fields: [BrowserLoginField], activeID: String, split: Int, in web: WKWebView,
                                requireKeyboard: Bool = true, trigger: String = "asked") {
        guard !fields.isEmpty else { return }
        let isSplit = AutoFillLogic.splitRange.contains(split) && fields.count > 1
        let boxes = isSplit ? fields : [fields.first(where: { $0.id == activeID }) ?? fields[0]]
        guard let box = AutoFillLogic.union(boxes.map { (x: $0.x, y: $0.y, width: $0.width, height: $0.height) })
        else { return }
        // A split row is filled from the first box, whatever box was clicked.
        let firstID = boxes[0].id
        let target = SystemAutoFillTarget(
            fieldID: firstID, kind: .oneTimeCode, cssX: box.x, cssY: box.y,
            cssWidth: box.width, cssHeight: box.height,
            splitIDs: isSplit ? boxes.map(\.id) : [],
            value: isSplit ? boxes.map(\.value).joined() : boxes[0].value)
        SystemAutoFill.shared.show(on: web, targets: [target], activeID: firstID,
                                   requireKeyboard: requireKeyboard, trigger: trigger) { [weak self] problem in
            self?.message = problem
        }
    }

    /// Someone signed in: ask "Save this login?", or log the reason for not asking. Never logs the site,
    /// the name or the password.
    private func offerToSave(_ body: [String: Any], targetID: String, webView: WKWebView) {
        func skip(_ why: String) { AppLog.write("browser passwords: didn't ask to save a login (\(why))") }
        guard !isPrivateTarget(targetID, webView: webView) else { return skip("private page") }
        guard BrowserPasswordStore.enabled else { return skip("saved logins are turned off in Settings") }
        guard let site = body["site"] as? String, !BrowserPasswordStore.normalize(site).isEmpty,
              let password = body["password"] as? String, !password.isEmpty else { return skip("no site or no password") }
        if loginOffer?.tabID == targetID { loginOffer = nil }
        clearOTPOffer(for: targetID)
        var username = body["username"] as? String ?? ""
        if username.isEmpty, let step = firstStepNames[targetID], Date().timeIntervalSince(step.at) < 600 {
            username = step.name
        }
        guard !username.isEmpty else { return skip("no name or email found next to the password") }
        firstStepNames[targetID] = nil
        // "Never save a login for this website" wins, for the page and for a sign-in box inside it.
        let page = webView.url?.absoluteString ?? site
        if BrowserSitePolicy.neverSaveMatches(address: page, list: neverSaveHosts)
            || BrowserSitePolicy.host(BrowserSitePolicy.normalizedHost(site), matchesAny: neverSaveHosts) {
            if saveOffer?.tabID == targetID { saveOffer = nil }
            return skip("this site is on the never-save list")
        }
        if BrowserPasswordStore.matches(site, profile: profile(for: targetID)).contains(where: {
            $0.username == username && $0.password == password
        }) { return skip("already saved") }
        saveOffer = BrowserSaveOffer(tabID: targetID, site: site, username: username, password: password)
        AppLog.write("browser passwords: asking to save a login")
    }

    /// Save only after the person presses Save. A declined login is never written anywhere.
    func answerSaveOffer(_ id: UUID, save: Bool) {
        guard let offer = saveOffer, offer.id == id else { return }
        saveOffer = nil
        guard save else { return }
        if BrowserPasswordStore.save(site: offer.site, username: offer.username, password: offer.password,
                                     profile: profile(for: offer.tabID)) {
            AppLog.write("browser passwords: saved a login after being asked")
        } else {
            message = "Couldn't save that login on this Mac. Nothing was changed."
            AppLog.write("browser passwords: couldn't save a login after being asked")
        }
    }

    func clearPasswordOffers() {
        loginOffer = nil
        clearOTPOffer()
        saveOffer = nil
        SystemAutoFill.shared.dismiss()
    }

    /// Clicking the speaker button in a tab mutes only that page. Nothing is unloaded.
    func muteAudio(_ id: String) {
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            YouTubeBrowser.existing(id)?.muteAudio()
            return
        }
        guard let web = views[id] else { return }
        let script = """
        (() => {
          document.querySelectorAll('video,audio').forEach(function (m) {
            try { m.pause(); m.muted = true; } catch (e) {}
          });
          return true;
        })()
        """
        web.evaluateJavaScript(script, in: nil, in: .page) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .success = result {
                    self.audioPlaying[id] = false
                    self.enforceLiveTabLimit(excluding: self.activeID ?? "")
                    AppLog.write("browser: muted a tab from its speaker button")
                } else {
                    message = "Couldn't mute that tab. Right-click it and choose Free Memory Now."
                    AppLog.write("browser: couldn't mute a tab")
                }
            }
        }
    }

    func togglePlayPause(_ id: String) {
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            YouTubeBrowser.existing(id)?.togglePlayPause()
            return
        }
        guard let web = views[id] else { return }
        web.unlockPageMedia()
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
        web.evaluateJavaScript(script, in: nil, in: .page) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .success(let value) = result, let nowPlaying = value as? Bool {
                    self.audioPlaying[id] = nowPlaying
                    if nowPlaying { StudioMode.shared.lastMediaFilter = .webPage(id) }
                    AppLog.write("browser: studio media \(nowPlaying ? "resumed" : "paused")")
                }
            }
        }
    }

    func seek(_ id: String, by seconds: Double) {
        if tabs.first(where: { $0.id == id })?.leanTube == true {
            YouTubeBrowser.existing(id)?.seek(by: seconds)
            return
        }
        guard let web = views[id], seconds.isFinite else { return }
        let script = """
        (() => {
          const m = document.querySelector('video,audio');
          if (!m) return false;
          const next = Math.max(0, (m.currentTime || 0) + (\(seconds)));
          m.currentTime = Number.isFinite(m.duration) ? Math.min(m.duration, next) : next;
          return true;
        })()
        """
        web.evaluateJavaScript(script, in: nil, in: .page, completionHandler: nil)
    }

    /// CSS field positions come back in page coordinates, so the login popup must follow both the
    /// pinch zoom and the ⌘+/⌘− page text size before it is placed on screen.
    func pageScale(for id: String) -> CGFloat {
        guard let v = targetWebView(for: id) else { return 1 }
        return v.magnification * v.pageZoom
    }

    // MARK: web views

    /// Builds a page's web view. `address` tells us whether this is a YouTube or x.com page, so
    /// their own rules can be installed before the first byte arrives.
    private func makeView(id: String, address: String? = nil) {
        guard views[id] == nil else { return }
        let target = address ?? tabs.first(where: { $0.id == id })?.address ?? ""
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore(for: id)
        // A fresh pool per page: when the view goes, its WebContent processes go with it.
        let pool = WKProcessPool()
        config.processPool = pool
        // Click to play on every site. X's quiet videos (and Reddit's own player) are allowed per
        // page load, in every frame, below — this flag cannot change after the view exists.
        config.mediaTypesRequiringUserActionForPlayback = .all
        prepareTabConfiguration(config)

        let v = FrequencyWebView(frame: .zero, configuration: config)
        register(id: id, view: v, pool: pool)
        renderGeneration[id, default: 0] += 1
        if !target.isEmpty { prepareAndLoad(id, v, address: target) }
    }

    /// What every tab's page is built with: full-screen video, no windows without a click, printing,
    /// the login popup and ⌘-click. A background task's Profile 3 / Profile 4 page is built with the
    /// same things, so that page itself can become a tab (`adoptAgentPage`) without being reloaded.
    /// Until it is a tab its messages are ignored (`offerTargetID` finds no tab for it).
    func prepareTabConfiguration(_ config: WKWebViewConfiguration) {
        config.preferences.isElementFullscreenEnabled = true
        // Only a real click can open a window, so a page can't throw windows at you on its own.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        disableAutofillIfSupported(config)
        WebPrint.install(in: config)
        // Frequency's own login popup. It runs in an isolated world so page scripts can't see it.
        config.userContentController.add(formRelay, contentWorld: BrowserFormRelay.world,
                                         name: BrowserFormRelay.name)
        config.userContentController.addUserScript(BrowserFormRelay.script)
        config.userContentController.addUserScript(BrowserSaveCapture.script)
        config.userContentController.add(openTabRelay, name: BrowserOpenTabRelay.name)
        config.userContentController.addUserScript(BrowserOpenTabRelay.script)
    }

    /// A background task needs the person on its page. That page (the very same one, with whatever
    /// it shows right now) becomes a normal tab. Before, a second copy of the address was opened
    /// in a tab while the task kept its own: two pages that did not follow each other.
    /// Returns the new tab's id.
    func adoptAgentPage(_ v: FrequencyWebView, profile3: Bool, profile4: Bool) -> String {
        let id = UUID().uuidString
        let address = v.url?.absoluteString ?? ""
        var title = (v.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty, let host = v.url?.host, !host.isEmpty {
            title = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        if title.isEmpty { title = "New page" }
        tabs.append(BrowserTab(id: id, title: title, address: address, unloaded: false,
                               profile3: profile3 && !profile4, profile4: profile4))
        renderGeneration[id] = 0
        AppModel.shared.placeNewTab("web:" + id)
        v.removeFromSuperview()
        v.pageZoom = 1
        register(id: id, view: v, pool: v.configuration.processPool)
        // The observers only report changes from now on: start from what the page is.
        canBack[id] = v.canGoBack
        canForward[id] = v.canGoForward
        loading[id] = v.isLoading
        started.insert(id)
        renderGeneration[id, default: 0] += 1
        saveSession()
        AppLog.write("browser: a background task's page became a tab (same page, not reloaded)")
        return id
    }

    /// Wires a page's web view into the tab: delegates, zoom, ad rules and the observers that keep
    /// the tab's title, address and back/forward buttons current. Shared by `makeView` and by pages
    /// a site opened itself (`adoptOpenedPage`).
    private func register(id: String, view v: FrequencyWebView, pool: WKProcessPool) {
        v.customUserAgent = SafariIdentity.userAgent
        v.navigationDelegate = self
        v.uiDelegate = self
        v.allowsBackForwardNavigationGestures = true
        v.isInspectable = true
        WebZoom.configure(v, key: "browser:" + id)
        views[id] = v
        if let from = taskOpeners[id]?.view as? FrequencyWebView { v.openedBy = from }
        pools[id] = pool
        lastShownAt[id] = Date()
        viewToTab[ObjectIdentifier(v)] = id
        if !blockAds {
            configuredBlockAds[ObjectIdentifier(v)] = false
        } else if let cached = Self.blocker {
            v.configuration.userContentController.add(cached)
            configuredBlockAds[ObjectIdentifier(v)] = true
        }
        watchers[id] = [
            v.observe(\.canGoBack) { w, _ in MainActor.assumeIsolated { BrowserModel.shared.canBack[id] = w.canGoBack } },
            v.observe(\.canGoForward) { w, _ in MainActor.assumeIsolated { BrowserModel.shared.canForward[id] = w.canGoForward } },
            v.observe(\.isLoading) { w, _ in MainActor.assumeIsolated { BrowserModel.shared.loading[id] = w.isLoading } },
            v.observe(\.title) { w, _ in MainActor.assumeIsolated { BrowserModel.shared.updatedTitle(id: id, w.title ?? "") } },
            v.observe(\.url) { w, _ in MainActor.assumeIsolated { BrowserModel.shared.updatedAddress(id: id, w.url?.absoluteString ?? "") } },
            v.observe(\.magnification) { w, _ in
                MainActor.assumeIsolated { WebZoom.save(w.magnification, for: "browser:" + id) }
            },
        ]
        enforceLiveTabLimit(excluding: id)
    }

    /// Caps concurrent live WebKit processes to keep memory bounded while sparing active, visible,
    /// pinned, kept, audible, or agent-handoff tabs.
    private func enforceLiveTabLimit(excluding keepID: String) {
        guard !FlowMode.shared.on, views.count > Self.maxLiveTabs else { return }
        let candidates = views.keys
            .filter { id in
                guard id != keepID, id != activeID,
                      !StudioMode.shared.isVisibleOnScreen(.webPage(id)),
                      audioPlaying[id] != true,
                      AgentActivity.shared.handoff(inTab: id) == nil else { return false }
                if let tab = tab(for: id), tab.pinned || isKept(tab.address) { return false }
                return true
            }
            .sorted { (lastShownAt[$0] ?? .distantPast) < (lastShownAt[$1] ?? .distantPast) }
        var excess = views.count - Self.maxLiveTabs
        for id in candidates where excess > 0 {
            unload(id, reason: "live tab limit")
            excess -= 1
        }
    }

    /// A site opened a page from a script (Agoda's Search button, "open in new window" buttons).
    /// Safari puts that page in a new tab, so Frequency does too. The page is built from the
    /// configuration WebKit hands over, so it keeps the opener's sign-in and `window.opener`,
    /// and WebKit loads the address itself (also when the script fills a blank page in later).
    private func adoptOpenedPage(configuration: WKWebViewConfiguration, owner: String, address: String?) -> WKWebView {
        let id = UUID().uuidString
        let profile2 = isProfile2Page(owner)
        let profile3 = isProfile3Page(owner)
        let profile4 = isProfile4Page(owner)
        let privateOpener = isPrivatePage(owner) || !configuration.websiteDataStore.isPersistent
        var title = "New page"
        if let host = address.flatMap({ URL(string: $0)?.host }), !host.isEmpty {
            title = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        let tab = BrowserTab(id: id, title: title, address: address ?? "", unloaded: false,
                             privatePage: privateOpener, profile2: profile2 && !privateOpener,
                             profile3: profile3 && !privateOpener, profile4: profile4 && !privateOpener)
        tabs.append(tab)
        AppModel.shared.placeNewTab("web:" + id)
        if privateOpener { privateStores[id] = configuration.websiteDataStore }
        renderGeneration[id] = 0
        disableAutofillIfSupported(configuration)
        let v = FrequencyWebView(frame: .zero, configuration: configuration)
        v.openedBy = view(for: owner) as? FrequencyWebView
        register(id: id, view: v, pool: configuration.processPool)
        renderGeneration[id, default: 0] += 1
        started.insert(id)
        focus(id)
        AppModel.shared.filter = .webPage(id)
        saveSession()
        return v
    }

    /// Rules and scripts go in before navigation, then the page loads. The view is already attached
    /// (SwiftUI sees `renderGeneration`), so the result appears without switching tabs first.
    private func prepareAndLoad(_ id: String, _ v: WKWebView, address: String) {
        started.insert(id)
        if configuredBlockAds[ObjectIdentifier(v)] == blockAds {
            load(id, address)
            return
        }
        Task { [weak self, weak v] in
            guard let self, let v else { return }
            await self.installPageExtras(v)
            guard self.views[id] === v else { return }
            self.load(id, address)
        }
    }

    /// Ad and tracker content rules. YouTube is never loaded in this web view. User scripts
    /// (`BrowserFormRelay`, `BrowserOpenTabRelay`, `WebPrint`) are installed once in `makeView`.
    private func installPageExtras(_ v: WKWebView) async {
        let vid = ObjectIdentifier(v)
        let wantAds = blockAds
        guard configuredBlockAds[vid] != wantAds else { return }
        let ucc = v.configuration.userContentController
        if wantAds {
            guard let rules = await ruleList() else { return }
            guard blockAds else { return }
            ucc.removeAllContentRuleLists()
            ucc.add(rules)
            configuredBlockAds[vid] = true
        } else {
            ucc.removeAllContentRuleLists()
            configuredBlockAds[vid] = false
        }
    }

    private func load(_ id: String, _ address: String) {
        guard let v = views[id], let url = URL(string: address) else { return }
        started.insert(id) // the deferred rule-list task must not load the same page twice
        failures[id] = nil
        v.stopLoading()
        if url.isFileURL {
            // A file page needs its folder, so pictures sitting next to the HTML can load.
            v.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            v.load(URLRequest(url: url))
        }
    }

    private func unload(_ id: String, reason: String) {
        cancelIdle(id)
        renderGeneration[id, default: 0] += 1
        // A private page's cookies die with its web view. Waking it starts a fresh empty store.
        // This also runs when private is turned off, so the old private data is dropped right away.
        privateStores[id] = nil
        lastShownAt[id] = nil
        firstStepNames[id] = nil
        guard let v = views.removeValue(forKey: id) else {
            if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i].unloaded = true }
            return
        }
        pause(v)
        // A background task was reading this very page (it became this tab): the task is told.
        AgentDesk.shared.tabPageGone(v, tabID: id)
        watchers[id] = []
        started.remove(id)
        let vid = ObjectIdentifier(v)
        viewToTab[vid] = nil
        configuredBlockAds.removeValue(forKey: vid)
        if loginOffer?.tabID == id { loginOffer = nil }
        clearOTPOffer(for: id)
        audioPlaying[id] = false
        detachWebView(v)
        pools[id] = nil // drops the WebContent processes too; cookies stay in the data store
        if let i = tabIndex(for: id), !tabs[i].unloaded {
            tabs[i].unloaded = true
        }
        let host = URL(string: tab(for: id)?.address ?? "")?.host ?? ""
        AppLog.write("browser: unloaded \(host.isEmpty ? "page" : host) (\(reason))")
        MemoryTrim.soon(after: 0.5)
    }

    /// Tears down a WKWebView safely, preserving WKUserContentController handlers/scripts if still
    /// shared with another live tab or opener/popup web view.
    private func detachWebView(_ webView: WKWebView) {
        let ucc = webView.configuration.userContentController
        let uccShared = views.values.contains { $0 !== webView && $0.configuration.userContentController === ucc }
            || popupViews.values.contains { $0.view != nil && $0.view !== webView && $0.view?.configuration.userContentController === ucc }
        if !uccShared {
            ucc.removeScriptMessageHandler(forName: BrowserFormRelay.name, contentWorld: BrowserFormRelay.world)
            ucc.removeScriptMessageHandler(forName: BrowserOpenTabRelay.name)
            ucc.removeScriptMessageHandler(forName: WebPrint.name)
            ucc.removeAllUserScripts()
            ucc.removeAllContentRuleLists()
        }
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
    }

    private func captureSnapshot(for id: String, webView v: WKWebView) {
        guard !isPrivatePage(id), let startAddress = tab(for: id)?.address, !startAddress.isEmpty else { return }
        guard v.bounds.width >= 100, v.bounds.height >= 100 else { return }
        let clearGen = TabSnapshotCache.shared.clearGeneration
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = 640
        cfg.afterScreenUpdates = false
        v.takeSnapshot(with: cfg) { [weak self, weak v] image, _ in
            Task { @MainActor in
                guard let self, let image,
                      TabSnapshotCache.shared.clearGeneration == clearGen,
                      let tab = self.tab(for: id),
                      !tab.privatePage,
                      tab.address == startAddress,
                      (v != nil && self.views[id] === v) || (self.views[id] == nil && tab.unloaded) else { return }
                let rep = image.representations.first
                let pxW = (rep?.pixelsWide ?? 0) > 0 ? rep!.pixelsWide : Int(image.size.width * 2)
                let pxH = (rep?.pixelsHigh ?? 0) > 0 ? rep!.pixelsHigh : Int(image.size.height * 2)
                guard pxW > 0, pxH > 0 else { return }
                let cost = pxW * pxH * 4
                TabSnapshotCache.shared.set(image, for: id, cost: cost)
            }
        }
    }

    /// Leaving a tab. Nothing is stopped until the page has really left the screen: a page that is
    /// still showing (in its own window, in Split View, or one that only changed its look) keeps
    /// playing. Stopping a page that was still on screen is what left videos frozen.
    private func pause(_ id: String) {
        guard let v = views[id] else { return }
        guard let page = v as? FrequencyWebView else { pause(v); return }
        page.lockMediaWhenOffScreen { [weak self] page in
            guard let self, self.views[id] === page else { return }
            self.pause(page)
        }
    }

    private func pause(_ v: WKWebView) {
        // Remember which videos were moving and which were already muted, then stop them. Coming
        // back calls BrowserMediaRestore.resume so X's quiet videos start moving again.
        let host = v.url?.host ?? "a page"
        v.evaluateJavaScript(BrowserMediaRestore.pause) { [weak self] result, _ in
            guard let self else { return }
            if let count = result as? Int, count > 0 {
                Task { @MainActor in
                    AppLog.write("browser: paused \(count) video(s) on \(host) when leaving the page")
                }
            }
        }
        if let page = v as? FrequencyWebView { page.lockMedia() } else { v.setAllMediaPlaybackSuspended(true) }
    }

    private func cancelIdle(_ id: String) {
        idleTasks[id]?.cancel()
        idleTasks[id] = nil
        tokens[id, default: 0] += 1
    }

    private func bumpToken(_ id: String) -> Int {
        tokens[id, default: 0] += 1
        return tokens[id] ?? 0
    }

    /// Restores tab records, not pages. A restored page shows its title in a first-class tab and
    /// costs nothing until clicked — the same idea Search uses, kept deliberately small here.
    private static func loadSession() -> [BrowserTab] {
        guard let raw = UserDefaults.standard.array(forKey: sessionKey) as? [[String: Any]] else { return [] }
        return raw.compactMap { d in
            guard let id = d["id"] as? String, UUID(uuidString: id) != nil else { return nil }
            let address = d["address"] as? String ?? ""
            if !address.isEmpty, URL(string: address) == nil { return nil }
            return BrowserTab(id: id,
                              title: d["title"] as? String ?? "New page",
                              address: address,
                              pinned: d["pinned"] as? Bool ?? false,
                              unloaded: true,
                              separateData: d["separateData"] as? Bool ?? false,
                              profile2: d["profile2"] as? Bool ?? false,
                              profile3: d["profile3"] as? Bool ?? false,
                              profile4: d["profile4"] as? Bool ?? false,
                              leanTube: d["leanTube"] as? Bool ?? false)
        }
    }

    private func saveSession() {
        sessionDirty = true
        sessionSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushSession() }
        }
        sessionSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionSaveDebounce, execute: work)
    }

    private func flushSession() {
        sessionSaveWork?.cancel()
        sessionSaveWork = nil
        guard sessionDirty else { return }
        sessionDirty = false
        let records: [[String: Any]] = tabs.map { [
            "id": $0.id, "title": $0.title, "address": $0.address, "pinned": $0.pinned,
            "separateData": $0.separateData, "profile2": $0.profile2, "profile3": $0.profile3,
            "profile4": $0.profile4, "leanTube": $0.leanTube
        ] }
        UserDefaults.standard.set(records, forKey: Self.sessionKey)
    }

    /// Restores a snapshot of tabs in the offscreen test harness so visual checks leave UserDefaults clean.
    func restoreSession(tabs savedTabs: [BrowserTab], activeID savedActiveID: String?) {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        tabs = savedTabs
        activeID = savedActiveID
        sessionDirty = true
        flushSession()
    }

    /// Shared by default so a Google search doesn't look like a brand-new browser. Only a page you
    /// deliberately set to "Separate" or "Profile 2" gets its own store. A private page gets a
    /// brand-new empty store that belongs to that one page.
    private func dataStore(for id: String) -> WKWebsiteDataStore {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .default() }
        switch BrowserSitePolicy.dataScope(privatePage: tab.privatePage, profile2: tab.profile2, profile3: tab.profile3,
                                           profile4: tab.profile4, separateData: tab.separateData) {
        case .privatePage:
            if let store = privateStores[id] { return store }
            let store = WKWebsiteDataStore.nonPersistent()
            privateStores[id] = store
            return store
        case .profile2:
            return WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile2StoreID)
        case .profile3:
            return WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile3StoreID)
        case .profile4:
            return WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile4StoreID)
        case .shared:
            return .default()
        case .separate:
            break
        }
        let key = "browser.tab.\(id).store"
        let uuidString: String
        if let saved = UserDefaults.standard.string(forKey: key), UUID(uuidString: saved) != nil {
            uuidString = saved
        } else {
            let fresh = UUID().uuidString
            UserDefaults.standard.set(fresh, forKey: key)
            var all = Set(UserDefaults.standard.stringArray(forKey: Self.storeListKey) ?? [])
            all.insert(fresh)
            UserDefaults.standard.set(Array(all), forKey: Self.storeListKey)
            uuidString = fresh
        }
        return WKWebsiteDataStore(forIdentifier: UUID(uuidString: uuidString)!)
    }

    /// Toolbar choice: "Shared with other tabs" or "Separate for this tab". The page is rebuilt so
    /// the new store is used right away; nothing is deleted.
    func setDataStore(separate: Bool, for id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }),
              tabs[i].separateData != separate || tabs[i].profile2 || tabs[i].profile3 || tabs[i].profile4 else { return }
        guard !tabs[i].privatePage else {
            message = "This page is private, so it has no saved sign-ins of its own."
            return
        }
        tabs[i].separateData = separate
        tabs[i].profile2 = false
        tabs[i].profile3 = false
        tabs[i].profile4 = false
        saveSession()
        unload(id, reason: "site data choice changed")
        wake(id)
        AppLog.write("browser: page \(separate ? "now uses its own saved sign-ins" : "now shares saved sign-ins with other tabs")")
    }

    private func clearPrivateStores() async {
        let stores = Array(privateStores.values)
        privateStores.removeAll()
        for store in stores {
            await store.removeData(ofTypes: Self.clearableData, modifiedSince: Date.distantPast)
        }
        AppLog.write("browser: private pages forgotten")
    }

    private static let clearableData: Set<String> = [
        WKWebsiteDataTypeCookies, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
        WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeWebSQLDatabases,
        WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeServiceWorkerRegistrations,
    ]

    private func updatedTitle(id: String, _ value: String) {
        if let i = tabs.firstIndex(where: { $0.id == id }), tabs[i].title != value, !value.isEmpty {
            tabs[i].title = value
            saveSession()
        }
    }

    private func updatedAddress(id: String, _ value: String) {
        // The site can move (redirects); keep the field honest without recording it twice.
        if let i = tabs.firstIndex(where: { $0.id == id }), !value.isEmpty, tabs[i].address != value {
            tabs[i].address = value
            saveSession()
        }
    }

    private func disableAutofillIfSupported(_ config: WKWebViewConfiguration) {
        // WebKit has no public switch that turns Apple's Passwords or one-time-code AutoFill on
        // inside a WKWebView on macOS (Safari uses private hooks). Checked against the macOS 27 SDK
        // and at runtime (Dec 2026): `setAutoFillCredentialsEnabled:` does not exist any more, so
        // this line does nothing today. It stays only so an older WebKit that still has the private
        // popover can't show a second list over Frequency's. Apple's AutoFill reaches pages through
        // `SystemAutoFill` instead: a native field with a `contentType`, placed over the box.
        let setter = NSSelectorFromString("setAutoFillCredentialsEnabled:")
        if config.responds(to: setter) { config.setValue(false, forKey: "autoFillCredentialsEnabled") }
    }

    private func installMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !FlowMode.shared.on else {
                    AppLog.write("browser: kept pages loaded under memory pressure (Keep Everything Loaded)")
                    return
                }
                let parked = self.tabs.filter {
                    !StudioMode.shared.isVisibleOnScreen(.webPage($0.id))
                    && !self.isKept($0.address)
                    && self.views[$0.id] != nil
                }.map(\.id)
                for id in parked { self.unload(id, reason: "memory pressure") }
                if !parked.isEmpty { AppLog.write("browser: freed \(parked.count) page(s) because memory is low") }
                if YouTubeBrowser.shared.view != nil,
                   !StudioMode.shared.isVisibleOnScreen(.youtube),
                   !YouTubeBrowser.shared.audioPlaying {
                    YouTubeBrowser.shared.unloadNow()
                }
                MemoryTrim.pressure()
            }
        }
        source.resume()
        memorySource = source
    }

    // MARK: addresses and protection

    /// "example.com", "localhost:3000" and full URLs all work. http becomes https except on your own machine.
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") {
            let local = s.hasPrefix("localhost") || s.hasPrefix("127.") || s.hasPrefix("0.0.0.0")
                || s.range(of: #"^[\w.-]+:\d+"#, options: .regularExpression) != nil
            s = (local ? "http://" : "https://") + s
        }
        if s.lowercased().hasPrefix("http://") {
            let rest = String(s.dropFirst("http://".count))
            let host = rest.split(separator: "/").first.map(String.init) ?? ""
            let bareHost = host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host
            if !["localhost", "127.0.0.1", "0.0.0.0"].contains(bareHost.lowercased()) {
                s = "https://" + rest
            }
        }
        return s
    }

    /// Anything that is not clearly an address is a search. This is what makes the address bar
    /// behave like a browser: "cats" and "funny cats" both open Google, while "example.com",
    /// "localhost:3000" and full links still navigate.
    private static func searchURL(for raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.contains("://") { return nil } // an explicit link, including file:// and about:
        let lower = s.lowercased()
        if lower.hasPrefix("about:") { return nil }
        if lower.hasPrefix("localhost") || lower.hasPrefix("127.") || lower.hasPrefix("0.0.0.0") { return nil }
        if s.range(of: #"^[\w.-]+:\d+(/|$)"#, options: .regularExpression) != nil { return nil }
        // A dot with no spaces is a host name (example.com, www.site.co.uk, 192.168.1.1).
        if s.contains(".") && !s.contains(" ") { return nil }
        let query = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        return "https://www.google.com/search?q=\(query)"
    }

    static func isYouTube(_ address: String) -> Bool { BrowserSitePolicy.isYouTube(address) }

    /// x.com and twitter.com, including subdomains, but not a lookalike such as notx.com.
    static func isQuietVideoSite(_ address: String) -> Bool { BrowserSitePolicy.isQuietVideoSite(address) }

    /// http(s) pages, plus the schemes WebKit shows itself. Anything else belongs to another app.
    static func isPageScheme(_ scheme: String) -> Bool { BrowserSitePolicy.isPageScheme(scheme) }

    /// Host used to find a tab's favicon. A port is kept for local dev pages.
    static func faviconHost(for address: String) -> String? {
        guard let url = URL(string: address), let host = url.host else { return nil }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    private func ruleList() async -> WKContentRuleList? {
        if let cached = Self.blocker { return cached }
        if let inFlight = Self.blockerTask { return await inFlight.value }
        let task = Task<WKContentRuleList?, Never> { @MainActor [weak self] in
            do {
                let json = try Self.privacyRulesJSON()
                var hitCache = false
                let rules = try await ContentRuleCache.load(
                    baseIdentifier: "frequency-browser-privacy-v3",
                    json: json,
                    onResolved: { hitCache = $0 }
                )
                Self.blocker = rules
                AppLog.write("browser: ad and tracker blocking is ready (\(hitCache ? "cached WebKit rules" : "compiled WebKit rules"))")
                return rules
            } catch {
                // WebKit's own words go to the log; the card stays in plain English.
                let detail = (error as NSError).localizedDescription
                let plain = "Ad blocking couldn't be turned on. Pages still open with https where available."
                AppLog.write("browser: \(plain) reason=\(detail)")
                self?.message = plain
                return nil
            }
        }
        Self.blockerTask = task
        let rules = await task.value
        Self.blockerTask = nil
        return rules
    }

    /// Toggle in Settings: add/remove the compiled list on pages that are already open, then reload
    /// so the change is visible at once. Removing it is just as deliberate as adding it.
    func settingsChanged() {
        Task { [weak self] in
            guard let self else { return }
            for (_, v) in self.views {
                await self.installPageExtras(v)
                v.reload()
            }
        }
    }

    /// A curated, local list. Third-party requests are stopped by WebKit before they are made;
    /// first-party site scripts are untouched. No list is downloaded and nothing reports home.
    static func privacyRulesJSON() throws -> String {
        let unwanted = BrowserSitePolicy.adHosts
        let slots = [
            ".adsbygoogle", "ins.adsbygoogle", "[id^=\"google_ads_\"]",
            "[id^=\"div-gpt-ad\"]", "[id^=\"taboola-\"]", "#taboola-below-article",
            "iframe[src*=\"doubleclick.net\"]", "iframe[src*=\"googlesyndication\"]",
            "iframe[src*=\"amazon-adsystem\"]",
            ".ad-slot", ".ad-slot-container", ".top-banner-ad-container",
            ".ad-leaderboard", ".ad-billboard", ".ad-giga", ".ad-mpu", ".ad-mrec",
            ".ad-unit", ".adunit", ".adslot", ".dfp-ad", ".gpt-ad", ".w_ad",
        ]
        var rules: [[String: Any]] = unwanted.map { domain in
            [
                "trigger": ["url-filter": Self.domainFilter(domain), "load-type": ["third-party"]],
                "action": ["type": "block"],
            ]
        }
        rules.append([
            "trigger": ["url-filter": ".*"],
            "action": ["type": "css-display-none", "selector": slots.joined(separator: ", ")],
        ])
        let bySite: [([String], String)] = [
            (["*as.com", "*elpais.com"], ".ad"),
            (["*theguardian.com"], ".top-fronts-banner-ad-container"),
            (["*independent.co.uk", "*the-independent.com"], "#billboard-wrapper"),
            (["*cnn.com"], ".ad-slot-header__wrapper"),
            (["*albumoftheyear.org"], ".headerAd, .homePageAdSquare"),
        ]
        for (sites, selector) in bySite {
            rules.append([
                "trigger": ["url-filter": ".*", "if-domain": sites],
                "action": ["type": "css-display-none", "selector": selector],
            ])
        }
        rules.append([
            "trigger": ["url-filter": ".*", "if-domain": ["*reddit.com"]],
            "action": ["type": "css-display-none",
                       "selector": "shreddit-ad-post, shreddit-comments-page-ad, shreddit-sidebar-ad, shreddit-dynamic-ad-link, comment-tree-ad, .promotedlink"],
        ])
        // The last rule upgrades http (including page subresources) except on your own machine.
        rules.append([
            "trigger": ["url-filter": "^http://", "unless-domain": ["localhost", "127.0.0.1", "0.0.0.0"]],
            "action": ["type": "make-https"],
        ])
        let data = try JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    private static func domainFilter(_ domain: String) -> String {
        let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
        return "^https?://([^/]+\\.)?\(escaped)[:/]"
    }

    // MARK: delegates

    private func tabID(for w: WKWebView) -> String? { viewToTab[ObjectIdentifier(w)] }

    func webView(_ w: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        (w as? FrequencyWebView)?.prepareForNavigation()
        // A new page has new boxes: "closed by a click elsewhere" was about the old ones.
        SystemAutoFill.shared.pageNavigated(w)
        if let id = tabID(for: w) {
            loading[id] = true
            failures[id] = nil
            TabSnapshotCache.shared.remove(id)
            if loginOffer?.tabID == id { loginOffer = nil }
            clearOTPOffer(for: id)
        }
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        (w as? FrequencyWebView)?.finishNavigationAppearance()
        guard let id = tabID(for: w) else { return }
        loading[id] = false
        failures[id] = nil
        let url = w.url?.absoluteString ?? ""
        // Each profile writes only into its own history.
        if !url.isEmpty, !isPrivatePage(id) {
            BrowserHistory.forProfile(profile(for: id)).record(url: url, title: w.title ?? "")
        }
    }

    func webView(_ w: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(w, error) }
    func webView(_ w: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(w, error) }

    private func failed(_ w: WKWebView, _ error: Error) {
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled { return }
        // A file WebKit cannot draw ("Frame load interrupted", "Plug-in handled load") is a
        // download, not a broken page. The download owner shows its own line.
        if Self.isDownloadHandoff(ns) {
            if let id = tabID(for: w) { loading[id] = false }
            AppLog.write("browser download: WebKit handed the load to a download")
            return
        }
        guard let id = tabID(for: w) else { return }
        // Use the address WebKit says failed, not the tab's address: a short link can already have
        // rewritten the address bar before the DNS error arrives. The host-not-found error is often
        // wrapped, so the code is read from the underlying error as well.
        let failing = Self.failingURL(in: ns)
        let host = failing?.host ?? URL(string: tabs.first(where: { $0.id == id })?.address ?? "")?.host ?? ""
        let local = BrowserSitePolicy.isThisMac(host)
        if let dns = Self.dnsError(in: ns), !local,
           let failing, let key = failedKey(id: id, url: failing), !rescues.contains(key) {
            rescues.insert(key)
            loading[id] = true
            failures[id] = nil
            AppLog.write("browser: DNS didn't find a name (\(dns.domain) \(dns.code)); trying a second lookup")
            Task { @MainActor [weak self, weak w] in
                defer { self?.rescues.remove(key) }
                let outcome = await BrowserNetworkRescue.shared.rescue(failing)
                guard let self, let w, let id = self.tabID(for: w) else { return }
                self.loading[id] = false
                switch outcome {
                case .redirect(let next):
                    self.go(id, next.absoluteString)
                case .page(let data, let mime, let final):
                    w.load(data, mimeType: mime, characterEncodingName: "UTF-8", baseURL: final)
                case .file:
                    break // BrowserDownloads already put the saved-file banner on the screen.
                case .app(let next):
                    self.offerAppLink(next, tab: id)
                case .failed(let plain):
                    self.failures[id] = plain
                    AppLog.write("browser: second lookup couldn't open \(host)")
                }
            }
            return
        }
        if let failing, let scheme = failing.scheme?.lowercased(), !Self.isPageScheme(scheme) {
            loading[id] = false
            failures[id] = nil
            offerAppLink(failing, tab: id)
            return
        }
        loading[id] = false
        let shown = failing ?? URL(string: tabs.first(where: { $0.id == id })?.address ?? "")
        let cannotConnect = ns.code == NSURLErrorCannotConnectToHost
            || Self.dnsError(in: ns)?.code == NSURLErrorCannotConnectToHost
        if local, cannotConnect, let shown {
            failures[id] = BrowserSitePolicy.nothingRunning(at: shown)
            AppLog.write(BrowserSitePolicy.isSignInReturn(shown)
                ? "browser: a sign-in couldn't finish: the app that asked for it isn't listening on this Mac any more"
                : "browser: nothing is running at \(host)\(shown.port.map { ":\($0)" } ?? "")")
            return
        }
        failures[id] = error.localizedDescription
        AppLog.write("browser: page failed to load: \(error.localizedDescription)")
    }

    /// WebKit's own names for "this reply is a file, not a page".
    private static func isDownloadHandoff(_ error: NSError) -> Bool {
        if error.domain == "WebKitErrorDomain", error.code == 102 || error.code == 204 { return true }
        let text = error.localizedDescription
        return text.contains("Frame load interrupted") || text.contains("Plug-in handled load")
    }

    /// The first "can't find that name" or "can't connect" error in the wrapper chain.
    private static func dnsError(in error: NSError) -> NSError? {
        underlyingChain(error).first {
            $0.domain == NSURLErrorDomain
                && [NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost].contains($0.code)
        }
    }

    static func failingURL(in error: NSError) -> URL? {
        for item in underlyingChain(error) {
            if let url = item.userInfo[NSURLErrorFailingURLErrorKey] as? URL { return url }
            if let text = item.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
               let url = URL(string: text) { return url }
        }
        return nil
    }

    private static func underlyingChain(_ error: NSError) -> [NSError] {
        var chain = [error]
        var current = error
        for _ in 0..<4 {
            guard let next = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            chain.append(next)
            current = next
        }
        return chain
    }

    private func failedKey(id: String, url: URL) -> String? {
        guard let host = url.host else { return nil }
        return id + "|" + host + url.path
    }

    /// Every navigation is decided here, including the quiet-video switch for X. That switch is
    /// read once per page load; it is not the flag stored on the web view.
    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if action.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        if let url = action.request.url, let scheme = url.scheme?.lowercased(), !Self.isPageScheme(scheme) {
            decisionHandler(.cancel, preferences)
            let main = action.targetFrame == nil || action.targetFrame?.isMainFrame == true
            let asked = action.navigationType == .linkActivated || action.navigationType == .other
                || action.navigationType == .formSubmitted
            if main, asked {
                if let id = tabID(for: w) {
                    offerAppLink(url, tab: id)
                } else if popupOwner(of: w) != nil {
                    WebDialogs.openOtherApp(url, from: w, log: "browser")
                }
            }
            return
        }
        if action.navigationType == .linkActivated, action.targetFrame != nil, let raw = action.request.url?.absoluteString,
           openProfileLink(raw, from: action) {
            decisionHandler(.cancel, preferences)
            return
        }
        if let url = action.request.url,
           action.navigationType == .linkActivated,
           action.modifierFlags.contains(.command),
           BrowserSitePolicy.metaClickAddress(url.absoluteString) != nil {
            decisionHandler(.cancel, preferences)
            openMetaClickedLink(url.absoluteString, from: w)
            return
        }
        if popupOwner(of: w) != nil {
            let main = action.targetFrame == nil || action.targetFrame?.isMainFrame == true
            if main, let url = action.request.url, BrowserSitePolicy.isAdPopup(url.absoluteString),
               action.navigationType != .other && action.navigationType != .formSubmitted
                && action.navigationType != .backForward && action.navigationType != .reload {
                decisionHandler(.cancel, preferences)
                AppLog.write("browser: blocked an ad popup")
                return
            }
            decisionHandler(.allow, preferences)
            return
        }
        if let url = action.request.url {
            if action.targetFrame?.isMainFrame == true {
                // A real click on an ordinary link replaces the question. A script redirect must
                // not pull the Open card away before it can be answered.
                if action.navigationType == .linkActivated, let id = tabID(for: w), appLinkOffer?.tabID == id {
                    appLinkOffer = nil
                }
                if BrowserSitePolicy.isLeanTube(url.absoluteString), action.navigationType == .linkActivated,
                   let from = tabID(for: w) {
                    decisionHandler(.cancel, preferences)
                    guard tabs.first(where: { $0.id == from })?.leanTube != true else { return }
                    let id = openLeanTubeTab(url.absoluteString, profile2: isProfile2Page(from),
                                             profile3: isProfile3Page(from), profile4: isProfile4Page(from))
                    guard !id.isEmpty else { return }
                    focus(id)
                    AppModel.shared.filter = .webPage(id)
                    return
                }
            }
            // Every frame is offered the choice, not only the top page: Reddit's player lives in an
            // iframe. macOS 27.3 already lets a frame follow the top page (PlaybackPolicyTests).
            applyAutoplay(preferences, for: url)
        }
        decisionHandler(.allow, preferences)
    }

    /// A file is saved. A redirect is followed even when its type looks like a file. A page WebKit
    /// can show is shown.
    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let http = response.response as? HTTPURLResponse
        let choice = BrowserSitePolicy.responseChoice(
            mainFrame: response.isForMainFrame,
            statusCode: http?.statusCode,
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            canShowMIMEType: response.canShowMIMEType
        )
        decisionHandler(choice == .download ? .download : .allow)
    }

    /// WebKit's per-page autoplay values, checked on this Mac: 2 plays picture with no sound,
    /// 1 also plays sound. X uses 2. Reddit uses 1 because its player asks to play after a fetch,
    /// when WebKit no longer counts the click, and refusing it made the player snap back to paused.
    /// YouTube is its own tab, so this browser page never starts a YouTube video. Everyone else is
    /// left alone, so a click starts the video.
    private func applyAutoplay(_ preferences: WKWebpagePreferences, for url: URL) {
        guard let policy = BrowserSitePolicy.autoplayPolicy(for: url.absoluteString) else { return }
        let set = NSSelectorFromString("_setAutoplayPolicy:")
        guard preferences.responds(to: set) else {
            guard !Self.reportedMissingAutoplay else { return }
            Self.reportedMissingAutoplay = true
            message = "Videos on this page can't start on their own on this Mac. Click a video to try."
            AppLog.write("browser: videos couldn't be allowed to start on their own on this Mac")
            return
        }
        typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
        unsafeBitCast(preferences.method(for: set), to: Setter.self)(preferences, set, policy)
        let sound = policy == BrowserSitePolicy.autoplayAllow ? "picture and sound" : "quiet videos"
        AppLog.write("browser: \(url.host ?? "this page") can start \(sound)")
    }

    private static var reportedMissingAutoplay = false

    /// Asks before anything leaves the browser. No address is written to the log.
    private func offerAppLink(_ url: URL, tab id: String) {
        guard let scheme = url.scheme?.lowercased(), !Self.isPageScheme(scheme) else { return }
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            failures[id] = nil
            appLinkOffer = nil
            message = "Nothing on this Mac opens that link."
            AppLog.write("browser: a link didn't match an app")
            return
        }
        let name = FileManager.default.displayName(atPath: app.path)
            .replacingOccurrences(of: ".app", with: "")
        if appLinkOffer?.tabID == id, appLinkOffer?.name == name { return }
        failures[id] = nil
        message = nil
        appLinkOffer = BrowserAppLinkOffer(tabID: id, url: url, name: name)
        AppLog.write("browser: a page wants to open \(name)")
    }

    func openAppLink(_ id: UUID) {
        guard let offer = appLinkOffer, offer.id == id else { return }
        appLinkOffer = nil
        if NSWorkspace.shared.open(offer.url) {
            AppLog.write("browser: opened a link in \(offer.name)")
        } else {
            message = "Couldn't open \(offer.name). Nothing was changed."
            AppLog.write("browser: \(offer.name) didn't open")
        }
    }

    func dismissAppLink(_ id: UUID) {
        guard appLinkOffer?.id == id else { return }
        let name = appLinkOffer?.name ?? "an app"
        appLinkOffer = nil
        AppLog.write("browser: left a link for \(name) unopened")
    }

    /// A link (including Google Drive's Download button) asked WebKit to save a file instead of
    /// showing a page. Hand it to the download owner; it writes the file straight to Downloads.
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        BrowserDownloads.shared.take(download)
    }

    /// The server answered with a file (Content-Disposition: attachment), not a page.
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        BrowserDownloads.shared.take(download)
    }

    /// A click that asks for a new window. Something visible always happens: a link opens as a new
    /// page tab, a page that needs its own window (sign-in, payment, chat) gets one in front, and
    /// an ad is refused. The window used to be hidden behind a small tab icon, so the click looked dead.
    func webView(_ w: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let owner = tabID(for: w) ?? popupOwner(of: w) ?? "window"
        return openRequestedWindow(from: w, owner: owner, configuration: configuration,
                                   action: navigationAction, features: windowFeatures, log: "browser")
    }

    /// Shared by browser pages, their windows, and the YouTube tabs.
    func openRequestedWindow(from w: WKWebView, owner: String, configuration: WKWebViewConfiguration,
                             action: WKNavigationAction, features: WKWindowFeatures,
                             log: String) -> WKWebView? {
        var url = action.request.url
        if let raw = url?.absoluteString, let unwrapped = URL(string: BrowserSitePolicy.unwrapRedirect(raw)) {
            url = unwrapped
        }
        if let url, let scheme = url.scheme?.lowercased(), !Self.isPageScheme(scheme) {
            if tabs.contains(where: { $0.id == owner }), !PopupWindows.shared.isShowing(w) {
                offerAppLink(url, tab: owner)
            } else {
                WebDialogs.openOtherApp(url, from: w, log: log)
            }
            return nil
        }
        if action.navigationType == .linkActivated,
           action.modifierFlags.contains(.command),
           let raw = url?.absoluteString,
           BrowserSitePolicy.metaClickAddress(raw) != nil {
            openMetaClickedLink(raw, from: w)
            AppLog.write("\(log): ⌘-click opened a link in a background page")
            return nil
        }
        if let raw = url?.absoluteString, openProfileLink(raw, from: action) { return nil }
        let hasSize = features.width != nil || features.height != nil
        let choice = BrowserSitePolicy.newWindowChoice(
            address: url?.absoluteString, linkClick: action.navigationType == .linkActivated,
            hasSize: hasSize)
        switch choice {
        case .refuse:
            AppLog.write("\(log): blocked an ad popup")
            return nil
        case .newTab:
            let address = url?.absoluteString ?? ""
            let id = newTab(address: address, profile2: isProfile2Page(owner), profile3: isProfile3Page(owner),
                            profile4: isProfile4Page(owner))
            noteOpener(w, of: id)
            focus(id)
            AppModel.shared.filter = .webPage(id)
            AppLog.write("\(log): a link asked for a new window; opened it as a new page")
            return nil
        case .liveTab:
            AppLog.write("\(log): a page opened a new window from a script; opened it as a new page")
            return adoptOpenedPage(configuration: configuration, owner: owner, address: url?.absoluteString)
        case .window:
            break
        }
        let signIn = BrowserSitePolicy.isSignInFlow(url?.absoluteString)
        var size = BrowserSitePolicy.requestedWindowSize(width: features.width?.doubleValue,
                                                          height: features.height?.doubleValue)
        if signIn {
            // Apple, Google and Microsoft sign-in pages are unreadable in a narrow strip. Give them
            // room even when the page asked for something smaller.
            size.width = min(max(size.width, 520), 720)
            size.height = min(max(size.height, 640), 820)
        }
        // Keep WebKit's passed `configuration` (and its inherited websiteDataStore/processPool)
        // untouched so appleid.apple.com / OAuth cookies and window.opener stay intact.
        disableAutofillIfSupported(configuration)
        let privateOpener = isPrivatePage(owner) || !configuration.websiteDataStore.isPersistent
        let ucc = configuration.userContentController
        ucc.removeScriptMessageHandler(forName: BrowserFormRelay.name, contentWorld: BrowserFormRelay.world)
        if !privateOpener {
            ucc.add(formRelay, contentWorld: BrowserFormRelay.world, name: BrowserFormRelay.name)
            if !ucc.userScripts.contains(where: { $0.source == BrowserFormRelay.script.source }) {
                ucc.addUserScript(BrowserFormRelay.script)
            }
            if !ucc.userScripts.contains(where: { $0.source == BrowserSaveCapture.source }) {
                ucc.addUserScript(BrowserSaveCapture.script)
            }
        }
        ucc.removeScriptMessageHandler(forName: BrowserOpenTabRelay.name)
        ucc.add(openTabRelay, name: BrowserOpenTabRelay.name)
        if !ucc.userScripts.contains(where: { $0.source == BrowserOpenTabRelay.script.source }) {
            ucc.addUserScript(BrowserOpenTabRelay.script)
        }
        if !ucc.userScripts.contains(where: { $0.source == WebPrint.script.source }) {
            WebPrint.install(in: configuration)
        } else {
            ucc.removeScriptMessageHandler(forName: WebPrint.name)
            ucc.add(WebPrint.shared, name: WebPrint.name)
        }

        let popup = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                                     configuration: configuration)
        popup.customUserAgent = w.customUserAgent
        popup.use = (w as? FrequencyWebView)?.use ?? .yours
        popup.openedBy = w as? FrequencyWebView
        popup.navigationDelegate = self
        popup.isInspectable = true
        WebZoom.configure(popup, key: nil)
        windowOwners.setObject(owner as NSString, forKey: popup)
        var presentedPopupID: String?
        if !privateOpener {
            let popupID = "popup:" + UUID().uuidString
            popupViews[popupID] = WeakWebView(view: popup)
            viewToPopup[ObjectIdentifier(popup)] = popupID
            presentedPopupID = popupID
        }
        let title = url?.host ?? "Window"
        PopupWindows.shared.present(popup, title: title, width: size.width, height: size.height,
                                    delegate: self, relativeTo: w.window, popupID: presentedPopupID) { [weak self, weak popup] in
            guard let self, let popup else { return }
            self.cleanupPopup(popup)
        }
        AppLog.write("\(log): opened a \(signIn ? "sign-in " : "")window the page asked for (\(hasSize ? "sized" : "page-sized"))")
        return popup
    }

    private func noteOpener(_ page: WKWebView?, of id: String) {
        guard let page = page as? FrequencyWebView, page.isForTaskThatActs else { return }
        taskOpeners = taskOpeners.filter { $0.value.view != nil }
        taskOpeners[id] = WeakWebView(view: page)
        (views[id] as? FrequencyWebView)?.openedBy = page
    }

    /// ⌘-click on a link: open it in a new background Frequency page and stay on the current page.
    func openMetaClickedLink(_ href: String, from webView: WKWebView?) {
        guard let address = BrowserSitePolicy.metaClickAddress(href) else { return }
        let opener = webView.flatMap { tabID(for: $0) ?? popupOwner(of: $0) }
        let id = newTab(address: address, activate: false, profile2: opener.map { isProfile2Page($0) } ?? false,
                        profile3: opener.map { isProfile3Page($0) } ?? false,
                        profile4: opener.map { isProfile4Page($0) } ?? false)
        guard !id.isEmpty else { return }
        noteOpener(webView, of: id)
        if let opener, isPrivatePage(opener), let i = tabs.firstIndex(where: { $0.id == id }) {
            tabs[i].privatePage = true
        }
        AppLog.write("browser: ⌘-click opened a link in a background page")
    }

    /// A link on a Claude page that names its profile (`#fq=profile2`) opens in a new tab of that profile.
    private func openProfileLink(_ raw: String, from action: WKNavigationAction) -> Bool {
        guard let link = BrowserSitePolicy.profileLink(raw),
              BrowserSitePolicy.mayPickProfile(host: action.sourceFrame.securityOrigin.host) else { return false }
        openInProfile(link.address, link.profile)
        return true
    }

    func openInProfile(_ address: String, _ profile: String) {
        if let mark = BrowserSitePolicy.accountMark(profile) {
            let accounts = InstagramProfiles.shared.profiles.filter { $0.site == mark.site }
            guard accounts.indices.contains(mark.number - 1) else {
                message = "There is no \(mark.site == "fansly" ? "Fansly" : "Instagram") account \(mark.number) in the sidebar yet. Add it there first."
                AppLog.write("browser: a marked link named an account that isn't in the sidebar (\(profile))")
                return
            }
            AppModel.shared.filter = .instagram(accounts[mark.number - 1].id)
            AppLog.write("browser: a marked link opened \(profile)")
            return
        }
        let id = newTab(address: address, profile2: profile == BrowserProfile.profile2, profile3: profile == BrowserProfile.profile3,
                        profile4: profile == BrowserProfile.profile4)
        focus(id)
        AppModel.shared.filter = .webPage(id)
        AppLog.write("browser: a marked link opened in the \(profile) profile")
    }

    /// The tab (or YouTube tab) whose page opened this window.
    /// The profile a tab (or a window a tab opened, "popup:…") belongs to. Private tabs count as main
    /// here, but never save or fill anything anyway.
    func profile(for targetID: String) -> String {
        var id = targetID
        if targetID.hasPrefix("popup:"), let view = popupViews[targetID]?.view, let owner = popupOwner(of: view) { id = owner }
        guard let tab = tabs.first(where: { $0.id == id }) else { return BrowserProfile.main }
        if tab.profile4 { return BrowserProfile.profile4 }
        if tab.profile3 { return BrowserProfile.profile3 }
        if tab.profile2 { return BrowserProfile.profile2 }
        return BrowserProfile.main
    }

    private func popupOwner(of webView: WKWebView) -> String? {
        windowOwners.object(forKey: webView) as String?
    }

    private func cleanupPopup(_ webView: WKWebView) {
        if let popupID = viewToPopup.removeValue(forKey: ObjectIdentifier(webView)) {
            popupViews.removeValue(forKey: popupID)
            if loginOffer?.tabID == popupID { loginOffer = nil }
            clearOTPOffer(for: popupID)
            // A sign-in window closes itself the moment you're in. The question must not go with it.
            if saveOffer?.tabID == popupID {
                saveOffer = popupOwner(of: webView).flatMap { owner in
                    guard tabs.contains(where: { $0.id == owner }), var offer = saveOffer else { return nil }
                    offer.tabID = owner
                    return offer
                }
            }
            firstStepNames[popupID] = nil
        }
        detachWebView(webView)
        windowOwners.removeObject(forKey: webView)
    }

    /// The page closed its own window (window.close()), e.g. after a sign-in.
    func webViewDidClose(_ webView: WKWebView) {
        guard popupOwner(of: webView) != nil else { return }
        webView.window?.orderOut(nil) // gone for the person at once
        var finished = false
        func finish() {
            guard !finished else { return }
            finished = true
            PopupWindows.shared.close(webView)
            cleanupPopup(webView)
            AppLog.write("browser: a page closed its own window")
        }
        guard viewToPopup[ObjectIdentifier(webView)] != nil else { return finish() }
        // Was that a sign-in? The page says so before it goes (`BrowserSaveCapture`), at most a second later.
        webView.evaluateJavaScript("window.__frequencySave ? window.__frequencySave.leaving() : false",
                                   in: nil, in: BrowserFormRelay.world) { _ in finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() }
    }

    // "OK", "Are you sure?" and "Type a name" boxes. Without these, "Are you sure?" quietly
    // answered Cancel and the button looked like it did nothing.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        await WebDialogs.alert(message, from: webView, frame: frame, log: "browser")
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await WebDialogs.confirm(message, from: webView, frame: frame, log: "browser")
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await WebDialogs.prompt(prompt, defaultText: defaultText, from: webView, frame: frame, log: "browser")
    }

    /// "Choose File" buttons on pages open the normal macOS file picker.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        BrowserFilePicker.choose(from: webView, host: frame.securityOrigin.host,
                                 parameters: parameters, completion: completionHandler)
    }

    /// Microphone & camera access for in-app calling (WhatsApp Web, Meet, etc.).
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        let host = origin.host.lowercased()
        let isWhatsApp = origin.protocol.lowercased() == "https" && host == "web.whatsapp.com"
        AppLog.write("browser: media capture (\(type.rawValue)) requested by \(origin.protocol)://\(host) -> \(isWhatsApp ? "grant" : "prompt")")
        decisionHandler(isWhatsApp ? .grant : .prompt)
    }
}
