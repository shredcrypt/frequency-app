import AppKit
import WebKit

/// The small questions a page asks: "OK" boxes, "Are you sure?", "Type a name", and Print.
///
/// A web view shows none of these by itself. Without this, "Are you sure?" quietly answered No,
/// so buttons like Delete or Leave did nothing. Every page view in Frequency uses this one place,
/// so they all behave the same. The question is shown in full, attached to the window it came from.
@MainActor
enum WebDialogs {
    static func alert(_ message: String, from webView: WKWebView, frame: WKFrameInfo, log: String) async {
        let box = makeAlert(message, frame: frame)
        box.addButton(withTitle: "OK")
        AppLog.write("\(log): a page showed a message")
        _ = await show(box, on: webView, log: log)
    }

    static func confirm(_ message: String, from webView: WKWebView, frame: WKFrameInfo, log: String) async -> Bool {
        let box = makeAlert(message, frame: frame)
        box.addButton(withTitle: "OK")
        box.addButton(withTitle: "Cancel")
        let answer = await show(box, on: webView, log: log) == .alertFirstButtonReturn
        AppLog.write("\(log): a page asked to confirm, answered \(answer ? "OK" : "Cancel")")
        return answer
    }

    static func prompt(_ message: String, defaultText: String?, from webView: WKWebView,
                       frame: WKFrameInfo, log: String) async -> String? {
        let box = makeAlert(message, frame: frame)
        box.addButton(withTitle: "OK")
        box.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        box.accessoryView = field
        box.window.initialFirstResponder = field
        let ok = await show(box, on: webView, log: log) == .alertFirstButtonReturn
        AppLog.write("\(log): a page asked for text, answered \(ok ? "OK" : "Cancel")")
        return ok ? field.stringValue : nil
    }

    /// A page inside a separate window wants another app (Mail, Zoom…). There is no tab card
    /// in that window, so the question is asked right there.
    static func openOtherApp(_ url: URL, from webView: WKWebView, log: String) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            let box = NSAlert()
            box.messageText = "Nothing on this Mac opens that link."
            box.addButton(withTitle: "OK")
            AppLog.write("\(log): a link in a window didn't match an app")
            Task { _ = await show(box, on: webView, log: log) }
            return
        }
        let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        let box = NSAlert()
        box.messageText = "Open this in \(name)?"
        box.addButton(withTitle: "Open")
        box.addButton(withTitle: "Not Now")
        AppLog.write("\(log): a page in a window wants to open \(name)")
        Task {
            guard await show(box, on: webView, log: log) == .alertFirstButtonReturn else {
                AppLog.write("\(log): left a link for \(name) unopened")
                return
            }
            if NSWorkspace.shared.open(url) {
                AppLog.write("\(log): opened a link in \(name)")
            } else {
                let failed = NSAlert()
                failed.messageText = "Couldn't open \(name). Nothing was changed."
                failed.addButton(withTitle: "OK")
                AppLog.write("\(log): \(name) didn't open")
                _ = await show(failed, on: webView, log: log)
            }
        }
    }

    private static func makeAlert(_ message: String, frame: WKFrameInfo) -> NSAlert {
        let box = NSAlert()
        let host = frame.securityOrigin.host
        box.messageText = host.isEmpty ? "This page says" : "\(host) says"
        box.informativeText = message
        return box
    }

    /// Attached to the page's own window as a sheet. A page that isn't on screen still gets an
    /// answer (the box is shown on its own), so its script never hangs.
    private static func show(_ box: NSAlert, on webView: WKWebView, log: String) async -> NSApplication.ModalResponse {
        guard let window = webView.window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            AppLog.write("\(log): a page asked a question while no window was open; asked on its own")
            NSApp.activate(ignoringOtherApps: true)
            return box.runModal()
        }
        return await withCheckedContinuation { done in
            box.beginSheetModal(for: window) { done.resume(returning: $0) }
        }
    }
}

/// A page's Print button. A web view ignores window.print() unless the app prints for it, so the
/// page calls this instead and the normal macOS print panel opens.
@MainActor
final class WebPrint: NSObject, WKScriptMessageHandler {
    static let shared = WebPrint()
    static let name = "frequencyPrint"

    /// Runs in the page itself, because window.print belongs to the page. It only replaces print.
    static let script = WKUserScript(source: """
    (function () {
      try {
        window.print = function () {
          try { window.webkit.messageHandlers.\(name).postMessage(1); } catch (e) {}
        };
      } catch (e) {}
    })();
    """, injectionTime: .atDocumentStart, forMainFrameOnly: false)

    /// Adds the Print handler once per configuration. Adding the same name twice would crash WebKit.
    static func install(in config: WKWebViewConfiguration) {
        let ucc = config.userContentController
        ucc.removeScriptMessageHandler(forName: name)
        ucc.add(shared, name: name)
        ucc.addUserScript(script)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let webView = message.webView else {
            AppLog.write("web: a page asked to print, but its view was gone")
            return
        }
        Self.printPage(webView)
    }

    static func printPage(_ webView: WKWebView) {
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo.shared
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = false
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        // Without a frame WebKit prints blank pages.
        operation.view?.frame = webView.bounds
        guard let window = webView.window ?? NSApp.keyWindow else {
            AppLog.write("web: a page asked to print while no window was open; printing on its own")
            operation.run()
            return
        }
        AppLog.write("web: a page asked to print; opened the print panel")
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}
