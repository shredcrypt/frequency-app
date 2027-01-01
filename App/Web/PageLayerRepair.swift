import AppKit
import WebKit

/// When Frequency comes forward, a page from a tab you left can still be in the window
/// (this showed up after another app, including the empty test app, closed). Take those out.
/// The page stays in memory. It is only removed from the window.
@MainActor
enum PageLayerRepair {
    static func repair(window: NSWindow, filter: InboxFilter) {
        // Only the main window's tabs. Clicking into "Your turn" or a sign-in pop-up makes that
        // window the main one; taking its page out left it blank (Profile 3 logins, Google sign-in).
        guard isMainBrowserWindow(window) else { return }
        guard filter.isFullPane else { return }
        switch filter {
        case .stream, .history, .imageStudio: return
        default: break
        }
        guard let root = window.contentView else { return }
        let keep = visiblePage(filter)
        let stray = PageMount.webPages(in: root).filter { $0 !== keep && !isProtected($0) }
        guard !stray.isEmpty else { return }
        for page in stray { page.removeFromSuperview() }
        AppLog.write("pages: put away \(stray.count) page(s) still showing behind this tab")
    }

    /// Windows that hold their own page on purpose and must never be "repaired".
    static func isMainBrowserWindow(_ window: NSWindow) -> Bool {
        if window is NSPanel { return false }
        let id = window.identifier?.rawValue ?? ""
        if id == "agent-task" || id.hasPrefix("tab-popout") || id.hasPrefix("composer-") { return false }
        return !PopupWindows.shared.isPopupWindow(window)
    }

    /// Pages that are not tabs: the agent's live page and sign-in pop-ups.
    static func isProtected(_ page: WKWebView) -> Bool {
        // A task page that became a tab is a tab like any other.
        AgentActivity.shared.ownsPage(page)
            || PopupWindows.shared.isShowing(page)
    }

    private static func visiblePage(_ filter: InboxFilter) -> WKWebView? {
        switch filter {
        case .youtube: return YouTubeBrowser.shared.view
        case .webPage(let id): return BrowserModel.shared.view(for: id)
        case .instagram(let id): return InstagramProfiles.shared.webViews[id]
        default: return nil
        }
    }
}
