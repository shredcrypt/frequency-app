import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-all-features`): end-to-end verification of:
/// 2. Direct in-app link opening without hiding/blinking the main window
/// 3. New blank tab autofocuses the address/search bar
/// 4. ⌘L focuses and selects the address bar across blank, web, and YouTube tabs
/// 5-6. Isolated Profile 2 cookie/account store vs main YouTube & default browser store
/// 7. Safari-style tab bar fills full width for any tab count
/// 8. Bookmarks add/remove & appear on the new empty tab page
/// 10. Dark wake background (`#212121`, `drawsBackground == false`) on waking a RAM-freed tab
/// 11. Locking Frequency immediately hides all AI pop-up reply panels and blocks reopening/hotkey
@MainActor
enum FeatureSuiteCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-all-features") else { return }
        Task { await run() }
    }

    /// `--check-bookmark-profiles`: only the part below.
    static func runBookmarksIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-bookmark-profiles") else { return }
        Task {
            try? await Task.sleep(for: .seconds(1))
            await bookmarkProfiles { name, ok, detail in
                AppLog.write("check bookmarks: \(ok ? "PASS" : "FAIL") \(name) \(detail)")
            }
            AppLog.write("check bookmarks: done")
            NSApp.terminate(nil)
        }
    }

    /// A bookmark opens in the profile it was saved in, with that profile's own sign-ins. Pages on this
    /// Mac that don't answer, and one YouTube address; only the store each page was built with is looked at.
    private static func bookmarkProfiles(_ check: (String, Bool, String) -> Void) async {
        let browser = BrowserModel.shared
        let marks = BrowserFavorites.shared
        let stores: [String: UUID?] = [BrowserProfile.main: nil, BrowserProfile.profile2: BrowserSitePolicy.profile2StoreID,
                                       BrowserProfile.profile3: BrowserSitePolicy.profile3StoreID,
                                       BrowserProfile.profile4: BrowserSitePolicy.profile4StoreID]
        func store(_ id: String) -> UUID? {
            (browser.view(for: id) ?? YouTubeBrowser.existing(id)?.view)?.configuration.websiteDataStore.identifier
        }
        // The old Image Studio bookmark opens the Image Studio tab, from every way of opening it, and adds no page.
        let oldStudio = Favorite(title: "S", url: "file:///Users/nobody/Frequency/tools/openrouter-image-studio/index.html")
        let model = AppModel.shared
        let studio = ImageStudioStore.shared
        ImageStudioWindow.hiddenForCheck = true
        let studioTab = browser.newTab()
        let tabCount = browser.tabs.count
        for (how, act) in [("here", { browser.open(oldStudio, in: studioTab) }),
                           ("new_tab", { browser.openInNewTab(oldStudio, tabProfile: BrowserProfile.main) }),
                           ("typed", { browser.go(studioTab, oldStudio.url) }),
                           ("button", { ImageStudioWindow.show() })] as [(String, () -> Void)] {
            model.filter = .webPage(studioTab)
            act()
            check("image_studio_tab_\(how)", model.filter == .imageStudio && !ImageStudioWindow.shared.isOpen
                  && model.allTabs.filter { $0.filter == .imageStudio }.count == 1 && browser.tabs.count == tabCount
                  && browser.tabs.first { $0.id == studioTab }?.address == "", "")
            model.closeCurrentTab()
            check("image_studio_closed_\(how)", model.filter != .imageStudio
                  && !model.allTabs.contains { $0.filter == .imageStudio }, "")
        }
        // Pop out and back: one place at a time, and what you were working on stays.
        ImageStudioWindow.show()
        studio.history = [ImageStudioHistoryItem.forCheck]
        check("image_studio_popout", ImageStudioWindow.poppedOut(.imageStudio) && ImageStudioWindow.shared.isOpen
              && !model.imageStudioTabOpen && model.filter != .imageStudio && studio.history.count == 1, "")
        ImageStudioWindow.show()
        check("image_studio_button_keeps_window", ImageStudioWindow.shared.isOpen && !model.imageStudioTabOpen, "")
        ImageStudioWindow.backToTab()
        try? await Task.sleep(for: .milliseconds(300))
        check("image_studio_back_to_tab", !ImageStudioWindow.shared.isOpen && model.filter == .imageStudio
              && studio.history.count == 1, "")
        model.closeImageStudioTab()
        check("image_studio_close_frees", studio.history.isEmpty && !model.imageStudioTabOpen, "")
        ImageStudioWindow.hiddenForCheck = false
        browser.close(studioTab)
        let page = "http://127.0.0.1:9/bookmark-profile"
        marks.remove(url: page)
        for profile in BookmarkProfiles.all {
            // Saved from a tab of that profile, the way the star does it.
            let from = browser.newTab(address: page, profile2: profile == BrowserProfile.profile2,
                                      profile3: profile == BrowserProfile.profile3, profile4: profile == BrowserProfile.profile4)
            let added = marks.add(title: "Check", url: page, profile: browser.profile(for: from))
            browser.close(from)
            guard added, let mark = marks.items.last, mark.profile == profile else {
                check("bookmark_saved_\(profile)", false, "added=\(added)"); continue
            }
            // Opened in a blank tab, in a tab of another profile with a page in it, and in a new tab.
            let blank = browser.newTab()
            browser.open(mark, in: blank)
            let other = browser.newTab(address: "http://127.0.0.1:9/other", profile2: profile != BrowserProfile.profile2,
                                       profile4: profile == BrowserProfile.profile2)
            browser.focus(other)
            browser.open(mark, in: other)
            browser.openInNewTab(mark, tabProfile: BrowserProfile.main)
            let new = browser.activeID ?? ""
            for (how, id) in [("blank", blank), ("other", other), ("new", new)] {
                let tab = browser.tabs.first { $0.id == id }
                let right = browser.profile(for: id) == profile && tab?.address == page
                    && browser.view(for: id) != nil && store(id) == stores[profile]!
                check("bookmark_\(how)_\(profile)", right, "profile=\(browser.profile(for: id)) store=\(store(id)?.uuidString.prefix(8) ?? "main")")
                browser.close(id)
            }
        }
        check("bookmark_once_per_profile", marks.items.filter { $0.url == page }.count == 4
              && !marks.add(title: "Again", url: page, profile: BrowserProfile.profile2), "")
        marks.remove(url: page, profile: BrowserProfile.profile2)
        check("bookmark_removed_in_one_profile", !marks.has(url: page, profile: BrowserProfile.profile2)
              && marks.has(url: page, profile: BrowserProfile.main), "")
        marks.remove(url: page)
        check("bookmark_all_removed", !marks.has(url: page), "")

        // A YouTube address gets its own player; a private tab stays private; an old bookmark keeps the tab's profile.
        let video = browser.newTab()
        browser.open(Favorite(title: "Y", url: "https://www.youtube.com/@example", profile: BrowserProfile.profile2), in: video)
        check("bookmark_youtube_profile2", browser.isProfile2Page(video) && store(video) == BrowserSitePolicy.profile2StoreID, "")
        browser.close(video)
        let hidden = browser.newTab()
        browser.setPrivatePage(true, for: hidden)
        browser.open(Favorite(title: "P", url: page, profile: BrowserProfile.profile2), in: hidden)
        let opened = browser.activeID ?? ""
        check("bookmark_private_tab_kept", browser.isPrivatePage(hidden) && opened != hidden && browser.isProfile2Page(opened), "")
        browser.close(hidden); browser.close(opened)
        let old = browser.newTab(profile4: true)
        browser.open(Favorite(title: "O", url: page), in: old)
        check("bookmark_without_profile", browser.isProfile4Page(old) && store(old) == BrowserSitePolicy.profile4StoreID, "")
        browser.close(old)
    }

    private static func run() async {
        var failures: [String] = []

        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            let suffix = detail.isEmpty ? "" : " (\(detail))"
            AppLog.write("check features: \(ok ? "PASS" : "FAIL") \(name)\(suffix)")
            if !ok { failures.append("\(name)\(suffix)") }
        }

        // Host RootView in an off-screen window so we never steal focus or take over the screen.
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1180, height: 760),
                           styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("main-feature-suite")
        win.title = "Frequency"
        win.isReleasedWhenClosed = false
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = NSHostingView(rootView: RootView().environment(AppModel.shared))
        win.orderFront(nil)
        defer {
            AppLock.shared.locked = false
            AIOverlay.shared.clearPending()
            win.contentView = nil
            win.close()
        }
        try? await Task.sleep(for: .milliseconds(500))

        // MARK: Check 2 — Direct in-app link opening keeps main window visible without bounce
        let initialTabCount = BrowserModel.shared.tabs.count
        let directURL = URL(string: "http://127.0.0.1:9/e2e-direct-link")!
        AppModel.shared.openWebLink(directURL, fromExternalApp: false)
        try? await Task.sleep(for: .milliseconds(250))
        let directTabID: String? = {
            if case .webPage(let id) = AppModel.shared.filter { return id }
            return nil
        }()
        let directOpened = BrowserModel.shared.tabs.count == initialTabCount + 1
            && directTabID != nil
            && BrowserModel.shared.tabs.first(where: { $0.id == directTabID })?.address == directURL.absoluteString
            && win.isVisible
        check("in_app_link_direct_open", directOpened, "tabs=\(BrowserModel.shared.tabs.count) visible=\(win.isVisible)")

        // MARK: Check 3 — New empty tab autofocuses address bar
        AppModel.shared.newBrowserTab()
        let blankTabID: String? = {
            if case .webPage(let id) = AppModel.shared.filter { return id }
            return nil
        }()
        var blankFocused = false
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(50))
            if let field = findAddressField(in: win.contentView), field.isFocusedInWindow {
                blankFocused = true
                break
            }
        }
        check("new_tab_autofocus", blankFocused && blankTabID != nil,
              "firstResponder=\(String(describing: win.firstResponder.map { type(of: $0) }))")

        // MARK: Check 4 — Cmd+L focuses address bar in blank tab, loaded web tab, and YouTube tab
        // (a) Blank tab
        win.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(100))
        let cmdLBlankTriggered = AppModel.shared.focusAddressBar(in: win)
        var cmdLBlankFocused = false
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            if let field = findAddressField(in: win.contentView), field.isFocusedInWindow {
                cmdLBlankFocused = true
                break
            }
        }
        check("cmd_l_blank_tab", cmdLBlankTriggered && cmdLBlankFocused)

        // (b) Loaded web tab
        if let directTabID {
            AppModel.shared.filter = .webPage(directTabID)
            try? await Task.sleep(for: .milliseconds(250))
            win.makeFirstResponder(nil)
            try? await Task.sleep(for: .milliseconds(100))
            let triggered = AppModel.shared.focusAddressBar(in: win)
            var selectedAll = false
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(50))
                if let editor = win.firstResponder as? NSTextView,
                   editor.selectedRange().length > 0,
                   editor.selectedRange().length == (editor.string as NSString).length {
                    selectedAll = true
                    break
                }
            }
            check("cmd_l_web_tab", triggered && selectedAll)
        }

        // (c) LeanTube YouTube tab
        let ytTabID = BrowserModel.shared.newTab(address: "https://www.youtube.com/@example")
        AppModel.shared.filter = .webPage(ytTabID)
        try? await Task.sleep(for: .milliseconds(350))
        win.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(100))
        let ytTriggered = AppModel.shared.focusAddressBar(in: win)
        var ytSelectedAll = false
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(50))
            if let editor = win.firstResponder as? NSTextView,
               editor.selectedRange().length > 0,
               editor.selectedRange().length == (editor.string as NSString).length {
                ytSelectedAll = true
                break
            }
        }
        check("cmd_l_youtube_tab", ytTriggered && ytSelectedAll)

        // MARK: Check 5 & 6 — Isolated Profile 2 cookie store vs main YouTube & default store
        BrowserModel.shared.setProfile2(true, for: ytTabID)
        try? await Task.sleep(for: .milliseconds(250))
        let profile2Web = BrowserModel.shared.view(for: ytTabID)
        let mainYTWeb = YouTubeBrowser.shared.webView()
        let profile2Store = profile2Web?.configuration.websiteDataStore
        let mainYTStore = mainYTWeb.configuration.websiteDataStore
        let distinctStores = profile2Store != nil
            && profile2Store?.isPersistent == true
            && profile2Store?.identifier == BrowserSitePolicy.profile2StoreID
            && mainYTStore.identifier != BrowserSitePolicy.profile2StoreID

        // Verify actual cookie isolation: writing a test cookie to Profile 2 never leaks to main YouTube.
        var cookieIsolated = false
        if let profile2Store,
           let cookie = HTTPCookie(properties: [
               .domain: ".youtube.com",
               .path: "/",
               .name: "frequency_e2e_profile2_isolation",
               .value: "profile2_only",
               .secure: true,
           ]) {
            await profile2Store.httpCookieStore.setCookie(cookie)
            let profile2Cookies = await profile2Store.httpCookieStore.allCookies()
            let mainCookies = await mainYTStore.httpCookieStore.allCookies()
            let inProfile2 = profile2Cookies.contains { $0.name == "frequency_e2e_profile2_isolation" }
            let inMain = mainCookies.contains { $0.name == "frequency_e2e_profile2_isolation" }
            cookieIsolated = inProfile2 && !inMain
            await profile2Store.httpCookieStore.deleteCookie(cookie)
        }
        check("profile2_isolated_store", distinctStores && cookieIsolated,
              "distinct=\(distinctStores) cookieIsolated=\(cookieIsolated)")
        YouTubeBrowser.shared.unloadNow()

        // MARK: Profile 3 — its own store, never shared with the main browser, Profile 2 or YouTube
        let profile3TabID = BrowserModel.shared.newTab(address: "http://127.0.0.1:9/profile3", profile3: true)
        BrowserModel.shared.focus(profile3TabID)
        try? await Task.sleep(for: .milliseconds(250))
        let profile3Store = BrowserModel.shared.view(for: profile3TabID)?.configuration.websiteDataStore
        let others: [(String, WKWebsiteDataStore)] = [
            ("default", .default()),
            ("profile2", WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.profile2StoreID)),
            ("youtube", WKWebsiteDataStore(forIdentifier: BrowserSitePolicy.youtubeStoreID)),
        ]
        var leaks: [String] = []
        func has(_ name: String, in store: WKWebsiteDataStore) async -> Bool {
            await store.httpCookieStore.allCookies().contains { $0.name == name }
        }
        func probe(_ name: String) -> HTTPCookie? {
            HTTPCookie(properties: [.domain: ".reddit.com", .path: "/", .name: name, .value: "check",
                                    .secure: true, .expires: Date().addingTimeInterval(600)])
        }
        if let profile3Store, let mine = probe("frequency_e2e_profile3") {
            await profile3Store.httpCookieStore.setCookie(mine)
            if !(await has(mine.name, in: profile3Store)) { leaks.append("profile3 lost its own cookie") }
            for (name, store) in others {
                if await has(mine.name, in: store) { leaks.append("profile3→\(name)") }
                if let theirs = probe("frequency_e2e_\(name)") {
                    await store.httpCookieStore.setCookie(theirs)
                    if await has(theirs.name, in: profile3Store) { leaks.append("\(name)→profile3") }
                    await store.httpCookieStore.deleteCookie(theirs)
                }
            }
            await profile3Store.httpCookieStore.deleteCookie(mine)
        }
        let ownStore = profile3Store?.isPersistent == true && profile3Store?.identifier == BrowserSitePolicy.profile3StoreID
        check("profile3_isolated_store", ownStore && leaks.isEmpty, "own=\(ownStore) leaks=\(leaks.joined(separator: ","))")
        BrowserModel.shared.close(profile3TabID)

        // MARK: Check 7 — Safari-style full-width tab calculation
        var safariTabsOK = true
        for count in [1, 2, 4, 10, 25] {
            let gap = TabLayout.spacing(available: 1164, count: count)
            let w = TabLayout.width(available: 1164, count: count, gap: gap)
            let total = TabLayout.totalWidth(count: count, tabWidth: w, gap: gap)
            if abs(total - 1164) > 0.5 || w <= 0 { safariTabsOK = false }
        }
        check("safari_tab_widths", safariTabsOK)

        // MARK: Check 8 — Bookmarks add/lookup/remove & new tab bookmarks grid
        let testBookmarkURL = "https://studio.youtube.com/channel/e2e-test"
        BrowserFavorites.shared.remove(url: testBookmarkURL)
        let added = BrowserFavorites.shared.add(title: "Profile 2 Studio", url: testBookmarkURL)
        let found = BrowserFavorites.shared.has(url: testBookmarkURL)
        if let blankTabID {
            AppModel.shared.filter = .webPage(blankTabID)
            try? await Task.sleep(for: .milliseconds(250))
        }
        let hasBookmarkInModel = BrowserFavorites.shared.items.contains { $0.url == testBookmarkURL }
        BrowserFavorites.shared.remove(url: testBookmarkURL)
        let removed = !BrowserFavorites.shared.has(url: testBookmarkURL)
        check("bookmarks_lifecycle", added && found && hasBookmarkInModel && removed)
        await bookmarkProfiles(check)

        // MARK: Check 10 — Dark wake background (#212121, no white flashbang on RAM-freed wake)
        if let directTabID {
            BrowserModel.shared.unloadNow(directTabID)
            try? await Task.sleep(for: .milliseconds(100))
            BrowserModel.shared.wake(directTabID)
            try? await Task.sleep(for: .milliseconds(150))
            let wokenView = BrowserModel.shared.view(for: directTabID) as? FrequencyWebView
            let drawsBg = (wokenView?.value(forKey: "drawsBackground") as? Bool) ?? true
            var darkHexOK = false
            win.appearance?.performAsCurrentDrawingAppearance {
                if let rgb = wokenView?.underPageBackgroundColor.usingColorSpace(.sRGB) {
                    darkHexOK = Int((rgb.redComponent * 255).rounded()) == 0x21
                        && Int((rgb.greenComponent * 255).rounded()) == 0x21
                        && Int((rgb.blueComponent * 255).rounded()) == 0x21
                }
            }
            check("dark_wake_no_flashbang", wokenView != nil && !drawsBg && darkHexOK,
                  "drawsBackground=\(drawsBg) dark212121=\(darkHexOK)")
        }

        // MARK: Check 11 — Locking Frequency immediately hides AI pop-up replies & blocks reopen/hotkey
        AppLock.shared.locked = false
        AIOverlay.shared.clearPending()
        AIOverlay.shared.showTest()
        var panelShown = false
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(60))
            if AIOverlay.shared.panelCount > 0 && AIOverlay.shared.visiblePanelCount > 0 {
                panelShown = true
                break
            }
        }
        AppLock.shared.locked = true
        try? await Task.sleep(for: .milliseconds(150))
        let hiddenOnLock = AIOverlay.shared.cards.isEmpty
            && AIOverlay.shared.panelCount == 0
            && AIOverlay.shared.visiblePanelCount == 0
        // Try to bypass lock via reopenAll, hotkey toggleEngage, and showTest: ALL must be blocked.
        AIOverlay.shared.reopenAll()
        AIOverlay.shared.toggleEngage()
        AIOverlay.shared.showTest()
        try? await Task.sleep(for: .milliseconds(150))
        let stayedHidden = AIOverlay.shared.cards.isEmpty
            && AIOverlay.shared.panelCount == 0
            && AIOverlay.shared.visiblePanelCount == 0
        check("lock_hides_ai_popups", panelShown && hiddenOnLock && stayedHidden,
              "shown=\(panelShown) hiddenOnLock=\(hiddenOnLock) stayedHidden=\(stayedHidden)")

        // Cleanup temporary test tabs
        if let directTabID { BrowserModel.shared.close(directTabID) }
        if let blankTabID { BrowserModel.shared.close(blankTabID) }
        BrowserModel.shared.close(ytTabID)
        AppLock.shared.locked = false
        AIOverlay.shared.clearPending()

        if failures.isEmpty {
            AppLog.write("check features: ALL PASSED")
        } else {
            AppLog.write("check features: FAILED [\(failures.joined(separator: ", "))]")
        }
        NSApp.terminate(nil)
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
}
