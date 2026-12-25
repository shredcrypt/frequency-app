import SwiftUI

/// "Search all of Telegram": people, bots, groups and channels you have no chat with yet
/// (BotFather, for example). It asks Telegram only when you click the row or press Return, never
/// while you type, because Telegram limits how often an account may search.
@MainActor @Observable
final class TelegramSearch {
    static let shared = TelegramSearch()

    struct Found: Identifiable, Hashable {
        let key: String
        let title: String
        let username: String
        let kind: String
        let chatID: Int64
        var id: String { key }
        var kindLabel: String {
            switch kind { case "bot": "Bot"; case "group": "Group"; case "channel": "Channel"; default: "Person" }
        }
    }

    /// The text the results below belong to ("" = nothing searched yet).
    private(set) var searched = ""
    private(set) var results: [Found] = []
    private(set) var loading = false
    private(set) var opening: String?
    private(set) var error: String?
    private var accountID: Int64 = 0

    func reset() { searched = ""; results = []; error = nil; loading = false; opening = nil }

    func search(_ text: String, model: AppModel) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !loading else { return }
        loading = true; error = nil; results = []; searched = q
        Task {
            defer { loading = false }
            do {
                let r = try await model.core.call("telegram.search", ["query": q]) as? [String: Any]
                guard searched == q else { return }
                accountID = (r?["account_id"] as? NSNumber)?.int64Value ?? 0
                results = (r?["results"] as? [[String: Any]] ?? []).map {
                    Found(key: $0["key"] as? String ?? "", title: $0["title"] as? String ?? "",
                          username: $0["username"] as? String ?? "", kind: $0["kind"] as? String ?? "",
                          chatID: ($0["chat_id"] as? NSNumber)?.int64Value ?? 0)
                }.filter { !$0.key.isEmpty }
                AppLog.write("telegram search: results=\(results.count)")
            } catch {
                guard searched == q else { return }
                self.error = error.localizedDescription
                AppLog.write("telegram search failed: \(error.localizedDescription)")
            }
        }
    }

    /// Opens the chat for a result. Nothing is sent to the other side until you write a message.
    func open(_ f: Found, model: AppModel) {
        guard opening == nil else { return }
        opening = f.key; error = nil
        Task {
            defer { opening = nil }
            do {
                var id = f.chatID
                if id == 0 {
                    let r = try await model.core.call("telegram.openChat", ["account_id": accountID, "key": f.key]) as? [String: Any]
                    id = (r?["chat_id"] as? NSNumber)?.int64Value ?? 0
                }
                guard id != 0 else { throw NSError(domain: "telegram", code: 1, userInfo: [NSLocalizedDescriptionKey: "Telegram didn't open that chat. Search again."]) }
                model.showChat(id, network: "telegram")
                AppLog.write("telegram search: opened a chat (\(f.kind))")
                reset()
            } catch {
                self.error = error.localizedDescription
                AppLog.write("telegram search: open failed: \(error.localizedDescription)")
            }
        }
    }
}

/// The rows at the top of the chat search results, shown only when Telegram is connected.
struct TelegramSearchRows: View {
    @Environment(AppModel.self) private var model
    let text: String
    private var tg: TelegramSearch { TelegramSearch.shared }

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let tg = TelegramSearch.shared
        Section {
            Button { tg.search(query, model: model) } label: {
                HStack(spacing: 8) {
                    NetworkBadge(network: "telegram", size: 16)
                    Text("Search all of Telegram for “\(query)”").font(.app(12, weight: .semibold)).lineLimit(2).snooped(9)
                    Spacer()
                    if tg.loading { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.right.circle").foregroundStyle(.secondary) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tg.loading)
            .help("Finds people, bots, groups and channels you have no chat with yet. Asks Telegram once, when you click.")

            if let error = tg.error {
                Text(error).font(.app(12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if tg.searched == query && !tg.loading && tg.error == nil {
                if tg.results.isEmpty {
                    Text("Telegram found nothing for “\(query)”. For an exact account, type its @username.")
                        .font(.app(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(tg.results) { f in
                    Button { tg.open(f, model: model) } label: {
                        HStack(spacing: 8) {
                            Avatar(title: f.title, network: "telegram", size: 24, imagePath: nil, badge: false)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(f.title).font(.app(12, weight: .semibold)).lineLimit(1)
                                Text((f.username.isEmpty ? "" : "@\(f.username) · ") + f.kindLabel + (f.chatID != 0 ? " · already in your chats" : ""))
                                    .font(.app(11)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if tg.opening == f.key { ProgressView().controlSize(.small) }
                        }
                        .contentShape(Rectangle())
                        .snooped(9)
                    }
                    .buttonStyle(.plain)
                    .disabled(tg.opening != nil)
                    .help("Open this chat. Nothing is sent until you write a message.")
                }
            }
        }
        .onChange(of: query) { _, new in if new != tg.searched { tg.reset() } }
    }
}
