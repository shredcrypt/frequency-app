import AppKit
import SwiftUI

/// Test app only (`--check-address-select`): opens a page, checks that programmatic focus (⌘T/⌘L)
/// selects the whole address, that a real click while unfocused selects all (like Safari), and
/// that a second click while already focused places the caret instead of re-selecting all.
/// The page points at a closed local port, so nothing is fetched from the internet.
@MainActor
enum AddressSelectCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-address-select") else { return }
        Task { await run() }
    }

    private static func run() async {
        var main: NSWindow?
        var ownedWindow: NSWindow?
        for _ in 0..<15 {
            main = NSApp.windows.first(where: {
                ($0.identifier?.rawValue.hasPrefix("main") ?? false) || $0.title == "Frequency"
            })
            if main != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if main == nil {
            let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1180, height: 760),
                               styleMask: [.titled, .closable, .resizable],
                               backing: .buffered, defer: false)
            win.identifier = NSUserInterfaceItemIdentifier("main-address-check")
            win.title = "Frequency"
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: RootView().environment(AppModel.shared))
            win.orderFront(nil)
            ownedWindow = win
            main = win
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard let window = main else {
            AppLog.write("check address: FAILED to find the main window")
            return
        }
        defer {
            ownedWindow?.contentView = nil
            ownedWindow?.close()
        }

        let address = "http://127.0.0.1:9/a/long/address/for/the/check"
        let id = BrowserModel.shared.newTab(address: address)
        guard !id.isEmpty else {
            AppLog.write("check address: FAILED to open a page")
            return
        }
        let previousFilter = AppModel.shared.filter
        BrowserModel.shared.focusAddress(for: id)
        AppModel.shared.filter = .webPage(id)

        var selected = -1
        var total = -1
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(100))
            guard let editor = window.firstResponder as? NSTextView else { continue }
            selected = editor.selectedRange().length
            total = (editor.string as NSString).length
            if total > 0, selected == total { break }
        }
        AppLog.write("check address: first_responder_is_editor=\(window.firstResponder is NSTextView) "
                     + "selected=\(selected) of=\(total) "
                     + "select_all=\(selected > 0 && selected == total)")

        if let field = findAddressField(in: window.contentView) {
            window.makeFirstResponder(nil)
            try? await Task.sleep(for: .milliseconds(150))

            // Click 1 while unfocused: must select all text like Safari.
            let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
            sendClick(at: center, in: window)

            var clickSelected = -1
            var clickTotal = -1
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                guard let editor = window.firstResponder as? NSTextView else { continue }
                clickSelected = editor.selectedRange().length
                clickTotal = (editor.string as NSString).length
                if clickTotal > 0, clickSelected == clickTotal { break }
            }
            AppLog.write("check address: click_select_all=\(clickSelected > 0 && clickSelected == clickTotal) "
                         + "selected=\(clickSelected) of=\(clickTotal)")

            // Click 2 while already focused: must place the caret, NOT re-select all.
            // In an off-screen non-key window, NSTextView ignores first-mouse events via
            // NSWindow.sendEvent, so deliver directly to the active field editor as AppKit does
            // when the window is key.
            let inner = field.convert(NSPoint(x: min(max(16, field.bounds.width * 0.25), field.bounds.width - 12),
                                              y: field.bounds.midY), to: nil)
            if let editor = window.firstResponder as? NSTextView {
                sendEditorClick(at: inner, in: window, editor: editor)
            } else {
                sendClick(at: inner, in: window)
            }
            try? await Task.sleep(for: .milliseconds(150))
            let secondSelected = (window.firstResponder as? NSTextView)?.selectedRange().length ?? -1
            AppLog.write("check address: second_click_caret=\(secondSelected == 0) selected=\(secondSelected)")
        } else {
            AppLog.write("check address: FAILED to find the address field in window")
        }

        BrowserModel.shared.close(id)
        AppModel.shared.filter = previousFilter
        AppLog.write("check address: done")
    }

    private static func findAddressField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField,
           field.accessibilityIdentifier() == "frequency.addressBar" {
            return field
        }
        for subview in view.subviews {
            if let found = findAddressField(in: subview) { return found }
        }
        return nil
    }

    private static func sendClick(at point: NSPoint, in window: NSWindow) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                            timestamp: now, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                                          timestamp: now + 0.01, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else { return }
        window.postEvent(up, atStart: false)
        window.sendEvent(down)
    }

    private static func sendEditorClick(at point: NSPoint, in window: NSWindow, editor: NSTextView) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                            timestamp: now, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 3, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                                          timestamp: now + 0.01, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 4, clickCount: 1, pressure: 0) else { return }
        window.postEvent(up, atStart: false)
        editor.mouseDown(with: down)
    }
}
