import Foundation

/// What ⌘W should do in the window in front. Kept separate from AppKit so it can be checked
/// without opening Frequency: Settings and the other small windows close, the main window closes
/// its current tab, and anything else keeps AppKit's normal behaviour.
enum WindowShortcuts {
    enum CommandW: Equatable {
        case closeSideWindow
        case closeTab
        case leaveToAppKit
    }

    /// `composerInFront`: an email window is a real window with its own Save/Discard prompt, so ⌘W
    /// must close it (and ask), never close a tab behind it.
    static func commandW(keyWindowIsMain: Bool, sideWindowInFront: Bool,
                         composerInFront: Bool = false) -> CommandW {
        if composerInFront { return .leaveToAppKit }
        if sideWindowInFront { return .closeSideWindow }
        return keyWindowIsMain ? .closeTab : .leaveToAppKit
    }

    /// ⌘L focuses the browser address bar when the front window shows a browser tab and the app is unlocked.
    static func commandL(hasAddressBar: Bool, locked: Bool) -> Bool {
        hasAddressBar && !locked
    }
}
