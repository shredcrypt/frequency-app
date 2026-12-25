import AppKit
import SwiftUI

/// Test app only (`--check-shrink <video> <folder>`): the real Shrink Video view in a window far off
/// screen. Adds the video the way a message box does, flips it, shrinks it at every size, stops one
/// half-way, and saves pictures of the window to the folder. Small copies go to that folder too.
@MainActor
enum ShrinkCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-shrink"), args.indices.contains(i + 2) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2], isDirectory: true)) }
    }

    private static func run(_ video: URL, _ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check shrink: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures += 1 }
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = ShrinkModel.shared
        model.folder = folder
        var open = true
        model.windowIsOpen = { open }
        model.size = .whatsapp
        let host = NSHostingView(rootView: ShrinkView().background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 540, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        func picture(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
        await picture("1-empty")

        model.add([URL(fileURLWithPath: "/etc/hosts")])
        check("not_a_video", model.items.isEmpty && model.dropProblem != nil, model.dropProblem ?? "nothing said")

        let chat: Int64 = 9_000_002
        AppModel.shared.pendingFiles[chat] = [video]
        model.add([video], chat: chat)
        for _ in 0..<100 where model.items.first?.thumbnail == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard let item = model.items.first, let source = item.source else {
            check("video_is_read", false, "\(String(describing: model.items.first?.stage))")
            AppLog.write("check shrink: done failures=\(failures)")
            return
        }
        check("video_is_read", true, "\(source.bytes / 1000) KB")
        let before = try? FileManager.default.attributesOfItem(atPath: video.path)
        item.flip = true
        await picture("2-ready-flipped")

        model.start()
        try? await Task.sleep(for: .milliseconds(700))
        await picture("3-working")
        model.stop()
        await model.finished()
        check("stop_works", model.result(item) == nil && item.stage == .ready && !model.working, "stage=\(item.stage)")

        for size in ShrinkSize.allCases {
            model.size = size
            model.start()
            await model.finished()
            let made = model.result(item)
            check("shrinks_\(size.rawValue)", made.map { $0.bytes > 0 && $0.bytes < source.bytes / 2 } ?? false,
                  "\(source.bytes / 1000) KB -> \((made?.bytes ?? 0) / 1000) KB stage=\(item.stage)")
            check("message_box_\(size.rawValue)", made != nil && AppModel.shared.pendingFiles[chat] == [made!.url], "swapped=\(item.inMessageBox)")
        }
        await picture("4-done")
        check("flip_again_is_ready", { item.flip = false; return model.waiting.count == 1 }(), "waiting=\(model.waiting.count)")
        let after = try? FileManager.default.attributesOfItem(atPath: video.path)
        check("original_untouched", before?[.size] as? Int == after?[.size] as? Int
              && before?[.modificationDate] as? Date == after?[.modificationDate] as? Date, "same size and date")

        // The window is closed while it works: it carries on, says so once, and lets go of everything.
        AppModel.shared.pendingFiles[chat] = nil
        model.size = .whatsapp
        model.start()
        open = false
        model.windowClosed()
        check("closing_keeps_working", model.working && model.items.count == 1, "items=\(model.items.count)")
        await model.finished()
        check("closing_says_done_and_empties", model.items.isEmpty && AppModel.shared.notice == "Your smaller video is in Downloads.",
              "items=\(model.items.count) notice=\(AppModel.shared.notice ?? "-")")
        window.contentView = nil
        window.orderOut(nil)

        // Every way in shows up where it should: the buttons draw from the same views as the app.
        for (name, view) in [("5-toolbar", AnyView(MainToolbarButtons(popOut: { _ in }).environment(AppModel.shared).padding(12).background(Color(nsColor: .windowBackgroundColor))))] {
            let h = NSHostingView(rootView: view)
            h.frame = NSRect(origin: .zero, size: h.fittingSize)
            if let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) {
                h.cacheDisplay(in: h.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
            }
        }
        AppLog.write("check shrink: done failures=\(failures)")
    }
}
