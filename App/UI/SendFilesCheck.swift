import AppKit
import SwiftUI

/// Test app only (`--check-send-files <folder>`): the real message box and the real chat, off screen,
/// with the files in the folder waiting, going up, held back and failed. Saves pictures of both next to
/// the files and checks what gets prepared for sending. Nothing is sent: the test app has no accounts.
@MainActor
enum SendFilesCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-send-files"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        Task { await run(folder) }
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check send-files: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let model = AppModel.shared
        let chatID: Int64 = 9_000_002
        let chat = ChatRow(id: chatID, accountID: 1, network: "signal", kind: "dm", title: "Note to Self", lastTS: 0, lastPreview: "", lastSender: "",
                           lastFromMe: false, unread: 0, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix("shot-") && !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }

        // 1. What would be sent for each file.
        for f in files {
            let r = await OutgoingFiles.prepare(f, network: "whatsapp")
            let preview = r.preview.flatMap { OutgoingFiles.pixelSize($0) }.map { "\($0.0)x\($0.1)" } ?? "none"
            AppLog.write("check send-files: prepared \(f.lastPathComponent) -> \(r.url.lastPathComponent) \(r.width)x\(r.height) \(String(format: "%.1f", r.seconds))s preview=\(preview)")
            switch f.pathExtension.lowercased() {
            case "heic": check("heic_becomes_jpeg", r.url.pathExtension == "jpg" && r.width > 0 && r.preview != nil, r.url.lastPathComponent)
            case "mov" where f.lastPathComponent.contains("h264"):
                check("h264_mov_becomes_mp4", r.url.pathExtension == "mp4" && r.seconds > 0 && r.preview != nil, r.url.lastPathComponent)
            case "mp4", "mov": check("video_goes_as_it_is", r.url == f && r.width > 0 && r.seconds > 0 && r.preview != nil, f.lastPathComponent)
            case "jpg", "png": check("photo_goes_as_it_is", r.url == f && r.width > 0 && r.preview != nil, f.lastPathComponent)
            case "pdf": check("document_has_a_preview", r.url == f && r.preview != nil, f.lastPathComponent)
            default: check("other_file_goes_as_it_is", r.url == f, f.lastPathComponent)
            }
            OutgoingFiles.cleanUp(r)
            check("temporary_copy_removed", r.temporary.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false, f.lastPathComponent)
        }

        // 2. The message box with the files in it.
        model.pendingFiles[chatID] = files
        await picture(ComposerView(chat: chat).environment(model).frame(width: 1000, height: 250), NSSize(width: 1000, height: 250), folder.appendingPathComponent("shot-message-box.png"), check)

        // 3. The chat, with one of each state.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func row(_ n: Int, _ f: URL, _ status: String, caption: String = "", error: String = "", until: Int64 = 0) -> MessageRow {
            let mime = ["mp4": "video/mp4", "mov": "video/quicktime", "jpg": "image/jpeg", "heic": "image/heic", "png": "image/png", "pdf": "application/pdf"][f.pathExtension.lowercased()] ?? "application/octet-stream"
            let kind = mime.hasPrefix("video/") ? "video" : mime.hasPrefix("image/") ? "image" : "file"
            let size = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            return MessageRow(id: 9_100_000 + Int64(n), chatID: chatID, remoteID: nil, senderName: "", isFromMe: true, ts: now + Int64(n), kind: kind, body: caption,
                              replyTo: nil, status: status, queuedUntil: until, reactions: [], error: error,
                              attachments: [AttachmentRow(id: 9_200_000 + Int64(n), mime: mime, name: f.lastPathComponent, localPath: f.path, thumbPath: nil, size: size)])
        }
        func first(_ exts: [String]) -> URL? { files.first { exts.contains($0.pathExtension.lowercased()) } }
        if let video = first(["mp4"]), let photo = first(["jpg", "png"]), let pdf = first(["pdf"]) {
            let rows = [row(1, video, "sent", caption: "A video with a caption shows the video"), row(2, video, "sending", caption: "Going up"),
                        row(3, photo, "queued", error: "Waiting for Signal to reconnect"), row(4, pdf, "failed", error: "report.pdf is too big for Signal (it takes about 100 MB per file).")]
            SendProgress.shared.update(["message_id": NSNumber(value: rows[1].id), "sent": NSNumber(value: 5_100_000), "total": NSNumber(value: 12_000_000)])
            check("progress_is_kept", SendProgress.shared.steps[rows[1].id]?.sent == 5_100_000, "")
            model.pendingFiles[chatID] = nil
            await picture(ConversationView(chat: chat, overrideMessages: rows).environment(model).frame(width: 760, height: 1150), NSSize(width: 760, height: 1150), folder.appendingPathComponent("shot-chat.png"), check)
        } else { check("sample_files", false, "need an mp4, a photo and a pdf") }
        model.pendingFiles[chatID] = nil

        // 4. Frequency's own copy of a dragged file goes once nothing needs it; the person's own file never does.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyDrops/\(UUID().uuidString)", isDirectory: true)
        let copy = dir.appendingPathComponent("check.txt"), own = folder.appendingPathComponent(".own.txt")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data("x".utf8).write(to: copy)
        try? Data("x".utf8).write(to: own)
        model.addPending([copy, own], chat: chatID)
        _ = await model.sendFiles([copy], caption: "", to: chatID, surface: "check", onlyMe: true)
        check("copy_kept_when_not_sent", FileManager.default.fileExists(atPath: copy.path), "no such chat, so the send fails")
        model.removePending(own, chat: chatID)
        model.removePending(copy, chat: chatID)
        check("copy_removed_when_taken_out", !FileManager.default.fileExists(atPath: dir.path), "")
        check("own_file_untouched", FileManager.default.fileExists(atPath: own.path), "")
        model.pendingFiles[chatID] = nil
        AppLog.write("check send-files: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }

    private static func picture(_ view: some View, _ size: NSSize, _ to: URL, _ check: (String, Bool, String) -> Void) async {
        let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.backgroundColor = .windowBackgroundColor
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        w.contentView = host
        w.orderFront(nil)
        try? await Task.sleep(for: .seconds(3))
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
