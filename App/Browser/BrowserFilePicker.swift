import AppKit
import WebKit

/// The macOS file picker WebKit asks for when a page has an "Choose File" button.
/// One implementation is shared by every Frequency web view so the panel always opens as a sheet
/// on the window the person is looking at, not as a hidden or detached window.
@MainActor
enum BrowserFilePicker {
    static func choose(from webView: WKWebView, host: String,
                       parameters: WKOpenPanelParameters,
                       completion: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.resolvesAliases = true
        panel.message = host.isEmpty ? "Choose a file for this page" : "Choose a file for \(host)"

        let finish: (NSApplication.ModalResponse) -> Void = { answer in
            let files = answer == .OK ? panel.urls : nil
            AppLog.write("browser: file picker returned \(files?.count ?? 0) file(s)")
            if let files { (webView as? FrequencyWebView)?.getsFile(bytes: FrequencyWebView.size(of: files)) }
            completion(files)
        }
        if let window = webView.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }
}
