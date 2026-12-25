import AppKit
import SwiftUI

/// Logs when Frequency's top strip is actually put into the window and taken out again.
struct TabBarChromeProbe: View {
    var body: some View {
        Color.clear
            .onAppear { log("shown") }
            .onDisappear { log("hidden") }
    }

    private func log(_ what: String) {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-stream-chrome") else { return }
        AppLog.write("check chrome: tab bar \(what)")
    }
}

/// Test app only (`--check-stream-chrome`): asks for Stream's whole-screen state without touching
/// the real screen, and reports what Frequency's own layout did — how many columns the split view
/// shows and whether the top strip's bar is still in the window. Nothing is played.
@MainActor
enum StreamChromeCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-stream-chrome") else { return }
        Task { await run() }
    }

    private struct Layout {
        var columns: [Int] = []
        var widths: [Int] = []
        var hidden: [Bool] = []
        var bars = 0
        var toolbarVisible = false
        var details: [String] = []
        var description: String {
            "columns=\(columns) widths=\(widths) hidden=\(hidden) bars=\(bars) toolbar=\(toolbarVisible) "
                + "[\(details.joined(separator: " | "))]"
        }
    }

    private static func run() async {
        let model = AppModel.shared
        var main: NSWindow?
        var ownedWindow: NSWindow?
        for _ in 0..<15 {
            main = StreamPaneRouter.shared.mainWindow ?? NSApp.windows.first(where: {
                ($0.identifier?.rawValue.hasPrefix("main") ?? false) || $0.title == "Frequency"
            })
            if main != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if main == nil {
            let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1180, height: 760),
                               styleMask: [.titled, .closable, .resizable],
                               backing: .buffered, defer: false)
            win.identifier = NSUserInterfaceItemIdentifier("main-check")
            win.title = "Frequency"
            win.isReleasedWhenClosed = false
            win.toolbar = NSToolbar(identifier: "main-check-toolbar")
            win.toolbar?.isVisible = true
            win.contentView = NSHostingView(rootView: RootView().environment(model))
            win.orderFront(nil)
            ownedWindow = win
            main = win
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard let win = main else {
            AppLog.write("check chrome: FAILED to find the main window")
            return
        }
        defer {
            ownedWindow?.contentView = nil
            ownedWindow?.close()
        }

        model.filter = .stream
        try? await Task.sleep(for: .milliseconds(900))
        let before = layout(win)
        AppLog.write("check chrome: normal filter=\(model.filter) fullScreen=\(StreamPaneRouter.shared.fullScreen) \(before.description)")

        StreamPaneRouter.shared.setFullScreen(true)
        try? await Task.sleep(for: .milliseconds(1200))
        let during = layout(win)
        AppLog.write("check chrome: full screen filter=\(model.filter) fullScreen=\(StreamPaneRouter.shared.fullScreen) \(during.description)")

        StreamPaneRouter.shared.setFullScreen(false)
        try? await Task.sleep(for: .milliseconds(1200))
        let after = layout(win)
        AppLog.write("check chrome: restored filter=\(model.filter) fullScreen=\(StreamPaneRouter.shared.fullScreen) \(after.description)")

        // The sidebar column is the first item in the split view. macOS keeps its last width but
        // marks the wrapper hidden when the column is collapsed.
        let sidebarGone = before.hidden.first == false && during.hidden.first == true
        let sidebarBack = after.hidden.first == false
        let toolbarGone = before.toolbarVisible && !during.toolbarVisible
        let toolbarBack = after.toolbarVisible
        AppLog.write("check chrome: sidebar_hidden=\(sidebarGone) sidebar_restored=\(sidebarBack) toolbar_hidden=\(toolbarGone) toolbar_restored=\(toolbarBack)")
        AppLog.write("check chrome: done")
    }

    private static func layout(_ window: NSWindow) -> Layout {
        var result = Layout()
        result.toolbarVisible = window.toolbar?.isVisible ?? false
        guard let root = window.contentView else { return result }
        walk(root, &result)
        return result
    }

    private static func walk(_ view: NSView, _ result: inout Layout) {
        if let split = view as? NSSplitView {
            result.columns.append(split.arrangedSubviews.count)
            result.widths += split.arrangedSubviews.map { Int($0.frame.width) }
            if result.hidden.isEmpty {
                result.hidden += split.arrangedSubviews.map(\.isHidden)
            }
            result.details.append("split=\(type(of: split)) hidden=\(split.isHidden) "
                                  + "frame=\(Int(split.frame.width)) "
                                  + split.arrangedSubviews.map { "\(type(of: $0)):\(Int($0.frame.width)):\($0.isHidden)" }
                                    .joined(separator: ","))
        }
        if view is NSVisualEffectView { result.bars += 1 }
        for child in view.subviews { walk(child, &result) }
    }
}
