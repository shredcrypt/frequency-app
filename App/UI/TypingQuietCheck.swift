import AppKit
import WebKit

/// Test app only (`--check-typing`): a text box and the mail-style editor must have word-finishing
/// off after they take the keyboard. The window is off to the side. Nothing is fetched.
@MainActor
enum TypingQuietCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-typing") else { return }

        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 420, height: 160),
                           styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextField(frame: NSRect(x: 20, y: 90, width: 380, height: 24))
        field.placeholderString = "Message"
        let editor = NSTextView(frame: NSRect(x: 20, y: 20, width: 380, height: 60))
        editor.isEditable = true
        editor.isRichText = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 160))
        root.addSubview(field)
        root.addSubview(editor)
        win.contentView = root
        win.orderFront(nil)

        let fieldOk = focused(field, in: win)
        let editorOk = focused(editor, in: win)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        let webHasSwitch = web.responds(to: Selector(("setInlinePredictionType:")))
        AppLog.write("check typing: field_off=\(fieldOk) editor_off=\(editorOk) web_has_switch=\(webHasSwitch)")
    }

    private static func focused(_ view: NSView, in window: NSWindow) -> Bool {
        guard window.makeFirstResponder(view), let tv = window.firstResponder as? NSTextView else { return false }
        return tv.inlinePredictionType == .no && tv.isAutomaticTextCompletionEnabled == false
    }
}
