import AppKit
import SwiftUI

/// One visited page. Kept on this Mac only; private-mode pages are never recorded.
struct HistoryItem: Identifiable, Hashable, Codable {
    var url: String
    var title: String
    var date: Date
    /// How many times this page was opened. Older saved lists don't have it (counted as 1).
    var visits: Int?

    var id: String { "\(url)-\(date.timeIntervalSince1970)" }
}

/// How much of the recently visited list to forget. The wording is what the person sees, so it
/// stays in plain time rather than "older than".
enum HistoryDeleteRange: String, CaseIterable, Identifiable {
    case minutes30
    case hour1
    case hours2
    case hours3
    case hours6
    case hours12
    case day1
    case days2
    case days3
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .minutes30: return "Last 30 minutes"
        case .hour1: return "Last hour"
        case .hours2: return "Last 2 hours"
        case .hours3: return "Last 3 hours"
        case .hours6: return "Last 6 hours"
        case .hours12: return "Last 12 hours"
        case .day1: return "Last day"
        case .days2: return "Last 2 days"
        case .days3: return "Last 3 days"
        case .all: return "Everything"
        }
    }

    var prompt: String {
        self == .all ? "Delete everything?" : "Delete pages from the \(title.lowercased())?"
    }

    /// nil means the whole list.
    var seconds: TimeInterval? {
        switch self {
        case .minutes30: return 30 * 60
        case .hour1: return 60 * 60
        case .hours2: return 2 * 60 * 60
        case .hours3: return 3 * 60 * 60
        case .hours6: return 6 * 60 * 60
        case .hours12: return 12 * 60 * 60
        case .day1: return 24 * 60 * 60
        case .days2: return 2 * 24 * 60 * 60
        case .days3: return 3 * 24 * 60 * 60
        case .all: return nil
        }
    }
}

/// The last 500 pages, newest first, in one small JSON file next to the other app data.
@MainActor
@Observable
final class BrowserHistory {
    /// The main profile's history (the original list and file).
    static let shared = BrowserHistory(profile: BrowserProfile.main)
    private static var others: [String: BrowserHistory] = [:]

    /// Each profile keeps its own history, like a normal browser profile.
    static func forProfile(_ profile: String) -> BrowserHistory {
        if profile == BrowserProfile.main { return shared }
        if let h = others[profile] { return h }
        let h = BrowserHistory(profile: profile)
        others[profile] = h
        return h
    }

    let profile: String

    private(set) var items: [HistoryItem] = []
    var message: String?

    @ObservationIgnored private var itemCanonicalKeys: [String] = []
    @ObservationIgnored private var canonicalToIndex: [String: Int] = [:]
    @ObservationIgnored private var cachedPrepared: BrowserSuggest.Prepared?
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "frequency.history.io", qos: .utility)
    @ObservationIgnored private var saveWorkItem: DispatchWorkItem?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var quitObserver: NSObjectProtocol?

    private static let limit = 500
    private static let saveDebounce: TimeInterval = 0.5
    @ObservationIgnored private let file: URL

    private init(profile: String) {
        self.profile = profile
        let dir = AppHome.supportURL(bundleID: AppHome.bundleID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent(profile == BrowserProfile.main ? "browser-history.json"
                                                                          : "browser-history-\(profile).json")
        load()
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSave(sync: true) }
        }
    }

    func record(url: String, title: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = BrowserFavorites.canonical(trimmed)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = name.isEmpty ? BrowserFavorites.host(of: trimmed) : name
        let now = Date()

        if let existing = canonicalToIndex[key] {
            let previous = items[existing]
            // The same page reported again within a minute (a title change, a reload) is one visit.
            var count = previous.visits ?? 1
            if now.timeIntervalSince(previous.date) > 60 { count += 1 }
            let updated = HistoryItem(url: trimmed, title: resolvedTitle, date: now, visits: max(1, count))
            if existing == 0 {
                items[0] = updated
            } else {
                items.remove(at: existing)
                itemCanonicalKeys.remove(at: existing)
                items.insert(updated, at: 0)
                itemCanonicalKeys.insert(key, at: 0)
                for idx in 0...existing { canonicalToIndex[itemCanonicalKeys[idx]] = idx }
            }
        } else {
            items.insert(HistoryItem(url: trimmed, title: resolvedTitle, date: now, visits: 1), at: 0)
            itemCanonicalKeys.insert(key, at: 0)
            if items.count > Self.limit {
                items.removeLast()
                let droppedKey = itemCanonicalKeys.removeLast()
                canonicalToIndex.removeValue(forKey: droppedKey)
            }
            for idx in 0..<itemCanonicalKeys.count { canonicalToIndex[itemCanonicalKeys[idx]] = idx }
        }

        cachedPrepared = nil
        scheduleSave()
    }

    func recent() -> [HistoryItem] { items }

    /// Address-bar suggestions for what's typed so far.
    func suggestions(for typed: String) -> BrowserSuggestions {
        guard !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
        let prepared = cachedPrepared ?? {
            let built = BrowserSuggest.prepare(visits: items.map {
                BrowserSuggest.Visit(url: $0.url, title: $0.title, date: $0.date, visits: $0.visits ?? 1)
            })
            cachedPrepared = built
            return built
        }()
        return BrowserSuggest.suggestions(for: typed, prepared: prepared)
    }

    func clear() { delete(.all) }

    /// One row in the list, removed by its own button.
    func remove(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: index)
        itemCanonicalKeys.remove(at: index)
        rebuildIndexes()
        flushSave(sync: false)
        AppLog.write("browser: history removed 1 page")
    }

    func remove(url: String) {
        let key = BrowserFavorites.canonical(url)
        guard let index = canonicalToIndex[key] else { return }
        items.remove(at: index)
        itemCanonicalKeys.remove(at: index)
        rebuildIndexes()
        flushSave(sync: false)
        AppLog.write("browser: history removed 1 page")
    }

    /// A whole slice of time, or everything. Only the saved list changes; cookies and sign-ins stay.
    func delete(_ range: HistoryDeleteRange) {
        let before = items.count
        if let seconds = range.seconds {
            let cutoff = Date().addingTimeInterval(-seconds)
            var keptItems: [HistoryItem] = []
            var keptKeys: [String] = []
            keptItems.reserveCapacity(items.count)
            keptKeys.reserveCapacity(itemCanonicalKeys.count)
            for idx in items.indices where items[idx].date < cutoff {
                keptItems.append(items[idx])
                keptKeys.append(itemCanonicalKeys[idx])
            }
            items = keptItems
            itemCanonicalKeys = keptKeys
        } else {
            items = []
            itemCanonicalKeys = []
        }
        let removed = before - items.count
        guard removed > 0 else { return }
        rebuildIndexes()
        flushSave(sync: false)
        AppLog.write("browser: history removed \(removed) page(s) — \(range.title.lowercased())")
    }

    func dismissMessage() { message = nil }

    // MARK: storage

    private func rebuildIndexes() {
        canonicalToIndex.removeAll(keepingCapacity: true)
        for (idx, key) in itemCanonicalKeys.enumerated() where canonicalToIndex[key] == nil {
            canonicalToIndex[key] = idx
        }
        cachedPrepared = nil
    }

    /// The saved file is there but couldn't be opened: nothing is saved over it.
    @ObservationIgnored private var cannotSave = false

    private func load() {
        let read = SavedList.read([HistoryItem].self, from: self.file)
        switch read.problem {
        case nil: break
        case .keptAs(let name):
            message = String(format: AppLanguageManager.shared.tr("Your history file was damaged. It is kept as “%@” and a new list was started."), name)
            AppLog.write("browser: the history file was damaged and is kept as \(name)")
        case .untouched(let why):
            cannotSave = true
            message = String(format: AppLanguageManager.shared.tr("Your history couldn't be opened, so nothing is saved over it. Restart Frequency to try again. (%@)"), why)
            AppLog.write("browser: history couldn't be opened, saving is off until a restart: \(why)")
        }
        if let decoded = read.list {
            var dedupedItems: [HistoryItem] = []
            var dedupedKeys: [String] = []
            var seen: [String: Int] = [:]
            dedupedItems.reserveCapacity(min(decoded.count, Self.limit))
            dedupedKeys.reserveCapacity(min(decoded.count, Self.limit))
            for item in decoded {
                let key = BrowserFavorites.canonical(item.url)
                guard seen[key] == nil else { continue }
                seen[key] = dedupedItems.count
                dedupedItems.append(item)
                dedupedKeys.append(key)
                if dedupedItems.count >= Self.limit { break }
            }
            items = dedupedItems
            itemCanonicalKeys = dedupedKeys
            canonicalToIndex = seen
            cachedPrepared = nil
        }
    }

    private func scheduleSave() {
        dirty = true
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushSave(sync: false) }
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDebounce, execute: work)
    }

    private func flushSave(sync: Bool) {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard dirty, !cannotSave else {
            if sync { ioQueue.sync {} }
            return
        }
        dirty = false
        let snapshot = items
        let fileURL = self.file
        let writeBlock: @Sendable () -> Void = { [weak self] in
            do {
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: fileURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                Task { @MainActor [weak self] in
                    self?.message = nil
                }
            } catch {
                let why = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.message = String(format: AppLanguageManager.shared.tr("History couldn't be saved: %@"), why)
                    AppLog.write("browser: history couldn't be saved: \(why)")
                }
            }
        }
        if sync {
            ioQueue.sync(execute: writeBlock)
        } else {
            ioQueue.async(execute: writeBlock)
        }
    }
}

/// The full list: open a page, remove one row, or forget a whole stretch of time.
struct BrowserHistoryView: View {
    @State private var app = AppModel.shared
    private var history: BrowserHistory { BrowserHistory.forProfile(app.historyProfile) }
    @State private var confirm: HistoryDeleteRange?
    var onDone: (() -> Void)? = nil
    var onPick: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Recently visited").font(.headline)
                Picker("", selection: Binding(get: { app.historyProfile }, set: { app.historyProfile = $0 })) {
                    Text("Main").tag(BrowserProfile.main)
                    Text("Profile 2").tag(BrowserProfile.profile2)
                    Text("Profile 3").tag(BrowserProfile.profile3)
                    Text("Profile 4").tag(BrowserProfile.profile4)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("Each profile keeps its own history")
                Spacer()
                if !history.items.isEmpty {
                    Menu {
                        ForEach(HistoryDeleteRange.allCases) { range in
                            Button(range.title) { confirm = range }
                        }
                    } label: {
                        Label("Delete", systemImage: "trash").font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .help("Remove pages from a stretch of time")
                }
                if let onDone {
                    Button("Done", action: onDone).keyboardShortcut(.cancelAction)
                }
            }
            .padding([.horizontal, .top], 12)

            if let note = history.message {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(note).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    Button("OK") { history.dismissMessage() }.buttonStyle(.borderless)
                }
                .padding(8)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            if history.items.isEmpty {
                Text("No pages yet.").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(history.items) { item in
                    HStack(spacing: 8) {
                        Button { onPick(item.url) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title.isEmpty ? BrowserFavorites.host(of: item.url) : item.title)
                                    .font(.app(13))
                                    .lineLimit(1)
                                Text(item.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 0)
                        Button { history.remove(id: item.id) } label: {
                            Image(systemName: "xmark").font(.caption)
                        }
                        .buttonStyle(.plain)
                        .help("Remove this page from the list")
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(confirm?.prompt ?? "Delete pages?",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Delete", role: .destructive) {
                if let confirm { history.delete(confirm) }
                self.confirm = nil
            }
        } message: {
            Text("This only removes pages from the recently visited list. Saved pages and sign-ins stay.")
        }
    }
}

/// ⌘Y opens History as a real tab. The whole tab is the list, with removing built in.
struct BrowserHistoryPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        BrowserHistoryView { url in
            model.openHistoryPage(url)
        }
    }
}
