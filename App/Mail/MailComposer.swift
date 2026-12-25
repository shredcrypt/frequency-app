import AppKit
import SwiftUI

enum ComposeIntent {
    case new(accountID: Int64?)
    case reply(chat: ChatRow, message: MessageRow, info: MailInfo?, all: Bool)
    case forward(chat: ChatRow, message: MessageRow, info: MailInfo?)
}

struct ComposerDraft: Identifiable {
    let id = UUID()
    /// Stable key for the saved-draft cache: "new", "reply:<chat>:<message>", "forward:<chat>:<message>".
    var key = "new"
    var accountID: Int64
    var chatID: Int64 = 0
    var from = ""
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var inReplyTo: Int64 = 0
    var forward = false
    var initialText = ""
    var replyHeaderCandidates: [String] = []
    var isReplyAll = false
}

/// The live state of one composer window. It is a class so the window controller can read the
/// current text when the window is closed, and so a saved draft can be brought back exactly.
@MainActor
@Observable
final class ComposerSession: Identifiable {
    let id = UUID()
    let key: String
    var accountID: Int64
    var chatID: Int64
    var from: String
    var to: String
    var cc: String
    var bcc: String
    var subject: String
    var inReplyTo: Int64
    var forward: Bool
    var body: String
    var files: [URL]
    /// The initial body handed to `RichTextEditor` once on creation (non-observed so typing never invalidates `MailComposerView`).
    let editorInitialBody: String
    /// The signature the composer started with, so an untouched signature does not count as typing.
    let initialBody: String
    /// Header addresses (`To`/`Cc`, or `From` for sent messages) used to auto-match a reply alias.
    let replyHeaderCandidates: [String]
    let isReplyAll: Bool
    let initialCC: String
    var userChangedFrom = false

    init(draft: ComposerDraft, body: String, files: [URL] = []) {
        key = draft.key
        accountID = draft.accountID
        chatID = draft.chatID
        from = draft.from
        to = draft.to
        cc = draft.cc
        bcc = draft.bcc
        subject = draft.subject
        inReplyTo = draft.inReplyTo
        forward = draft.forward
        self.body = body
        self.files = files
        editorInitialBody = body
        initialBody = body
        replyHeaderCandidates = draft.replyHeaderCandidates
        isReplyAll = draft.isReplyAll
        initialCC = draft.cc
    }

    init(saved: SavedDraft) {
        key = saved.key
        accountID = saved.accountID
        chatID = saved.chatID
        from = saved.from
        to = saved.to
        cc = saved.cc
        bcc = saved.bcc
        subject = saved.subject
        inReplyTo = saved.inReplyTo
        forward = saved.forward
        body = saved.body
        files = saved.files.compactMap { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        editorInitialBody = saved.body
        initialBody = ""
        replyHeaderCandidates = []
        isReplyAll = false
        initialCC = saved.cc
    }

    var draft: ComposerDraft {
        ComposerDraft(key: key, accountID: accountID, chatID: chatID, from: from, to: to,
                      cc: cc, bcc: bcc, subject: subject, inReplyTo: inReplyTo,
                      forward: forward, initialText: body,
                      replyHeaderCandidates: replyHeaderCandidates, isReplyAll: isReplyAll)
    }

    var saved: SavedDraft {
        SavedDraft(key: key, accountID: accountID, chatID: chatID, from: from, to: to,
                   cc: cc, bcc: bcc, subject: subject, inReplyTo: inReplyTo, forward: forward,
                   body: body, files: files.map(\.path))
    }

    var windowTitle: String {
        if forward { return "Forward" }
        if inReplyTo > 0 { return "Reply" }
        return "New Email"
    }

    /// Adds attachments (pasted or picked), each file once.
    func attach(_ urls: [URL]) {
        for u in urls where !files.contains(u) { files.append(u) }
    }

    var hasContent: Bool {
        let typed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let started = initialBody.trimmingCharacters(in: .whitespacesAndNewlines)
        func filled(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return typed != started || filled(to) || filled(cc) || filled(bcc)
            || filled(subject) || !files.isEmpty
    }
}

extension AppModel {
    var mailAccounts: [Account] { accounts.filter { ($0.network == "gmail" || $0.network == "imap") && $0.enabled } }

    func compose(_ intent: ComposeIntent) {
        func addr(_ s: String) -> String {
            if let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt { return String(s[s.index(after: lt)..<gt]).lowercased() }
            return s.trimmingCharacters(in: .whitespaces).lowercased()
        }
        switch intent {
        case .new(let id):
            guard let acct = id.flatMap(account) ?? mailAccounts.first else {
                notice = "Add a mail account first (Settings → Mail)."
                return
            }
            openComposer(key: "new", accountID: acct.id, initialText: signatureBlock(acct.id))
        case .reply(let chat, let m, let info, let all):
            let me = FromOption.normalizedEmail(account(chat.accountID)?.remoteID ?? "")
            let cachedAliases = MailAliasStore.shared.aliasOptions(for: chat.accountID, primaryEmail: me)
            var ownEmails = Set(cachedAliases.map(\.email))
            if !me.isEmpty { ownEmails.insert(me) }

            let replyCandidates: [String] = m.isFromMe
                ? [info?.from].compactMap { $0 }
                : (info?.to ?? []) + (info?.cc ?? [])
            let matchedFrom = replyCandidates
                .lazy
                .map { FromOption.normalizedEmail($0) }
                .compactMap { email in cachedAliases.first(where: { $0.email == email }) }
                .first?.fromHeader ?? ""

            let from = info?.from ?? m.senderName
            var to: [String] = m.isFromMe ? (info?.to ?? []) : [from]
            var cc: [String] = []
            if all {
                let others = ((info?.to ?? []) + (info?.cc ?? [])).filter {
                    let e = addr($0)
                    return !ownEmails.contains(e) && !to.map(addr).contains(e)
                }
                cc = others
            }
            to = to.filter { !ownEmails.contains(addr($0)) || m.isFromMe }
            let subj = info?.subject ?? chat.title
            openComposer(key: "reply:\(chat.id):\(m.id)", accountID: chat.accountID, chatID: chat.id,
                         from: matchedFrom,
                         to: to.joined(separator: ", "), cc: cc.joined(separator: ", "),
                         subject: subj.lowercased().hasPrefix("re:") ? subj : "Re: " + subj,
                         inReplyTo: m.id, initialText: signatureBlock(chat.accountID),
                         replyHeaderCandidates: replyCandidates, isReplyAll: all)
        case .forward(let chat, let m, let info):
            let subj = info?.subject ?? chat.title
            openComposer(key: "forward:\(chat.id):\(m.id)", accountID: chat.accountID,
                         subject: subj.lowercased().hasPrefix("fwd:") ? subj : "Fwd: " + subj,
                         inReplyTo: m.id, forward: true, initialText: signatureBlock(chat.accountID))
        }
    }

    /// "Fix the Address and Send Again" from a bounced email: a new composer with the old
    /// recipients, subject and text filled in, ready to correct.
    func composeBounce(chat: ChatRow, message: MessageRow, info: MailInfo?) {
        openComposer(key: "bounce:\(chat.id):\(message.id)", accountID: chat.accountID,
                     chatID: chat.id, to: (info?.to ?? []).joined(separator: ", "),
                     cc: (info?.cc ?? []).joined(separator: ", "),
                     subject: info?.subject ?? chat.title, initialText: message.body)
    }

    /// Open one composer window. A window already open for the same reply comes back to the front;
    /// a saved draft for the same key is restored instead of starting over.
    private func openComposer(key: String, accountID: Int64, chatID: Int64 = 0,
                              from: String = "", to: String = "", cc: String = "", bcc: String = "",
                              subject: String = "", inReplyTo: Int64 = 0, forward: Bool = false,
                              initialText: String = "", replyHeaderCandidates: [String] = [],
                              isReplyAll: Bool = false) {
        if ComposerWindow.shared.bringToFront(key: key) { return }
        if let saved = ComposerDraftStore.shared.draft(for: key) {
            ComposerWindow.shared.show(ComposerSession(saved: saved))
            AppLog.write("mail: restored a saved draft")
            return
        }
        let draft = ComposerDraft(key: key, accountID: accountID, chatID: chatID, from: from,
                                  to: to, cc: cc, bcc: bcc, subject: subject, inReplyTo: inReplyTo,
                                  forward: forward, initialText: initialText,
                                  replyHeaderCandidates: replyHeaderCandidates, isReplyAll: isReplyAll)
        ComposerWindow.shared.show(ComposerSession(draft: draft, body: initialText))
    }

    /// "a@x.com, \"Doe, John\" <john@y.com>; b@z.com" → 3 addresses. Commas inside quotes or <…> don't split
    /// (a plain split turned a name like "Doe, John" into two broken addresses).
    static func splitAddresses(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false, angle = false
        for ch in s {
            switch ch {
            case "\"": quoted.toggle(); cur.append(ch)
            case "<": angle = true; cur.append(ch)
            case ">": angle = false; cur.append(ch)
            case ",", ";", "\n":
                if quoted || angle { cur.append(ch) } else { out.append(cur); cur = "" }
            default: cur.append(ch)
            }
        }
        out.append(cur)
        return out.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func signatureBlock(_ accountID: Int64) -> String {
        let sig = UserDefaults.standard.string(forKey: "mail.signature.\(accountID)") ?? ""
        return sig.isEmpty ? "" : "\n\n-- \n" + sig
    }

    /// Sends (or schedules) an email. `onResult` is called with true only after the engine accepted
    /// it, so the composer stays open — with the text intact — when sending fails.
    func sendMail(_ d: ComposerDraft, text: String, html: String, files: [URL], sendAt: Date?,
                  onResult: ((Bool) -> Void)? = nil) {
        let split = Self.splitAddresses
        var mail: [String: Any] = ["to": split(d.to), "cc": split(d.cc), "bcc": split(d.bcc), "subject": d.subject, "text": text, "html": html]
        if !d.from.isEmpty { mail["from"] = d.from }
        if d.inReplyTo > 0 { mail["in_reply_to"] = String(d.inReplyTo) }
        if d.forward { mail["forward"] = true }
        let chatMatchesAccount = d.chatID > 0 && (db?.chat(d.chatID).map { $0.accountID == d.accountID } ?? true)
        var p: [String: Any] = ["account_id": d.accountID, "chat_id": (d.forward || !chatMatchesAccount) ? 0 : d.chatID, "mail": mail, "files": files.map(\.path)]
        if let sendAt { p["send_at"] = Int64(sendAt.timeIntervalSince1970 * 1000) }
        Task {
            do {
                let res = try await core.call("mail.send", p) as? [String: Any]
                if let id = (res?["message_id"] as? NSNumber)?.int64Value {
                    undoMessageID = id
                    notice = sendAt == nil ? "Sending…" : "Scheduled for " + sendAt!.formatted(date: .abbreviated, time: .shortened)
                }
                AppLog.write("mail: send accepted\(d.from.isEmpty ? "" : " from \(d.from)")")
                onResult?(true)
            } catch {
                notice = "Couldn't send: " + error.localizedDescription
                AppLog.write("mail: send failed — \(error.localizedDescription)")
                onResult?(false)
            }
        }
    }
}

struct MailComposerView: View {
    @Environment(AppModel.self) private var model
    @Bindable var session: ComposerSession
    let onSend: () -> Void
    let onSaveDraft: () -> Void
    let onDiscard: () -> Void

    @State private var editor = RichTextController()
    @State private var showCcBcc = false
    @State private var aliasesByAccount: [Int64: [SendAsRecord]] = MailAliasStore.shared.byAccount
    /// A real failure loading From addresses (orange).
    @State private var aliasProblem: String?
    /// Calm guidance when Gmail lists no extra address (grey).
    @State private var aliasHint: String?
    @State private var laterDate = Date().addingTimeInterval(3600)
    @State private var showLater = false
    @AppStorage("mail.templates") private var templatesRaw = "Thanks, got it!\nI'll get back to you shortly.\nSounds good — see you then."

    private var fromOptions: [FromOption] {
        FromOption.buildOptions(
            accounts: model.mailAccounts,
            aliasesByAccount: aliasesByAccount,
            selectedAccountID: session.accountID,
            selectedFrom: session.from
        )
    }

    private var selectedFromEmail: String {
        let trimmed = session.from.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return FromOption.normalizedEmail(trimmed) }
        return FromOption.normalizedEmail(model.account(session.accountID)?.remoteID ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("From", selection: Binding(
                    get: { selectedFromEmail },
                    set: { email in
                        session.userChangedFrom = true
                        guard let option = fromOptions.first(where: { $0.email == email }) else {
                            session.from = email
                            return
                        }
                        session.accountID = option.accountID
                        if let acct = model.account(option.accountID),
                           FromOption.normalizedEmail(acct.remoteID) == option.email {
                            session.from = ""
                        } else {
                            session.from = option.fromHeader
                        }
                    }
                )) {
                    ForEach(fromOptions) { option in
                        Text(option.fromHeader).tag(option.email)
                    }
                }
                if let aliasProblem {
                    Text(aliasProblem).font(.caption).foregroundStyle(.orange)
                }
                if let aliasHint {
                    Text(aliasHint).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    TextField("To", text: $session.to)
                    Button(showCcBcc ? "Hide Cc/Bcc" : "Cc/Bcc") { showCcBcc.toggle() }.buttonStyle(.link).controlSize(.small)
                }
                if showCcBcc || !session.cc.isEmpty {
                    TextField("Cc", text: $session.cc)
                    TextField("Bcc", text: $session.bcc)
                }
                TextField("Subject", text: $session.subject)
            }
            .formStyle(.columns)
            .padding(14)
            Divider()
            HStack(spacing: 4) {
                Button { editor.toggle(.boldFontMask) } label: { Image(systemName: "bold") }.keyboardShortcut("b", modifiers: .command)
                Button { editor.toggle(.italicFontMask) } label: { Image(systemName: "italic") }.keyboardShortcut("i", modifiers: .command)
                Button { editor.addLink() } label: { Image(systemName: "link") }.keyboardShortcut("k", modifiers: .command)
                Button { editor.bullet() } label: { Image(systemName: "list.bullet") }
                Divider().frame(height: 16)
                Menu {
                    ForEach(templatesRaw.split(separator: "\n").map(String.init), id: \.self) { t in Button(t) { editor.insert(t) } }
                } label: { Image(systemName: "text.badge.plus") }.menuStyle(.borderlessButton).frame(width: 40).help("Quick replies")
                Button { pickFiles() } label: { Image(systemName: "paperclip") }
                Spacer()
                ForEach(session.files, id: \.self) { f in
                    Text(f.lastPathComponent).font(.caption).padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 6)
                RichTextEditor(controller: editor, initialText: session.editorInitialBody, lightCardStyle: false,
                               onPasteFiles: { [weak session] urls in session?.attach(urls) }) { text in
                    session.body = text
                }
                .frame(minHeight: 220)
            Divider()
            HStack {
                Button("Save Draft") { onSaveDraft() }
                Button("Discard", role: .cancel) { onDiscard() }
                    .keyboardShortcut(.escape, modifiers: [])
                Spacer()
                Menu("Send Later") {
                    Button("In 1 hour") { send(at: Date().addingTimeInterval(3600)) }
                    Button("Tomorrow 8 AM") { send(at: Self.tomorrow(8)) }
                    Button("Monday 8 AM") { send(at: Self.nextMonday()) }
                    Button("Pick a time…") { showLater = true }
                }
                .fixedSize()
                Button("Send") { send(at: nil) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.to.trimmingCharacters(in: .whitespaces).isEmpty
                              && session.cc.isEmpty && session.bcc.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 640, minHeight: 560)
        .popover(isPresented: $showLater) {
            VStack {
                DatePicker("Send at", selection: $laterDate, in: Date()...).datePickerStyle(.graphical)
                Button("Schedule") { showLater = false; send(at: laterDate) }.buttonStyle(.borderedProminent)
            }.padding()
        }
        // Reload when the set of mail accounts or their connection state changes, so a newly added,
        // reconnected, or removed account never leaves stale From addresses behind.
        .task(id: model.mailAccounts.map { "\($0.id):\($0.remoteID):\($0.state)" }) { await loadAliases() }
    }

    private func send(at: Date?) {
        let (text, rawHTML) = editor.export()
        session.body = text
        // Keep the window open until the engine accepts it; a failed send keeps the text.
        model.sendMail(session.draft, text: text, html: rawHTML, files: session.files, sendAt: at) { ok in
            if ok { onSend() }
        }
    }

    private func pickFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        if p.runModal() == .OK { session.files += p.urls }
    }

    /// Gmail lists every address each account may send from (the primary address plus send-as
    /// aliases such as hello@example.com). Every Gmail account is asked, not just the one
    /// selected when the window opened: the alias belongs to the account that verified it.
    /// A failure is shown, never silently swallowed.
    private func loadAliases() async {
        let gmail = model.mailAccounts.filter { $0.network == "gmail" }
        guard !gmail.isEmpty else {
            aliasesByAccount = [:]
            MailAliasStore.shared.byAccount = [:]
            aliasProblem = nil
            aliasHint = nil
            return
        }

        let core = model.core
        var results: [Int64: [SendAsRecord]] = [:]
        var failures: [(account: Account, reason: String)] = []

        await withTaskGroup(of: (Account, Result<[SendAsRecord], Error>).self) { group in
            for acct in gmail {
                group.addTask {
                    do {
                        let raw = try await core.call("gmail.sendAs", ["account_id": acct.id])
                        return (acct, .success(FromOption.parseSendAsList(raw, accountID: acct.id)))
                    } catch {
                        return (acct, .failure(error))
                    }
                }
            }
            for await (acct, result) in group {
                switch result {
                case .success(let records):
                    results[acct.id] = records
                    AppLog.write("mail: Gmail account \(acct.id) returned \(records.count) From address(es)")
                case .failure(let error):
                    failures.append((acct, Self.friendlyAliasError(error)))
                    AppLog.write("mail: couldn't load From addresses for Gmail account \(acct.id) — \(error.localizedDescription)")
                }
            }
        }
        guard !Task.isCancelled else { return }

        var nextByAccount: [Int64: [SendAsRecord]] = [:]
        for acct in gmail {
            if let loaded = results[acct.id] {
                nextByAccount[acct.id] = loaded
            } else if let prev = MailAliasStore.shared.byAccount[acct.id] {
                nextByAccount[acct.id] = prev
            }
        }
        MailAliasStore.shared.byAccount = nextByAccount
        aliasesByAccount = nextByAccount

        let options = FromOption.buildOptions(
            accounts: model.mailAccounts,
            aliasesByAccount: nextByAccount,
            selectedAccountID: session.accountID,
            selectedFrom: session.from
        )
        reconcileSessionFrom(with: options)

        let primaryEmails = Set(model.mailAccounts.map { FromOption.normalizedEmail($0.remoteID) })
        var loadedAliases: [FromOption] = []
        var seenLoaded = primaryEmails
        for acct in gmail {
            for rec in nextByAccount[acct.id] ?? [] {
                let norm = FromOption.normalizedEmail(rec.email)
                guard !norm.isEmpty, seenLoaded.insert(norm).inserted else { continue }
                loadedAliases.append(FromOption(
                    accountID: acct.id,
                    email: norm,
                    fromHeader: FromOption.formatFromHeader(displayName: rec.displayName, email: rec.email),
                    isPrimary: false
                ))
            }
        }

        // Domains only (never full addresses) so the log can confirm an alias arrived.
        let domains = Array(Set(loadedAliases.compactMap { opt -> String? in
            guard let at = opt.email.lastIndex(of: "@") else { return nil }
            return String(opt.email[opt.email.index(after: at)...])
        })).sorted()
        AppLog.write("mail: loaded \(options.count) From address(es) across \(gmail.count) Gmail account(s) (aliases=\(loadedAliases.count) domains=\(domains.joined(separator: ",")))")

        if !failures.isEmpty {
            failures.sort { $0.account.id < $1.account.id }
            if failures.count == 1, let first = failures.first {
                aliasProblem = "Couldn't load your other From addresses for \(first.account.remoteID) (\(first.reason)). You can still send from the address selected above."
            } else {
                let names = failures.map(\.account.remoteID).joined(separator: ", ")
                aliasProblem = "Couldn't load your other From addresses for \(failures.count) Gmail accounts (\(names)). You can still send from the address selected above."
            }
            aliasHint = nil
        } else if loadedAliases.isEmpty {
            aliasProblem = nil
            aliasHint = "Gmail lists only your main address. To send from another address, add and verify it in Gmail → Settings → Accounts and Import."
        } else {
            aliasProblem = nil
            aliasHint = nil
        }
    }

    private func reconcileSessionFrom(with options: [FromOption]) {
        let trimmedFrom = session.from.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFrom.isEmpty {
            let currentEmail = FromOption.normalizedEmail(trimmedFrom)
            if let match = options.first(where: { $0.email == currentEmail }) {
                if session.accountID != match.accountID {
                    session.accountID = match.accountID
                }
                if match.isPrimary {
                    if trimmedFrom.lowercased() == match.email {
                        session.from = ""
                    }
                } else if trimmedFrom.lowercased() == match.email, match.fromHeader != trimmedFrom {
                    session.from = match.fromHeader
                }
            }
            return
        }

        guard !session.userChangedFrom, !session.replyHeaderCandidates.isEmpty else { return }
        let candidateEmails = session.replyHeaderCandidates
            .map(FromOption.normalizedEmail)
            .filter { !$0.isEmpty }
        guard let match = candidateEmails.compactMap({ email in
            options.first(where: { !$0.isPrimary && $0.accountID == session.accountID && $0.email == email })
                ?? options.first(where: { !$0.isPrimary && $0.email == email })
        }).first else { return }

        session.accountID = match.accountID
        session.from = match.fromHeader
        if session.isReplyAll, session.cc == session.initialCC, !session.cc.isEmpty {
            let primaryEmail = model.account(match.accountID).map { FromOption.normalizedEmail($0.remoteID) } ?? ""
            let aliasEmails = options.filter { $0.accountID == match.accountID }.map(\.email)
            let ownEmails = Set(([primaryEmail, match.email] + aliasEmails).filter { !$0.isEmpty })
            session.cc = AppModel.splitAddresses(session.cc)
                .filter { !ownEmails.contains(FromOption.normalizedEmail($0)) }
                .joined(separator: ", ")
        }
    }

    private static func friendlyAliasError(_ error: Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower.contains("401") || lower.contains("invalid_grant") || lower.contains("expired")
            || lower.contains("not signed in") || lower.contains("sign in") {
            return "sign-in needed"
        }
        if lower.contains("no such host") || lower.contains("timeout") || lower.contains("network")
            || lower.contains("connection") {
            return "couldn't reach Gmail"
        }
        if lower.hasPrefix("google api ") {
            return "Gmail refused the request"
        }
        let firstLine = raw.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? raw
        return firstLine.count > 80 ? String(firstLine.prefix(79)) + "…" : firstLine
    }

    static func tomorrow(_ hour: Int) -> Date {
        ScheduleTime.next(hour: hour, minute: 0, dayOffset: 1)
    }
    static func nextMonday() -> Date {
        ScheduleTime.nextWeekday(2, hour: 8)
    }
}

// MARK: - Rich text (bold, italic, links, bullets) → simple HTML + plain text

@MainActor
final class RichTextController {
    weak var textView: NSTextView?

    func toggle(_ trait: NSFontTraitMask) {
        guard let tv = textView else { return }
        let r = tv.selectedRange()
        let fm = NSFontManager.shared
        let base = tv.font ?? NSFont.systemFont(ofSize: 13)
        if r.length == 0 {
            let f = (tv.typingAttributes[.font] as? NSFont) ?? base
            let has = fm.traits(of: f).contains(trait)
            tv.typingAttributes[.font] = has ? fm.convert(f, toNotHaveTrait: trait) : fm.convert(f, toHaveTrait: trait)
            return
        }
        guard let storage = tv.textStorage else { return }
        let first = (storage.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont) ?? base
        let adding = !fm.traits(of: first).contains(trait)
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: r) { v, sub, _ in
            let f = (v as? NSFont) ?? base
            storage.addAttribute(.font, value: adding ? fm.convert(f, toHaveTrait: trait) : fm.convert(f, toNotHaveTrait: trait), range: sub)
        }
        storage.endEditing()
    }

    func addLink() {
        guard let tv = textView else { return }
        let alert = NSAlert()
        alert.messageText = "Add link"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "https://"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, let url = URL(string: field.stringValue), url.scheme != nil else { return }
        var r = tv.selectedRange()
        if r.length == 0 {
            tv.insertText(field.stringValue, replacementRange: r)
            r = NSRange(location: r.location, length: (field.stringValue as NSString).length)
        }
        tv.textStorage?.addAttribute(.link, value: url, range: r)
    }

    func bullet() {
        guard let tv = textView else { return }
        let s = tv.string as NSString
        let lineStart = s.lineRange(for: NSRange(location: tv.selectedRange().location, length: 0)).location
        tv.insertText("• ", replacementRange: NSRange(location: lineStart, length: 0))
    }

    func insert(_ text: String) { textView?.insertText(text, replacementRange: textView?.selectedRange() ?? NSRange()) }

    func export() -> (text: String, html: String) {
        guard let storage = textView?.textStorage else { return ("", "") }
        let text = storage.string
        let nsText = text as NSString
        var html = ""
        let fm = NSFontManager.shared
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, range, _ in
            var chunk = nsText.substring(with: range)
                .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\n", with: "<br>")
            if let f = attrs[.font] as? NSFont {
                let t = fm.traits(of: f)
                if t.contains(.boldFontMask) { chunk = "<b>\(chunk)</b>" }
                if t.contains(.italicFontMask) { chunk = "<i>\(chunk)</i>" }
            }
            if let url = (attrs[.link] as? URL) ?? (attrs[.link] as? String).flatMap(URL.init(string:)),
               url.scheme == "https" || url.scheme == "http" || url.scheme == "mailto" {
                let href = url.absoluteString.replacingOccurrences(of: "\"", with: "%22")
                chunk = "<a href=\"\(href)\">\(chunk)</a>"
            }
            html += chunk
        }
        return (text, "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:14px\">\(html)</div>")
    }
}

struct RichTextEditor: NSViewRepresentable {
    let controller: RichTextController
    let initialText: String
    var lightCardStyle: Bool = false
    /// ⌘V with a picture or files on the clipboard: they become attachments of this email.
    var onPasteFiles: (([URL]) -> Void)? = nil
    /// Called on every edit, so the draft always holds what is on screen.
    let onTextChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTextChange) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.isRichText = true
        tv.allowsUndo = true
        tv.textContainerInset = NSSize(width: 12, height: 10)
        tv.isAutomaticLinkDetectionEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        TypingQuiet.silence(tv)
        tv.string = initialText
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        applyStyle(scroll: scroll, tv: tv, lightCard: lightCardStyle)
        context.coordinator.lastLightCardStyle = lightCardStyle
        tv.delegate = context.coordinator
        controller.textView = tv
        if let onPasteFiles { ComposerPaste.registerEditor(tv, add: onPasteFiles) }
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard context.coordinator.lastLightCardStyle != lightCardStyle,
              let tv = nsView.documentView as? NSTextView else { return }
        applyStyle(scroll: nsView, tv: tv, lightCard: lightCardStyle)
        context.coordinator.lastLightCardStyle = lightCardStyle
    }

    private func applyStyle(scroll: NSScrollView, tv: NSTextView, lightCard: Bool) {
        let fontSize: CGFloat = lightCard ? 15 : 13
        let fg: NSColor = lightCard ? NSColor(srgbRed: 0.122, green: 0.161, blue: 0.216, alpha: 1) : .textColor
        let bg: NSColor = lightCard ? .white : .textBackgroundColor
        let cursor: NSColor = lightCard ? NSColor(srgbRed: 0.043, green: 0.071, blue: 0.125, alpha: 1) : .textColor
        let font = NSFont.systemFont(ofSize: fontSize)

        scroll.drawsBackground = true
        scroll.backgroundColor = bg
        tv.drawsBackground = true
        tv.backgroundColor = bg
        tv.insertionPointColor = cursor
        tv.font = font
        tv.textColor = fg
        tv.typingAttributes = [.font: font, .foregroundColor: fg]
        tv.linkTextAttributes = [
            .foregroundColor: lightCard ? NSColor(srgbRed: 0.176, green: 0.549, blue: 0.941, alpha: 1) : NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        if let storage = tv.textStorage, storage.length > 0 {
            let full = NSRange(location: 0, length: storage.length)
            let fm = NSFontManager.shared
            storage.beginEditing()
            storage.enumerateAttributes(in: full) { attrs, sub, _ in
                let oldFont = (attrs[.font] as? NSFont) ?? font
                let resized = fm.convert(oldFont, toSize: fontSize)
                storage.addAttribute(.font, value: resized, range: sub)
                if attrs[.link] == nil {
                    storage.addAttribute(.foregroundColor, value: fg, range: sub)
                }
            }
            storage.endEditing()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let onChange: (String) -> Void
        var lastLightCardStyle: Bool?
        init(_ onChange: @escaping (String) -> Void) { self.onChange = onChange }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            onChange(tv.string)
        }
    }
}
