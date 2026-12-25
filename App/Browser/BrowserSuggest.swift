import Foundation

/// One row under the address field.
struct BrowserSuggestion: Equatable, Identifiable {
    enum Kind: Equatable { case site, page }
    let address: String
    let label: String
    let detail: String
    let kind: Kind
    var id: String { address }
}

/// What to show under the address field, and whether Enter opens the first row.
struct BrowserSuggestions: Equatable {
    var items: [BrowserSuggestion] = []
    /// True when what you typed is the start of a site you've been to ("y" → youtube.com).
    /// Then Enter opens that site. Otherwise Enter does what it always did (search or go).
    var enterOpensFirst = false

    static let none = BrowserSuggestions()
}

/// Address-bar suggestions from pages you've already visited. Plain logic with no app state, so
/// the test bundle checks it on its own. Nothing here leaves the Mac.
enum BrowserSuggest {
    struct Visit {
        let url: String
        let title: String
        let date: Date
        var visits: Int = 1
    }

    /// Pre-normalized and pre-sorted index of visits built once per history mutation so typing in
    /// the address bar does zero URL parsing or full-list sorting per keystroke.
    struct Prepared {
        struct SiteEntry {
            let key: String
            let host: String
            let score: Int
            let latest: Date
            let homeTitle: String
        }
        struct PageEntry {
            let url: String
            let bare: String
            let title: String
            let lowerTitle: String
            let date: Date
            let visits: Int
        }
        let sites: [SiteEntry]
        let pages: [PageEntry]
    }

    static func prepare(visits: [Visit]) -> Prepared {
        struct SiteAcc { var host: String; var score = 0; var latest = Date.distantPast; var homeTitle = "" }
        var siteMap: [String: SiteAcc] = [:]
        siteMap.reserveCapacity(min(visits.count, 128))

        var pages: [Prepared.PageEntry] = []
        pages.reserveCapacity(visits.count)

        for visit in visits {
            if let info = hostAndRootPath(of: visit.url) {
                let key = stripWWW(info.host)
                var site = siteMap[key] ?? SiteAcc(host: info.host)
                site.score += max(1, visit.visits)
                if visit.date > site.latest {
                    site.latest = visit.date
                    site.host = info.host
                }
                if info.isRoot, !visit.title.isEmpty { site.homeTitle = visit.title }
                siteMap[key] = site
            }
            pages.append(Prepared.PageEntry(
                url: visit.url,
                bare: bare(visit.url),
                title: visit.title,
                lowerTitle: visit.title.lowercased(),
                date: visit.date,
                visits: visit.visits
            ))
        }

        let sites = siteMap
            .map { Prepared.SiteEntry(key: $0.key, host: $0.value.host, score: $0.value.score,
                                      latest: $0.value.latest, homeTitle: $0.value.homeTitle) }
            .sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.latest != b.latest { return a.latest > b.latest }
                return a.key < b.key
            }
        pages.sort { ($0.visits, $0.date) > ($1.visits, $1.date) }
        return Prepared(sites: sites, pages: pages)
    }

    /// Sites whose name starts with what you typed come first, most-visited first. Then pages whose
    /// title has a word starting with it. Typing "y" after many YouTube visits puts youtube.com on top.
    static func suggestions(for typed: String, visits: [Visit], limit: Int = 6) -> BrowserSuggestions {
        let query = normalizeTyped(typed)
        guard !query.isEmpty else { return .none }

        // Sites, grouped by name without "www.".
        struct Site { var host: String; var score = 0; var latest = Date.distantPast; var homeTitle = "" }
        var sites: [String: Site] = [:]
        sites.reserveCapacity(min(visits.count, 128))
        for visit in visits {
            guard let info = hostAndRootPath(of: visit.url) else { continue }
            let key = stripWWW(info.host)
            var site = sites[key] ?? Site(host: info.host)
            site.score += max(1, visit.visits)
            if visit.date > site.latest {
                site.latest = visit.date
                site.host = info.host
            }
            // The row names the site by its front page ("YouTube"), never by the last video watched.
            if info.isRoot, !visit.title.isEmpty { site.homeTitle = visit.title }
            sites[key] = site
        }

        var items: [BrowserSuggestion] = []
        var used = Set<String>()
        let hasSpace = query.contains(" ")

        if !hasSpace {
            // A typed path ("youtube.com/feed") matches whole pages; a bare name matches sites.
            if query.contains("/") {
                var matched: [(visit: Visit, bare: String)] = []
                for visit in visits {
                    let b = bare(visit.url)
                    if b.hasPrefix(query) { matched.append((visit, b)) }
                }
                matched.sort { ($0.visit.visits, $0.visit.date) > ($1.visit.visits, $1.visit.date) }
                for entry in matched where !used.contains(entry.bare) {
                    used.insert(entry.bare)
                    items.append(BrowserSuggestion(address: entry.visit.url, label: entry.bare,
                                                   detail: entry.visit.title, kind: .page))
                    if items.count >= limit { break }
                }
            } else {
                let matching = sites
                    .filter { key, site in key.hasPrefix(query) || site.host.hasPrefix(query) }
                    .sorted { a, b in
                        if a.value.score != b.value.score { return a.value.score > b.value.score }
                        if a.value.latest != b.value.latest { return a.value.latest > b.value.latest }
                        return a.key < b.key
                    }
                for (key, site) in matching.prefix(limit) {
                    used.insert(key)
                    items.append(BrowserSuggestion(address: "https://\(site.host)/", label: key,
                                                   detail: site.homeTitle, kind: .site))
                }
            }
        }
        let enterOpensFirst = !items.isEmpty

        // Pages whose title has a word that starts with what you typed (two letters or more).
        if query.count >= 2, items.count < limit {
            let words = query.split(separator: " ").map(String.init)
            let pages = visits
                .filter { visit in
                    guard !visit.title.isEmpty else { return false }
                    let lower = visit.title.lowercased()
                    guard words.allSatisfy({ lower.contains($0) }) else { return false }
                    let titleWords = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    return words.allSatisfy { w in titleWords.contains { $0.hasPrefix(w) } }
                }
                .sorted { ($0.visits, $0.date) > ($1.visits, $1.date) }
            for page in pages {
                let key = bare(page.url)
                guard !used.contains(key) else { continue }
                used.insert(key)
                items.append(BrowserSuggestion(address: page.url, label: page.title,
                                               detail: truncatedBare(key), kind: .page))
                if items.count >= limit { break }
            }
        }
        return BrowserSuggestions(items: items, enterOpensFirst: enterOpensFirst)
    }

    /// Fast suggestion query against a pre-indexed `Prepared` snapshot (used on every keystroke).
    static func suggestions(for typed: String, prepared: Prepared, limit: Int = 6) -> BrowserSuggestions {
        let query = normalizeTyped(typed)
        guard !query.isEmpty else { return .none }

        var items: [BrowserSuggestion] = []
        var used = Set<String>()
        let hasSpace = query.contains(" ")

        if !hasSpace {
            if query.contains("/") {
                for entry in prepared.pages {
                    guard entry.bare.hasPrefix(query), !used.contains(entry.bare) else { continue }
                    used.insert(entry.bare)
                    items.append(BrowserSuggestion(address: entry.url, label: entry.bare,
                                                   detail: entry.title, kind: .page))
                    if items.count >= limit { break }
                }
            } else {
                for site in prepared.sites {
                    guard site.key.hasPrefix(query) || site.host.hasPrefix(query) else { continue }
                    used.insert(site.key)
                    items.append(BrowserSuggestion(address: "https://\(site.host)/", label: site.key,
                                                   detail: site.homeTitle, kind: .site))
                    if items.count >= limit { break }
                }
            }
        }
        let enterOpensFirst = !items.isEmpty

        if query.count >= 2, items.count < limit {
            let words = query.split(separator: " ").map(String.init)
            for entry in prepared.pages {
                guard !entry.lowerTitle.isEmpty,
                      words.allSatisfy({ entry.lowerTitle.contains($0) }) else { continue }
                let titleWords = entry.lowerTitle.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                guard words.allSatisfy({ w in titleWords.contains { $0.hasPrefix(w) } }) else { continue }
                guard !used.contains(entry.bare) else { continue }
                used.insert(entry.bare)
                items.append(BrowserSuggestion(address: entry.url, label: entry.title,
                                               detail: truncatedBare(entry.bare), kind: .page))
                if items.count >= limit { break }
            }
        }
        return BrowserSuggestions(items: items, enterOpensFirst: enterOpensFirst)
    }

    /// What you typed, without "https://" or "www.", in lower case.
    static func normalizeTyped(_ typed: String) -> String {
        var q = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://"] where q.hasPrefix(prefix) { q.removeFirst(prefix.count) }
        if q.hasPrefix("www.") && q.count > 4 { q.removeFirst(4) }
        return q
    }

    /// "https://www.youtube.com/watch?v=1" → "youtube.com/watch?v=1".
    static func bare(_ url: String) -> String {
        var s = url.lowercased()
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func displayAddress(_ url: String) -> String {
        truncatedBare(bare(url))
    }

    private static func truncatedBare(_ b: String) -> String {
        b.count > 70 ? String(b.prefix(70)) + "…" : b
    }

    /// Extracts lowercased host and whether the path is empty or `/` without allocating `URL`.
    private static func hostAndRootPath(of url: String) -> (host: String, isRoot: Bool)? {
        let bytes = Array(url.utf8)
        let count = bytes.count
        let authStart: Int
        if count >= 8,
           (bytes[0] | 0x20) == 0x68, (bytes[1] | 0x20) == 0x74, (bytes[2] | 0x20) == 0x74, (bytes[3] | 0x20) == 0x70,
           (bytes[4] | 0x20) == 0x73, bytes[5] == 0x3a, bytes[6] == 0x2f, bytes[7] == 0x2f {
            authStart = 8
        } else if count >= 7,
                  (bytes[0] | 0x20) == 0x68, (bytes[1] | 0x20) == 0x74, (bytes[2] | 0x20) == 0x74, (bytes[3] | 0x20) == 0x70,
                  bytes[4] == 0x3a, bytes[5] == 0x2f, bytes[6] == 0x2f {
            authStart = 7
        } else {
            return urlFallbackHostAndRootPath(url)
        }

        var authEnd = count
        for i in authStart..<count {
            let b = bytes[i]
            if b <= 0x20 || b >= 0x7f || b == 0x40 || b == 0x5b || b == 0x5d {
                return urlFallbackHostAndRootPath(url)
            }
            if b == 0x2f || b == 0x3f || b == 0x23 {
                authEnd = i
                break
            }
        }
        guard authEnd > authStart else { return nil }
        var hostEnd = authEnd
        for i in authStart..<authEnd {
            if bytes[i] == 0x3a {
                hostEnd = i
                break
            }
        }
        guard hostEnd > authStart else { return nil }
        var hostBytes = [UInt8]()
        hostBytes.reserveCapacity(hostEnd - authStart)
        for i in authStart..<hostEnd {
            let b = bytes[i]
            hostBytes.append((b >= 0x41 && b <= 0x5a) ? (b | 0x20) : b)
        }
        let host = String(decoding: hostBytes, as: UTF8.self)
        let isRoot: Bool
        if authEnd == count || bytes[authEnd] == 0x3f || bytes[authEnd] == 0x23 {
            isRoot = true
        } else {
            let next = authEnd + 1
            isRoot = next == count || bytes[next] == 0x3f || bytes[next] == 0x23
        }
        return (host, isRoot)
    }

    private static func urlFallbackHostAndRootPath(_ url: String) -> (host: String, isRoot: Bool)? {
        guard let parsed = URL(string: url), let h = parsed.host?.lowercased(), !h.isEmpty else { return nil }
        let path = parsed.path
        return (h, path.isEmpty || path == "/")
    }

    private static func stripWWW(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
