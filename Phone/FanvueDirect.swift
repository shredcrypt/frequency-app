import SwiftUI
import os

/// Fanvue straight from the iPhone, used only while the Mac is offline. Its sign-in is the phone's
/// own (made on the Mac, see Settings → Fanvue while the Mac sleeps), so it never touches the Mac's.
/// Tokens live in the Keychain; a refreshed token is saved before anything else happens, and a
/// network failure never throws a token away.
@MainActor
@Observable
final class FanvueDirect {
    static let shared = FanvueDirect()

    struct ChatItem: Identifiable, Hashable {
        let id: String       // fan's user uuid
        let name: String
        let unread: Int
        let preview: String
    }
    struct Msg: Identifiable, Hashable {
        let id: String
        let text: String
        let fromMe: Bool
        let ts: Date
        let media: Bool
    }

    private(set) var backup: Link.FanvueBackup?
    private(set) var chats: [ChatItem] = []
    private(set) var messages: [String: [Msg]] = [:]
    /// One AI draft per chat, for the fan message it answers: once they write again or you reply, it no longer fits.
    /// (Same rules as the Mac's: it answers that message as it was then, and only for an hour.)
    struct Draft: Equatable { let text: String; let forMessage: String; let forText: String; let writtenAt: Date }
    private(set) var drafts: [String: Draft] = [:]
    /// Why there is no draft for a chat, in plain words (nil: none was asked for, or one is there).
    private(set) var draftProblems: [String: String] = [:]
    @ObservationIgnored private let log = Logger(subsystem: "local.frequency", category: "fanvue-ai")

    /// The draft for this chat, only while it still answers their newest message.
    func currentDraft(_ fan: String) -> Draft? {
        guard let d = drafts[fan], let last = messages[fan]?.last, !last.fromMe, last.id == d.forMessage,
              last.text == d.forText, Date().timeIntervalSince(d.writtenAt) < 3600 else { return nil }
        return d
    }
    var status: String?

    var ready: Bool { backup != nil }
    var accountName: String { backup?.accountName ?? "" }

    @ObservationIgnored private var refreshing: Task<String, Error>?
    /// Set when a refresh timed out after it may already have been accepted. A second try right away
    /// is what makes Fanvue revoke the sign-in.
    @ObservationIgnored private var refreshUncertainUntil: Date?
    @ObservationIgnored private var refreshRejected = false

    private init() {
        if let s = SecretStore.get("fanvue"), let b = try? JSONDecoder().decode(Link.FanvueBackup.self, from: Data(s.utf8)) { backup = b }
    }

    // MARK: setup

    func request() {
        status = "Finish the Fanvue sign-in in your Mac's browser…"
        PhoneStore.shared.requestFanvueBackup()
    }

    func received(_ b: Link.FanvueBackup?, error: String?) {
        guard let b else { status = "Fanvue backup: \(error ?? "failed")"; return }
        save(b)
        status = "Fanvue works on this iPhone while your Mac sleeps ✓"
    }

    func remove() {
        backup = nil; chats = []; messages = [:]
        SecretStore.set("fanvue", nil)
        status = nil
    }

    private func save(_ b: Link.FanvueBackup) {
        backup = b
        refreshRejected = false
        refreshUncertainUntil = nil
        if let d = try? JSONEncoder().encode(b) { SecretStore.set("fanvue", String(data: d, encoding: .utf8)) }
    }

    // MARK: API

    private func token(force: Bool = false) async throws -> String {
        guard let b = backup else { throw Err.msg("Fanvue backup isn't set up") }
        if refreshRejected { throw Err.msg("Fanvue signed this iPhone out. Set up the backup again from Settings on your Mac.") }
        if !force, Int64(Date().timeIntervalSince1970 * 1000) < b.expiry - 60_000 { return b.accessToken }
        if let until = refreshUncertainUntil, Date() < until {
            if Int64(Date().timeIntervalSince1970 * 1000) < b.expiry { return b.accessToken }
            throw Err.msg("Can't reach Fanvue right now. It will try again shortly.")
        }
        if let t = refreshing { return try await t.value } // one refresh at a time, ever
        let t = Task<String, Error> {
            defer { refreshing = nil }
            var req = URLRequest(url: URL(string: "https://auth.fanvue.com/oauth2/token")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 120
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let basic = Data("\(b.clientID):\(b.clientSecret)".utf8).base64EncodedString()
            req.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
            var f = URLComponents()
            f.queryItems = [.init(name: "grant_type", value: "refresh_token"), .init(name: "refresh_token", value: b.refreshToken),
                            .init(name: "client_id", value: b.clientID)]
            req.httpBody = f.percentEncodedQuery?.data(using: .utf8)
            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await URLSession.shared.data(for: req) // network error: keep the token, try later
            } catch {
                if (error as? URLError)?.code == .timedOut { refreshUncertainUntil = Date().addingTimeInterval(180) }
                throw error
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = j["access_token"] as? String else {
                if String(data: data, encoding: .utf8)?.contains("invalid_grant") == true {
                    refreshRejected = true
                    throw Err.msg("Fanvue signed this iPhone out. Set up the backup again from Settings on your Mac.")
                }
                throw Err.msg("Fanvue sign-in refresh failed (\(code))")
            }
            let secs = (j["expires_in"] as? NSNumber)?.int64Value ?? 3600
            let nb = Link.FanvueBackup(clientID: b.clientID, clientSecret: b.clientSecret, accessToken: access,
                                       refreshToken: (j["refresh_token"] as? String) ?? b.refreshToken,
                                       expiry: Int64(Date().timeIntervalSince1970 * 1000) + secs * 1000,
                                       accountName: b.accountName, me: b.me, ai: b.ai)
            save(nb) // saved before it's used
            return access
        }
        refreshing = t
        return try await t.value
    }

    private func call(_ method: String, _ path: String, body: [String: Any?]? = nil) async throws -> Any? {
        for attempt in 0..<2 {
            let at = try await token(force: attempt > 0)
            var req = URLRequest(url: URL(string: "https://api.fanvue.com" + path)!)
            req.httpMethod = method
            req.setValue("Bearer \(at)", forHTTPHeaderField: "Authorization")
            req.setValue("2025-06-26", forHTTPHeaderField: "X-Fanvue-API-Version")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body.mapValues { $0 ?? NSNull() })
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 && attempt == 0 { continue }
            guard (200..<300).contains(code) else { throw Err.msg("Fanvue said \(code)") }
            return data.isEmpty ? nil : try JSONSerialization.jsonObject(with: data)
        }
        throw Err.msg("Fanvue rejected the sign-in")
    }

    func loadChats() async {
        do {
            let j = try await call("GET", "/chats?page=1&size=30&sortBy=most_recent_messages") as? [String: Any]
            chats = (j?["data"] as? [[String: Any]] ?? []).compactMap { c in
                guard let u = c["user"] as? [String: Any], let id = u["uuid"] as? String else { return nil }
                let nick = (u["nickname"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                let name = nick ?? (u["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "@\(u["handle"] as? String ?? "fan")"
                let last = (c["lastMessage"] as? [String: Any])?["text"] as? String ?? ""
                return ChatItem(id: id, name: name, unread: (c["unreadMessagesCount"] as? NSNumber)?.intValue ?? 0, preview: last)
            }
            status = nil
        } catch { status = error.localizedDescription }
    }

    func loadMessages(_ fan: String) async {
        do {
            let j = try await call("GET", "/chats/\(fan)/messages?page=1&size=30&markAsRead=false") as? [String: Any]
            let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let iso2 = ISO8601DateFormatter()
            let list: [Msg] = (j?["data"] as? [[String: Any]] ?? []).compactMap { m in
                guard let id = m["uuid"] as? String else { return nil }
                let sender = (m["sender"] as? [String: Any])?["uuid"] as? String ?? ""
                let at = (m["sentAt"] as? String).flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } ?? .distantPast
                return Msg(id: id, text: m["text"] as? String ?? "", fromMe: sender == backup?.me, ts: at, media: m["hasMedia"] as? Bool ?? false)
            }
            messages[fan] = list.sorted { $0.ts < $1.ts }
        } catch { status = error.localizedDescription }
    }

    func markRead(_ fan: String) { Task { _ = try? await call("PATCH", "/chats/\(fan)", body: ["isRead": true]) } }

    func send(_ text: String, to fan: String) async -> String? {
        do {
            _ = try await call("POST", "/chats/\(fan)/message", body: ["text": text, "mediaUuids": [String](), "price": nil, "templateUuid": nil])
            drafts[fan] = nil
            await loadMessages(fan)
            return nil
        } catch { return error.localizedDescription }
    }

    // MARK: AI drafts (same instructions as the Mac)

    /// Chats a draft is being written for (the ✨ button waits, and says so).
    private(set) var drafting: Set<String> = []

    /// asked: you tapped ✨ (then every outcome is said); otherwise opening the chat asked by itself.
    func draft(_ fan: String, name: String, asked: Bool = false) async {
        guard !drafting.contains(fan) else { return }
        drafting.insert(fan)
        defer { drafting.remove(fan) }
        drafts[fan] = nil // an earlier draft answers an earlier moment
        draftProblems[fan] = nil
        guard let hist = messages[fan], let last = hist.last, !last.fromMe else { // nothing of theirs waits for an answer
            if asked { draftProblems[fan] = "No draft: your message is the last one, so there's nothing to answer yet." }
            return
        }
        guard let ai = backup?.ai, !ai.key.isEmpty else {
            draftProblems[fan] = "No AI key came from the Mac yet. Open Frequency on the Mac once to send it."
            log.error("fanvue ai: no key from the Mac")
            return
        }
        let lines = hist.suffix(max(ai.context, 6)).map { m in
            "[\(Self.stamp.string(from: m.ts))] " + "\(m.fromMe ? "Me" : name): " +
                (m.text.isEmpty && m.media ? "[media]" : m.text.replacingOccurrences(of: "\n", with: " "))
        }
        let lastMine = hist.lastIndex { $0.fromMe } ?? -1
        let unanswered = hist[(lastMine + 1)...].map(\.text).filter { !$0.isEmpty }.suffix(5).map { "\"\($0)\"" }
        var user = "Conversation with \(name), oldest first (\(lines.count) messages). Each line starts with when it was sent (local time); it is now \(Self.stamp.string(from: Date())).\n"
            + lines.joined(separator: "\n") + "\n"
        if !unanswered.isEmpty { user += "\nYou're replying to: " + unanswered.joined(separator: " / ") + "\n" }
        user += "\nWrite my next message."
        // Free models only, whatever the Mac sent: anything else costs money.
        var why: [String] = []
        let deadline = Date().addingTimeInterval(60) // a draft that takes longer than a minute is no help
        tries: for model in ai.models.filter({ $0.hasSuffix(":free") }) + ["openrouter/free"] {
            guard Date() < deadline else { why.append("too slow"); break tries }
            switch await complete(key: ai.key, model: model, system: ai.system, user: user) {
            case .success(let t):
                // They may have written again while it was being written: then it answers an old moment.
                await loadMessages(fan)
                guard messages[fan]?.last?.id == last.id else {
                    log.info("fanvue ai: draft dropped, the chat moved on")
                    draftProblems[fan] = "They wrote again while the draft was being written. Tap ✨ for one that answers that."
                    return
                }
                guard messages[fan]?.last?.text == last.text else {
                    draftProblems[fan] = "They changed their message while the draft was being written. Tap ✨ for one that answers it."
                    return
                }
                drafts[fan] = Draft(text: enforce(t, ai), forMessage: last.id, forText: last.text, writtenAt: Date())
                return
            case .failure(let e):
                why.append(e.reason)
                log.error("fanvue ai: \(model, privacy: .public) gave no draft: \(e.reason, privacy: .public)")
                if e.reason == "used up for today" || e.reason == "key refused" { break tries } // the same for every model
            }
        }
        if why.contains("key refused") {
            draftProblems[fan] = "No draft: OpenRouter refused the AI key. Open Frequency on the Mac and check it in Settings → AI."
            return
        }
        draftProblems[fan] = why.contains(where: { $0.contains("used up") })
            ? "No draft: OpenRouter's free AI requests for today are used up. They come back at \(Self.resetTime) (backups only work on the Mac)."
            : "No draft: the free AI models didn't answer (\(Array(Set(why)).sorted().joined(separator: ", "))). Tap ✨ to try again."
    }

    struct DraftError: Error { let reason: String }

    /// When OpenRouter's free requests come back: midnight UTC, in this phone's time.
    static var resetTime: String {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let next = utc.nextDate(after: Date(), matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime) ?? Date()
        return next.formatted(date: .omitted, time: .shortened)
    }

    /// Uniform, short local timestamps so the model can see the pace of the conversation.
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM, HH:mm"
        return f
    }()

    private func complete(key: String, model: String, system: String, user: String) async -> Result<String, DraftError> {
        var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Frequency", forHTTPHeaderField: "X-Title")
        let body: [String: Any] = ["model": model, "max_tokens": 1200, "temperature": 0.8,
                                   "reasoning": ["effort": "low", "exclude": true],
                                   "messages": [["role": "system", "content": system], ["role": "user", "content": user]]]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) } catch {
            return .failure(DraftError(reason: (error as? URLError)?.code == .timedOut ? "too slow" : "couldn't be reached"))
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data.prefix(600), encoding: .utf8) ?? ""
            return .failure(DraftError(reason: status == 429 && body.contains("free-models-per-day") ? "used up for today"
                                       : status == 429 ? "busy" : status == 401 ? "key refused" : "error \(status)"))
        }
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var text = ((j["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String else {
            return .failure(DraftError(reason: "an answer that couldn't be read"))
        }
        if let r = text.range(of: "</think>") { text = String(text[r.upperBound...]) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))
        // Models sometimes copy the transcript's "[Sat 19 Dec, 08:16] Me:" line start into the reply.
        text = text.replacingOccurrences(of: #"^\s*\[[^\]\n]{1,40}\]\s*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\s*(?i:me|you)\s*:\s*"#, with: "", options: .regularExpression)
        if let cut = text.range(of: #"\n\s*(\[[^\]\n]{1,40}\]\s*)?[^\n:]{1,30}:\s"#, options: .regularExpression) { text = String(text[..<cut.lowerBound]) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))
        return text.isEmpty ? .failure(DraftError(reason: "an empty answer")) : .success(text)
    }

    private func enforce(_ t: String, _ ai: Link.AIConfig) -> String {
        var s = t
        if ai.oneParagraph { s = s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ") }
        if ai.noPeriods { s = s.replacingOccurrences(of: #"(^|[^.\d])\.([^.\w]|$)"#, with: "$1$2", options: .regularExpression) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum Err: LocalizedError { case msg(String); var errorDescription: String? { if case .msg(let m) = self { return m }; return nil } }
}

// MARK: - Views (only while the Mac is offline)

struct FanvueDirectList: View {
    @State private var fv = FanvueDirect.shared
    var body: some View {
        List(fv.chats) { c in
            NavigationLink { FanvueDirectChat(fan: c.id, name: c.name) } label: {
                HStack(spacing: 12) {
                    Initials(title: c.name, network: "fanvue")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.name).font(.body.weight(c.unread > 0 ? .semibold : .regular))
                        Text(c.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    if c.unread > 0 {
                        Text("\(c.unread)").font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(Networks.color("fanvue"), in: Capsule())
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay(alignment: .top) { if let s = fv.status { Text(s).font(.footnote).foregroundStyle(.orange).padding(8) } }
        .refreshable { await fv.loadChats() }
        .task { await fv.loadChats() }
    }
}

struct FanvueDirectChat: View {
    let fan: String
    let name: String
    @State private var fv = FanvueDirect.shared
    @State private var text = ""
    @State private var sending = false
    @State private var armed = false
    @State private var error: String?
    /// The AI's text as it was put in the box: while the box still holds exactly that, a new draft may replace it.
    @State private var aiText = ""
    /// Bumped by the 20-second refresh, so the notes under the box are looked at again (a draft's hour).
    @State private var tick = 0

    /// Ask for a draft; it goes in the box only if the box is empty or still holds the AI's earlier text.
    private func askForDraft(asked: Bool = true) async {
        await fv.draft(fan, name: name, asked: asked)
        guard let d = fv.currentDraft(fan) else {
            // The AI's earlier text, untouched, answered an earlier moment: it leaves the box, never sent by mistake.
            if !aiText.isEmpty && text == aiText { text = ""; aiText = "" }
            return
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == aiText { text = d.text; aiText = d.text }
    }

    @ViewBuilder private var draftNotes: some View {
        let _ = tick
        if fv.drafting.contains(fan) {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Writing a draft…").font(.caption).foregroundStyle(.secondary) }
        } else if let why = fv.draftProblems[fan] {
            Label(why, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        } else if let d = fv.currentDraft(fan), d.text != text, !text.isEmpty {
            HStack { // you typed: the draft is offered, never put over your words
                Text("AI draft: \(d.text)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("Use") { text = d.text; aiText = d.text }.font(.caption)
            }
        } else if !text.isEmpty, text == aiText, fv.currentDraft(fan) != nil {
            // The Mac checks its drafts against the whole chat; this one, written on the phone, wasn't.
            Label("AI draft, not checked: read it before sending", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        } else if !text.isEmpty, text == aiText {
            // The AI's text, untouched, from a moment that has passed (they wrote again, or hours went by).
            Label("This AI draft was written for an earlier moment. Tap ✨ for a new one.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(fv.messages[fan] ?? []) { m in
                        HStack {
                            if m.fromMe { Spacer(minLength: 50) }
                            Text(m.text.isEmpty ? (m.media ? "📎 Media" : " ") : m.text)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .foregroundStyle(m.fromMe ? .white : .primary)
                                .background(m.fromMe ? Networks.color("fanvue") : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                            if !m.fromMe { Spacer(minLength: 50) }
                        }
                        .messageRow(m.id, newest: m.id == fv.messages[fan]?.last?.id, space: 10)
                    }
                }
                .padding([.horizontal, .top], 10)
                .background(NewestInView.Watcher())
            }
            // The keyboard and the box below shrink this list; the newest message stays in view.
            .modifier(NewestInView(proxy: proxy, messages: fv.messages[fan] ?? []))
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            draftNotes.padding(.horizontal, 12)
            HStack(alignment: .bottom, spacing: 8) {
                Button { Task { await askForDraft() } } label: { Image(systemName: "sparkles").font(.title3) }
                    .tint(.purple)
                    .disabled(fv.drafting.contains(fan))
                TextField("Message", text: $text, axis: .vertical).lineLimit(1...6)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                Button {
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    sending = true
                    Task {
                        // The AI's text, untouched: first make sure the chat hasn't moved on since it was written.
                        if !aiText.isEmpty, text == aiText {
                            await fv.loadMessages(fan)
                            guard fv.currentDraft(fan) != nil else {
                                sending = false
                                error = "Not sent: they wrote again (or it's been a while) since this AI draft. Read it again, or tap ✨ for a new one."
                                aiText = "" // it is yours now: sending it again is your call
                                return
                            }
                        }
                        error = await fv.send(t, to: fan); sending = false; if error == nil { text = ""; aiText = "" }
                    }
                } label: { if sending { ProgressView() } else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) } }
                    .tint(Networks.color("fanvue"))
                    .disabled(!armed || sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 10).padding(.vertical, 6).background(.bar)
        }
        .navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        .task {
            await fv.loadMessages(fan)
            fv.markRead(fan)
            if text.isEmpty { await askForDraft(asked: false) }
        }
        .onAppear { Task { try? await Task.sleep(for: .seconds(1)); armed = true } }
        // While the chat is on screen it follows their new messages (every 20 s), so a draft never stays
        // up for a moment that has passed; the hour a draft is good for is looked at then too.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                if Task.isCancelled { break }
                await fv.loadMessages(fan)
                tick &+= 1
            }
        }
    }
}
