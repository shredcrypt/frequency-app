import AppKit
import SwiftUI

/// Test app only (`--check-chat-typing`): the real chat message box in a window off screen, typed
/// into with real key presses (the same path as the keyboard, so the Mac's smart quotes, dashes and
/// text replacements all run). After every press the cursor must be right after what was typed.
@MainActor
enum ChatTypingCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-chat-typing") else { return }
        Task { await run() }
    }

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check chat-typing: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let model = AppModel.shared
        let chat = ChatRow(id: 9_000_002, accountID: 1, network: "whatsapp", kind: "dm", title: "Typing check", lastTS: 0,
                           lastPreview: "", lastSender: "", lastFromMe: false, unread: 0, markedUnread: false, pinned: false,
                           archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 700, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ComposerView(chat: chat).environment(model).frame(width: 700, height: 300))
        window.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(900))

        func editor() -> NSTextView? { window.firstResponder as? NSTextView }
        guard let tv = editor() else {
            check("message_box_has_keyboard", false, "nothing took the keyboard")
            return finish(window, failures)
        }
        AppLog.write("check chat-typing: box=\(type(of: tv)) field_editor=\(tv.isFieldEditor) "
                     + "smart_quotes=\(tv.isAutomaticQuoteSubstitutionEnabled) dashes=\(tv.isAutomaticDashSubstitutionEnabled) "
                     + "replacements=\(tv.isAutomaticTextReplacementEnabled) spelling_fix=\(tv.isAutomaticSpellingCorrectionEnabled)")

        /// One real key press, as the keyboard sends it.
        func press(_ ch: String) async {
            guard let tv = editor(), let down = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch,
                isARepeat: false, keyCode: 0) else { return }
            tv.keyDown(with: down)
            try? await Task.sleep(for: .milliseconds(35))
        }
        func typeText(_ s: String) async { for c in s { await press(String(c)) } }
        func place(_ at: Int) async {
            editor()?.setSelectedRange(NSRange(location: at, length: 0))
            try? await Task.sleep(for: .milliseconds(80))
        }
        func state() -> (String, Int) {
            let t = editor()?.string ?? ""
            return (t, editor()?.selectedRange().location ?? -1)
        }
        func clear() async {
            guard let tv = editor() else { return }
            tv.selectAll(nil); tv.deleteBackward(nil)
            try? await Task.sleep(for: .milliseconds(120))
        }

        /// Types `insert` with the cursor at `at` inside `start`; the cursor must stay right after
        /// what was typed after every single key, and again a moment later.
        func scenario(_ name: String, start: String, at: Int, insert: String) async {
            await clear()
            await typeText(start)
            await place(at)
            var expected = at
            var jumped: [String] = []
            for c in insert {
                await press(String(c))
                let (t, cur) = state()
                // The Mac may turn " into “ (still one character), so count characters typed.
                expected += 1
                if cur != expected { jumped.append("after \(c): at \(cur) of \(t.utf16.count), wanted \(expected)") }
            }
            try? await Task.sleep(for: .milliseconds(400))
            let (t, cur) = state()
            if cur != expected { jumped.append("later: at \(cur) of \(t.utf16.count), wanted \(expected)") }
            check(name, jumped.isEmpty, jumped.isEmpty ? "text=\(t)" : jumped.joined(separator: "; ") + " text=\(t)")
        }

        await scenario("quote_in_middle", start: "hello world", at: 5, insert: " \"there\"")
        await scenario("apostrophe_in_middle", start: "I am here", at: 1, insert: "'m")
        await scenario("quote_at_start", start: "said it", at: 0, insert: "\"")
        await scenario("letters_in_middle", start: "one three", at: 4, insert: "two ")
        await scenario("quotes_at_end", start: "she said ", at: 9, insert: "\"ok\" and 'fine'")
        await scenario("dash_in_middle", start: "a b", at: 1, insert: " --")
        if let tv = editor() {
            AppLog.write("check chat-typing: after typing prediction=\(tv.inlinePredictionType.rawValue) completion=\(tv.isAutomaticTextCompletionEnabled) "
                         + "cont_spell=\(tv.isContinuousSpellCheckingEnabled)")
        }
        // Misspelled words next to quotes, in the middle and at the end (the Mac may fix them as you type).
        await scenario("misspelled_words_quotes_middle", start: "ok then", at: 2, insert: " \"teh dont\" ")
        try? await Task.sleep(for: .milliseconds(1500))
        let (acText, acCur) = state()
        AppLog.write("check chat-typing: misspelled words later text=\(acText) at=\(acCur)")
        await scenario("misspelled_words_quotes_end", start: "", at: 0, insert: "i said \"teh\" and dont 'recieve' it ")
        try? await Task.sleep(for: .milliseconds(1500))
        let (ac2, ac2Cur) = state()
        check("misspelled_words_cursor_at_end", ac2Cur == ac2.utf16.count, "at=\(ac2Cur) of \(ac2.utf16.count) text=\(ac2)")
        // With the Mac's own smart quotes on, as on a Mac where that setting is on.
        editor()?.isAutomaticQuoteSubstitutionEnabled = true
        editor()?.isAutomaticDashSubstitutionEnabled = true
        await scenario("smart_quotes_on_middle", start: "hello world", at: 5, insert: " \"there\" it's")
        await scenario("smart_quotes_on_end", start: "", at: 0, insert: "she said \"ok\" and 'fine' ")
        editor()?.isAutomaticQuoteSubstitutionEnabled = false
        editor()?.isAutomaticDashSubstitutionEnabled = false

        // Typing fast: no pause between keys, then the cursor must still be at the end of what was typed.
        await clear()
        await typeText("start end")
        await place(5)
        for c in " \"quick\" 'fast'" {
            guard let tv = editor(), let down = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: String(c), charactersIgnoringModifiers: String(c),
                isARepeat: false, keyCode: 0) else { continue }
            tv.keyDown(with: down)
        }
        try? await Task.sleep(for: .milliseconds(500))
        let (fastText, fastCur) = state()
        check("fast_typing_in_middle", fastCur == 5 + 15, "at \(fastCur) wanted 20 text=\(fastText)")

        await clear()
        finish(window, failures)
    }

    private static func finish(_ window: NSWindow, _ failures: [String]) {
        window.contentView = nil
        window.close()
        AppLog.write("check chat-typing: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}
