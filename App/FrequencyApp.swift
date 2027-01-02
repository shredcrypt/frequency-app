import AppKit
import SwiftUI

@main
struct FrequencyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model = AppModel.shared
    @State private var languageManager = AppLanguageManager.shared

    var body: some Scene {
        Window("Frequency", id: "main") {
            RootView()
                .environment(model)
                .environment(\.locale, languageManager.locale)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 1180, height: 760)
        // A link clicked in another app is opened by `AppDelegate.application(_:open:)` alone.
        // Without this line SwiftUI also "opened the window for the link": it threw the whole
        // window's contents away and built them again, every time, so the app blinked off and on
        // (measured in the test app, 14 Dec 2026: `window: main view removed` then `built (2)`).
        // The price: SwiftUI no longer makes the window when a link STARTS Frequency, so
        // `application(_:open:)` opens it itself (`MainWindow.openIfMissing`).
        .handlesExternalEvents(matching: [])
        .commands { FrequencyCommands(model: model) }

        Window("Frequency Tab", id: "tab-popout") {
            PopoutView()
                .environment(model)
                .environment(\.locale, languageManager.locale)
                .frame(minWidth: 720, minHeight: 500)
        }
        .defaultSize(width: 1020, height: 720)
        .handlesExternalEvents(matching: [])

        MenuBarExtra {
            MenuBarView()
                .environment(model)
                .environment(\.locale, languageManager.locale)
        } label: {
            Image(systemName: model.unreadTotal > 0 ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
        }
        .menuBarExtraStyle(.menu)
    }
}

/// AppKit calls every delegate method on the main thread. The class says so, instead of wrapping
/// each callback in `MainActor.assumeIsolated` — that check has trapped while macOS was switching
/// away from Frequency (2026-12-05), which quit the whole app.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// AppKit's own ⌘W closes the window. Keep this monitor so a tab closes instead.
    private var closeTabKeyMonitor: Any?
    /// SwiftUI's menu shortcuts do not agree on what "+" means across keyboards. Handle the keys
    /// here once, and keep the menu items below for their labels and visible shortcuts.
    private var shortcutKeyMonitor: Any?

    /// Test app only, for its own checks: they put their windows far off the screen, but macOS moves a window with a
    /// title bar back onto the display when it is shown. macOS asks
    /// this just before it shows such a window, so the main window, which opens on the display, turns see-through here.
    private static func keepWindowsOutOfSight() {
        guard let method = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.constrainFrameRect(_:to:))) else { return }
        let asAsked: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = { window, frame, _ in
            window.alphaValue = 0
            return frame
        }
        method_setImplementation(method, imp_implementationWithBlock(asAsked))
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        LaunchClock.mark("code started")
        // Cap Foundation's default URLCache so background HTTP responses never bloat RAM over long sessions.
        URLCache.shared = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 40 * 1024 * 1024)
        TypingQuiet.quietWebPages() // before any page exists: WebKit reads these once
        let args = CommandLine.arguments
        if AppHome.isTestApp(AppHome.bundleID), args.contains(where: { $0.hasPrefix("--check-") || $0 == "--capture-visuals" }) {
            Self.keepWindowsOutOfSight()
        }
        if AppHome.isTestApp(AppHome.bundleID),
           args.contains("--check-studio-mode") || args.contains("--check-snooper") || args.contains("--capture-visuals") || args.contains("--check-all-features")
            || args.contains("--check-autofill-dismiss") || args.contains("--check-save-login") || args.contains("--check-paste") || args.contains("--check-send-files") || args.contains("--check-chat-bottom") || args.contains("--check-chat-open") || args.contains("--check-box-top") || args.contains("--check-copy") || args.contains("--check-mark-read") || args.contains("--check-ai-drafts") || args.contains("--check-youtube-defaults")
            || args.contains("--check-link-open") || args.contains("--check-tab-drag") || args.contains("--check-shrink") || args.contains("--check-clean")
            || args.contains("--check-agent-tasks") || args.contains("--check-popup") || args.contains("--check-video-play") || args.contains("--check-browse-energy") || args.contains("--check-real-video") || args.contains("--check-vpn-isolation")
            || args.contains("--check-update") || args.contains("--check-update-refuse") || args.contains("--check-update-after") || args.contains("--check-update-quit")
            || args.contains("--check-restart") || args.contains("--check-restart-after") || args.contains("--check-quiet-build") || args.contains("--check-github-update")
            || args.contains("--check-sounds") || args.contains("--check-notifications") || args.contains("--check-chrome-import") || args.contains("--check-instagram-save") || args.contains("--check-wechat") {
            NSApp.setActivationPolicy(.accessory)
        }
        PracticeChats.beforeEngine()
        AppModel.shared.startEngine()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchClock.mark("window built")
        NSWindow.allowsAutomaticWindowTabbing = false
        // One line that makes a mixed-up copy obvious in the log: which app, and which folder.
        AppLog.write("app: starting \(AppHome.bundleID.isEmpty ? "unknown" : AppHome.bundleID) "
                     + "files=\(AppHome.supportFolder(bundleID: AppHome.bundleID))")
        Self.repairNotificationSourceIfAsked()
        // Copies of dragged-in files left by the last run: the message boxes start empty, so nothing uses them.
        // Not in the test app, which shares the temporary folder with the app in use.
        if !AppHome.isTestApp(AppHome.bundleID) {
            let tmpDir = FileManager.default.temporaryDirectory
            let drops = tmpDir.appendingPathComponent("FrequencyDrops")
            let tombstone = tmpDir.appendingPathComponent("FrequencyDrops-old-\(UUID().uuidString)")
            _ = try? FileManager.default.moveItem(at: drops, to: tombstone)
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                if let entries = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                    for url in entries where url.lastPathComponent.hasPrefix("FrequencyDrops-old-") {
                        try? fm.removeItem(at: url)
                    }
                }
            }
        }
        // The switches in Settings show these as ON for a fresh install. Registering defaults makes
        // the first run match what the code actually does (an old saved OFF stays respected).
        UserDefaults.standard.register(defaults: [
            "yt.lean": true, "yt.blockTelemetry": true, "yt.forceH264": true, "yt.showQueue": true,
            "yt.showComments": false,
            "browser.blockAds": true
        ])
        AppLog.write("youtube: settings lean=\(YouTubeBrowser.lean) h264=\(YouTubeBrowser.forceH264) tracking=\(YouTubeBrowser.blockTelemetry)")
        // Before start(), which makes the library.
        if !AppHome.isTestApp(AppHome.bundleID),
           let on = AgentRules.settleFirstStart(.standard, alreadyInUse: FileManager.default.fileExists(atPath: CoreClient.databaseURL.path)) {
            AppLog.write("agent: AI on Websites starts \(on ? "on, as before" : "off, until it is turned on in Settings")")
        }
        CharacterPalette.startWatching()
        TypingQuiet.install()
        AppModel.shared.start()
        LaunchClock.mark("app set up")
        // The first turn the main thread gets after macOS has drawn the window: nothing can show earlier.
        LaunchClock.markDrawn("window shown")
        let args = CommandLine.arguments
        if args.contains(where: { $0.hasPrefix("--check-") }) {
            AppUpdate.shared.start()
            AgentDesk.shared.start()
        } else {
            DispatchQueue.main.async {
                AppUpdate.shared.start()
                AgentDesk.shared.start()
            }
        }
        YouTubeMemoryCheck.runIfRequested()
        // Background checks launch with an argument instead of anyone clicking the app:
        // `open -a Frequency --args --open-youtube`, `--youtube-url <address>`,
        // `--web-url <address>`, or `--new-browser-tab`.
        if args.contains("--open-youtube") {
            AppModel.shared.filter = .youtube
        } else if let i = args.firstIndex(of: "--youtube-url"), args.indices.contains(i + 1) {
            AppModel.shared.filter = .youtube
            YouTubeBrowser.shared.go(args[i + 1])
            AppLog.write("app: opened a test video in the YouTube tab")
        } else if let i = args.firstIndex(of: "--web-url"), args.indices.contains(i + 1) {
            let id = BrowserModel.shared.newTab(address: args[i + 1])
            if !id.isEmpty { AppModel.shared.filter = .webPage(id) }
        } else if args.contains("--new-browser-tab") {
            AppModel.shared.newBrowserTab()
        }
        // Empty test app checks. They never run in Frequency.
        if AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-tabs") {
            let count = args.indices.contains(i + 1) ? (Int(args[i + 1]) ?? 16) : 16
            for t in BrowserModel.shared.tabs { BrowserModel.shared.close(t.id) }
            for _ in 0..<max(1, count) { _ = BrowserModel.shared.newTab() }
            AppLog.write("check tabs: opened \(count) blank pages")
        }
        PracticeChats.start()
        ComposerCheck.runIfAsked()
        BrowserClickCheck.runIfAsked()
        StreamChromeCheck.runIfAsked()
        AddressSelectCheck.runIfAsked()
        FeatureSuiteCheck.runIfAsked()
        FeatureSuiteCheck.runBookmarksIfAsked()
        AgentTasksCheck.runIfAsked()
        AgentOutboxCheck.runIfAsked()
        StudioModeCheck.runIfAsked()
        SnooperCheck.runIfAsked()
        TypingQuietCheck.runIfAsked()
        VideoPlayCheck.runIfAsked()
        RealVideoCheck.runIfAsked()
        BrowseEnergyCheck.runIfAsked()
        TabDragCheck.runIfAsked()
        NotificationSoundsCheck.runIfAsked()
        AutoFillDismissCheck.runIfAsked()
        SaveLoginCheck.runIfAsked()
        PasteCheck.runIfAsked()
        ChatTypingCheck.runIfAsked()
        WebTypingCheck.runIfAsked()
        DownloadRingCheck.runIfAsked()
        InstagramSaveCheck.runIfAsked()
        WeChatCheck.runIfAsked()
        SendFilesCheck.runIfAsked()
        PhotoBubbleCheck.runIfAsked()
        ChatBottomCheck.runIfAsked()
        ChatOpenCheck.runIfAsked()
        BoxTopCheck.runIfAsked()
        MessageCopyCheck.runIfAsked()
        MarkAllReadCheck.runIfAsked()
        ChromeImportCheck.runIfAsked()
        YouTubeDefaultsCheck.runIfAsked()
        LinkOpenCheck.runIfAsked()
        ShrinkCheck.runIfAsked()
        CleanCheck.runIfAsked()
        VPNIsolationCheck.runIfAsked()
        UpdateCheck.runIfAsked()
        // AppKit closes the whole window on ⌘W. In the main window that key closes the current tab;
        // in a separate tab window, or while a sheet is up, AppKit's normal behaviour stays.
        // ⌘V with a picture or files on the clipboard attaches them in the message box being typed in.
        ComposerPaste.install()
        TabDrag.shared.install()
        closeTabKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.contains(.command) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains(.command), !flags.contains([.shift, .option, .control]),
                  (event.charactersIgnoringModifiers ?? "").lowercased() == "w" else { return event }
            let choice = WindowShortcuts.commandW(
                keyWindowIsMain: NSApp.keyWindow == NSApp.mainWindow,
                sideWindowInFront: SettingsWindow.sideWindowInFront != nil,
                composerInFront: ComposerWindow.shared.isComposer(NSApp.keyWindow)
            )
            switch choice {
            case .closeSideWindow:
                SettingsWindow.closeFrontSideWindow()
                return nil
            case .closeTab:
                AppModel.shared.closeCurrentTab()
                return nil
            case .leaveToAppKit:
                return event
            }
        }
        shortcutKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.contains(.command) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains(.command), !flags.contains([.option, .control]) else { return event }
            let ch = event.characters?.lowercased()
            let raw = event.charactersIgnoringModifiers?.lowercased()
            func hasKey(_ k: String) -> Bool { ch == k || raw == k }
            let action: (@MainActor () -> Void)?
            if flags.contains(.shift) {
                if hasKey("=") || hasKey("+") {
                    action = { AppModel.shared.tabTextZoom(+1) }
                } else if hasKey("-") || hasKey("_") {
                    action = { AppModel.shared.tabTextZoom(-1) }
                } else {
                    action = nil
                }
            } else {
                if hasKey("=") || hasKey("+") {
                    action = { AppModel.shared.pageTextZoom(+1) }
                } else if hasKey("-") {
                    action = { AppModel.shared.pageTextZoom(-1) }
                } else if hasKey("0") {
                    action = { AppModel.shared.pageTextZoom(0) }
                } else if hasKey("l") {
                    let targetWindow = event.window ?? NSApp.keyWindow
                    if AppModel.shared.canFocusAddressBar(in: targetWindow) {
                        action = { _ = AppModel.shared.focusAddressBar(in: targetWindow) }
                    } else {
                        action = nil
                    }
                } else if hasKey("y") {
                    action = { AppModel.shared.showBrowserHistory(fromShortcut: true) }
                } else {
                    action = nil
                }
            }
            guard let action else { return event }
            action()
            return nil
        }
    }

    /// Web links from other apps (Frequency is registered for http and https).
    /// A link from the empty test app is ignored, so opening or closing that app cannot change
    /// the page you are on.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard AppHome.shouldOpenLink(fromBundleID: Self.senderBundleID) else {
            AppLog.write("browser: ignored a link from the test app")
            return
        }
        AppLog.write("browser: link arrived active=\(NSApp.isActive) \(MainWindow.summary)")
        // A link that started Frequency: there is no window yet, and nothing else will make one.
        MainWindow.openIfNeverOpened()
        for url in urls {
            AppModel.shared.openWebLink(url)
        }
        // What macOS did to the windows because of the link (it must be: nothing).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            AppLog.write("browser: after the link \(MainWindow.summary)")
        }
    }

    /// Bundle id of the app that sent the current Apple Event, when macOS tells us.
    private static var senderBundleID: String? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return nil }
        let senderPID = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value ?? 0
        guard senderPID > 0,
              let app = NSRunningApplication(processIdentifier: senderPID) else { return nil }
        return app.bundleIdentifier
    }

    /// Repair (run only when launched with `--fix-notification-source <dir>`): macOS's notification
    /// settings remembered Frequency's very first build (a deleted Debug folder) as the place its
    /// notifications come from, so banners couldn't load the icon. Point that at the installed app.
    /// A backup of the original entry is written to <dir> first.
    private static func repairNotificationSourceIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--fix-notification-source"), args.indices.contains(i + 1) else { return }
        let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let domain = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/Library/Preferences/group.com.apple.usernoted").path as CFString
        let installed = Bundle.main.bundlePath
        var log = "app: \(installed)\n"
        guard var apps = CFPreferencesCopyAppValue("apps" as CFString, domain) as? [[String: Any]] else {
            log += "could not read notification settings\n"
            try? log.write(to: dir.appendingPathComponent("fix.txt"), atomically: true, encoding: .utf8)
            return
        }
        var changed = false
        for (n, var app) in apps.enumerated() where app["bundle-id"] as? String == Bundle.main.bundleIdentifier {
            if let data = try? PropertyListSerialization.data(fromPropertyList: app, format: .xml, options: 0) {
                try? data.write(to: dir.appendingPathComponent("frequency-entry-backup.plist"))
            }
            app["path"] = installed
            if var srcs = app["src"] as? [[String: Any]] {
                for k in srcs.indices where srcs[k]["path"] as? String != installed {
                    log += "source \(srcs[k]["uuid"] ?? "?"): \(srcs[k]["path"] ?? "?") -> \(installed)\n"
                    srcs[k]["path"] = installed
                    changed = true
                }
                app["src"] = srcs
            }
            apps[n] = app
        }
        if changed {
            CFPreferencesSetAppValue("apps" as CFString, apps as CFArray, domain)
            log += CFPreferencesAppSynchronize(domain) ? "saved\n" : "save FAILED\n"
        } else { log += "nothing to change\n" }
        try? log.write(to: dir.appendingPathComponent("fix.txt"), atomically: true, encoding: .utf8)
    }


    /// Closing the window keeps Frequency in the menu bar (views and caches are released).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// When you switch away, give freed memory back to macOS.
    func applicationDidResignActive(_ notification: Notification) {
        Task { @MainActor in MemoryTrim.background() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MemoryTrim.cancelBackground()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MemoryTrim.stop()
        if let monitor = closeTabKeyMonitor {
            NSEvent.removeMonitor(monitor)
            closeTabKeyMonitor = nil
        }
        if let monitor = shortcutKeyMonitor {
            NSEvent.removeMonitor(monitor)
            shortcutKeyMonitor = nil
        }
        PracticeChats.stop()
        AppModel.shared.stop()
        AppLog.flush()
    }
}

struct FrequencyCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        // The menu bar exists from the first moment, before any window: keep its way of opening
        // the main window, for a link that starts Frequency.
        let _ = MainWindow.rememberOpener(openWindow)
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { SettingsWindow.show() }.keyboardShortcut(",", modifiers: .command)
            Button("Lock Frequency") { AppLock.shared.locked = true }.keyboardShortcut("l", modifiers: [.command, .control])
        }
        CommandGroup(before: .toolbar) {
            Button("Move All Tabs to Sidebar") { model.moveAllTabs(to: .sidebar) }
            Button("Move All Tabs to Top Bar") { model.moveAllTabs(to: .top) }
            Button(MessageBoxPlace.shared.moveTitle) { MessageBoxPlace.shared.set(!MessageBoxPlace.shared.atTop, via: "menu") }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Divider()
            Button("Larger Page Text") { model.pageTextZoom(+1) }.keyboardShortcut("=", modifiers: .command)
            Button("Smaller Page Text") { model.pageTextZoom(-1) }.keyboardShortcut("-", modifiers: .command)
            Button("Page Text Actual Size") { model.pageTextZoom(0) }.keyboardShortcut("0", modifiers: .command)
            Divider()
            Button("Larger Tab Text") { model.tabTextZoom(+1) }.keyboardShortcut("=", modifiers: [.command, .shift])
            Button("Smaller Tab Text") { model.tabTextZoom(-1) }.keyboardShortcut("-", modifiers: [.command, .shift])
            Button("Tab Text Actual Size") { model.tabTextZoom(0) }
            Divider()
            Button("Smaller Sidebar Text") { model.sidebarZoom(-1) }.keyboardShortcut("[", modifiers: .command)
            Button("Larger Sidebar Text") { model.sidebarZoom(+1) }.keyboardShortcut("]", modifiers: .command)
            Button("Sidebar Text Actual Size") { model.sidebarZoom(0) }
            Divider()
        }
        CommandGroup(after: .newItem) {
            Button("New Email") { model.compose(.new(accountID: nil)) }.keyboardShortcut("n", modifiers: .command)
            Button("Jump to…") { model.paletteOpen.toggle() }.keyboardShortcut("k", modifiers: .command)
            Button("Recently Visited") { model.showBrowserHistory(fromShortcut: true) }
                .keyboardShortcut("y", modifiers: .command)
            Button("Schedule Fanvue Posts…") { FanvueSchedulerWindow.show() }
            Button("Shrink Video…") { ShrinkWindow.show() }
            Button("Clean Photo…") { CleanWindow.show() }
            Button("Image Studio") { ImageStudioWindow.show() }
            Button("Find in This Page") {
                if SettingsWindow.sideWindowInFront == nil { WebFind.shared.show() }
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!model.canFindInCurrentPage)
        }
        CommandMenu("Chats") {
            Button(model.workMode ? "Turn Off Work Mode" : "Turn On Work Mode") { model.workMode.toggle() }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            // Studio is always on, so these three shortcuts always exist. Each one is only greyed
            // out when its own Studio setting is switched off.
            Button("Jump to Next Unread") {
                model.jumpToNextUnread()
                UsageTelemetry.shared.noteAction("toolbar_action", detail: "blitz", extra: ["via": "shortcut"])
            }
            .keyboardShortcut("j", modifiers: .command)
            .disabled(!StudioMode.shared.showBlitz)
            Button(StudioMode.shared.splitFilter == nil ? "Open Split View" : "Close Split View") {
                StudioMode.shared.toggleSmartSplit(primary: model.filter, via: "shortcut")
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(!StudioMode.shared.allowSplit)
            Button("Play / Pause Media") {
                if let media = StudioMediaController.activeMedia(currentFilter: model.filter) {
                    media.toggle()
                } else {
                    model.notice = "Nothing is playing in an open tab."
                    AppLog.write("studio: play/pause shortcut found no media tab")
                }
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(!StudioMode.shared.showNowPlaying)
            Divider()
            Menu("Layout: \(model.layoutMode.title)") {
                ForEach(LayoutMode.allCases) { mode in
                    Button(mode.title) { model.layoutMode = mode }
                }
            }
            Button("Cycle Layout") { model.cycleLayout() }
                .keyboardShortcut("t", modifiers: [.command, .option]) // ⌘⇧T is Reopen Closed Tab, like Safari
            Divider()
            if model.tabsMode {
                // Only tabs on the top strip get a number. Sidebar tabs are reachable by clicking.
                ForEach(1...9, id: \.self) { n in
                    let topTabs = model.tabs
                    if n == 9 ? !topTabs.isEmpty : topTabs.indices.contains(n - 1) {
                        Button(n == 9 ? "Last Tab" : topTabs[n - 1].title) { model.focusTab(n) }
                            .keyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: .command)
                    }
                }
                Button("All Inboxes") { model.filter = .mail }
            } else {
                Button("Inbox") { model.filter = .all }.keyboardShortcut("1", modifiers: .command)
                Button("Work") { model.filter = .work }.keyboardShortcut("2", modifiers: .command)
                Button("Personal") { model.filter = .personal }.keyboardShortcut("3", modifiers: .command)
                Button("Mail") { model.filter = .mail }.keyboardShortcut("4", modifiers: .command)
                Button("Archive") { model.filter = .archive }.keyboardShortcut("5", modifiers: .command)
            }
            Divider()
            Button("New Browser Tab") { model.newBrowserTab() }
                .keyboardShortcut("t", modifiers: .command)
            Button("Focus Address Bar") { _ = model.focusAddressBar() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!model.canFocusAddressBar())
            Button("Close Tab") {
                // Settings or another small window in front: ⌘W closes that window only.
                if !SettingsWindow.closeFrontSideWindow() { model.closeCurrentTab() }
            }
                .keyboardShortcut("w", modifiers: .command)
            Button("Reopen Closed Tab") { model.reopenClosedTab() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Browser") {
                if let id = BrowserModel.shared.activeID { model.filter = .webPage(id) } else { model.newBrowserTab() }
            }.keyboardShortcut("b", modifiers: [.command, .shift])
            Button("YouTube") { model.filter = .youtube }.keyboardShortcut("y", modifiers: [.command, .shift])
            Button("Stream") { model.filter = .stream }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Free Page Memory") {
                // Every tab, including the ones moved into the sidebar. Only pages that really hold
                // their own memory are put to sleep (Stream/History have nothing to free).
                var freed = 0
                for tab in model.allTabs {
                    switch tab.filter {
                    case .instagram, .webPage, .youtube:
                        model.unloadTab(tab)
                        freed += 1
                    default: break
                    }
                }
                if freed > 0 { model.notice = "Freed memory from \(freed) page\(freed == 1 ? "" : "s"). Click a tab to load it again." }
                AppLog.write("memory: ⌥⌘M freed \(freed) pages (top bar and sidebar)")
                UsageTelemetry.shared.noteAction("memory_action", detail: "free_all", extra: ["pages": freed, "via": "shortcut"])
            }.keyboardShortcut("m", modifiers: [.command, .option])
            Divider()
            Button(Snooper.shared.on ? "Turn Off Snooper Mode" : "Turn On Snooper Mode") { Snooper.shared.toggle() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button(FlowMode.shared.on ? "Turn Off Keep Everything Loaded" : "Turn On Keep Everything Loaded") { FlowMode.shared.on.toggle() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            Button("Refresh This Page") { model.reloadCurrentPage() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.canReloadCurrentPage)
            Button("Check Accounts Now") { model.refreshCurrent() }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Divider()
            Button("Next Chat") { model.moveSelection(+1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Button("Previous Chat") { model.moveSelection(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Divider()
            Button("Archive Chat") {
                if let c = model.selectedChat { model.setFlags(c.id, ["archived": !c.archived]) }
            }.keyboardShortcut("e", modifiers: .command)
            Button("Mark as Unread") {
                if let c = model.selectedChat { model.setFlags(c.id, ["marked_unread": true]); model.selectedChatID = nil }
            }.keyboardShortcut("u", modifiers: [.command, .shift])
            Button("Pin / Unpin") {
                if let c = model.selectedChat { model.setFlags(c.id, ["pinned": !c.pinned]) }
            }.keyboardShortcut("p", modifiers: [.command, .shift])
        }
    }
}

extension AppModel {
    func moveSelection(_ delta: Int) {
        guard !chats.isEmpty else { return }
        let idx = chats.firstIndex { $0.id == selectedChatID } ?? (delta > 0 ? -1 : chats.count)
        let next = min(max(idx + delta, 0), chats.count - 1)
        selectedChatID = chats[next].id
    }
}
