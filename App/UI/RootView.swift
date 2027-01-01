import AppKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var find = WebFind.shared
    @ObservedObject private var stream = StreamPaneRouter.shared
    /// Which columns the split view shows. Stream's whole-screen player asks for the detail only.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// What the columns were before Stream took the whole screen, so the sidebar returns exactly as
    /// the person left it instead of being forced open.
    @State private var visibilityBeforeImmersive: NavigationSplitViewVisibility = .all
    /// What the columns were before Split View folded the sidebar away; nil while no split is open.
    @State private var visibilityBeforeSplit: NavigationSplitViewVisibility?
    @State private var sidebarAutoFolded = false
    @State private var sidebarToggledDuringSplit = false

    /// Stream's player has the whole screen: no tabs, no sidebar, no banners around the video.
    private var streamImmersive: Bool { stream.fullScreen && model.filter == .stream }
    private var sidebarShown: Bool { model.showSidebar && !streamImmersive }

    /// False only for the first frame of the window.
    @State private var pageReady = AppHome.isTestApp(AppHome.bundleID) && CommandLine.arguments.contains("--whole-first-frame")

    var body: some View {
        // One split view for every layout. Changing tab/filter only swaps the detail content, so
        // the sidebar keeps the exact width the person chose.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            // An empty sidebar column while Stream has the whole screen: macOS collapses it, so the
            // video is not pushed to one side.
            if streamImmersive {
                EmptyView()
            } else {
                Group {
                    if model.compactLayout && model.compactMailSidebar {
                        SidebarDropContainer(label: "compact mail sidebar") { CompactMailSidebar() }
                    } else if !model.compactLayout {
                        SidebarDropContainer { SidebarView() }
                    }
                }
                .navigationSplitViewColumnWidth(min: sidebarShown ? 195 : 0,
                                                ideal: sidebarShown ? max(220, model.sidebarWidth) : 0,
                                                max: sidebarShown ? 560 : 0)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard sidebarShown, width >= 180, width <= 560, abs(width - model.sidebarWidth) > 1 else { return }
                    model.sidebarWidth = width
                }
            }
        } detail: {
            // The first frame is the sidebar and an empty page. macOS lays a new window out several times while
            // it restores the saved size; doing that with an empty page shows everything sooner.
            if !pageReady {
                Color.clear.onAppear { DispatchQueue.main.async { pageReady = true } }
            } else {
            VStack(spacing: 0) {
                if !streamImmersive {
                    // Every tab is in the sidebar: the bar is put away and the page gets its height.
                    if !model.hidesTopBar {
                        StudioTabBar(compact: model.compactLayout)
                            .background(TabBarChromeProbe())
                        Divider()
                    }
                    TabProblemBar()
                    NotifyProblemCard()
                    UpdateCard()
                    WhatsAppCallBanner()
                }
                // Split View never shows the tab you are on twice: StudioSplitWorkspace falls back
                // to the single pane when both sides would be the same.
                if StudioMode.shared.allowSplit, let secondary = StudioMode.shared.splitFilter {
                    StudioSplitWorkspace(secondary: secondary)
                } else {
                    PaneHost(filter: model.filter, showChatList: true)
                }
            }
            // The split view asks for this column's smallest height at almost no width. A message that
            // wraps then answers "one word per line, 2,500 points", and the whole window's contents
            // were laid out that tall: pushed up out of sight, page pop-ups below the screen, no
            // Done button (15 Dec 2026, the "Your turn" bar). The column takes the window's height.
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            .onAppear { LaunchClock.markDrawn("whole screen drawn") }
            }
        }
        .id("main-split")
        // While a tab is dragged and the top bar is put away, the bar comes back on top of the
        // page (nothing moves underneath), so the tab can be dropped on it.
        .overlay(alignment: .top) {
            if model.hidesTopBar && TabDrag.shared.active && !streamImmersive {
                HStack(spacing: 0) {
                    if sidebarShown && columnVisibility != .detailOnly {
                        Color.clear.frame(width: model.sidebarWidth)
                    }
                    VStack(spacing: 0) {
                        StudioTabBar(compact: model.compactLayout)
                            .overlay {
                                Text("Drop here for the top bar")
                                    .font(.app(12, weight: .medium)).foregroundStyle(.secondary)
                                    .allowsHitTesting(false)
                            }
                        Divider()
                    }
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                }
                .allowsHitTesting(false)
            }
        }
        // Tabs kept in the sidebar show on the top bar while the sidebar is away.
        .onChange(of: columnVisibility, initial: true) { _, now in
            let visible = now != .detailOnly && sidebarShown
            if model.sidebarColumnVisible != visible { model.sidebarColumnVisible = visible }
        }
        .onChange(of: sidebarShown) { _, shown in
            let visible = columnVisibility != .detailOnly && shown
            if model.sidebarColumnVisible != visible { model.sidebarColumnVisible = visible }
        }
        .onChange(of: model.sidebarRevealRequest) { _, _ in
            if columnVisibility == .detailOnly { columnVisibility = .all }
        }
        .onChange(of: model.popOutRequest) { _, wanted in
            guard let wanted else { return }
            model.popOutRequest = nil
            if ImageStudioWindow.poppedOut(wanted) { return }
            model.popoutFilter = wanted
            openWindow(id: "tab-popout")
            AppLog.write("window: tab opened separately (dropped on the button)")
        }
        // Whole-screen Stream really is the video: put the sidebar away, and keep it away even if
        // the toolbar's sidebar button is pressed while the player is full screen.
        .onChange(of: streamImmersive) { wasImmersive, immersive in
            if AppHome.isTestApp(AppHome.bundleID),
               CommandLine.arguments.contains("--check-stream-chrome") {
                AppLog.write("check chrome: root immersive=\(immersive) filter=\(model.filter)")
            }
            if immersive {
                if !wasImmersive { visibilityBeforeImmersive = columnVisibility }
                columnVisibility = .detailOnly
            } else {
                columnVisibility = visibilityBeforeImmersive
            }
        }
        // Split View needs the width: fold the mail sidebar away while it is open and bring it back
        // as it was when it closes — unless the user explicitly reopened/changed it while split was open.
        .onChange(of: StudioMode.shared.allowSplit && StudioMode.shared.splitFilter != nil) { _, splitOpen in
            guard !streamImmersive else { return }
            if splitOpen {
                if visibilityBeforeSplit == nil { visibilityBeforeSplit = columnVisibility }
                sidebarToggledDuringSplit = false
                if columnVisibility != .detailOnly {
                    sidebarAutoFolded = true
                    columnVisibility = .detailOnly
                    AppLog.write("studio: split opened, sidebar folded away to make room")
                }
            } else {
                sidebarAutoFolded = false
                if let previous = visibilityBeforeSplit {
                    visibilityBeforeSplit = nil
                    if !sidebarToggledDuringSplit && columnVisibility != previous {
                        columnVisibility = previous
                        AppLog.write("studio: split closed, sidebar restored")
                    }
                }
                sidebarToggledDuringSplit = false
            }
        }
        .onChange(of: columnVisibility) { _, shown in
            if AppHome.isTestApp(AppHome.bundleID),
               CommandLine.arguments.contains("--check-stream-chrome") {
                AppLog.write("check chrome: columnVisibility=\(String(describing: shown)) immersive=\(streamImmersive)")
            }
            if streamImmersive, shown != .detailOnly {
                columnVisibility = .detailOnly
                return
            }
            if StudioMode.shared.allowSplit && StudioMode.shared.splitFilter != nil {
                if sidebarAutoFolded && shown == .detailOnly {
                    sidebarAutoFolded = false
                } else if !sidebarAutoFolded {
                    sidebarToggledDuringSplit = true
                }
            }
        }
        .onAppear {
            if streamImmersive {
                visibilityBeforeImmersive = columnVisibility
                columnVisibility = .detailOnly
            }
        }
        // Leaving Stream must never leave the tabs and sidebar hidden. The player also tells us
        // when it is done, but this covers the case where it went away without saying so.
        .onChange(of: model.filter) { _, newFilter in
            if newFilter != .stream { stream.setFullScreen(false) }
            stream.reconcile()
        }
        .onChange(of: stream.fullScreen) { _, _ in stream.reconcile() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Coming back to Frequency is a safe moment to repair a screen that got stuck.
            // Closing another app (including the empty test app) was leaving the previous
            // site drawn under the tab you are on.
            stream.reconcile()
            if let win = NSApp.mainWindow {
                PageLayerRepair.repair(window: win, filter: model.filter)
            }
        }
        // Four separate groups so macOS spaces them apart (on Liquid Glass each gets its own
        // piece of glass) instead of one crammed row. Groups with nothing to show are left out.
        .toolbar {
            if !streamImmersive && StudioToolbarStatus.hasContent(model: model) {
                ToolbarItemGroup { StudioToolbarStatus() }
            }
            if !streamImmersive && StudioToolbarContextual.hasContent(model: model) {
                ToolbarItemGroup { StudioToolbarContextual() }
            }
            if !streamImmersive {
                ToolbarItemGroup { StudioToolbarNavigate() }
                ToolbarItemGroup {
                    MainToolbarButtons { filter in
                        if ImageStudioWindow.poppedOut(filter) { return }
                        model.popoutFilter = filter
                        openWindow(id: "tab-popout")
                        AppLog.write("window: tab opened separately")
                    }
                }
            }
        }
        .toolbar(streamImmersive ? .hidden : .visible, for: .windowToolbar)
        .background {
            MainWindowAnchor(immersive: streamImmersive)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) { NoticeBanner() }
        .onAppear { if model.tabsMode { model.ensureTabFilter() } }
        .onAppear { MainWindow.openAction = openWindow } // notifications can reopen the window after it's closed
        // If macOS ever rebuilds the whole window (everything goes blank and comes back), the log says so.
        .onAppear { MainWindow.viewAppeared() }
        .onDisappear { MainWindow.viewDisappeared() }
        .overlay(alignment: .top) {
            if find.open { WebFindBar() }
        }
        .overlay(alignment: .top) {
            if model.paletteOpen {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.2).ignoresSafeArea().onTapGesture { model.paletteOpen = false }
                    CommandPalette().padding(.top, 80)
                }
            }
        }
        .overlay { LockOverlay() }
        .environment(\.openURL, OpenURLAction { url in
            model.openLink(url)
            return .handled
        })
        .background {
            // Esc: clear search → cancel reply → leave the open chat/email.
            Button("") {
                if model.paletteOpen { model.paletteOpen = false }
                else if find.open { find.close() }
                else if !model.searchText.isEmpty { model.searchText = "" }
                else if let id = model.selectedChatID, model.replyingTo[id] != nil { model.replyingTo[id] = nil }
                else { model.selectedChatID = nil; VideoPlayback.shared.stop() }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .sheet(item: Binding(get: { model.playingVideo }, set: { model.playingVideo = $0 })) { url in
            VideoPlayerSheet(url: url)
        }
        .alert("Frequency couldn't start", isPresented: .constant(model.startupError != nil)) {
            Button("Quit") { NSApp.terminate(nil) }
        } message: {
            Text(model.startupError ?? "")
        }
    }
}

/// Anchors Frequency's main `NSWindow` so Stream fullscreen only hides chrome on this window,
/// disables native NSWindow tabbing (which corrupts `NavigationSplitView` top safe areas), and
/// keeps toolbar visibility and split-view layout healthy across fullscreen and resize transitions.
private struct MainWindowAnchor: NSViewRepresentable {
    let immersive: Bool

    func makeNSView(context: Context) -> MainWindowAnchorView {
        let view = MainWindowAnchorView()
        view.immersive = immersive
        return view
    }

    func updateNSView(_ view: MainWindowAnchorView, context: Context) {
        let wasImmersive = view.immersive
        view.immersive = immersive
        let changed = wasImmersive != immersive
        if changed || view.needsWindowSync {
            view.syncWindow()
        }
        guard changed else { return }
        // NavigationSplitView updates the window toolbar asynchronously when columnVisibility
        // flips to .detailOnly, so re-sync after its layout turn as well.
        DispatchQueue.main.async { [weak view] in view?.syncWindow() }
        if immersive && !wasImmersive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak view] in view?.syncWindow() }
        }
        if wasImmersive && !immersive {
            view.scheduleRelayout()
        }
    }

    static func dismantleNSView(_ view: MainWindowAnchorView, coordinator: ()) {
        view.teardown()
    }
}

@MainActor
private final class MainWindowAnchorView: NSView {
    var immersive = false
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []

    var needsWindowSync: Bool {
        guard let win = window ?? observedWindow else { return false }
        if StreamPaneRouter.shared.mainWindow !== win { return true }
        if win.tabbingMode != .disallowed { return true }
        if let toolbar = win.toolbar, toolbar.isVisible != !immersive { return true }
        return false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let win = window {
            StreamPaneRouter.shared.mainWindow = win
            installObservers(for: win)
            syncWindow()
            if win.toolbar == nil {
                DispatchQueue.main.async { [weak self] in self?.syncWindow() }
            }
        }
    }

    func teardown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let win = observedWindow, StreamPaneRouter.shared.mainWindow === win {
            StreamPaneRouter.shared.mainWindow = nil
        }
        observedWindow = nil
    }

    private func installObservers(for win: NSWindow) {
        guard observedWindow !== win else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        observedWindow = win
        let nc = NotificationCenter.default
        for name in [NSWindow.didEnterFullScreenNotification,
                     NSWindow.didExitFullScreenNotification,
                     NSWindow.didEndLiveResizeNotification,
                     NSWindow.didBecomeKeyNotification] {
            observers.append(nc.addObserver(forName: name, object: win, queue: .main) { [weak self] note in
                let exited = note.name == NSWindow.didExitFullScreenNotification
                MainActor.assumeIsolated {
                    self?.syncWindow()
                    if exited { self?.scheduleRelayout() }
                }
            })
        }
        observers.append(nc.addObserver(forName: NSWindow.didResizeNotification, object: win, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.needsWindowSync else { return }
                self.syncWindow()
            }
        })
    }

    func syncWindow() {
        guard let win = window ?? observedWindow else { return }
        if StreamPaneRouter.shared.mainWindow !== win {
            StreamPaneRouter.shared.mainWindow = win
        }
        if win.tabbingMode != .disallowed {
            win.tabbingMode = .disallowed
        }
        let wantToolbar = !immersive
        if let toolbar = win.toolbar, toolbar.isVisible != wantToolbar {
            toolbar.isVisible = wantToolbar
            win.contentView?.needsLayout = true
        }
    }

    func scheduleRelayout() {
        guard let win = window ?? observedWindow else { return }
        win.contentView?.needsLayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let win = self.window ?? self.observedWindow else { return }
            if win.tabbingMode != .disallowed { win.tabbingMode = .disallowed }
            if !self.immersive, win.toolbar?.isVisible == false {
                win.toolbar?.isVisible = true
            }
            win.contentView?.needsLayout = true
            win.contentView?.layoutSubtreeIfNeeded()
        }
    }
}

extension InboxFilter {
    /// Filters that take over the whole detail column (no chat list beside them).
    var isFullPane: Bool {
        switch self {
        case .instagram, .webPage(_), .youtube, .stream, .history, .imageStudio: return true
        default: return false
        }
    }
}

/// One place that decides which pane a filter shows. The main window and popped-out windows use
/// the same view, so a tab looks identical wherever it is.
struct PaneHost: View {
    @Environment(AppModel.self) private var model
    let filter: InboxFilter
    var showChatList = false
    /// The primary side of Split View: the chat list shrinks to a 64-pt avatar rail.
    var inSplit = false
    /// In Split View, the person expanded the rail back to a (narrower) full chat list.
    var primaryListExpanded = false
    var onTogglePrimaryList: (() -> Void)? = nil

    var body: some View {
        Group {
            switch filter {
            case .instagram(let id):
                InstagramPane(profileID: id).id(id).snooped(12)
            case .webPage(let id):
                BrowserPane(tabID: id).id(id).snooped(12)
            case .youtube:
                YouTubePane().snooped(12)
            case .stream:
                StreamPane().snooped(12)
            case .history:
                BrowserHistoryPane().snooped(12)
            case .imageStudio:
                ImageStudioView(inTab: true).snooped(12)
            default:
                if !showChatList {
                    ChatDetailPane()
                } else if !inSplit {
                    HSplitView {
                        ChatListView().frame(minWidth: 260, idealWidth: 310, maxWidth: 400)
                        ChatDetailPane().frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if !primaryListExpanded {
                    HStack(spacing: 0) {
                        StudioSplitChatRail(onExpand: { onTogglePrimaryList?() })
                        Divider()
                        ChatDetailPane().frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    HSplitView {
                        VStack(spacing: 0) {
                            splitListCollapseBar
                            Divider()
                            ChatListView()
                        }
                        .frame(minWidth: 250, idealWidth: 270, maxWidth: 330)
                        ChatDetailPane().frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Slim bar above the expanded chat list in Split View: folds it back to the avatar rail.
    private var splitListCollapseBar: some View {
        Button { onTogglePrimaryList?() } label: {
            HStack(spacing: 6) {
                Image(systemName: "sidebar.left").font(.system(size: 11, weight: .medium))
                Text("Fold to avatars").font(.system(size: 11, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.left.2").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Fold the chat list back to a slim column of avatars")
    }
}

/// A tab opened in its own window. It keeps its own local filter, so switching the main window does
/// not yank the popped-out tab away.
struct PopoutView: View {
    @Environment(AppModel.self) private var model
    @State private var filter: InboxFilter = .all

    var body: some View {
        PaneHost(filter: filter, showChatList: true)
            .overlay { LockOverlay() }
            .environment(\.openURL, OpenURLAction { url in
                model.openLink(url)
                return .handled
            })
            .onAppear { takeRequestedTab() }
            // The window can already be open when you right-click another tab. Watch the request,
            // not just first appearance, so "Open in Separate Window" always switches the page.
            .onChange(of: model.popoutFilter) { _, _ in takeRequestedTab() }
    }

    private func takeRequestedTab() {
        if let f = model.popoutFilter {
            filter = f
            model.popoutFilter = nil
            AppLog.write("window: tab opened separately")
        }
    }
}

struct ChatDetailPane: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let chat = model.selectedChat {
            if chat.kind == "mail_thread" {
                MailThreadView(chat: chat).id(chat.id)
            } else {
                ConversationView(chat: chat).id(chat.id)
            }
        } else {
            EmptyStateView()
        }
    }
}

struct EmptyStateView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if StudioMode.shared.showMissionControl {
            StudioEmptyStateView()
        } else {
            classicEmptyState
        }
    }

    private var classicEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right").font(.app(40)).foregroundStyle(.tertiary)
            Text(model.workMode ? "Work Mode is on" : "No chat selected").font(.title3).foregroundStyle(.secondary)
            if let a = model.accounts.first(where: { $0.state == "needs_login" || $0.state == "error" }),
               !model.tabBarShowsProblem(for: a.network) {
                AccountProblemView(account: a)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

struct AccountProblemView: View {
    @Environment(AppModel.self) private var model
    let account: Account
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(Networks.name(account.network)) needs attention", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            Text(account.network == "fanvue" ? FanvueLogin.notice(fallback: account.stateDetail) : account.stateDetail)
                .font(.callout).foregroundStyle(.secondary)
            if account.network == "imessage" && account.state == "needs_login" {
                FullDiskAccessSteps()
            } else if account.network == "fanvue" && account.state == "needs_login" {
                Button("Sign In to Fanvue Again") { FanvueLogin.start(model: model) }.buttonStyle(.borderedProminent)
            } else {
                Button("Try Again") { model.refreshAccounts([account.id]) }
            }
        }
        .padding(12)
        .frame(width: 440, alignment: .leading) // fixed width: never measured at ~0 width (that made it 4,000 pt tall)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct NoticeBanner: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let n = model.notice {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
                Text(n).font(.callout)
                if let id = model.undoMessageID {
                    Button("Undo") { model.cancelQueued(id); model.undoMessageID = nil; model.notice = "Not sent. It's deleted." }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                Button { model.notice = nil; model.undoMessageID = nil } label: { Image(systemName: "xmark").font(.caption) }.buttonStyle(.plain)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 16)
            .task(id: n) {
                let secs = model.undoMessageID != nil ? Double(UserDefaults.standard.object(forKey: "mail.undoSeconds") as? Int ?? 10) : 6
                try? await Task.sleep(for: .seconds(secs))
                if model.notice == n { model.notice = nil; model.undoMessageID = nil }
            }
        }
    }
}


struct FullDiskAccessSteps: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.hasFullDiskAccess {
                Text("Access is on. Relaunch Frequency so iMessage can use it.").font(.callout)
                Button("Relaunch Frequency") { model.relaunch() }.buttonStyle(.borderedProminent)
            } else {
                Text("""
                1. Click **Open Settings**. In Full Disk Access, remove any old "Frequency" entry (select it, click –).
                2. Click **Show App**, then drag Frequency from that Finder window into the list, and switch it on.
                3. Click **Relaunch Frequency**.
                """).font(.callout)
                HStack {
                    Button("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                    }
                    Button("Show App") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    Button("Relaunch Frequency") { model.relaunch() }
                }
                Text("Running from: \(Bundle.main.bundlePath)").font(.caption2).foregroundStyle(.tertiary).textSelection(.enabled)
            }
        }
        .task {
            while !Task.isCancelled {
                model.hasFullDiskAccess = AppModel.probeFullDiskAccess()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// Tabs mode: a slim warning under the tabs when the open tab's account needs you (signed out, error).
struct TabProblemBar: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if case .network(let n) = model.filter,
           let a = model.accounts.first(where: { $0.network == n && $0.enabled && ($0.state == "needs_login" || $0.state == "error") }) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                if n == "fanvue" && a.state == "needs_login" {
                    Text(FanvueLogin.notice(fallback: a.stateDetail)).font(.app(12))
                    Spacer(minLength: 8)
                    Button("Sign In Again") { FanvueLogin.start(model: model) }.buttonStyle(.borderedProminent).controlSize(.small)
                } else {
                    Text(a.state == "needs_login" ? "\(Networks.name(n)) signed you out" : "\(Networks.name(n)) isn't syncing right now")
                        .font(.app(12, weight: .semibold))
                    Text(a.stateDetail).font(.app(11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        .help(a.stateDetail)
                    Spacer(minLength: 8)
                    Button("Try Again") { model.refreshAccounts([a.id]) }.controlSize(.small)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.orange.opacity(0.1))
            Divider()
        }
    }
}
