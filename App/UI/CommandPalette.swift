import SwiftUI

/// ⌘K: jump to any chat, inbox or Instagram profile, or run a command — keyboard only.
struct PaletteItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let network: String?
    let action: @MainActor () -> Void
}

struct CommandPalette: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var index = 0
    @State private var hits = PaletteHits()
    @FocusState private var focused: Bool

    private func items(_ hits: PaletteHits) -> [PaletteItem] {
        var out: [PaletteItem] = []
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let commands: [PaletteItem] = [
            PaletteItem(id: "cmd-work", title: model.workMode ? "Turn off Work Mode" : "Turn on Work Mode", subtitle: "⌘⇧W", symbol: "briefcase", network: nil) { model.workMode.toggle() },
            PaletteItem(id: "cmd-mail", title: "New email", subtitle: "⌘N", symbol: "square.and.pencil", network: nil) { model.compose(.new(accountID: nil)) },
            PaletteItem(id: "cmd-inbox", title: "All Chats", subtitle: model.tabsMode ? "Chats" : "⌘1", symbol: "tray.full", network: nil) { model.filter = .all },
            PaletteItem(id: "cmd-allmail", title: "All Inboxes (mail)", subtitle: model.tabsMode ? "Mail" : "⌘4", symbol: "tray.2", network: nil) { model.filter = .mail },
            PaletteItem(id: "cmd-archive", title: "Archive", subtitle: model.tabsMode ? "Chats" : "⌘5", symbol: "archivebox", network: nil) { model.filter = .archive },
            PaletteItem(id: "cmd-lock", title: "Lock Frequency", subtitle: "Touch ID", symbol: "lock", network: nil) { AppLock.shared.locked = true },
            PaletteItem(id: "cmd-settings", title: "Settings", subtitle: "⌘,", symbol: "gearshape", network: nil) {
                SettingsWindow.show()
            },
        ]
        out += commands.filter { q.isEmpty || $0.title.lowercased().contains(q) }
        for p in InstagramProfiles.shared.profiles where q.isEmpty || p.name.lowercased().contains(q) || p.site.contains(q) {
            out.append(PaletteItem(id: "ig-\(p.id)", title: p.name, subtitle: p.siteName, symbol: "globe", network: p.site) { model.filter = .instagram(p.id) })
        }
        if "schedule fanvue posts".contains(q) || q.contains("schedul") {
            out.append(PaletteItem(id: "fv-sched", title: "Schedule Fanvue Posts…", subtitle: "Fanvue", symbol: "calendar.badge.plus", network: "fanvue") { FanvueSchedulerWindow.show() })
        }
        if q.count >= 2, "shrink compress video flip mirror".contains(q) {
            out.append(PaletteItem(id: "cmd-shrink", title: "Shrink Video…", subtitle: "Make it much smaller", symbol: "arrow.down.right.and.arrow.up.left", network: nil) { ShrinkWindow.show() })
        }
        let cleanWords = q.split(separator: " ")
        if q.count >= 2, !cleanWords.isEmpty,
           cleanWords.allSatisfy({ "clean photo image metadata exif watermark synthid strip remove".contains($0) }) {
            out.append(PaletteItem(id: "cmd-clean", title: "Clean Photo…", subtitle: "Remove hidden data and pixel marks", symbol: "wand.and.stars", network: nil) { CleanWindow.show() })
        }
        if q.count >= 2, "image studio picture generate".contains(q) {
            out.append(PaletteItem(id: "cmd-imagestudio", title: "Image Studio", subtitle: "Make or edit a picture", symbol: "sparkles.rectangle.stack", network: nil) { ImageStudioWindow.show() })
        }
        for c in hits.chats {
            out.append(PaletteItem(id: "chat-\(c.id)", title: c.title, subtitle: Networks.name(c.network), symbol: "bubble.left", network: c.network) {
                if model.filter == .archive || { if case .instagram = model.filter { return true }; return false }() { model.filter = .all }
                model.selectedChatID = c.id
            })
        }
        if BoxPlaceSearch.matches(q) {
            out.append(PaletteItem(id: "cmd-boxplace", title: MessageBoxPlace.shared.moveTitle, subtitle: "⌥⌘B", symbol: "rectangle.topthird.inset.filled", network: nil) {
                MessageBoxPlace.shared.set(!MessageBoxPlace.shared.atTop, via: "command bar")
            })
        }
        return Array(out.prefix(40))
    }

    var body: some View {
        if StudioMode.shared.showUniversalPalette {
            UniversalCommandBar()
        } else {
            classicBody
        }
    }

    @ViewBuilder private var classicBody: some View {
        let list = items(hits)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Jump to a chat or run a command…", text: $query)
                    .textFieldStyle(.plain).font(.app(16)).focused($focused)
                    .onKeyPress(.downArrow) { index = min(index + 1, max(0, list.count - 1)); return .handled }
                    .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
                    .onKeyPress(.return) {
                        // Return can come before the search has answered: look it up now, never open a leftover.
                        if hits.query != query, let db = model.db { hits = PaletteHits(db, query: query, chatLimit: 25, unread: false, workOnly: model.workMode) }
                        run(items(hits))
                        return .handled
                    }
                    .onKeyPress(.escape) { model.paletteOpen = false; return .handled }
                    .onChange(of: query) { index = 0 }
                    .task(id: query) {
                        let q = query, work = model.workMode
                        guard let db = model.db, let found = await db.readIfNotCancelled({
                            PaletteHits($0, query: q, chatLimit: 25, unread: false, workOnly: work)
                        }), !Task.isCancelled else { return }
                        hits = found
                    }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                            HStack(spacing: 10) {
                                if let n = item.network { NetworkBadge(network: n, size: 18) } else { Image(systemName: item.symbol).frame(width: 18).foregroundStyle(.secondary) }
                                Text(item.title).font(.app(13)).lineLimit(1)
                                Spacer()
                                Text(item.subtitle).font(.app(11)).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .snooped(i == index ? 0 : 9)
                            .background(i == index ? Color.accentColor.opacity(0.25) : .clear)
                            .contentShape(Rectangle())
                            .onTapGesture { index = i; run(list) }
                            .id(i)
                        }
                    }
                }
                .frame(maxHeight: 360)
                .onChange(of: index) { _, i in proxy.scrollTo(i) }
            }
        }
        .frame(width: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary))
        .shadow(radius: 30)
        .onAppear { focused = true }
    }

    private func run(_ list: [PaletteItem]) {
        guard list.indices.contains(index) else { return }
        let chosen = list[index]
        let detail = chosen.id.hasPrefix("cmd-")
            ? chosen.id
            : String(chosen.id.split(separator: "-").first ?? "item")
        UsageTelemetry.shared.noteAction("command_bar", detail: detail, extra: ["mode": "classic"])
        model.paletteOpen = false
        chosen.action()
    }
}

/// The database part of ⌘K, read off the main thread for one typed text.
struct PaletteHits: Sendable {
    var query = ""
    var chats: [(id: Int64, title: String, network: String)] = []
    var unread: [(id: Int64, title: String, network: String, unread: Int64)] = []

    init(query: String = "") { self.query = query }

    init(_ db: Database, query: String, chatLimit: Int, unread wantsUnread: Bool, workOnly: Bool) {
        self.query = query
        chats = db.searchChats(query.trimmingCharacters(in: .whitespacesAndNewlines), limit: chatLimit)
        if wantsUnread { unread = db.paletteUnreadChats(limit: 15, workOnly: workOnly) }
    }
}

extension Database {
    func searchChats(_ q: String, limit: Int) -> [(id: Int64, title: String, network: String)] {
        let sql = """
        SELECT c.id, c.title, a.network FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.last_ts > 0 AND (? = '' OR c.title LIKE ?)
        ORDER BY c.last_ts DESC LIMIT ?
        """
        return (try? query(sql, [q, "%\(q)%", limit]) { r in (r.int(0), r.string(1), r.string(2)) }) ?? []
    }
}

// MARK: - Studio Mode: Universal Command Bar

/// Which group a result belongs to. The order here is the order groups are shown in, always,
/// so the same kind of result is always in the same place.
private enum UniversalCategory: Int {
    case unread, tabs, actions, bookmarks, chats, history, settings

    var title: String {
        switch self {
        case .unread: return "Unread Chats"
        case .tabs: return "Open Tabs"
        case .actions: return "Actions"
        case .bookmarks: return "Bookmarks"
        case .chats: return "Chats"
        case .history: return "History"
        case .settings: return "Settings"
        }
    }

    var telemetryName: String {
        switch self {
        case .unread: return "unread"
        case .tabs: return "tab"
        case .actions: return "action"
        case .bookmarks: return "bookmark"
        case .chats: return "chat"
        case .history: return "history"
        case .settings: return "setting"
        }
    }
}

private enum UniversalIcon {
    case symbol(String, Color)
    case network(String)
    case tab(AppTab)
    case favicon(String)
}

private struct UniversalItem: Identifiable {
    let id: String
    let category: UniversalCategory
    let title: String
    let subtitle: String
    var shortcut: String? = nil
    var badge: String? = nil
    let icon: UniversalIcon
    var score: Int = 0
    let action: @MainActor () -> Void
}

/// ⌘K in Studio Mode: unread chats, open tabs, actions, bookmarks, chats, history and settings in
/// one list. Results are worked out when the text changes (not on every arrow key), from data
/// already in memory plus two small indexed SQLite reads. Nothing stays loaded after it closes.
private struct UniversalCommandBar: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var index = 0
    @State private var results: [UniversalItem] = []
    /// What was typed when `results` was made; nil until the first answer.
    @State private var resultsFor: String?
    @FocusState private var focused: Bool

    var body: some View {
        let list = results
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search chats, tabs, actions, bookmarks, settings…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .focused($focused)
                    .onKeyPress(.downArrow) { index = min(index + 1, max(0, list.count - 1)); return .handled }
                    .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
                    .onKeyPress(.return) {
                        // Return can come before the search has answered: look it up now, never open a leftover.
                        if resultsFor != query {
                            show(model.db.map { PaletteHits($0, query: query, chatLimit: 20, unread: true, workOnly: model.workMode) } ?? PaletteHits(query: query))
                        }
                        run(results)
                        return .handled
                    }
                    .onKeyPress(.escape) { model.paletteOpen = false; return .handled }
                    .onChange(of: query) { index = 0 }
                    .task(id: query) {
                        let q = query, work = model.workMode
                        guard let db = model.db else { show(PaletteHits(query: q)); return }
                        guard let found = await db.readIfNotCancelled({
                            PaletteHits($0, query: q, chatLimit: 20, unread: true, workOnly: work)
                        }), !Task.isCancelled else { return }
                        show(found)
                    }
                Text("esc")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.75))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider().opacity(0.6)

            if list.isEmpty && resultsFor == nil {
                Color.clear.frame(height: 80)
            } else if list.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 20, weight: .light)).foregroundStyle(.tertiary)
                    Text("Nothing matches “\(query.trimmingCharacters(in: .whitespaces))”")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                                VStack(alignment: .leading, spacing: 0) {
                                    if i == 0 || list[i - 1].category != item.category {
                                        Text(item.category.title.uppercased())
                                            .font(.system(size: 10, weight: .semibold))
                                            .tracking(0.6)
                                            .foregroundStyle(.tertiary)
                                            .padding(.horizontal, 16)
                                            .padding(.top, i == 0 ? 8 : 12)
                                            .padding(.bottom, 4)
                                    }
                                    row(item, selected: i == index)
                                        .contentShape(Rectangle())
                                        .onTapGesture { index = i; run(list) }
                                }
                                .id(i)
                            }
                        }
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: 420)
                    .onChange(of: index) { _, i in proxy.scrollTo(i) }
                }
            }

            Divider().opacity(0.6)
            HStack(spacing: 14) {
                hint("↑↓", "move")
                hint("↵", "open")
                hint("esc", "close")
                Spacer()
                Text("\(list.count) result\(list.count == 1 ? "" : "s")")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
        }
        .frame(width: 620)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.28), radius: 36, y: 14)
        .onAppear {
            focused = true
        }
    }

    // MARK: row

    private func row(_ item: UniversalItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            icon(item.icon)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let badge = item.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color.accentColor, in: Capsule())
            }
            if let shortcut = item.shortcut {
                Text(shortcut)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            Text("↵")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .opacity(selected ? 1 : 0)
                .frame(width: 12)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        // The highlighted row stays readable, or the arrow keys would be blind.
        .snooped(selected ? 0 : 9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.22) : Color.clear)
        )
        .padding(.horizontal, 6)
    }

    @ViewBuilder private func icon(_ icon: UniversalIcon) -> some View {
        switch icon {
        case .symbol(let name, let tint):
            Image(systemName: name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case .network(let network):
            NetworkBadge(network: network, size: 18)
        case .tab(let tab):
            TabIcon(tab: tab, size: 18)
        case .favicon(let host):
            FaviconBadge(host: host, size: 18)
        }
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            Text(label).font(.system(size: 10.5))
        }
        .foregroundStyle(.tertiary)
    }

    private func run(_ list: [UniversalItem]) {
        guard list.indices.contains(index) else { return }
        let chosen = list[index]
        let detail = chosen.category == .actions ? chosen.id : chosen.category.telemetryName
        UsageTelemetry.shared.noteAction("command_bar", detail: detail, extra: ["category": chosen.category.telemetryName])
        model.paletteOpen = false
        chosen.action()
    }

    // MARK: results

    private func show(_ hits: PaletteHits) {
        results = build(hits)
        resultsFor = hits.query
    }

    private func build(_ hits: PaletteHits) -> [UniversalItem] {
        let q = hits.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let empty = q.isEmpty
        func rank(_ title: String, _ subtitle: String, _ keywords: String = "") -> Int? {
            empty ? 0 : StudioPaletteRanking.score(query: q, title: title, subtitle: subtitle, keywords: keywords)
        }
        func best(_ items: [UniversalItem], limit: Int) -> [UniversalItem] {
            let sorted = empty ? items : items.enumerated().sorted { a, b in
                a.element.score != b.element.score ? a.element.score > b.element.score : a.offset < b.offset
            }.map(\.element)
            return Array(sorted.prefix(limit))
        }

        var out: [UniversalItem] = []
        var seenChats = Set<Int64>()

        // Unread chats: the reply blitz comes first.
        var unread: [UniversalItem] = []
        for c in hits.unread {
            guard let score = rank(c.title, Networks.name(c.network), "unread") else { continue }
            seenChats.insert(c.id)
            unread.append(UniversalItem(
                id: "unread-\(c.id)", category: .unread, title: c.title.isEmpty ? "Untitled chat" : c.title,
                subtitle: Networks.name(c.network), badge: c.unread > 0 ? "\(c.unread)" : "•",
                icon: .network(c.network), score: score
            ) { openChat(c.id, network: c.network) })
        }
        out += best(unread, limit: empty ? 8 : 6)

        // Open tabs.
        var tabs: [UniversalItem] = []
        for tab in model.allTabs {
            let kind: String
            switch tab.filter {
            case .webPage: kind = tab.network == "youtube" ? "YouTube page" : "Browser page"
            case .instagram: kind = "Profile"
            default: kind = Networks.name(tab.network)
            }
            guard let score = rank(tab.title, kind, "tab") else { continue }
            let current = tab.filter == model.filter
            tabs.append(UniversalItem(
                id: "tab-\(tab.id)", category: .tabs, title: tab.title,
                subtitle: current ? "\(kind) · showing now" : kind,
                icon: .tab(tab), score: score
            ) { openTab(tab) })
        }
        out += best(tabs, limit: empty ? 8 : 6)

        // Actions.
        out += best(actions().compactMap { item in
            var score = rank(item.title, item.subtitle, item.id)
            if item.id == "act-boxplace", !empty { score = BoxPlaceSearch.matches(q) ? score ?? 6 : nil }
            guard let score else { return nil }
            var copy = item
            copy.score = score
            return copy
        }, limit: 20)

        // Bookmarks.
        var marks: [UniversalItem] = []
        for fav in BrowserFavorites.shared.items {
            let host = BrowserModel.faviconHost(for: fav.url) ?? BrowserFavorites.host(of: fav.url)
            guard let score = rank(fav.title, host, "\(fav.url) \(fav.group ?? "")") else { continue }
            marks.append(UniversalItem(
                id: "fav-\(fav.id)", category: .bookmarks, title: fav.title,
                subtitle: BookmarkProfiles.label(fav.profile).map { "\(host) · \($0)" } ?? host,
                icon: .favicon(host), score: score
            ) { openBookmark(fav) })
        }
        out += best(marks, limit: 6)

        // Chats (recent ones when nothing is typed).
        var chats: [UniversalItem] = []
        for c in hits.chats where !seenChats.contains(c.id) {
            // SQL already matched the title; ranking only orders them (substring matches still count).
            let score = rank(c.title, Networks.name(c.network)) ?? 1
            seenChats.insert(c.id)
            chats.append(UniversalItem(
                id: "chat-\(c.id)", category: .chats, title: c.title.isEmpty ? "Untitled chat" : c.title,
                subtitle: Networks.name(c.network), icon: .network(c.network), score: score
            ) { openChat(c.id, network: c.network) })
        }
        out += best(chats, limit: empty ? 6 : 10)

        // History: only once two letters are typed (500 pages max, already in memory).
        if q.count >= 2 {
            var pages: [UniversalItem] = []
            var seenURLs = Set<String>()
            for item in BrowserHistory.shared.items {
                let host = BrowserModel.faviconHost(for: item.url) ?? BrowserFavorites.host(of: item.url)
                guard let score = rank(item.title, host, item.url),
                      seenURLs.insert(BrowserFavorites.canonical(item.url)).inserted else { continue }
                pages.append(UniversalItem(
                    id: "hist-\(item.id)", category: .history, title: item.title.isEmpty ? host : item.title,
                    subtitle: host, icon: .favicon(host), score: score
                ) { openURL(item.url) })
            }
            out += best(pages, limit: 6)
        }

        // Settings.
        if !empty {
            for entry in SettingsSearch.matches(q, translate: { AppLanguageManager.shared.tr($0) }).prefix(6) {
                out.append(UniversalItem(
                    id: "set-\(entry.id)", category: .settings, title: entry.title, subtitle: entry.place,
                    icon: .symbol("gearshape.fill", .gray)
                ) {
                    SettingsJump.target = entry
                    SettingsWindow.show(tab: entry.section)
                })
            }
        }
        return Array(out.prefix(80))
    }

    private func actions() -> [UniversalItem] {
        let studio = StudioMode.shared
        var list: [UniversalItem] = []
        func add(_ id: String, _ title: String, _ shortcut: String?, _ symbol: String, _ tint: Color,
                 _ keywords: String = "", _ action: @escaping @MainActor () -> Void) {
            list.append(UniversalItem(id: id, category: .actions, title: title, subtitle: keywords,
                                      shortcut: shortcut, icon: .symbol(symbol, tint), action: action))
        }
        add("act-unread", "Jump to Next Unread", "⌘J", "arrow.turn.down.right", .accentColor) {
            model.jumpToNextUnread()
        }
        if studio.allowSplit {
            add("act-split", studio.splitFilter == nil ? "Open Split View" : "Close Split View", "⌘\\",
                "rectangle.split.2x1", .purple, "side by side") {
                studio.toggleSmartSplit(primary: model.filter)
            }
        }
        if let media = StudioMediaController.activeMedia(currentFilter: model.filter) {
            add("act-media", media.isPlaying ? "Pause \(media.title)" : "Play \(media.title)", "⌥⌘P",
                media.isPlaying ? "pause.fill" : "play.fill", .red, "media music video") {
                media.toggle()
            }
        }
        add("act-work", model.workMode ? "Turn Off Work Mode" : "Turn On Work Mode", "⌘⇧W",
            "briefcase.fill", .brown) { model.workMode.toggle() }
        add("act-snooper", Snooper.shared.on ? "Turn Off Snooper Mode" : "Turn On Snooper Mode", "⌘⇧S",
            "eye.slash.fill", .gray, "blur privacy") { Snooper.shared.toggle() }
        add("act-boxplace", MessageBoxPlace.shared.moveTitle, "⌥⌘B", "rectangle.topthird.inset.filled", .teal, "Where you type in a chat") {
            MessageBoxPlace.shared.set(!MessageBoxPlace.shared.atTop, via: "command bar")
        }
        add("act-memory", "Free Page Memory", "⌥⌘M", "leaf.fill", .green, "ram unload") {
            for tab in model.allTabs where tab.filter.isFullPane { model.unloadTab(tab) }
            AppLog.write("memory: freed page memory from the command bar")
        }
        add("act-fanvue", "Schedule Fanvue Posts…", nil, "calendar.badge.plus", .green, "fanvue scheduler") {
            FanvueSchedulerWindow.show()
        }
        add("act-shrink", "Shrink Video…", nil, "arrow.down.right.and.arrow.up.left", .orange, "compress smaller flip mirror") {
            ShrinkWindow.show()
        }
        add("act-clean", "Clean Photo…", nil, "wand.and.stars", .teal, "metadata exif watermark synthid strip remove") {
            CleanWindow.show()
        }
        add("act-imagestudio", "Image Studio", nil, "sparkles.rectangle.stack", .indigo, "picture generate edit openrouter seedream ai photo") {
            ImageStudioWindow.show()
        }
        add("act-mail", "New Email", "⌘N", "square.and.pencil", .blue, "compose") {
            model.compose(.new(accountID: nil))
        }
        add("act-tab", "New Browser Tab", "⌘T", "plus.square.on.square", .blue, "web page") {
            model.newBrowserTab()
        }
        add("act-allchats", "All Chats", model.tabsMode ? nil : "⌘1", "tray.full.fill", .blue, "inbox") {
            model.filter = .all
        }
        add("act-allmail", "All Mail", model.tabsMode ? nil : "⌘4", "tray.2.fill", .blue, "inboxes email") {
            model.filter = .mail
        }
        add("act-archive", "Archive", model.tabsMode ? nil : "⌘5", "archivebox.fill", .gray) {
            model.filter = .archive
        }
        add("act-lock", "Lock Frequency", nil, "lock.fill", .orange, "touch id") {
            AppLock.shared.locked = true
        }
        add("act-settings", "Open Settings", "⌘,", "gearshape.fill", .gray, "preferences") {
            SettingsWindow.show()
        }
        return list
    }

    // MARK: openers

    /// Same routing as Jump to Next Unread, so the chat always opens in a tab that shows it.
    private func openChat(_ id: Int64, network: String) {
        let isMail = network == "gmail" || network == "imap"
        if model.tabsMode {
            let target: InboxFilter = isMail ? .mail : .network(network)
            if model.filter != target {
                model.nextTabSwitchVia = "palette"
                model.filter = target
            }
        } else if isMail {
            if model.filter != .mail {
                model.nextTabSwitchVia = "palette"
                model.filter = .mail
            }
        } else if model.filter == .archive || model.filter == .mail || model.filter.isFullPane {
            let target: InboxFilter = model.workMode ? .work : .all
            if model.filter != target {
                model.nextTabSwitchVia = "palette"
                model.filter = target
            }
        }
        model.selectedChatID = id
    }

    private func openTab(_ tab: AppTab) {
        if model.filter != tab.filter {
            model.nextTabSwitchVia = "palette"
            model.filter = tab.filter
        }
        if case .webPage(let id) = tab.filter {
            BrowserModel.shared.focus(id)
            PageFocus.shared.request(tab.filter)
        }
    }

    /// Like `openURL`, in the profile the bookmark was saved in.
    private func openBookmark(_ favorite: Favorite) {
        let browser = BrowserModel.shared
        if case .webPage(let id) = model.filter,
           let tab = browser.tabs.first(where: { $0.id == id }),
           tab.address.isEmpty, !tab.leanTube {
            browser.open(favorite, in: id)
        } else {
            browser.openInNewTab(favorite, tabProfile: BrowserProfile.main)
        }
    }

    /// Opens in the current tab when it's an empty browser page, otherwise in a new tab.
    private func openURL(_ url: String) {
        let browser = BrowserModel.shared
        if case .webPage(let id) = model.filter,
           let tab = browser.tabs.first(where: { $0.id == id }),
           tab.address.isEmpty, !tab.leanTube {
            browser.go(id, url)
            return
        }
        let newID = browser.newTab(address: url)
        guard !newID.isEmpty else {
            model.notice = "Couldn't open a new browser tab for that page."
            AppLog.write("command bar: new browser tab failed")
            return
        }
        browser.focus(newID)
        model.filter = .webPage(newID)
    }
}

extension Database {
    /// Unread chats with their titles, newest first. Same rules as Jump to Next Unread
    /// (enabled accounts, not archived / low priority / snoozed / muted).
    func paletteUnreadChats(limit: Int, workOnly: Bool) -> [(id: Int64, title: String, network: String, unread: Int64)] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let sql = """
        SELECT c.id, c.title, a.network, c.unread FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.archived = 0 AND c.low_priority = 0 AND c.snooze_until <= ?
          AND (c.muted_until = 0 OR (c.muted_until > 0 AND c.muted_until <= ?))
          AND (c.unread > 0 OR c.marked_unread = 1)
          AND (? = 0 OR COALESCE(c.space_override, a.space) = 'work')
        ORDER BY c.last_ts DESC LIMIT ?
        """
        return (try? query(sql, [now, now, workOnly ? 1 : 0, limit]) { r in
            (r.int(0), r.string(1), r.string(2), r.int(3))
        }) ?? []
    }
}
