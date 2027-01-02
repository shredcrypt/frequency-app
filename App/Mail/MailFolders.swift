import SwiftUI

/// Apple Mail–style folders: each one opens to show your accounts.
enum MailFolder {
    /// (Gmail label, name shown, SF Symbol). "INBOX" uses the existing inbox views.
    static let all: [(id: String, name: String, symbol: String)] = [
        ("INBOX", "Inbox", "tray"),
        ("DRAFT", "Drafts", "doc"),
        ("SENT", "Sent", "paperplane"),
        ("SPAM", "Junk", "xmark.bin"),
        ("TRASH", "Trash", "trash"),
        ("ARCHIVE", "Archive", "archivebox"),
    ]
    static func name(_ id: String) -> String { all.first { $0.id == id }?.name ?? id.capitalized }

    static func filter(_ folder: String, account: Int64?) -> InboxFilter {
        if folder == "INBOX" { return account.map { .account($0) } ?? .mail }
        return .mailbox(account, folder)
    }
}

extension AppModel {
    /// Opening a folder asks Gmail for its newest threads (folders cost nothing until opened).
    /// At most once a minute per folder, so clicking around doesn't keep asking.
    func loadMailFolder(_ account: Int64?, _ folder: String) {
        guard folder != "ARCHIVE" else { return } // archived mail is already synced
        let ids = account.map { [$0] } ?? mailAccounts.filter { $0.network == "gmail" }.map(\.id)
        for id in ids {
            let key = "\(id)/\(folder)"
            if let t = MailFolderLoads.last[key], Date().timeIntervalSince(t) < 60 { continue }
            MailFolderLoads.last[key] = Date()
            Task {
                do {
                    _ = try await core.call("mail.loadFolder", ["account_id": id, "folder": folder])
                    reloadChats()
                } catch {
                    MailFolderLoads.last[key] = nil
                    let who = self.account(id)?.remoteID ?? "this account"
                    notice = "Couldn't load \(MailFolder.name(folder)) for \(who): \(error.localizedDescription)"
                    AppLog.write("mail folder \(folder) account \(id): \(error.localizedDescription)")
                }
            }
        }
    }
}

extension AppModel {
    func inMailFolder(_ f: String) -> Bool { if case .mailbox(_, let x) = filter { return x == f }; return false }

    /// Not Junk / Move to Junk / Move to Trash (Gmail). The email leaves this list once Gmail agrees.
    func moveMail(_ chatID: Int64, to: String) {
        Task {
            do {
                _ = try await core.call("mail.move", ["chat_id": chatID, "to": to])
                if selectedChatID == chatID { selectedChatID = nil }
                reloadChats()
            } catch {
                let what = ["inbox": "move it to the inbox", "spam": "move it to Junk", "trash": "move it to Trash"][to] ?? "move it"
                notice = "Couldn't \(what): \(error.localizedDescription)"
                AppLog.write("mail move \(to) chat \(chatID): \(error.localizedDescription)")
            }
        }
    }
}

@MainActor private enum MailFolderLoads { static var last: [String: Date] = [:] }

/// One folder row with a disclosure arrow; open, it lists each account under it.
struct MailFolderGroup<AccountRow: View>: View {
    @Environment(AppModel.self) private var model
    let folder: (id: String, name: String, symbol: String)
    let accounts: [Account]
    @Binding var openRaw: String
    @ViewBuilder let accountRow: (Account, InboxFilter) -> AccountRow

    private var isOpen: Bool { openRaw.split(separator: ",").contains { $0 == folder.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Button {
                    var set = openRaw.split(separator: ",").map(String.init)
                    if isOpen { set.removeAll { $0 == folder.id } } else { set.append(folder.id) }
                    withAnimation(.easeOut(duration: 0.15)) { openRaw = set.joined(separator: ",") }
                } label: {
                    Image(systemName: "chevron.right").font(.app(9, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 14, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(isOpen ? "Hide accounts" : "Show each account")
                .accessibilityLabel(isOpen ? "Hide \(folder.name) accounts" : "Show \(folder.name) accounts")
                SidebarRow(filter: MailFolder.filter(folder.id, account: nil), title: folder.id == "INBOX" ? "All Inboxes" : folder.name,
                           symbol: folder.symbol, count: folder.id == "INBOX" ? model.mailUnread : nil)
                    .markAllReadMenu(MailFolder.filter(folder.id, account: nil))
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if isOpen {
                ForEach(accounts) { a in
                    accountRow(a, MailFolder.filter(folder.id, account: a.id)).padding(.leading, 14)
                        .markAllReadMenu(MailFolder.filter(folder.id, account: a.id))
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}
