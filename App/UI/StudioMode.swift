import Foundation
import Observation
import SwiftUI

/// Studio Mode: transforms Frequency into a unified, fluid Apple-grade workspace with zero constant RAM cost.
@MainActor
@Observable
final class StudioMode {
    static let shared = StudioMode()

    private static let chromeKey = "studio.chrome"
    private static let nowPlayingKey = "studio.nowPlaying"
    private static let splitKey = "studio.splitView"
    private static let blitzKey = "studio.unreadBlitz"
    private static let missionKey = "studio.missionControl"
    private static let paletteKey = "studio.palette"
    private static let momentumKey = "studio.momentum"
    private static let snippetsKey = "studio.chatSnippets"
    private static let momentumDayKey = "studio.momentum.day"
    private static let momentumCountKey = "studio.momentum.count"

    /// Studio is the only look Frequency has: there is no Classic mode to switch back to.
    /// The setter is kept (and ignored) so older callers and bindings still compile; each part of
    /// Studio is still switched on and off by its own setting below.
    var on: Bool {
        get { true }
        set {
            guard !newValue else { return }
            AppLog.write("studio mode: asked to turn off, ignored (Studio is always on)")
        }
    }

    var unifiedChrome: Bool {
        didSet { UserDefaults.standard.set(unifiedChrome, forKey: Self.chromeKey) }
    }
    var nowPlayingPill: Bool {
        didSet { UserDefaults.standard.set(nowPlayingPill, forKey: Self.nowPlayingKey) }
    }
    var splitViewEnabled: Bool {
        didSet {
            UserDefaults.standard.set(splitViewEnabled, forKey: Self.splitKey)
            if !splitViewEnabled { closeSplit() }
        }
    }
    var unreadBlitz: Bool {
        didSet { UserDefaults.standard.set(unreadBlitz, forKey: Self.blitzKey) }
    }
    var missionControl: Bool {
        didSet { UserDefaults.standard.set(missionControl, forKey: Self.missionKey) }
    }
    var universalPalette: Bool {
        didSet { UserDefaults.standard.set(universalPalette, forKey: Self.paletteKey) }
    }
    var replyMomentum: Bool {
        didSet { UserDefaults.standard.set(replyMomentum, forKey: Self.momentumKey) }
    }

    var isActive: Bool { on }
    var showChrome: Bool { on && unifiedChrome }
    var showNowPlaying: Bool { on && nowPlayingPill }
    var allowSplit: Bool { on && splitViewEnabled }
    var showBlitz: Bool { on && unreadBlitz }
    var showMissionControl: Bool { on && missionControl }
    var showUniversalPalette: Bool { on && universalPalette }
    var showMomentum: Bool { on && replyMomentum }

    // Ephemeral runtime state
    var activeSpace: StudioSpace = .all
    var chatFilter: ChatListFilter = .all
    var splitFilter: InboxFilter?
    var splitPrimaryListExpanded = false
    @ObservationIgnored var lastMediaFilter: InboxFilter?
    /// Most recently opened tabs (newest first), used so Split View auto-opens the last 2 tabs.
    @ObservationIgnored private(set) var recentFilters: [InboxFilter] = []

    /// True when this tab is drawn right now: the main pane, or the other side of an open Split View.
    /// Read-only, so it is safe to call from a view's `body`.
    func isVisibleOnScreen(_ filter: InboxFilter) -> Bool {
        if AppModel.shared.filter == filter { return true }
        guard allowSplit, let split = splitFilter, split == filter else { return false }
        // StudioSplitWorkspace falls back to one pane when both sides would match.
        return split != AppModel.shared.filter
    }

    var snippetsRaw: String {
        didSet { UserDefaults.standard.set(snippetsRaw, forKey: Self.snippetsKey) }
    }

    var snippets: [String] {
        StudioSnippetLogic.parse(snippetsRaw)
    }

    private(set) var repliesToday: Int = 0

    private init() {
        let d = UserDefaults.standard
        unifiedChrome = d.object(forKey: Self.chromeKey) as? Bool ?? true
        nowPlayingPill = d.object(forKey: Self.nowPlayingKey) as? Bool ?? true
        splitViewEnabled = d.object(forKey: Self.splitKey) as? Bool ?? true
        unreadBlitz = d.object(forKey: Self.blitzKey) as? Bool ?? true
        missionControl = d.object(forKey: Self.missionKey) as? Bool ?? true
        universalPalette = d.object(forKey: Self.paletteKey) as? Bool ?? true
        replyMomentum = d.object(forKey: Self.momentumKey) as? Bool ?? true
        snippetsRaw = d.string(forKey: Self.snippetsKey) ?? StudioSnippetLogic.defaultRaw
        let state = StudioMomentumLogic.updatedCount(
            storedDay: d.string(forKey: Self.momentumDayKey) ?? "",
            storedCount: d.integer(forKey: Self.momentumCountKey),
            now: Date(),
            delta: 0
        )
        repliesToday = state.count
        if d.string(forKey: Self.momentumDayKey) != state.day {
            d.set(state.day, forKey: Self.momentumDayKey)
            d.set(state.count, forKey: Self.momentumCountKey)
        }
    }

    func addSnippet(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var current = snippets
        guard !current.contains(trimmed) else { return }
        current.append(trimmed)
        snippetsRaw = current.joined(separator: "\n")
    }

    func removeSnippet(_ text: String) {
        let updated = snippets.filter { $0 != text }
        snippetsRaw = updated.joined(separator: "\n")
    }

    func recordReplySent() {
        let d = UserDefaults.standard
        let next = StudioMomentumLogic.updatedCount(
            storedDay: d.string(forKey: Self.momentumDayKey) ?? "",
            storedCount: d.integer(forKey: Self.momentumCountKey),
            now: Date(),
            delta: 1
        )
        d.set(next.day, forKey: Self.momentumDayKey)
        d.set(next.count, forKey: Self.momentumCountKey)
        repliesToday = next.count
    }

    func recordVisit(_ filter: InboxFilter) {
        recentFilters.removeAll { $0 == filter }
        recentFilters.insert(filter, at: 0)
        if recentFilters.count > 20 { recentFilters.removeLast(recentFilters.count - 20) }
    }

    private func isAlive(_ filter: InboxFilter) -> Bool {
        switch filter {
        case .webPage(let id): return BrowserModel.shared.tabs.contains { $0.id == id }
        case .instagram(let id): return InstagramProfiles.shared.profiles.contains { $0.id == id }
        case .youtube: return AppModel.shared.youtubeTabOpen
        case .history: return AppModel.shared.historyTabOpen
        case .imageStudio: return AppModel.shared.imageStudioTabOpen
        default: return true
        }
    }

    /// Opens Split View with chat/messaging tabs on the left and browser/media tabs on the right.
    private func applyOrderedSplit(first: InboxFilter, second: InboxFilter, via: String) {
        let firstKey = Self.filterKey(first)
        let secondKey = Self.filterKey(second)
        let ordered = StudioSplitLogic.orderedSides(first: firstKey, second: secondKey)
        let left = ordered.left == firstKey ? first : second
        let right = ordered.right == secondKey ? second : first
        let model = AppModel.shared
        if model.filter != left {
            splitFilter = nil
            model.filter = left
        }
        setSplit(right, primary: left, via: via)
    }

    /// `via` says where the request came from (menu, tab_menu, now_playing, toolbar…) for local usage stats.
    func openSplit(_ target: InboxFilter, via: String = "menu") {
        guard allowSplit else { return }
        let model = AppModel.shared
        var secondary = target
        if target == model.filter {
            // Pick a clean companion so primary & secondary are never identical.
            guard let companion = bestCompanion(for: model.filter) else {
                model.notice = "Open another tab or chat first to view side-by-side."
                AppLog.write("studio: split not opened, nothing else to show beside this tab")
                return
            }
            secondary = companion
        }
        applyOrderedSplit(first: model.filter, second: secondary, via: via)
    }

    func closeSplit() {
        splitPrimaryListExpanded = false
        guard splitFilter != nil else { return }
        splitFilter = nil
        AppLog.write("studio: split closed")
        UsageTelemetry.shared.noteSplitClosed()
    }

    func swapSplitSides() {
        guard let currentSplit = splitFilter else { return }
        let model = AppModel.shared
        let oldPrimary = model.filter
        guard currentSplit != oldPrimary else {
            closeSplit()
            return
        }
        // Clear splitFilter first so setting model.filter doesn't clear it during reconciliation.
        splitFilter = nil
        model.filter = currentSplit
        splitFilter = oldPrimary
        AppLog.write("studio: swapped split sides")
        UsageTelemetry.shared.noteSplitSwapped()
    }

    /// Opens the last 2 opened tabs automatically in Split View (preferring chat on the left and
    /// browser/media on the right), or falls back to the best companion if only one tab was visited.
    func toggleSmartSplit(primary: InboxFilter, via: String = "toggle") {
        guard allowSplit else { return }
        if splitFilter != nil {
            closeSplit()
            return
        }
        let liveRecent = recentFilters.filter { $0 != primary && isAlive($0) }
        if let lastOpened = liveRecent.first {
            applyOrderedSplit(first: primary, second: lastOpened, via: via)
            return
        }
        guard let companion = bestCompanion(for: primary), companion != primary else {
            AppModel.shared.notice = "Open another tab or chat first to view side-by-side."
            AppLog.write("studio: split not opened, nothing else to show beside this tab")
            return
        }
        applyOrderedSplit(first: primary, second: companion, via: via)
    }

    /// One place that opens (or re-targets) Split View, so the log and the usage stats always match.
    private func setSplit(_ secondary: InboxFilter, primary: InboxFilter, via: String) {
        let previous = splitFilter
        guard previous != secondary else { return }
        // Changing what is on the other side ends one split session and starts the next.
        if previous != nil { UsageTelemetry.shared.noteSplitClosed() }
        splitFilter = secondary
        AppLog.write(previous == nil ? "studio: split opened" : "studio: split side changed")
        UsageTelemetry.shared.noteSplitOpened(primary: primary.telemetryKind,
                                              secondary: secondary.telemetryKind,
                                              via: via)
    }

    /// Never allow both primary and secondary panes to show the same filter (prevents duplicate WKWebView mount).
    func reconcilePrimaryChange(_ newPrimary: InboxFilter) {
        guard let currentSplit = splitFilter else { return }
        guard currentSplit == newPrimary else {
            UsageTelemetry.shared.noteSplitPrimaryChanged(
                primary: newPrimary.telemetryKind,
                secondary: currentSplit.telemetryKind
            )
            return
        }
        let candidates = fallbackFilters(excluding: newPrimary)
        let primaryID = Self.filterKey(newPrimary)
        let splitID = Self.filterKey(currentSplit)
        let fallbackMap = Dictionary(candidates.map { (Self.filterKey($0), $0) }, uniquingKeysWith: { a, _ in a })
        if let resolved = StudioSplitLogic.resolvedSecondary(
            primary: primaryID,
            requestedSecondary: splitID,
            fallbackCandidates: candidates.map(Self.filterKey)
        ), let mapped = fallbackMap[resolved] {
            setSplit(mapped, primary: newPrimary, via: "primary_switch")
        } else {
            closeSplit()
        }
    }

    private func bestCompanion(for primary: InboxFilter) -> InboxFilter? {
        if primary.isFullPane {
            let model = AppModel.shared
            if let top = model.allUnreadSummary().first(where: { $0.filter != primary }) { return top.filter }
            if let firstAcct = model.accounts.first(where: { $0.enabled && $0.network != "gmail" && $0.network != "imap" }) {
                let net = InboxFilter.network(firstAcct.network)
                if net != primary { return net }
            }
            if !model.tabsMode, primary != .all { return .all }
            if primary != .mail { return .mail }
            return nil
        }
        if let media = StudioMediaController.activeMedia(currentFilter: primary), media.filter != primary {
            return media.filter
        }
        if let activeID = BrowserModel.shared.activeID, primary != .webPage(activeID) {
            return .webPage(activeID)
        }
        if let firstPage = BrowserModel.shared.tabs.first(where: { .webPage($0.id) != primary }) {
            return .webPage(firstPage.id)
        }
        if primary != .youtube, AppModel.shared.youtubeTabOpen {
            return .youtube
        }
        if primary != .mail {
            return .mail
        }
        return nil
    }

    private func fallbackFilters(excluding primary: InboxFilter) -> [InboxFilter] {
        var list: [InboxFilter] = []
        let model = AppModel.shared
        for item in model.allUnreadSummary() where item.filter != primary {
            list.append(item.filter)
        }
        if let activeID = BrowserModel.shared.activeID, .webPage(activeID) != primary {
            list.append(.webPage(activeID))
        }
        for page in BrowserModel.shared.tabs where .webPage(page.id) != primary {
            list.append(.webPage(page.id))
        }
        for tab in model.tabs where tab.filter != primary {
            list.append(tab.filter)
        }
        if primary != .mail { list.append(.mail) }
        if primary != .all { list.append(.all) }
        return list
    }

    static func filterKey(_ filter: InboxFilter) -> String {
        switch filter {
        case .all: return "all"
        case .work: return "work"
        case .personal: return "personal"
        case .archive: return "archive"
        case .lowPriority: return "low"
        case .mail: return "mail"
        case .network(let n): return "net:\(n)"
        case .account(let id): return "acct:\(id)"
        case .instagram(let id): return "ig:\(id.uuidString)"
        case .webPage(let id): return "web:\(id)"
        case .youtube: return "youtube"
        case .stream: return "stream"
        case .history: return "history"
        case .imageStudio: return "imagestudio"
        case .mailbox(let id, let f): return "mailbox:\(id.map(String.init) ?? "all"):\(f)"
        }
    }

    static func filter(fromKey key: String) -> InboxFilter? {
        switch key {
        case "all": return .all
        case "work": return .work
        case "personal": return .personal
        case "archive": return .archive
        case "low": return .lowPriority
        case "mail": return .mail
        case "youtube": return .youtube
        case "stream": return .stream
        case "history": return .history
        case "imagestudio": return .imageStudio
        default:
            if key.hasPrefix("net:") { return .network(String(key.dropFirst(4))) }
            if key.hasPrefix("acct:"), let id = Int64(key.dropFirst(5)) { return .account(id) }
            if key.hasPrefix("ig:"), let id = UUID(uuidString: String(key.dropFirst(3))) { return .instagram(id) }
            if key.hasPrefix("web:") { return .webPage(String(key.dropFirst(4))) }
            if key.hasPrefix("mailbox:") {
                let parts = key.split(separator: ":", maxSplits: 2).map(String.init)
                if parts.count == 3 {
                    return .mailbox(parts[1] == "all" ? nil : Int64(parts[1]), parts[2])
                }
            }
            return nil
        }
    }
}

extension InboxFilter {
    /// Privacy-safe label for local usage stats: the kind of tab, never a page path, chat name or
    /// message. Web pages give the bare host only (via `TelemetryPrivacy.hostOnly`).
    @MainActor
    var telemetryKind: String {
        switch self {
        case .all: return "all"
        case .work: return "work"
        case .personal: return "personal"
        case .archive: return "archive"
        case .lowPriority: return "low"
        case .mail: return "mail"
        case .network(let n): return "net:\(n)"
        case .account(let id): return "acct:\(id)"
        case .instagram(let id):
            let site = InstagramProfiles.shared.profiles.first { $0.id == id }?.site ?? "instagram"
            return "ig:\(site)"
        case .webPage(let id):
            let address = BrowserModel.shared.tabs.first { $0.id == id }?.address ?? ""
            let host = TelemetryPrivacy.hostOnly(address)
            return "web:\(host.isEmpty ? "blank" : host)"
        case .youtube: return "youtube"
        case .stream: return "stream"
        case .history: return "history"
        case .imageStudio: return "imagestudio"
        case .mailbox(_, let folder): return "mailbox:\(folder)"
        }
    }
}

struct StudioMediaInfo: Equatable {
    let filter: InboxFilter
    let title: String
    let subtitle: String
    let isPlaying: Bool
    let isYouTube: Bool
    let toggle: @MainActor () -> Void
    let seekBack: @MainActor () -> Void
    let seekForward: @MainActor () -> Void
    let mute: @MainActor () -> Void

    static func == (lhs: StudioMediaInfo, rhs: StudioMediaInfo) -> Bool {
        lhs.filter == rhs.filter
            && lhs.title == rhs.title
            && lhs.isPlaying == rhs.isPlaying
            && lhs.isYouTube == rhs.isYouTube
    }
}

@MainActor
enum StudioMediaController {
    /// Inspects already-loaded YouTube and browser tabs (zero polling, zero extra views, strictly read-only).
    static func activeMedia(currentFilter: InboxFilter) -> StudioMediaInfo? {
        let yt = YouTubeBrowser.shared
        if !yt.closed && yt.view != nil && yt.audioPlaying {
            return infoForSharedYouTube(playing: true)
        }
        for (tabID, player) in YouTubeBrowser.activeExtraPlayers where player.view != nil && player.audioPlaying {
            let tab = BrowserModel.shared.tabs.first { $0.id == tabID }
            return infoForExtraYouTube(tabID: tabID, tab: tab, player: player, playing: true)
        }
        for tab in BrowserModel.shared.tabs where BrowserModel.shared.audioPlaying[tab.id] == true && !tab.unloaded {
            return infoForBrowserTab(tab, playing: true)
        }
        // Fallback to the last active media tab if its view is still alive so Play/Pause can resume.
        if let last = StudioMode.shared.lastMediaFilter {
            switch last {
            case .youtube:
                if !yt.closed && yt.view != nil {
                    return infoForSharedYouTube(playing: yt.audioPlaying)
                }
            case .webPage(let tabID):
                if let player = YouTubeBrowser.existing(tabID), player.view != nil {
                    let tab = BrowserModel.shared.tabs.first { $0.id == tabID }
                    return infoForExtraYouTube(tabID: tabID, tab: tab, player: player, playing: player.audioPlaying)
                }
                if let tab = BrowserModel.shared.tabs.first(where: { $0.id == tabID }),
                   BrowserModel.shared.view(for: tabID) != nil, !tab.unloaded {
                    return infoForBrowserTab(tab, playing: BrowserModel.shared.audioPlaying[tabID] == true)
                }
            default:
                break
            }
        }
        return nil
    }

    private static func infoForSharedYouTube(playing: Bool) -> StudioMediaInfo {
        let yt = YouTubeBrowser.shared
        let rawTitle = yt.title.replacingOccurrences(of: " - YouTube", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return StudioMediaInfo(
            filter: .youtube,
            title: rawTitle.isEmpty ? "YouTube" : rawTitle,
            subtitle: "YouTube",
            isPlaying: playing,
            isYouTube: true,
            toggle: { yt.togglePlayPause() },
            seekBack: { yt.seek(by: -10) },
            seekForward: { yt.seek(by: 10) },
            mute: { yt.muteAudio() }
        )
    }

    private static func infoForExtraYouTube(tabID: String, tab: BrowserTab?, player: YouTubeBrowser, playing: Bool) -> StudioMediaInfo {
        let raw = (player.title.isEmpty ? (tab?.title ?? "YouTube") : player.title)
            .replacingOccurrences(of: " - YouTube", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return StudioMediaInfo(
            filter: .webPage(tabID),
            title: raw.isEmpty ? "YouTube" : raw,
            subtitle: tab?.profile2 == true ? "Profile 2 YouTube" : "YouTube",
            isPlaying: playing,
            isYouTube: true,
            toggle: { player.togglePlayPause() },
            seekBack: { player.seek(by: -10) },
            seekForward: { player.seek(by: 10) },
            mute: { player.muteAudio() }
        )
    }

    private static func infoForBrowserTab(_ tab: BrowserTab, playing: Bool) -> StudioMediaInfo {
        let browser = BrowserModel.shared
        let raw = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = BrowserModel.faviconHost(for: tab.address) ?? "Browser"
        return StudioMediaInfo(
            filter: .webPage(tab.id),
            title: raw.isEmpty ? host : raw,
            subtitle: host,
            isPlaying: playing,
            isYouTube: BrowserSitePolicy.isLeanTube(tab.address),
            toggle: { browser.togglePlayPause(tab.id) },
            seekBack: { browser.seek(tab.id, by: -10) },
            seekForward: { browser.seek(tab.id, by: 10) },
            mute: { browser.muteAudio(tab.id) }
        )
    }
}
