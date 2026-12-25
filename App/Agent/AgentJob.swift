import Foundation

/// A background ask from an AI tool. The decision of what is allowed lives here, with no window and no web view,
/// so a test can check it without opening Frequency.
enum AgentJob {
    struct AccountRow: Equatable {
        var site: String
        var index: Int
        var name: String
        var id: String
    }

    enum Match: Equatable {
        case one(AccountRow)
        case none
        case many([AccountRow])
    }

    struct Request: Equatable {
        var id: String
        var op: String
        var site: String
        var account: String
        var url: String
        var steps: [String]
        var script: String
        var seconds: Int
        /// Also save a picture of the page (after steps and script) and return its path.
        var shot: Bool = false
        /// Real mouse clicks (the page sees them as the person's own), after the steps and before the script.
        /// Each is a CSS selector, optionally "selector|exact text" to pick the element with that text.
        var clicks: [String] = []
        /// After the clicks, wait until the page text contains this (e.g. "Your post was sent").
        var waitText: String = ""
        /// Seconds to keep the page open after the clicks (and after waitText is seen), so a send can finish.
        var hold: Int = 0
        /// `handoff` only: what the person is asked to do, shown at the top of the window.
        var message: String = ""
        /// How long to wait for the person to press Done, in seconds.
        var wait: Int = AgentJob.defaultWait
        /// Files the page may pick when it opens a file chooser (e.g. a video for an X post). Absolute paths
        /// of existing photo or video files only; nothing else on the Mac is offered to the page.
        var files: [String] = []
        /// The script that asked. When it has ended, nobody wants the answer. 0 = not told.
        var pid: Int32 = 0
        /// `outbox-add` only: "follow" or "message" (the text is `message`), and the Instagram username.
        var action: String = ""
        var to: String = ""
        /// `outbox-add`: do it even though something like it already went out (checked on Instagram first).
        var again = false
        /// Instagram `read` only: open the chat with this username and read it. Nothing is typed or sent.
        var chat: String = ""
    }

    static let mediaExtensions: Set<String> = ["mp4", "mov", "m4v", "jpg", "jpeg", "png", "webp", "gif"]

    /// A file a page may be given: an absolute path to an existing photo or video, at most 512 MB (X's limit).
    static func allowedFile(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("/../") else { return false }
        let url = URL(fileURLWithPath: path)
        guard mediaExtensions.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return false }
        return size > 0 && size <= 512 * 1024 * 1024
    }

    static let defaultWait = 600

    enum ParseError: Equatable, Error {
        case notJSON
        case missingID
        case badOp
        case badURL
        case tooLong
        case badFile
        case badOutbox
        case needsSendButton
        case badSelf
    }

    static let ops = ["ping", "accounts", "read", "handoff", "outbox-add", "outbox", "outbox-remove", "outbox-settle",
                      "self-send", "self-check", "self-stop", "self-unsend"]

    /// Longest handoff message, in characters. It is shown in full, so a few sentences of exact
    /// steps fit; anything longer is refused with "That ask was too long".
    static let maxMessage = 1000

    static func parse(_ data: Data) -> Result<Request, ParseError> {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failure(.notJSON) }
        let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if id.isEmpty || id.count > 80 { return .failure(.missingID) }
        let op = (obj["op"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !ops.contains(op) { return .failure(.badOp) }
        let site = ((obj["site"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let account = ((obj["account"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var url = ((obj["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let chat = ((obj["chat"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ \n"))
        if !chat.isEmpty {
            guard op == "read", site == "instagram", usernameOK(chat) else { return .failure(.badURL) }
            url = "https://www.instagram.com/\(chat)/"
        }
        var steps: [String] = []
        if let raw = obj["steps"] as? [String] {
            if raw.count > 12 { return .failure(.tooLong) }
            for s in raw {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { continue }
                if t.count > 80 { return .failure(.tooLong) }
                steps.append(t)
            }
        }
        let script = (obj["script"] as? String) ?? ""
        if script.count > 6000 { return .failure(.tooLong) }
        var seconds = (obj["seconds"] as? Int) ?? (obj["seconds"] as? NSNumber)?.intValue ?? 60
        if seconds < 10 { seconds = 10 }
        if seconds > 120 { seconds = 120 }
        if op == "read" || op == "handoff" {
            guard allowedURL(url, site: site) != nil else { return .failure(.badURL) }
        }
        let shot = (obj["shot"] as? Bool) ?? false
        var clicks: [String] = []
        if let raw = obj["clicks"] as? [String] {
            if raw.count > 16 { return .failure(.tooLong) }
            for c in raw {
                let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { continue }
                if t.count > 2000 { return .failure(.tooLong) }
                clicks.append(t)
            }
        }
        let waitText = ((obj["waitText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if waitText.count > 120 { return .failure(.tooLong) }
        var hold = (obj["hold"] as? Int) ?? (obj["hold"] as? NSNumber)?.intValue ?? 0
        hold = min(max(hold, 0), 30)
        let message = ((obj["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if message.count > Self.maxMessage { return .failure(.tooLong) }
        var wait = (obj["wait"] as? Int) ?? (obj["wait"] as? NSNumber)?.intValue ?? defaultWait
        wait = min(max(wait, 10), 1800)
        // Checking file sending for real. The engine asks the network who is in the chat and refuses unless
        // it is only the person themselves, so these can never reach anyone else.
        if op.hasPrefix("self-") {
            guard site == "signal" || site == "whatsapp" else { return .failure(.badSelf) }
            var r = Request(id: id, op: op, site: site, account: "", url: "", steps: [], script: "", seconds: 60)
            r.message = message
            r.to = ((obj[op == "self-send" ? "to" : "item"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            r.again = (obj["again"] as? Bool) ?? false
            if op == "self-send" {
                guard site == "signal" || !r.to.isEmpty else { return .failure(.badSelf) }
                r.files = (obj["files"] as? [String]) ?? []
                guard r.files.count <= 4, r.files.allSatisfy({ $0.hasPrefix("/") && !$0.contains("/../") }), !r.files.isEmpty || !message.isEmpty else { return .failure(.badSelf) }
            } else if Int64(r.to) == nil { return .failure(.badSelf) }
            return .success(r)
        }
        var files: [String] = []
        if let raw = obj["files"] as? [String] {
            if raw.count > 4 { return .failure(.tooLong) }
            for f in raw {
                guard allowedFile(f) else { return .failure(.badFile) }
                files.append(f)
            }
        }
        // On Instagram the AI never follows or sends by itself: that goes into the outbox and happens only
        // when the person presses Send in the toolbar. AgentRun checks the live page too, for every sign-in.
        if op == "read", isInstagram(url), !steps.isEmpty || !script.isEmpty || clicks.contains(where: { pseudoStep($0)?.kind != "wait" }) { return .failure(.needsSendButton) }
        if op == "outbox-add" {
            let to = ((obj["to"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ \n"))
            let action = (obj["action"] as? String) ?? ""
            guard site == "instagram", outboxOK(action: action, to: to, text: message) else { return .failure(.badOutbox) }
            var r = Request(id: id, op: op, site: site, account: account, url: "https://www.instagram.com/\(to)/", steps: [],
                            script: "", seconds: 60)
            r.message = message; r.action = action; r.to = to
            r.again = (obj["again"] as? Bool) ?? false
            return .success(r)
        }
        if op == "outbox-remove" || op == "outbox-settle" {
            var r = Request(id: id, op: op, site: site, account: account, url: "", steps: [], script: "", seconds: 60)
            r.to = ((obj["item"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            r.action = (obj["as"] as? String) ?? ""
            return r.to.isEmpty || (op == "outbox-settle" && !["sent", "failed"].contains(r.action)) ? .failure(.badOutbox) : .success(r)
        }
        var request = Request(id: id, op: op, site: site, account: account, url: url, steps: steps, script: script,
                              seconds: seconds, shot: shot, clicks: clicks, waitText: waitText, hold: hold,
                              message: message, wait: wait, files: files,
                              pid: (obj["pid"] as? NSNumber)?.int32Value ?? 0)
        request.chat = chat
        return .success(request)
    }

    static func isInstagram(_ url: String) -> Bool {
        // "instagram.com." with a dot at the end is the same site.
        let host = (URLComponents(string: url)?.host?.lowercased() ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "instagram.com" || host.hasSuffix(".instagram.com")
    }

    static func usernameOK(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9._]{1,30}$", options: .regularExpression) != nil && name.contains { $0 != "." }
    }

    /// A follow has no text. A message is one line, because a line break in Instagram's box sends it early.
    /// Hidden characters that change how text reads (control and right-to-left marks) are refused, so what
    /// the person sees on the card is what goes out.
    static func outboxOK(action: String, to: String, text: String) -> Bool {
        guard usernameOK(to), !text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || $0.properties.isBidiControl || $0.value == 0xFEFF || $0.value == 0x200B
        }) else { return false }
        switch action {
        case "follow": return text.isEmpty
        case "message": return !text.isEmpty && text.rangeOfCharacter(from: .newlines) == nil
        default: return false
        }
    }

    /// https only, and only the site that owns that sign-in. A Fansly cookie must not be sent anywhere else.
    static func allowedURL(_ raw: String, site: String) -> URL? {
        guard let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, let host = parts.host?.lowercased(), !host.isEmpty,
              hostOK(host, site: site), let url = parts.url else { return nil }
        return url
    }

    /// Sites whose "your turn" step opens as a real tab of that profile in the main window, and whose
    /// reads stop by themselves at a login page, captcha or code check.
    static func hasOwnTabs(_ site: String) -> Bool {
        site == "profile3" || site == "profile4"
    }

    static func hostOK(_ host: String, site: String) -> Bool {
        switch site {
        case "fansly":
            return host == "fansly.com" || host.hasSuffix(".fansly.com")
        case "instagram":
            return host == "instagram.com" || host.hasSuffix(".instagram.com")
        case "profile2":
            return true
        case "profile4":
            return true
        case "profile3":
            return true
        case "web":
            // Any https page, with the sign-ins of normal Frequency tabs (the shared store). Fansly and
            // Instagram accounts live in their own stores, which "web" never opens.
            return true
        default:
            return false
        }
    }

    /// Most tasks that may work at the same time. Each one is a whole web page (about 150-300 MB).
    static let maxActive = 3

    /// Tasks on one sign-in run one after another, so they never fight over the same account.
    /// Plain web reads share a sign-in but not a page, so those may overlap.
    static func runsAlone(_ site: String) -> Bool { site != "web" }

    /// How long the caller waits before giving up, in seconds (the same sum as scripts/frequency-agent.sh).
    /// Work nobody is waiting for any more must not run later: a late click could post twice.
    static func patience(_ job: Request) -> TimeInterval {
        let asks = job.op == "handoff" || (job.op == "read" && hasOwnTabs(job.site))
        let slow = job.clicks.filter { $0.hasPrefix("wait:") || $0.hasPrefix("until:") }.count
        return TimeInterval((asks ? job.wait * (job.clicks.isEmpty ? 1 : 2) + 180 : 150) + slow * 300)
    }

    /// "wait:TEXT", "until:JS" or "js:JS" in clicks: a step between clicks, not a click.
    static func pseudoStep(_ raw: String) -> (kind: String, body: String)? {
        for kind in ["wait", "until", "js"] where raw.hasPrefix(kind + ":") {
            let body = String(raw.dropFirst(kind.count + 1)).trimmingCharacters(in: .whitespaces)
            return body.isEmpty ? nil : (kind, body)
        }
        return nil
    }

    /// "selector|text" → (selector, text). A "|" inside the selector itself is not supported.
    static func clickTarget(_ raw: String) -> (selector: String, text: String) {
        guard let bar = raw.lastIndex(of: "|") else { return (raw, "") }
        let sel = String(raw[..<bar]).trimmingCharacters(in: .whitespaces)
        let text = String(raw[raw.index(after: bar)...]).trimmingCharacters(in: .whitespaces)
        return (sel, text)
    }

    /// Cloudflare's "Just a moment..." page, shown before the real page on sites behind it.
    static func isBotCheck(title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t.hasPrefix("just a moment") || t == "attention required! | cloudflare"
    }

    /// What a page shows about itself, used to tell whether only a person can get past it.
    struct PageSigns: Equatable {
        var url: String
        var title: String
        var text: String
        var passwordBox = false
        var codeBox = false
        var captchaBox = false
    }

    /// A plain description of the wall ("a login page"), or nil when the agent can carry on.
    static func wall(_ page: PageSigns) -> String? {
        let human = "an \"are you human\" check"
        if page.captchaBox || isBotCheck(title: page.title) { return human }
        if page.codeBox { return "a sign-in code check" }
        let parts = URLComponents(string: page.url)
        let host = parts?.host?.lowercased() ?? ""
        let path = parts?.path.lowercased() ?? ""
        let loginPaths = ["/login", "/signin", "/sign-in", "/signup", "/register", "/account/login", "/account/access",
                          "/accounts/login", "/auth/login", "/auth/signin", "/i/flow/login", "/i/flow/signup",
                          "/i/jf/onboarding"]
        if loginPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
            || host == "accounts.google.com" || page.passwordBox { return "a login page" }
        // Only short pages: a long feed that merely mentions these words is not a wall.
        guard page.text.count < 2500 else { return nil }
        let text = page.text.lowercased()
        func has(_ phrases: [String]) -> Bool { phrases.contains { text.contains($0) } }
        if has(["verify you are human", "verify you're human", "verifying you are human", "are you a human",
                "are you human", "prove your humanity"]) { return human }
        if has(["two-factor", "enter the code", "enter your verification code", "authentication code",
                "check your email for a code"]) { return "a sign-in code check" }
        if has(["blocked by network security"]) { return "a block page" }
        if (host == "x.com" || host == "twitter.com") && has(["happening now", "join x today"]) { return "a login page" }
        return nil
    }

    static func match(account: String, site: String, rows: [AccountRow]) -> Match {
        let mine = rows.filter { $0.site == site }
        let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        if let n = Int(digits), n > 0 {
            if let row = mine.first(where: { $0.index == n }) { return .one(row) }
            return .none
        }
        let q = trimmed.lowercased()
        if q.isEmpty { return mine.count == 1 ? .one(mine[0]) : (mine.isEmpty ? .none : .many(mine)) }
        let exact = mine.filter { $0.name.lowercased() == q }
        if exact.count == 1 { return .one(exact[0]) }
        if exact.count > 1 { return .many(exact) }
        let partial = mine.filter { $0.name.lowercased().contains(q) }
        if partial.count == 1 { return .one(partial[0]) }
        if partial.count > 1 { return .many(partial) }
        return .none
    }

    static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func plainError(_ error: ParseError) -> String {
        switch error {
        case .notJSON: return "That ask wasn't readable."
        case .missingID: return "That ask had no id."
        case .badOp: return "That ask isn't something Frequency can do in the background."
        case .badURL: return "That page isn't one this sign-in is allowed to open."
        case .tooLong: return "That ask was too long."
        case .badFile: return "A file in that ask isn't an existing photo or video (512 MB at most)."
        case .badOutbox: return "The outbox takes an Instagram follow (username only) or a one-line message (username and text)."
        case .badSelf: return "Use --site signal or --site whatsapp --to \"group name\", with --file or --message, or --item ID. It only ever goes to a chat with nobody in it but you."
        case .needsSendButton: return "On Instagram the AI can only read, with no steps, clicks or scripts: following and sending need the person's click. Use outbox-add, and they press Send."
        }
    }
}
