import SwiftUI

/// SwiftUI List on macOS is backed by NSTableView with row reuse, so only visible rows exist.
struct ChatListView: View {
    @Environment(AppModel.self) private var model

    private var displayedChats: [ChatRow] {
        let studio = StudioMode.shared
        guard studio.showBlitz, studio.chatFilter != .all else { return model.chats }
        let drafts = AIDrafts.shared.drafts
        return model.chats.filter { chat in
            ChatListFilter.matches(
                filter: studio.chatFilter,
                isUnread: chat.isUnread,
                hasAIDraft: drafts[chat.id] != nil,
                lastFromMe: chat.lastFromMe,
                pinned: chat.pinned
            )
        }
    }

    var body: some View {
        @Bindable var model = model
        let studio = StudioMode.shared
        let chats = displayedChats
        VStack(spacing: 0) {
            SearchField(text: $model.searchText, placeholder: model.hasWhatsApp ? "Search chats or +number" : "Search all chats") {
                if model.hasWhatsApp, case .valid(let e164, _) = WhatsAppPhone.parse(model.searchText) {
                    WhatsAppSearch.shared.openPhone(e164, model: model)
                } else if model.hasTelegram {
                    TelegramSearch.shared.search(model.searchText, model: model)
                }
            }
                .snooped(model.searchText.isEmpty ? 0 : 9, keepsState: true)
                .padding(.horizontal, 10).padding(.vertical, 8)
            if model.isMailInboxFilter && model.searchText.isEmpty {
                MailCategoryFilterBar()
            }
            if studio.showBlitz && model.searchText.isEmpty {
                StudioChatFilterBar()
            }
            if !model.searchText.isEmpty {
                SearchResultsView()
            } else {
                List(selection: $model.selectedChatID) {
                    if model.filter == .all || model.filter == .personal {
                        InstagramUnreadRows()
                    }
                    ForEach(chats) { chat in
                        if chat.id == chats.last?.id && model.chats.count >= model.chatLimit {
                            Color.clear.frame(height: 1).onAppear { model.chatLimit += 200 }
                        }
                        Group {
                            if chat.kind == "mail_thread" { MailRowView(chat: chat, account: model.account(chat.accountID)) } else { ChatRowView(chat: chat) }
                        }
                            .tag(chat.id)
                            .contextMenu { ChatContextMenu(chat: chat) }
                    }
                }
                .listStyle(.inset)
                .overlay {
                    if chats.isEmpty {
                        let text = (!model.chats.isEmpty && studio.showBlitz && studio.chatFilter != .all)
                            ? "No \(studio.chatFilter.title.lowercased()) chats here."
                            : emptyText
                        Text(text).foregroundStyle(.secondary).font(.callout).multilineTextAlignment(.center).padding()
                    }
                }
            }
        }
        .navigationTitle(Snooper.windowTitle(model.tabsMode ? (model.selectedChat?.title ?? title) : title))
    }

    private var title: String {
        let lang = AppLanguageManager.shared
        switch model.filter {
        case .all: return lang.tr("Inbox")
        case .work: return lang.tr("Work")
        case .personal: return lang.tr("Personal")
        case .archive: return lang.tr("Archive")
        case .lowPriority: return lang.tr("Low Priority")
        case .mail: return lang.tr("All Inboxes")
        case .network(let n): return Networks.name(n)
        case .account(let id): return model.account(id)?.displayName ?? lang.tr("Account")
        case .instagram: return "Instagram"
        case .webPage(let id): return BrowserModel.shared.tabs.first { $0.id == id }?.title ?? lang.tr("Browser")
        case .youtube: return "YouTube"
        case .stream: return lang.tr("Stream")
        case .history: return lang.tr("History")
        case .imageStudio: return "Image Studio"
        case .mailbox(let id, let f):
            let name = lang.tr(MailFolder.name(f))
            return id.flatMap { model.account($0)?.remoteID }.map { "\(name) — \($0)" } ?? name
        }
    }

    private var emptyText: String {
        let lang = AppLanguageManager.shared
        if model.isMailInboxFilter {
            if model.mailAccounts.isEmpty {
                return lang.tr("No mail accounts yet.\nSettings → Mail to add your Gmail accounts.")
            }
            if model.mailCategory != .all {
                return String(format: lang.tr("No %@ emails here."), lang.tr(model.mailCategory.title))
            }
            return lang.tr("Inbox zero. 🎉")
        }
        switch model.filter {
        case .work: return lang.tr("No work chats yet.\nRight-click a chat → Move to Work, or mark a whole account as Work in Settings → Accounts.")
        case .archive: return lang.tr("Nothing archived.")
        case .lowPriority: return lang.tr("No low-priority chats.\nRight-click a chat → Low Priority to move it here (it stops counting toward your badge).")
        case .mailbox(_, let f): return String(format: lang.tr("Nothing in %@."), lang.tr(MailFolder.name(f)))
        default: return lang.tr("No chats yet.")
        }
    }
}

/// Gmail-style inbox category toggles (Primary, Promotions, Social, Updates, Forums, All).
struct MailCategoryFilterBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let lang = AppLanguageManager.shared
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(MailCategory.allCases) { category in
                    let isSelected = model.mailCategory == category
                    let label = lang.tr(category.shortTitle)
                    let fullLabel = lang.tr(category.title)
                    Button {
                        model.mailCategory = category
                        UsageTelemetry.shared.noteAction("mail_category_select", detail: category.rawValue)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: category.symbol)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(label)
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule().fill(isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                lineWidth: 0.75
                            )
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .help(String(format: lang.tr("Show %@ emails"), fullLabel))
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }
}

struct ChatRowView: View {
    let chat: ChatRow
    @State private var hovering = false

    var body: some View {
        let studioChrome = StudioMode.shared.showChrome
        HStack(alignment: .top, spacing: 10) {
            Avatar(title: chat.title, network: chat.network, size: 38, imagePath: chat.avatarPath)
                .task(id: chat.id) { if chat.avatarPath == nil { AppModel.shared.requestAvatar(chat.id) } }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(chat.title)
                        .font(.app(13, weight: chat.isUnread ? .semibold : .regular))
                        .lineLimit(1)
                        .frame(minWidth: 0, alignment: .leading)
                    if chat.space == "work" { Image(systemName: "briefcase.fill").font(.app(9)).foregroundStyle(.secondary).fixedSize() }
                    Spacer(minLength: 2)
                    if chat.pinned { Image(systemName: "pin.fill").font(.app(9)).foregroundStyle(.secondary).fixedSize() }
                    if chat.isMuted { Image(systemName: "bell.slash.fill").font(.app(9)).foregroundStyle(.secondary).fixedSize() }
                    Text(TimeFormat.short(chat.lastTS))
                        .font(.app(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(1)
                }
                HStack(alignment: .top) {
                    ChatRowPreviewText(chat: chat)
                    Spacer(minLength: 4)
                    if chat.isUnread {
                        Group {
                            if studioChrome && chat.unread == 0 {
                                Circle()
                                    .fill(chat.isMuted ? Color.gray : Color.accentColor)
                                    .frame(width: 8, height: 8)
                                    .padding(.top, 4)
                                    .padding(.trailing, 3)
                            } else {
                                Text(chat.unread > 0 ? "\(chat.unread)" : "")
                                    .font(.app(10, weight: .bold)).foregroundStyle(.white)
                                    .monospacedDigit()
                                    .padding(.horizontal, chat.unread > 9 ? 5 : (studioChrome && chat.unread > 0 ? 4 : 0))
                                    .frame(minWidth: studioChrome ? 17 : 16, minHeight: studioChrome ? 17 : 16)
                                    .background(chat.isMuted ? Color.gray : Color.accentColor, in: Capsule())
                            }
                        }
                        .opacity(studioChrome && hovering ? 0 : 1)
                    }
                }
            }
        }
        .padding(.vertical, CGFloat(4).z)
        .padding(.horizontal, studioChrome ? 5 : 0)
        .snooped(9)
        .background {
            if studioChrome {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.055) : Color.clear)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if studioChrome && hovering {
                ChatRowHoverActions(chat: chat)
                    .padding(.trailing, 4)
                    .padding(.bottom, 2)
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .onHover { over in
            guard StudioMode.shared.showChrome else {
                if hovering { hovering = false }
                return
            }
            hovering = over
        }
        .opacity(chat.lowPriority ? 0.65 : 1)
        .snoopArea()
    }
}

/// Floating quick actions shown on hover in Studio Mode without causing any row layout shift.
private struct ChatRowHoverActions: View {
    let chat: ChatRow

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if chat.isUnread {
                    Task { try? await AppModel.shared.core.call("chat.markRead", ["chat_id": chat.id]) }
                } else {
                    AppModel.shared.setFlags(chat.id, ["marked_unread": true])
                }
            } label: {
                Image(systemName: chat.isUnread ? "envelope.open" : "envelope.badge")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(chat.isUnread ? "Mark as Read" : "Mark as Unread")

            Button {
                AppModel.shared.setFlags(chat.id, ["pinned": !chat.pinned])
            } label: {
                Image(systemName: chat.pinned ? "pin.slash.fill" : "pin")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(chat.pinned ? "Unpin" : "Pin")

            Button {
                AppModel.shared.setFlags(chat.id, ["archived": !chat.archived])
            } label: {
                Image(systemName: chat.archived ? "tray.and.arrow.up" : "archivebox")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(chat.archived ? "Unarchive" : "Archive")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
    }
}

/// Isolated preview text so `model.typing` updates only invalidate this leaf view, not the whole row.
private struct ChatRowPreviewText: View {
    let chat: ChatRow

    var body: some View {
        let isTyping = AppModel.shared.typing[chat.id] != nil
        Text(isTyping ? "typing…" : previewText)
            .font(.app(12))
            .foregroundStyle(isTyping ? Color.accentColor : (chat.isUnread ? .primary : .secondary))
            .lineLimit(2)
    }

    private var previewText: String {
        if !chat.draft.isEmpty { return "Draft: " + chat.draft }
        if chat.lastFromMe { return "You: " + chat.lastPreview }
        if chat.kind == "group", !chat.lastSender.isEmpty {
            let trimmed = chat.lastSender.drop(while: { $0 == " " })
            if !trimmed.isEmpty {
                let first = trimmed.prefix(while: { $0 != " " })
                return "\(first): \(chat.lastPreview)"
            }
        }
        return chat.lastPreview
    }
}

struct ChatContextMenu: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    var body: some View {
        Button(chat.pinned ? "Unpin" : "Pin") { model.setFlags(chat.id, ["pinned": !chat.pinned]) }
        Button(chat.isUnread ? "Mark as Read" : "Mark as Unread") {
            if chat.isUnread { Task { try? await model.core.call("chat.markRead", ["chat_id": chat.id]) } }
            else { model.setFlags(chat.id, ["marked_unread": true]) }
        }
        if chat.isUnread && chat.kind != "mail_thread" {
            Button("Mark as Read Privately (they won't know)") {
                Task { try? await model.core.call("chat.markRead", ["chat_id": chat.id, "private": true]) }
            }
        }
        if chat.kind != "mail_thread" {
            Toggle("Always Read Privately", isOn: Binding(get: { PrivateReading.has(chat.id) }, set: { PrivateReading.set(chat.id, $0) }))
        }
        Button(chat.archived ? "Unarchive" : "Archive") { model.setFlags(chat.id, ["archived": !chat.archived]) }
        if chat.kind == "mail_thread" && chat.network == "gmail" {
            Divider()
            if model.inMailFolder("SPAM") {
                Button("Not Junk") { model.moveMail(chat.id, to: "inbox") }
            } else if model.inMailFolder("TRASH") {
                Button("Move to Inbox") { model.moveMail(chat.id, to: "inbox") }
            } else {
                Button("Move to Junk") { model.moveMail(chat.id, to: "spam") }
            }
            if !model.inMailFolder("TRASH") {
                Button("Move to Trash") { model.moveMail(chat.id, to: "trash") }
            }
        }
        Divider()
        Button(chat.space == "work" ? "Move to Personal" : "Move to Work") {
            model.setFlags(chat.id, ["space_override": chat.space == "work" ? "personal" : "work"])
        }
        Button(chat.lowPriority ? "Remove Low Priority" : "Low Priority") { model.setFlags(chat.id, ["low_priority": !chat.lowPriority]) }
        Menu("Mute") {
            Button("Unmute") { model.setFlags(chat.id, ["muted_until": 0]) }
            Button("For 1 hour") { model.setFlags(chat.id, ["muted_until": ms(3600)]) }
            Button("For 8 hours") { model.setFlags(chat.id, ["muted_until": ms(8 * 3600)]) }
            Button("For 1 week") { model.setFlags(chat.id, ["muted_until": ms(7 * 86400)]) }
            Button("Forever") { model.setFlags(chat.id, ["muted_until": -1]) }
        }
        Menu("Snooze") {
            Button("1 hour") { snooze(3600) }
            Button("Until tomorrow 9 AM") { snoozeUntilTomorrow() }
            Button("1 week") { snooze(7 * 86400) }
        }
    }

    private func ms(_ seconds: Double) -> Int64 { Int64((Date().timeIntervalSince1970 + seconds) * 1000) }
    private func snooze(_ seconds: Double) {
        model.setFlags(chat.id, ["snooze_until": ms(seconds)])
        scheduleUnsnoozeRefresh(after: seconds)
    }
    private func snoozeUntilTomorrow() {
        let tomorrow = ScheduleTime.next(hour: 9, minute: 0, dayOffset: 1)
        snooze(tomorrow.timeIntervalSinceNow)
    }
    /// Snoozed chats reappear by themselves when the snooze ends.
    private func scheduleUnsnoozeRefresh(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 1) { AppModel.shared.reloadChats() }
    }
}

struct SearchField: View {
    @Binding var text: String
    var placeholder: String = "Search all chats"
    /// Return in the box (WhatsApp phone lookup or searching all of Telegram).
    var onSubmit: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(AppLanguageManager.shared.tr(placeholder), text: $text).textFieldStyle(.plain)
                .onSubmit { onSubmit?() }
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
    }
}

struct SearchResultsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        List {
            if model.hasWhatsApp && WhatsAppPhone.parse(model.searchText) != .none {
                WhatsAppSearchRows(text: model.searchText)
            }
            if model.hasTelegram && model.searchText.trimmingCharacters(in: .whitespaces).count >= 2 {
                TelegramSearchRows(text: model.searchText)
            }
            ForEach(model.searchHits) { hit in
                Button {
                    model.searchText = ""
                    model.showChat(hit.chatID, network: hit.network)
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        NetworkBadge(network: hit.network, size: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(hit.chatTitle).font(.app(12, weight: .semibold)).lineLimit(1)
                                Spacer()
                                Text(TimeFormat.short(hit.ts)).font(.app(11)).foregroundStyle(.secondary)
                            }
                            Text(hit.snippet).font(.app(12)).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .contentShape(Rectangle())
                    .snooped(9)
                }
                .buttonStyle(.plain)
            }
            if model.searchHits.isEmpty && model.searchText.trimmingCharacters(in: .whitespaces).count >= 2 && !(model.hasWhatsApp && WhatsAppPhone.parse(model.searchText) != .none) {
                Text(AppLanguageManager.shared.tr("Nothing in your chats matches.")).font(.app(12)).foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset)
        .onDisappear {
            TelegramSearch.shared.reset()
            WhatsAppSearch.shared.reset()
        }
    }
}


struct MailRowView: View {
    let chat: ChatRow
    let account: Account?
    @State private var hovering = false

    var body: some View {
        let studioChrome = StudioMode.shared.showChrome
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(chat.isUnread ? Color.accentColor : .clear)
                .frame(width: studioChrome ? 8 : 7, height: studioChrome ? 8 : 7)
                .overlay {
                    if studioChrome && chat.isUnread {
                        Circle().strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 2).scaleEffect(1.35)
                    }
                }
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(chat.lastFromMe ? "Me" : (chat.lastSender.isEmpty ? "—" : chat.lastSender))
                        .font(.app(13, weight: chat.isUnread ? .semibold : .regular)).lineLimit(1)
                    if chat.space == "work" { Image(systemName: "briefcase.fill").font(.app(9)).foregroundStyle(.secondary) }
                    Spacer()
                    Text(TimeFormat.short(chat.lastTS)).font(.app(11)).foregroundStyle(.secondary)
                }
                Text(chat.title.isEmpty ? "(no subject)" : chat.title).font(.app(12, weight: chat.isUnread ? .medium : .regular)).lineLimit(1)
                Text(chat.lastPreview).font(.app(12)).foregroundStyle(.secondary).lineLimit(2)
                if let a = account {
                    Text(a.remoteID).font(.app(10)).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, studioChrome ? 4 : 3)
        .padding(.horizontal, studioChrome ? 5 : 0)
        .snooped(9)
        .background {
            if studioChrome {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.055) : Color.clear)
            }
        }
        .contentShape(Rectangle())
        .onHover { over in
            guard StudioMode.shared.showChrome else {
                if hovering { hovering = false }
                return
            }
            hovering = over
        }
    }
}


/// Instagram runs as a web page, so its chats can't be listed here — but unread counts can.
struct InstagramUnreadRows: View {
    @Environment(AppModel.self) private var model
    @State private var ig = InstagramProfiles.shared
    var body: some View {
        ForEach(ig.profiles.filter { p in
            guard (ig.unread[p.id] ?? 0) > 0 else { return false }
            if model.workMode && p.space != "work" { return false }
            switch model.filter {
            case .work: return p.space == "work"
            case .personal: return p.space != "work"
            default: return true
            }
        }) { p in
            Button { model.filter = .instagram(p.id) } label: {
                HStack(spacing: 10) {
                    Avatar(title: p.name, network: p.site, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name).font(.app(13, weight: .semibold))
                        Text("\(p.siteName) · open to read").font(.app(12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(ig.unread[p.id] ?? 0)").font(.app(10, weight: .bold)).foregroundStyle(.white)
                        .frame(minWidth: 16, minHeight: 16).padding(.horizontal, 3)
                        .background(Networks.color(p.site), in: Capsule())
                }
                .padding(.vertical, CGFloat(4).z)
                .contentShape(Rectangle())
                .snooped(9)
            }
            .buttonStyle(.plain)
        }
    }
}


/// Chats you read without sending read receipts (they never see "Read"). Mirrored to the engine.
enum PrivateReading {
    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var ids: Set<Int64> = Set(
            (UserDefaults.standard.array(forKey: "privateReading") as? [NSNumber] ?? []).map(\.int64Value)
        )
    }

    private static let store = Store()

    static func has(_ id: Int64) -> Bool {
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.ids.contains(id)
    }

    @MainActor static func set(_ id: Int64, _ on: Bool) {
        store.lock.lock()
        if on { store.ids.insert(id) } else { store.ids.remove(id) }
        let updated = store.ids.map { NSNumber(value: $0) }
        store.lock.unlock()
        UserDefaults.standard.set(updated, forKey: "privateReading")
        Task { _ = try? await AppModel.shared.core.call("chat.setPrivateReading", ["chat_id": id, "on": on]) }
    }
}
