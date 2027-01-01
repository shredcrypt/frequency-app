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
        /// The caller's own limit for each "wait:" or "until:" step, in seconds. 0 = the usual one (stepLimit).
        var stepWait: Int = 0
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
        /// `mail` only: read-only search across Frequency's synced emails.
        var query: String = ""
        var sinceMS: Int64 = 0
        var untilMS: Int64 = 0
        var limit: Int = 40
        var messageID: Int64 = 0
        var includeBody: Bool = true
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
        case badType
        case badSelf
        case badMail
    }

    static let ops = ["ping", "accounts", "mail", "read", "handoff", "outbox-add", "outbox", "outbox-remove", "outbox-settle",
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
        if op == "mail" {
            func strictInt64(_ raw: Any) -> Int64? {
                guard let n = raw as? NSNumber,
                      CFGetTypeID(n) != CFBooleanGetTypeID(),
                      !CFNumberIsFloatType(n) else { return nil }
                return Int64(exactly: n)
            }
            func strictBool(_ raw: Any) -> Bool? {
                guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
                return n.boolValue
            }
            if let rawAcct = obj["account"], !(rawAcct is NSNull), !(rawAcct is String) { return .failure(.badMail) }
            if let rawQuery = obj["query"], !(rawQuery is NSNull), !(rawQuery is String) { return .failure(.badMail) }
            let q = ((obj["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if q.count > 200 || account.count > 200 { return .failure(.tooLong) }

            var sinceMS: Int64 = 0
            if let raw = obj["sinceMS"], !(raw is NSNull) {
                guard let v = strictInt64(raw), v >= 0 else { return .failure(.badMail) }
                sinceMS = v
            }
            var untilMS: Int64 = 0
            if let raw = obj["untilMS"], !(raw is NSNull) {
                guard let v = strictInt64(raw), v >= 0 else { return .failure(.badMail) }
                untilMS = v
            }
            if sinceMS > 0, untilMS > 0, sinceMS > untilMS { return .failure(.badMail) }

            var limit = 40
            if let raw = obj["limit"], !(raw is NSNull) {
                guard let v = strictInt64(raw) else { return .failure(.badMail) }
                limit = Int(min(max(v, 1), 100))
            }
            var messageID: Int64 = 0
            if let raw = obj["messageID"], !(raw is NSNull) {
                guard let v = strictInt64(raw), v > 0 else { return .failure(.badMail) }
                messageID = v
            }
            var includeBody = true
            if let raw = obj["includeBody"], !(raw is NSNull) {
                guard let b = strictBool(raw) else { return .failure(.badMail) }
                includeBody = b
            }
            var pid: Int32 = 0
            if let raw = obj["pid"], !(raw is NSNull) {
                guard let v = strictInt64(raw), v >= 0, let p = Int32(exactly: v) else { return .failure(.badMail) }
                pid = p
            }
            var r = Request(id: id, op: op, site: "", account: account, url: "", steps: [], script: "", seconds: 60)
            r.query = q
            r.sinceMS = sinceMS
            r.untilMS = untilMS
            r.limit = limit
            r.messageID = messageID
            r.includeBody = includeBody
            r.pid = pid
            return .success(r)
        }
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
                if t.hasPrefix("type:"), pseudoStep(t).flatMap({ typeTarget($0.body) }) == nil { return .failure(.badType) }
                clicks.append(t)
            }
        }
        let waitText = ((obj["waitText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if waitText.count > 120 { return .failure(.tooLong) }
        var hold = (obj["hold"] as? Int) ?? (obj["hold"] as? NSNumber)?.intValue ?? 0
        hold = min(max(hold, 0), 30)
        let stepWait = (obj["stepWait"] as? NSNumber)?.intValue ?? 0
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
        request.stepWait = stepWait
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
    /// reads stop by themselves at a login page, captcha or code check. Reads of every other site stop
    /// only at a whole-page "are you human" check (`humanCheck`).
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

    /// macOS lists an app under "Using Significant Energy" when its score averages this over two minutes.
    static let energyLabel = 500.0

    /// Whether invisible pages load on the low-power cores (QuietLoad): on battery, in Low Power Mode, or when
    /// Frequency is already halfway to that list, or three pages loaded at full speed in the last two minutes (about
    /// eight YouTube pages fill it). Otherwise they load at full speed.
    static func gentle(battery: Bool, lowPower: Bool, score: Double?, fastLoads: Int) -> Bool {
        battery || lowPower || (score ?? 0) >= energyLabel / 2 || fastLoads >= 3
    }

    /// Never when a person waits for the page, when files go up, or on any Instagram page, whatever `site` is.
    static func mayLoadGently(_ job: Request) -> Bool {
        job.op == "read" && job.files.isEmpty && job.site != "instagram" && !isInstagram(job.url)
    }

    /// A read that can't send or change anything, so it may wait in line to save energy (EnergyBudget).
    static func onlyLooks(_ job: Request) -> Bool {
        mayLoadGently(job) && job.steps.isEmpty && !job.clicks.contains(where: presses) && !scriptMaySend(job.script)
    }

    /// A step that clicks or types, or a script that might.
    static func presses(_ step: String) -> Bool {
        guard let s = pseudoStep(step) else { return true }
        return s.kind == "type" || s.kind != "wait" && scriptMaySend(s.body)
    }

    /// Scripts that only look, scroll or wait use none of these.
    static func scriptMaySend(_ script: String) -> Bool {
        ["click", "submit", "dispatchEvent", "execCommand", "fetch", "XMLHttpRequest", "sendBeacon", ".send("]
            .contains { script.localizedCaseInsensitiveContains($0) }
    }

    /// How long the caller waits before giving up, in seconds (the same sum as scripts/frequency-agent.sh).
    /// Work nobody is waiting for any more must not run later: a late click could post twice.
    static func patience(_ job: Request) -> TimeInterval {
        let asks = job.op == "handoff" || (job.op == "read" && hasOwnTabs(job.site))
        let slow = job.clicks.filter { $0.hasPrefix("wait:") || $0.hasPrefix("until:") }.count
        // 6 more seconds for each press: scrolling, the mouse's way there, short pauses and "Take it slow".
        // Typing letter by letter takes up to 15 more.
        let typing = clicksThatType(job)
        return TimeInterval((asks ? job.wait * (job.clicks.isEmpty ? 1 : 2) + 180 : 150) + slow * stepLimit(job) + 6 * (job.steps.count + job.clicks.count) + 15 * typing)
    }
    private static func clicksThatType(_ job: Request) -> Int { job.clicks.filter { $0.hasPrefix("type:") }.count }

    /// How long one "wait:" or "until:" step may take, in seconds. Most of what appears at all appears within
    /// 45 s; an upload can really take minutes, and the caller can ask for its own limit (stepWait).
    static func stepLimit(_ job: Request) -> Int {
        job.stepWait > 0 ? min(max(job.stepWait, 5), 300) : (job.files.isEmpty ? 45 : 300)
    }

    /// Why an "until:" step gave up, in words for the caller. A script that stopped with an error on every try
    /// would otherwise look the same as a page that is slow.
    static func gaveUp(_ body: String, seconds: Int, limit: Int, scriptError: String) -> String {
        let what = "\"\(body.prefix(80))\""
        if scriptError.contains("SyntaxError") { return "The step \(what) is not valid JavaScript (\(scriptError.prefix(200)))." }
        let error = scriptError.isEmpty ? "" : " The last try stopped with \(scriptError.prefix(200))."
        let longer = limit < 300 ? " If it really needs longer, ask again with stepWait (up to 300)." : ""
        return "Waited \(seconds) seconds for \(what) and it didn't happen.\(error)\(longer)"
    }

    /// The error in what AgentPage.script returned ({"error": "TypeError: …"}), or "" when it ran.
    static func scriptError(_ value: String) -> String {
        guard value.hasPrefix("{\"error\":"), let o = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else { return "" }
        return o["error"] as? String ?? ""
    }

    /// "wait:TEXT", "until:JS", "js:JS" or "type:SELECTOR|TEXT" in clicks: a step between clicks, not a click.
    static func pseudoStep(_ raw: String) -> (kind: String, body: String)? {
        for kind in ["wait", "until", "js", "type"] where raw.hasPrefix(kind + ":") {
            let body = String(raw.dropFirst(kind.count + 1)).trimmingCharacters(in: .whitespaces)
            return body.isEmpty ? nil : (kind, body)
        }
        return nil
    }

    /// "selector|text to type" → (selector, text). The first "|" splits, so the text may have more of them.
    static func typeTarget(_ body: String) -> (selector: String, text: String)? {
        guard let bar = body.firstIndex(of: "|") else { return nil }
        let sel = body[..<bar].trimmingCharacters(in: .whitespaces), text = String(body[body.index(after: bar)...])
        return sel.isEmpty || text.isEmpty ? nil : (sel, text)
    }

    /// Whether a text box holds what was typed. A page may tidy it up (1000 → 1,000 or $5 → $5.00), but text that
    /// was cut off, or old text that stayed, is not right.
    static func typedOK(_ typed: String, shown: String) -> Bool {
        func bare(_ s: String) -> String { String(String.UnicodeScalarView(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })) }
        if bare(typed) == bare(shown) { return !bare(typed).isEmpty }
        func number(_ s: String) -> Double? {
            let t = bare(s).filter { !",$€£%".contains($0) }
            return t.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" } ? Double(t) : nil
        }
        guard let a = number(typed), let b = number(shown) else { return false }
        return a == b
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

    /// Every other site (web, Profile 2, Fansly, Instagram): true only when the whole page is an "are you human"
    /// check shown instead of the real one. A normal page that merely has a captcha in a form, or a login box, is
    /// not one: whoever asked can read that page.
    static func humanCheck(_ page: PageSigns) -> Bool {
        let text = page.text.lowercased()
        // A plain "no" from the site. There is nothing to tick, so asking the person would be pointless.
        if text.contains("you have been blocked") { return false }
        if isBotCheck(title: page.title) { return true }
        let parts = URLComponents(string: page.url)
        let host = parts?.host?.lowercased() ?? "", path = parts?.path.lowercased() ?? ""
        if ["x.com", "twitter.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }), path.hasPrefix("/account/access") { return true }
        if host.contains("google."), path.hasPrefix("/sorry") { return true }
        if page.captchaBox, !page.passwordBox, text.count < 200 { return true }
        guard text.count < 1000, !page.passwordBox else { return false }
        return ["performing security verification", "verifies you are not a bot", "verify you are human", "verify you're human",
                "verifying you are human", "confirm you are a human", "confirm you're a human", "confirm you’re a human",
                "prove your humanity"].contains { text.contains($0) }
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
        if page.captchaBox || isBotCheck(title: page.title) || humanCheck(page) { return human }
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
        case .badType: return "A typing step is type:SELECTOR|TEXT, for example type:input[name=title]|My title."
        case .badMail: return "That mail search had an invalid filter (check messageID, sinceMS, untilMS, limit, includeBody, or pid)."
        case .needsSendButton: return "On Instagram the AI can only read, with no steps, clicks or scripts: following and sending need the person's click. Use outbox-add, and they press Send."
        }
    }
}

/// Settings → AI on Websites: what the person lets the AI do. Read fresh each time, so a switch counts at once,
/// also for a task that is already running. None of it changes the Instagram rule: following and sending there
/// always need the Send button, and what the person sends with that button is never held up by these.
struct AgentRules: Equatable {
    var on = true, press = true, chats = true
    /// How the mouse and keyboard move, the same on every site.
    var glide = true, wobble = true, pauses = true, letters = true, scroll = true, slow = false
    var covered = true, pages = AgentJob.maxActive

    enum Key {
        static let on = "aiweb.on", press = "aiweb.press", chats = "aiweb.chats"
        static let glide = "aiweb.glide", wobble = "aiweb.wobble", pauses = "aiweb.pauses", letters = "aiweb.letters", scroll = "aiweb.scroll", slow = "aiweb.slow"
        static let covered = "aiweb.covered", pages = "aiweb.pages"
        static let all = [on, press, chats, glide, wobble, pauses, letters, scroll, slow, covered, pages]
    }

    static var current: AgentRules { AgentRules(.standard) }

    /// The same wait after every press and every typed text, so there is time to look and to press Pause.
    static let slowSeconds = 2.0

    static func offNote(_ title: String) -> String {
        "The person switched this off in Frequency (Settings, AI on Websites, \"\(title)\"). Don't try another way: ask them."
    }
    static let isOff = offNote("Let the AI use websites"), pressOff = offNote("Let the AI click and type"), chatsOff = offNote("Let the AI open Instagram chats")

    /// Why an ask may not run, or nil. A script counts as pressing, because it could.
    func refusal(_ job: AgentJob.Request) -> String? {
        if !on { return Self.isOff }
        if !chats, !job.chat.isEmpty { return Self.chatsOff }
        let presses = !job.steps.isEmpty || !job.script.isEmpty || !job.files.isEmpty || job.clicks.contains { AgentJob.pseudoStep($0)?.kind != "wait" }
        return !press && presses ? Self.pressOff : nil
    }
}

extension AgentRules {
    /// Other programs (AI tools) may ask for pages and mail only after the person allows it. A new copy starts with that
    /// off; one already in use stays as it was. Returns what was decided, or nil when the person has a saved choice.
    static func settleFirstStart(_ d: UserDefaults, alreadyInUse: Bool) -> Bool? {
        guard d.object(forKey: Key.on) == nil else { return nil }
        d.set(alreadyInUse, forKey: Key.on)
        return alreadyInUse
    }

    init(_ d: UserDefaults) {
        func flag(_ key: String, _ normal: Bool) -> Bool { d.object(forKey: key) == nil ? normal : d.bool(forKey: key) }
        on = flag(Key.on, true); press = flag(Key.press, true); chats = flag(Key.chats, true)
        glide = flag(Key.glide, true); wobble = flag(Key.wobble, true); pauses = flag(Key.pauses, true)
        letters = flag(Key.letters, true); scroll = flag(Key.scroll, true); slow = flag(Key.slow, false); covered = flag(Key.covered, true)
        if d.object(forKey: Key.pages) != nil { pages = min(max(d.integer(forKey: Key.pages), 1), AgentJob.maxActive) }
    }
}

/// The mouse's way to a button: one smooth arc that starts gently, is fastest in the middle and slows down before
/// it arrives, longer ways taking a little longer. `points` is always the same way; `natural` ("Move like a real
/// hand") is a new one each time.
enum MousePath {
    static let perSecond = 60.0

    static func seconds(_ distance: Double) -> Double { min(max(0.12 + 0.11 * log2(distance / 20 + 1), 0.2), 0.8) }

    static func points(from a: CGPoint, to b: CGPoint) -> [CGPoint] {
        let dx = b.x - a.x, dy = b.y - a.y, distance = Double(hypot(dx, dy))
        guard distance >= 3 else { return [b] }
        // How far the arc bends to the side: like a wrist turning, more on a long way, never wild.
        let bend = min(distance * 0.14, 70) / distance
        let side = CGPoint(x: -dy * bend, y: dx * bend)
        let c1 = CGPoint(x: a.x + dx * 0.3 + side.x, y: a.y + dy * 0.3 + side.y)
        let c2 = CGPoint(x: a.x + dx * 0.75 + side.x * 0.6, y: a.y + dy * 0.75 + side.y * 0.6)
        let n = max(Int(seconds(distance) * perSecond), 2)
        return (1...n).map { i in
            if i == n { return b }
            let s = Double(i) / Double(n), t = s * s * s * (s * (s * 6 - 15) + 10), u = 1 - t
            func mix(_ p0: CGFloat, _ p1: CGFloat, _ p2: CGFloat, _ p3: CGFloat) -> CGFloat {
                u * u * u * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * p3
            }
            return CGPoint(x: mix(a.x, c1.x, c2.x, b.x), y: mix(a.y, c1.y, c2.y, b.y))
        }
    }
    /// Like a hand: its own bend and speed each time, a little wobble on the way, and on longer ways sometimes a
    /// bit too far and back. It never overshoots out of `target` (the button), so a menu under the mouse stays
    /// open, and it always ends exactly on `b`. Everything stays inside `page`.
    static func natural(from a: CGPoint, to b: CGPoint, target: CGRect, page: CGSize, using rng: inout some RandomNumberGenerator) -> [CGPoint] {
        let dx = b.x - a.x, dy = b.y - a.y, distance = Double(hypot(dx, dy))
        guard distance >= 3 else { return [b] }
        func some(_ r: ClosedRange<Double>) -> Double { Double.random(in: r, using: &rng) }
        let along = CGPoint(x: dx / distance, y: dy / distance), side = CGPoint(x: -along.y, y: along.x)

        func kept(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 1), max(page.width - 1, 1)), y: min(max(p.y, 1), max(page.height - 1, 1))) }

        var turn = b
        if distance > 120, some(0...1) < 0.4 {
            let far = some(4...14), off = some(-4...4), room = target.insetBy(dx: min(2, target.width / 2), dy: min(2, target.height / 2))
            turn.x = min(max(b.x + along.x * far + side.x * off, room.minX), room.maxX)
            turn.y = min(max(b.y + along.y * far + side.y * off, room.minY), room.maxY)
            turn = kept(turn)
        }
        let bend = min(distance * some(0.04...0.2), 90) * (some(0...1) < 0.5 ? -1 : 1)
        let p1 = some(0.2...0.4), p2 = some(0.6...0.85), second = some(0.3...0.9)
        let c1 = CGPoint(x: a.x + (turn.x - a.x) * p1 + side.x * bend, y: a.y + (turn.y - a.y) * p1 + side.y * bend)
        let c2 = CGPoint(x: a.x + (turn.x - a.x) * p2 + side.x * bend * second, y: a.y + (turn.y - a.y) * p2 + side.y * bend * second)

        let time = seconds(distance) * some(0.9...1.45), n = max(Int(time * perSecond), 2)
        let early = some(0.78...1)   // a hand is fastest a little before the middle
        // A slow sway and a small, quick shake, both gone by the time it arrives.
        let sway = min(max(distance * 0.015, 0.8), 6) * some(0.6...1.2), swayHz = some(1.5...3), swayAt = some(0...(2 * .pi))
        let shake = some(0.5...1.3), shakeHz = some(7...11), shakeAt = some(0...(2 * .pi))

        var way = (1...n).map { i -> CGPoint in
            if i == n { return turn }
            let s = Double(i) / Double(n), e = pow(s, early), t = e * e * e * (e * (e * 6 - 15) + 10), u = 1 - t, clock = s * time
            func mix(_ p0: CGFloat, _ p1: CGFloat, _ p2: CGFloat, _ p3: CGFloat) -> CGFloat {
                u * u * u * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * p3
            }
            let fade = sin(.pi * s), w = fade * (sway * sin(2 * .pi * swayHz * clock + swayAt) + shake * sin(2 * .pi * shakeHz * clock + shakeAt))
            let l = fade * shake * 0.5 * sin(2 * .pi * shakeHz * 0.8 * clock + swayAt)
            return kept(CGPoint(x: mix(a.x, c1.x, c2.x, turn.x) + side.x * w + along.x * l, y: mix(a.y, c1.y, c2.y, turn.y) + side.y * w + along.y * l))
        }
        if turn != b {
            let back = Int(some(7...13))
            for i in 1...back {
                let s = Double(i) / Double(back), t = s * s * (3 - 2 * s)
                way.append(i == back ? b : CGPoint(x: turn.x + (b.x - turn.x) * t, y: turn.y + (b.y - turn.y) * t))
            }
        }
        return way
    }
}

/// Typing letter by letter: how long each letter waits for the next one, in seconds. A word's end and a comma or
/// full stop take longer. A long text goes faster, so no text takes more than `most`.
enum TypingRhythm {
    static let most = 14.0

    static func waits(_ text: String, using rng: inout some RandomNumberGenerator) -> [Double] {
        var waits = text.map { c -> Double in
            let base = Double.random(in: 0.045...0.13, using: &rng)
            if ".,!?;:\n".contains(c) { return base + Double.random(in: 0.12...0.35, using: &rng) }
            return c == " " ? base + Double.random(in: 0.02...0.12, using: &rng) : base
        }
        let all = waits.reduce(0, +)
        if all > most { waits = waits.map { $0 * most / all } }
        return waits
    }
}
