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
                return finish(found, source: "Safari")
            } catch {
                // Show the exact plain error — it is usually a Full Disk Access problem.
                let plain = "Safari's bookmarks couldn't be read: \(error.localizedDescription). Give Frequency Full Disk Access in System Settings, or choose a bookmarks file you exported from Safari."
                AppLog.write("browser: safari import failed: \(plain)")
                return await chooseHTML(fallback: plain)
            }
        } else {
            let plain = "Safari's bookmarks file isn't on this Mac. Choose a bookmarks file you exported from Safari."
            AppLog.write("browser: safari import: \(plain)")
            return await chooseHTML(fallback: plain)
        }
    }

    /// Safari's own bookmark file: recursive lists and leaves.
    static func parsePlist(at url: URL) throws -> [Favorite] {
        guard let root = NSDictionary(contentsOf: url) as? [String: Any] else {
            throw ImportError.wrongFormat("Safari's bookmarks file isn't in the expected format.")
        }
        var found: [Favorite] = []
        walk(root, into: &found)
        return dedupe(found)
    }

    /// A bookmarks file exported from Safari (the standard Netscape bookmark HTML).
    static func parseHTML(at url: URL) throws -> [Favorite] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let pattern = #"(?i)<a\s+[^>]*href\s*=\s*"([^"]+)"[^>]*>(.*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            throw ImportError.wrongFormat("The bookmarks file couldn't be read.")
        }
        var found: [Favorite] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let hrefRange = Range(match.range(at: 1), in: text),
                  let titleRange = Range(match.range(at: 2), in: text) else { continue }
            let href = String(text[hrefRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard href.lowercased().hasPrefix("http://") || href.lowercased().hasPrefix("https://") else { continue }
            let title = clean(String(text[titleRange]))
            found.append(Favorite(title: title.isEmpty ? BrowserFavorites.host(of: href) : title, url: href))
        }
        guard !found.isEmpty else {
            throw ImportError.wrongFormat("No bookmarks were found in that file.")
        }
        return dedupe(found)
    }

    // MARK: private

    private static func finish(_ found: [Favorite], source: String) -> String {
        guard !found.isEmpty else {
            let plain = "No favourites were found in \(source)."
            BrowserFavorites.shared.message = plain
            AppLog.write("browser: safari import: \(plain)")
            return plain
        }
        let added = BrowserFavorites.shared.add(found)
        let plain = added == 0 ? "Those favourites are already saved." : "Added \(added) favourite(s) from \(source)."
        BrowserFavorites.shared.message = plain
        return plain
    }

    @MainActor
    private static func chooseHTML(fallback: String) async -> String {
        let panel = NSOpenPanel()
        panel.title = "Choose Safari's bookmarks file"
        panel.message = fallback
        panel.allowedContentTypes = [UTType.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let answer = await panel.begin()
        guard answer == .OK, let url = panel.url else {
            let plain = "No bookmarks file was chosen."
            BrowserFavorites.shared.message = "\(fallback)\n\(plain)"
            AppLog.write("browser: safari import: \(plain)")
            return plain
        }
        do {
            let found = try parseHTML(at: url)
            return finish(found, source: "the file")
        } catch {
            let plain = "That bookmarks file couldn't be read: \(error.localizedDescription)"
            BrowserFavorites.shared.message = plain
            AppLog.write("browser: html import failed: \(plain)")
            return plain
        }
    }

    private static func walk(_ node: [String: Any], into found: inout [Favorite]) {
        let kind = node["WebBookmarkType"] as? String ?? ""
        if kind == "WebBookmarkTypeList" || node["Children"] != nil {
            if let children = node["Children"] as? [[String: Any]] {
                for child in children { walk(child, into: &found) }
            }
            return
        }
        guard kind == "WebBookmarkTypeLeaf" || node["URLString"] != nil else { return }
        guard let url = node["URLString"] as? String else { return }
        let uri = node["URIDictionary"] as? [String: Any]
        let title = (uri?["title"] as? String) ?? (node["title"] as? String) ?? ""
        found.append(Favorite(title: title.isEmpty ? BrowserFavorites.host(of: url) : title, url: url))
    }

    private static func dedupe(_ items: [Favorite]) -> [Favorite] {
        var seen = Set<String>()
        return items.filter { seen.insert(BrowserFavorites.canonical($0.url)).inserted }
    }

    private static func clean(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities = [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
                        ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")]
        for (key, value) in entities { text = text.replacingOccurrences(of: key, with: value) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
