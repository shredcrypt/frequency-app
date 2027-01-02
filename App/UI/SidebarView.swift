import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Hand-built sidebar. Everything can be reordered by dragging — whole sections (Inbox, Mail,
/// Instagram, Networks) and the items inside each — and the order is remembered.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage("sidebar.sections") private var sectionsRaw = "inbox,mail,pages,instagram,fansly,wechat,networks"
    @AppStorage("order.inbox") private var inboxRaw = "all,work,personal,low,archive"
    @AppStorage("order.mail") private var mailRaw = ""
    /// Which mail folders are open (Inbox open by default, like before).
    @AppStorage("mail.openFolders") private var mailOpenRaw = "INBOX"
    @AppStorage("order.networks") private var netRaw = ""
    @State private var dragging: String?
    @State private var showMemory = false

    /// Any sidebar row can accept a tab dropped from the top strip.
    private var tabDropHandler: (String) -> Void {
        { key in
            AppLog.write("sidebar: a tab landed on a row")
            model.moveTabToSidebar(String(key.dropFirst(4)))
        }
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if model.tabsMode {
                        // Tabs mode: chat apps are tabs up top; here Mail and sidebar Tabs can sit
                        // in either order, followed by Work Mode.
                        let tabsOnTop = model.tabsAboveMail(compact: false)
                        if tabsOnTop {
                            SidebarTabsSection(dragging: $dragging, showBottomDivider: true, sectionDragEnabled: true)
                            mailSection
                        } else {
                            mailSection
                            SidebarTabsSection(dragging: $dragging, showTopDivider: true, sectionDragEnabled: true)
                        }
                        Divider().padding(.vertical, 8).padding(.horizontal, 6)
                        workModeRow
                    } else {
                        sidebarTabsSection
                        workModeRow
                        ForEach(sections, id: \.self) { section in
                            sectionView(section)
                                .reorderable("section:" + section, dragging: $dragging, externalDrop: tabDropHandler) { from, to in
                                    sectionsRaw = Reorder.move(sections.map { "section:" + $0 }, from, to).map { String($0.dropFirst(8)) }.joined(separator: ",")
                                }
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 8)
            }
            .clipped()
            Divider()
            VStack(spacing: 8) {
                // Kept visible in every layout so switching is one click, never a hidden menu.
                LayoutSwitcher()
                HStack(spacing: 6) {
                    Button { SettingsWindow.show() } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(AppLanguageManager.shared.tr("Settings"), systemImage: "gearshape")
                                .font(.app(13))
                                .lineLimit(1)
                                .fixedSize()
                            Image(systemName: "gearshape")
                                .font(.app(13))
                                .fixedSize()
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Settings (⌘,)")
                    Button { showMemory.toggle() } label: { Image(systemName: "memorychip").font(.app(13)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .fixedSize()
                        .popover(isPresented: $showMemory, arrowEdge: .top) {
                            MemoryPanel().frame(width: 430, height: 520)
                        }
                        .help("See how much memory each tab is using")
                    Button { AppLock.shared.locked = true } label: { Image(systemName: "lock").font(.app(13)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .fixedSize()
                        .help("Lock Frequency (⌃⌘L) — Touch ID to open")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(Rectangle())
        // The whole column takes a dropped tab (`TabDrag`), wherever in it you let go.
        .background(TabArea(kind: .sidebar))
    }

    private var workModeRow: some View {
        @Bindable var model = model
        return HStack(spacing: 6) {
            Label("Work Mode", systemImage: model.workMode ? "briefcase.fill" : "briefcase")
                .font(.app(13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: 4)
            Toggle("", isOn: $model.workMode).toggleStyle(.switch).controlSize(.mini).labelsHidden()
                .fixedSize()
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .help("Only work chats notify and count (⌘⇧W)")
    }

    // MARK: sections

    private var sections: [String] {
        let defaults = ["inbox", "mail", "pages", "instagram", "fansly", "wechat", "networks"]
        if sectionsRaw.isEmpty { return defaults }
        var out: [String] = []
        var seen = Set<String>()
        for sub in sectionsRaw.split(separator: ",") {
            let s = String(sub)
            if seen.insert(s).inserted { out.append(s) }
        }
        for d in defaults where !seen.contains(d) { out.append(d) }
        return out
    }

    @ViewBuilder private func sectionView(_ s: String) -> some View {
        switch s {
        case "inbox": inboxSection
        case "mail": mailSection
        case "pages": pagesSection
        case "instagram": InstagramSidebarSection(dragging: $dragging)
        case "fansly", "wechat": InstagramSidebarSection(dragging: $dragging, site: s)
        case "networks": networksSection
        default: EmptyView()
        }
    }

    private var sidebarTabsSection: some View {
        SidebarTabsSection(dragging: $dragging, showBottomDivider: true)
    }

    @ViewBuilder private func topBarMenu(for filter: InboxFilter) -> some View {
        if let tab = model.allTabs.first(where: { $0.filter == filter }) {
            TabContextMenu(
                tab: tab,
                location: .sidebar,
                onClose: TabContextMenu.isClosable(tab) ? { TabContextMenu.close(tab, model: model) } : nil
            )
        } else {
            if filter.hasUnread {
                MarkAllReadItems(filter: filter, via: "sidebar_menu", everyApp: true)
                Divider()
            }
            if let id = model.sidebarTabID(for: filter) {
                Button("Move to Top Bar") { model.moveTabToTop(id) }
            }
            if StudioMode.shared.allowSplit {
                Button("Open in Split View") { StudioMode.shared.openSplit(filter) }
            }
            Button("Open in Separate Window") {
                if ImageStudioWindow.poppedOut(filter) { return }
                model.popoutFilter = filter
                openWindow(id: "tab-popout")
                AppLog.write("window: tab opened separately")
            }
        }
    }

    private var inboxItems: [String] {
        let all = ["all", "work", "personal", "low", "archive"]
        let hidePersonal = model.workMode
        var out: [String] = []
        var seen = Set<String>()
        for sub in inboxRaw.split(separator: ",") {
            let s = String(sub)
            if seen.insert(s).inserted, !hidePersonal || (s != "all" && s != "personal") {
                out.append(s)
            }
        }
        for item in all where !seen.contains(item) && (!hidePersonal || (item != "all" && item != "personal")) {
            out.append(item)
        }
        return out
    }

    private var inboxSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarHeader("Inbox")
            ForEach(inboxItems, id: \.self) { key in
                Group {
                    switch key {
                    case "all": SidebarRow(filter: .all, title: "All Chats", symbol: "tray.full", count: nil)
                    case "work": SidebarRow(filter: .work, title: "Work", symbol: "briefcase", count: nil)
                    case "personal": SidebarRow(filter: .personal, title: "Personal", symbol: "person", count: nil)
                    case "low": SidebarRow(filter: .lowPriority, title: "Low Priority", symbol: "arrow.down.circle", count: model.lowPriorityUnread)
                    default: SidebarRow(filter: .archive, title: "Archive", symbol: "archivebox", count: nil)
                    }
                }
                .markAllReadMenu(["all": .all, "work": .work, "personal": .personal, "low": .lowPriority][key] ?? .archive)
                .reorderable("inbox:" + key, dragging: $dragging, externalDrop: tabDropHandler) { from, to in
                    let saved = inboxRaw.split(separator: ",").map(String.init)
                    let full = saved + ["all", "work", "personal", "low", "archive"].filter { !saved.contains($0) }
                    inboxRaw = Reorder.move(full.map { "inbox:" + $0 }, from, to).map { String($0.dropFirst(6)) }.joined(separator: ",")
                }
            }
        }
    }

    private var mailAccountsOrdered: [Account] {
        let accts = model.mailAccounts
        guard !mailRaw.isEmpty else { return accts }
        let byID = Dictionary(accts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [Account] = []
        ordered.reserveCapacity(accts.count)
        var seen = Set<Int64>()
        for sub in mailRaw.split(separator: ",") {
            if let id = Int64(sub), let acct = byID[id], seen.insert(id).inserted {
                ordered.append(acct)
            }
        }
        for acct in accts where !seen.contains(acct.id) {
            ordered.append(acct)
        }
        return ordered
    }

    @ViewBuilder private var pagesSection: some View {
        let showYouTube = model.youtubeTabOpen && model.sidebarTabID(for: .youtube) == nil
        let showStream = model.sidebarTabID(for: .stream) == nil
        let showStudio = model.imageStudioTabOpen && model.sidebarTabID(for: .imageStudio) == nil
        if showYouTube || showStream || showStudio {
            VStack(alignment: .leading, spacing: 2) {
                SidebarHeader("Pages")
                if showYouTube {
                    SidebarRow(filter: .youtube, title: "YouTube", symbol: "play.rectangle", count: nil)
                        .contextMenu { topBarMenu(for: .youtube) }
                }
                if showStream {
                    SidebarRow(filter: .stream, title: "Stream", symbol: "film.stack", count: nil)
                        .contextMenu { topBarMenu(for: .stream) }
                }
                if showStudio {
                    SidebarRow(filter: .imageStudio, title: "Image Studio", symbol: "sparkles.rectangle.stack", count: nil)
                        .contextMenu { topBarMenu(for: .imageStudio) }
                }
            }
        }
    }

    private var mailSection: some View {
        let orderedMail = mailAccountsOrdered
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                SidebarHeader("Mail")
                    .background(SidebarSectionHandle(section: .mail, title: "Mail", enabled: model.tabsMode))
                    .contextMenu {
                        if model.tabsMode {
                            if model.tabsAboveMail(compact: false) {
                                Button("Move Tabs Below Mail") {
                                    model.setSidebarTabsAboveMail(false, via: "menu")
                                }
                            } else {
                                Button("Move Tabs to Top of Mail") {
                                    model.setSidebarTabsAboveMail(true, via: "menu")
                                }
                            }
                        }
                    }
                Spacer()
                Button { model.compose(.new(accountID: nil)) } label: {
                    Image(systemName: "square.and.pencil").font(.app(12))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, 10).padding(.top, 10)
                .help("New email (⌘N)")
            }
            ForEach(MailFolder.all, id: \.id) { f in
                MailFolderGroup(folder: f, accounts: orderedMail, openRaw: $mailOpenRaw) { a, filter in
                    if f.id == "INBOX" {
                        SidebarRow(filter: filter, title: a.remoteID, network: a.network, state: a.state, detail: a.stateDetail,
                                   count: model.unreadByAccount[a.id])
                            .reorderable("acct:\(a.id)", dragging: $dragging, externalDrop: tabDropHandler) { from, to in
                                mailRaw = Reorder.move(orderedMail.map { "acct:\($0.id)" }, from, to)
                                    .map { String($0.dropFirst(5)) }.joined(separator: ",")
                            }
                    } else {
                        SidebarRow(filter: filter, title: a.remoteID, network: a.network, state: "", detail: "")
                    }
                }
            }
            if orderedMail.isEmpty {
                Button { SettingsWindow.show() } label: { Text("Add a mail account…").font(.app(12)) }
                    .buttonStyle(.plain).foregroundStyle(Color.accentColor).padding(.horizontal, 12).padding(.vertical, 4)
            }
        }
        .background(TabArea(kind: .mailSection))
    }

    private func networksOrdered(enabledPresent: Set<String>) -> [String] {
        let present = Networks.all.filter { $0 != "gmail" && $0 != "imap" && enabledPresent.contains($0) }
        guard !netRaw.isEmpty else { return present }
        let presentSet = Set(present)
        var ordered: [String] = []
        ordered.reserveCapacity(present.count)
        var seen = Set<String>()
        for sub in netRaw.split(separator: ",") {
            let s = String(sub)
            if presentSet.contains(s), seen.insert(s).inserted {
                ordered.append(s)
            }
        }
        for n in present where !seen.contains(n) {
            ordered.append(n)
        }
        return ordered
    }

    @ViewBuilder private var networksSection: some View {
        let accountsByNetwork = Dictionary(grouping: model.accounts, by: \.network)
        let enabledNetworks = Set(model.accounts.lazy.filter(\.enabled).map(\.network))
        let ordered = networksOrdered(enabledPresent: enabledNetworks)
        if !ordered.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                SidebarHeader("Networks")
                ForEach(ordered, id: \.self) { n in
                    let accts = accountsByNetwork[n] ?? []
                    let a = accts.first
                    SidebarRow(filter: .network(n), title: Networks.name(n), network: n, state: a?.state ?? "", detail: a?.stateDetail ?? "",
                               count: accts.reduce(0) { $0 + (model.unreadByAccount[$1.id] ?? 0) })
                        .reorderable("net:" + n, dragging: $dragging, externalDrop: tabDropHandler) { from, to in
                            netRaw = Reorder.move(ordered.map { "net:" + $0 }, from, to).map { String($0.dropFirst(4)) }.joined(separator: ",")
                        }
                        .contextMenu { topBarMenu(for: .network(n)) }
                }
            }
        }
    }
}

/// Tabs you moved here from the top strip. They keep the normal tab text size so they still
/// look like the tabs you know, even when sidebar text is made smaller. Shared by both sidebars.
struct SidebarTabsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Binding var dragging: String?
    var showTopDivider = false
    var showBottomDivider = false
    var sectionDragEnabled = false
    @State private var ig = InstagramProfiles.shared
    @State private var renamingIG: UUID?
    @State private var newIGName = ""

    private var tabDropHandler: (String) -> Void {
        { key in
            AppLog.write("sidebar: a tab landed on the tabs section")
            model.moveTabToSidebar(String(key.dropFirst(4)))
        }
    }

    var body: some View {
        let all = model.sidebarTabs
        // With the top bar put away this list IS the tab bar: it follows the chosen Space and
        // carries the Space picker and the "+".
        let barAway = model.hidesTopBar
        let tabs = barAway ? model.tabsShown(all, space: StudioMode.shared.activeSpace) : all
        if !all.isEmpty {
            if showTopDivider {
                Divider().padding(.vertical, 8).padding(.horizontal, 6)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    SidebarHeader("Tabs")
                        .background(SidebarSectionHandle(section: .tabs, title: "Tabs", enabled: sectionDragEnabled))
                        .contextMenu {
                            if model.compactLayout || model.tabsMode {
                                if model.currentSidebarTabsAboveMail {
                                    Button("Move Tabs Below Mail") {
                                        model.setSidebarTabsAboveMail(false, via: "menu")
                                    }
                                } else {
                                    Button("Move Tabs to Top of Mail") {
                                        model.setSidebarTabsAboveMail(true, via: "menu")
                                    }
                                }
                            }
                        }
                    Spacer(minLength: 0)
                    if barAway {
                        StudioSpacePicker(compact: true)
                        StudioNewTabButton(compact: true)
                    }
                }
                ForEach(tabs) { tab in
                    SidebarTabRow(tab: tab, selected: model.filter == tab.filter)
                        // Says where this row is drawn, for dragging (`TabDrag`).
                        .background(TabProbe(id: tab.id, title: tab.title, zone: .sidebar))
                        // Same menu as the top bar: a tab keeps Sleep/Wake, Free Memory and Refresh
                        // wherever you put it.
                        .contextMenu {
                            TabContextMenu(tab: tab, location: .sidebar,
                                           onRenameIG: { id, name in
                                               newIGName = name
                                               renamingIG = id
                                           },
                                           onClose: TabContextMenu.isClosable(tab) ? { TabContextMenu.close(tab, model: model) } : nil)
                        }
                }
            }
            .background(TabArea(kind: .tabsSection))
            .alert("Rename profile", isPresented: Binding(get: { renamingIG != nil }, set: { if !$0 { renamingIG = nil } })) {
                TextField(ig.nameHint(renamingIG), text: $newIGName)
                Button("Save") {
                    if let id = renamingIG { ig.rename(id, to: newIGName) }
                    renamingIG = nil
                }
                Button("Cancel", role: .cancel) { renamingIG = nil }
            }
            if showBottomDivider {
                Divider().padding(.vertical, 8).padding(.horizontal, 6)
            }
        }
    }
}

/// Compact mode's small mail-only column. It is the real sidebar's mail section, not a copy of
/// the inbox: folders and accounts come from the same `MailFolderGroup` so nothing drifts apart.
struct CompactMailSidebar: View {
    @Environment(AppModel.self) private var model
    @AppStorage("mail.openFolders") private var mailOpenRaw = "INBOX"
    @State private var dragging: String?
    @State private var showMemory = false

    var body: some View {
        let tabsOnTop = model.tabsAboveMail(compact: true)
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if tabsOnTop {
                        SidebarTabsSection(dragging: $dragging, showBottomDivider: true, sectionDragEnabled: true)
                        mailSection
                    } else {
                        mailSection
                        SidebarTabsSection(dragging: $dragging, showTopDivider: true, sectionDragEnabled: true)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6).padding(.bottom, 8)
            }
            .clipped()
            Divider()
            VStack(spacing: 6) {
                LayoutSwitcher(compact: true)
                HStack(spacing: 6) {
                    Button { SettingsWindow.show() } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(AppLanguageManager.shared.tr("Settings"), systemImage: "gearshape")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .fixedSize()
                            Image(systemName: "gearshape")
                                .font(.system(size: 12))
                                .fixedSize()
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Settings (⌘,)")
                    Spacer(minLength: 4)
                    Button { showMemory.toggle() } label: { Image(systemName: "memorychip").font(.system(size: 12)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .fixedSize()
                        .popover(isPresented: $showMemory, arrowEdge: .top) {
                            MemoryPanel().frame(width: 430, height: 520)
                        }
                        .help("See how much memory each tab is using")
                    Button { AppLock.shared.locked = true } label: { Image(systemName: "lock").font(.system(size: 12)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .fixedSize()
                        .help("Lock Frequency (⌃⌘L) — Touch ID to open")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.bar, ignoresSafeAreaEdges: [])
        .clipped()
        .contentShape(Rectangle())
        // The whole column takes a dropped tab (`TabDrag`), wherever in it you let go.
        .background(TabArea(kind: .sidebar))
    }

    private var mailSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                SidebarHeader("Mail")
                    .background(SidebarSectionHandle(section: .mail, title: "Mail", enabled: true))
                    .contextMenu {
                        if model.tabsAboveMail(compact: true) {
                            Button("Move Tabs Below Mail") {
                                model.setSidebarTabsAboveMail(false, via: "menu")
                            }
                        } else {
                            Button("Move Tabs to Top of Mail") {
                                model.setSidebarTabsAboveMail(true, via: "menu")
                            }
                        }
                    }
                Spacer()
                Button { model.compose(.new(accountID: nil)) } label: {
                    Image(systemName: "square.and.pencil").font(.app(12))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .padding(.trailing, 8)
                .help("New email (⌘N)")
            }
            ForEach(MailFolder.all, id: \.id) { f in
                MailFolderGroup(folder: f, accounts: model.mailAccounts, openRaw: $mailOpenRaw) { a, filter in
                    SidebarRow(filter: filter,
                               title: a.remoteID.isEmpty ? Networks.name(a.network) : a.remoteID,
                               network: a.network, state: a.state, detail: a.stateDetail,
                               count: model.unreadByAccount[a.id])
                }
            }
            if model.mailAccounts.isEmpty {
                Button { SettingsWindow.show() } label: { Text("Add a mail account…").font(.app(12)) }
                    .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 12).padding(.vertical, 4)
            }
        }
        .background(TabArea(kind: .mailSection))
    }
}

enum Reorder {
    /// Moves `from` to where `to` is.
    static func move(_ list: [String], _ from: String, _ to: String) -> [String] {
        var l = list
        guard let fi = l.firstIndex(of: from), let ti = l.firstIndex(of: to), fi != ti else { return l }
        l.move(fromOffsets: IndexSet(integer: fi), toOffset: ti > fi ? ti + 1 : ti)
        return l
    }
}

/// Live reordering while dragging: items shuffle as you move over them (only within the same group).
struct ReorderDelegate: DropDelegate {
    let item: String
    @Binding var dragging: String?
    let move: (String, String) -> Void
    /// Sidebar rows also accept a tab dropped from the top strip, so no part of the column is dead.
    var externalDrop: ((String) -> Void)? = nil

    private func group(_ s: String) -> Substring { s.split(separator: ":").first ?? "" }

    func dropEntered(info: DropInfo) {
        guard let d = dragging, d != item, group(d) == group(item) else { return }
        withAnimation(.easeInOut(duration: 0.15)) { move(d, item) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        // SwiftUI's NSString drag advertises "copy". Proposing "move" makes AppKit reject the drop
        // before performDrop; we still move the tab ourselves once it lands.
        if let d = dragging, d != item, group(d) == group(item) { return DropProposal(operation: .copy) }
        if externalDrop != nil, !info.itemProviders(for: [.utf8PlainText]).isEmpty { return DropProposal(operation: .copy) }
        return nil
    }
    func performDrop(info: DropInfo) -> Bool {
        // Prefer the tab we tracked ourselves: SwiftUI sometimes cannot read the drag's text.
        let droppedTopTab = TabDragState.topTabID.map { "tab:" + $0 }
        TabDragState.topTabID = nil
        if let d = dragging, d != item, group(d) == group(item) {
            dragging = nil
            return true
        }
        guard let externalDrop else { return false }
        if let key = droppedTopTab {
            AppLog.write("sidebar: a top tab landed on a row")
            Task { @MainActor in externalDrop(key) }
            return true
        }
        guard let provider = info.itemProviders(for: [.utf8PlainText]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { value, _ in
            guard let key = value as? String, key.hasPrefix("tab:") else { return }
            Task { @MainActor in externalDrop(key) }
        }
        return true
    }
}

/// A top-strip tab dropped anywhere in the sidebar moves there and stays in your chosen order.
private struct SidebarTabDropDelegate: DropDelegate {
    let model: AppModel
    @Binding var dragging: String?

    func dropUpdated(info: DropInfo) -> DropProposal? {
        info.itemProviders(for: [.utf8PlainText]).isEmpty ? nil : DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        let id = TabDragState.topTabID
        TabDragState.topTabID = nil
        AppLog.write("sidebar: received a drop")
        if let id {
            Task { @MainActor in
                model.moveTabToSidebar(id)
                dragging = nil
            }
            return true
        }
        guard let item = info.itemProviders(for: [.utf8PlainText]).first else { return false }
        item.loadObject(ofClass: NSString.self) { value, _ in
            guard let key = value as? String, key.hasPrefix("tab:") else {
                AppLog.write("sidebar: the dropped item was not a tab")
                return
            }
            let id = String(key.dropFirst(4))
            Task { @MainActor in
                model.moveTabToSidebar(id)
                dragging = nil
            }
        }
        return true
    }
}

/// The sidebar's real AppKit container. SwiftUI's `onDrop` never saw these drags, and an overlay
/// NSView did not either; making the hosting view itself the drop target removes both problems.
struct SidebarDropContainer: NSViewRepresentable {
    private let content: AnyView
    private let onTab: (String) -> Void
    private let label: String

    init<Content: View>(label: String = "sidebar", @ViewBuilder content: () -> Content) {
        self.content = AnyView(content().environment(AppModel.shared))
        self.onTab = { AppModel.shared.moveTabToSidebar($0) }
        self.label = label
    }

    func makeNSView(context: Context) -> SidebarDropContainerNSView {
        let hosted = NSHostingView(rootView: content)
        // Let the split-view column dictate size instead of letting ScrollView content push the
        // container taller than the window.
        hosted.sizingOptions = []
        hosted.clipsToBounds = true
        let v = SidebarDropContainerNSView(hosted: hosted)
        v.clipsToBounds = true
        v.onTab = onTab
        v.registerForDraggedTypes([.string, NSPasteboard.PasteboardType(rawValue: "public.utf8-plain-text")])
        v.label = label
        AppLog.write("\(label): drop container installed")
        return v
    }

    func updateNSView(_ v: SidebarDropContainerNSView, context: Context) {
        v.hosted.rootView = content
        v.onTab = onTab
        v.label = label
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SidebarDropContainerNSView, context: Context) -> CGSize? {
        let fallbackWidth = MainActor.assumeIsolated { AppModel.shared.sidebarWidth }
        return proposal.replacingUnspecifiedDimensions(by: CGSize(width: fallbackWidth, height: 600))
    }
}

final class SidebarDropContainerNSView: NSView {
    let hosted: NSHostingView<AnyView>
    var onTab: (String) -> Void = { _ in }
    var label = "sidebar"

    init(hosted: NSHostingView<AnyView>) {
        self.hosted = hosted
        super.init(frame: .zero)
        addSubview(hosted)
        hosted.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hosted.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosted.topAnchor.constraint(equalTo: topAnchor),
            hosted.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Normal clicks go to the sidebar. While a top tab is dragged, this view receives the drag.
    /// A drag can end anywhere (or be cancelled with Esc); `topTabID` used to stay set, and then
    /// this view swallowed every click and scroll in the sidebar — it looked frozen. When no mouse
    /// button is held down, the drag is over, so clear the stale marker and behave normally again.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if TabDragState.topTabID != nil, NSEvent.pressedMouseButtons == 0 {
            TabDragState.topTabID = nil
            AppLog.write("\(label): cleared a drag that ended outside the sidebar")
        }
        // Scroll wheel events must always reach the ScrollView inside `hosted`.
        guard TabDragState.topTabID != nil,
              NSApp.currentEvent?.type != .scrollWheel else {
            return super.hitTest(point)
        }
        return self
    }

    override func draggingEnded(_ sender: NSDraggingInfo?) {
        TabDragState.topTabID = nil
    }

    private func dragIsOver() -> Bool {
        guard TabDragState.topTabID != nil else { return true }
        guard NSEvent.pressedMouseButtons == 0 else { return false }
        TabDragState.topTabID = nil
        AppLog.write("\(label): cleared a drag that ended outside the sidebar")
        return true
    }

    private func tabID(_ info: NSDraggingInfo) -> String? {
        if let id = TabDragState.topTabID { return id }
        let pb = info.draggingPasteboard
        guard let s = pb.string(forType: .string)
                ?? pb.string(forType: NSPasteboard.PasteboardType(rawValue: "public.utf8-plain-text")),
              s.hasPrefix("tab:") else { return nil }
        return String(s.dropFirst(4))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !dragIsOver() else { return [] }
        AppLog.write("\(label): drop container accepted a top tab")
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragIsOver() ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        tabID(sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let id = tabID(sender) else {
            AppLog.write("\(label): the drop container could not tell which tab was dropped")
            return false
        }
        AppLog.write("\(label): drop container received a tab")
        TabDragState.topTabID = nil
        onTab(id)
        return true
    }
}

extension View {
    func reorderable(_ key: String, dragging: Binding<String?>, isTopTab: Bool = false,
                     externalDrop: ((String) -> Void)? = nil,
                     move: @escaping (String, String) -> Void) -> some View {
        self
            .onDrag {
                AppLog.write("drag: started \(key.split(separator: ":").first ?? "") item")
                if isTopTab { TabDragState.topTabID = String(key.dropFirst(4)) }
                else { TabDragState.topTabID = nil }
                dragging.wrappedValue = key
                return NSItemProvider(object: key as NSString)
            }
            .onDrop(of: [.utf8PlainText], delegate: ReorderDelegate(item: key, dragging: dragging,
                                                            move: move, externalDrop: externalDrop))
    }
}

struct SidebarHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        let label = AppLanguageManager.shared.tr(title)
        if StudioMode.shared.showChrome {
            Text(label).font(.sidebar(10.5, weight: .semibold)).tracking(0.4)
                .foregroundStyle(Color.secondary.opacity(0.85))
                .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 4)
        } else {
            Text(label).font(.sidebar(11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 2)
        }
    }
}

/// Studio's selection look for sidebar rows: a soft accent tint with a hairline edge instead of a
/// solid blue block, plus a faint hover tint. Classic keeps the solid block.
private struct SidebarRowBackground: ViewModifier {
    let selected: Bool
    let studio: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if studio {
            content
                .background(
                    shape.fill(selected ? Color.accentColor.opacity(0.16)
                                        : (hovering ? Color.primary.opacity(0.05) : Color.clear))
                )
                .overlay(shape.strokeBorder(selected ? Color.accentColor.opacity(0.28) : Color.clear, lineWidth: 0.5))
                .onHover { hovering = $0 }
        } else {
            content.background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

struct SidebarRow: View {
    @Environment(AppModel.self) private var model
    let filter: InboxFilter
    let title: String
    var symbol: String? = nil
    var network: String? = nil
    var count: Int? = nil
    var state: String = ""
    var detail: String = ""

    init(filter: InboxFilter, title: String, symbol: String, count: Int?) {
        self.filter = filter; self.title = title; self.symbol = symbol; self.count = count
    }
    init(filter: InboxFilter, title: String, network: String, state: String, detail: String, count: Int? = nil) {
        self.filter = filter; self.title = title; self.network = network; self.state = state; self.detail = detail; self.count = count
    }

    var body: some View {
        let selected = model.filter == filter
        let studio = StudioMode.shared.showChrome
        // Classic draws white on a solid blue block; Studio keeps normal text on a soft tint.
        let onSolid = selected && !studio
        let displayTitle = title.contains("@") ? title : AppLanguageManager.shared.tr(title)
        Button { model.filter = filter } label: {
            HStack(spacing: 8) {
                if let network {
                    NetworkBadge(network: network, size: 16)
                        .fixedSize()
                } else if let symbol {
                    Image(systemName: symbol).font(.sidebar(13)).frame(width: CGFloat(16).z).foregroundStyle(onSolid ? .white : Color.accentColor)
                        .fixedSize()
                }
                Text(displayTitle)
                    .font(.sidebar(13, weight: studio && selected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(title.contains("@") ? .middle : .tail)
                    .frame(minWidth: 0, alignment: .leading)
                Spacer(minLength: 4)
                if let count, count > 0 {
                    Text("\(count)").font(.sidebar(11, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize()
                        .layoutPriority(1)
                        .foregroundStyle(onSolid ? Color.white : (studio && selected ? Color.accentColor : Color.secondary))
                }
                if !state.isEmpty && state != "connected" {
                    StateDot(state: state).fixedSize().help(detail.isEmpty ? state : detail)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(onSolid ? .white : .primary)
            .padding(.horizontal, CGFloat(10).z).padding(.vertical, CGFloat(6).z)
            .snooped(9)
            .modifier(SidebarRowBackground(selected: selected, studio: studio))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(displayTitle)
    }
}

/// A tab that now lives in the sidebar. Same icon, unread badge, sleep marker and text size as the
/// same tab on the top strip; it does not follow the sidebar's smaller/larger text setting.
struct SidebarTabRow: View {
    @Environment(AppModel.self) private var model
    @State private var ig = InstagramProfiles.shared
    let tab: AppTab
    let selected: Bool

    private var asleep: Bool {
        if case .instagram(let id) = tab.filter { return !ig.isLive(id) }
        return false
    }

    var body: some View {
        let studio = StudioMode.shared.showChrome
        let onSolid = selected && !studio
        Button { model.openTab(tab) } label: {
            HStack(spacing: 7) {
                TabIcon(tab: tab)
                    .fixedSize()
                Text(tab.title)
                    .font(.tab(13, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, alignment: .leading)
                Spacer(minLength: 4)
                TabCountBadge(tab: tab, count: model.unread(for: tab), asleep: asleep, selected: onSolid)
                    .fixedSize()
                    .layoutPriority(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(onSolid ? .white : .primary)
            .padding(.horizontal, CGFloat(10).z).padding(.vertical, CGFloat(6).z)
            .snooped(9)
            .modifier(SidebarRowBackground(selected: selected, studio: studio))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(sidebarHelp)
    }

    private var sidebarHelp: String {
        if case .instagram(let id) = tab.filter,
           let p = ig.profiles.first(where: { $0.id == id }) {
            return ig.tabHelp(for: p)
        }
        return "\(tab.title) — drag it to the top bar, or to another place in this list"
    }
}

struct StateDot: View {
    let state: String
    var body: some View {
        Circle()
            .fill(state == "connecting" ? Color.yellow : (state == "connected" ? .green : .orange))
            .frame(width: 7, height: 7)
    }
}
