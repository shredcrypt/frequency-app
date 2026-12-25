import AppKit
import UniformTypeIdentifiers
import WebKit

/// "Download Page as PDF" from a page's right-click menu. Works for every page Frequency shows
/// in a web view: the browser, Fansly and Instagram, YouTube, mail previews and pop-up windows.
@MainActor
enum WebPagePDF {
    static func save(from webView: WKWebView) {
        let title = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = webView.url?.host ?? "Page"
        let panel = NSSavePanel()
        panel.title = "Download Page as PDF"
        panel.nameFieldStringValue = BrowserSitePolicy.pdfFileName(for: title.isEmpty ? fallback : title)
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else {
            AppLog.write("web: page PDF cancelled")
            return
        }
        let configuration = WKPDFConfiguration()
        webView.createPDF(configuration: configuration) { result in
            Task { @MainActor in
                switch result {
                case .success(let data):
                    do {
                        try data.write(to: url, options: .atomic)
                        AppLog.write("web: saved a page as PDF (\(data.count / 1024) KB)")
                    } catch {
                        AppLog.write("web: couldn't save a page as PDF: \(error.localizedDescription)")
                        presentError("The PDF couldn't be saved. " + error.localizedDescription)
                    }
                case .failure(let error):
                    AppLog.write("web: couldn't make a page PDF: \(error.localizedDescription)")
                    presentError("This page couldn't be turned into a PDF. " + error.localizedDescription)
                }
            }
        }
    }

    private static func presentError(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Download Page as PDF"
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
