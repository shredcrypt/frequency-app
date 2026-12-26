import AppKit

/// Test app only (`--check-chrome-import <Chrome folder>`): runs the real import on that folder twice, then reads
/// the saved list back from disk. The test app's own bookmarks are put back afterwards.
@MainActor
enum ChromeImportCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-chrome-import"), i + 1 < args.count else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1], isDirectory: true)) }
    }

    private static func run(_ root: URL) async {
        let favorites = BrowserFavorites.shared
        let before = favorites.items
        let file = AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("bookmarks.json")
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check chrome-import: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures += 1 }
        }
        let first = await ChromeImport.importFavorites(chromeRoot: root)
        let new = favorites.items.filter { item in !before.contains { $0.id == item.id } }
        check("adds", !new.isEmpty, "added=\(new.count) groups=\(Set(new.compactMap(\.group)).sorted().joined(separator: ",")) says=\(first)")
        check("shows_the_result", favorites.message == first, favorites.message ?? "nothing")
        let again = await ChromeImport.importFavorites(chromeRoot: root)
        check("second_time_adds_nothing", favorites.items.count == before.count + new.count, "says=\(again)")
        try? await Task.sleep(for: .seconds(1)) // the file is written out of the way of the window
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Favorite].self, from: $0) } ?? []
        check("saved_on_disk", saved == favorites.items, "on disk=\(saved.count) in the app=\(favorites.items.count)")
        // Two pages that differ only after # are two bookmarks: changing or removing one leaves the other.
        let one = "https://example.com/check-import#one", two = "https://example.com/check-import#Two"
        favorites.add([Favorite(title: "One", url: one), Favorite(title: "Two", url: two)])
        for url in [one, two] {
            if let item = favorites.items.first(where: { $0.url == url }) { favorites.setProfile(item, "main") }
        }
        check("open_with_keeps_both", favorites.has(url: one) && favorites.has(url: two), "")
        favorites.remove(url: "https://example.com/check-import", profile: "main")
        check("remove_of_an_unsaved_page_removes_nothing", favorites.has(url: one) && favorites.has(url: two), "")
        favorites.remove(url: one, profile: "main")
        check("remove_leaves_the_other", !favorites.has(url: one) && favorites.has(url: two), "")
        favorites.remove(url: two, profile: "main")
        for item in new { favorites.remove(item) }
        check("put_back", favorites.items == before, "left=\(favorites.items.count)")
        let safari = safariSample()
        check("safari_keeps_only_web_pages", safari.map(\.url) == ["https://example.com/a"] && safari.first?.group == "Trips", "found=\(safari.count)")
        AppLog.write("check chrome-import: done failures=\(failures)")
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }

    /// A small Safari list with one page, one script and one file on the Mac.
    private static func safariSample() -> [Favorite] {
        func leaf(_ url: String) -> [String: Any] {
            ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": url, "URIDictionary": ["title": "x"]]
        }
        let trips: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Title": "Trips",
                                    "Children": [leaf("https://example.com/a"), leaf("javascript:alert(1)"), leaf("file:///tmp/x")]]
        let list: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [trips]]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("safari-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: file) }
        try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0).write(to: file)
        return (try? SafariImport.parsePlist(at: file)) ?? []
    }
}
