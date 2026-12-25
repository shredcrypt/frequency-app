import SwiftUI

/// Starts a WhatsApp chat with any phone number worldwide right from the search bar.
/// Checks WhatsApp only when the user clicks the row or presses Return, never while typing.
@MainActor @Observable
final class WhatsAppSearch {
    static let shared = WhatsAppSearch()

    private(set) var loadingAccountID: Int64?
    private(set) var error: String?
    private(set) var errorQuery = ""

    var isLoading: Bool { loadingAccountID != nil }

    func reset() {
        loadingAccountID = nil
        error = nil
        errorQuery = ""
    }

    func openPhone(_ raw: String, accountID: Int64 = 0, model: AppModel) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isLoading else { return }
        loadingAccountID = accountID
        error = nil
        errorQuery = q
        Task {
            defer { if loadingAccountID == accountID { loadingAccountID = nil } }
            do {
                let r = try await model.core.call("whatsapp.openPhone", ["account_id": accountID, "phone": q]) as? [String: Any]
                let chatID = (r?["chat_id"] as? NSNumber)?.int64Value ?? 0
                let already = (r?["already"] as? Bool) ?? false
                guard chatID != 0 else {
                    throw NSError(domain: "whatsapp", code: 1, userInfo: [NSLocalizedDescriptionKey: "WhatsApp didn't open that chat. Try again."])
                }
                model.showChat(chatID, network: "whatsapp")
                AppLog.write("whatsapp search: opened chat by phone (already=\(already))")
                reset()
            } catch {
                guard errorQuery == q else { return }
                self.error = error.localizedDescription
                AppLog.write("whatsapp search failed: \(error.localizedDescription)")
            }
        }
    }
}

/// Rows at the top of chat search results when the query looks like a phone number (or wa.me link).
struct WhatsAppSearchRows: View {
    @Environment(AppModel.self) private var model
    let text: String

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let wa = WhatsAppSearch.shared
        let parsed = WhatsAppPhone.parse(query)
        let accounts = model.whatsappAccounts
        if !accounts.isEmpty && parsed != .none {
            Section {
                switch parsed {
                case .valid(let e164, _):
                    if accounts.count == 1 {
                        rowButton(e164: e164, accountID: 0, label: "Message \(e164) on WhatsApp", wa: wa)
                    } else {
                        ForEach(accounts) { acct in
                            rowButton(e164: e164, accountID: acct.id, label: "Message \(e164) on WhatsApp (\(acct.displayName))", wa: wa)
                        }
                    }
                    if let error = wa.error, wa.errorQuery == query || wa.errorQuery == e164 {
                        Text(error).font(.app(12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                case .needsCountryCode:
                    HStack(spacing: 8) {
                        NetworkBadge(network: "whatsapp", size: 16)
                        Text("Include the country code to message on WhatsApp (for example +62 812… or +1 415…).")
                            .font(.app(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                case .none:
                    EmptyView()
                }
            }
            .onChange(of: query) { _, _ in
                if let err = wa.error, !err.isEmpty { wa.reset() }
            }
        }
    }

    private func rowButton(e164: String, accountID: Int64, label: String, wa: WhatsAppSearch) -> some View {
        Button {
            wa.openPhone(e164, accountID: accountID, model: model)
        } label: {
            HStack(spacing: 8) {
                NetworkBadge(network: "whatsapp", size: 16)
                Text(label).font(.app(12, weight: .semibold)).lineLimit(2).snooped(9)
                Spacer()
                if wa.loadingAccountID == accountID {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.right.circle").foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(wa.isLoading)
        .help("Checks if this number is on WhatsApp and opens the chat. Nothing is sent until you write a message.")
    }
}
