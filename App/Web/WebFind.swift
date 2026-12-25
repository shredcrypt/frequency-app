import AppKit
import SwiftUI
import WebKit

/// Find in the page you are looking at. Uses WebKit's own search, so it works inside YouTube,
/// Instagram, and ordinary browser pages without injecting anything into the site.
@MainActor
@Observable
final class WebFind {
    static let shared = WebFind()
    private init() {}

    var open = false
    var query = ""
    /// One short line: "Match found", "No matches", or why search is not available.
    var status = ""

    var canOpen: Bool {
        switch AppModel.shared.filter {
        case .webPage, .youtube, .instagram: return true
        default: return false
        }
    }

    func show() {
        guard canOpen else {
            AppLog.write("find: ⌘F did nothing (this tab has no page to search)")
            return
        }
        open = true
        status = ""
    }

    func close() {
        open = false
        query = ""
        status = ""
    }

    func find(backwards: Bool) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { status = ""; return }
        guard let web = webView else {
            status = "This page isn't loaded. Click its tab to open it."
            AppLog.write("find: no loaded page to search")
            return
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        web.find(term, configuration: config) { [weak self] result in
            guard let self else { return }
            self.status = result.matchFound ? (backwards ? "Previous match" : "Match found") : "No matches"
        }
        AppLog.write("find: searched the current page")
    }

    private var webView: WKWebView? {
        switch AppModel.shared.filter {
        case .webPage(let id): return BrowserModel.shared.view(for: id)
        case .youtube: return YouTubeBrowser.shared.view
        case .instagram(let id): return InstagramProfiles.shared.webViews[id]
        default: return nil
        }
    }
}

/// A small bar at the top of the page. Nothing else changes when it is closed.
struct WebFindBar: View {
    @State private var find = WebFind.shared
    @FocusState private var typing: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in this page", text: $find.query)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .frame(minWidth: 260)
                .onSubmit { find.find(backwards: false) }
            if !find.status.isEmpty {
                Text(find.status).font(.callout).foregroundStyle(.secondary)
            }
            Button { find.find(backwards: true) } label: { Image(systemName: "chevron.up") }
                .help("Previous match")
            Button { find.find(backwards: false) } label: { Image(systemName: "chevron.down") }
                .help("Next match")
            Button("Done") { find.close() }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .padding(.horizontal, 16)
        .onAppear { typing = true }
    }
}

extension AppModel {
    /// ⌘F only applies to pages that can be searched. Chat/email keep their own search.
    var canFindInCurrentPage: Bool {
        switch filter {
        case .webPage, .youtube, .instagram: return true
        default: return false
        }
    }
}
