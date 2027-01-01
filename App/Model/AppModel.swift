import AppKit
import Foundation
import Observation
import WebKit

/// Precomputed layout index for `ConversationView` so SwiftUI doesn't rebuild
/// O(N) quote maps or scan for `lastMine` on every redraw.
struct ConversationLayoutSnapshot {
    let lastMineID: Int64?
    let inListByRemote: [String: MessageRow]

    static let empty = ConversationLayoutSnapshot(lastMineID: nil, inListByRemote: [:])

    static func build(from messages: [MessageRow]) -> ConversationLayoutSnapshot {
        let lastMine = messages.last(where: \.isFromMe)?.id
        let hasReplies = messages.contains { m in
            guard let r = m.replyTo else { return false }
            return !r.isEmpty
        }
        guard hasReplies else {
            return ConversationLayoutSnapshot(lastMineID: lastMine, inListByRemote: [:])
        }
        var map: [String: MessageRow] = [:]
        map.reserveCapacity(messages.count)
        for m in messages {
            if let rid = m.remoteID, !rid.isEmpty {
                map[rid] = m
            }
        }
        return ConversationLayoutSnapshot(lastMineID: lastMine, inListByRemote: map)
    }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let core = CoreClient()
    @ObservationIgnored private(set) var db: Database?
    @ObservationIgnored private var key: Data?

    var accounts: [Account] = [] {
        didSet {
            accountsByID.removeAll(keepingCapacity: true)
            accountsByID.reserveCapacity(accounts.count)
            for a in accounts { accountsByID[a.id] = a }
        }
    }
    var filter: InboxFilter = .all {
        didSet {
            if filter != oldValue {
                let switchVia = nextTabSwitchVia
                nextTabSwitchVia = "click"
                UsageTelemetry.shared.noteTabSwitch(to: filter.telemetryKind, via: switchVia)
                if chatLimit > 200 {
                    suppressChatLimitReload = true
                    chatLimit = 200
                    suppressChatLimitReload = false
                }
                if filter.isChatFilter {
                    reloadChats(clearSelectionIfStill: selectedChatID)
                } else {
                    if !chats.isEmpty { chats = [] }
                    if selectedChatID != nil { selectedChatID = nil }
                }
                if case .mailbox(let acct, let folder) = filter { loadMailFolder(acct, folder) }
                StudioMode.shared.recordVisit(filter)
                StudioMode.shared.reconcilePrimaryChange(filter)
            }
            // Asking for YouTube (⌘⇧Y, Settings, a test launch) brings a closed YouTube tab back.
            if case .youtube = filter, !youtubeTabOpen {
                youtubeTabOpen = true
                if YouTubeBrowser.shared.closed { YouTubeBrowser.shared.open() }
                AppLog.write("tab: YouTube tab opened again")
            }
        }
    }
    var chats: [ChatRow] = [] {
        didSet {
            chatsByID.removeAll(keepingCapacity: true)
            chatsByID.reserveCapacity(chats.count)
            for c in chats { chatsByID[c.id] = c }
            if let id = selectedChatID, chatsByID[id] != nil, selectedChatFallback != nil {
                selectedChatFallback = nil
            }
        }
    }
    /// How many chats the list holds (more load as you reach the bottom).
    var chatLimit = 200 { didSet { if chatLimit != oldValue, !suppressChatLimitReload { reloadChats() } } }
    var selectedChatID: Int64? { didSet { selectionChanged(oldValue) } }
    private var selectedChatFallback: ChatRow?
    var messages: [MessageRow] = [] {
        didSet { messageLayout = ConversationLayoutSnapshot.build(from: messages) }
    }
    @ObservationIgnored private(set) var messageLayout = ConversationLayoutSnapshot.empty
    @ObservationIgnored private var suppressChatLimitReload = false
    var quotedByRemote: [String: MessageRow] = [:]
    var mailInfos: [Int64: MailInfo] = [:]
    var hasOlderMessages = false
    var searchText = "" { didSet { if searchText != oldValue { runSearch() } } }
    var searchHits: [SearchHit] = []
    @ObservationIgnored var nextTabSwitchVia = "click"
    @ObservationIgnored var tabSnapshotCache: TabDerivedSnapshot?
    @ObservationIgnored private var chatsByID: [Int64: ChatRow] = [:]
    @ObservationIgnored private var accountsByID: [Int64: Account] = [:]
    @ObservationIgnored private var openingDB = false
    @ObservationIgnored private var accountsLoadGen = 0
    @ObservationIgnored private var chatsLoadGen = 0
    @ObservationIgnored private var messagesLoadGen = 0
    @ObservationIgnored private var badgeLoadGen = 0
    @ObservationIgnored private var loadingOlder = false
    @ObservationIgnored private let linkWaiter = LinkWaiter()
    @ObservationIgnored private var sessionTelemetryLogged = false
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var chatsChangedTask: Task<Void, Never>?
    @ObservationIgnored private var pendingChangedChatIDs = Set<Int64>()
    @ObservationIgnored private var pendingChatsChangedFlag = false
    @ObservationIgnored private var lastChatsChangedFlush: TimeInterval = 0
    @ObservationIgnored private var nextOptimisticID: Int64 = -1
    var notice: String?
    var startupError: String?
    var unreadTotal = 0
    var chatsRevision = 0
    /// Interface zoom (⌘+ / ⌘− / ⌘0).
    var uiScale: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "uiScale"); return v == 0 ? 1 : CGFloat(v)
    }() { didSet { UserDefaults.standard.set(Double(uiScale), forKey: "uiScale") } }
    /// Sidebar text only (⌘[ / ⌘]). Tabs you move into the sidebar keep the normal tab size.
    var sidebarScale: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "sidebar.textScale"); return v == 0 ? 1 : CGFloat(v)
    }() { didSet { UserDefaults.standard.set(Double(sidebarScale), forKey: "sidebar.textScale") } }
    /// Text on the top tabs, page strip and sidebar tabs (⌘⇧= / ⌘⇧−). Width is a separate setting.
    var tabTextScale: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "ui.tabTextScale"); return v == 0 ? 1 : CGFloat(v)
    }() { didSet { UserDefaults.standard.set(Double(tabTextScale), forKey: "ui.tabTextScale") } }
    /// The sidebar's width is saved once and reused in every layout, so changing tabs never moves it.
    var sidebarWidth: CGFloat = {
        let defaults = UserDefaults.standard
        let v = defaults.double(forKey: "layout.sidebarWidth")
        if v > 0 { return min(max(CGFloat(v), 180), 560) }
        // Carry over the width someone already dragged in an older build.
        let frames = defaults.array(forKey: "NSSplitView Subview Frames main, SidebarNavigationSplitView") as? [String]
        if let first = frames?.first {
            let parts = first.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count > 2, let old = Double(parts[2]), old >= 180, old <= 560 { return CGFloat(old) }
        }
        return 210
    }() {
        didSet {
            // Never assign back to the observed property here — that recursively fires didSet.
            let clamped = min(max(sidebarWidth, 180), 560)
            UserDefaults.standard.set(Double(clamped), forKey: "layout.sidebarWidth")
        }
    }
    /// Chats whose profile picture we've already asked for this session (bounded).
    @ObservationIgnored var avatarRequested = Set<Int64>()
    @ObservationIgnored private var avatarOrder: [Int64] = []
    /// Link preview results by URL (nil value = none available, bounded to 300 entries).
    var previews: [String: LinkPreviewData?] = [:]
    @ObservationIgnored private var previewOrder: [String] = []
    /// Whether macOS currently lets Frequency read the Messages folder (Full Disk Access).
    var hasFullDiskAccess = false
    var mailUnread = 0
    var unreadByAccount: [Int64: Int] = [:]
    var lowPriorityUnread = 0
    /// Attachments waiting in each chat's composer.
    var pendingFiles: [Int64: [URL]] = [:]
    /// Captions of files that couldn't be sent, on their way back into the message box.
    var returnedCaption: [Int64: String] = [:]
    /// Chats where a file is being got ready (a photo converted, a file fetched from iCloud), by its name.
    var preparingFile: [Int64: String] = [:]
    var paletteOpen = false
    /// History is opened as a real tab only when asked for, then stays until it is closed.
    var historyTabOpen = false
    /// Image Studio as a tab. It has one set of pictures, so it is a tab or a window, never both.
    var imageStudioTabOpen = false
    /// Which profile's history the History tab shows: the profile of the page you opened it from.
    var historyProfile = BrowserProfile.main
    /// The original YouTube tab. ⌘W (or its ✕) removes it from the bar; ⌘⇧Y brings it back.
    /// Typing youtube.com in any page opens a YouTube page with the same memory-saving rules.
    var youtubeTabOpen: Bool = UserDefaults.standard.object(forKey: "tabs.youtubeOpen") as? Bool ?? true {
        didSet { UserDefaults.standard.set(youtubeTabOpen, forKey: "tabs.youtubeOpen") }
    }
    /// Video being played (sheet); nil = no player in memory.
    var playingVideo: URL?
    /// Message each chat's composer is replying to.
    var replyingTo: [Int64: MessageRow] = [:]
    /// Who's typing in each chat (cleared after 6 s without news, like the phone apps).
    var typing: [Int64: String] = [:]
    @ObservationIgnored private var typingClear: [Int64: DispatchWorkItem] = [:]
    var linkQR: [String: String] = [:]
    var linkError: [String: String] = [:]
    var linkDone: [String: String] = [:]
    var linkPasswordNeeded: [String: Bool] = [:]
    /// The email just sent (still in its undo window) — the banner offers Undo.
    var undoMessageID: Int64?
    /// Which tab a separate window should open. Set just before `openWindow(id: "tab-popout")`.
    var popoutFilter: InboxFilter?

    /// Compact layout keeps a narrow mail-only column as well as the Mail button in the top bar.
    /// Off: the Mail button still opens all inboxes, but pages get the full width.
    var compactMailSidebar: Bool = UserDefaults.standard.object(forKey: "layout.compactMailSidebar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(compactMailSidebar, forKey: "layout.compactMailSidebar") }
    }

    /// Active Gmail-style category filter for Mail Inbox views. Defaults to Primary so promotions
    /// and bulk mail stay out of the main inbox without touching any other saved preferences.
    var mailCategory: MailCategory = MailCategory(rawValue: UserDefaults.standard.string(forKey: "mail.categoryFilter") ?? "") ?? .primary {
        didSet {
            guard oldValue != mailCategory else { return }
            UserDefaults.standard.set(mailCategory.rawValue, forKey: "mail.categoryFilter")
            if isMailInboxFilter { reloadChats(clearSelectionIfStill: selectedChatID) }
        }
    }

    /// True when the active filter is a Mail Inbox view (All Inboxes, INBOX folder, or a mail account).
    var isMailInboxFilter: Bool {
        switch filter {
        case .mail:
            return true
        case .mailbox(_, let folder):
            return folder == "INBOX"
        case .account(let id):
            guard let net = account(id)?.network else { return false }
            return net == "gmail" || net == "imap"
        default:
            return false
        }
    }

    /// Work Mode: only work chats count and notify; personal notifications are held for a digest.
    var workMode = false {
        didSet {
            UserDefaults.standard.set(workMode, forKey: "workMode")
            if !workMode { Notifier.shared.flushHeldDigest() }
            let previousFilter = filter
            if tabsMode { ensureTabFilter() } // tabs stay on their app; Work Mode only changes what notifies and counts
            else if workMode { filter = .work } else if filter == .work { filter = .all }
            // If filter switched to a chat filter, filter.didSet already called reloadChats() -> refreshBadge().
            if filter == previousFilter || !filter.isChatFilter { refreshBadge() }
        }
    }

    /// Tabs mode: chat apps as browser-style tabs across the top (⌘1–⌘9), email in the sidebar.
    /// `layoutMode` is the three-way switch; this stays for the existing tabs/sidebar behaviour.
    var tabsMode = UserDefaults.standard.bool(forKey: "layout.tabs") {
        didSet {
            UserDefaults.standard.set(tabsMode, forKey: "layout.tabs")
            if tabsMode { ensureTabFilter() } else if case .instagram = filter {} else if case .network = filter {} else if filter != .mail { filter = .all }
            AppLog.write("layout: \(layoutMode.rawValue)")
        }
    }
    /// Compact mode keeps the top tabs and shrinks the chrome. The narrow mail column is optional.
    var compactLayout = UserDefaults.standard.bool(forKey: "layout.compact") {
        didSet { UserDefaults.standard.set(compactLayout, forKey: "layout.compact") }
    }
    /// Compact mode can hide its narrow column; every other layout always has a sidebar.
    var showSidebar: Bool { !compactLayout || compactMailSidebar }
    /// Is the sidebar column on screen right now? (The toolbar's sidebar button, Split View and
    /// whole-screen Stream can put it away.) Kept current by `RootView`. Tabs kept in the sidebar
    /// show on the top bar while it is away, so no tab is ever out of reach.
    var sidebarColumnVisible = true
    /// Asks the main window to bring the sidebar column back (a tab was sent there).
    var sidebarRevealRequest = 0
    /// A tab was dropped on the "own window" button: the main window opens it separately.
    var popOutRequest: InboxFilter?
    /// Saved tab drag order. Observable so ⌘1–⌘9 always follows what you see.
    var tabOrderRaw = UserDefaults.standard.string(forKey: "order.tabs") ?? "" {
        didSet { UserDefaults.standard.set(tabOrderRaw, forKey: "order.tabs") }
    }
    /// Tabs you dragged from the top bar into the sidebar, in the order you put them there.
    var sidebarTabIDs: [String] = UserDefaults.standard.stringArray(forKey: "order.sidebarTabs") ?? [] {
        didSet { UserDefaults.standard.set(sidebarTabIDs, forKey: "order.sidebarTabs") }
    }
    /// Whether the sidebar's `Tabs` section sits above `Mail`. Nil uses each layout's default
    /// (Mail on top in Compact, Tabs on top in Tabs mode); dragging either section or dropping a
    /// tab on top of Mail saves the chosen position.
    var sidebarTabsAboveMail: Bool? = UserDefaults.standard.object(forKey: "sidebar.tabsAboveMail") as? Bool {
        didSet {
            if let v = sidebarTabsAboveMail { UserDefaults.standard.set(v, forKey: "sidebar.tabsAboveMail") }
            else { UserDefaults.standard.removeObject(forKey: "sidebar.tabsAboveMail") }
        }
    }
    func tabsAboveMail(compact: Bool) -> Bool { sidebarTabsAboveMail ?? !compact }
    var currentSidebarTabsAboveMail: Bool { tabsAboveMail(compact: compactLayout) }
    func setSidebarTabsAboveMail(_ above: Bool, via: String) {
        let was = currentSidebarTabsAboveMail
        sidebarTabsAboveMail = above
        if was != above {
            AppLog.write("sidebar: \(via) put Tabs \(above ? "above" : "below") Mail")
            UsageTelemetry.shared.noteAction("sidebar_section_order", detail: above ? "tabs_top" : "mail_top", extra: ["via": via])
        }
    }

    private init() {}

    /// Set once `start()` has run. Until then engine events wait in `eventsBeforeStart`.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var eventsBeforeStart: [(String, [String: Any])] = []

    /// Starts the engine and opens the library before macOS draws the window (about a third of a second),
    /// so both happen at the same time. Nothing here touches the window.
    func startEngine() {
        guard key == nil, startupError == nil else { return }
        workMode = UserDefaults.standard.bool(forKey: "workMode")
        if let raw = UserDefaults.standard.string(forKey: "layout.mode"), let saved = LayoutMode(rawValue: raw) {
            layoutMode = saved
        }
        do {
            let key = try KeychainKey.databaseKey()
            self.key = key
            core.onEvent = { [weak self] e, d in
                guard let self else { return }
                if self.started { self.handle(event: e, data: d) } else { self.eventsBeforeStart.append((e, d)) }
            }
            core.onReady = { [weak self] in self?.coreReady() }
            core.onRequest = { method, params in
                switch method {
                case "imessage.send":
                    try MessagesSender.shared.send(chatGUID: params["chat_guid"] as? String ?? "",
                                                   text: params["text"] as? String ?? "",
                                                   files: params["files"] as? [String] ?? [])
                    return [:]
                default:
                    throw CoreError.remote("unknown request \(method)")
                }
            }
            core.start(key: key)
            openEarly()
        } catch {
            startupError = "Couldn't read the database key from your Keychain: \(error.localizedDescription)"
            AppLog.write("keychain: couldn't read the saved key — \(error.localizedDescription)")
        }
    }

    func start() {
        Task { @MainActor [weak self] in // a disk read, so not on the main thread
            let allowed = await Task.detached { Self.probeFullDiskAccess() }.value
            if let self, self.hasFullDiskAccess != allowed { self.hasFullDiskAccess = allowed }
        }
        startEngine()
        StudioMode.shared.recordVisit(filter)
        Task.detached(priority: .utility) { ImageStudioStore.purgeLegacyStorage() }
        Notifier.shared.setUp()
        if AppHome.isTestApp(AppHome.bundleID) {
            AppLog.write("test app: empty library. Sign-ins from Frequency are not used.")
        }
        InstagramProfiles.shared.startAll()
        AIDrafts.shared.setUp()
        PhoneLink.shared.start() // iPhone app link (only connects once a phone is paired)
        AppLock.shared.startIfEnabled()
        NotifyCheck.runIfAsked() // test app only
        MailRenderCheck.runIfAsked() // test app only
        PerfCheck.runIfAsked() // test app only
        started = true
        let waiting = eventsBeforeStart
        eventsBeforeStart = []
        for (event, data) in waiting { handle(event: event, data: data) }
        if db != nil { reloadAll() }
        if core.isReady { coreReady() }
    }

    /// Opens the library while the engine is still starting, so the chats show without waiting for it.
    /// Only for a library that is already in the current format. Anything else (new, older or not
    /// readable yet) waits for the engine, which creates and upgrades it.
    private func openEarly() {
        guard db == nil, !openingDB, let key, FileManager.default.fileExists(atPath: CoreClient.databaseURL.path) else { return }
        openingDB = true
        // Detached, so it starts now: a main-thread task would only begin once the window is drawn.
        let opening = Task.detached(priority: .userInitiated) { try await Database.openAsync(url: CoreClient.databaseURL, key: key) }
        Task { @MainActor [weak self] in
            let result = await opening.result
            guard let self else { return }
            self.openingDB = false
            switch result {
            case .success(let opened) where opened.hasMailFlags:
                self.db = opened
                AppLog.write("db: opened while the engine was starting")
                if self.started { self.reloadAll() }
            case .success:
                AppLog.write("db: older library, opening it once the engine has upgraded it")
            case .failure(let error): // tried again when the engine is ready; a second failure shows a card
                AppLog.write("db: couldn't open it early (\(error)), trying again once the engine has started")
            }
            if self.core.isReady { self.coreReady() }
        }
    }

    private func coreReady() {
        LaunchClock.mark("engine ready")
        if openingDB || !started { return } // the opener, or `start()`, carries on from here
        if db == nil, let key {
            openingDB = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.openingDB = false }
                let openStart = CFAbsoluteTimeGetCurrent()
                do {
                    let opened = try await Database.openAsync(url: CoreClient.databaseURL, key: key)
                    self.db = opened
                    let openMs = Int(((CFAbsoluteTimeGetCurrent() - openStart) * 1000).rounded())
                    AppLog.write("db: opened read-only SQLCipher off-main in \(openMs)ms (mail_flags=\(opened.hasMailFlags))")
                } catch {
                    AppLog.write("db: couldn't open the library: \(error)")
                    self.startupError = "Couldn't open your encrypted message database (\(error)). Your data is safe; please report this."
                }
                self.finishCoreReady()
            }
            return
        }
        if let db, !db.hasMailFlags {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await db.read { $0.refreshSchemaFlags() }
                self.finishCoreReady()
            }
            return
        }
        finishCoreReady()
    }

    private func finishCoreReady() {
        reloadAll()
        if !sessionTelemetryLogged {
            sessionTelemetryLogged = true
            UsageTelemetry.shared.record("session_start", fields: [
                "ui_scale": Double(uiScale),
                "layout": layoutMode.rawValue,
                "flow_mode": FlowMode.shared.on,
                "tab_count": allTabs.count,
                "sidebar_tab_count": sidebarTabIDs.count,
                "account_count": accounts.filter(\.enabled).count,
            ])
        }
        AIDrafts.shared.refreshConfig() // again once the engine is up (also after it restarts)
        TunnelManager.shared.coreDidBecomeReady()
        AppUpdate.shared.restoreSessionIfNeeded()
        let undo = UserDefaults.standard.object(forKey: "mail.undoSeconds") as? Int ?? 10
        Task { try? await core.call("settings.set", ["key": "mail.undo_seconds", "value": String(undo)]) }
    }

    func reloadAll() {
        reloadAccounts()
        reloadChats()
        reloadMessages()
    }

    func reloadAccounts(reloadChatsAfter: Bool = false) {
        guard let db else { return }
        accountsLoadGen &+= 1
        let gen = accountsLoadGen
        Task { @MainActor [weak self] in
            let next = await db.read { $0.accounts() }
            guard let self, self.accountsLoadGen == gen else { return }
            if self.accounts != next { self.accounts = next }
            LaunchClock.mark("library loaded")
            if reloadChatsAfter { self.reloadChats() }
        }
    }

    func reloadChats(clearSelectionIfStill priorSelection: Int64? = nil, notifyClearIDs: Set<Int64> = []) {
        guard let db else { return }
        chatsLoadGen &+= 1
        let gen = chatsLoadGen
        let currentFilter = filter
        let activeMailCategory = isMailInboxFilter ? mailCategory : .all
        let limit = chatLimit
        let workOnly = workMode
        var cachedUnread: [Int64: Bool] = [:]
        if !notifyClearIDs.isEmpty {
            cachedUnread.reserveCapacity(notifyClearIDs.count)
            for id in notifyClearIDs {
                if let c = chatsByID[id] { cachedUnread[id] = c.isUnread }
            }
        }
        if !currentFilter.isChatFilter {
            if !chats.isEmpty { chats = [] }
            if notifyClearIDs.isEmpty {
                refreshBadge()
                return
            }
            badgeLoadGen &+= 1
            let bGen = badgeLoadGen
            Task { @MainActor [weak self] in
                let (summary, clearNotifIDs) = await db.read { d -> ((unreadTotal: Int, mailUnread: Int, lowPriorityUnread: Int, unreadByAccount: [Int64: Int]), [Int64]) in
                    let sum = d.badgeSummary(workOnly: workOnly)
                    let toClear = Self.notificationsToClear(in: d, ids: notifyClearIDs, cachedUnread: cachedUnread)
                    return (sum, toClear)
                }
                guard let self else { return }
                for id in clearNotifIDs { Notifier.shared.clear(chatID: id) }
                if self.badgeLoadGen == bGen { self.applyBadgeSummary(summary) }
            }
            return
        }
        Task { @MainActor [weak self] in
            let (next, summary, clearNotifIDs) = await db.read { d -> ([ChatRow], (unreadTotal: Int, mailUnread: Int, lowPriorityUnread: Int, unreadByAccount: [Int64: Int]), [Int64]) in
                let loaded = d.chats(filter: currentFilter, mailCategory: activeMailCategory, limit: limit)
                let sum = d.badgeSummary(workOnly: workOnly)
                var toClear: [Int64] = []
                if !notifyClearIDs.isEmpty {
                    var loadedUnread: [Int64: Bool] = [:]
                    loadedUnread.reserveCapacity(notifyClearIDs.count)
                    for c in loaded where notifyClearIDs.contains(c.id) {
                        loadedUnread[c.id] = c.isUnread
                    }
                    toClear = Self.notificationsToClear(in: d, ids: notifyClearIDs, loadedUnread: loadedUnread, cachedUnread: cachedUnread)
                }
                return (loaded, sum, toClear)
            }
            guard let self else { return }
            for id in clearNotifIDs { Notifier.shared.clear(chatID: id) }
            guard self.chatsLoadGen == gen else { return }
            if self.chats != next { self.chats = next }
            if let prior = priorSelection, self.selectedChatID == prior, self.chatsByID[prior] == nil {
                self.selectedChatID = nil
            }
            self.applyBadgeSummary(summary)
        }
    }

    private nonisolated static func notificationsToClear(in db: Database, ids: Set<Int64>, loadedUnread: [Int64: Bool] = [:], cachedUnread: [Int64: Bool]) -> [Int64] {
        var toClear: [Int64] = []
        for id in ids {
            if let isUnread = loadedUnread[id] {
                if !isUnread { toClear.append(id) }
            } else if let c = db.chat(id) {
                if !c.isUnread { toClear.append(id) }
            } else if let isUnread = cachedUnread[id], !isUnread {
                toClear.append(id)
            }
        }
        return toClear
    }

    func refreshBadge() {
        guard let db else {
            applyBadgeSummary((unreadTotal: 0, mailUnread: 0, lowPriorityUnread: 0, unreadByAccount: [:]))
            return
        }
        badgeLoadGen &+= 1
        let gen = badgeLoadGen
        let workOnly = workMode
        Task { @MainActor [weak self] in
            let summary = await db.read { $0.badgeSummary(workOnly: workOnly) }
            guard let self, self.badgeLoadGen == gen else { return }
            self.applyBadgeSummary(summary)
        }
    }

    private func applyBadgeSummary(_ summary: (unreadTotal: Int, mailUnread: Int, lowPriorityUnread: Int, unreadByAccount: [Int64: Int])) {
        if unreadByAccount != summary.unreadByAccount { unreadByAccount = summary.unreadByAccount }
        if lowPriorityUnread != summary.lowPriorityUnread { lowPriorityUnread = summary.lowPriorityUnread }
        if mailUnread != summary.mailUnread { mailUnread = summary.mailUnread }
        if unreadTotal != summary.unreadTotal { unreadTotal = summary.unreadTotal }
        let label = unreadTotal > 0 ? "\(unreadTotal)" : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    func reloadMessages() {
        messagesLoadGen &+= 1
        let gen = messagesLoadGen
        guard let db, let id = selectedChatID else {
            if !messages.isEmpty { messages = [] }
            if !quotedByRemote.isEmpty { quotedByRemote = [:] }
            if !mailInfos.isEmpty { mailInfos = [:] }
            return
        }
        let page = 150
        // Keep older pages scrolled into view, capped so long sessions don't balloon reloads.
        let limit = min(600, max(page, messages.first?.chatID == id ? messages.count : page))
        let knownMail = chatsByID[id]?.kind == "mail_thread" || selectedChatFallback?.kind == "mail_thread"
        Task { @MainActor [weak self] in
            let result = await db.read { d -> ([MessageRow], [String: MessageRow], [Int64: MailInfo]) in
                let loaded = d.messages(chatID: id, limit: limit)
                var inLoaded = Set<String>()
                inLoaded.reserveCapacity(loaded.count)
                for m in loaded {
                    if let rid = m.remoteID, !rid.isEmpty { inLoaded.insert(rid) }
                }
                var missing: [String] = []
                var seen = Set<String>()
                for m in loaded {
                    guard let replyTo = m.replyTo, !replyTo.isEmpty, !inLoaded.contains(replyTo) else { continue }
                    if seen.insert(replyTo).inserted { missing.append(replyTo) }
                }
                let quotes = missing.isEmpty ? [:] : d.messagesByRemote(chatID: id, remoteIDs: missing)
                let isMail = knownMail || loaded.contains(where: { $0.kind == "email" })
                let infos = isMail ? d.mailInfo(messageIDs: loaded.map(\.id)) : [:]
                return (loaded, quotes, infos)
            }
            guard let self, self.messagesLoadGen == gen, self.selectedChatID == id else { return }
            let (loaded, quotes, infos) = result
            if self.messages != loaded { self.messages = loaded }
            self.hasOlderMessages = loaded.count >= limit
            if self.quotedByRemote != quotes { self.quotedByRemote = quotes }
            if self.mailInfos != infos { self.mailInfos = infos }
        }
    }

    func loadOlder() {
        guard let db, let id = selectedChatID, let first = messages.first, hasOlderMessages, !loadingOlder else { return }
        loadingOlder = true
        let gen = messagesLoadGen
        let beforeTS = first.ts
        let existingRemotes = Set(messages.compactMap { m -> String? in
            guard let r = m.remoteID, !r.isEmpty else { return nil }
            return r
        }).union(quotedByRemote.keys)
        let knownMail = chatsByID[id]?.kind == "mail_thread" || selectedChatFallback?.kind == "mail_thread"
        Task { @MainActor [weak self] in
            let result = await db.read { d -> ([MessageRow], [String: MessageRow], [Int64: MailInfo]) in
                let older = d.messages(chatID: id, limit: 150, beforeTS: beforeTS)
                var inBatch = existingRemotes
                for m in older {
                    if let rid = m.remoteID, !rid.isEmpty { inBatch.insert(rid) }
                }
                var missing: [String] = []
                var seen = Set<String>()
                for m in older {
                    guard let replyTo = m.replyTo, !replyTo.isEmpty, !inBatch.contains(replyTo) else { continue }
                    if seen.insert(replyTo).inserted { missing.append(replyTo) }
                }
                let quotes = missing.isEmpty ? [:] : d.messagesByRemote(chatID: id, remoteIDs: missing)
                let isMail = knownMail || older.contains(where: { $0.kind == "email" })
                let infos = isMail ? d.mailInfo(messageIDs: older.map(\.id)) : [:]
                return (older, quotes, infos)
            }
            guard let self else { return }
            self.loadingOlder = false
            guard self.selectedChatID == id else { return }
            // The chat was read again meanwhile: ask again, or the spinner at the top would wait for ever.
            guard self.messagesLoadGen == gen else { self.loadOlder(); return }
            let (older, quotes, infos) = result
            self.hasOlderMessages = older.count >= 150
            if !older.isEmpty {
                self.messages.insert(contentsOf: older, at: 0)
            }
            for (k, v) in quotes { self.quotedByRemote[k] = v }
            for (k, v) in infos { self.mailInfos[k] = v }
        }
    }

    /// Bounds long-session chat and message windows when the app goes idle or under memory pressure.
    func trimLoadedWindows(includeMessages: Bool = true) {
        if chatLimit > 200 {
            suppressChatLimitReload = true
            chatLimit = 200
            suppressChatLimitReload = false
        }
        if chats.count > 200 {
            chats = Array(chats.prefix(200))
        }
        if includeMessages && messages.count > 200 {
            let kept = Array(messages.suffix(200))
            messages = kept
            hasOlderMessages = true
            let keptIDs = Set(kept.map(\.id))
            let keptReplies = Set(kept.compactMap { m -> String? in
                guard let r = m.replyTo, !r.isEmpty else { return nil }
                return r
            })
            if !quotedByRemote.isEmpty {
                quotedByRemote = quotedByRemote.filter { keptReplies.contains($0.key) }
            }
            if !mailInfos.isEmpty {
                mailInfos = mailInfos.filter { keptIDs.contains($0.key) }
            }
        }
    }

    var selectedChat: ChatRow? {
        guard let id = selectedChatID else { return nil }
        _ = chats // keep @Observable dependency when chat list updates
        if let found = chatsByID[id] { return found }
        if selectedChatFallback?.id == id { return selectedChatFallback }
        return nil
    }

    private func selectionChanged(_ old: Int64?) {
        guard old != selectedChatID else { return }
        loadingOlder = false
        messages = []
        quotedByRemote = [:]
        mailInfos = [:]
        if let id = selectedChatID {
            if let found = chatsByID[id] {
                selectedChatFallback = nil
                if found.isUnread {
                    Task { try? await core.call("chat.markRead", ["chat_id": id]) }
                }
            } else if let db {
                selectedChatFallback = nil
                Task { @MainActor [weak self] in
                    let fetched = await db.read { $0.chat(id) }
                    guard let self, self.selectedChatID == id else { return }
                    if self.chatsByID[id] == nil {
                        self.selectedChatFallback = fetched
                    }
                    if let fetched, fetched.isUnread {
                        try? await self.core.call("chat.markRead", ["chat_id": id])
                    }
                }
            }
        } else {
            selectedChatFallback = nil
        }
        reloadMessages()
    }

    private func runSearch() {
        searchTask?.cancel()
        let t = searchText.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2 else {
            searchTask = nil
            if !searchHits.isEmpty { searchHits = [] }
            return
        }
        guard let db else { return }
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            let current = self.searchText.trimmingCharacters(in: .whitespaces)
            guard current == t, current.count >= 2 else { return }
            guard let hits = await db.readIfNotCancelled({ $0.search(current) }) else { return }
            guard !Task.isCancelled, self.searchText.trimmingCharacters(in: .whitespaces) == current else { return }
            self.searchHits = hits
        }
    }

    func account(_ id: Int64) -> Account? {
        _ = accounts // keep @Observable tracking
        return accountsByID[id]
    }

    /// A Telegram account is linked and turned on (so "Search all of Telegram" can be offered).
    var hasTelegram: Bool { accounts.contains { $0.network == "telegram" && $0.enabled } }

    /// Enabled WhatsApp accounts (so a phone number typed in search can open a new WhatsApp chat).
    var whatsappAccounts: [Account] { accounts.filter { $0.network == "whatsapp" && $0.enabled } }
    var hasWhatsApp: Bool { !whatsappAccounts.isEmpty }

    /// Opens a chat from a search result. If the list on screen doesn't hold it (a Tabs or Compact
    /// tab for another app), switch to that chat's own app first, so the chat is not opened beside a
    /// list it isn't in.
    func showChat(_ chatID: Int64, network: String) {
        if !searchText.isEmpty { searchText = "" }
        if chatsByID[chatID] == nil, filter.isChatFilter, filter != .all, !network.isEmpty {
            filter = .network(network)
        } else {
            reloadChats()
        }
        selectedChatID = chatID
    }

    // MARK: events from the core

    /// Not private: the test app's checks hand in pretend events (AIDraftFlowCheck).
    func handle(event: String, data: [String: Any]) {
        switch event {
        case "chats_changed":
            let ids = (data["chat_ids"] as? [NSNumber])?.map(\.int64Value) ?? []
            enqueueChatsChanged(ids)
        case "account_state", "accounts_changed":
            reloadAccounts(reloadChatsAfter: event == "accounts_changed")
        case "notify":
            if let mid = (data["message_id"] as? NSNumber)?.int64Value { PhoneLink.shared.incoming(messageID: mid) }
            guard let mid = (data["message_id"] as? NSNumber)?.int64Value, let db else { break }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let (m, chat) = await db.read({ $0.message(mid) }) {
                    self.routeIncoming(m, chat: chat)
                } else {
                    AppLog.write("notify: message \(mid) not found in the database, so no notification")
                }
            }
        case "typing":
            guard let id = (data["chat_id"] as? NSNumber)?.int64Value else { break }
            typingClear[id]?.cancel()
            if data["on"] as? Bool == true {
                typing[id] = data["name"] as? String ?? ""
                let w = DispatchWorkItem { [weak self] in self?.typing[id] = nil }
                typingClear[id] = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: w)
            } else {
                typing[id] = nil
            }
        case "send_progress":
            SendProgress.shared.update(data)
        case "whatsapp_call":
            WhatsAppCalls.shared.handleIncoming(data)
        case "whatsapp_call_end":
            WhatsAppCalls.shared.handleCallEnded(data)
        case "notice":
            notice = data["text"] as? String
        case "link_qr":
            if let n = data["network"] as? String { linkQR[n] = data["code"] as? String }
        case "fanvue_login":
            FanvueLogin.shared.finished(data)
        case "fanvue_backup":
            FanvueBackup.shared.finished(data)
        case "fanvue_schedule":
            FanvueScheduler.shared.progress(data)
        case "vpn_tunnel_state":
            TunnelManager.shared.handleEvent(data)
        case "ai_draft":
            AIDrafts.shared.received(data)
        case "ai_drafting":
            if let id = (data["chat_id"] as? NSNumber)?.int64Value { AIDrafts.shared.drafting(id, queued: data["queued"] as? Bool ?? false) }
        case "ai_error":
            AIDrafts.shared.failed(data)
        case "link_password":
            if let n = data["network"] as? String { linkPasswordNeeded[n] = true }
        case "link_error":
            if let n = data["network"] as? String { linkError[n] = data["error"] as? String }
        case "link_done":
            if let n = data["network"] as? String {
                linkDone[n] = "\(Networks.name(n)) linked. Importing recent chats…"
                reloadAccounts(reloadChatsAfter: true)
            }
        default:
            break
        }
    }

    private func enqueueChatsChanged(_ ids: [Int64]) {
        let now = ProcessInfo.processInfo.systemUptime
        // Immediate leading-edge flush when idle and >= 65ms since the previous flush; coalesce rapid sync bursts.
        if chatsChangedTask == nil && !pendingChatsChangedFlag && now - lastChatsChangedFlush >= 0.065 {
            lastChatsChangedFlush = now
            applyChatsChanged(Set(ids), orderedIDs: ids)
            return
        }
        pendingChatsChangedFlag = true
        pendingChangedChatIDs.formUnion(ids)
        guard chatsChangedTask == nil else { return }
        chatsChangedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(65))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingChatsChanged()
        }
    }

    private func flushPendingChatsChanged() {
        chatsChangedTask = nil
        guard pendingChatsChangedFlag else { return }
        pendingChatsChangedFlag = false
        let ids = pendingChangedChatIDs
        pendingChangedChatIDs.removeAll(keepingCapacity: false)
        lastChatsChangedFlush = ProcessInfo.processInfo.systemUptime
        applyChatsChanged(ids, orderedIDs: Array(ids))
    }

    private func applyChatsChanged(_ idSet: Set<Int64>, orderedIDs: [Int64]) {
        chatsRevision &+= 1
        reloadChats(notifyClearIDs: idSet)
        if let sel = selectedChatID, idSet.contains(sel) { reloadMessages() }
        if let db, !idSet.isEmpty {
            let typingIDs = idSet.filter { typing[$0] != nil }
            if !typingIDs.isEmpty {
                let nowMS = Date().timeIntervalSince1970 * 1000
                let currentSelected = selectedChatID
                let currentLastMsg = messages.last
                Task { @MainActor [weak self] in
                    let clearTypingIDs = await db.read { d -> [Int64] in
                        var toClearTyping: [Int64] = []
                        for id in typingIDs {
                            let last: MessageRow? = (id == currentSelected ? currentLastMsg : nil) ?? d.messages(chatID: id, limit: 1).last
                            if let last, !last.isFromMe, nowMS - Double(last.ts) < 10_000 {
                                toClearTyping.append(id)
                            }
                        }
                        return toClearTyping
                    }
                    guard let self else { return }
                    for id in clearTypingIDs { self.typing[id] = nil }
                }
            }
        }
        AIOverlay.shared.checkAnswered(orderedIDs)
        PhoneLink.shared.chatsChanged(orderedIDs)
    }

    /// One new incoming message: notification, AI reply card, or held — decided by `NotifyRoute`
    /// and written to app.log every time, so a missing notification always has a reason on record.
    /// `aiCards` overrides the AI setup check (only the test app's notification check uses it).
    func routeIncoming(_ m: MessageRow, chat: ChatRow, aiCards: Bool? = nil) {
        let ai = AIDrafts.shared
        ai.checkCurrent([chat.id]) // whatever the route: a draft for their earlier message goes
        let route = NotifyRoute.decide(.init(
            network: chat.network, space: chat.space, muted: chat.isMuted, archived: chat.archived,
            lowPriority: chat.lowPriority, viewing: NSApp.isActive && chat.id == selectedChatID, workMode: workMode,
            aiCards: aiCards ?? ai.cardsSetUp(for: chat.network), aiPaused: ai.popupsPaused, locked: AppLock.shared.locked))
        AppLog.write("notify: \(chat.network) chat=\(chat.id) message=\(m.id) → \(route.logText)")
        switch route {
        case .viewing, .quiet:
            break
        case .heldWorkMode(let card):
            Notifier.shared.hold(chat: chat)
            if card { AIOverlay.shared.incoming(m, chat: chat, surface: false) }
        case .card:
            AIOverlay.shared.incoming(m, chat: chat, surface: true)
        case .cardPending:
            AIOverlay.shared.incoming(m, chat: chat, surface: false)
            Notifier.shared.post(message: m, chat: chat)
        case .banner:
            Notifier.shared.post(message: m, chat: chat)
        }
    }

    // MARK: actions

    /// ⌘T: a browser page is a real Frequency tab, exactly like a chat app tab. The address field
    /// is focused before the first byte loads, so the first thing you type is a search or a site.
    func newBrowserTab() {
        // No page is loaded. Type a word and press Return to search Google, or type an address.
        // In a profile's space a new tab belongs to that profile, so a sign-in typed there never lands in your main one.
        let id = BrowserModel.shared.newTab(profile2: StudioMode.shared.activeSpace == .profile2,
                                            profile3: StudioMode.shared.activeSpace == .profile3,
                                            profile4: StudioMode.shared.activeSpace == .profile4)
        guard !id.isEmpty else { return }
        BrowserModel.shared.focusAddress(for: id)
        if filter != .webPage(id) { nextTabSwitchVia = "new_tab" }
        filter = .webPage(id)
        AppLog.write("browser: new top-level page (blank, ready for typing)")
    }

    /// A web link from inside Frequency or another app. In-app clicks stay inside this window
    /// without bouncing through LaunchServices (which made Frequency blink off/on).
    func openWebLink(_ url: URL, fromExternalApp: Bool = true) {
        let address: String
        if let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            address = url.absoluteString
        } else if let local = BrowserSitePolicy.localPageAddress(url.absoluteString) {
            address = local
        } else {
            AppLog.write("browser: ignored a link that is not a web address")
            return
        }
        if fromExternalApp && !NSApp.isActive {
            // Opened in the background (`open -g`, an agent, a script): add the tab and leave the screen
            // alone. A normal click in another app brings Frequency forward itself; show the tab then.
            let id = BrowserModel.shared.newTab(address: address, activate: false)
            guard !id.isEmpty else { return }
            AppLog.write("browser: a link from another app opened in a background page (Frequency stayed behind)")
            // A real click sometimes arrives a moment before macOS brings Frequency forward. The
            // tab is shown the instant that happens (it used to be looked at once, half a second
            // later: too late it stayed hidden, too early it jumped after the window was up).
            linkWaiter.show(id) { [weak self] id in
                guard BrowserModel.shared.tabs.contains(where: { $0.id == id }) else { return }
                self?.showOpenedLink(id, fromExternalApp: true)
            }
            return
        }
        let id = BrowserModel.shared.newTab(address: address)
        guard !id.isEmpty else { return }
        showOpenedLink(id, fromExternalApp: fromExternalApp)
    }

    /// Shows a link's tab if Frequency comes forward within 3 seconds of the link arriving.
    @MainActor
    final class LinkWaiter {
        private var observer: NSObjectProtocol?
        private var expiry: DispatchWorkItem?
        private var pending: [String] = []

        func show(_ id: String, then: @escaping (String) -> Void) {
            pending.append(id)
            expiry?.cancel()
            let stop = DispatchWorkItem { [weak self] in self?.clear() }
            expiry = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: stop)
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let last = self.pending.last else { return }
                    self.clear()
                    then(last)
                }
            }
        }

        private func clear() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            expiry?.cancel()
            expiry = nil
            pending = []
        }
    }

    private func showOpenedLink(_ id: String, fromExternalApp: Bool) {
        BrowserModel.shared.focus(id)
        if filter != .webPage(id) { nextTabSwitchVia = "link" }
        filter = .webPage(id)
        PageFocus.shared.request(.webPage(id))
        if fromExternalApp {
            MainWindow.show()
            AppLog.write("browser: opened a link from another app")
        } else {
            let mainVisible = NSApp.windows.contains {
                MainWindow.isMain($0) && $0.isVisible && !$0.isMiniaturized
            }
            if !mainVisible { MainWindow.show() }
            AppLog.write("browser: opened an in-app link directly without leaving Frequency")
        }
    }

    /// Opens a link clicked inside Frequency (email, chat, preview, etc.). When Frequency is the
    /// default browser, http(s) links open straight into a Frequency browser tab with zero blink.
    func openLink(_ url: URL) {
        switch BrowserSitePolicy.linkOpenTarget(scheme: url.scheme, isDefaultBrowser: BrowserDefault.isDefault) {
        case .inAppBrowser:
            openWebLink(url, fromExternalApp: false)
        case .externalWorkspace:
            NSWorkspace.shared.open(url)
        }
    }

    /// True when the active window (main window or a popped-out browser tab window) has a browser
    /// address bar that ⌘L can focus.
    func canFocusAddressBar(in window: NSWindow? = nil) -> Bool {
        let target = window ?? NSApp.keyWindow ?? NSApp.mainWindow
        let hasField = target.flatMap { Self.findAddressField(in: $0.contentView) } != nil
        let mainBrowserTab: Bool
        if let target, !MainWindow.isMain(target) {
            mainBrowserTab = false
        } else if case .webPage = filter {
            mainBrowserTab = true
        } else {
            mainBrowserTab = false
        }
        return WindowShortcuts.commandL(hasAddressBar: hasField || mainBrowserTab,
                                        locked: AppLock.shared.locked)
    }

    /// ⌘L: focus the search/address input field and select all text in the current browser tab.
    @discardableResult
    func focusAddressBar(in window: NSWindow? = nil) -> Bool {
        let target = window ?? NSApp.keyWindow ?? NSApp.mainWindow
        guard canFocusAddressBar(in: target) else { return false }
        if let target, let field = Self.findAddressField(in: target.contentView) {
            field.focusAndSelectAll()
        }
        if target == nil || MainWindow.isMain(target), case .webPage(let id) = filter {
            BrowserModel.shared.focusAddress(for: id)
        }
        AppLog.write("browser: ⌘L focused address bar")
        return true
    }

    private static func findAddressField(in view: NSView?) -> SelectAllTextField? {
        guard let view else { return nil }
        if let field = view as? SelectAllTextField,
           field.accessibilityIdentifier() == "frequency.addressBar" {
            return field
        }
        for subview in view.subviews {
            if let found = findAddressField(in: subview) { return found }
        }
        return nil
    }

    /// ⌘Y, and the clock button, open History as a real Frequency tab. Once open it stays until it
    /// is closed with ⌘W, like the YouTube and Stream tabs. Nothing about the visit is logged.
    func showBrowserHistory(fromShortcut: Bool = false) {
        if !historyTabOpen { historyTabOpen = true }
        if case .webPage(let id) = filter { historyProfile = BrowserModel.shared.profile(for: id) }
        if filter != .history { nextTabSwitchVia = fromShortcut ? "shortcut" : "click" }
        filter = .history
        AppLog.write("browser: \(fromShortcut ? "⌘Y opened" : "opened") the History tab")
    }

    /// Picking a visited page opens it in a new page tab; the History tab stays put with the list.
    func openHistoryPage(_ url: String) {
        // A page from a profile's history opens in that same profile.
        let id = BrowserModel.shared.newTab(address: url, profile2: historyProfile == BrowserProfile.profile2,
                                            profile3: historyProfile == BrowserProfile.profile3,
                                            profile4: historyProfile == BrowserProfile.profile4)
        guard !id.isEmpty else { return }
        BrowserModel.shared.focus(id)
        if filter != .webPage(id) { nextTabSwitchVia = "history" }
        filter = .webPage(id)
        PageFocus.shared.request(.webPage(id))
        AppLog.write("browser: History opened a visited page in a new tab")
    }

    func addPending(_ urls: [URL], chat: Int64) {
        var list = pendingFiles[chat] ?? []
        for u in urls where !list.contains(u) { list.append(u) }
        pendingFiles[chat] = list
    }

    func removePending(_ url: URL, chat: Int64) {
        pendingFiles[chat]?.removeAll { $0 == url }
        OutgoingFiles.discardCopy(url)
    }

    /// Shrink Video finished: the small copy takes the original's place in the message box. If the
    /// original was already sent or removed, nothing is added.
    func replacePending(_ urls: [URL], with small: URL, chat: Int64) -> Bool {
        guard let i = pendingFiles[chat]?.firstIndex(where: urls.contains) else {
            AppLog.write("shrink: the original had left the message box, so nothing was swapped")
            return false
        }
        pendingFiles[chat]?[i] = small
        AppLog.write("shrink: swapped the small video into the message box")
        return true
    }

    /// `surface` (overlay, composer, iphone, notification) and `editedInCard` only feed the AI reply record.
    func send(_ text: String, to chatID: Int64, replyTo: String? = nil, files: [URL] = [],
              surface: String = "frequency", editedInCard: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !files.isEmpty else { return }
        if !files.isEmpty {
            Task { await sendFiles(files, caption: trimmed, to: chatID, replyTo: replyTo, surface: surface, editedInCard: editedInCard) }
            return
        }
        var optimisticID: Int64?
        if chatID == selectedChatID {
            let tempID = nextOptimisticID
            nextOptimisticID -= 1
            optimisticID = tempID
            messages.append(MessageRow(
                id: tempID, chatID: chatID, remoteID: nil, senderName: "", isFromMe: true,
                ts: Int64(Date().timeIntervalSince1970 * 1000), kind: "text", body: trimmed,
                replyTo: replyTo, status: "sending", queuedUntil: 0, reactions: [], error: ""
            ))
        }
        Task {
            do {
                let res = try await sendTextResult(trimmed, to: chatID, replyTo: replyTo, surface: surface, editedInCard: editedInCard)
                if let tempID = optimisticID, chatID == selectedChatID {
                    if let realID = res.id {
                        if messages.contains(where: { $0.id == realID }) {
                            messages.removeAll { $0.id == tempID }
                        } else if let idx = messages.firstIndex(where: { $0.id == tempID }) {
                            let m = messages[idx]
                            let nextStatus = res.queuedUntil > 0 ? "queued" : m.status
                            messages[idx] = MessageRow(
                                id: realID, chatID: m.chatID, remoteID: m.remoteID, senderName: m.senderName,
                                isFromMe: m.isFromMe, ts: m.ts, kind: m.kind, body: m.body,
                                replyTo: m.replyTo, status: nextStatus, queuedUntil: res.queuedUntil,
                                reactions: m.reactions, error: m.error
                            )
                        }
                    } else {
                        messages.removeAll { $0.id == tempID }
                    }
                }
            } catch {
                if let tempID = optimisticID, chatID == selectedChatID { messages.removeAll { $0.id == tempID } }
                notice = error.localizedDescription
                returnedCaption[chatID] = trimmed // back in the message box, so nothing has to be typed again
            }
        }
    }

    /// Hands one text message to the engine and returns its id (its status then says whether it went
    /// out). Throws, and logs, when the engine didn't take it.
    @discardableResult
    func sendText(_ text: String, to chatID: Int64, replyTo: String? = nil, surface: String, editedInCard: Bool) async throws -> Int64? {
        try await sendTextResult(text, to: chatID, replyTo: replyTo, surface: surface, editedInCard: editedInCard).id
    }

    private func sendTextResult(_ text: String, to chatID: Int64, replyTo: String? = nil, surface: String, editedInCard: Bool) async throws -> (id: Int64?, queuedUntil: Int64) {
        var p: [String: Any] = ["chat_id": chatID, "text": text, "surface": surface, "edited_in_card": editedInCard]
        if let replyTo { p["reply_to"] = replyTo }
        do {
            let r = try await core.call("chat.send", p) as? [String: Any]
            StudioMode.shared.recordReplySent()
            let id = (r?["message_id"] as? NSNumber)?.int64Value
            let queuedUntil = (r?["queued_until"] as? NSNumber)?.int64Value ?? 0
            return (id, queuedUntil)
        } catch {
            AppLog.write("send: chat=\(chatID) from \(surface) wasn't taken: \(error.localizedDescription)")
            throw error
        }
    }

    /// Each file goes as its own message, in the order shown, with the caption on the first, like the
    /// phone apps. If one can't be sent, it and the ones after it come back to the message box.
    /// `onlyMe` makes the engine refuse unless nobody else is in the chat (background checks).
    @discardableResult
    func sendFiles(_ files: [URL], caption: String, to chatID: Int64, replyTo: String? = nil, surface: String,
                   editedInCard: Bool = false, onlyMe: Bool = false) async -> (ids: [Int64], error: String?) {
        let network: String
        if let cached = chatsByID[chatID]?.network {
            network = cached
        } else if let db {
            network = await db.read { $0.chat(chatID)?.network } ?? ""
        } else {
            network = ""
        }
        var ids: [Int64] = []
        for (i, f) in files.enumerated() {
            let slow = Task { // only said when it takes long enough to wonder
                try? await Task.sleep(for: .milliseconds(700))
                if !Task.isCancelled { preparingFile[chatID] = f.lastPathComponent }
            }
            let ready = await OutgoingFiles.prepare(f, network: network)
            defer { OutgoingFiles.cleanUp(ready) }
            var p: [String: Any] = ["chat_id": chatID, "text": i == 0 ? caption : "", "surface": surface, "edited_in_card": editedInCard,
                                    "files": [ready.url.path], "media": [ready.info]]
            if i == 0, let replyTo { p["reply_to"] = replyTo }
            if onlyMe { p["only_me"] = true }
            do {
                let r = try await core.call("chat.send", p) as? [String: Any]
                slow.cancel(); preparingFile[chatID] = nil
                if let id = (r?["message_id"] as? NSNumber)?.int64Value { ids.append(id) }
                StudioMode.shared.recordReplySent()
                OutgoingFiles.discardCopy(f)
            } catch {
                slow.cancel(); preparingFile[chatID] = nil
                let why = error.localizedDescription
                AppLog.write("send: a file on \(network) wasn't sent: \(why)")
                if !onlyMe {
                    notice = why
                    pendingFiles[chatID] = Array(files[i...]) + (pendingFiles[chatID] ?? []).filter { !files[i...].contains($0) }
                    if i == 0, !caption.isEmpty { returnedCaption[chatID] = caption }
                }
                return (ids, why)
            }
        }
        return (ids, nil)
    }

    /// Stop on a file that is still going up. The message disappears because nobody received it.
    func stopSending(_ messageID: Int64, failed: @escaping () -> Void = {}) {
        guard messageID > 0 else {
            failed()
            return
        }
        Task {
            do {
                try await core.call("message.cancel", ["message_id": messageID])
                AppLog.write("send: stopped message \(messageID) before it went out")
            } catch {
                AppLog.write("send: message \(messageID) couldn't be stopped: \(error.localizedDescription)")
                notice = error.localizedDescription
                failed()
            }
        }
    }

    func jumpToNextUnread() {
        guard let db else {
            notice = "All caught up"
            return
        }
        let currentChatID = selectedChatID
        let workOnly = workMode
        Task { @MainActor [weak self] in
            let candidates = await db.read { $0.unreadCandidates() }
            guard let self else { return }
            guard let target = StudioBlitzLogic.nextUnread(from: candidates, currentChatID: currentChatID, workMode: workOnly) else {
                self.notice = "All caught up"
                return
            }
            let nextFilter: InboxFilter
            if self.tabsMode {
                nextFilter = target.kind == "mail_thread" ? .mail : .network(target.network)
            } else {
                nextFilter = target.kind == "mail_thread" ? .mail : (self.workMode ? .work : .all)
            }
            if self.filter != nextFilter {
                self.nextTabSwitchVia = "blitz"
                self.filter = nextFilter
            }
            self.selectedChatID = target.id
            UsageTelemetry.shared.noteAction("blitz_jump", detail: target.network)
            AppLog.write("studio: jumped to next unread \(target.network)")
        }
    }

    func allUnreadSummary() -> [(key: String, label: String, network: String, count: Int, filter: InboxFilter)] {
        var out: [(key: String, label: String, network: String, count: Int, filter: InboxFilter)] = []
        var byNet: [String: Int] = [:]
        var mailCount = 0
        for a in accounts where a.enabled {
            if workMode && a.space != "work" { continue }
            let count = unreadByAccount[a.id] ?? 0
            guard count > 0 else { continue }
            if a.network == "gmail" || a.network == "imap" {
                mailCount += count
            } else {
                byNet[a.network, default: 0] += count
            }
        }
        for n in Networks.all where n != "gmail" && n != "imap" {
            if let c = byNet[n], c > 0 {
                out.append((key: "net:\(n)", label: Networks.name(n), network: n, count: c, filter: .network(n)))
            }
        }
        if mailCount > 0 {
            out.append((key: "mail", label: "Mail", network: "gmail", count: mailCount, filter: .mail))
        }
        for p in InstagramProfiles.shared.profiles {
            if workMode && p.space != "work" { continue }
            let count = InstagramProfiles.shared.unread[p.id] ?? 0
            if count > 0 {
                out.append((key: "ig:\(p.id.uuidString)", label: p.name, network: p.site, count: count, filter: .instagram(p.id)))
            }
        }
        return out
    }

    func sendNow(_ messageID: Int64) {
        guard messageID > 0 else { return }
        Task { try? await core.call("message.sendNow", ["message_id": messageID]) }
    }

    func react(_ messageID: Int64, _ emoji: String) {
        guard messageID > 0 else { return }
        Task {
            do { try await core.call("message.react", ["message_id": messageID, "emoji": emoji]) } catch { notice = error.localizedDescription }
        }
    }

    func editMessage(_ messageID: Int64, _ text: String) {
        guard messageID > 0 else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Task {
            do { try await core.call("message.edit", ["message_id": messageID, "text": t]) } catch { notice = error.localizedDescription }
        }
    }

    func unsendMessage(_ messageID: Int64) {
        guard messageID > 0 else { return }
        Task {
            do { try await core.call("message.unsend", ["message_id": messageID]) } catch { notice = error.localizedDescription }
        }
    }

    /// Puts a message that failed back in the queue. If even that can't be done, say so.
    func retryMessage(_ messageID: Int64) {
        guard messageID > 0 else { return }
        Task {
            do { try await core.call("message.retry", ["message_id": messageID]) }
            catch {
                AppLog.write("send: try again failed: \(error.localizedDescription)")
                notice = "Couldn't try again: " + error.localizedDescription
            }
        }
    }

    func cancelQueued(_ messageID: Int64) { stopSending(messageID) }

    func setFlags(_ chatID: Int64, _ flags: [String: Any]) {
        Task { try? await core.call("chat.setFlags", ["chat_id": chatID, "flags": flags]) }
    }

    func saveDraft(_ chatID: Int64, _ text: String) {
        setFlags(chatID, ["draft": text])
    }

    func setAccountSpace(_ id: Int64, _ space: String) {
        Task {
            try? await core.call("accounts.setSpace", ["account_id": id, "space": space])
            reloadAccounts(reloadChatsAfter: true)
        }
    }

    func setAccountEnabled(_ id: Int64, _ on: Bool) {
        Task {
            try? await core.call("accounts.setEnabled", ["account_id": id, "enabled": on])
            reloadAccounts(reloadChatsAfter: true)
        }
    }

    /// True when the tab bar is already showing this network's problem, so the empty state doesn't repeat it.
    func tabBarShowsProblem(for network: String) -> Bool {
        guard case .network(let n) = filter else { return false }
        return n == network
    }

    /// Check accounts for new messages right now (reconnecting any that are stuck).
    func refreshAccounts(_ ids: [Int64]) {
        guard !ids.isEmpty else { return }
        Task {
            for id in ids { try? await core.call("accounts.refresh", ["account_id": id]) }
            reloadAccounts(reloadChatsAfter: true)
        }
    }

    /// Top-bar state. Every button stays in the same place; only its enabled look changes.
    var canGoBackToMessages: Bool {
        // WeChat is one page that always shows its messages.
        if case .instagram(let id) = filter { return InstagramProfiles.shared.profiles.first { $0.id == id }?.isWeChat != true }
        return false
    }

    func backToMessages() {
        guard case .instagram(let id) = filter,
              let profile = InstagramProfiles.shared.profiles.first(where: { $0.id == id }) else {
            notice = "There is no messages page to go back to."
            return
        }
        guard InstagramProfiles.shared.canWake(profile) else {
            notice = InstagramProfiles.shared.blockReason(for: profile)
            AppLog.write("toolbar: back to messages blocked")
            return
        }
        if profile.usesDedicatedTunnel && !InstagramProfiles.shared.isLive(id) {
            InstagramProfiles.shared.wake(id, userInitiated: true)
            return
        }
        let web = InstagramProfiles.shared.webView(for: id)
        if profile.usesDedicatedTunnel {
            InstagramProfiles.shared.loadChecked(id, web, profile.home)
        } else {
            web.load(URLRequest(url: profile.home))
        }
        AppLog.write("toolbar: back to messages")
    }

    var canSleepCurrentPage: Bool {
        switch filter {
        case .webPage, .youtube, .instagram: return true
        default: return false
        }
    }

    /// True when the current page is asleep, so the toolbar can show a wake symbol instead.
    var currentPageIsAsleep: Bool {
        switch filter {
        case .instagram(let id): return !InstagramProfiles.shared.isLive(id)
        case .webPage(let id):
            guard let tab = BrowserModel.shared.tabs.first(where: { $0.id == id }), !tab.address.isEmpty else { return false }
            return BrowserModel.shared.view(for: id) == nil
        case .youtube: return YouTubeBrowser.shared.view == nil
        default: return false
        }
    }

    /// Sleep frees the page's memory; wake opens the same page again. No other tab is touched.
    func sleepWakeCurrentPage() {
        switch filter {
        case .instagram(let id):
            if InstagramProfiles.shared.isLive(id) {
                InstagramProfiles.shared.sleep(id, userRequested: true)
                AppLog.write("toolbar: put the current profile to sleep")
            } else if let profile = InstagramProfiles.shared.profiles.first(where: { $0.id == id }),
                      InstagramProfiles.shared.canWake(profile) {
                InstagramProfiles.shared.wake(id, userInitiated: true)
                AppLog.write("toolbar: woke the current profile")
            } else if let profile = InstagramProfiles.shared.profiles.first(where: { $0.id == id }) {
                notice = InstagramProfiles.shared.blockReason(for: profile)
            } else {
                notice = "Turn on your VPN to open this page."
            }
        case .webPage(let id):
            if BrowserModel.shared.view(for: id) != nil {
                BrowserModel.shared.unloadNow(id)
                AppLog.write("toolbar: put the current page to sleep")
            } else {
                BrowserModel.shared.reload(id)
                AppLog.write("toolbar: woke the current page")
            }
        case .youtube:
            if YouTubeBrowser.shared.view != nil {
                YouTubeBrowser.shared.unloadNow()
                notice = "YouTube's page is closed. Its sign-in is kept."
            } else {
                YouTubeBrowser.shared.reload()
                AppLog.write("toolbar: woke YouTube")
            }
        default:
            notice = "This tab has no page to sleep."
        }
    }

    var canArchiveSelectedChat: Bool { selectedChat != nil }
    var canMarkSelectedChatUnread: Bool { selectedChat?.kind == "mail_thread" }
    var canChangeSelectedChatSpace: Bool { selectedChat != nil }

    func archiveSelectedChat() {
        guard let chat = selectedChat else { return }
        setFlags(chat.id, ["archived": !chat.archived])
        selectedChatID = nil
        AppLog.write("toolbar: archived a chat")
    }

    func markSelectedChatUnread() {
        guard let chat = selectedChat else { return }
        setFlags(chat.id, ["marked_unread": true])
        selectedChatID = nil
        AppLog.write("toolbar: marked an email unread")
    }

    func toggleSelectedChatSpace() {
        guard let chat = selectedChat else { return }
        setFlags(chat.id, ["space_override": chat.space == "work" ? "personal" : "work"])
        AppLog.write("toolbar: changed a chat's space")
    }

    /// The page under the current tab. A sleeping page still has a saved size even though it has no
    /// live web view; the size is applied when the page wakes.
    private func currentWebTarget() -> (key: String, view: WKWebView?)? {
        switch filter {
        case .webPage(let id):
            return ("browser:" + id, BrowserModel.shared.view(for: id))
        case .instagram(let id):
            return ("ig:" + id.uuidString, InstagramProfiles.shared.webViews[id])
        case .youtube:
            return ("youtube", YouTubeBrowser.shared.view)
        default:
            return nil
        }
    }

    /// ⌘= / ⌘− / ⌘0 change the text and layout of the page you're looking at, like a browser.
    func pageTextZoom(_ direction: Int) {
        guard let target = currentWebTarget() else {
            notice = "Open a web page first, then use ⌘= or ⌘− to change its text size."
            AppLog.write("zoom: page keys did nothing (no page is open)")
            return
        }
        guard let factor = WebZoom.stepText(direction, for: target.key) else { return }
        target.view?.pageZoom = factor
        let key = direction == 0 ? "⌘0" : (direction > 0 ? "⌘=" : "⌘−")
        AppLog.write("zoom: \(key) made page text \(Int((factor * 100).rounded()))%")
    }

    /// ⌘⇧= / ⌘⇧− change only the words on tabs. Tab width stays at whatever the person chose.
    func tabTextZoom(_ direction: Int) {
        if direction == 0 { tabTextScale = 1 }
        else {
            let steps = Self.zoomSteps
            let i = steps.firstIndex { $0 >= tabTextScale - 0.001 } ?? 2
            tabTextScale = steps[Swift.max(0, Swift.min(steps.count - 1, i + direction))]
        }
        AppLog.write("tabs: ⌘⇧\(direction > 0 ? "=" : (direction < 0 ? "−" : "0")) made tab text \(Int((tabTextScale * 100).rounded()))%")
    }

    /// ⌘R only has a target on a real page. Chats and email keep their own reply/search shortcuts.
    var canReloadCurrentPage: Bool {
        switch filter {
        case .webPage, .youtube, .instagram: return true
        default: return false
        }
    }

    /// ⌘R: reload only the page you're looking at. Never checks accounts and never wakes other tabs.
    func reloadCurrentPage() {
        switch filter {
        case .webPage(let id):
            BrowserModel.shared.reload(id)
            AppLog.write("refresh: ⌘R reloaded the current browser page")
        case .youtube:
            YouTubeBrowser.shared.reload()
            AppLog.write("refresh: ⌘R reloaded YouTube")
        case .instagram(let id):
            InstagramProfiles.shared.reload(id)
            AppLog.write("refresh: ⌘R reloaded the current account page")
        default:
            AppLog.write("refresh: ⌘R did nothing (this tab has no page)")
        }
    }

    /// Refresh (⌥⌘R): the open web profile reloads; otherwise the accounts behind what you're looking at.
    func refreshCurrent() {
        switch filter {
        case .instagram(let id):
            if InstagramProfiles.shared.isLive(id) { InstagramProfiles.shared.reload(id) }
            return
        case .webPage(let id):
            BrowserModel.shared.reload(id)
            return
        case .youtube:
            YouTubeBrowser.shared.reload()
            return
        case .stream:
            return
        case .network(let n):
            refreshAccounts(accounts.filter { $0.network == n && $0.enabled }.map(\.id))
        case .account(let id):
            refreshAccounts([id])
        default:
            if let c = selectedChat { refreshAccounts([c.accountID]) }
            else { refreshAccounts(accounts.filter(\.enabled).map(\.id)) }
        }
        notice = "Checking for new messages…"
    }

    func stop() {
        searchTask?.cancel()
        searchTask = nil
        chatsChangedTask?.cancel()
        chatsChangedTask = nil
        pendingChangedChatIDs.removeAll()
        pendingChatsChangedFlag = false
        ComposerWindow.shared.persistOpenDrafts()
        core.stop()
    }

    func requestAvatar(_ chatID: Int64) {
        guard !avatarRequested.contains(chatID) else { return }
        if avatarOrder.count >= 1000 {
            let evictCount = avatarOrder.count - 999
            for oldID in avatarOrder.prefix(evictCount) {
                avatarRequested.remove(oldID)
            }
            avatarOrder.removeFirst(evictCount)
        }
        avatarOrder.append(chatID)
        avatarRequested.insert(chatID)
        Task { _ = try? await core.call("chat.avatar", ["chat_id": chatID]) }
    }

    func requestPreview(_ url: String) {
        guard previews.index(forKey: url) == nil else { return }
        if previewOrder.count >= 300 {
            let evictCount = previewOrder.count - 299
            for oldURL in previewOrder.prefix(evictCount) {
                previews.removeValue(forKey: oldURL)
            }
            previewOrder.removeFirst(evictCount)
        }
        previewOrder.append(url)
        previews[url] = .some(nil)
        Task {
            guard let r = try? await core.call("link.preview", ["url": url]) as? [String: Any] else { return }
            let d = LinkPreviewData(url: url, title: r["title"] as? String ?? "", description: r["description"] as? String ?? "",
                                    site: r["site"] as? String ?? "", imagePath: r["image_path"] as? String ?? "")
            if (!d.title.isEmpty || !d.imagePath.isEmpty), previews.index(forKey: url) != nil {
                previews[url] = .some(d)
            }
        }
    }

    nonisolated static func probeFullDiskAccess() -> Bool {
        let dir = NSHomeDirectory() + "/Library/Messages"
        return (try? FileManager.default.contentsOfDirectory(atPath: dir)) != nil
    }

    /// Full Disk Access only takes effect after a relaunch.
    func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? p.run()
        NSApp.terminate(nil)
    }
}
