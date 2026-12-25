import AppKit

/// Test app only (`--check-link-open <seconds>`): stays open, off screen, so links can be sent to
/// it from outside (`open -g -b local.frequency.testapp https://…`). Every link writes what
/// happened to the windows to app.log (`browser: link arrived …`, `browser: after the link …`,
/// `window: main view built (n)`). The main window must not be rebuilt and no second window may
/// appear. Quits by itself after the given time.
@MainActor
enum LinkOpenCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-link-open") else { return }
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
}
