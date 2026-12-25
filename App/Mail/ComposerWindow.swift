import AppKit
import SwiftUI

/// One real, movable window per open email. Closing it asks whether to keep the draft or throw it
/// away, and a kept draft comes back the next time the same reply (or a new email) is started.
@MainActor
final class ComposerWindow: NSObject, NSWindowDelegate {
    static let shared = ComposerWindow()

    private var windows: [UUID: NSWindow] = [:]
    private var sessions: [UUID: ComposerSession] = [:]
    private var keys: [String: UUID] = [:]
    /// Windows that are closing on purpose (sent, saved, discarded): skip the save prompt.
    private var closing = Set<UUID>()

    private override init() { super.init() }

    /// Bring an already-open composer for this reply to the front instead of opening a second one.
    func bringToFront(key: String) -> Bool {
        guard let id = keys[key], let window = windows[id] else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// `offscreen` is only used by the empty test app's check, so a check window never appears
    /// over the person's work and never takes the keyboard.
    func show(_ session: ComposerSession, offscreen: Bool = false) {
        if bringToFront(key: session.key) { return }

        let view = MailComposerView(
            session: session,
            onSend: { [weak self] in self?.sent(session.id) },
            onSaveDraft: { [weak self] in self?.saveAndClose(session.id) },
            onDiscard: { [weak self] in self?.discardAndClose(session.id) }
        ).snooped(10, keepsState: true).environment(AppModel.shared)

        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = Snooper.shared.on ? "Email" : session.windowTitle
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.identifier = NSUserInterfaceItemIdentifier("composer-\(session.id.uuidString)")
        w.contentMinSize = NSSize(width: 560, height: 420)
        w.setFrameAutosaveName("FrequencyComposer")
        if offscreen {
            w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        } else if w.frame.origin == .zero {
            w.center()
        }

        windows[session.id] = w
        sessions[session.id] = session
        keys[session.key] = session.id
        if offscreen {
            w.orderFront(nil)
        } else {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        AppLog.write("mail: composer window opened")
    }

    private func id(of window: NSWindow) -> UUID? {
        windows.first { $0.value === window }?.key
    }

    /// Test app only: the real window and live session for a draft key, so a check can look at
    /// what was actually built (and type into it) without guessing.
    func window(forKey key: String) -> NSWindow? { keys[key].flatMap { windows[$0] } }
    func session(forKey key: String) -> ComposerSession? { keys[key].flatMap { sessions[$0] } }

    /// True when this window is one of our email windows, so ⌘W closes it instead of a tab.
    func isComposer(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return windows.values.contains { $0 === window }
    }

    /// Test app only: close without the save prompt, leaving any saved draft untouched.
    func closeForCheck(_ key: String) {
        guard let id = keys[key] else { return }
        closeWithoutPrompt(id)
    }

    // MARK: closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let id = id(of: sender), let session = sessions[id] else { return true }
        if closing.contains(id) { return true }
        guard session.hasContent else {
            ComposerDraftStore.shared.remove(session.key)
            return true
        }
        let alert = NSAlert()
        alert.messageText = "Save this draft?"
        alert.informativeText = "Keep it to finish later, or throw it away."
        alert.addButton(withTitle: "Save Draft")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            ComposerDraftStore.shared.save(session.saved)
            AppLog.write("mail: draft saved")
            return true
        case .alertSecondButtonReturn:
            ComposerDraftStore.shared.remove(session.key)
            AppLog.write("mail: draft discarded")
            return true
        default:
            return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let id = id(of: w) else { return }
        let key = sessions[id]?.key
        // Drop the view on the next turn of the run loop; AppKit is still using the window now.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.windows[id] = nil
            self.sessions[id] = nil
            if let key { self.keys[key] = nil }
            self.closing.remove(id)
            w.contentViewController = nil
            w.delegate = nil
            MemoryTrim.soon()
        }
    }

    private func sent(_ id: UUID) {
        guard let session = sessions[id] else { return }
        ComposerDraftStore.shared.remove(session.key)
        closeWithoutPrompt(id)
    }

    private func saveAndClose(_ id: UUID) {
        guard let session = sessions[id] else { return }
        ComposerDraftStore.shared.save(session.saved)
        AppLog.write("mail: draft saved")
        closeWithoutPrompt(id)
    }

    private func discardAndClose(_ id: UUID) {
        guard let session = sessions[id] else { return }
        ComposerDraftStore.shared.remove(session.key)
        AppLog.write("mail: draft discarded")
        closeWithoutPrompt(id)
    }

    private func closeWithoutPrompt(_ id: UUID) {
        closing.insert(id)
        windows[id]?.close()
    }

    /// Quitting Frequency keeps every open composer, so nothing typed is lost.
    func persistOpenDrafts() {
        for session in sessions.values where session.hasContent {
            ComposerDraftStore.shared.save(session.saved)
        }
    }
}
