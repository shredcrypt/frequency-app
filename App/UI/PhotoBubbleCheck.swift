import AppKit
import SwiftUI

/// Test app only (`--check-photo-bubbles <folder with a .jpg>`): the real chat and message box, off screen.
/// Photos with no preview (how Signal sends them), on this Mac, and whose saved copy is gone; plus an AI
/// draft with two other answers and a click on one. Saves pictures into the folder; nothing is sent.
@MainActor
enum PhotoBubbleCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-photo-bubbles"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        Task { await run(folder) }
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check photo-bubbles: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let model = AppModel.shared
        let chatID: Int64 = 9_000_003
        let chat = ChatRow(id: chatID, accountID: 1, network: "signal", kind: "dm", title: "Nora", lastTS: 0, lastPreview: "", lastSender: "",
                           lastFromMe: false, unread: 0, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        guard let photo = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .first(where: { ["jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix("shot-") }) else {
            check("sample_photo", false, "put a .jpg in \(folder.path)")
            NSApp.terminate(nil)
            return
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func row(_ n: Int64, _ body: String, local: String?, size: Int64 = 180_000) -> MessageRow {
            MessageRow(id: 9_300_000 + n, chatID: chatID, remoteID: nil, senderName: "Nora", isFromMe: false, ts: now + n, kind: "image", body: body,
                       replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "",
                       attachments: [AttachmentRow(id: 9_400_000 + n, mime: "image/jpeg", name: "photo.jpg", localPath: local, thumbPath: nil, size: size)])
        }
        let rows = [
            row(1, "No preview, not downloaded yet (the test app has no Signal, so this one can't download)", local: nil),
            row(2, "On this Mac, no preview", local: photo.path),
            row(3, "Saved copy deleted", local: folder.appendingPathComponent("gone.jpg").path),
            row(4, "A 30 MB photo: opens on click instead of loading by itself", local: nil, size: 30_000_000),
        ]
        await picture(ConversationView(chat: chat, overrideMessages: rows).environment(model).frame(width: 760, height: 1250),
                      NSSize(width: 760, height: 1250), folder.appendingPathComponent("shot-photos.png"), check)
        // Which photos asked for a download shows in app.log as "photo: attachment=94000xx …".

        // AI draft with two other answers: shown under the draft, one click swaps.
        let ai = AIDrafts.shared
        ai.drafts[chatID] = AIDraft(chatID: chatID, text: "lmao that's me every monday", model: "google/gemma-4-31b-it:free",
                                    alternatives: ["literally me rn", "ok who sent you this 😭"])
        let savedChoice = ai.photosChoice
        ai.photosChoice = ""
        ai.photosWaiting[chatID] = 1
        await picture(AIDraftBar(chat: chat, inBox: true) { _ in }.environment(model).frame(width: 700, height: 230),
                      NSSize(width: 700, height: 230), folder.appendingPathComponent("shot-ai-options.png"), check)
        ai.photosChoice = "on"
        ai.photosWaiting[chatID] = nil
        ai.photoProblem[chatID] = "the free AI models refused to describe it"
        await picture(AIDraftBar(chat: chat, inBox: true) { _ in }.environment(model).frame(width: 700, height: 200),
                      NSSize(width: 700, height: 200), folder.appendingPathComponent("shot-ai-photo-problem.png"), check)
        ai.photoProblem[chatID] = nil
        ai.photosChoice = savedChoice
        ai.pick(chatID, index: 0)
        let d = ai.drafts[chatID]
        check("pick_swaps_in_the_option", d?.text == "literally me rn" && d?.alternatives.first == "lmao that's me every monday", d?.text ?? "none")
        ai.drafts[chatID] = nil
        AppLog.write("check photo-bubbles: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }

    private static func picture(_ view: some View, _ size: NSSize, _ to: URL, _ check: (String, Bool, String) -> Void) async {
        let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.backgroundColor = .windowBackgroundColor
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        w.contentView = host
        w.orderFront(nil)
        try? await Task.sleep(for: .seconds(4))
        host.layoutSubtreeIfNeeded()
        var ok = false
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            ok = (try? rep.representation(using: .png, properties: [:])?.write(to: to)) != nil
        }
        check("picture_saved", ok, to.lastPathComponent)
        w.contentView = nil
        w.close()
    }
}
