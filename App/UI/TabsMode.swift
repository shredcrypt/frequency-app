import SwiftUI
import UniformTypeIdentifiers

/// One tab in Tabs mode: a chat app (all its accounts), a browser/profile, or a full-pane app.
struct AppTab: Identifiable, Hashable {
    let id: String
    let filter: InboxFilter
    let title: String
    let network: String
}

/// Which top-strip tab is being dragged. The sidebar reads this directly: the pasteboard was not
/// readable while the drag was over the sidebar, so drop targets never saw a tab to accept.
enum TabDragState {
    static var topTabID: String?
}

/// Memoized snapshot of derived tab lists so repeated accesses per SwiftUI frame are O(1)
/// while still reading every `@Observable` input to preserve exact SwiftUI reactivity.
struct TabDerivedSnapshot {
    struct Key: Equatable {
        struct BrowserEntry: Equatable {
            let id: String
            let title: String
            let address: String
            let leanTube: Bool
        }
        struct IGEntry: Equatable {
            let id: UUID
            let name: String
            let site: String
        }
        let enabledNetworks: [String]
        let igProfiles: [IGEntry]
        let browserTabs: [BrowserEntry]
        let historyTabOpen: Bool
        let imageStudioTabOpen: Bool
        let youtubeTabOpen: Bool
        let tabOrderRaw: String
        let sidebarTabIDs: [String]
        let sidebarUsable: Bool
    }

    let key: Key
    let allTabs: [AppTab]
    let topTabs: [AppTab]
    let sidebarTabs: [AppTab]
    let placement: TabPlacement
    let hidesTopBar: Bool
}

extension AppModel {
    private func derivedTabSnapshot() -> TabDerivedSnapshot {
        // Read all observed inputs up front so SwiftUI tracks every dependency even on cache hit.
        var enabledSet = Set<String>()
        for a in accounts where a.enabled && a.network != "gmail" && a.network != "imap" {
            enabledSet.insert(a.network)
        }
        let enabledNetworks = Networks.all.filter { enabledSet.contains($0) }
        let igProfiles = InstagramProfiles.shared.profiles
        let browserTabs = BrowserModel.shared.tabs
        let histOpen = historyTabOpen
        let studioOpen = imageStudioTabOpen
        let ytOpen = youtubeTabOpen
        let orderRaw = tabOrderRaw
        let sideIDs = sidebarTabIDs
        let sideUsable = sidebarUsable

        let key = TabDerivedSnapshot.Key(
            enabledNetworks: enabledNetworks,
            igProfiles: igProfiles.map { .init(id: $0.id, name: $0.name, site: $0.site) },
            browserTabs: browserTabs.map { .init(id: $0.id, title: $0.title, address: $0.address, leanTube: $0.leanTube) },
            historyTabOpen: histOpen,
            imageStudioTabOpen: studioOpen,
            youtubeTabOpen: ytOpen,
            tabOrderRaw: orderRaw,
            sidebarTabIDs: sideIDs,
            sidebarUsable: sideUsable
        )
        if let cached = tabSnapshotCache, cached.key == key {
            return cached
        }

        var list: [AppTab] = []
        list.reserveCapacity(enabledNetworks.count + igProfiles.count + browserTabs.count + 3)
        for n in enabledNetworks {
            list.append(AppTab(id: "net:\(n)", filter: .network(n), title: Networks.name(n), network: n))
        }
        for p in igProfiles {
            list.append(AppTab(id: "ig:\(p.id)", filter: .instagram(p.id), title: p.name, network: p.site))
        }
        for page in browserTabs {
            let badge = (page.leanTube || BrowserSitePolicy.isLeanTube(page.address)) ? "youtube" : "web"
            list.append(AppTab(id: "web:" + page.id, filter: .webPage(page.id),
                               title: page.title.isEmpty ? "New page" : page.title, network: badge))
        }
        if histOpen {
            list.append(AppTab(id: "history", filter: .history, title: "History", network: "history"))
        }
        if studioOpen {
            list.append(AppTab(id: "imagestudio", filter: .imageStudio, title: "Image Studio", network: "imagestudio"))
        }
        if ytOpen {
            list.append(AppTab(id: "youtube", filter: .youtube, title: "YouTube", network: "youtube"))
        }
        list.append(AppTab(id: "stream", filter: .stream, title: "Stream", network: "stream"))

        let ordered: [AppTab]
        if orderRaw.isEmpty {
            ordered = list
        } else {
            let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var out: [AppTab] = []
            out.reserveCapacity(list.count)
            var seen = Set<String>()
            seen.reserveCapacity(list.count)
            for sub in orderRaw.split(separator: ",") {
                let k = String(sub)
                if let tab = byID[k], seen.insert(k).inserted {
                    out.append(tab)
                }
            }
            for tab in list where !seen.contains(tab.id) {
                out.append(tab)
            }
            ordered = out
        }

        let topTabs: [AppTab]
        let sideTabs: [AppTab]
        if !sideUsable || sideIDs.isEmpty {
            topTabs = ordered
            sideTabs = []
        } else {
            let hidden = Set(sideIDs)
            topTabs = ordered.filter { !hidden.contains($0.id) }
            let byID = Dictionary(ordered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            sideTabs = sideIDs.compactMap { byID[$0] }
        }
        let placement = TabPlacement(order: ordered.map(\.id), sidebar: sideIDs)
        let snapshot = TabDerivedSnapshot(
            key: key,
            allTabs: ordered,
            topTabs: topTabs,
            sidebarTabs: sideTabs,
            placement: placement,
            hidesTopBar: placement.hidesTopBar(sidebarUsable: sideUsable)
        )
        tabSnapshotCache = snapshot
        return snapshot
    }

    /// Every tab, wherever you put it: the top strip plus the ones you dragged into the sidebar.
    var allTabs: [AppTab] { derivedTabSnapshot().allTabs }

    /// Tabs across the top. Compact mode has a narrow mail column, so tabs dropped into it leave
    /// the strip just like in the other layouts. If that column is turned off, every tab stays up top.
    var tabs: [AppTab] { derivedTabSnapshot().topTabs }

    /// Tabs in the sidebar, in the order you dropped them.
    var sidebarTabs: [AppTab] { derivedTabSnapshot().sidebarTabs }

    /// The sidebar column exists in this layout and is on screen.
    var sidebarUsable: Bool { showSidebar && sidebarColumnVisible }

    /// Where every tab is, as the pure rules see it (`TabPlacement`).
    var tabPlacement: TabPlacement { derivedTabSnapshot().placement }

    private func save(_ placement: TabPlacement) {
        let order = placement.order.joined(separator: ",")
        if order != tabOrderRaw { tabOrderRaw = order }
        if placement.sidebar != sidebarTabIDs { sidebarTabIDs = placement.sidebar }
    }

    /// Every tab is in the sidebar and the sidebar is showing: the top bar is put away, so the
    /// page gets that height (like a browser's vertical-tabs mode).
    var hidesTopBar: Bool { derivedTabSnapshot().hidesTopBar }

    /// One place for every move of a tab: a drag, a menu item, a new tab.
    func placeTab(_ id: String, zone: TabZone, before: String?, via: String) {
        var placement = tabPlacement
        guard let from = placement.zone(of: id) else {
            AppLog.write("tab: couldn't move a tab that no longer exists")
            return
        }
        if zone == .sidebar, !sidebarUsable { revealSidebar() }
        placement.move(id, to: zone, before: before)
        save(placement)
        let title = allTabs.first { $0.id == id }?.title ?? "tab"
        let place = zone == .sidebar ? "sidebar" : "top bar"
        let was = from == .sidebar ? "sidebar" : "top bar"
        AppLog.write("tab: \(via) put \(title) in the \(place) (was in the \(was)) top=\(placement.top.count) sidebar=\(placement.sidebar.count)")
        UsageTelemetry.shared.noteAction("tab_move", detail: zone.rawValue, extra: ["via": via])
    }

    /// Brings the sidebar back so a tab sent there can be seen.
    func revealSidebar() {
        if compactLayout && !compactMailSidebar {
            AppLog.write("layout: showing the compact mail column to hold a moved tab")
            compactMailSidebar = true
        }
        if !sidebarColumnVisible {
            AppLog.write("layout: showing the sidebar to hold a moved tab")
            sidebarRevealRequest += 1
            sidebarColumnVisible = true
        }
    }

    func moveAllTabs(to zone: TabZone) {
        if zone == .sidebar, !sidebarUsable { revealSidebar() }
        var placement = tabPlacement
        placement.moveAll(to: zone)
        save(placement)
        AppLog.write("tab: moved every tab to the \(zone == .sidebar ? "sidebar" : "top bar") (\(placement.order.count))")
    }

    /// A brand-new tab (⌘T, a link, a page a site opened) always opens at the end of the top bar
    /// (`TabPlacement.placeForNew`), where it already is: nothing to move.
    func placeNewTab(_ id: String) {}

    /// The tabs of one Space. Used by the top bar, and by the sidebar while the top bar is away.
    func tabsShown(_ all: [AppTab], space: StudioSpace) -> [AppTab] {
        guard space != .all else { return all }
        let browser = BrowserModel.shared
        let filtered = all.filter { tab in
            // The tab you are on never disappears just because it belongs to another Space.
            if filter == tab.filter { return true }
            var profile2 = false
            var profile3 = false
            var profile4 = false
            if case .webPage(let id) = tab.filter {
                profile2 = browser.isProfile2Page(id)
                profile3 = browser.isProfile3Page(id)
                profile4 = browser.isProfile4Page(id)
            }
            return StudioSpace.matchesTab(space: space, network: tab.network,
                                          host: faviconHost(for: tab), isProfile2: profile2, isProfile3: profile3,
                                          isProfile4: profile4)
        }
        // A profile's space shows only its own tabs, even when there are none yet.
        if space == .profile2 || space == .profile3 || space == .profile4 { return filtered }
        return filtered.isEmpty ? all : filtered
    }

    /// Website tabs show the site's own small icon instead of a generic badge.
    func faviconHost(for tab: AppTab) -> String? {
        switch tab.filter {
        case .webPage(let id):
            guard let address = BrowserModel.shared.tab(for: id)?.address else { return nil }
            return BrowserModel.faviconHost(for: address)
        case .youtube:
            return "www.youtube.com"
        default:
            return nil
        }
    }

    func audioPlaying(for tab: AppTab) -> Bool {
        switch tab.filter {
        case .webPage(let id):
            return BrowserModel.shared.audioPlaying[id] == true || YouTubeBrowser.existing(id)?.audioPlaying == true
        case .youtube: return YouTubeBrowser.shared.audioPlaying
        default: return false
        }
    }

    func muteAudio(for tab: AppTab) {
        switch tab.filter {
        case .webPage(let id): BrowserModel.shared.muteAudio(id)
        case .youtube: YouTubeBrowser.shared.muteAudio()
        default: break
        }
    }

    func moveTabToSidebar(_ id: String) {
        if !sidebarUsable { revealSidebar() }
        guard tabPlacement.zone(of: id) == .top else { return }
        placeTab(id, zone: .sidebar, before: nil, via: "menu")
    }

    func moveTabToTop(_ id: String) {
        guard tabPlacement.zone(of: id) == .sidebar else { return }
        placeTab(id, zone: .top, before: nil, via: "menu")
    }

    // MARK: Instagram / Fansly / WeChat accounts

    /// Adds an account and opens it. Instagram and WeChat go in the sidebar, whatever else is there.
    func addWebAccount(site: String) {
        let id = InstagramProfiles.shared.addProfile(site: site)
        if site != "fansly", let tab = topTabID(for: .instagram(id)) { placeTab(tab, zone: .sidebar, before: nil, via: "new account") }
        filter = .instagram(id)
    }

    func askToRemoveWebAccount(_ id: UUID) {
        guard let p = InstagramProfiles.shared.profiles.first(where: { $0.id == id }) else { return }
        let box = NSAlert()
        box.messageText = "Remove \(p.name) from Frequency?"
        box.informativeText = "This signs it out and erases its saved login on this Mac. The \(p.siteName) account itself is not deleted."
            + (InstagramProfiles.shared.addressUses[p.id]?.isEmpty == false ? " Frequency remembers its name and internet addresses for 30 days, so it can warn you when another account gets one of them." : "")
        box.addButton(withTitle: "Remove").hasDestructiveAction = true
        box.addButton(withTitle: "Cancel")
        if box.runModal() == .alertFirstButtonReturn { removeWebAccount(id) }
    }

    /// Takes the account out everywhere: its page, tab, saved login, and whatever waited behind the Send button.
    func removeWebAccount(_ id: UUID) {
        let here = InboxFilter.instagram(id), lane = InstagramProfiles.lane(id), tab = topTabID(for: here)
        if StudioMode.shared.splitFilter == here { StudioMode.shared.closeSplit() }
        if popoutFilter == here { popoutFilter = nil }
        if filter == here { filter = .all; if tabsMode, let first = (tabs + sidebarTabs).first(where: { $0.filter != here }) { filter = first.filter } }
        InstagramProfiles.shared.remove(id)
        sidebarTabIDs.removeAll { $0 == tab }
        tabOrderRaw = tabOrderRaw.split(separator: ",").map(String.init).filter { $0 != tab }.joined(separator: ",")
        AgentOutbox.shared.drop(lane: lane)
        AgentActivity.shared.forget(lane: lane)
        AppLog.write("account: removed one from its menu")
    }

    func moveSidebarTab(from: String, to: String) {
        // The drag keys carry a "tab:" prefix; the saved sidebar order stores plain tab ids.
        let plain = { (s: String) in s.hasPrefix("tab:") ? String(s.dropFirst(4)) : s }
        sidebarTabIDs = Reorder.move(sidebarTabIDs, plain(from), plain(to))
    }

    /// The top-bar tab id for a sidebar row, if that row can be a tab.
    func topTabID(for filter: InboxFilter) -> String? {
        switch filter {
        case .network(let n): return "net:" + n
        case .instagram(let id): return "ig:" + id.uuidString
        case .webPage(let id): return "web:" + id
        case .youtube: return "youtube"
        case .stream: return "stream"
        case .history: return "history"
        case .imageStudio: return "imagestudio"
        default: return nil
        }
    }

    /// Only rows that are currently in the sidebar offer "Move to Top Bar".
    func sidebarTabID(for filter: InboxFilter) -> String? {
        guard let id = topTabID(for: filter), sidebarTabIDs.contains(id) else { return nil }
        return id
    }

    /// In Tabs mode the view is always a tab or an email inbox.
    func ensureTabFilter() {
        switch filter {
        case .network, .instagram, .mail, .account, .webPage(_), .mailbox, .youtube, .stream, .history, .imageStudio: return
        default: if let first = tabs.first ?? sidebarTabs.first { filter = first.filter }
        }
    }

    /// One place for every way of choosing a tab: waking a sleeping page, showing it, and giving
    /// the keyboard to the page itself so you don't have to click it a second time.
    func openTab(_ tab: AppTab) {
        // Letting go of a dragged tab is not a click on the tab the drag started from.
        if TabDrag.shared.justDropped { return }
        if case .instagram(let id) = tab.filter {
            InstagramProfiles.shared.wake(id, userInitiated: true)
        }
        filter = tab.filter
        PageFocus.shared.request(tab.filter)
    }

    /// ⌘1–⌘8 resolve a tab on the top bar at the moment you press the key; ⌘9 means the last one.
    /// When every tab is in the sidebar (the top bar is away), the numbers count the sidebar's
    /// tabs from the top instead, so the keys never stop working.
    func focusTab(_ number: Int) {
        let top = tabs
        let current = top.isEmpty ? sidebarTabs : top
        guard !current.isEmpty else { return }
        let index = number == 9 ? current.count - 1 : number - 1
        guard current.indices.contains(index) else { return }
        let tab = current[index]
        if filter != tab.filter { nextTabSwitchVia = "shortcut" }
        openTab(tab)
        AppLog.write("tab: ⌘\(number) → \(tab.title) (\(top.isEmpty ? "sidebar" : "top bar"))")
    }

    /// ⌘W closes the tab you are looking at, never the whole Frequency window. Browser pages go
    /// away; YouTube/Stream/profiles stop and free memory but stay in the bar so you can reopen them.
    func closeCurrentTab() {
        let list = allTabs
        let index = list.firstIndex(where: { $0.filter == filter })
        let label = index.map { list[$0].title } ?? "tab"
        switch filter {
        case .webPage(let id):
            BrowserModel.shared.close(id) // picks the next page itself and fixes the selection
        case .youtube:
            closeYouTubeTab()
            return
        case .instagram(let id):
            InstagramProfiles.shared.sleep(id)
            moveOffClosedTab(index: index, in: list)
        case .stream:
            moveOffClosedTab(index: index, in: list)
        case .history:
            // Closing the tab only hides the list; the saved visits stay on this Mac.
            historyTabOpen = false
            if StudioMode.shared.splitFilter == .history { StudioMode.shared.closeSplit() }
            sidebarTabIDs.removeAll { $0 == "history" }
            tabOrderRaw = tabOrderRaw.split(separator: ",").filter { $0 != "history" }
                                  .map(String.init).joined(separator: ",")
            if list.count > 1 { moveOffClosedTab(index: index, in: list) }
            else { filter = .all }
        case .imageStudio:
            closeImageStudioTab()
            return
        default:
            notice = "Chats share one window, so there's no tab to close here."
            AppLog.write("tab: ⌘W did nothing (chat inbox has no page)")
            return
        }
        AppLog.write("tab: ⌘W closed \(label)")
    }

    /// ⌘⇧T: bring back the most recently closed tab. Pressing it again brings back the one before.
    /// With nothing to bring back it does nothing (a log line only, no message).
    func reopenClosedTab() {
        let browser = BrowserModel.shared
        guard let closed = browser.closedTabs.pop() else {
            AppLog.write("browser: ⌘⇧T had no closed tab to reopen")
            return
        }
        switch closed.kind {
        case .youtube:
            filter = .youtube // reopens the YouTube tab and selects it
            AppLog.write("browser: reopened closed tab (YouTube) left=\(browser.closedTabs.items.count)")
        case .page(let address, let title, let pinned, let separateData, let profile2, let profile3, let profile4):
            let id = browser.reopen(address: address, title: title, pinned: pinned, separateData: separateData,
                                    profile2: profile2, profile3: profile3, profile4: profile4)
            guard !id.isEmpty else {
                // Nothing was created; keep the closed tab so the person can try again.
                browser.closedTabs.push(closed)
                notice = browser.message
                AppLog.write("browser: couldn't reopen closed tab")
                return
            }
            filter = .webPage(id)
            AppLog.write("browser: reopened closed tab left=\(browser.closedTabs.items.count)")
        }
    }

    /// The original YouTube tab really closes: sound stops, its memory is freed, and it leaves the
    /// bar. Its sign-in stays (YouTube pages in the browser share it). ⌘⇧Y opens it again.
    func closeYouTubeTab() {
        let list = allTabs
        let index = list.firstIndex(where: { $0.filter == .youtube })
        YouTubeBrowser.shared.close()
        if youtubeTabOpen { BrowserModel.shared.closedTabs.push(ClosedTab(kind: .youtube)) }
        youtubeTabOpen = false
        if StudioMode.shared.splitFilter == .youtube { StudioMode.shared.closeSplit() }
        sidebarTabIDs.removeAll { $0 == "youtube" }
        if filter == .youtube {
            if list.count > 1 { moveOffClosedTab(index: index, in: list) } else { filter = .all }
        }
        AppLog.write("tab: closed the YouTube tab (⌘⇧Y opens it again)")
    }

    /// Takes Image Studio off the bar. Its pictures are let go, unless it moved to its own window.
    func closeImageStudioTab() {
        guard imageStudioTabOpen else { return }
        let list = allTabs
        let index = list.firstIndex(where: { $0.filter == .imageStudio })
        if StudioMode.shared.splitFilter == .imageStudio { StudioMode.shared.closeSplit() }
        if filter == .imageStudio {
            if list.count > 1 { moveOffClosedTab(index: index, in: list) } else { filter = .all }
        }
        imageStudioTabOpen = false
        sidebarTabIDs.removeAll { $0 == "imagestudio" }
        tabOrderRaw = tabOrderRaw.split(separator: ",").filter { $0 != "imagestudio" }
                              .map(String.init).joined(separator: ",")
        ImageStudioWindow.cleanUpIfClosed()
        AppLog.write("tab: closed the Image Studio tab")
    }

    /// Step to the tab beside one that stays in the bar (it is closed, not removed): the next one
    /// in the same place (top bar or sidebar), as drawn.
    private func moveOffClosedTab(index: Int?, in list: [AppTab]) {
        guard let index, list.count > 1 else { return }
        if let next = tabPlacement.afterClosing(list[index].id, sidebarUsable: sidebarUsable),
           let tab = list.first(where: { $0.id == next }) {
            filter = tab.filter
            return
        }
        let next = list.indices.contains(index + 1) ? list[index + 1] : list[max(0, index - 1)]
        filter = next.filter
    }

    /// The tab to show when a browser page closes: its neighbour where it was drawn.
    func tabAfterClosing(page id: String) -> AppTab? {
        guard let next = tabPlacement.afterClosing("web:" + id, sidebarUsable: sidebarUsable) else { return nil }
        return allTabs.first { $0.id == next }
    }

    /// "Free memory now" on a tab. Chat tabs share Frequency's process, so only the web tabs can
    /// actually give memory back; the note in the memory panel says that plainly.
    func unloadTab(_ tab: AppTab) {
        switch tab.filter {
        case .instagram(let id):
            InstagramProfiles.shared.sleep(id, userRequested: true)
            AppLog.write("tab: memory freed for \(tab.title)")
            notice = "\(tab.title) is asleep. Click its tab to load it again."
        case .webPage(let id):
            BrowserModel.shared.unloadNow(id)
            AppLog.write("tab: memory freed for browser page")
            notice = "This page is asleep. Click its tab to load it again."
        case .youtube:
            YouTubeBrowser.shared.unloadNow()
            notice = "YouTube's page is closed. Its sign-in is kept."
        case .stream:
            notice = "Stream's player already stops when you leave the tab."
        case .history:
            notice = "History is just a list; there is no page to unload."
        case .imageStudio:
            notice = "Close the Image Studio tab to free its pictures."
        case .network, .all, .work, .personal, .archive, .lowPriority, .mail, .account, .mailbox:
            notice = "Chats share one Frequency process; there is no separate page to unload."
        }
    }

    func unread(for tab: AppTab) -> Int {
        switch tab.filter {
        case .network(let n): return accounts.reduce(0) { $0 + ($1.network == n ? (unreadByAccount[$1.id] ?? 0) : 0) }
        case .instagram(let id): return InstagramProfiles.shared.unread[id] ?? 0
        default: return 0
        }
    }
}

/// Browser-style tab bar. Drag to reorder; right-click for memory or a separate window.
struct NetworkTabBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var dragging: String?
    @State private var ig = InstagramProfiles.shared
    @State private var renamingIG: UUID?
    @State private var newIGName = ""
    /// Compact mode uses thinner buttons and leaves more room for the page.
    var compact = false
    @AppStorage(TabWidth.storageKey) private var tabWidthRaw = TabWidth.medium.rawValue

    var body: some View {
        let tabs = model.tabs
        let inset: CGFloat = compact ? 4 : 8
        let baseSpacing: CGFloat = compact ? 2 : 4
        // No sideways scrolling: every tab shrinks to its equal share of the window, so the whole
        // strip is always visible at once.
        GeometryReader { geo in
            let available = max(0, geo.size.width - inset * 2)
            let preferred = TabWidth.width(tabWidthRaw)
            let spacing = TabLayout.spacing(available: available,
                                            count: tabs.count,
                                            preferred: preferred,
                                            baseGap: baseSpacing)
            let width = TabLayout.width(available: available,
                                        count: tabs.count,
                                        preferred: preferred,
                                        gap: spacing)
            HStack(spacing: spacing) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { i, t in
                    NetworkTabButton(tab: t, index: i, selected: model.filter == t.filter,
                                     count: model.unread(for: t), asleep: igAsleep(t),
                                     compact: compact, width: width)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)),
                            removal: .opacity.combined(with: .scale(scale: 0.92))
                        ))
                        .reorderable("tab:" + t.id, dragging: $dragging, isTopTab: true) { from, to in
                            model.tabOrderRaw = Reorder.move(tabs.map { "tab:" + $0.id }, from, to)
                                .map { String($0.dropFirst(4)) }.joined(separator: ",")
                        }
                        .contextMenu {
                            TabContextMenu(tab: t, location: .topBar,
                                           onRenameIG: { id, name in
                                               newIGName = name
                                               renamingIG = id
                                           },
                                           onClose: TabContextMenu.isClosable(t) ? { TabContextMenu.close(t, model: model) } : nil)
                        }
                }
            }
            .animation(.spring(response: 0.24, dampingFraction: 0.88), value: tabs.map(\.id))
            .padding(.horizontal, inset)
            .padding(.vertical, compact ? 3 : 6)
            .frame(width: geo.size.width, alignment: .leading)
            .background(TabLayoutProbe(count: tabs.count,
                                       available: available,
                                       tabWidth: width,
                                       gap: spacing))
        }
        .frame(height: compact ? 30 : 40)
        .clipped()
        .background(.bar)
        .alert("Rename profile", isPresented: Binding(get: { renamingIG != nil }, set: { if !$0 { renamingIG = nil } })) {
            TextField(ig.nameHint(renamingIG), text: $newIGName)
            Button("Save") {
                if let id = renamingIG { ig.rename(id, to: newIGName) }
                renamingIG = nil
            }
            Button("Cancel", role: .cancel) { renamingIG = nil }
        }
    }

    private func igAsleep(_ t: AppTab) -> Bool {
        if case .instagram(let id) = t.filter { return !ig.isLive(id) }
        return false
    }
}

/// Where a tab's right-click menu was opened. Both places offer the same actions; only the
/// "move" items differ (to the sidebar, or back to the top bar).
enum TabContextLocation {
    case topBar
    case sidebar
}

/// The one right-click menu for every tab, on the top bar (Studio and the plain strip) and in the
/// sidebar. A tab keeps Sleep/Wake, Free Memory and Refresh wherever it lives.
struct TabContextMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let tab: AppTab
    let location: TabContextLocation
    /// Asks the owning view to show its rename box (a context menu cannot hold an alert itself).
    var onRenameIG: ((UUID, String) -> Void)? = nil
    var onClose: (() -> Void)? = nil

    private var ig: InstagramProfiles { InstagramProfiles.shared }
    private var browser: BrowserModel { BrowserModel.shared }
    private var via: String { location == .sidebar ? "sidebar_menu" : "tab_menu" }

    var body: some View {
        MarkAllReadItems(filter: tab.filter, via: via, everyApp: tab.filter.hasUnread)
        if tab.filter.hasUnread { Divider() }
        bookmarkItem
        instagramItems
        webPageItems
        if StudioMode.shared.allowSplit {
            Button("Open in Split View") { StudioMode.shared.openSplit(tab.filter, via: via) }
        }
        Button("Free Memory Now") {
            model.unloadTab(tab)
            UsageTelemetry.shared.noteAction("memory_action", detail: "free_tab",
                                             extra: ["kind": tab.filter.telemetryKind, "via": via])
        }
        Button("Open in Separate Window") {
            if ImageStudioWindow.poppedOut(tab.filter) { return }
            model.popoutFilter = tab.filter
            openWindow(id: "tab-popout")
            AppLog.write("window: tab opened separately")
        }
        switch location {
        case .topBar:
            // If the sidebar is put away it is brought back, so the tab has somewhere to land.
            Button("Move to Sidebar") { model.moveTabToSidebar(tab.id) }
            Button("Move to Front") {
                model.placeTab(tab.id, zone: .top, before: model.tabs.first?.id, via: "menu")
            }
            Button("Move All Tabs to Sidebar") { model.moveAllTabs(to: .sidebar) }
        case .sidebar:
            Button("Move Back to Top Bar") { model.moveTabToTop(tab.id) }
            Button("Move to Top of Sidebar") {
                if !model.currentSidebarTabsAboveMail { model.setSidebarTabsAboveMail(true, via: "menu") }
                model.placeTab(tab.id, zone: .sidebar, before: model.sidebarTabs.first?.id, via: "menu")
            }
            if (model.compactLayout || model.tabsMode) && !model.currentSidebarTabsAboveMail {
                Button("Move Tabs to Top of Mail") {
                    model.setSidebarTabsAboveMail(true, via: "menu")
                }
            } else if (model.compactLayout || model.tabsMode) && model.currentSidebarTabsAboveMail {
                Button("Move Tabs Below Mail") {
                    model.setSidebarTabsAboveMail(false, via: "menu")
                }
            }
            Button("Move All Tabs to Top Bar") { model.moveAllTabs(to: .top) }
        }
        Divider()
        Button("Refresh") { refresh() }
        if let onClose {
            Button("Close Tab") { onClose() }
        }
    }

    // MARK: Bookmarks

    @ViewBuilder private var bookmarkItem: some View {
        if case .webPage(let id) = tab.filter,
           let page = browser.tab(for: id),
           !page.address.isEmpty {
            bookmarkButton(title: page.title, url: page.address, profile: browser.profile(for: id))
            Divider()
        } else if case .youtube = tab.filter {
            let yt = YouTubeBrowser.shared
            bookmarkButton(title: yt.title.isEmpty ? "YouTube" : yt.title,
                           url: yt.address.isEmpty ? YouTubeBrowser.homeURL.absoluteString : yt.address,
                           profile: BrowserProfile.main)
            Divider()
        }
    }

    private func bookmarkButton(title: String, url: String, profile: String) -> some View {
        let bookmarked = BrowserFavorites.shared.has(url: url, profile: profile)
        return Button {
            if bookmarked {
                BrowserFavorites.shared.remove(url: url, profile: profile)
            } else {
                BrowserFavorites.shared.add(title: title, url: url, profile: profile)
            }
        } label: {
            Label(bookmarked ? "Remove Bookmark" : "Bookmark Tab",
                  systemImage: bookmarked ? "bookmark.slash" : "bookmark")
        }
    }

    // MARK: Instagram / Fansly

    @ViewBuilder private var instagramItems: some View {
        if case .instagram(let id) = tab.filter, let p = ig.profiles.first(where: { $0.id == id }) {
            let live = ig.isLive(id)
            Button(live ? "Sleep Now (free memory)" : "Wake") {
                if live {
                    ig.sleep(id, userRequested: true)
                    AppLog.write("tab: \(p.siteName) profile put to sleep from its tab menu")
                } else {
                    wake(p)
                }
            }
            Picker("Auto-sleep", selection: Binding(get: { p.sleepAfter },
                                                     set: { ig.setSleepAfter(id, minutes: $0) })) {
                Text("Stay live").tag(0)
                Text("After 10 min").tag(10)
                Text("After 15 min").tag(15)
                Text("After 1 hour").tag(60)
            }
            Picker("Space", selection: Binding(get: { p.space }, set: { ig.setSpace(id, $0) })) {
                Text("Personal").tag("personal")
                Text("Work").tag("work")
            }
            ProfileVPNMenu(profile: p)
            if let onRenameIG {
                Button("Rename…") { onRenameIG(id, p.name) }
            }
            Button("Remove \(p.siteName) Account…", role: .destructive) { model.askToRemoveWebAccount(id) }
            Divider()
        }
    }

    private func wake(_ p: IGProfile) {
        guard ig.canWake(p) else {
            model.notice = ig.blockReason(for: p)
            AppLog.write("tab: wake skipped (\(p.name))")
            return
        }
        ig.wake(p.id, userInitiated: true)
    }

    // MARK: Browser pages

    @ViewBuilder private var webPageItems: some View {
        if case .webPage(let id) = tab.filter, let page = browser.tab(for: id) {
            if !page.address.isEmpty {
                Toggle("Keep This Site Loaded",
                       isOn: Binding(get: { browser.isKept(page.address) },
                                     set: { browser.setKept($0, for: page.address) }))
            }
            Toggle("Keep Open (Pinned)",
                   isOn: Binding(get: { page.pinned }, set: { browser.setPinned(id, $0) }))
            Toggle("Profile 2 Account",
                   isOn: Binding(get: { page.profile2 }, set: { browser.setProfile2($0, for: id) }))
            Toggle("Profile 3",
                   isOn: Binding(get: { page.profile3 }, set: { browser.setProfile3($0, for: id) }))
            Toggle("Profile 4",
                   isOn: Binding(get: { page.profile4 }, set: { browser.setProfile4($0, for: id) }))
            Toggle("Private Tab",
                   isOn: Binding(get: { page.privatePage }, set: { browser.setPrivatePage($0, for: id) }))
            Divider()
        }
    }

    // MARK: Actions

    private func refresh() {
        switch tab.filter {
        case .instagram(let id):
            if ig.webViews[id] != nil {
                ig.reload(id)
            } else if let p = ig.profiles.first(where: { $0.id == id }) {
                wake(p) // asleep: loading it again is the refresh
            }
        case .webPage(let id): browser.reload(id)
        case .youtube: YouTubeBrowser.shared.reload()
        case .network(let n):
            model.refreshAccounts(model.accounts.filter { $0.network == n && $0.enabled }.map(\.id))
        default:
            break
        }
    }

    static func isClosable(_ t: AppTab) -> Bool {
        switch t.filter {
        case .webPage, .youtube, .history, .imageStudio: return true
        default: return false
        }
    }

    /// Closes a page-like tab (web page, YouTube, History) from its close button or menu.
    @MainActor
    static func close(_ t: AppTab, model: AppModel) {
        if StudioMode.shared.splitFilter == t.filter { StudioMode.shared.closeSplit() }
        switch t.filter {
        case .webPage(let id):
            BrowserModel.shared.close(id) // also moves off the page if it was the one showing
        case .youtube:
            model.closeYouTubeTab()
        case .imageStudio:
            model.closeImageStudioTab()
        case .history:
            if model.filter == .history {
                model.closeCurrentTab()
            } else {
                model.historyTabOpen = false
                model.sidebarTabIDs.removeAll { $0 == "history" }
                model.tabOrderRaw = model.tabOrderRaw.split(separator: ",").filter { $0 != "history" }
                    .map(String.init).joined(separator: ",")
            }
        default:
            return
        }
        AppLog.write("tab: closed \(t.network) tab")
    }
}

/// Drop a dragged tab onto the pop-out button to give it its own window.
struct PopoutDropDelegate: DropDelegate {
    let model: AppModel
    let pop: (InboxFilter) -> Void

    func performDrop(info: DropInfo) -> Bool {
        let droppedID = TabDragState.topTabID
        TabDragState.topTabID = nil
        if let droppedID, let tab = model.tabs.first(where: { $0.id == droppedID }) {
            pop(tab.filter)
            return true
        }
        guard let item = info.itemProviders(for: [.utf8PlainText]).first else { return false }
        item.loadObject(ofClass: NSString.self) { value, _ in
            guard let key = value as? String else { return }
            let id = key.hasPrefix("tab:") ? String(key.dropFirst(4)) : key
            Task { @MainActor in
                if let tab = model.tabs.first(where: { $0.id == id }) { pop(tab.filter) }
            }
        }
        return true
    }
}

/// The small icon and unread number a tab shows. Used by the top strip and by the same tab when
/// it is dragged into either sidebar, so a badge can never appear in one place and vanish in the other.
struct TabIcon: View {
    @Environment(AppModel.self) private var model
    let tab: AppTab
    var compact = false
    /// Overrides the usual size when a very narrow tab has to fit its icon in a few points.
    var size: CGFloat?

    var body: some View {
        let s = size ?? (compact ? 13 : 16)
        if let host = model.faviconHost(for: tab) {
            FaviconBadge(host: host, size: s)
        } else {
            NetworkBadge(network: tab.network, size: s)
        }
    }
}

struct TabCountBadge: View {
    let tab: AppTab
    let count: Int
    let asleep: Bool
    let selected: Bool
    @State private var ig = InstagramProfiles.shared

    var body: some View {
        if case .instagram(let id) = tab.filter,
           let p = ig.profiles.first(where: { $0.id == id }),
           isWarningState(ig.accessState(for: p)) {
            Image(systemName: "exclamationmark.triangle.fill").font(.app(10))
                .foregroundStyle(selected ? .white : .orange)
        } else if case .instagram(let id) = tab.filter,
                  let p = ig.profiles.first(where: { $0.id == id }),
                  isConnectingState(ig.accessState(for: p)) {
            Image(systemName: "network").font(.app(10))
                .foregroundStyle(selected ? .white : .secondary)
        } else if asleep {
            Image(systemName: "moon.zzz.fill").font(.app(10))
                .foregroundStyle(selected ? .white : .secondary)
        } else if count > 0 {
            Text("\(count)").font(.tab(11, weight: .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Networks.color(tab.network), in: Capsule())
        }
    }

    private func isConnectingState(_ state: TunnelAccessState) -> Bool {
        switch state {
        case .connecting, .reconnecting, .confirmingAddress(_, failed: false): return true
        default: return false
        }
    }

    private func isWarningState(_ state: TunnelAccessState) -> Bool {
        switch state {
        case .tunnelError, .duplicateIP, .tunnelMissing, .confirmingAddress(_, failed: true): return true
        default: return false
        }
    }
}

struct NetworkTabButton: View {
    @Environment(AppModel.self) private var model
    let tab: AppTab
    let index: Int
    let selected: Bool
    let count: Int
    let asleep: Bool
    var compact = false
    /// The equal share this tab gets from the strip. A narrow tab shows just its icon.
    let width: CGFloat

    private var showTitle: Bool { width >= TabLayout.titleThreshold }
    private var showBadge: Bool { width >= 88 }

    private var isProfile3: Bool {
        if case .webPage(let id) = tab.filter { return BrowserModel.shared.isProfile3Page(id) }
        return false
    }

    private var isProfile4: Bool {
        if case .webPage(let id) = tab.filter { return BrowserModel.shared.isProfile4Page(id) }
        return false
    }

    private var isProfile2: Bool {
        if case .webPage(let id) = tab.filter {
            return BrowserModel.shared.isProfile2Page(id)
        }
        return false
    }

    var body: some View {
        let soundOn = model.audioPlaying(for: tab)
        let iconCount = soundOn && showTitle ? 1 : 0
        let hPad: CGFloat = showTitle ? (compact ? 8 : 12) : (width < 14 ? 0 : 2)
        // A very narrow tab still shows its icon, shrunk to fit, so nothing spills into the
        // neighbouring tab when there are dozens open.
        let maxIcon: CGFloat = compact ? 13 : 16
        let iconRoom = max(4, width - hPad * 2 - 2) / max(1, model.uiScale)
        let iconSize = showTitle ? nil : max(4, min(maxIcon, iconRoom))
        let selectionInset = width > 4 ? min(10, max(2, width * 0.2)) : 0
        Button { model.openTab(tab) } label: {
            HStack(spacing: compact ? 5 : 7) {
                TabIcon(tab: tab, compact: compact, size: iconSize)
                if showTitle {
                    Text(tab.title).font(.tab(compact ? 12 : 13, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                    if isProfile2, width >= 120 {
                        Text("Profile 2")
                            .font(.tab(9, weight: .semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.purple.opacity(0.16), in: Capsule())
                    }
                    if isProfile3, width >= 120 {
                        Text("Profile 3")
                            .font(.tab(9, weight: .semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.teal.opacity(0.16), in: Capsule())
                    }
                    if isProfile4, width >= 130 {
                        Text("Profile 4")
                            .font(.tab(9, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.green.opacity(0.16), in: Capsule())
                    }
                    Spacer(minLength: 2)
                }
                if showBadge {
                    TabCountBadge(tab: tab, count: count, asleep: asleep, selected: selected)
                }
            }
            .padding(.leading, hPad)
            .padding(.vertical, compact ? 4 : 6)
            .padding(.trailing, showTitle ? (iconCount > 0 ? CGFloat(iconCount) * 22 : (compact ? 8 : 12)) : hPad)
            .frame(width: width, alignment: showTitle ? .leading : .center)
            .frame(minHeight: compact ? 24 : 28)
            .snooped(9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(index < 9 ? "\(tab.title) (⌘\(index + 1)) — right-click to bookmark or free memory" : tab.title)
        .modifier(TabHoverBackground(selected: selected))
        .overlay(alignment: .trailing) {
            if soundOn, showTitle {
                Button { model.muteAudio(for: tab) } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.app(compact ? 10 : 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .help("Mute this tab")
                .padding(.trailing, compact ? 5 : 7)
            }
        }
        .overlay(alignment: .bottom) {
            if selected {
                Capsule()
                    .fill(Networks.color(tab.network))
                    .frame(height: 2)
                    .padding(.horizontal, selectionInset)
            }
        }
        .frame(width: width)
        .clipped()
        .contentShape(Rectangle())
    }
}

/// Isolates hover state so pointer movement across tabs never re-evaluates `NetworkTabButton.body`.
private struct TabHoverBackground: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color.primary.opacity(0.13) : (hovering ? Color.primary.opacity(0.07) : Color.primary.opacity(0.03)))
            )
            .onHover { hovering = $0 }
    }
}
