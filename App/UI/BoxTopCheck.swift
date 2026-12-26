import AppKit
import SwiftUI

/// Test app only (`--check-box-top <folder>`): the whole window, off screen, with the made-up chats and the message
/// box at the top. Types with real key presses, sends, gets an answer, reads back, and measures that the box and the
/// message being read stay on their spot through all of it. Pictures are saved into the folder. Nothing is sent.
@MainActor
enum BoxTopCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-box-top") else { return }
        let folder = URL(fileURLWithPath: args.indices.contains(i + 1) ? args[i + 1] : NSTemporaryDirectory(), isDirectory: true)
        Task { await run(folder) }
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check box-top: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let model = AppModel.shared
        func finish() {
            AppLog.write("check box-top: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
            NSApp.terminate(nil)
        }
        for _ in 0..<200 where !(model.db != nil && model.core.isReady) { try? await Task.sleep(for: .milliseconds(50)) }
        check("starts_at_the_bottom_for_other_checks", !MessageBoxPlace.shared.atTop, "at the top=\(MessageBoxPlace.shared.atTop)")
        guard await PracticeChats.startForCheck() else { check("practice_chats", false, "none were made"); return finish() }
        let place = ReadingPlace()
        NewestAtTop.place = place
        MessageBoxPlace.shared.set(true, via: "check", save: false)
        let maya: Int64 = -8_999_999, leo = maya + 1, surf = maya + 2
        model.workMode = false
        model.reloadAccounts(reloadChatsAfter: true)
        await pause(0.5)
        model.filter = .network("signal")
        model.selectedChatID = maya

        // The app's own window shows the same chat and would take turns with this one for the cursor.
        for w in NSApp.windows { w.orderOut(nil); w.contentView = nil }

        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1470, height: 857),
                           styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("box-top-check")
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(model).background(Color(nsColor: .windowBackgroundColor)))
        win.setContentSize(NSSize(width: 1470, height: 857))
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
        await pause(2.5)

        func shot(_ name: String) {
            guard let v = win.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
        func editor() -> NSTextView? { win.firstResponder as? NSTextView }
        /// Distance from the top of the window to a view's top and bottom edge.
        func span(_ v: NSView?) -> (top: CGFloat, bottom: CGFloat) {
            guard let v, let root = win.contentView else { return (-1, -1) }
            let r = v.convert(v.visibleRect, to: nil), h = root.frame.height
            return (h - r.maxY, h - r.minY)
        }
        func list() -> NSScrollView? {
            var best: NSScrollView?
            func walk(_ v: NSView) {
                if let s = v as? NSScrollView, !(s.documentView is NSTextView), s.frame.height > 250, s.frame.width > (best?.frame.width ?? 0) { best = s }
                v.subviews.forEach(walk)
            }
            if let v = win.contentView { walk(v) }
            return best
        }
        func offset() -> CGFloat { list()?.contentView.bounds.minY ?? -1 }
        /// Where a message is in the window.
        func y(_ id: Int64) -> CGFloat? { place.spots[AnyHashable(id)].map { span(list()).top + $0.top } }
        func newestTop() -> CGFloat { model.messages.last.flatMap { y($0.id) }.map { $0 - span(list()).top } ?? -999 }
        func press(_ ch: String, code: UInt16 = 0) async {
            guard let tv = editor(), let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code) else { return }
            if code == 0 { tv.keyDown(with: down) } else { win.sendEvent(down) }
            await pause(0.01)
        }
        func type(_ s: String) async { for c in s { await press(String(c)) }; await pause(0.4) }
        func scroll(_ dy: CGFloat) async {
            guard let s = list() else { return }
            for _ in 0..<10 {
                var b = s.contentView.bounds
                b.origin.y += dy / 10
                s.contentView.scroll(to: s.contentView.constrainBoundsRect(b).origin)
                s.reflectScrolledClipView(s.contentView)
                await pause(0.015)
            }
            await pause(0.4)
        }
        func n(_ v: CGFloat) -> String { String(format: "%.1f", v) }

        // The box is under the name, the newest message under the box, older ones below it.
        let box = span(editor())
        check("cursor_in_the_box", editor() != nil, "")
        check("box_near_the_top", box.top > 0 && box.top < 200, "box top=\(n(box.top)) of 857")
        check("messages_right_under_the_box", span(list()).top - box.bottom < 60 && span(list()).top > box.bottom, "box bottom=\(n(box.bottom)) list top=\(n(span(list()).top))")
        check("newest_first", newestTop() >= 0 && newestTop() < 40, "newest is \(n(newestTop())) under the list's edge")
        let seen = place.spots.compactMap { k, v in (k.base as? Int64).map { ($0, v.top) } }.sorted { $0.1 < $1.1 }.map(\.0)
        check("newer_is_always_higher", seen.count > 5 && seen == seen.sorted(by: >), "\(seen.count) messages looked at")
        shot("1-open")

        // Typing: the first line, the buttons and the messages' order don't move; the box grows down.
        let started = CFAbsoluteTimeGetCurrent()
        let long = "So I was thinking about tonight and I would love to go, but I first have to finish the thing for tomorrow, which may take until six or so. If the table is at seven that still works, I would come straight there on the bike, and if I end up being late I will let you know in time so that you can order something small first. "
        await type(long)
        AppLog.write("check box-top: \(long.count) letters took \(n((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
        let grown = span(editor())
        check("box_stays_while_typing", abs(grown.top - box.top) < 1 && grown.bottom - box.bottom > 12, "top \(n(box.top)) → \(n(grown.top)), bottom \(n(box.bottom)) → \(n(grown.bottom))")
        check("newest_stays_under_a_growing_box", newestTop() >= 0 && newestTop() < 40, "\(n(newestTop()))")
        shot("2-long-text")

        // Moving the box: what you typed, the cursor and the keyboard stay.
        editor()?.setSelectedRange(NSRange(location: 20, length: 0))
        await pause(0.1)
        let typed = editor()?.string ?? ""
        MessageBoxPlace.shared.set(false, via: "check", save: false)
        await pause(1)
        let low = span(editor())
        check("switch_keeps_text_and_cursor", editor()?.string == typed && editor()?.selectedRange().location == 20, "cursor=\(editor()?.selectedRange().location ?? -1) letters=\(editor()?.string.count ?? -1) of \(typed.count)")
        check("box_at_the_bottom_again", 857 - low.bottom < 40, "box bottom=\(n(low.bottom)) of 857")
        if let s = list(), let doc = s.documentView {
            check("bottom_layout_at_newest", abs(doc.frame.height - s.contentView.bounds.maxY) <= 2, "gap=\(n(doc.frame.height - s.contentView.bounds.maxY))")
        }
        shot("3-box-at-the-bottom")
        MessageBoxPlace.shared.set(true, via: "check", save: false)
        await pause(1)
        check("switch_back_keeps_text_and_cursor", editor()?.string == typed && editor()?.selectedRange().location == 20, "cursor=\(editor()?.selectedRange().location ?? -1)")
        check("switch_back_at_newest", newestTop() >= 0 && newestTop() < 40, "\(n(newestTop()))")

        // Sending: yours lands right under the box, then "typing…", then theirs on top of it.
        editor()?.selectAll(nil); editor()?.deleteBackward(nil)
        await pause(0.2)
        await type("Seven it is")
        await press("\r", code: 36)
        await pause(0.8)
        check("sent_shows_under_the_box", model.messages.last?.body == "Seven it is" && newestTop() >= 0 && newestTop() < 40, "newest=\(model.messages.last?.body ?? "") at \(n(newestTop()))")
        check("box_empty_and_still_has_the_cursor", editor()?.string.isEmpty == true, "left=\(editor()?.string ?? "no cursor")")
        let mine = model.messages.last?.id ?? 0, before = y(mine) ?? 0
        for _ in 0..<40 where model.typing[maya] == nil { await pause(0.1) }
        await pause(0.3)
        check("typing_does_not_move_messages", model.typing[maya] != nil && abs((y(mine) ?? 0) - before) < 1, "\(n(before)) → \(n(y(mine) ?? 0))")
        shot("4-they-are-typing")
        for _ in 0..<60 where model.messages.last?.isFromMe == true { await pause(0.1) }
        await pause(0.5)
        check("answer_shows_under_the_box", model.messages.last?.isFromMe == false && newestTop() >= 0 && newestTop() < 40 && (y(mine) ?? 0) > (model.messages.last.flatMap { y($0.id) } ?? 0), "at \(n(newestTop()))")
        shot("5-answer")

        // Reading older messages: nothing that opens at the box moves them.
        await scroll(900)
        func reading() -> (id: Int64, y: CGFloat)? { place.top.flatMap { t in (t.id.base as? Int64).flatMap { id in y(id).map { (id, $0) } } } }
        func still(_ name: String, _ change: () async -> Void) async {
            // A message in the middle of the list, so the growing box can't cover it.
            let middle = span(list()).top + 300
            guard let id = place.spots.compactMap({ k, _ in k.base as? Int64 }).min(by: { abs((y($0) ?? 9e9) - middle) < abs((y($1) ?? 9e9) - middle) }), let was = y(id) else { return check(name, false, "no message found") }
            let listTop = span(list()).top
            await change()
            await pause(0.7)
            let moved = (y(id) ?? 9e9) - was
            check(name, abs(moved) < 1.5, "message moved \(n(moved)), list edge moved \(n(span(list()).top - listTop))")
        }
        check("read_back", offset() > 500, "offset=\(n(offset()))")
        await still("draft_leaves_reading_alone") { AIDrafts.shared.drafts[maya] = AIDraft(chatID: maya, text: "Sounds good, see you there", model: "practice") }
        shot("6-reading-older-with-draft")
        await still("draft_gone_leaves_reading_alone") { AIDrafts.shared.drafts[maya] = nil }
        await still("reply_leaves_reading_alone") { model.replyingTo[maya] = model.messages[model.messages.count - 20] }
        check("box_stays_with_reply", abs(span(editor()).top - box.top) < 1, "top=\(n(span(editor()).top))")
        await still("typing_lines_leaves_reading_alone") { await type(String(repeating: "and one more thing ", count: 9)) }
        shot("7-replying-while-reading")
        await still("reply_gone_leaves_reading_alone") { model.replyingTo[maya] = nil; editor()?.selectAll(nil); editor()?.deleteBackward(nil) }
        // Older pages come in below: what you read stays, and the next page follows.
        let had = model.messages.count
        for _ in 0..<60 where model.messages.count == had { await scroll(700) }
        check("older_messages_load_at_the_end", model.messages.count > had, "\(had) → \(model.messages.count)")
        await still("older_page_leaves_reading_alone") { await pause(0.5) }
        _ = PracticeChats.add(maya, from: "Maya", "Are you there?", ts: Int64(Date().timeIntervalSince1970 * 1000))
        model.handle(event: "chats_changed", data: ["chat_ids": [NSNumber(value: maya)]])
        await pause(1)
        check("new_message_brings_you_back", model.messages.last?.body == "Are you there?" && newestTop() >= 0 && newestTop() < 40, "at \(n(newestTop()))")

        // An AI draft waiting in the box, and a group with a photo.
        model.selectedChatID = leo
        await pause(1.5)
        check("draft_chat_box_on_the_same_spot", abs(span(editor()).top - box.top) < 1 && editor()?.string.isEmpty == false, "top=\(n(span(editor()).top)) text=\(editor()?.string ?? "")")
        check("draft_chat_newest_under_it", newestTop() >= 0 && newestTop() < 40, "\(n(newestTop()))")
        shot("8-ai-draft")
        for tone in [AITone.shorter, .question] { // the buttons under the box, on an untouched draft
            let was = editor()?.string ?? ""
            AIDrafts.shared.regenerate(leo, tone: tone, currentDraft: was)
            let busy = AIDrafts.shared.working.contains(leo)
            await pause(1.5)
            check("\(tone.rawValue)_draft_comes_into_the_box", busy && editor()?.string.isEmpty == false && editor()?.string != was && !AIDrafts.shared.working.contains(leo), "\(was) → \(editor()?.string ?? "")")
        }
        editor()?.selectAll(nil); editor()?.deleteBackward(nil)
        await type("/")
        check("snippets_open_under_the_box", abs(span(editor()).top - box.top) < 1 && newestTop() >= 0 && newestTop() < 40, "top=\(n(span(editor()).top)) newest at \(n(newestTop()))")
        shot("8b-snippets")
        editor()?.selectAll(nil); editor()?.deleteBackward(nil)
        let splitWas = StudioMode.shared.splitViewEnabled
        StudioMode.shared.splitViewEnabled = true
        let whole = list()?.frame.width ?? 0
        StudioMode.shared.splitFilter = .network("whatsapp")
        await pause(2)
        let half = list()?.frame.width ?? 0
        check("split_view_box_on_the_same_spot", half < whole - 100 && abs(span(editor()).top - box.top) < 1 && newestTop() >= 0 && newestTop() < 40,
              "messages \(n(whole)) → \(n(half)) wide, top=\(n(span(editor()).top)) newest at \(n(newestTop()))")
        shot("8c-split-view")
        StudioMode.shared.closeSplit()
        StudioMode.shared.splitViewEnabled = splitWas
        await pause(1)
        model.filter = .network("whatsapp")
        model.selectedChatID = surf
        await pause(1.5)
        check("group_newest_under_the_box", newestTop() >= 0 && newestTop() < 60, "\(n(newestTop()))")
        shot("9-group")
        let file = AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("Practice/waves.png")
        let spot = span(editor())
        model.pendingFiles[surf] = [file]
        await pause(1)
        check("file_opens_under_the_box", abs(span(editor()).top - spot.top) < 1 && newestTop() >= 0 && newestTop() < 60, "top=\(n(span(editor()).top)) newest at \(n(newestTop()))")
        shot("10-file")
        await press("\r", code: 36)
        await pause(1.5)
        check("file_sent_shows_under_the_box", model.messages.last?.isFromMe == true && model.messages.last?.kind == "image", "kind=\(model.messages.last?.kind ?? "") from me=\(model.messages.last?.isFromMe ?? false)")
        shot("11-file-sent")

        // A small window, in light colours.
        win.appearance = NSAppearance(named: .aqua)
        win.setContentSize(NSSize(width: 900, height: 560))
        await pause(1.2)
        check("small_window_newest_under_the_box", newestTop() >= 0 && newestTop() < 60, "\(n(newestTop()))")
        shot("12-small-light")

        win.contentView = nil
        win.close()
        NewestAtTop.place = nil
        PracticeChats.stop()
        let left = await model.db?.read { d in [maya, leo, surf].filter { d.chat($0) != nil }.count } ?? -1
        check("practice_chats_removed", left == 0, "left=\(left)")
        finish()
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
}
