import SwiftUI

/// What Fanvue itself knows about the chat: whether the fan is online, your nickname for them,
/// whether Fanvue's own alerts for the chat are muted, and your notes. Loaded when a Fanvue chat
/// opens, kept only while it is open.
struct FanvueFanInfo: Equatable {
    var online = false
    var lastSeen: Date?
    var muted = false
    var nickname = ""
    var handle = ""
    var notes = ""
    var notesError = ""

    init() {}
    init(_ r: [String: Any]) {
        online = r["online"] as? Bool ?? false
        muted = r["muted"] as? Bool ?? false
        nickname = r["nickname"] as? String ?? ""
        handle = r["handle"] as? String ?? ""
        notes = r["notes"] as? String ?? ""
        notesError = r["notes_error"] as? String ?? ""
        if let s = r["last_seen_at"] as? String, !s.isEmpty {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            lastSeen = f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
        }
    }

    /// "Online now", "Seen 2 hours ago", or nil when Fanvue doesn't say (the fan can hide it).
    var presence: String? {
        if online { return "Online now" }
        if let lastSeen { return "Seen " + lastSeen.formatted(.relative(presentation: .named)) }
        return nil
    }
}

/// Small "online" marker + the button that opens the fan panel, in the Fanvue chat header.
struct FanvueFanButton: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    @Binding var info: FanvueFanInfo?
    @State private var showPanel = false

    var body: some View {
        HStack(spacing: 6) {
            if let p = info?.presence {
                HStack(spacing: 4) {
                    if info?.online == true { Circle().fill(.green).frame(width: 7, height: 7) }
                    Text(p).font(.app(11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .fixedSize()
            }
            Button { showPanel = true } label: {
                Label((info?.notes.isEmpty ?? true) ? "Notes" : "Notes ✓", systemImage: "note.text")
                    .font(.app(11, weight: .medium)).lineLimit(1).fixedSize()
            }
            .buttonStyle(StudioHoverPillStyle(active: showPanel, tint: Networks.color("fanvue")))
            .help("Your notes about this fan, a nickname, mute and mark unread (the same ones the Fanvue website shows)")
            .popover(isPresented: $showPanel, arrowEdge: .bottom) {
                FanvueFanPanel(chat: chat, info: $info).environment(model).snooped(8, keepsState: true)
            }
        }
    }
}

struct FanvueFanPanel: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    @Binding var info: FanvueFanInfo?
    @State private var notes = ""
    @State private var nickname = ""
    @State private var muted = false
    @State private var busy = false
    @State private var error: String?
    @State private var saved: String?
    @State private var filled = false

    private static let maxNotes = 5000
    private static let maxNickname = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(chat.title).font(.app(14, weight: .semibold)).lineLimit(1)
                if let h = info?.handle, !h.isEmpty { Text("@" + h).font(.app(12)).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                if let p = info?.presence { Text(p).font(.app(11)).foregroundStyle(info?.online == true ? .green : .secondary) }
            }
            if info == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Loading from Fanvue…").font(.app(12)).foregroundStyle(.secondary) }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Notes about this fan").font(.app(12, weight: .semibold))
                TextEditor(text: $notes)
                    .font(.app(12)).frame(height: 130)
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.secondary.opacity(0.25)))
                    .disabled(info == nil || !(info?.notesError.isEmpty ?? true))
                HStack {
                    Text("\(notes.count) of \(Self.maxNotes)").font(.app(10))
                        .foregroundStyle(notes.count > Self.maxNotes ? .red : .secondary)
                    Spacer()
                    Button("Save Notes") { saveNotes() }
                        .disabled(busy || info == nil || notes == (info?.notes ?? "") || notes.count > Self.maxNotes)
                }
            }

            Divider()
            HStack(spacing: 8) {
                Text("Nickname").font(.app(12, weight: .semibold))
                TextField("Only you see it", text: $nickname).textFieldStyle(.roundedBorder).onSubmit { saveNickname() }
                Text("\(nickname.count)/\(Self.maxNickname)").font(.app(10))
                    .foregroundStyle(nickname.count > Self.maxNickname ? .red : .secondary)
                Button("Save") { saveNickname() }
                    .disabled(busy || info == nil || nickname == (info?.nickname ?? "") || nickname.count > Self.maxNickname)
            }
            HStack(spacing: 14) {
                Toggle("Mute this chat on Fanvue", isOn: Binding(get: { muted }, set: { setMuted($0) }))
                    .toggleStyle(.switch).controlSize(.small).disabled(busy || info == nil)
                    .help("Turns Fanvue's own alerts for this chat off (website and phone). Frequency's alerts are set with right-click → Mute on the chat.")
                Spacer()
                Button("Mark Unread") {
                    model.setFlags(chat.id, ["marked_unread": true])
                    saved = "Marked unread here and on Fanvue."
                }
                .disabled(chat.markedUnread)
                .help("Keeps this chat unread here and on Fanvue until you open it again")
            }

            if let error {
                Text(error).font(.app(12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else if let ne = info?.notesError, !ne.isEmpty {
                Text(ne).font(.app(12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else if let saved {
                Text(saved).font(.app(12)).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 400)
        .onAppear { fill() }
        .onChange(of: info) { _, _ in fill() }
    }

    /// Copies what Fanvue holds into the fields once, when it arrives (never over what you are typing).
    private func fill() {
        guard let info, !filled else { return }
        filled = true
        notes = info.notes
        nickname = info.nickname
        muted = info.muted
    }

    private func run(_ what: String, _ work: @escaping () async throws -> Void) {
        busy = true; error = nil; saved = nil
        Task {
            defer { busy = false }
            do { try await work() }
            catch {
                self.error = error.localizedDescription
                AppLog.write("fanvue: \(what) failed: \(error.localizedDescription)")
            }
        }
    }

    private func saveNotes() {
        let text = notes
        run("save notes") {
            let r = try await model.core.call("fanvue.setNotes", ["chat_id": chat.id, "notes": text]) as? [String: Any]
            let stored = r?["notes"] as? String ?? ""
            info?.notes = stored
            notes = stored
            saved = stored.isEmpty ? "Notes cleared on Fanvue." : "Notes saved on Fanvue ✓"
            AppLog.write("fanvue: notes saved characters=\(stored.count)")
        }
    }

    private func saveNickname() {
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= Self.maxNickname, name != (info?.nickname ?? "") else { return }
        run("save nickname") {
            _ = try await model.core.call("fanvue.setNickname", ["chat_id": chat.id, "nickname": name])
            info?.nickname = name
            saved = name.isEmpty ? "Nickname removed." : "Nickname saved ✓"
            AppLog.write("fanvue: nickname saved cleared=\(name.isEmpty)")
        }
    }

    private func setMuted(_ on: Bool) {
        let before = muted
        muted = on
        busy = true; error = nil; saved = nil
        Task {
            defer { busy = false }
            do {
                _ = try await model.core.call("fanvue.setMuted", ["chat_id": chat.id, "muted": on])
                info?.muted = on
                saved = on ? "Muted on Fanvue." : "Unmuted on Fanvue."
                AppLog.write("fanvue: chat muted=\(on)")
            } catch {
                muted = before
                self.error = error.localizedDescription
                AppLog.write("fanvue: mute failed: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Saved replies (Fanvue "template messages")

struct FanvueTemplate: Identifiable, Hashable {
    let id: String
    let name: String
    let text: String
    let priceCents: Int
    let media: [String]
    let preview: String
    let folder: String

    init(_ r: [String: Any]) {
        id = r["uuid"] as? String ?? ""
        name = r["name"] as? String ?? ""
        text = r["text"] as? String ?? ""
        priceCents = (r["price_cents"] as? NSNumber)?.intValue ?? 0
        media = r["media"] as? [String] ?? []
        preview = r["preview"] as? String ?? ""
        folder = r["folder"] as? String ?? ""
    }

    var title: String { name.isEmpty ? (text.isEmpty ? "Untitled" : String(text.prefix(40))) : name }
    var price: String { priceCents % 100 == 0 ? "$\(priceCents / 100)" : String(format: "$%.2f", Double(priceCents) / 100) }
    /// Text only: it goes into the message box for you to edit. With media or a price it is sent as it is.
    var textOnly: Bool { media.isEmpty }
    var usable: Bool { !text.isEmpty || !media.isEmpty }
}

/// Your saved replies from Fanvue. A text-only one fills the message box (nothing is sent until you
/// press Return). One with photos, videos or a price is sent as saved, after you confirm.
struct FanvueTemplatesPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let chat: ChatRow
    @Binding var text: String
    @State private var items: [FanvueTemplate] = []
    @State private var next = ""
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?
    @State private var search = ""
    @State private var confirm: FanvueTemplate?
    @State private var sending = false

    private var shown: [FanvueTemplate] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { $0.name.lowercased().contains(q) || $0.text.lowercased().contains(q) || $0.folder.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Saved replies").font(.app(14, weight: .semibold))
                TextField("Search", text: $search).textFieldStyle(.roundedBorder)
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
            }
            .padding(12)
            Divider()
            if let error {
                Text(error).font(.app(12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12).textSelection(.enabled)
                Divider()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(shown) { t in
                        Button { pick(t) } label: { row(t) }
                            .buttonStyle(.plain).disabled(!t.usable || sending)
                        Divider()
                    }
                    if loading {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Loading from Fanvue…").font(.app(12)).foregroundStyle(.secondary) }.padding(12)
                    } else if loaded && items.isEmpty && error == nil {
                        Text("You have no saved replies on Fanvue yet. Make them on the Fanvue website (Messages → Templates); they then show here.")
                            .font(.app(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(12)
                    } else if !next.isEmpty {
                        Button("Load More") { fetch() }.padding(12)
                    }
                }
            }
        }
        .frame(width: 420, height: 440)
        .task { if !loaded { fetch() } }
        .confirmationDialog("Send this saved reply to \(chat.title)?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { t in
            Button(t.priceCents > 0 ? "Send, Locked for \(t.price)" : "Send") { send(t) }
            Button("Cancel", role: .cancel) {}
        } message: { t in
            Text(summary(t))
        }
    }

    private func row(_ t: FanvueTemplate) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(t.title).font(.app(12, weight: .semibold)).lineLimit(1)
                if !t.folder.isEmpty { Text(t.folder).font(.app(10)).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                if !t.media.isEmpty {
                    Label("\(t.media.count)", systemImage: "photo.on.rectangle").font(.app(10, weight: .semibold)).foregroundStyle(.secondary)
                }
                if t.priceCents > 0 {
                    Text(t.price).font(.app(10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1).background(Networks.color("fanvue"), in: Capsule())
                }
            }
            if !t.text.isEmpty { Text(t.text).font(.app(12)).foregroundStyle(.secondary).lineLimit(3) }
            Text(t.textOnly ? "Click: puts the text in the message box" : "Click: asks, then sends it as saved")
                .font(.app(10)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .contentShape(Rectangle())
        .snooped(9)
    }

    private func summary(_ t: FanvueTemplate) -> String {
        var parts: [String] = []
        parts.append("\(t.media.count) photo\(t.media.count == 1 ? "" : "s") or video\(t.media.count == 1 ? "" : "s")")
        if t.priceCents > 0 { parts.append("locked until they pay \(t.price)" + (t.preview.isEmpty ? "" : ", one shown free as a preview")) } else { parts.append("free to view") }
        let words = t.text.isEmpty ? "" : "\n\n“\(t.text.prefix(200))”"
        return parts.joined(separator: ", ") + "." + words
    }

    private func pick(_ t: FanvueTemplate) {
        if t.textOnly {
            text = t.text
            AppLog.write("fanvue: saved reply put in the message box")
            dismiss()
        } else {
            confirm = t
        }
    }

    private func fetch() {
        guard !loading else { return }
        loading = true; error = nil
        let cursor = next
        Task {
            defer { loading = false; loaded = true }
            do {
                let r = try await model.core.call("fanvue.templates", ["chat_id": chat.id, "cursor": cursor]) as? [String: Any]
                let list = (r?["items"] as? [[String: Any]] ?? []).map(FanvueTemplate.init).filter { !$0.id.isEmpty }
                items += list.filter { n in !items.contains { $0.id == n.id } }
                next = r?["next"] as? String ?? ""
                AppLog.write("fanvue: saved replies items=\(items.count) more=\(!next.isEmpty)")
            } catch {
                self.error = error.localizedDescription
                AppLog.write("fanvue: saved replies failed: \(error.localizedDescription)")
            }
        }
    }

    private func send(_ t: FanvueTemplate) {
        sending = true; error = nil
        var p: [String: Any] = ["chat_id": chat.id, "text": t.text, "media": t.media]
        if t.priceCents > 0 {
            p["price_cents"] = t.priceCents
            if !t.preview.isEmpty { p["preview"] = t.preview }
        }
        Task {
            defer { sending = false }
            do {
                _ = try await model.core.call("fanvue.sendMedia", p)
                model.notice = t.priceCents > 0 ? "Sent, locked for \(t.price) ✓" : "Saved reply sent ✓"
                AppLog.write("fanvue: saved reply sent media=\(t.media.count) locked=\(t.priceCents > 0)")
                dismiss()
            } catch {
                self.error = "Not sent. " + error.localizedDescription
                AppLog.write("fanvue: saved reply send failed: \(error.localizedDescription)")
            }
        }
    }
}
