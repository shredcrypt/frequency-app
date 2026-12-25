import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-tab-drag`): the real main view in a window off screen, with real tabs,
/// and real mouse presses sent through the app (the same road a hand on the trackpad takes).
/// In each layout (Sidebar, Tabs, Compact) it drags tabs top bar → sidebar → top bar, reorders
/// them in both places, empties the top bar (it must go away and give its height to the page),
/// opens a new tab (it must land on the top bar), and checks a click, Esc and a drop on nothing
/// move nothing. Tabs and layout are put back afterwards.
@MainActor
enum TabDragCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-tab-drag") else { return }
        Task { await run() }
    }

    private static func run() async {
        try? await Task.sleep(for: .milliseconds(800))
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil); w.contentView = nil }
        var failures: [String] = []
        var layoutName = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            AppLog.write("check tab-drag: \(ok ? "PASS" : "FAIL") \(layoutName) \(name) \(detail)")
            if !ok { failures.append("\(layoutName):\(name)") }
        }
        let model = AppModel.shared
        let browser = BrowserModel.shared
        let saved = (order: model.tabOrderRaw, side: model.sidebarTabIDs, tabs: model.tabsMode, compact: model.compactLayout,
                     column: model.compactMailSidebar, filter: model.filter, space: StudioMode.shared.activeSpace,
                     above: model.sidebarTabsAboveMail)
        StudioMode.shared.activeSpace = .all
        // Nothing here may ever open a window: a drop on the own-window button is only written down.
        let drag = TabDrag.shared
        drag.opensWindows = false
        // Pages left behind by earlier checks are closed first, so only this check's three tabs exist.
        let leftover = browser.tabs.map(\.id)
        for id in leftover { browser.close(id) }
        AppLog.write("check tab-drag: closed \(leftover.count) pages left by earlier checks")
        let before = Set(browser.tabs.map(\.id))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tab-drag-check", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var made: [String] = []
        for _ in 0..<3 { made.append("web:" + browser.newTab(activate: false)) }   // blank pages: nothing is loaded
        func label(_ id: String?) -> String { id.flatMap { made.firstIndex(of: $0) }.map { ["A", "B", "C"][$0] } ?? (id == nil ? "-" : "other") }
        let (a, b, c) = (made[0], made[1], made[2])

        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1280, height: 800),
                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(model))
        win.orderFront(nil)
        // Any other window that shows up is put away at once and ends the check.
        var strayWindow = false
        let guardTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                for w in NSApp.windows where w !== win && w.isVisible && w.parent !== win {
                    w.orderOut(nil); w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
                    if !strayWindow { AppLog.write("check tab-drag: FAIL a window opened by itself (\(w.title)); put away") }
                    strayWindow = true
                }
            }
        }
        func describe() -> String {
            func r(_ x: NSRect?) -> String { x.map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" } ?? "none" }
            let top = drag.drawn(.top, in: win).map { "\(label($0.id))\(r($0.frame))" }.joined(separator: " ")
            let side = drag.drawn(.sidebar, in: win).map { "\(label($0.id))\(r($0.frame))" }.joined(separator: " ")
            return "top_area=\(r(drag.drawnArea(.top, in: win))) side_area=\(r(drag.drawnArea(.sidebar, in: win))) own_window_button=\(r(drag.drawnOwnWindowButton(in: win))) top_tabs=[\(top)] side_tabs=[\(side)]"
        }

        func settle(_ ms: Int = 450) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint) {
            guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                             pressure: type == .leftMouseUp ? 0 : 1) else { return }
            NSApp.sendEvent(e)
        }
        func frame(_ id: String, _ zone: TabZone) -> NSRect? { drag.drawn(zone, in: win).first { $0.id == id }?.frame }
        func centre(_ r: NSRect) -> NSPoint { NSPoint(x: r.midX, y: r.midY) }
        /// Press on a tab, move, and let go at the point `to` gives (asked for after the drag has
        /// begun, because the top bar only comes back once a drag is under way).
        func dragTab(_ id: String, from zone: TabZone, to: () -> NSPoint?, release: Bool = true) async -> Bool {
            guard let start = frame(id, zone).map(centre) else { return false }
            mouse(.leftMouseDown, start)
            mouse(.leftMouseDragged, NSPoint(x: start.x + 3, y: start.y - 2))     // not yet a drag
            mouse(.leftMouseDragged, NSPoint(x: start.x + 9, y: start.y - 8))
            await settle(350)
            guard let end = to() else { mouse(.leftMouseUp, start); return false }
            mouse(.leftMouseDragged, NSPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2))
            mouse(.leftMouseDragged, end)
            await settle(120)
            if release { mouse(.leftMouseUp, end); await settle() }
            return true
        }
        func zone(_ id: String) -> TabZone? { model.tabPlacement.zone(of: id) }
        func reset() async {
            model.sidebarTabsAboveMail = nil
            model.sidebarTabIDs = []
            model.filter = .webPage(String(a.dropFirst(4)))
            await settle(700)
        }

        let layouts: [(String, () -> Void)] = [
            ("sidebar", { model.compactLayout = false; model.tabsMode = false }),
            ("tabs", { model.compactLayout = false; model.tabsMode = true }),
            ("compact", { model.tabsMode = true; model.compactLayout = true; model.compactMailSidebar = true }),
        ]
        for (name, apply) in layouts {
            layoutName = name
            apply()
            await reset()
            let barHeight = drag.drawnArea(.top, in: win)?.height ?? 0
            AppLog.write("check tab-drag: \(name) drawn \(describe())")
            check("setup", frame(a, .top) != nil && frame(b, .top) != nil && drag.drawnArea(.sidebar, in: win) != nil && model.sidebarUsable,
                  "top_tabs=\(drag.drawn(.top, in: win).count) sidebar_area=\(drag.drawnArea(.sidebar, in: win) != nil)")

            // A click is not a drag.
            if let p = frame(b, .top).map(centre) {
                let was = model.tabPlacement
                mouse(.leftMouseDown, p); mouse(.leftMouseDragged, NSPoint(x: p.x + 2, y: p.y + 1)); mouse(.leftMouseUp, p)
                await settle(200)
                check("click_moves_nothing", model.tabPlacement == was && !drag.active)
            }

            // Top bar → sidebar.
            var ok = await dragTab(a, from: .top) { drag.drawnArea(.sidebar, in: win).map { NSPoint(x: $0.midX, y: $0.midY) } }
            check("top_to_sidebar", ok && zone(a) == .sidebar && frame(a, .sidebar) != nil, "zone=\(zone(a)?.rawValue ?? "none")")

            // Sidebar → top bar, in front of the first tab there. THE reported bug.
            let firstTop = model.tabs.first?.id ?? ""
            ok = await dragTab(a, from: .sidebar) { frame(firstTop, .top).map { NSPoint(x: $0.minX + 4, y: $0.midY) } }
            check("sidebar_back_to_top", ok && zone(a) == .top && model.tabs.first?.id == a && frame(a, .top) != nil,
                  "zone=\(zone(a)?.rawValue ?? "none") first=\(label(model.tabs.first?.id))")

            // Reorder on the top bar: the first tab goes behind the last.
            let lastTop = model.tabs.last?.id ?? ""
            ok = await dragTab(a, from: .top) { frame(lastTop, .top).map { NSPoint(x: $0.maxX - 3, y: $0.midY) } }
            check("reorder_on_top", ok && model.tabs.last?.id == a && zone(a) == .top, "last=\(label(model.tabs.last?.id))")

            // Let go over the page: nothing moves.
            var was = model.tabPlacement
            ok = await dragTab(b, from: .top) { NSPoint(x: 800, y: 300) }
            check("drop_on_the_page_moves_nothing", ok && model.tabPlacement == was && !drag.active)

            // Esc during a drag: nothing moves.
            was = model.tabPlacement
            ok = await dragTab(b, from: .top, to: { drag.drawnArea(.sidebar, in: win).map { NSPoint(x: $0.midX, y: $0.midY) } }, release: false)
            let during = drag.active
            if let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: win.windowNumber, context: nil, characters: "\u{1b}",
                                          charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { NSApp.sendEvent(esc) }
            mouse(.leftMouseUp, NSPoint(x: 100, y: 300))
            await settle(250)
            check("esc_cancels", ok && during && !drag.active && model.tabPlacement == was, "dragging_before_esc=\(during)")

            // Every tab into the sidebar, one drag each.
            for id in model.tabs.map(\.id) {
                _ = await dragTab(id, from: .top) { drag.drawnArea(.sidebar, in: win).map { NSPoint(x: $0.midX, y: $0.minY + 60) } }
                if zone(id) != .sidebar || strayWindow { break }      // one wrong drop is enough to know
            }
            await settle(500)
            let gone = drag.drawnArea(.top, in: win) == nil
            check("all_in_sidebar_puts_the_top_bar_away", model.tabs.isEmpty && model.hidesTopBar && gone && barHeight > 20,
                  "top_tabs=\(model.tabs.count) bar_on_screen=\(!gone) height_given_to_the_page=\(Int(barHeight))")

            // A new tab opens on the top bar even while every tab is in the sidebar and you are on one:
            // the top bar comes back to hold it.
            if let t = model.sidebarTabs.first { model.filter = t.filter }
            await settle(200)
            let sideBefore = model.sidebarTabs.map(\.id)
            model.newBrowserTab()
            await settle(500)
            let newID = browser.tabs.last.map { "web:" + $0.id } ?? ""
            check("new_tab_opens_on_the_top_bar", zone(newID) == .top && model.sidebarTabs.map(\.id) == sideBefore
                  && !model.hidesTopBar && drag.drawnArea(.top, in: win) != nil,
                  "zone=\(zone(newID)?.rawValue ?? "none") top_tabs=\(model.tabs.count)")
            if !newID.isEmpty { browser.close(String(newID.dropFirst(4))) }
            await settle(400)
            // ⌘1 counts the sidebar's tabs while the top bar is away.
            model.focusTab(1)
            check("numbers_count_sidebar_tabs", model.hidesTopBar && model.filter == model.sidebarTabs.first?.filter)

            // Reorder in the sidebar: the last row goes above the first.
            let firstSide = model.sidebarTabs.first?.id ?? "", lastSide = model.sidebarTabs.last?.id ?? ""
            ok = await dragTab(lastSide, from: .sidebar) { frame(firstSide, .sidebar).map { NSPoint(x: $0.midX, y: $0.midY + 5) } }
            check("reorder_in_sidebar", ok && model.sidebarTabs.first?.id == lastSide && model.sidebarTabs.count >= 3,
                  "first=\(label(model.sidebarTabs.first?.id))")

            // With the top bar away, starting a drag brings it back to drop on.
            var cameBack = false
            ok = await dragTab(c, from: .sidebar) {
                let area = drag.drawnArea(.top, in: win)
                cameBack = area != nil
                return area.map { NSPoint(x: $0.midX, y: $0.midY) }
            }
            await settle(400)
            check("top_bar_comes_back_for_a_drag", ok && cameBack && zone(c) == .top && !model.hidesTopBar && frame(c, .top) != nil,
                  "came_back=\(cameBack) zone=\(zone(c)?.rawValue ?? "none")")

            // Nothing was lost or doubled on the way.
            let p = model.tabPlacement
            check("nothing_dropped_on_the_own_window_button", drag.ownWindowDrops == 0, "drops=\(drag.ownWindowDrops)")
            if strayWindow { break }
            check("no_tab_lost_or_doubled", Set(p.top).isDisjoint(with: p.sidebar) && p.top.count + p.sidebar.count == model.allTabs.count
                  && made.allSatisfy { p.zone(of: $0) != nil }, "top=\(p.top.count) sidebar=\(p.sidebar.count) all=\(model.allTabs.count)")
        }

        // The Tabs section and Mail change places: by dropping a tab on Mail, and by dragging a heading.
        for (name, compact) in [("tabs_mail_order", false), ("compact_mail_order", true)] {
            layoutName = name
            model.tabsMode = true; model.compactLayout = compact; model.compactMailSidebar = true
            await reset()
            func mail() -> NSRect? { drag.drawnSection(.mail, in: win) }
            func tabsAbove() -> Bool? {
                guard let m = mail(), let t = drag.drawnSection(.tabs, in: win) else { return nil }
                return t.midY > m.midY
            }
            func dragHeading(_ s: SidebarSection, to end: NSPoint?) async -> Bool {
                guard let start = drag.drawnSectionHandle(s, in: win).map(centre), let end else { return false }
                mouse(.leftMouseDown, start)
                mouse(.leftMouseDragged, NSPoint(x: start.x + 9, y: start.y - 8))
                let began = drag.draggingSection == s
                mouse(.leftMouseDragged, end)
                await settle(120)
                mouse(.leftMouseUp, end)
                await settle()
                return began && drag.draggingSection == nil
            }
            model.placeTab(a, zone: .sidebar, before: nil, via: "check")
            model.placeTab(b, zone: .sidebar, before: nil, via: "check")
            await settle()
            check("starts_in_the_usual_place", tabsAbove() == !compact, "tabs_above=\(String(describing: tabsAbove()))")
            model.setSidebarTabsAboveMail(false, via: "check")
            await settle()
            check("tabs_start_below_mail", tabsAbove() == false)
            var ok = await dragTab(b, from: .sidebar) { mail().map { NSPoint(x: $0.midX, y: $0.maxY - 8) } }
            check("sidebar_tab_to_top_of_mail", ok && tabsAbove() == true && model.sidebarTabs.map(\.id) == [b, a],
                  "tabs_above=\(String(describing: tabsAbove())) order=\(model.sidebarTabs.map { label($0.id) })")
            check("the_place_is_remembered", UserDefaults.standard.object(forKey: "sidebar.tabsAboveMail") as? Bool == true)
            ok = await dragTab(b, from: .sidebar) { mail().map { NSPoint(x: $0.midX, y: $0.minY + 8) } }
            check("sidebar_tab_to_under_mail", ok && tabsAbove() == false && model.sidebarTabs.map(\.id) == [a, b],
                  "tabs_above=\(String(describing: tabsAbove())) order=\(model.sidebarTabs.map { label($0.id) })")
            ok = await dragTab(c, from: .top) { mail().map { NSPoint(x: $0.midX, y: $0.maxY - 8) } }
            check("top_bar_tab_to_top_of_mail", ok && tabsAbove() == true && model.sidebarTabs.map(\.id) == [c, a, b],
                  "tabs_above=\(String(describing: tabsAbove())) order=\(model.sidebarTabs.map { label($0.id) })")
            ok = await dragHeading(.mail, to: drag.drawnSection(.tabs, in: win).map { NSPoint(x: $0.midX, y: $0.maxY - 4) })
            check("mail_heading_above_tabs", ok && tabsAbove() == false)
            ok = await dragHeading(.tabs, to: mail().map { NSPoint(x: $0.midX, y: $0.maxY - 4) })
            check("tabs_heading_above_mail", ok && tabsAbove() == true)
            ok = await dragHeading(.tabs, to: NSPoint(x: 800, y: 300))
            check("heading_dropped_on_the_page_moves_nothing", ok && tabsAbove() == true && model.sidebarTabs.map(\.id) == [c, a, b])
            if strayWindow { break }
        }

        // Many tabs (the bar and the sidebar both overflow): the same drags still land where they are dropped.
        layoutName = "crowded"
        model.compactLayout = false; model.tabsMode = true
        var extra: [String] = []
        for _ in 0..<26 { extra.append(browser.newTab(activate: false)) }
        await reset()
        let shownTop = drag.drawn(.top, in: win).filter { $0.frame.width > 12 }.sorted { $0.frame.minX < $1.frame.minX }
        AppLog.write("check tab-drag: crowded tabs=\(model.tabs.count) drawn_on_top=\(shownTop.count) \(describe().prefix(140))")
        if shownTop.count >= 2 {
            let (first, second) = (shownTop[0].id, shownTop[1].id)
            var ok = await dragTab(first, from: .top) { drag.drawnArea(.sidebar, in: win).map { NSPoint(x: $0.midX, y: $0.midY) } }
            check("top_to_sidebar", ok && zone(first) == .sidebar && frame(first, .sidebar) != nil)
            ok = await dragTab(first, from: .sidebar) { frame(second, .top).map { NSPoint(x: $0.minX + 4, y: $0.midY) } }
            check("sidebar_back_to_top", ok && zone(first) == .top)
            model.moveAllTabs(to: .sidebar)
            await settle(700)
            let row = drag.drawn(.sidebar, in: win).filter { $0.frame.height > 12 }.sorted { $0.frame.maxY > $1.frame.maxY }.dropFirst(2).first?.id ?? ""
            check("all_in_sidebar_puts_the_top_bar_away", model.hidesTopBar && drag.drawnArea(.top, in: win) == nil && !row.isEmpty,
                  "rows_drawn=\(drag.drawn(.sidebar, in: win).count) of \(model.sidebarTabs.count)")
            ok = await dragTab(row, from: .sidebar) { drag.drawnArea(.top, in: win).map { NSPoint(x: $0.midX, y: $0.midY) } }
            await settle(400)
            check("sidebar_row_back_to_top", ok && zone(row) == .top && !model.hidesTopBar && frame(row, .top) != nil)
            model.moveAllTabs(to: .top)
            await settle(500)
            check("move_all_back_to_top", model.sidebarTabs.isEmpty && model.tabs.count == model.allTabs.count)
        } else {
            check("setup", false, "fewer than two tabs drawn")
        }
        check("nothing_dropped_on_the_own_window_button", drag.ownWindowDrops == 0, "drops=\(drag.ownWindowDrops)")
        let p = model.tabPlacement
        check("no_tab_lost_or_doubled", Set(p.top).isDisjoint(with: p.sidebar) && p.top.count + p.sidebar.count == model.allTabs.count,
              "top=\(p.top.count) sidebar=\(p.sidebar.count) all=\(model.allTabs.count)")
        for id in extra { browser.close(id) }
        await settle(300)

        // Compact with its column put away: the left edge brings the column back and takes the tab.
        layoutName = "compact_no_column"
        model.tabsMode = true; model.compactLayout = true; model.compactMailSidebar = false
        await reset()
        check("all_tabs_on_top_without_a_sidebar", model.tabs.count == model.allTabs.count && drag.drawnArea(.sidebar, in: win) == nil)
        let ok = await dragTab(a, from: .top) { NSPoint(x: 20, y: 300) }
        await settle(600)
        check("left_edge_brings_the_sidebar_back", ok && model.compactMailSidebar && zone(a) == .sidebar && frame(a, .sidebar) != nil,
              "column=\(model.compactMailSidebar) zone=\(zone(a)?.rawValue ?? "none")")
        // Putting the column away again puts its tabs back on the top bar: never out of reach.
        model.compactMailSidebar = false
        await settle(600)
        check("no_sidebar_means_every_tab_on_top", frame(a, .top) != nil && model.tabs.count == model.allTabs.count)

        // Accounts: a new Instagram one lands in the sidebar, and Remove leaves nothing of it behind.
        layoutName = "accounts"
        model.tabsMode = true; model.compactLayout = true; model.compactMailSidebar = true
        await reset()
        let ig = InstagramProfiles.shared
        InstagramProfiles.checkHome = URL(string: "about:blank")   // never the real site
        let had = Set(ig.profiles.map(\.id))
        model.addWebAccount(site: "instagram"); model.addWebAccount(site: "instagram"); model.addWebAccount(site: "fansly")
        let new = ig.profiles.filter { !had.contains($0.id) }
        for p in new { ig.setRequireVPN(p.id, false) }
        if new.count == 3 {
            let (one, two, fan) = (new[0], new[1], new[2])
            let (t1, t2) = ("ig:" + one.id.uuidString, "ig:" + two.id.uuidString)
            check("new_instagram_goes_in_the_sidebar", zone(t1) == .sidebar && zone(t2) == .sidebar && zone("ig:" + fan.id.uuidString) == .top)
            check("new_accounts_need_the_vpn", new.allSatisfy(\.requireVPN) && one.name != two.name)
            model.filter = .instagram(one.id)
            await settle(1200)
            check("its_page_is_open", ig.isLive(one.id) && frame(t1, .sidebar) != nil)
            if let cookie = HTTPCookie(properties: [.name: "x", .value: "y", .domain: ".example.com", .path: "/", .expires: Date().addingTimeInterval(3600)]) {
                await ig.webView(for: one.id).configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
            func stored(_ id: UUID) async -> Bool { await WKWebsiteDataStore.allDataStoreIdentifiers.contains(id) }
            let was = await stored(one.id)
            AgentActivity.shared.pause(lane: InstagramProfiles.lane(one.id), label: one.name)
            model.removeWebAccount(one.id)
            await settle(600)
            check("removed_from_everywhere", !ig.profiles.contains { $0.id == one.id } && !ig.isLive(one.id) && zone(t1) == nil
                  && !model.sidebarTabIDs.contains(t1) && !model.tabOrderRaw.contains(t1) && model.filter != .instagram(one.id)
                  && AgentActivity.shared.pauses[InstagramProfiles.lane(one.id)] == nil,
                  "live=\(ig.isLive(one.id)) zone=\(zone(t1)?.rawValue ?? "none") side=\(model.sidebarTabIDs.contains(t1)) order=\(model.tabOrderRaw.contains(t1)) showing=\(model.filter == .instagram(one.id))")
            check("the_other_one_stays", zone(t2) == .sidebar && ig.profiles.contains { $0.id == two.id })
            var gone = false
            for _ in 0..<40 where !gone { gone = !(await stored(one.id)); if !gone { await settle(500) } }
            check("its_saved_login_is_erased", was && gone, "was=\(was) gone=\(gone)")
            let again = ig.addProfile()
            check("a_freed_name_is_used_again", ig.profiles.first { $0.id == again }?.name == one.name)
            for id in [two.id, fan.id, again] { model.removeWebAccount(id) }
            await settle(2500)
        } else { check("accounts_added", false, "\(new.count)") }
        InstagramProfiles.checkHome = nil

        guardTimer.invalidate()
        check("no_window_opened_by_itself", !strayWindow)
        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        model.tabsMode = saved.tabs; model.compactLayout = saved.compact; model.compactMailSidebar = saved.column
        model.tabOrderRaw = saved.order; model.sidebarTabIDs = saved.side; model.sidebarTabsAboveMail = saved.above
        model.filter = saved.filter; StudioMode.shared.activeSpace = saved.space
        win.contentView = nil
        win.close()
        try? FileManager.default.removeItem(at: dir)
        AppLog.write("check tab-drag: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}
