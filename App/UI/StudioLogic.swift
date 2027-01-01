import Foundation

/// Top-level workspace spaces for Studio Mode tabs. Pure Foundation so `FrequencyTests` compiles it directly.
enum StudioSpace: String, CaseIterable, Identifiable {
    case all
    case chats
    case creator
    case profile2
    case profile3
    case profile4
    case web

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .chats: return "Chats"
        case .creator: return "Creator"
        case .profile2: return "Profile 2"
        case .profile3: return "Profile 3"
        case .profile4: return "Profile 4"
        case .web: return "Web"
        }
    }

    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .chats: return "bubble.left.and.bubble.right"
        case .creator: return "sparkles"
        case .profile2: return "2.circle"
        case .profile3: return "3.circle"
        case .profile4: return "4.circle"
        case .web: return "globe"
        }
    }

    static func matchesTab(space: StudioSpace, network: String, host: String?, isProfile2: Bool,
                           isProfile3: Bool = false, isProfile4: Bool = false) -> Bool {
        // Image Studio is a tool, not an account: it opens from anywhere, so it shows in every space.
        if network == "imagestudio" { return true }
        let lowerHost = host?.lowercased()
        // A profile's tabs never mix into Creator or another profile.
        if isProfile4 { return space == .all || space == .web || space == .profile4 }
        if isProfile3 { return space == .all || space == .web || space == .profile3 }
        if isProfile2 { return space == .all || space == .web || space == .profile2 }
        switch space {
        case .all:
            return true
        case .chats:
            return ["imessage", "whatsapp", "signal", "telegram", "messenger", "wechat", "linkedin", "gmail", "imap"].contains(network)
        case .creator:
            return ["signal", "fanvue", "fansly", "instagram"].contains(network)
                || (lowerHost?.contains("drive.google.com") == true)
                || (lowerHost?.contains("fanvue.com") == true)
                || (lowerHost?.contains("fansly.com") == true)
        case .profile2, .profile3, .profile4:
            return false
        case .web:
            return ["web", "youtube", "stream", "history"].contains(network)
        }
    }
}

/// Quick filter pills above the chat list in Studio Mode.
enum ChatListFilter: String, CaseIterable, Identifiable {
    case all
    case unread
    case aiReady
    case waitingOnMe
    case pinned

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .unread: return "Unread"
        case .aiReady: return "AI Ready"
        case .waitingOnMe: return "Needs Reply"
        case .pinned: return "Pinned"
        }
    }

    /// One-word label for narrow places (filter pills in a slim Split View column).
    var shortTitle: String {
        switch self {
        case .all: return "All"
        case .unread: return "Unread"
        case .aiReady: return "AI"
        case .waitingOnMe: return "Reply"
        case .pinned: return "Pinned"
        }
    }

    static func matches(filter: ChatListFilter, isUnread: Bool, hasAIDraft: Bool, lastFromMe: Bool, pinned: Bool) -> Bool {
        switch filter {
        case .all: return true
        case .unread: return isUnread
        case .aiReady: return hasAIDraft
        case .waitingOnMe: return !lastFromMe
        case .pinned: return pinned
        }
    }
}

struct UnreadCandidate: Equatable {
    let id: Int64
    let network: String
    let kind: String
    let space: String
    let lastTS: Int64
    let unread: Int64
    let markedUnread: Bool
    let muted: Bool
    let archived: Bool
    let lowPriority: Bool
    let hasAIDraft: Bool
}

enum StudioBlitzLogic {
    static func nextUnread(from candidates: [UnreadCandidate], currentChatID: Int64?, workMode: Bool) -> UnreadCandidate? {
        let eligible = candidates.filter { c in
            (c.unread > 0 || c.markedUnread)
                && !c.muted
                && !c.archived
                && !c.lowPriority
                && (!workMode || c.space == "work")
        }
        guard !eligible.isEmpty else { return nil }
        let sorted = eligible.sorted { a, b in
            if a.lastTS != b.lastTS { return a.lastTS > b.lastTS }
            if a.hasAIDraft != b.hasAIDraft { return a.hasAIDraft && !b.hasAIDraft }
            return a.id < b.id
        }
        if let other = sorted.first(where: { $0.id != currentChatID }) {
            return other
        }
        return sorted.first
    }
}

enum StudioSplitLogic {
    /// Ensures the secondary pane is never identical to the primary pane (never mount a WKWebView twice).
    static func resolvedSecondary(primary: String, requestedSecondary: String?, fallbackCandidates: [String]) -> String? {
        guard let requestedSecondary else { return nil }
        if requestedSecondary != primary { return requestedSecondary }
        return fallbackCandidates.first { $0 != primary }
    }

    /// True for chat/messaging/mail filters (preferred on the left side of Split View).
    static func isChatPreferred(filterKey: String) -> Bool {
        if filterKey.hasPrefix("web:") || filterKey == "youtube" || filterKey == "stream" || filterKey == "history" || filterKey == "imagestudio" {
            return false
        }
        return true
    }

    /// Places chat/messaging tabs on the left and browser/media tabs on the right when pairing one of each.
    static func orderedSides(first: String, second: String) -> (left: String, right: String) {
        let firstChat = isChatPreferred(filterKey: first)
        let secondChat = isChatPreferred(filterKey: second)
        if !firstChat && secondChat {
            return (left: second, right: first)
        }
        return (left: first, right: second)
    }

    /// Picks the last 2 opened live tabs (current + most recent distinct live tab), ordered chat-left / browser-right.
    static func pickRecentPair(current: String, recent: [String], alive: Set<String>) -> (left: String, right: String)? {
        guard let previous = recent.first(where: { $0 != current && alive.contains($0) }) else {
            return nil
        }
        return orderedSides(first: current, second: previous)
    }
}

enum StudioMomentumLogic {
    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let y = c.year ?? 1970
        let m = c.month ?? 1
        let d = c.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func updatedCount(storedDay: String, storedCount: Int, now: Date, calendar: Calendar = .current, delta: Int = 1) -> (day: String, count: Int) {
        let today = dayKey(for: now, calendar: calendar)
        let base = storedDay == today ? max(0, storedCount) : 0
        return (today, max(0, base + delta))
    }

    static func greeting(for date: Date, calendar: Calendar = .current) -> String {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5...11: return "Good morning"
        case 12...16: return "Good afternoon"
        case 17...22: return "Good evening"
        default: return "Late-night flow"
        }
    }
}

enum StudioSnippetLogic {
    static let defaultRaw = "On it\nSounds good\nOne sec\nThank you!\nCheck this out"

    static func parse(_ raw: String) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    static func matching(query: String, in snippets: [String]) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return snippets }
        let q = trimmed.lowercased()
        return snippets.filter { $0.lowercased().contains(q) }
    }
}

enum StudioPaletteRanking {
    static func score(query: String, title: String, subtitle: String, keywords: String = "") -> Int? {
        let normQ = normalize(query)
        let words = normQ.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return 0 }
        let normTitle = normalize(title)
        let titleWords = normTitle.split(separator: " ").map(String.init)
        let normRest = normalize(subtitle + " " + keywords)
        var total = 0
        for w in words {
            if normTitle.hasPrefix(w) {
                total += 20
            } else if titleWords.contains(where: { $0.hasPrefix(w) }) {
                total += 12
            } else if normTitle.contains(w) {
                total += 6
            } else if normRest.contains(w) {
                total += 2
            } else {
                return nil
            }
        }
        return total
    }

    private static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let scalars = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }
}

/// A saved page. The address and the profile are the identity: the same page can be saved once per profile.
struct Favorite: Identifiable, Hashable, Codable {
    var title: String
    var url: String
    /// The group it is shown in. Nil means General.
    var group: String?
    /// The profile it was saved in (the names in BrowserProfile), so it opens signed in as it was.
    /// Nil: saved before profiles were kept; it opens in whatever profile the tab has.
    var profile: String?
    var id: String { profile.map { "\($0)|\(url)" } ?? url }
}

/// Reads a small saved list (bookmarks, history) without ever risking it: a damaged file is kept under another
/// name, and one that can't be opened is left alone, so the next save can't wipe either.
enum SavedList {
    enum Problem: Equatable {
        /// The file was damaged. It now has this name, and a new list may be saved.
        case keptAs(String)
        /// The file is there but can't be opened or moved. Nothing may be saved over it.
        case untouched(String)
    }

    static func read<T: Decodable>(_ type: T.Type, from file: URL, now: Date = Date()) -> (list: T?, problem: Problem?) {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return (nil, nil)
        } catch {
            return (nil, .untouched(error.localizedDescription))
        }
        do {
            return (try JSONDecoder().decode(type, from: data), nil)
        } catch {
            let base = file.deletingPathExtension().lastPathComponent
            let kept = file.deletingLastPathComponent()
                .appendingPathComponent("\(base)-damaged-\(Int(now.timeIntervalSince1970)).\(file.pathExtension)")
            do {
                try FileManager.default.moveItem(at: file, to: kept)
                return (nil, .keptAs(kept.lastPathComponent))
            } catch {
                return (nil, .untouched(error.localizedDescription))
            }
        }
    }
}

/// Which profile a bookmark opens in. Profiles are named as in BrowserProfile.
enum BookmarkProfiles {
    static let all = ["main", "profile2", "profile3", "profile4"]

    enum Opening: Equatable {
        /// The tab already has the right profile (or the bookmark doesn't name one).
        case here
        /// This tab changes to that profile first.
        case switchTab(String)
        /// A private tab is never turned into a saved one, so a new tab opens.
        case newTab(String)
    }

    static func opening(_ wanted: String?, tabProfile: String, tabIsPrivate: Bool) -> Opening {
        guard let wanted, all.contains(wanted), wanted != tabProfile else { return .here }
        return tabIsPrivate ? .newTab(wanted) : .switchTab(wanted)
    }

    /// A page counts as bookmarked in the profile you are in. A bookmark without a profile counts everywhere.
    static func matches(saved: String?, current: String?) -> Bool {
        saved == nil || current == nil || saved == current
    }

    static func name(_ profile: String?) -> String? {
        switch profile {
        case "main": return "Main Account"
        case "profile2": return "Profile 2"
        case "profile3": return "Profile 3"
        case "profile4": return "Profile 4"
        default: return nil
        }
    }

    /// Shown next to a bookmark's title. Nothing for the main account.
    static func label(_ profile: String?) -> String? { profile == "main" ? nil : name(profile) }
}

/// How bookmarks are grouped on the start page and in the menus. The saved list's own order is the
/// order on screen: General always comes first, then each group where its first bookmark stands.
enum BookmarkGroups {
    static let general = "General"

    struct Section: Identifiable, Equatable {
        let name: String
        var items: [Favorite]
        var id: String { name }
    }

    static func sections(_ items: [Favorite]) -> [Section] {
        var out = [Section(name: general, items: [])]
        for item in items {
            let name = item.group ?? general
            if let i = out.firstIndex(where: { $0.name == name }) {
                out[i].items.append(item)
            } else {
                out.append(Section(name: name, items: [item]))
            }
        }
        return out.filter { !$0.items.isEmpty }
    }

    /// The name to save: nil for General, and the existing spelling when only capitals differ.
    static func saved(_ typed: String, in items: [Favorite]) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name.caseInsensitiveCompare(general) == .orderedSame { return nil }
        return items.compactMap(\.group).first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name
    }

    /// Puts one bookmark at the end of a group.
    static func moved(_ items: [Favorite], id: String, to typed: String) -> [Favorite] {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return items }
        let name = saved(typed, in: items)
        guard items[i].group != name else { return items }
        var out = items
        var item = out.remove(at: i)
        item.group = name
        out.append(item)
        return out
    }

    /// Swaps one bookmark with its neighbour in the same group (-1 earlier, 1 later).
    static func nudged(_ items: [Favorite], id: String, by step: Int) -> [Favorite] {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return items }
        let mates = items.indices.filter { items[$0].group == items[i].group }
        guard let at = mates.firstIndex(of: i), mates.indices.contains(at + step) else { return items }
        var out = items
        out.swapAt(i, mates[at + step])
        return out
    }
}
