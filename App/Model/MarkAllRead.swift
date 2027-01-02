import SwiftUI

/// "Mark Everything as Read" in the right-click menu of every tab and sidebar row that has unread messages.
/// The engine marks the chats and then tells each app, one after another. Web accounts (Instagram, Fansly, WeChat)
/// are the site's own pages and are never clicked on by Frequency, so for them only the number here is cleared.
extension InboxFilter {
    /// Web pages, YouTube and the like have nothing to mark.
    var hasUnread: Bool {
        if case .instagram = self { return true }
        return isChatFilter
    }

    /// Only mail in here: reading an email is never told to the sender, so there is no private way to offer.
    @MainActor func isMail(_ model: AppModel) -> Bool {
        switch self {
        case .mail, .mailbox: return true
        case .account(let id): return ["gmail", "imap"].contains(model.account(id)?.network ?? "")
        default: return false
        }
    }
}

extension AppModel {
    /// Everything in this tab. `privately`: the apps aren't told, so nobody sees "read".
    func markAllRead(_ filter: InboxFilter, privately: Bool = false, via: String) {
        if case .instagram(let id) = filter {
            let n = InstagramProfiles.shared.clearUnread([id])
            finishedMarking(chats: 0, web: n, kind: filter.telemetryKind, via: via)
            return
        }
        // The chat lists of these three also show a row for every web account with something unread.
        let web: [UUID]
        switch filter {
        case .all: web = InstagramProfiles.shared.profiles.filter { !workMode || $0.space == "work" }.map(\.id)
        case .work: web = InstagramProfiles.shared.profiles.filter { $0.space == "work" }.map(\.id)
        case .personal: web = workMode ? [] : InstagramProfiles.shared.profiles.filter { $0.space != "work" }.map(\.id)
        default: web = []
        }
        mark(web: web, privately: privately, kind: filter.telemetryKind, via: via) { $0.unreadChatIDs(in: filter) }
    }

    /// Every tab at once, mail too. With Work Mode on, only what is work.
    func markEveryAppRead(via: String) {
        let workOnly = workMode
        let web = InstagramProfiles.shared.profiles.filter { !workOnly || $0.space == "work" }.map(\.id)
        mark(web: web, privately: false, kind: "every_app", via: via) { $0.unreadChatIDsEverywhere(workOnly: workOnly) }
    }

    private func mark(web: [UUID], privately: Bool, kind: String, via: String, _ find: @escaping @Sendable (Database) -> [Int64]) {
        let cleared = InstagramProfiles.shared.clearUnread(web)
        guard let db else { return finishedMarking(chats: 0, web: cleared, kind: kind, via: via) }
        Task {
            let ids = await db.read { find($0) }
            guard !ids.isEmpty else { return finishedMarking(chats: 0, web: cleared, kind: kind, via: via) }
            do {
                let r = try await core.call("chats.markAllRead", ["chat_ids": ids.map { NSNumber(value: $0) }, "private": privately]) as? [String: Any]
                finishedMarking(chats: (r?["marked"] as? NSNumber)?.intValue ?? 0, web: cleared, kind: kind, via: via)
            } catch {
                AppLog.write("mark all read: \(kind) failed chats=\(ids.count): \(error.localizedDescription)")
                notice = "Couldn't mark everything as read: \(error.localizedDescription)"
            }
        }
    }

    private func finishedMarking(chats: Int, web: Int, kind: String, via: String) {
        AppLog.write("mark all read: \(kind) chats=\(chats) web accounts=\(web)")
        UsageTelemetry.shared.noteAction("mark_all_read", detail: kind, extra: ["via": via])
        // The numbers going away is the answer. Without any, the click still has to say something.
        if chats == 0, web == 0 { notice = AppLanguageManager.shared.tr("Nothing is unread here.") }
    }
}

/// The menu items, the same everywhere.
struct MarkAllReadItems: View {
    @Environment(AppModel.self) private var model
    let filter: InboxFilter
    let via: String
    var everyApp = false

    var body: some View {
        if case .instagram = filter {
            Button("Mark Everything as Read (only in Frequency)") { model.markAllRead(filter, via: via) }
        } else if filter.hasUnread {
            Button("Mark Everything as Read") { model.markAllRead(filter, via: via) }
            if !filter.isMail(model) {
                Button("Mark Everything as Read Privately (they won't know)") { model.markAllRead(filter, privately: true, via: via) }
            }
        }
        if everyApp { Button("Mark Every App as Read") { model.markEveryAppRead(via: via) } }
    }
}

extension View {
    /// For sidebar rows that have no other right-click menu.
    func markAllReadMenu(_ filter: InboxFilter) -> some View {
        contextMenu { MarkAllReadItems(filter: filter, via: "sidebar_menu", everyApp: true) }
    }
}
