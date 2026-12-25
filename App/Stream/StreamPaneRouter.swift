import AppKit
import SwiftUI

/// One Stream pane is shared by the sidebar tab and any separate Stream window. Only the pane
/// that is showing Stream owns the view; the other shows a one-click "switch here" card. That
/// keeps a single player engine in memory instead of two.
@MainActor
final class StreamPaneRouter: ObservableObject {
    static let shared = StreamPaneRouter()

    @Published private(set) var activeID: UUID?
    /// True while the player has the whole screen. Frequency hides its tabs and sidebar then, so
    /// full screen really is just the video.
    @Published private(set) var fullScreen = false
    /// Registered by `RootView` so Stream only ever hides chrome on Frequency's main window,
    /// never relying on fragile window titles that web pages overwrite.
    weak var mainWindow: NSWindow?
    let main = StreamMainWindow()

    private init() {}

    /// True only for Frequency's main window, preferring the live reference registered by `RootView`
    /// and falling back to `MainWindow.isMain` before the anchor attaches.
    func isMainWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        if let mainWindow { return window === mainWindow }
        return MainWindow.isMain(window)
    }

    /// A Stream pane just appeared. Take it only if no other pane is already showing Stream.
    func request(_ id: UUID) {
        if activeID == nil { activeID = id }
    }

    /// One click on the empty pane moves the same Stream view there.
    func switchTo(_ id: UUID) {
        guard activeID != id else { return }
        activeID = id
        AppLog.write("stream: switched to another Stream pane")
    }

    /// The player entered or left the whole-screen view. RootView watches this and hides the top
    /// tabs and the sidebar, so the video is not boxed in by Frequency's own chrome.
    func setFullScreen(_ on: Bool) {
        guard fullScreen != on else { return }
        fullScreen = on
        AppLog.write("stream: full screen \(on ? "on" : "off")")
    }

    /// Bring Frequency back to the Stream tab (used by the mini player's "Back to tab" button).
    func returnToStreamTab() {
        AppModel.shared.filter = .stream
        if let win = mainWindow {
            win.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
    }

    /// The pane itself was removed (tab closed, window closed).
    func close(_ id: UUID) {
        guard activeID == id else { return }
        main.hidden()
        activeID = nil
        // The player is gone from this tab, so Frequency's tabs and sidebar must come back.
        setFullScreen(false)
        AppLog.write("stream: pane closed")
    }

    /// Safety net for a player that went away without telling us (a crash in its own view, a tab
    /// switched out from under it, the window closed during full screen). If Frequency still thinks
    /// the whole screen belongs to Stream but nothing is playing, give the tabs and sidebar back.
    /// Called when the app becomes active, when the filter changes, and when a tab is restored.
    func reconcile() {
        guard fullScreen else { return }
        let playing = activeID != nil && main.view.superview != nil && isMainWindow(main.view.window)
        guard !playing || AppModel.shared.filter != .stream else { return }
        AppLog.write("stream: full screen reset (player no longer on screen)")
        setFullScreen(false)
    }

    func attach(_ id: UUID, to container: NSView) {
        guard activeID == id else { return }
        if main.view.superview !== container {
            main.view.removeFromSuperview()
            main.view.frame = container.bounds
            main.view.autoresizingMask = [.width, .height]
            container.addSubview(main.view)
            main.start()
        }
        main.shown()
    }

    /// A tab click: put the keyboard on whatever Stream screen is showing.
    func focus(_ id: UUID) {
        guard activeID == id else { return }
        main.focus()
    }

    func detach(_ id: UUID, from container: NSView) {
        // During a switch activeID has already changed, so this does not sleep the player.
        guard activeID == id, main.view.superview === container else { return }
        main.hidden()
        main.view.removeFromSuperview()
    }
}
