import SwiftUI

/// A Gmail/IMAP conversation: one scrollable thread, newest message open at the top. Older
/// messages are compact rows that open in place, so reading one never hides another.
struct MailThreadView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    var overrideMessages: [MessageRow]? = nil
    @State private var overrideInfos: [Int64: MailInfo] = [:]

    var body: some View {
        let messages = overrideMessages ?? model.messages
        let infos = overrideMessages == nil ? model.mailInfos : overrideInfos
        MailThreadContent(
            chat: chat,
            messages: messages,
            infos: infos,
            bodyLoader: { try await model.core.call("mail.body", ["message_id": $0]) }
        )
        .task(id: overrideMessages?.map(\.id)) {
            guard let overrideMessages, let db = model.db else { return }
            let ids = overrideMessages.map(\.id)
            guard !ids.isEmpty else {
                if !overrideInfos.isEmpty { overrideInfos = [:] }
                return
            }
            let loaded = await db.read { $0.mailInfo(messageIDs: ids) }
            if !Task.isCancelled && overrideInfos != loaded {
                overrideInfos = loaded
            }
        }
    }
}

/// The conversation itself. The data is passed in so the test app can show a pretend thread;
/// the real app always hands it the database and the mail engine.
struct MailThreadContent: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    let messages: [MessageRow]
    let infos: [Int64: MailInfo]
    var bodyLoader: (Int64) async throws -> Any? = { _ in nil }

    @State private var expanded: Set<Int64> = []

    var body: some View {
        let newest = messages.max { $0.ts < $1.ts }?.id
        let ordered = messages.sorted { $0.ts > $1.ts }
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(chat.title.isEmpty ? "(no subject)" : chat.title)
                    .font(.title2.weight(.semibold)).textSelection(.enabled)
                Spacer()
                if let acct = model.account(chat.accountID) {
                    Text(acct.remoteID).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 8)
            .snooped(8)
            Divider()

            ScrollView {
                let studioChrome = StudioMode.shared.showChrome
                // A plain stack, not a lazy one: opened emails grow after they load, and a lazy
                // stack can keep the old, shorter height — which leaves the rest of the thread
                // below the bottom edge with no way to scroll to it.
                VStack(spacing: studioChrome ? 12 : 0) {
                    ForEach(ordered) { m in
                        let block = MailMessageBlock(
                            message: m,
                            info: infos[m.id],
                            chat: chat,
                            bodyLoader: bodyLoader,
                            expanded: Binding(
                                get: { expanded.contains(m.id) },
                                set: { open in
                                    if open { expanded.insert(m.id) } else { expanded.remove(m.id) }
                                }
                            )
                        )
                        .snooped(10, keepsState: true)
                        if studioChrome {
                            let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                            block
                                .background(Color(nsColor: .controlBackgroundColor).opacity(0.68), in: cardShape)
                                .clipShape(cardShape)
                                .overlay(cardShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
                                .shadow(color: .black.opacity(0.05), radius: 4, y: 1.5)
                                .id(m.id)
                        } else {
                            block
                                .id(m.id)
                            Divider()
                        }
                    }
                }
                .padding(studioChrome ? 12 : 0)
            }
        }
        .navigationTitle(Snooper.windowTitle(chat.title))
        .onAppear {
            // Newest open, every other message closed but one click away.
            if expanded.isEmpty, let newest { expanded.insert(newest) }
        }
        .onChange(of: newest) { _, id in
            if let id { expanded.insert(id) }
        }
        .onChange(of: chat.id) { _, _ in
            expanded = newest.map { [$0] } ?? []
        }
    }
}

/// One message in the thread. Collapsed it is a compact row; expanded it shows the full body,
/// attachments and its own reply bar. Several can be open at once.
private struct MailMessageBlock: View {
    let message: MessageRow
    let info: MailInfo?
    let chat: ChatRow
    let bodyLoader: (Int64) async throws -> Any?
    @Binding var expanded: Bool

    @Environment(AppModel.self) private var model
    @State private var body_: MailBodyData?
    @State private var loading = false
    @State private var loadError: String?
    @State private var allowRemote = false
    @State private var showHTML = true
    @State private var htmlHeight: CGFloat = 0
    @State private var htmlFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if expanded {
                MailHeader(message: message, info: info, chat: chat,
                           onCollapse: { expanded = false })
                .padding(.horizontal, 18).padding(.vertical, 10)
                .contentShape(Rectangle())
                .contextMenu { Button("Copy Email") { copyEmail() } }
                Divider()
                content
                if let b = body_ {
                    let nonInline = b.attachments.filter { !$0.inline }
                    if !nonInline.isEmpty {
                        AttachmentStrip(messageID: message.id, attachments: nonInline)
                    }
                }
                if let loadError {
                    Text(loadError).font(.caption).foregroundStyle(.orange)
                        .padding(.horizontal, 18).padding(.bottom, 6)
                }
                Divider()
                MailActionBar(chat: chat, message: message, info: info,
                              showHTML: $showHTML, hasHTML: !(body_?.html.isEmpty ?? true), onCopy: copyEmail)
            } else {
                CollapsedMailRow(message: message, info: info)
                    .contentShape(Rectangle())
                    .onTapGesture { expanded = true }
                    .contextMenu { Button("Copy Email") { copyEmail() } }
            }
        }
        .task(id: expanded) {
            guard expanded, body_ == nil, !loading else { return }
            allowRemote = MailTrust.isTrusted(info?.from)
            await loadBody()
        }
    }

    @ViewBuilder private var content: some View {
        if loading && body_ == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 80)
        } else if let b = body_ {
            if !b.html.isEmpty && showHTML && !htmlFailed {
                VStack(spacing: 0) {
                    if !allowRemote {
                        RemoteContentBar {
                            allowRemote = true
                            MailTrust.remember(info?.from)
                        }
                    }
                    // The whole conversation scrolls, so the email gets exactly the room its own
                    // page needs — no empty strip, no trapped inner scroller.
                    MailHTMLView(html: b.html, allowRemote: allowRemote, contentHeight: $htmlHeight,
                                 onFailure: { reason in
                                     htmlFailed = true
                                     loadError = "The formatted version of this email didn't load, so it's shown as plain text."
                                     AppLog.write("mail: message \(message.id) shown as plain text — \(reason)")
                                 })
                        .frame(height: MailBodySizing.height(measured: htmlHeight))
                }
            } else {
                plainBody(b.text.isEmpty ? message.body : b.text)
            }
        } else {
            plainBody(message.body)
        }
    }

    private func plainBody(_ text: String) -> some View {
        Text(LinkifiedText.make(text))
            .font(.app(13)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .environment(\.openURL, OpenURLAction { url in
                MailRenderer.confirmOpen(url); return .handled
            })
    }

    /// The whole email as plain words: what you read, without the sender's layout and its tracking pictures.
    private func copyEmail() {
        Task {
            var b = body_
            if b == nil {
                do { b = MailBodyData(try await bodyLoader(message.id)) } catch {
                    AppLog.write("copy: message=\(message.id) kind=email failed: \(error.localizedDescription)")
                    model.notice = "Couldn't copy this email: \(error.localizedDescription). Your clipboard is as it was."
                    return
                }
            }
            let text = await b?.copyable() ?? ""
            MessageCopy.shared.copy(text: text.isEmpty ? message.body : text, of: message.id, kind: "email")
        }
    }

    private func loadBody() async {
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let res = try await bodyLoader(message.id)
            body_ = MailBodyData(res)
        } catch {
            loadError = error.localizedDescription
            AppLog.write("mail: couldn't load the body of message \(message.id) — \(error.localizedDescription)")
        }
    }
}

enum MailTrust {
    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var trusted: Set<String> = Set(
            UserDefaults.standard.stringArray(forKey: "mail.trustedSenders") ?? []
        )
    }

    private static let store = Store()

    static func senderKey(_ from: String?) -> String? {
        guard let from, let at = from.lastIndex(of: "@") else { return nil }
        return from[at...].trimmingCharacters(in: CharacterSet(charactersIn: ">")).lowercased()
            + "|" + from.lowercased()
    }

    static func isTrusted(_ from: String?) -> Bool {
        guard let k = senderKey(from) else { return false }
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.trusted.contains(k)
    }

    static func remember(_ from: String?) {
        guard let k = senderKey(from) else { return }
        store.lock.lock()
        let inserted = store.trusted.insert(k).inserted
        let updated = inserted ? Array(store.trusted) : nil
        store.lock.unlock()
        if let updated {
            UserDefaults.standard.set(updated, forKey: "mail.trustedSenders")
        }
    }
}

struct MailBodyData {
    var text = ""
    var html = ""
    var attachments: [Att] = []
    struct Att: Hashable { let name, mime, ref: String; let size: Int64; let inline: Bool }

    /// The words of the email. Many senders write only a web page, so then the words are taken out of that.
    func copyable() async -> String {
        let plain = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !plain.isEmpty || html.isEmpty { return plain }
        let html = html
        return await Task.detached(priority: .userInitiated) {
            AgentMailText.stripHTML(html, maxScanScalars: 8_000_000, maxOutChars: 1_000_000).trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    init(_ any: Any?) {
        guard let d = any as? [String: Any] else { return }
        text = d["text"] as? String ?? ""
        html = d["html"] as? String ?? ""
        attachments = (d["attachments"] as? [[String: Any]] ?? []).map {
            Att(name: $0["name"] as? String ?? "", mime: $0["mime"] as? String ?? "", ref: $0["ref"] as? String ?? "",
                size: ($0["size"] as? NSNumber)?.int64Value ?? 0, inline: $0["inline"] as? Bool ?? false)
        }
    }
}

struct CollapsedMailRow: View {
    let message: MessageRow
    let info: MailInfo?
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.down").font(.app(9)).foregroundStyle(.tertiary)
            Text(message.isFromMe ? "Me" : message.senderName)
                .font(.app(12, weight: .semibold)).frame(width: 150, alignment: .leading).lineLimit(1)
            Text(message.body).font(.app(12)).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if message.status == "queued" { QueuedClock(until: message.queuedUntil) }
            if message.status == "bounced" || message.status == "failed" {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                    .help("This email didn't arrive")
            }
            Text(TimeFormat.short(message.ts)).font(.app(11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18).frame(height: 44)
    }
}

struct MailHeader: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let info: MailInfo?
    let chat: ChatRow
    var onCollapse: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Avatar(title: message.isFromMe ? "Me" : message.senderName, network: chat.network, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(info?.from ?? message.senderName)
                        .font(.app(13, weight: .semibold)).textSelection(.enabled)
                    if let to = info?.to, !to.isEmpty {
                        Text("To: " + to.joined(separator: ", ") + ((info?.cc.isEmpty ?? true) ? "" : "  Cc: " + info!.cc.joined(separator: ", ")))
                            .font(.app(11)).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 6) {
                        if info?.labels.contains("DRAFT") == true {
                            Text("Draft").font(.app(11, weight: .semibold)).foregroundStyle(.red)
                        }
                        Text(TimeFormat.short(message.ts) + " " + TimeFormat.time(message.ts))
                            .font(.app(11)).foregroundStyle(.secondary)
                    }
                    if message.status == "queued" {
                        HStack(spacing: 6) {
                            QueuedClock(until: message.queuedUntil)
                            Button("Undo") { model.cancelQueued(message.id) }.controlSize(.small)
                            Button("Send Now") { model.sendNow(message.id) }.controlSize(.small)
                        }
                    } else if message.status == "failed" {
                        Label("Not sent: \(message.error)", systemImage: "exclamationmark.circle.fill")
                            .font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let onCollapse {
                    Button(action: onCollapse) {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .help("Hide this message")
                }
            }
            if message.status == "bounced" { BounceCard(message: message, info: info, chat: chat) }
        }
    }
}

/// Gmail (or the mail server) sent your email back. Says why in the server's own words, who it was
/// sent to, and one way forward.
struct BounceCard: View {
    @Environment(AppModel.self) private var model
    let message: MessageRow
    let info: MailInfo?
    let chat: ChatRow
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("This email didn't arrive", systemImage: "exclamationmark.circle.fill")
                .font(.app(13, weight: .semibold)).foregroundStyle(.red)
            Text(message.error.isEmpty ? "The mail server sent it back." : message.error)
                .font(.app(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let to = info?.to, !to.isEmpty {
                Text("Sent to: " + to.joined(separator: ", "))
                    .font(.app(12)).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Fix the Address and Send Again") {
                model.composeBounce(chat: chat, message: message, info: info)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
    }
}

/// The tiny clock: shown on messages that are "sent" on your side but waiting (undo window,
/// send-later time or rate limit). Hover shows the countdown.
struct QueuedClock: View {
    let until: Int64
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, Double(until) / 1000 - ctx.date.timeIntervalSince1970)
            HStack(spacing: 2) {
                Image(systemName: "clock").font(.app(9))
                if left > 0 && left < 3600 {
                    Text(left < 60 ? "\(Int(left.rounded(.up)))s" : "\(Int((left / 60).rounded(.up)))m")
                        .font(.app(9)).monospacedDigit()
                }
            }
            .foregroundStyle(.secondary)
            .help(left > 0 ? "Goes out in \(Int(left.rounded(.up))) s" : "Sending…")
        }
    }
}

struct RemoteContentBar: View {
    let allow: () -> Void
    var body: some View {
        HStack {
            Image(systemName: "eye.slash").foregroundStyle(.secondary)
            Text("Remote images are blocked so senders can't track when you read this.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Load Images", action: allow).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(.quaternary.opacity(0.4))
    }
}

struct AttachmentStrip: View {
    @Environment(AppModel.self) private var model
    let messageID: Int64
    let attachments: [MailBodyData.Att]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(attachments, id: \.self) { a in
                    Button {
                        Task {
                            do { NSWorkspace.shared.open(try await file(a)) } catch {
                                AppLog.write("mail: attachment of message \(messageID) didn't open — \(error.localizedDescription)")
                                model.notice = "Couldn't open this attachment: \(error.localizedDescription)"
                            }
                        }
                    } label: {
                        Label("\(a.name.isEmpty ? "Attachment" : a.name)  \(ByteCountFormatter.string(fromByteCount: a.size, countStyle: .file))", systemImage: "paperclip")
                            .font(.app(12)).padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                    .contextMenu {
                        Button("Copy File") { MessageCopy.shared.copyFiles(of: messageID, kind: a.mime) { [try await file(a)] } }
                    }
                }
            }.padding(.horizontal, 18).padding(.vertical, 8)
        }
    }

    /// The attachment on this Mac, downloaded first if needed.
    private func file(_ a: MailBodyData.Att) async throws -> URL {
        let r = try await model.core.call("mail.attachment", ["message_id": messageID, "ref": a.ref, "name": a.name]) as? [String: Any]
        guard let p = r?["path"] as? String, !p.isEmpty else { throw MessageCopy.Problem("the app didn't get a file back") }
        return URL(fileURLWithPath: p)
    }
}

struct MailActionBar: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    let message: MessageRow
    let info: MailInfo?
    @Binding var showHTML: Bool
    let hasHTML: Bool
    let onCopy: () -> Void
    var body: some View {
        HStack {
            Button { model.compose(.reply(chat: chat, message: message, info: info, all: false)) } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .keyboardShortcut("r", modifiers: .command)
            Button { model.compose(.reply(chat: chat, message: message, info: info, all: true)) } label: {
                Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Button { model.compose(.forward(chat: chat, message: message, info: info)) } label: {
                Label("Forward", systemImage: "arrowshape.turn.up.right")
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            Button(action: onCopy) {
                if let now = MessageCopy.shared.shown, now.message == message.id, now.phase == .done {
                    Label("Copied", systemImage: "checkmark")
                } else {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            .help("Copy the whole email as text")
            Spacer()
            if hasHTML {
                Toggle("Plain text", isOn: Binding(get: { !showHTML }, set: { showHTML = !$0 }))
                    .toggleStyle(.checkbox).controlSize(.small)
            }
        }
        .padding(10)
    }
}

/// Plain-text bodies with clickable links (which still go through the confirm-before-open step).
enum LinkifiedText {
    private final class CacheEntry: NSObject {
        let attributed: AttributedString
        init(_ attributed: AttributedString) { self.attributed = attributed }
    }

    private final class DetectorCache: @unchecked Sendable {
        let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let cache: NSCache<NSString, CacheEntry> = {
            let c = NSCache<NSString, CacheEntry>()
            c.countLimit = 256
            c.totalCostLimit = 512 * 1024
            return c
        }()
    }

    private static let shared = DetectorCache()

    /// O(N) zero-allocation UTF-8 fast-path: skips NSDataDetector for plain text without `:(non-space)` or `(non-space).(alnum/UTF8)`.
    private static func mightContainLink(_ s: String) -> Bool {
        var prev: UInt8 = 0
        var sawColon = false
        var sawDot = false
        for b in s.utf8 {
            if sawColon {
                if b > 0x20 { return true }
                sawColon = false
            }
            if sawDot {
                let isAlnumOrUTF8 = (b >= 0x30 && b <= 0x39)
                    || (b >= 0x41 && b <= 0x5A)
                    || (b >= 0x61 && b <= 0x7A)
                    || b >= 0x80
                if isAlnumOrUTF8 { return true }
                sawDot = false
            }
            if b == 0x3A { // ':'
                let isSchemeChar = (prev >= 0x41 && prev <= 0x5A)
                    || (prev >= 0x61 && prev <= 0x7A)
                    || prev == 0x3A
                if isSchemeChar { sawColon = true }
            } else if b == 0x2E, prev > 0x20 { // '.' after non-space
                sawDot = true
            }
            prev = b
        }
        return false
    }

    static func make(_ s: String) -> AttributedString {
        guard !s.isEmpty, mightContainLink(s) else { return AttributedString(s) }
        let byteCount = s.utf8.count
        let key = s as NSString
        if byteCount <= 8192, let cached = shared.cache.object(forKey: key) {
            return cached.attributed
        }
        var a = AttributedString(s)
        if let det = shared.linkDetector {
            for m in det.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                guard let r = Range(m.range, in: s), let ar = Range(r, in: a), let url = m.url else { continue }
                a[ar].link = url
            }
        }
        if byteCount <= 8192 {
            shared.cache.setObject(CacheEntry(a), forKey: key, cost: byteCount)
        }
        return a
    }
}
