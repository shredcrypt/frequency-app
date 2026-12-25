import AppKit

/// Test app only (`--check-composer`): opens a real composer window far off every screen, types
/// into it, saves the draft, closes and reopens it, and writes what actually happened to app.log.
/// Nothing is sent, no account is needed, and the real Frequency app ignores the flag.
@MainActor
enum ComposerCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-composer") else { return }
        Task { await run() }
    }

    private static func run() async {
        let key = "check:composer"
        let store = ComposerDraftStore.shared
        store.remove(key)

        // 1. A real window (not a sheet) that can be moved and resized.
        let first = ComposerSession(draft: ComposerDraft(key: key, accountID: 1, subject: "Draft check"),
                                    body: "")
        ComposerWindow.shared.show(first, offscreen: true)
        if let w = ComposerWindow.shared.window(forKey: key) {
            let style = w.styleMask
            AppLog.write("check composer: window=\(type(of: w)) titled=\(style.contains(.titled)) "
                         + "closable=\(style.contains(.closable)) resizable=\(style.contains(.resizable)) "
                         + "movable=\(w.isMovable) sheet=\(w.sheetParent != nil)")
        } else {
            AppLog.write("check composer: FAILED to create a window")
        }

        // 2. Type, save, close. The draft must be kept on disk.
        ComposerWindow.shared.session(forKey: key)?.body = "typed words for the draft"
        if let s = ComposerWindow.shared.session(forKey: key) {
            store.save(s.saved)
            AppLog.write("check composer: saved body_chars=\(s.saved.body.count)")
        }
        ComposerWindow.shared.closeForCheck(key)
        await Task.yield()

        // 3. Open the same reply again: the text comes back instead of an empty page.
        let saved = store.draft(for: key)
        AppLog.write("check composer: stored=\(saved != nil) body=\(saved?.body ?? "-")")
        if let saved {
            ComposerWindow.shared.show(ComposerSession(saved: saved), offscreen: true)
            let reopened = ComposerWindow.shared.session(forKey: key)?.body ?? "-"
            AppLog.write("check composer: reopened body=\(reopened)")
            ComposerWindow.shared.closeForCheck(key)
        }

        store.remove(key)
        AppLog.write("check composer: done")
    }
}
