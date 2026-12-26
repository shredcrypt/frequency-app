import AppKit
import Foundation
import UniformTypeIdentifiers

/// Brings Safari's bookmarks into Frequency's favourites. Tries Safari's own bookmark file first;
/// if macOS won't let us read it (usually Full Disk Access), asks for a bookmarks file you exported
/// from Safari. Nothing is ever sent anywhere.
@MainActor
enum SafariImport {
    enum ImportError: LocalizedError {
        case wrongFormat(String)

        var errorDescription: String? {
            switch self {
            case .wrongFormat(let detail): return detail
            }
        }
    }

    /// Tries Safari first, then offers the exported file. Returns the one-line result for the UI,
    /// and also puts it in BrowserFavorites.message so the pane can show it.
    @MainActor
    @discardableResult
    static func importFavorites() async -> String {
        let safari = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Safari/Bookmarks.plist", isDirectory: false)

        if FileManager.default.fileExists(atPath: safari.path) {
            do {
                let found = try parsePlist(at: safari)
                return finish(found)
            } catch {
                // Show the exact plain error — it is usually a Full Disk Access problem.
                let plain = String(format: AppLanguageManager.shared.tr("Safari's bookmarks couldn't be read: %@ Give Frequency Full Disk Access in System Settings, or choose a bookmarks file you exported from Safari."), error.localizedDescription)
                AppLog.write("browser: safari import failed: \(plain)")
                return await chooseHTML(fallback: plain)
            }
        } else {
            let plain = AppLanguageManager.shared.tr("Safari's bookmarks file isn't on this Mac. Choose a bookmarks file you exported from Safari.")
            AppLog.write("browser: safari import: \(plain)")
            return await chooseHTML(fallback: plain)
        }
    }

    /// Safari's own bookmark file: recursive lists and leaves.
    static func parsePlist(at url: URL) throws -> [Favorite] {
        guard let root = NSDictionary(contentsOf: url) as? [String: Any] else {
            throw ImportError.wrongFormat(AppLanguageManager.shared.tr("Safari's bookmarks file isn't in the expected format."))
        }
        var found: [Favorite] = []
        walk(root, into: &found)
        return ChromeBookmarkParser.dedupe(found)
    }

    /// A bookmarks file exported from Safari (the standard Netscape bookmark HTML).
    static func parseHTML(at url: URL) throws -> [Favorite] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let found = ChromeBookmarkParser.parseHTML(text)
        guard !found.isEmpty else {
            throw ImportError.wrongFormat(AppLanguageManager.shared.tr("No bookmarks were found in that file."))
        }
        return found
    }

    // MARK: private

    private static func finish(_ found: [Favorite]) -> String {
        guard !found.isEmpty else {
            let plain = AppLanguageManager.shared.tr("No bookmarks were found in Safari.")
            BrowserFavorites.shared.message = plain
            AppLog.write("browser: safari import: \(plain)")
            return plain
        }
        let added = BrowserFavorites.shared.add(found)
        let plain = BrowserFavorites.shared.cannotSave
            ?? (added == 0 ? AppLanguageManager.shared.tr("Those bookmarks are already saved.")
                : String(format: AppLanguageManager.shared.tr("Added %d bookmark(s) from %@."), added, "Safari"))
        BrowserFavorites.shared.message = plain
        return plain
    }

    @MainActor
    private static func chooseHTML(fallback: String) async -> String {
        let panel = NSOpenPanel()
        panel.title = AppLanguageManager.shared.tr("Choose Safari's bookmarks file")
        panel.message = fallback
        panel.allowedContentTypes = [UTType.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let answer = await panel.begin()
        guard answer == .OK, let url = panel.url else {
            let plain = AppLanguageManager.shared.tr("No bookmarks file was chosen.")
            BrowserFavorites.shared.message = "\(fallback)\n\(plain)"
            AppLog.write("browser: safari import: \(plain)")
            return plain
        }
        do {
            let found = try parseHTML(at: url)
            return finish(found)
        } catch {
            let plain = String(format: AppLanguageManager.shared.tr("That bookmarks file couldn't be read: %@"), error.localizedDescription)
            BrowserFavorites.shared.message = plain
            AppLog.write("browser: html import failed: \(plain)")
            return plain
        }
    }

    /// Safari's own lists. What is in them has no group; a folder the person made keeps its name.
    private static let ownLists: Set<String> = ["BookmarksBar", "BookmarksMenu", "com.apple.ReadingList"]

    private static func walk(_ node: [String: Any], group: String? = nil, into found: inout [Favorite]) {
        let kind = node["WebBookmarkType"] as? String ?? ""
        if kind == "WebBookmarkTypeList" || node["Children"] != nil {
            let name = (node["Title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let general = name.isEmpty || name.caseInsensitiveCompare(BookmarkGroups.general) == .orderedSame
            let inside = ownLists.contains(name) ? nil : general ? group : name
            for child in node["Children"] as? [[String: Any]] ?? [] { walk(child, group: inside, into: &found) }
            return
        }
        guard kind == "WebBookmarkTypeLeaf" || node["URLString"] != nil else { return }
        guard let url = node["URLString"] as? String, ChromeBookmarkParser.isWebPage(url) else { return }
        let uri = node["URIDictionary"] as? [String: Any]
        let title = (uri?["title"] as? String) ?? (node["title"] as? String) ?? ""
        found.append(Favorite(title: title.isEmpty ? BrowserFavorites.host(of: url) : title, url: url, group: group))
    }
}
