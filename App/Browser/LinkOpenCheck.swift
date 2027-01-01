import AppKit
import SwiftUI

/// Test app only (`--check-link-open <seconds>`): stays open, off screen, so links can be sent to
/// it from outside (`open -g -b local.frequency.testapp https://…`). Every link writes what
/// happened to the windows to app.log (`browser: link arrived …`, `browser: after the link …`,
/// `window: main view built (n)`). The main window must not be rebuilt and no second window may
/// appear. Quits by itself after the given time.
/// `--dead-sign-in <address> <picture.png>`: opens an address that sends the page on to an app on this
/// Mac that has stopped listening, and checks the card says so (`scripts/check-dead-sign-in.sh`).
@MainActor
enum LinkOpenCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-link-open") else { return }
        if let j = args.firstIndex(of: "--dead-sign-in"), args.indices.contains(j + 2) {
            Task { await deadSignIn(args[j + 1], picture: URL(fileURLWithPath: args[j + 2])) }
            return
        }
        let seconds = args.indices.contains(i + 1) ? Double(args[i + 1]) ?? 40 : 40
        Task {
            try? await Task.sleep(for: .seconds(2))
            // Off screen, but still open: a closed or hidden window would not show the problem.
            for w in NSApp.windows where MainWindow.isMain(w) { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)) }
            AppLog.write("check link-open: ready \(MainWindow.summary) tabs=\(BrowserModel.shared.tabs.count)")
            if args.contains("--close-main-window") {
                for w in NSApp.windows where MainWindow.isMain(w) { w.close() }
                AppLog.write("check link-open: main window closed \(MainWindow.summary)")
            }
            try? await Task.sleep(for: .seconds(seconds))
            AppLog.write("check link-open: done \(MainWindow.summary) tabs=\(BrowserModel.shared.tabs.count)")
            NSApp.terminate(nil)
        }
    }

    private static func deadSignIn(_ address: String, picture: URL) async {
        let browser = BrowserModel.shared
        try? await Task.sleep(for: .seconds(1))
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check link-open: \(ok ? "PASS" : "FAIL") \(name) \(detail)")
        }
        // The sign-in return, then an ordinary local site that isn't running.
        for (name, start, wanted) in [("ended_sign_in", address, BrowserSitePolicy.signInEnded),
                                      ("local_site_off", address + "?plain",
                                       "Nothing is running at 127.0.0.1:49877. Start your local site, then press Reload.")] {
            let id = browser.newTab(address: start)
            let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 520),
                               styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: BrowserPane(tabID: id).environment(AppModel.shared))
            win.orderFront(nil)
            win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
            for _ in 0..<75 where browser.failure(for: id) == nil { try? await Task.sleep(for: .milliseconds(200)) }
            let shown = browser.failure(for: id) ?? "nothing"
            check(name, shown == wanted, shown.replacingOccurrences(of: "\n", with: " "))
            try? await Task.sleep(for: .milliseconds(500))
            if name == "ended_sign_in", let v = win.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: picture)
            }
            browser.close(id)
            win.close()
        }
        AppLog.write("check link-open: done")
        NSApp.terminate(nil)
    }
}
