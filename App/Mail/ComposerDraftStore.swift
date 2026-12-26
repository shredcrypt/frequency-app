import Foundation

/// One unsent email kept for later. Plain data, so it survives quitting Frequency and can be
/// checked without opening the app.
struct SavedDraft: Codable, Equatable {
    var key: String
    var accountID: Int64
    var chatID: Int64 = 0
    var from: String = ""
    var to: String = ""
    var cc: String = ""
    var bcc: String = ""
    var subject: String = ""
    var inReplyTo: Int64 = 0
    var forward: Bool = false
    var body: String = ""
    var files: [String] = []
    var updatedAt: Double = 0

    /// A draft with nothing in it should not ask "Save or discard?" when it is closed.
    var isEmpty: Bool {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty
            && to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && cc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && bcc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && files.isEmpty
    }
}

/// Unsent emails, remembered by a stable key: "new" for a fresh message, "reply:<chat>:<message>"
/// for a reply, and so on. Closing a composer with something in it keeps the draft here; opening
/// the same reply again brings the text back.
@MainActor
final class ComposerDraftStore {
    static let shared = ComposerDraftStore()

    private(set) var drafts: [String: SavedDraft] = [:]
    private let url: URL
    /// The saved file is there but couldn't be opened: nothing is saved over it. New drafts stay until Frequency closes.
    private var cannotSave = false

    /// `url` is injectable so a test can use a temporary file and never touch the real library.
    init(url: URL? = nil) {
        self.url = url ?? Self.defaultURL()
        load()
    }

    static func defaultURL() -> URL {
        AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("composer-drafts.json")
    }

    func draft(for key: String) -> SavedDraft? { drafts[key] }

    func save(_ draft: SavedDraft) {
        guard !draft.key.isEmpty else { return }
        var copy = draft
        copy.updatedAt = Date().timeIntervalSince1970
        drafts[draft.key] = copy
        persist()
    }

    func remove(_ key: String) {
        guard drafts.removeValue(forKey: key) != nil else { return }
        persist()
    }

    /// Kept for the lifetime of the app even if the file cannot be written: a draft is never
    /// silently thrown away because the disk was busy.
    func persist() {
        guard !cannotSave else { return AppLog.write("mail: draft not saved, the drafts file couldn't be opened") }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Array(drafts.values))
            try data.write(to: url, options: .atomic)
        } catch {
            AppLog.write("mail: couldn't save drafts — \(error.localizedDescription)")
        }
    }

    private func load() {
        let read = SavedList.read([SavedDraft].self, from: url)
        drafts = Dictionary((read.list ?? []).map { ($0.key, $0) }, uniquingKeysWith: { a, b in
            a.updatedAt >= b.updatedAt ? a : b
        })
        switch read.problem {
        case nil: break
        case .keptAs(let name):
            AppLog.write("mail: the saved drafts file was damaged and is kept as \(name)")
        case .untouched(let why):
            cannotSave = true
            AppLog.write("mail: saved drafts couldn't be opened, so nothing is saved over them until a restart: \(why)")
        }
    }
}
