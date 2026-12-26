import Foundation

/// Pure, Foundation-only parser for Google Chrome's `Bookmarks` JSON file.
/// Supports `bookmark_bar`, `other`, `synced`, and any custom root folders, preserving
/// Chrome subfolder names as Frequency bookmark groups and filtering to `http`/`https` URLs.
enum ChromeBookmarkParser {
    enum ParseError: LocalizedError {
        case invalidJSON

        var errorDescription: String? {
            switch self {
            case .invalidJSON:
                return "That isn't a Chrome bookmarks file, or it is damaged."
            }
        }
    }

    /// Chrome keeps bookmarks in `Bookmarks`. Someone signed in to Chrome without full sync has the ones
    /// from their Google account in a second file next to it.
    static let fileNames = ["Bookmarks", "AccountBookmarks"]

    /// Discovers Chrome's bookmark files under `~/Library/Application Support/Google/Chrome`
    /// (`Default` first, followed by `Profile *` sorted naturally).
    static func discoverFiles(chromeRoot: URL? = nil) -> [URL] {
        let root = chromeRoot ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let profileDirs = entries.filter { url in
            let name = url.lastPathComponent
            guard name == "Default" || name.hasPrefix("Profile ") else { return false }
            return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { lhs, rhs in
            let lName = lhs.lastPathComponent
            let rName = rhs.lastPathComponent
            if lName == "Default" { return true }
            if rName == "Default" { return false }
            return lName.localizedStandardCompare(rName) == .orderedAscending
        }

        return profileDirs
            .flatMap { dir in fileNames.map { dir.appendingPathComponent($0, isDirectory: false) } }
            .filter { fm.fileExists(atPath: $0.path) }
    }

    /// A file the person picked: Chrome's own (JSON) or the page Chrome exports (HTML). A damaged JSON file says so
    /// instead of looking like an export with nothing in it.
    static func parseChosen(data: Data) throws -> [Favorite] {
        let text = String(decoding: data, as: UTF8.self)
        let start = text.first { !$0.isWhitespace && $0 != "\u{FEFF}" }
        if start == "{" || start == "[" { return try parse(data: data) }
        // An export says what it is on its first line; a page without that still counts when it holds links.
        let found = parseHTML(text)
        if found.isEmpty, text.range(of: "NETSCAPE-Bookmark-file", options: .caseInsensitive) == nil { throw ParseError.invalidJSON }
        return found
    }

    /// Parses one Chrome `Bookmarks` JSON file into Frequency `Favorite` items.
    static func parse(data: Data) throws -> [Favorite] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = json["roots"] as? [String: Any] else {
            throw ParseError.invalidJSON
        }

        var found: [Favorite] = []
        // Visit standard Chrome roots in predictable order first, then any extra root containers.
        let standardKeys = ["bookmark_bar", "other", "synced"]
        var visited = Set<String>()
        for key in standardKeys {
            visited.insert(key)
            if let node = roots[key] as? [String: Any] {
                walk(node: node, currentGroup: nil, isRootContainer: true, into: &found)
            }
        }
        for key in roots.keys.sorted() where !visited.contains(key) {
            if let node = roots[key] as? [String: Any] {
                walk(node: node, currentGroup: nil, isRootContainer: true, into: &found)
            }
        }
        return dedupe(found)
    }

    static func parse(url: URL) throws -> [Favorite] {
        let data = try Data(contentsOf: url)
        return try parse(data: data)
    }

    private static func walk(node: [String: Any], currentGroup: String?, isRootContainer: Bool, into found: inout [Favorite]) {
        let type = (node["type"] as? String ?? "").lowercased()
        if type == "url" {
            guard let rawURL = node["url"] as? String else { return }
            let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isWebPage(trimmedURL) else { return }
            let rawName = (node["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawName.isEmpty ? hostFallback(trimmedURL) : rawName
            found.append(Favorite(title: title, url: trimmedURL, group: currentGroup, profile: nil))
            return
        }

        if let children = node["children"] as? [[String: Any]] {
            let nextGroup: String?
            if isRootContainer {
                nextGroup = nil
            } else {
                let folderName = (node["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if folderName.isEmpty || folderName.caseInsensitiveCompare(BookmarkGroups.general) == .orderedSame {
                    nextGroup = currentGroup
                } else {
                    nextGroup = folderName
                }
            }
            for child in children {
                walk(node: child, currentGroup: nextGroup, isRootContainer: false, into: &found)
            }
        }
    }

    /// The bookmarks file Chrome, Safari and Firefox export (a web page with nested lists). Folders become
    /// groups; the browser's own bookmarks bar is not a folder anyone made, so what is in it has no group.
    static func parseHTML(_ text: String) -> [Favorite] {
        var found: [Favorite] = []
        // One entry per open list: the group its bookmarks go in.
        var groups: [String?] = []
        // The folder heading just read. Its list comes right after it.
        var heading: (name: String, isBar: Bool)?
        let whole = NSRange(text.startIndex..., in: text)
        tokenRegex.enumerateMatches(in: text, range: whole) { match, _, _ in
            guard let match else { return }
            func part(_ i: Int) -> String? { Range(match.range(at: i), in: text).map { String(text[$0]) } }
            if let attributes = part(1) {
                heading = (plain(part(2) ?? ""), attributes.range(of: "personal_toolbar_folder", options: .caseInsensitive) != nil)
            } else if let attributes = part(3) {
                guard let href = hrefRegex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)),
                      let at = Range(href.range(at: 1), in: attributes) else { return }
                let url = decoded(String(attributes[at])).trimmingCharacters(in: .whitespacesAndNewlines)
                guard isWebPage(url) else { return }
                let title = plain(part(4) ?? "")
                found.append(Favorite(title: title.isEmpty ? hostFallback(url) : title, url: url, group: groups.last ?? nil))
            } else if part(5) != nil {
                let outer = groups.last ?? nil
                if let heading {
                    let general = heading.name.isEmpty || heading.name.caseInsensitiveCompare(BookmarkGroups.general) == .orderedSame
                    groups.append(heading.isBar ? nil : general ? outer : heading.name)
                } else {
                    groups.append(outer)
                }
                heading = nil
            } else {
                _ = groups.popLast()
                heading = nil
            }
        }
        return dedupe(found)
    }

    /// 1–2 a folder heading, 3–4 a bookmark, 5 a list opens, otherwise a list closes.
    private static let tokenRegex = try! NSRegularExpression(
        pattern: #"<h3\b([^>]*)>(.*?)</h3>|<a\s((?:"[^"]*"|[^>"])*)>(.*?)</a>|(<dl\b[^>]*>)|</dl>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let hrefRegex = try! NSRegularExpression(pattern: #"\bhref\s*=\s*"([^"]*)""#, options: [.caseInsensitive])

    private static func plain(_ html: String) -> String {
        decoded(html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `&amp;` last, so a title that really says "&lt;" stays that way.
    private static func decoded(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return [("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")]
            .reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    static func isWebPage(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    static func dedupe(_ items: [Favorite]) -> [Favorite] {
        var seen = Set<String>()
        return items.filter { seen.insert(importKey($0.url)).inserted }
    }

    /// Two bookmarks are the same page only when the whole address matches, the part after # included:
    /// Gmail labels and many web apps differ only there. Capitals count in a path, never in the site name.
    static func importKey(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed) else { return trimmed }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if parts.path == "/" { parts.path = "" }
        if parts.fragment?.isEmpty == true { parts.fragment = nil }
        return parts.string ?? trimmed
    }

    private static func hostFallback(_ url: String) -> String {
        URL(string: url)?.host ?? "Saved page"
    }
}
