import AppKit
import SwiftUI

/// Test app only (`--check-paste`): the real chat message box in a window off screen, with the
/// keyboard in it, and a clipboard of its own (your clipboard is never read or changed).
/// A screenshot, a copied file and plain words are pasted the way ⌘V does it.
@MainActor
enum PasteCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-paste") else { return }
        Task { await run() }
    }

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check paste: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let model = AppModel.shared
        let chatID: Int64 = 9_000_001
        let chat = ChatRow(id: chatID, accountID: 1, network: "whatsapp", kind: "dm", title: "Paste check", lastTS: 0,
                           lastPreview: "", lastSender: "", lastFromMe: false, unread: 0, markedUnread: false, pinned: false,
                           archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 700, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ComposerView(chat: chat).environment(model).frame(width: 700, height: 300))
        window.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(800))

        func find(_ view: NSView?) -> NSTextField? {
            guard let view else { return nil }
            if let f = view as? NSTextField, f.isEditable { return f }
            for s in view.subviews { if let f = find(s) { return f } }
            return nil
        }
        let field = find(window.contentView)
        let took = field.map { window.makeFirstResponder($0) } ?? false
        try? await Task.sleep(for: .milliseconds(500))
        let typing = (window.firstResponder as? NSTextView)?.isFieldEditor ?? false
        check("message_box_has_keyboard", took && typing, "box_found=\(field != nil) keyboard=\(took) typing=\(typing)")

        let pb = NSPasteboard(name: NSPasteboard.Name("local.frequency.testapp.paste-check"))
        func files() -> [URL] { model.pendingFiles[chatID] ?? [] }

        // A screenshot: macOS puts PNG and TIFF on the clipboard, and no words.
        let image = NSImage(size: NSSize(width: 40, height: 30), flipped: false) { rect in
            NSColor.systemTeal.setFill(); rect.fill(); return true
        }
        let tiff = image.tiffRepresentation ?? Data()
        let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) ?? Data()
        pb.clearContents()
        pb.setData(png, forType: .png)
        pb.setData(tiff, forType: .tiff)
        var taken = ComposerPaste.handle(window: window, pasteboard: pb)
        var got = files()
        let isPNG = got.first.flatMap { try? Data(contentsOf: $0) }.map { $0.starts(with: [0x89, 0x50, 0x4E, 0x47]) } ?? false
        check("screenshot_is_attached", taken && got.count == 1 && isPNG, "taken=\(taken) attached=\(got.count) png=\(isPNG)")

        // Only TIFF (Preview's "Copy"): becomes a PNG.
        pb.clearContents()
        pb.setData(tiff, forType: .tiff)
        taken = ComposerPaste.handle(window: window, pasteboard: pb)
        got = files()
        check("tiff_picture_is_attached", taken && got.count == 2 && got.last?.pathExtension == "png",
              "taken=\(taken) attached=\(got.count) type=\(got.last?.pathExtension ?? "-")")

        // A file copied in Finder.
        let copied = FileManager.default.temporaryDirectory.appendingPathComponent("paste-check-file.txt")
        try? "hello".write(to: copied, atomically: true, encoding: .utf8)
        pb.clearContents()
        pb.writeObjects([copied as NSURL])
        taken = ComposerPaste.handle(window: window, pasteboard: pb)
        got = files()
        check("copied_file_is_attached", taken && got.count == 3 && got.last?.lastPathComponent == copied.lastPathComponent,
              "taken=\(taken) attached=\(got.count)")

        // Plain words: left to the normal paste.
        pb.clearContents()
        pb.setString("just some words", forType: .string)
        taken = ComposerPaste.handle(window: window, pasteboard: pb)
        check("words_paste_as_words", !taken && files().count == 3, "taken=\(taken) attached=\(files().count)")

        // Cells from a spreadsheet: words plus a picture of them. The words win.
        pb.clearContents()
        pb.setString("a\tb\nc\td", forType: .string)
        pb.setData(png, forType: .png)
        taken = ComposerPaste.handle(window: window, pasteboard: pb)
        check("words_with_a_picture_stay_words", !taken && files().count == 3, "taken=\(taken) attached=\(files().count)")

        // Keyboard somewhere else in the window: not this box's paste.
        window.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(400))
        pb.clearContents()
        pb.setData(png, forType: .png)
        taken = ComposerPaste.handle(window: window, pasteboard: pb)
        check("no_keyboard_no_paste", !taken && files().count == 3, "taken=\(taken) attached=\(files().count)")

        // The email editor: a pasted picture becomes an attachment of that email.
        let key = "check:paste-mail"
        ComposerDraftStore.shared.remove(key)
        let session = ComposerSession(draft: ComposerDraft(key: key, accountID: 1, subject: "Paste check"), body: "")
        ComposerWindow.shared.show(session, offscreen: true)
        try? await Task.sleep(for: .milliseconds(900))
        if let w = ComposerWindow.shared.window(forKey: key) {
            func editor(_ view: NSView?) -> NSTextView? {
                guard let view else { return nil }
                if let t = view as? NSTextView, t.isEditable, !t.isFieldEditor { return t }
                for s in view.subviews { if let t = editor(s) { return t } }
                return nil
            }
            let body = editor(w.contentView)
            let has = body.map { w.makeFirstResponder($0) } ?? false
            let beforeCount = session.files.count
            taken = ComposerPaste.handle(window: w, pasteboard: pb)
            check("email_picture_is_attached", has && taken && session.files.count == beforeCount + 1,
                  "editor_found=\(body != nil) keyboard=\(has) taken=\(taken) attached=\(session.files.count - beforeCount)")
            ComposerWindow.shared.closeForCheck(key)
        } else {
            check("email_picture_is_attached", false, "no email window")
        }
        ComposerDraftStore.shared.remove(key)

        pb.clearContents()
        pb.releaseGlobally()
        model.pendingFiles[chatID] = nil
        try? FileManager.default.removeItem(at: copied)
        window.contentView = nil
        window.close()
        AppLog.write("check paste: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}
