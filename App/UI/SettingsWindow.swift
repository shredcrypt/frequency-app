import AppKit
import os
import SwiftUI

private struct SettingsLocalizedRoot: View {
    @State private var languageManager = AppLanguageManager.shared
    var body: some View {
        SettingsView()
            .environment(AppModel.shared)
            .environment(\.locale, languageManager.locale)
            .onChange(of: languageManager.language) { _, _ in
                SettingsWindow.shared.updateTitle()
            }
    }
}

/// Settings lives in a window that exists only while it's open. SwiftUI's built-in Settings scene
/// keeps its whole view tree alive after you close it (~40 MB); this one is torn down on close.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?

    func updateTitle() {
        window?.title = AppLanguageManager.shared.tr("Frequency Settings")
    }

    static func show(tab: String? = nil) {
        if let tab { UserDefaults.standard.set(tab, forKey: "settings.tab") }
        shared.show()
    }

    func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let host = NSHostingController(rootView: SettingsLocalizedRoot())
        let w = NSWindow(contentViewController: host)
        w.title = AppLanguageManager.shared.tr("Frequency Settings")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.minSize = NSSize(width: 820, height: 580)
        w.setContentSize(NSSize(width: 920, height: 680))
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The small Frequency window in front (Settings, the Fanvue scheduler, …), if any. The main
    /// window is identified by its `main` identifier and is never returned here.
    static var sideWindowInFront: NSWindow? {
        // keyWindow is nil while another app is active (e.g. the menu was reached from the
        // background), so fall back to the main window, then the front-most normal window.
        let front = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first {
            $0.isVisible && !$0.isMiniaturized && !($0 is NSPanel) && $0.level == .normal
        }
        guard let key = front,
              key.identifier?.rawValue.hasPrefix("main") != true,
              key.styleMask.contains(.closable) else { return nil }
        return key
    }

    /// ⌘W belongs to the window in front. When that is Settings (or another small Frequency window
    /// like the Fanvue scheduler), close that window and leave the browser tab behind it alone.
    /// Returns true when it closed something, so the caller doesn't also close a tab.
    @discardableResult
    static func closeFrontSideWindow() -> Bool {
        guard let key = sideWindowInFront else { return false }
        let isSettings = key === shared.window
        key.performClose(nil)
        AppLog.write(isSettings ? "settings: closed with cmd+w" : "window: closed \"\(key.title)\" with cmd+w (tab behind kept)")
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if window === closing { window = nil }
        // Drop the views on the next turn of the run loop (AppKit is still using the window right now).
        DispatchQueue.main.async {
            closing.contentViewController = nil
            closing.delegate = nil
            Task { @MainActor in MemoryTrim.soon() }
        }
    }
}

/// Hands memory the app has already freed back to macOS. Without this, freed pages stay counted
/// against Frequency in Activity Monitor until the system is short on memory.
enum MemoryTrim {
    private enum Kind { case soon, background }
    @MainActor private static var pending: Task<Void, Never>?
    @MainActor private static var pendingKind: Kind?
    @MainActor private static var worker: Task<Void, Never>?
    @MainActor private static var shuttingDown = false
    @MainActor private static var lastCoreTrim: TimeInterval = -.infinity
    @MainActor private static var lastPressureTrim: TimeInterval = -.infinity

    @MainActor static func soon(after seconds: Double = 1.5) {
        guard !shuttingDown, !FlowMode.shared.on else { return } // Keep Everything Loaded: don't hand memory back
        schedule(after: seconds, kind: .soon)
    }

    /// You switched to another app: drop the decoded-image cache, SQLCipher page cache, and Go core heap too.
    @MainActor static func background() {
        guard !shuttingDown, !FlowMode.shared.on else { return } // pages and images stay warm on purpose
        schedule(after: 5, kind: .background)
    }

    /// Immediate trim under macOS memory pressure (reclaims caches in both the Swift UI and Go core).
    @MainActor static func pressure() {
        guard !shuttingDown, !FlowMode.shared.on else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime - lastPressureTrim >= 5 else { return }
        lastPressureTrim = nowUptime
        pending?.cancel()
        pending = nil
        pendingKind = nil
        TabSnapshotCache.shared.clear()
        ImageStudioStore.shared.trimMemory()
        StreamImages.shared.purge()
        RemoteThumbs.shared.clear()
        AppModel.shared.trimLoadedWindows(includeMessages: true)
        trimCoreIfDue(minInterval: 10)
        let db = AppModel.shared.db
        let previous = worker
        worker = Task.detached(priority: .utility) {
            await previous?.value
            guard !Task.isCancelled else { return }
            await Thumbnails.shared.clear()
            URLCache.shared.removeAllCachedResponses()
            await db?.releaseMemory()
            guard !Task.isCancelled else { return }
            now()
        }
    }

    @MainActor static func cancelBackground() {
        if pendingKind == .background {
            pending?.cancel()
            pending = nil
            pendingKind = nil
        }
    }

    @MainActor static func stop() {
        shuttingDown = true
        pending?.cancel()
        pending = nil
        pendingKind = nil
        worker?.cancel()
        worker = nil
    }

    @MainActor private static func trimCoreIfDue(minInterval: TimeInterval) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime - lastCoreTrim >= minInterval, AppModel.shared.core.isReady else { return }
        lastCoreTrim = nowUptime
        Task(priority: .utility) {
            _ = try? await AppModel.shared.core.call("memory.trim", [:])
        }
    }

    @MainActor private static func schedule(after seconds: Double, kind: Kind) {
        pending?.cancel()
        pendingKind = kind
        let delay = max(0, seconds)
        pending = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, !shuttingDown, !FlowMode.shared.on else { return }
            if kind == .background, NSApp?.isActive == true { return }
            pending = nil
            pendingKind = nil
            let db = kind == .background ? AppModel.shared.db : nil
            if kind == .background {
                TabSnapshotCache.shared.clear()
                ImageStudioStore.shared.trimMemory()
                StreamImages.shared.purge()
                RemoteThumbs.shared.clear()
                AppModel.shared.trimLoadedWindows(includeMessages: false)
                trimCoreIfDue(minInterval: 30)
            }
            let previous = worker
            worker = Task.detached(priority: .utility) {
                await previous?.value
                guard !Task.isCancelled else { return }
                if kind == .background {
                    await Thumbnails.shared.clear()
                    URLCache.shared.removeAllCachedResponses()
                    await db?.releaseMemory()
                }
                guard !Task.isCancelled else { return }
                now()
            }
        }
    }

    nonisolated static func now() {
        let freed = malloc_zone_pressure_relief(nil, 0)
        log.debug("memory trim returned \(freed / 1024, privacy: .public) KB")
    }
    nonisolated private static let log = Logger(subsystem: "local.frequency.app", category: "memory")
}
