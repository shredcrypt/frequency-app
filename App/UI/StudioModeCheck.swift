import AppKit
import SwiftUI

/// Test app only (`--check-studio-mode` and `--capture-visuals <dir>`):
/// 1. Offscreen end-to-end verification of Settings, Studio always-on, Mission Control start
///    page, ⌘L address bar focus, and Split View duplicate-pane prevention + swap/close lifecycle.
/// 2. Offscreen high-DPI visual PNG capture at `1470×857` + `uiScale = 1.4` for pixel inspection.
@MainActor
enum StudioModeCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        if AICardCheck.runIfAsked() || AIDraftFlowCheck.runIfAsked() { return }
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--capture-visuals"), args.indices.contains(idx + 1) {
            let outDir = args[idx + 1]
            NSApp.setActivationPolicy(.accessory)
            Task { await captureVisuals(outputDir: outDir) }
            return
        }
        guard args.contains("--check-studio-mode") else { return }
        NSApp.setActivationPolicy(.accessory)
        Task { await run() }
    }

    private static func hideNonCheckWindows() {
        for w in NSApp.windows {
            let id = w.identifier?.rawValue ?? ""
            if !id.hasPrefix("studio-") && !id.hasPrefix("main-studio-check") {
                w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
                w.orderOut(nil)
            }
        }
    }

    private static func run() async {
        hideNonCheckWindows()
        var failures: [String] = []
        let previousSplit = StudioMode.shared.splitFilter

        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            let suffix = detail.isEmpty ? "" : " (\(detail))"
            AppLog.write("check studio: \(ok ? "PASS" : "FAIL") \(name)\(suffix)")
            if !ok { failures.append("\(name)\(suffix)") }
        }

        // 1. Studio is always on, Settings search + SettingsWindow resizable check
        check("studio_always_on", StudioMode.shared.on && StudioMode.shared.isActive)

        let studioMatch = SettingsSearch.matches("studio").first
        let ytMatch = SettingsSearch.matches("youtube").first
        let keepMatch = SettingsSearch.matches("keep loaded browser").first
        check("settings_search_studio",
              studioMatch == SettingsIndex.studioMode && ytMatch != nil && keepMatch == SettingsIndex.browserKeepAll,
              "studio=\(studioMatch?.id ?? "nil") yt=\(ytMatch?.id ?? "nil") keep=\(keepMatch?.id ?? "nil")")

        // Verify SettingsView instantiates & SettingsWindow configures a resizable window offscreen.
        let settingsHost = NSHostingController(rootView: SettingsView().environment(AppModel.shared))
        let settingsWin = NSWindow(contentViewController: settingsHost)
        settingsWin.identifier = NSUserInterfaceItemIdentifier("studio-settings-check")
        settingsWin.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        settingsWin.titlebarAppearsTransparent = true
        settingsWin.titleVisibility = .hidden
        settingsWin.isReleasedWhenClosed = false
        settingsWin.minSize = NSSize(width: 820, height: 580)
        settingsWin.setContentSize(NSSize(width: 920, height: 680))
        settingsWin.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        settingsWin.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(250))
        let settingsOK = settingsWin.styleMask.contains(.resizable)
            && settingsWin.minSize.width >= 820
            && settingsWin.frame.width >= 820
            && settingsWin.frame.height >= 580
        check("settings_window_resizable", settingsOK,
              "size=\(Int(settingsWin.frame.width))x\(Int(settingsWin.frame.height))")
        settingsWin.contentViewController = nil
        settingsWin.close()

        // 2. Mount RootView in an offscreen window
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1180, height: 760),
                           styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("main-studio-check")
        win.title = "Frequency"
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(AppModel.shared))
        win.orderFront(nil)

        func cleanupRun() {
            StudioMode.shared.splitFilter = previousSplit
            win.contentView = nil
            win.close()
        }
        defer { cleanupRun() }
        try? await Task.sleep(for: .milliseconds(450))
        hideNonCheckWindows()

        // 3. New blank tab in Studio Mode: verifies Mission Control start page + address bar autofocus + ⌘L
        AppModel.shared.newBrowserTab()
        let blankTabID: String? = {
            if case .webPage(let id) = AppModel.shared.filter { return id }
            return nil
        }()
        var addressFocused = false
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(50))
            if let field = findAddressField(in: win.contentView), field.isFocusedInWindow {
                addressFocused = true
                break
            }
        }
        let tabObj = blankTabID.flatMap { id in BrowserModel.shared.tabs.first { $0.id == id } }
        let addrEmpty = tabObj?.address.isEmpty == true
        let noView = blankTabID.map { BrowserModel.shared.view(for: $0) == nil } == true
        let missionEnabled = StudioMode.shared.showMissionControl
        let hasStartView = hasStartPageView(in: win.contentView)
        let startPageActive = tabObj != nil && addrEmpty && noView && missionEnabled && hasStartView
        check("studio_new_tab_start_page_and_autofocus",
              blankTabID != nil && addressFocused && startPageActive,
              "tab=\(blankTabID ?? "nil") focused=\(addressFocused) startPage=\(startPageActive) [tabObj=\(tabObj != nil), addrEmpty=\(addrEmpty), noView=\(noView), mission=\(missionEnabled), startView=\(hasStartView)]")

        win.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(100))
        let cmdLOK = AppModel.shared.focusAddressBar(in: win)
        var cmdLFocused = false
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            if let field = findAddressField(in: win.contentView), field.isFocusedInWindow {
                cmdLFocused = true
                break
            }
        }
        check("studio_cmd_l_focus", cmdLOK && cmdLFocused)

        // 4. Split View lifecycle: open smart split, reject duplicate filter, swap sides, close cleanly
        let initialPrimary = AppModel.shared.filter
        StudioMode.shared.toggleSmartSplit(primary: initialPrimary)
        try? await Task.sleep(for: .milliseconds(250))
        // A chat or mail list always goes on the left, so the page we were on may land on either side.
        // It must be on one of them, with something else beside it.
        let firstSplit = StudioMode.shared.splitFilter
        let splitOpened = firstSplit != nil && firstSplit != AppModel.shared.filter
            && (firstSplit == initialPrimary || AppModel.shared.filter == initialPrimary)
        check("studio_split_opened", splitOpened,
              "was=\(initialPrimary) left=\(AppModel.shared.filter) right=\(String(describing: firstSplit))")

        StudioMode.shared.openSplit(AppModel.shared.filter)
        try? await Task.sleep(for: .milliseconds(100))
        check("studio_split_prevents_duplicate",
              StudioMode.shared.splitFilter != nil && StudioMode.shared.splitFilter != AppModel.shared.filter)

        let beforeSwapPrimary = AppModel.shared.filter
        let beforeSwapSecondary = StudioMode.shared.splitFilter
        StudioMode.shared.swapSplitSides()
        try? await Task.sleep(for: .milliseconds(200))
        let swappedOK = beforeSwapSecondary != nil
            && AppModel.shared.filter == beforeSwapSecondary
            && StudioMode.shared.splitFilter == beforeSwapPrimary
        check("studio_split_swap", swappedOK)

        StudioMode.shared.closeSplit()
        try? await Task.sleep(for: .milliseconds(150))
        check("studio_split_closed", StudioMode.shared.splitFilter == nil)

        // Cleanup temporary test tab(s)
        if let blankTabID { BrowserModel.shared.close(blankTabID) }
        for extra in BrowserModel.shared.tabs { BrowserModel.shared.close(extra.id) }

        if failures.isEmpty {
            AppLog.write("check studio: ALL PASSED")
        } else {
            AppLog.write("check studio: FAILED [\(failures.joined(separator: ", "))]")
        }
        cleanupRun()
        NSApp.terminate(nil)
    }

    // MARK: - Offscreen Visual Capture (`--capture-visuals <dir>`)

    private static func captureVisuals(outputDir: String) async {
        hideNonCheckWindows()
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let model = AppModel.shared
        let studio = StudioMode.shared
        let ai = AIDrafts.shared
        let browser = BrowserModel.shared

        // Save state to restore on exit
        let savedScale = model.uiScale
        let savedCompact = model.compactLayout
        let savedTabsMode = model.tabsMode
        let savedCompactMail = model.compactMailSidebar
        let savedFilter = model.filter
        let savedSelected = model.selectedChatID
        let savedChats = model.chats
        let savedMessages = model.messages
        let savedAccounts = model.accounts
        let savedUnread = model.unreadTotal
        let savedHasKey = ai.hasKey
        let savedNetworks = ai.networks
        let savedDrafts = ai.drafts
        let savedTabs = browser.tabs
        let savedActiveID = browser.activeID
        let savedSplit = studio.splitFilter
        let savedExpanded = studio.splitPrimaryListExpanded
        let savedSpace = studio.activeSpace
        let savedChatFilter = studio.chatFilter
        let savedSettingsTab = UserDefaults.standard.string(forKey: "settings.tab")
        let splitFramesKey = "NSSplitView Subview Frames main, SidebarNavigationSplitView"
        let savedSplitFrames = UserDefaults.standard.object(forKey: splitFramesKey)
        UserDefaults.standard.removeObject(forKey: splitFramesKey)

        let blankID = "visual-blank-\(UUID().uuidString)"
        let ytID = "visual-yt-\(UUID().uuidString)"
        var mainWin: NSWindow?

        func restoreVisualState() {
            if let mainWin {
                mainWin.contentView = nil
                mainWin.close()
            }
            YouTubeBrowser.discard(ytID)
            studio.splitFilter = savedSplit
            studio.splitPrimaryListExpanded = savedExpanded
            studio.activeSpace = savedSpace
            studio.chatFilter = savedChatFilter
            model.uiScale = savedScale
            model.compactLayout = savedCompact
            model.tabsMode = savedTabsMode
            model.compactMailSidebar = savedCompactMail
            model.accounts = savedAccounts
            model.filter = savedFilter
            model.chats = savedChats
            model.selectedChatID = savedSelected
            model.messages = savedMessages
            model.unreadTotal = savedUnread
            ai.hasKey = savedHasKey
            ai.networks = savedNetworks
            ai.drafts = savedDrafts
            browser.restoreSession(tabs: savedTabs, activeID: savedActiveID)
            if let savedSettingsTab {
                UserDefaults.standard.set(savedSettingsTab, forKey: "settings.tab")
            } else {
                UserDefaults.standard.removeObject(forKey: "settings.tab")
            }
            if let savedSplitFrames {
                UserDefaults.standard.set(savedSplitFrames, forKey: splitFramesKey)
            } else {
                UserDefaults.standard.removeObject(forKey: splitFramesKey)
            }
            UserDefaults.standard.synchronize()
        }

        // Apply a small compact config: 1470x857, uiScale = 1.4, compact + tabsMode + compact mail sidebar
        model.uiScale = 1.4
        model.compactLayout = true
        model.tabsMode = true
        model.compactMailSidebar = true
        studio.activeSpace = .all
        studio.chatFilter = .all

        let mockAccounts: [Account] = [
            Account(id: 901, network: "signal", remoteID: "+15550101", displayName: "Signal", space: "work", enabled: true, state: "connected", stateDetail: ""),
            Account(id: 902, network: "fanvue", remoteID: "creator", displayName: "Fanvue", space: "work", enabled: true, state: "connected", stateDetail: ""),
            Account(id: 903, network: "whatsapp", remoteID: "+15550102", displayName: "WhatsApp", space: "personal", enabled: true, state: "connected", stateDetail: ""),
            Account(id: 904, network: "gmail", remoteID: "work@example.com", displayName: "work@example.com", space: "work", enabled: true, state: "connected", stateDetail: ""),
        ]

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        let chatID: Int64 = 9901
        let mockChats: [ChatRow] = [
            ChatRow(id: chatID, accountID: 901, network: "signal", kind: "dm", title: "Thomas Greene",
                    lastTS: nowMS - 120_000, lastPreview: "Yes, sunny all day. The tent is dry again.",
                    lastSender: "Thomas", lastFromMe: false, unread: 0, markedUnread: false,
                    pinned: true, archived: false, mutedUntil: 0, lowPriority: false, space: "work", draft: ""),
            ChatRow(id: 9902, accountID: 901, network: "signal", kind: "dm", title: "Oliver",
                    lastTS: nowMS - 180_000, lastPreview: "The tickets are cheaper than I thought they would be",
                    lastSender: "Oliver", lastFromMe: false, unread: 1, markedUnread: false,
                    pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "work", draft: ""),
            ChatRow(id: 9903, accountID: 901, network: "signal", kind: "dm", title: "Robert",
                    lastTS: nowMS - 3600_000, lastPreview: "Sounds great, catch up soon",
                    lastSender: "Robert", lastFromMe: true, unread: 1, markedUnread: false,
                    pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "personal", draft: ""),
            ChatRow(id: 9904, accountID: 901, network: "signal", kind: "dm", title: "Dan",
                    lastTS: nowMS - 86_400_000, lastPreview: "Be safe!",
                    lastSender: "Me", lastFromMe: true, unread: 0, markedUnread: false,
                    pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "work", draft: ""),
        ]

        let mockMessages: [MessageRow] = [
            MessageRow(id: 1, chatID: chatID, remoteID: "r1", senderName: "", isFromMe: true, ts: nowMS - 900_000,
                       kind: "text", body: "How is the weather today", replyTo: nil, status: "read", queuedUntil: 0, reactions: [], error: ""),
            MessageRow(id: 2, chatID: chatID, remoteID: "r2", senderName: "", isFromMe: true, ts: nowMS - 720_000,
                       kind: "text", body: "A good two person tent is about 200", replyTo: nil, status: "read", queuedUntil: 0, reactions: [], error: ""),
            MessageRow(id: 3, chatID: chatID, remoteID: "r3", senderName: "", isFromMe: true, ts: nowMS - 600_000,
                       kind: "text", body: "Have a look at the camping shop, they may even let you rent one for the weekend?",
                       replyTo: nil, status: "read", queuedUntil: 0, reactions: [], error: ""),
            MessageRow(id: 4, chatID: chatID, remoteID: "r4", senderName: "Thomas", isFromMe: false, ts: nowMS - 120_000,
                       kind: "text", body: "Yes, sunny all day. The tent is dry again now, so we can leave on Friday",
                       replyTo: nil, status: "read", queuedUntil: 0, reactions: [], error: ""),
        ]

        browser.tabs = [
            BrowserTab(id: ytID, title: "How to pitch a tent - YouTube",
                       address: "https://www.youtube.com/watch?v=5Bn...", pinned: false, unloaded: false,
                       separateData: false, privatePage: false, profile2: true, idleSeconds: 0, leanTube: true),
            BrowserTab(id: blankID, title: "New page", address: "", unloaded: false, profile2: false, leanTube: false),
        ]
        browser.activeID = ytID

        ai.hasKey = true
        ai.networks = ["signal", "fanvue", "whatsapp"]
        ai.drafts = [
            chatID: AIDraft(
                chatID: chatID,
                text: "oh nice!! Friday works, I'll bring the stove",
                model: "google/gemma-4-26b-a4b-it:free",
                title: "Thomas Greene",
                sender: "Thomas",
                message: mockMessages.last?.body ?? "",
                context: 50,
                latencyMs: 1350,
                feedbackCount: 3,
                tone: ""
            ),
            9902: AIDraft(
                chatID: 9902,
                text: "nice, which day did you look at?",
                model: "nvidia/nemotron-3.5-lightning:free",
                context: 30,
                latencyMs: 1120
            ),
        ]

        func seedChatState(split: InboxFilter?, expanded: Bool) {
            model.accounts = mockAccounts
            model.filter = .network("signal")
            model.chats = mockChats
            model.selectedChatID = chatID
            model.messages = mockMessages
            model.unreadTotal = 2
            studio.splitPrimaryListExpanded = expanded
            studio.splitFilter = split
        }

        // Wait for app startup core events before mounting visuals
        try? await Task.sleep(for: .milliseconds(500))
        hideNonCheckWindows()

        let win = NSWindow(
            contentRect: NSRect(x: -40_000, y: -40_000, width: 1470, height: 857),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        win.identifier = NSUserInterfaceItemIdentifier("studio-visual-main")
        win.title = "Frequency"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(model))
        win.setContentSize(NSSize(width: 1470, height: 857))
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
        mainWin = win

        var captured = 0

        // 1. Split View (64pt compact avatar rail + Signal chat + YouTube toolbar)
        seedChatState(split: .webPage(ytID), expanded: false)
        try? await Task.sleep(for: .milliseconds(750))
        hideNonCheckWindows()
        if captureWindow(win, to: outURL.appendingPathComponent("01-split-chat-youtube.png")) { captured += 1 }

        // 2. Split View with expanded chat list + Filter bar
        seedChatState(split: .webPage(ytID), expanded: true)
        try? await Task.sleep(for: .milliseconds(650))
        hideNonCheckWindows()
        if captureWindow(win, to: outURL.appendingPathComponent("02-split-chat-expanded-list.png")) { captured += 1 }

        // 3. Normal non-Split full chat with Mail Sidebar + Chat List + Filter bar + Conversation
        seedChatState(split: nil, expanded: false)
        try? await Task.sleep(for: .milliseconds(650))
        hideNonCheckWindows()
        if captureWindow(win, to: outURL.appendingPathComponent("03-normal-chat-full.png")) { captured += 1 }

        // 4. Browser Mission Control Start Page + Studio Toolbar
        studio.splitFilter = nil
        model.accounts = mockAccounts
        model.unreadTotal = 2
        model.filter = .webPage(blankID)
        win.title = "Camping list"
        win.titleVisibility = .visible
        AgentActivity.shared.update("Opening Fansly 1…")
        try? await Task.sleep(for: .milliseconds(450))
        hideNonCheckWindows()
        if captureWindow(win, to: outURL.appendingPathComponent("04-browser-home-toolbar.png")) { captured += 1 }

        // Image Studio as a tab: full width, then squeezed beside a chat.
        ImageStudioWindow.hiddenForCheck = true
        ImageStudioWindow.show()
        let demo = ImageStudioHistoryItem.forCheck
        ImageStudioStore.shared.history = [demo]
        ImageStudioStore.shared.selectedItemID = demo.id
        ImageStudioStore.shared.currentImage = demo.image
        ImageStudioStore.shared.currentSourceImage = demo.sourceImage
        try? await Task.sleep(for: .milliseconds(600))
        if captureWindow(win, to: outURL.appendingPathComponent("07-image-studio-tab.png")) { captured += 1 }
        model.filter = .network("signal")
        studio.openSplit(.imageStudio)
        try? await Task.sleep(for: .milliseconds(600))
        if captureWindow(win, to: outURL.appendingPathComponent("08-image-studio-split.png")) { captured += 1 }
        studio.closeSplit()
        model.closeImageStudioTab()
        ImageStudioWindow.hiddenForCheck = false
        AgentActivity.shared.update(nil)
        win.title = "Frequency"
        win.titleVisibility = .hidden

        // 5. Settings Window (920x680) on Studio Mode tab
        UserDefaults.standard.set("Studio Mode", forKey: "settings.tab")
        let sWin = NSWindow(
            contentRect: NSRect(x: -40_000, y: -40_000, width: 920, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        sWin.identifier = NSUserInterfaceItemIdentifier("studio-visual-settings")
        sWin.titlebarAppearsTransparent = true
        sWin.titleVisibility = .hidden
        sWin.appearance = NSAppearance(named: .darkAqua)
        sWin.isReleasedWhenClosed = false
        sWin.contentView = NSHostingView(rootView: SettingsView().environment(model))
        sWin.setContentSize(NSSize(width: 920, height: 680))
        sWin.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        sWin.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(450))
        hideNonCheckWindows()
        if captureWindow(sWin, to: outURL.appendingPathComponent("05-settings-studio.png")) { captured += 1 }
        sWin.contentView = nil
        sWin.close()

        // 6. AI Overlay Card snapshot (offscreen window — never pops live OverlayPanel on screen)
        let card = OverlayCard(
            id: chatID,
            title: "Oliver",
            network: "signal",
            isGroup: false,
            messages: [
                OverlayMsg(id: 101, sender: "Oliver", text: "The tickets are cheaper than I thought they would be", ts: nowMS - 60_000),
            ],
            draft: "nice, which day did you look at?",
            userEdited: false,
            originalDraft: "nice, which day did you look at?",
            draftModel: "google/gemma-4-26b-a4b-it:free",
            draftTone: "",
            draftState: .ready("gemma-4-26b-a4b-it · 1.4s · learned · 50 msgs"),
            sendState: .idle
        )
        let cWin = NSWindow(
            contentRect: NSRect(x: -40_000, y: -40_000, width: 456, height: 340),
            styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        cWin.identifier = NSUserInterfaceItemIdentifier("studio-visual-card")
        cWin.appearance = NSAppearance(named: .darkAqua)
        cWin.isReleasedWhenClosed = false
        cWin.contentView = NSHostingView(rootView: AIOverlayCardSnapshotView(card: card).environment(model))
        cWin.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        cWin.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(350))
        hideNonCheckWindows()
        if captureWindow(cWin, to: outURL.appendingPathComponent("06-ai-overlay-card.png")) { captured += 1 }
        cWin.contentView = nil
        cWin.close()

        AppLog.write("check visuals: CAPTURED \(captured) screenshots in \(outURL.path)")
        restoreVisualState()
        NSApp.terminate(nil)
    }

    private static func captureWindow(_ win: NSWindow, to url: URL) -> Bool {
        guard let contentView = win.contentView else { return false }
        let targetView = contentView.superview ?? contentView
        win.layoutIfNeeded()
        targetView.layoutSubtreeIfNeeded()
        win.displayIfNeeded()
        let bounds = targetView.bounds
        guard bounds.width > 10, bounds.height > 10,
              let rep = targetView.bitmapImageRepForCachingDisplay(in: bounds) else {
            AppLog.write("check visuals: failed to allocate bitmap for \(url.lastPathComponent)")
            return false
        }
        targetView.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            AppLog.write("check visuals: PNG encode failed for \(url.lastPathComponent)")
            return false
        }
        do {
            try png.write(to: url, options: .atomic)
            AppLog.write("check visuals: wrote \(url.lastPathComponent) (\(Int(bounds.width))x\(Int(bounds.height)), \(png.count) bytes)")
            return true
        } catch {
            AppLog.write("check visuals: write failed for \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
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

    private static func hasStartPageView(in root: NSView?) -> Bool {
        guard let root else { return false }
        if root.accessibilityIdentifier() == "frequency.newTabBookmarks"
            || root is NSScrollView
            || NSStringFromClass(type(of: root)).contains("ScrollView") {
            return true
        }
        for sub in root.subviews {
            if hasStartPageView(in: sub) { return true }
        }
        return false
    }
}
