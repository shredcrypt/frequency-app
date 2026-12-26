import SwiftUI

/// Favourites kept in Frequency only, in one small JSON file next to the other app data.
@MainActor
@Observable
final class BrowserFavorites {
    static let shared = BrowserFavorites()

    private(set) var items: [Favorite] = []
    /// Grouped bookmarks cached on mutation so SwiftUI renders don't re-sort on every body pass.
    private(set) var sections: [BookmarkGroups.Section] = []
    /// One plain-words line for the pane (import result, or why saving failed).
    var message: String?
    /// Set when the saved file is there but couldn't be opened: nothing is saved over it.
    private(set) var cannotSave: String?
    /// Every saved address, with the profiles it is saved in (nil: saved before profiles were kept).
    @ObservationIgnored private var saved: [String: [String?]] = [:]
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "frequency.bookmarks.io", qos: .utility)
    @ObservationIgnored private var quitObserver: NSObjectProtocol?
    @ObservationIgnored private static let encoder = JSONEncoder()
    @ObservationIgnored private static let decoder = JSONDecoder()

    private static let folder: URL = {
        let dir = AppHome.supportURL(bundleID: AppHome.bundleID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let file = folder.appendingPathComponent("bookmarks.json")
    /// The list from before groups existed. Read once, then kept under another name.
    private static let oldFile = folder.appendingPathComponent("browser-favorites.json")

    private init() {
        load()
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPendingWrites() }
        }
    }

    func list() -> [Favorite] { items }

    /// Saved in this profile? The whole address counts, the part after # too, as when importing. Without a profile: saved in any.
    func has(url: String, profile: String? = nil) -> Bool {
        saved[ChromeBookmarkParser.importKey(url)]?.contains { BookmarkProfiles.matches(saved: $0, current: profile) } ?? false
    }

    private func reindex() {
        saved = Dictionary(grouping: items) { ChromeBookmarkParser.importKey($0.url) }.mapValues { $0.map(\.profile) }
        sections = BookmarkGroups.sections(items)
    }

    private func flushPendingWrites() {
        ioQueue.sync {}
    }

    /// `profile`: the one the page is open in, so the bookmark opens signed in the same way.
    @discardableResult
    func add(title: String, url: String, profile: String? = nil) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !has(url: trimmed, profile: profile) else { return false }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        items.append(Favorite(title: name.isEmpty ? Self.host(of: trimmed) : name, url: trimmed, profile: profile))
        reindex()
        save()
        AppLog.write("browser: added a favourite (profile=\(profile ?? "none"))")
        return true
    }

    /// Adds imported favourites, skipping ones already saved and duplicates in the import.
    /// Returns how many were new.
    @discardableResult
    func add(_ imported: [Favorite]) -> Int {
        var known = Set(items.map { ChromeBookmarkParser.importKey($0.url) })
        var added = 0
        for favorite in imported {
            let key = ChromeBookmarkParser.importKey(favorite.url)
            guard !key.isEmpty, known.insert(key).inserted else { continue }
            var new = favorite
            new.group = favorite.group.flatMap { BookmarkGroups.saved($0, in: items) }
            items.append(new)
            added += 1
        }
        if added > 0 {
            reindex()
            save()
            AppLog.write("browser: imported \(added) favourite(s)")
        }
        return added
    }

    /// Removes the page's bookmark of this profile. The same page saved in another profile stays.
    func remove(url: String, profile: String? = nil) {
        guard has(url: url, profile: profile) else { return }
        let key = ChromeBookmarkParser.importKey(url)
        drop { ChromeBookmarkParser.importKey($0.url) == key && BookmarkProfiles.matches(saved: $0.profile, current: profile) }
    }

    func remove(_ favorite: Favorite) { drop { $0.id == favorite.id } }

    private func drop(_ gone: (Favorite) -> Bool) {
        let before = items.count
        items.removeAll(where: gone)
        guard items.count != before else { return }
        reindex()
        save()
        AppLog.write("browser: removed a favourite")
    }

    /// Changes which profile a bookmark opens in.
    func setProfile(_ favorite: Favorite, _ profile: String) {
        guard favorite.profile != profile, let i = items.firstIndex(where: { $0.id == favorite.id }) else { return }
        let key = ChromeBookmarkParser.importKey(favorite.url)
        var changed = items
        changed[i].profile = profile
        let id = changed[i].id
        // The same page may already be saved there: one is enough.
        changed = changed.enumerated().filter { at, item in
            at == i || (item.id != id && !(item.profile == profile && ChromeBookmarkParser.importKey(item.url) == key))
        }.map(\.element)
        arrange(changed)
        AppLog.write("browser: a favourite now opens in profile=\(profile)")
    }

    func move(_ favorite: Favorite, to group: String) {
        arrange(BookmarkGroups.moved(items, id: favorite.id, to: group))
    }

    func nudge(_ favorite: Favorite, by step: Int) {
        arrange(BookmarkGroups.nudged(items, id: favorite.id, by: step))
    }

    func rename(_ favorite: Favorite, to title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = items.firstIndex(where: { $0.id == favorite.id }) else { return }
        var changed = items
        changed[i].title = name
        arrange(changed)
    }

    private func arrange(_ changed: [Favorite]) {
        guard changed != items else { return }
        items = changed
        reindex()
        save()
        AppLog.write("browser: arranged favourites, groups=\(sections.count)")
    }

    func dismissMessage() { message = nil }

    // MARK: storage

    private func load() {
        let read = SavedList.read([Favorite].self, from: Self.file)
        items = read.list ?? []
        reindex()
        switch read.problem {
        case nil: break
        case .keptAs(let name):
            message = String(format: AppLanguageManager.shared.tr("Your saved bookmarks file was damaged. It is kept as “%@” and a new list was started."), name)
            AppLog.write("browser: the bookmarks file was damaged and is kept as \(name)")
        case .untouched(let why):
            cannotSave = String(format: AppLanguageManager.shared.tr("Your saved bookmarks couldn't be opened, so nothing is saved over them. Restart Frequency to try again. (%@)"), why)
            message = cannotSave
            AppLog.write("browser: bookmarks couldn't be opened, saving is off until a restart: \(why)")
            return
        }
        do {
            if let data = try? Data(contentsOf: Self.oldFile) {
                try bringOver(Self.decoder.decode([Favorite].self, from: data))
            }
        } catch {
            let plain = String(format: AppLanguageManager.shared.tr("Saved favourites couldn't be read: %@"), error.localizedDescription)
            message = plain
            AppLog.write("browser: \(plain)")
        }
    }

    /// Adds whatever the old list has that the new one doesn't, then sets the old file aside.
    private func bringOver(_ old: [Favorite]) throws {
        var added: [Favorite] = []
        for item in old where saved[ChromeBookmarkParser.importKey(item.url)] == nil {
            saved[ChromeBookmarkParser.importKey(item.url)] = [item.profile]
            added.append(item)
        }
        items += added
        sections = BookmarkGroups.sections(items)
        guard save(sync: true) else { return }
        let aside = Self.folder.appendingPathComponent("browser-favorites.old.json")
        try? FileManager.default.removeItem(at: aside)
        try FileManager.default.moveItem(at: Self.oldFile, to: aside)
        AppLog.write("browser: brought over \(added.count) favourite(s), total \(items.count), groups=\(sections.count)")
    }

    @discardableResult
    private func save(sync: Bool = false) -> Bool {
        if let cannotSave {
            message = cannotSave
            return false
        }
        let data: Data
        do {
            data = try Self.encoder.encode(items)
        } catch {
            let plain = String(format: AppLanguageManager.shared.tr("Favourites couldn't be saved: %@"), error.localizedDescription)
            message = plain
            AppLog.write("browser: \(plain)")
            return false
        }
        message = nil
        let target = Self.file
        let writeBlock: () -> Error? = {
            do {
                try data.write(to: target, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                return nil
            } catch {
                return error
            }
        }
        if sync {
            if let error = ioQueue.sync(execute: writeBlock) {
                let plain = String(format: AppLanguageManager.shared.tr("Favourites couldn't be saved: %@"), error.localizedDescription)
                message = plain
                AppLog.write("browser: \(plain)")
                return false
            }
            return true
        }
        ioQueue.async { [weak self] in
            if let error = writeBlock() {
                Task { @MainActor [weak self] in
                    let plain = String(format: AppLanguageManager.shared.tr("Favourites couldn't be saved: %@"), error.localizedDescription)
                    self?.message = plain
                    AppLog.write("browser: \(plain)")
                }
            }
        }
        return true
    }

    /// One key per page for the history. Bookmarks use `ChromeBookmarkParser.importKey`, which keeps the part after #.
    static func canonical(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fast = fastCanonical(trimmed) { return fast }
        guard var components = URLComponents(string: trimmed) else { return trimmed.lowercased() }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.path == "/" { components.path = "" }
        components.fragment = nil
        return (components.string ?? trimmed).lowercased()
    }

    /// Zero-allocation canonicalizer for standard http/https ASCII URLs. Returns nil for anything
    /// unusual so `URLComponents` handles edge cases identically.
    private static func fastCanonical(_ s: String) -> String? {
        let bytes = Array(s.utf8)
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
            return nil
        }

        var end = count
        var sawHash = false
        var authEnd = -1
        var colonIndex = -1
        for i in authStart..<count {
            let b = bytes[i]
            if b <= 0x20 || b >= 0x7f { return nil }
            switch b {
            case 0x25, 0x40, 0x5b, 0x5d, 0x5c, 0x3c, 0x3e, 0x22, 0x7b, 0x7d, 0x7c, 0x5e, 0x60:
                // % @ [ ] \ < > " { } | ^ `
                return nil
            case 0x23: // '#'
                if !sawHash {
                    sawHash = true
                    end = i
                    if authEnd < 0 { authEnd = i }
                } else {
                    return nil
                }
            case 0x2f, 0x3f: // '/' or '?'
                if authEnd < 0 && !sawHash { authEnd = i }
            case 0x3a: // ':'
                if authEnd < 0 && !sawHash {
                    if colonIndex >= 0 { return nil }
                    colonIndex = i
                }
            default:
                break
            }
        }
        if authEnd < 0 { authEnd = end }
        if authEnd <= authStart { return nil }
        if colonIndex >= 0 {
            if colonIndex == authStart || colonIndex + 1 >= authEnd || (authEnd - colonIndex - 1) > 5 { return nil }
            for i in (colonIndex + 1)..<authEnd {
                if bytes[i] < 0x30 || bytes[i] > 0x39 { return nil }
            }
        }

        let dropSlash = authEnd < end && bytes[authEnd] == 0x2f && (authEnd + 1 == end || bytes[authEnd + 1] == 0x3f)
        var out = [UInt8]()
        out.reserveCapacity(dropSlash ? end - 1 : end)
        for i in 0..<end {
            if dropSlash && i == authEnd { continue }
            let b = bytes[i]
            out.append((b >= 0x41 && b <= 0x5a) ? (b | 0x20) : b)
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func host(of url: String) -> String {
        URL(string: url)?.host ?? "Saved page"
    }
}

/// The star in the toolbar: saved bookmarks, "Bookmark This Page", and Safari import.
struct BrowserFavoritesMenu: View {
    let address: String
    var title: String = ""
    /// The profile of the tab this menu belongs to.
    let profile: String
    var onPick: (Favorite) -> Void

    @State private var favorites = BrowserFavorites.shared

    private var isBookmarked: Bool {
        !address.isEmpty && favorites.has(url: address, profile: profile)
    }

    var body: some View {
        let lang = AppLanguageManager.shared
        Menu {
            if !favorites.items.isEmpty {
                BookmarkMenuItems(onPick: onPick)
                Menu(lang.tr("Remove")) {
                    ForEach(favorites.items) { favorite in
                        Button(favorite.menuTitle) { favorites.remove(favorite) }
                    }
                }
            }
            Section {
                if isBookmarked {
                    Button(lang.tr("Remove Bookmark")) { favorites.remove(url: address, profile: profile) }
                } else {
                    Button(lang.tr("Bookmark This Page")) { favorites.add(title: title, url: address, profile: profile) }
                        .disabled(address.isEmpty)
                }
                Button(lang.tr("Import Chrome Bookmarks…")) {
                    Task { await ChromeImport.importFavorites() }
                }
                Button(lang.tr("Import Safari Bookmarks…")) {
                    Task { await SafariImport.importFavorites() }
                }
            }
        } label: {
            Image(systemName: isBookmarked ? "star.fill" : "star")
                .foregroundStyle(isBookmarked ? .yellow : .primary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(isBookmarked ? "Bookmarked — click for bookmarks" : "Bookmarks")
    }
}

/// New empty tab start page: displays bookmarked sites in a calm icon grid (like Safari).
struct NewTabBookmarksView: View {
    @State private var favorites = BrowserFavorites.shared
    let onOpen: (String) -> Void
    let onOpenNewTab: (String) -> Void
    /// A bookmark was picked; true means in a new tab.
    let onPick: (Favorite, Bool) -> Void

    var body: some View {
        Group {
            if StudioMode.shared.showMissionControl {
                StudioHomeView(onOpen: onOpen, onOpenNewTab: onOpenNewTab, onPick: onPick)
            } else {
                classicBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
        .accessibilityIdentifier("frequency.newTabBookmarks")
    }

    private var classicBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Button { ImageStudioWindow.show() } label: {
                        Label("Image Studio", systemImage: "sparkles.rectangle.stack")
                    }
                    .controlSize(.small)
                    Spacer()
                }
                if favorites.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bookmark")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary)
                        let lang = AppLanguageManager.shared
                        Text(lang.tr("No bookmarks yet"))
                            .font(.app(14, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(lang.tr("Right-click any browser tab to bookmark it here."))
                            .font(.app(12))
                            .foregroundStyle(.tertiary)
                        HStack(spacing: 8) {
                            Button(lang.tr("Import Chrome Bookmarks…")) {
                                Task { await ChromeImport.importFavorites() }
                            }
                            .controlSize(.small)
                            Button(lang.tr("Import Safari Bookmarks…")) {
                                Task { await SafariImport.importFavorites() }
                            }
                            .controlSize(.small)
                        }
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                } else {
                    BookmarkSectionsView(onPick: onPick)
                }
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 44)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

extension Favorite {
    /// The title, with the profile's name when it isn't the main account.
    var menuTitle: String { BookmarkProfiles.label(profile).map { "\(title) · \($0)" } ?? title }
}

/// Every bookmark in a menu, under its group's name.
struct BookmarkMenuItems: View {
    var onPick: (Favorite) -> Void
    @State private var favorites = BrowserFavorites.shared

    var body: some View {
        ForEach(favorites.sections) { section in
            Section(section.name) {
                ForEach(section.items) { favorite in
                    Button { onPick(favorite) } label: {
                        Label(favorite.menuTitle, systemImage: "globe")
                    }
                }
            }
        }
    }
}

/// The start page's bookmarks: one panel per group, General first.
struct BookmarkSectionsView: View {
    let onPick: (Favorite, Bool) -> Void
    @State private var favorites = BrowserFavorites.shared

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 124), spacing: 10, alignment: .top)]
    private static let tints: [Color] = [.blue, .pink, .orange, .green, .purple, .teal]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(favorites.sections.enumerated()), id: \.element.id) { index, section in
                panel(section, tint: Self.tints[index % Self.tints.count])
            }
        }
    }

    private func panel(_ section: BookmarkGroups.Section, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(section.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .padding(.leading, 6)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(section.items) { favorite in
                    BookmarkTile(favorite: favorite, tint: tint,
                                 onOpen: { onPick(favorite, false) },
                                 onOpenNewTab: { onPick(favorite, true) })
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))
    }
}

/// One bookmark: the site's own icon, or a coloured letter until it loads. The whole tile is the button.
private struct BookmarkTile: View {
    let favorite: Favorite
    let tint: Color
    let onOpen: () -> Void
    let onOpenNewTab: () -> Void
    @State private var favorites = BrowserFavorites.shared
    @State private var hovering = false

    private var host: String {
        BrowserModel.faviconHost(for: favorite.url) ?? BrowserFavorites.host(of: favorite.url)
    }

    var body: some View {
        Button {
            if NSEvent.modifierFlags.contains(.command) { onOpenNewTab() } else { onOpen() }
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.regularMaterial)
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    if let image = BrowserFaviconStore.shared.image(for: host) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 30, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else {
                        StudioMonogram(text: favorite.title, host: host, size: 32)
                    }
                }
                .frame(width: 54, height: 54)

                Text(favorite.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if let profile = BookmarkProfiles.label(favorite.profile) {
                    Text(profile)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.top, 10)
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .background(hovering ? tint.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(favorite.title)\n\(favorite.url)\n⌘-click opens a new tab. Right-click to rename or move it.")
        .task(id: host) {
            if !host.isEmpty { await BrowserFaviconStore.shared.load(host: host) }
        }
        .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        let current = favorite.group ?? BookmarkGroups.general
        let names = [BookmarkGroups.general] + favorites.sections.map(\.name).filter { $0 != BookmarkGroups.general }
        let mates = favorites.sections.first { $0.name == current }?.items ?? []
        Button("Open") { onOpen() }
        Button("Open in New Tab") { onOpenNewTab() }
        Divider()
        Button("Rename…") {
            ask("Rename Bookmark", button: "Rename", value: favorite.title) { favorites.rename(favorite, to: $0) }
        }
        Menu("Move to Group") {
            ForEach(names, id: \.self) { name in
                Button { favorites.move(favorite, to: name) } label: {
                    if name == current { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
            Divider()
            Button("New Group…") {
                ask("New Group", button: "Move Here", value: "") { name in
                    if !name.isEmpty { favorites.move(favorite, to: name) }
                }
            }
        }
        Menu("Open With Profile") {
            ForEach(BookmarkProfiles.all, id: \.self) { profile in
                let name = BookmarkProfiles.name(profile) ?? profile
                Button { favorites.setProfile(favorite, profile) } label: {
                    if profile == favorite.profile { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
        }
        Button("Move Left") { favorites.nudge(favorite, by: -1) }
            .disabled(mates.first?.id == favorite.id)
        Button("Move Right") { favorites.nudge(favorite, by: 1) }
            .disabled(mates.last?.id == favorite.id)
        Divider()
        Button("Remove Bookmark", role: .destructive) { favorites.remove(favorite) }
    }

    /// A small sheet with one text field.
    private func ask(_ title: String, button: String, value: String, done: @escaping (String) -> Void) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { answer in
            if answer == .alertFirstButtonReturn {
                done(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}
