import XCTest

final class AgentJobTests: XCTestCase {
    /// macOS once listed Frequency under "Using Significant Energy" because background pages loaded flat out.
    func testPagesLoadGentlyOnBatteryOrNearTheEnergyLabel() {
        XCTAssertTrue(AgentJob.gentle(battery: true, lowPower: false, score: 0, fastLoads: 2))
        XCTAssertTrue(AgentJob.gentle(battery: false, lowPower: true, score: nil, fastLoads: 2))
        XCTAssertTrue(AgentJob.gentle(battery: false, lowPower: false, score: 250, fastLoads: 2))
        XCTAssertFalse(AgentJob.gentle(battery: false, lowPower: false, score: 249, fastLoads: 2))
        XCTAssertFalse(AgentJob.gentle(battery: false, lowPower: false, score: nil, fastLoads: 2))
        XCTAssertTrue(AgentJob.gentle(battery: false, lowPower: false, score: 0, fastLoads: 3))
    }

    func testOnlyPlainReadsLoadGently() {
        func may(_ json: String) -> Bool {
            guard case .success(let job) = AgentJob.parse(Data(json.utf8)) else { XCTFail("not parsed: \(json)"); return false }
            return AgentJob.mayLoadGently(job)
        }
        XCTAssertTrue(may(#"{"id":"a","op":"read","site":"profile2","url":"https://www.youtube.com/"}"#))
        XCTAssertFalse(may(#"{"id":"a","op":"read","site":"instagram","account":"1","url":"https://www.instagram.com/x/"}"#))
        for site in ["web", "profile3", "profile4"] {
            XCTAssertFalse(may(#"{"id":"a","op":"read","site":"\#(site)","url":"https://www.instagram.com/x/"}"#))
        }
        XCTAssertFalse(may(#"{"id":"a","op":"handoff","site":"web","url":"https://example.com/"}"#))
    }

    /// Only a read that can't send anything may wait in line to save energy.
    func testOnlyReadsThatLookMayWait() {
        func may(_ more: String) -> Bool {
            guard case .success(let job) = AgentJob.parse(Data(#"{"id":"a","op":"read","site":"profile2","url":"https://x.com/"\#(more)}"#.utf8)) else { XCTFail("not parsed: \(more)"); return false }
            return AgentJob.onlyLooks(job)
        }
        XCTAssertTrue(may(""))
        XCTAssertTrue(may(#","clicks":["wait:Posts","until:document.body.innerText.length > 9","js:scrollBy(0, 2000)"]"#))
        XCTAssertTrue(may(#","script":"document.title""#))
        for acts in [#","clicks":["Post"]"#, #","clicks":["wait:Posts","type:#box|hello"]"#, #","clicks":["js:document.querySelector('#send').click()"]"#,
                     #","clicks":["until:(document.forms[0].requestSubmit(), true)"]"#, #","steps":["Statistics"]"#, #","script":"fetch('/post')""#] {
            XCTAssertFalse(may(acts), acts)
        }
        guard case .success(let handoff) = AgentJob.parse(Data(#"{"id":"a","op":"handoff","site":"web","url":"https://example.com/"}"#.utf8)) else { return XCTFail() }
        XCTAssertFalse(AgentJob.onlyLooks(handoff))
    }

    func testPingAndAccountsParse() {
        let ping = AgentJob.parse(Data(#"{"id":"a","op":"ping"}"#.utf8))
        guard case .success(let job) = ping else { return XCTFail("\(ping)") }
        XCTAssertEqual(job.op, "ping")
        XCTAssertEqual(job.seconds, 60)

        let bad = AgentJob.parse(Data(#"{"id":"a","op":"quit"}"#.utf8))
        guard case .failure(.badOp) = bad else { return XCTFail("\(bad)") }
    }

    func testReadURLStaysOnThatSite() {
        let fansly = Data(#"{"id":"a","op":"read","site":"fansly","account":"1","url":"https://fansly.com/statistics","steps":["Statistics","Content"]}"#.utf8)
        guard case .success(let job) = AgentJob.parse(fansly) else { return XCTFail() }
        XCTAssertEqual(job.steps, ["Statistics", "Content"])
        XCTAssertNotNil(AgentJob.allowedURL(job.url, site: job.site))

        let leaked = Data(#"{"id":"a","op":"read","site":"fansly","url":"https://evil.example/steal"}"#.utf8)
        guard case .failure(.badURL) = AgentJob.parse(leaked) else { return XCTFail("\(AgentJob.parse(leaked))") }

        let profile2 = AgentJob.allowedURL("https://studio.youtube.com/channel/x/videos", site: "profile2")
        XCTAssertNotNil(profile2)
        XCTAssertNil(AgentJob.allowedURL("http://fansly.com/", site: "profile2"))
        XCTAssertNil(AgentJob.allowedURL("http://fansly.com/", site: "fansly"))
        XCTAssertNil(AgentJob.allowedURL("https://user:pass@fansly.com/", site: "fansly"))
    }

    func testWebReadsAnyHTTPSPageAndCanAskForAPicture() {
        let ph = Data(#"{"id":"a","op":"read","site":"web","url":"https://www.producthunt.com/products/profile2","shot":true}"#.utf8)
        guard case .success(let job) = AgentJob.parse(ph) else { return XCTFail("\(AgentJob.parse(ph))") }
        XCTAssertTrue(job.shot)
        XCTAssertNotNil(AgentJob.allowedURL("https://news.ycombinator.com/item?id=1", site: "web"))
        XCTAssertNil(AgentJob.allowedURL("http://www.producthunt.com/", site: "web"))
        XCTAssertNil(AgentJob.allowedURL("https://user:pass@example.com/", site: "web"))
        XCTAssertNil(AgentJob.allowedURL("file:///etc/passwd", site: "web"))
        guard case .success(let plain) = AgentJob.parse(Data(#"{"id":"b","op":"read","site":"web","url":"https://example.com"}"#.utf8)) else { return XCTFail() }
        XCTAssertFalse(plain.shot)
        XCTAssertTrue(AgentJob.isBotCheck(title: "Just a moment..."))
        XCTAssertFalse(AgentJob.isBotCheck(title: "Profile 2 | Product Hunt"))
    }

    func testInstagramNeedsThePersonsClick() {
        func parse(_ o: [String: Any]) -> Result<AgentJob.Request, AgentJob.ParseError> {
            AgentJob.parse(try! JSONSerialization.data(withJSONObject: o))
        }
        let page: [String: Any] = ["id": "a", "op": "read", "site": "instagram", "account": "1", "url": "https://www.instagram.com/direct/inbox/"]
        func read(_ extra: [String: Any]) -> Result<AgentJob.Request, AgentJob.ParseError> { parse(page.merging(extra) { _, n in n }) }
        guard case .success = read([:]), case .success = read(["clicks": ["wait:Messages"], "shot": true]) else { return XCTFail() }
        for bad in [["steps": ["Follow"]], ["clicks": ["button|Follow"]], ["clicks": ["js:1"]], ["clicks": ["until:1"]],
                    ["script": "document.title"]] as [[String: Any]] {
            guard case .failure(.needsSendButton) = read(bad) else { return XCTFail("\(bad)") }
        }
        // The address counts, not only the sign-in: normal tabs and other profiles can't press there either.
        for site in ["web", "profile3", "profile4"] {
            guard case .failure(.needsSendButton) = read(["site": site, "steps": ["Follow"]]) else { return XCTFail(site) }
        }
        XCTAssertTrue(AgentJob.isInstagram("https://instagram.com/x"))
        XCTAssertTrue(AgentJob.isInstagram("https://www.instagram.com./x"))
        XCTAssertFalse(AgentJob.isInstagram("https://notinstagram.com/x"))
        XCTAssertTrue(AgentJob.usernameOK("some.one_1"))
        XCTAssertFalse(AgentJob.usernameOK(".."))
        // A chat is opened by name, on Instagram only.
        guard case .success(let chat) = read(["chat": "@Some.one", "url": ""]) else { return XCTFail() }
        XCTAssertEqual(chat.url, "https://www.instagram.com/Some.one/")
        guard case .failure = read(["chat": "a/b"]), case .failure = read(["chat": "x", "site": "web"]) else { return XCTFail() }
        // Other sites are as before.
        guard case .success = parse(["id": "a", "op": "read", "site": "profile3", "url": "https://x.com/", "clicks": ["button|Post"]]) else { return XCTFail() }

        let add: [String: Any] = ["id": "b", "op": "outbox-add", "site": "instagram", "account": "1"]
        func box(_ extra: [String: Any]) -> Result<AgentJob.Request, AgentJob.ParseError> { parse(add.merging(extra) { _, n in n }) }
        guard case .success(let follow) = box(["action": "follow", "to": "@some.one_1"]) else { return XCTFail() }
        XCTAssertEqual(follow.to, "some.one_1")
        XCTAssertEqual(follow.url, "https://www.instagram.com/some.one_1/")
        guard case .success(let m) = box(["action": "message", "to": "x", "message": "hey :)"]) else { return XCTFail() }
        XCTAssertEqual(m.message, "hey :)")
        XCTAssertFalse(m.again)
        guard case .success = box(["action": "message", "to": "x", "message": "family 👨‍👩‍👧 ❤️"]) else { return XCTFail("emoji") }
        for bad in [["action": "follow", "to": "a/b"], ["action": "follow", "to": ""], ["action": "message", "to": "x"],
                    ["action": "message", "to": "x", "message": "a\nb"], ["action": "like", "to": "x"],
                    ["action": "message", "to": "x", "message": "a\u{202E}b"], ["action": "message", "to": "x", "message": "a\tb"],
                    ["action": "follow", "to": "x", "site": "fansly"]] {
            guard case .failure(.badOutbox) = box(bad) else { return XCTFail("\(bad)") }
        }
    }

    func testAccountNumbersAndNames() {
        let rows = [
            AgentJob.AccountRow(site: "fansly", index: 1, name: "Profile 2", id: "a"),
            AgentJob.AccountRow(site: "fansly", index: 2, name: "Profile 2 Two", id: "b"),
            AgentJob.AccountRow(site: "instagram", index: 1, name: "Personal", id: "c"),
        ]
        guard case .one(let first) = AgentJob.match(account: "1", site: "fansly", rows: rows) else { return XCTFail() }
        XCTAssertEqual(first.name, "Profile 2")
        guard case .one(let second) = AgentJob.match(account: "#2", site: "fansly", rows: rows) else { return XCTFail() }
        XCTAssertEqual(second.id, "b")
        guard case .one(let named) = AgentJob.match(account: "profile 2 two", site: "fansly", rows: rows) else { return XCTFail() }
        XCTAssertEqual(named.index, 2)
        guard case .one(let exact) = AgentJob.match(account: "Profile 2", site: "fansly", rows: rows) else { return XCTFail() }
        XCTAssertEqual(exact.id, "a")
        guard case .many = AgentJob.match(account: "prof", site: "fansly", rows: rows) else { return XCTFail("a short name matches both") }
        guard case .one(let ig) = AgentJob.match(account: "1", site: "instagram", rows: rows) else { return XCTFail() }
        XCTAssertEqual(ig.name, "Personal")
        guard case .none = AgentJob.match(account: "3", site: "fansly", rows: rows) else { return XCTFail() }
    }

    func testClicksParseAndLimits() {
        let ok = AgentJob.parse(Data(#"{"id":"a","op":"read","site":"web","url":"https://x.com/","clicks":["[role=dialog] button|Reply"],"waitText":"Your post was sent","hold":99}"#.utf8))
        guard case .success(let job) = ok else { return XCTFail("\(ok)") }
        XCTAssertEqual(job.clicks, ["[role=dialog] button|Reply"])
        XCTAssertEqual(job.waitText, "Your post was sent")
        XCTAssertEqual(job.hold, 30)
        let many = AgentJob.parse(Data(#"{"id":"a","op":"read","site":"web","url":"https://x.com/","clicks":["a","b","c","d","e","f","g","h","i","j","k","l","m","n","o","p","q"]}"#.utf8))
        guard case .failure(.tooLong) = many else { return XCTFail("\(many)") }
        let t = AgentJob.clickTarget("[role=dialog] button|Reply")
        XCTAssertEqual(t.selector, "[role=dialog] button")
        XCTAssertEqual(t.text, "Reply")
        XCTAssertEqual(AgentJob.clickTarget("h1").selector, "h1")
        XCTAssertEqual(AgentJob.clickTarget("h1").text, "")
    }

    func testProfile2XFilesAndSteps() {
        XCTAssertNotNil(AgentJob.allowedURL("https://x.com/compose/post", site: "profile2"))
        let dir = FileManager.default.temporaryDirectory
        let video = dir.appendingPathComponent("agent-test.mp4"), text = dir.appendingPathComponent("agent-test.txt")
        try? Data("v".utf8).write(to: video); try? Data("t".utf8).write(to: text)
        let ok = AgentJob.parse(Data("{\"id\":\"a\",\"op\":\"read\",\"site\":\"profile2\",\"url\":\"https://x.com/\",\"files\":[\"\(video.path)\"]}".utf8))
        guard case .success(let job) = ok else { return XCTFail("\(ok)") }
        XCTAssertEqual(job.files, [video.path])
        let bad = AgentJob.parse(Data("{\"id\":\"a\",\"op\":\"read\",\"site\":\"profile2\",\"url\":\"https://x.com/\",\"files\":[\"\(text.path)\"]}".utf8))
        guard case .failure(.badFile) = bad else { return XCTFail("\(bad)") }
        XCTAssertEqual(AgentJob.pseudoStep("wait:Uploaded")?.kind, "wait")
        XCTAssertEqual(AgentJob.pseudoStep("until:document.title")?.body, "document.title")
        XCTAssertNil(AgentJob.pseudoStep("button|Post"))
        XCTAssertEqual(AgentJob.pseudoStep("type:#a|b")?.kind, "type")
    }

    func testTypingStep() {
        let t = AgentJob.typeTarget("input[name=title]|One | two")
        XCTAssertEqual(t?.selector, "input[name=title]")
        XCTAssertEqual(t?.text, "One | two")
        XCTAssertNil(AgentJob.typeTarget("no text"))
        XCTAssertNil(AgentJob.typeTarget("#a|"))
        func ask(_ site: String, _ url: String, _ click: String) -> Result<AgentJob.Request, AgentJob.ParseError> {
            AgentJob.parse(Data(#"{"id":"a","op":"read","site":"\#(site)","url":"\#(url)","clicks":["\#(click)"]}"#.utf8))
        }
        guard case .success = ask("web", "https://x.com/", "type:#a|hello") else { return XCTFail("a good typing step was refused") }
        guard case .failure(.badType) = ask("web", "https://x.com/", "type:hello") else { return XCTFail("no box named") }
        guard case .failure(.badType) = ask("web", "https://x.com/", "type:") else { return XCTFail("empty") }
        // Typing on Instagram belongs to the Send button only.
        for site in ["web", "instagram"] {
            guard case .failure(.needsSendButton) = ask(site, "https://www.instagram.com/x/", "type:#a|hello") else { return XCTFail(site) }
        }
    }

    func testTypedTextIsCompared() {
        XCTAssertTrue(AgentJob.typedOK("Hello  there", shown: "Hello there\n"))
        XCTAssertTrue(AgentJob.typedOK("1000", shown: "1,000"))
        XCTAssertTrue(AgentJob.typedOK("5", shown: "$5.00"))
        XCTAssertTrue(AgentJob.typedOK("❤️", shown: "❤️"))
        XCTAssertFalse(AgentJob.typedOK("Hello there", shown: "Hello the"))
        XCTAssertFalse(AgentJob.typedOK("5", shown: "55"))
        XCTAssertFalse(AgentJob.typedOK("new", shown: "newold"))
        XCTAssertFalse(AgentJob.typedOK("new", shown: ""))
    }

    func testHandoffAndWhoAmIParse() {
        let ok = AgentJob.parse(Data(#"{"id":"a","op":"handoff","site":"profile3","url":"https://x.com/","message":"Log into X here","wait":5}"#.utf8))
        guard case .success(let job) = ok else { return XCTFail("\(ok)") }
        XCTAssertEqual(job.message, "Log into X here")
        XCTAssertEqual(job.wait, 10)
        let bad = AgentJob.parse(Data(#"{"id":"a","op":"handoff","site":"profile3","url":"http://x.com/"}"#.utf8))
        guard case .failure(.badURL) = bad else { return XCTFail("\(bad)") }
        XCTAssertNotNil(AgentJob.allowedURL("https://www.fanvue.com/", site: "profile3"))
        XCTAssertNil(AgentJob.allowedURL("http://www.fanvue.com/", site: "profile3"))
    }

    func testWallsThatNeedAPerson() {
        func wall(_ url: String, title: String = "", text: String = "", password: Bool = false,
                  code: Bool = false, captcha: Bool = false) -> String? {
            AgentJob.wall(AgentJob.PageSigns(url: url, title: title, text: text, passwordBox: password,
                                             codeBox: code, captchaBox: captcha))
        }
        XCTAssertEqual(wall("https://www.reddit.com/login/?dest=x"), "a login page")
        XCTAssertEqual(wall("https://x.com/i/flow/login"), "a login page")
        XCTAssertEqual(wall("https://x.com/", text: "Happening now Join today."), "a login page")
        XCTAssertEqual(wall("https://www.fanvue.com/signin"), "a login page")
        XCTAssertEqual(wall("https://example.com/", password: true), "a login page")
        XCTAssertEqual(wall("https://example.com/", code: true), "a sign-in code check")
        XCTAssertNotNil(wall("https://example.com/", captcha: true))
        XCTAssertNotNil(wall("https://example.com/", title: "Just a moment..."))
        XCTAssertNotNil(wall("https://www.reddit.com/", text: "Prove your humanity"))
        XCTAssertNil(wall("https://www.reddit.com/r/test/", title: "test", text: "Hello"))
        XCTAssertNil(wall("https://www.reddit.com/r/test/", text: String(repeating: "are you human? ", count: 400)))
        XCTAssertNil(wall("https://www.reddit.com/r/loginhelp/", text: "posts"))
    }

    /// Any site: only a page that is nothing but a check goes to the person.
    func testWholePageHumanChecks() {
        func check(_ url: String, title: String = "", text: String = "", password: Bool = false, captcha: Bool = false) -> Bool {
            AgentJob.humanCheck(AgentJob.PageSigns(url: url, title: title, text: text, passwordBox: password, captchaBox: captcha))
        }
        let kickstarter = "www.kickstarter.com\nPerforming security verification\nThis website uses a security service to protect against malicious bots. This page is displayed while the website verifies you are not a bot."
        XCTAssertTrue(check("https://www.kickstarter.com/discover", title: "Just a moment...", text: kickstarter))
        XCTAssertTrue(check("https://www.kickstarter.com/discover", title: "www.kickstarter.com", text: kickstarter))
        XCTAssertTrue(check("https://x.com/account/access"))
        XCTAssertTrue(check("https://x.com/home", text: "Let's confirm you are a human"))
        XCTAssertTrue(check("https://www.google.com/sorry/index?continue=x"))
        XCTAssertTrue(check("https://example.com/", text: "One more step", captcha: true))
        // Pages the asker can read, or that no click gets past.
        XCTAssertFalse(check("https://example.com/", title: "Example", text: "Hello"))
        XCTAssertFalse(check("https://example.com/login", text: "Log in", password: true, captcha: true))
        XCTAssertFalse(check("https://example.com/contact", text: String(repeating: "Write to us. ", count: 30), captcha: true))
        XCTAssertFalse(check("https://example.com/post", text: String(repeating: "How to verify you are human. ", count: 60)))
        XCTAssertFalse(check("https://example.com/", title: "Attention Required! | Cloudflare", text: "Sorry, you have been blocked"))
        XCTAssertFalse(check("https://notx.com/account/access"))
    }

    /// The handoff message is shown in full, so it may hold real step-by-step text (1000 characters).
    func testHandoffMessageLimit() {
        func ask(_ n: Int) -> Result<AgentJob.Request, AgentJob.ParseError> {
            let msg = String(repeating: "a", count: n)
            return AgentJob.parse(Data(#"{"id":"a","op":"handoff","site":"profile4","url":"https://example.com/","message":"\#(msg)"}"#.utf8))
        }
        XCTAssertEqual(AgentJob.maxMessage, 1000)
        if case .failure = ask(401) { XCTFail("a 401-character message must be accepted now") }
        if case .failure = ask(1000) { XCTFail("1000 characters must be accepted") }
        guard case .failure(.tooLong) = ask(1001) else { return XCTFail("1001 characters must be refused") }
    }

    func testStepLimit() {
        var job = AgentJob.Request(id: "1", op: "read", site: "web", account: "", url: "https://example.com/", steps: [], script: "", seconds: 30)
        XCTAssertEqual(AgentJob.stepLimit(job), 45)
        job.files = ["/tmp/a.mp4"]
        XCTAssertEqual(AgentJob.stepLimit(job), 300)
        for (asked, got) in [(1, 5), (120, 120), (900, 300), (-3, 300)] {
            job.stepWait = asked
            XCTAssertEqual(AgentJob.stepLimit(job), got)
        }
    }

    func testGaveUpSaysWhy() {
        XCTAssertEqual(AgentJob.scriptError(#"{"error":"TypeError: x is null"}"#), "TypeError: x is null")
        XCTAssertEqual(AgentJob.scriptError("true"), "")
        XCTAssertEqual(AgentJob.scriptError("{}"), "")
        let slow = AgentJob.gaveUp("Posted", seconds: 45, limit: 45, scriptError: "")
        XCTAssertTrue(slow.contains("45 seconds") && slow.contains("stepWait"))
        XCTAssertTrue(AgentJob.gaveUp("a.b", seconds: 45, limit: 45, scriptError: "TypeError: a is null").contains("TypeError"))
        XCTAssertTrue(AgentJob.gaveUp("a(", seconds: 0, limit: 45, scriptError: "SyntaxError: x").contains("not valid JavaScript"))
        XCTAssertFalse(AgentJob.gaveUp("a", seconds: 300, limit: 300, scriptError: "").contains("stepWait"))
    }

    func testSwitchesInSettings() throws {
        let name = "agent-rules-test"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        d.removePersistentDomain(forName: name)
        defer { d.removePersistentDomain(forName: name) }
        func ask(_ extra: [String: Any]) throws -> AgentJob.Request {
            var o: [String: Any] = ["id": "1", "op": "read", "site": "web", "url": "https://example.com/"]
            o.merge(extra) { _, new in new }
            return try AgentJob.parse(AgentJob.encode(o)).get()
        }
        let read = try ask([:]), waits = try ask(["clicks": ["wait:Hello"]]), step = try ask(["steps": ["Go"]])
        let types = try ask(["clicks": ["type:#a|b"]]), script = try ask(["script": "1"]), chat = try ask(["site": "instagram", "account": "1", "chat": "someone"])
        // Nothing chosen yet: as it always was.
        XCTAssertEqual(AgentRules(d), AgentRules())
        for job in [read, waits, step, types, script, chat] { XCTAssertNil(AgentRules(d).refusal(job)) }
        // Read only: a script counts as pressing.
        d.set(false, forKey: AgentRules.Key.press)
        for job in [read, waits, chat] { XCTAssertNil(AgentRules(d).refusal(job)) }
        for job in [step, types, script] { XCTAssertEqual(AgentRules(d).refusal(job), AgentRules.pressOff) }
        d.set(false, forKey: AgentRules.Key.chats)
        XCTAssertEqual(AgentRules(d).refusal(chat), AgentRules.chatsOff)
        XCTAssertNil(AgentRules(d).refusal(read))
        d.set(false, forKey: AgentRules.Key.on)
        for job in [read, step, chat] { XCTAssertEqual(AgentRules(d).refusal(job), AgentRules.isOff) }
        for (saved, used) in [(0, 1), (2, 2), (99, 3)] {
            d.set(saved, forKey: AgentRules.Key.pages)
            XCTAssertEqual(AgentRules(d).pages, used)
        }
    }

    func testMousePath() {
        let a = CGPoint(x: 550, y: 400)
        for b in [CGPoint(x: 100, y: 90), CGPoint(x: 1000, y: 700), CGPoint(x: 560, y: 400), CGPoint(x: 550, y: 20)] {
            let way = MousePath.points(from: a, to: b), all = [a] + way
            XCTAssertEqual(way.last, b)
            XCTAssertEqual(way, MousePath.points(from: a, to: b))
            let d = hypot(b.x - a.x, b.y - a.y), steps = zip(all, way).map { hypot($1.x - $0.x, $1.y - $0.y) }
            XCTAssertLessThanOrEqual(Double(way.count), 0.8 * MousePath.perSecond + 1)
            // Gentle at both ends, no jumps, and never far off the straight line.
            XCTAssertLessThan(steps.first!, steps.max()!)
            XCTAssertLessThan(steps.last!, steps.max()!)
            XCTAssertLessThan(steps.reduce(0, +), d * 1.15)
            for p in way { XCTAssertLessThanOrEqual(abs((p.x - a.x) * (b.y - a.y) - (p.y - a.y) * (b.x - a.x)) / d, 71) }
        }
        XCTAssertEqual(MousePath.points(from: a, to: a), [a])
    }

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    func testMouseMovesLikeAHand() {
        var dice = Dice(state: 7)
        let a = CGPoint(x: 550, y: 400), page = CGSize(width: 1100, height: 800)
        for b in [CGPoint(x: 100, y: 90), CGPoint(x: 1090, y: 790), CGPoint(x: 560, y: 400), CGPoint(x: 550, y: 20)] {
            let button = CGRect(x: b.x - 30, y: b.y - 12, width: 60, height: 24)
            var ways: [[CGPoint]] = [], further = 0
            for _ in 0..<200 {
                let way = MousePath.natural(from: a, to: b, target: button, page: page, using: &dice), all = [a] + way
                XCTAssertEqual(way.last, b)
                XCTAssertLessThan(Double(way.count) / MousePath.perSecond, 1.5)
                for p in way.dropLast() { XCTAssertTrue(p.x >= 0 && p.y >= 0 && p.x <= page.width && p.y <= page.height, "\(p)") }
                // No jumps: never more than a small part of the way at once.
                let d = hypot(b.x - a.x, b.y - a.y), most = zip(all, way).map { hypot($1.x - $0.x, $1.y - $0.y) }.max()!
                XCTAssertLessThan(most, max(d * 0.3, 8))
                // Going too far still ends on the button.
                let arrived = way.suffix(7)
                if d > 120, arrived.allSatisfy({ button.contains($0) }) { further += 1 }
                ways.append(way)
            }
            XCTAssertEqual(Set(ways.map { "\($0)" }).count, 200, "every way is a new one")
            if hypot(b.x - a.x, b.y - a.y) > 120 { XCTAssertGreaterThan(further, 40) }
        }
        XCTAssertEqual(MousePath.natural(from: a, to: a, target: .zero, page: page, using: &dice), [a])
    }

    func testTypingRhythm() {
        var dice = Dice(state: 3)
        let short = TypingRhythm.waits("Hey, how are you?", using: &dice)
        XCTAssertEqual(short.count, 17)
        XCTAssertGreaterThan(Set(short).count, 15)
        XCTAssertTrue(short.allSatisfy { $0 >= 0.045 && $0 <= 0.5 })
        XCTAssertEqual(TypingRhythm.waits(String(repeating: "word ", count: 400), using: &dice).reduce(0, +), TypingRhythm.most, accuracy: 0.01)
        XCTAssertTrue(TypingRhythm.waits("", using: &dice).isEmpty)
    }

    func testPatienceMatchesTheScript() {
        func job(_ extra: [String: Any]) -> AgentJob.Request? {
            var o: [String: Any] = ["id": "1", "op": "read", "site": "fansly", "url": "https://fansly.com/"]
            o.merge(extra) { _, new in new }
            return try? AgentJob.parse(AgentJob.encode(o)).get()
        }
        XCTAssertEqual(job([:]).map(AgentJob.patience), 150)
        XCTAssertEqual(job(["clicks": ["wait:Sent", "a"]]).map(AgentJob.patience), 207)
        XCTAssertEqual(job(["clicks": ["wait:Sent", "until:1"], "stepWait": 120]).map(AgentJob.patience), 402)
        XCTAssertEqual(job(["site": "profile3", "wait": 100]).map(AgentJob.patience), 280)
        XCTAssertEqual(job(["site": "profile3", "wait": 100, "clicks": ["a"]]).map(AgentJob.patience), 386)
        XCTAssertEqual(job(["clicks": ["type:#a|b", "a"]]).map(AgentJob.patience), 177)
        XCTAssertTrue(AgentJob.runsAlone("instagram"))
        XCTAssertFalse(AgentJob.runsAlone("web"))
    }

    func testMailOpParsesAndValidates() {
        let bare = AgentJob.parse(Data(#"{"id":"m1","op":"mail"}"#.utf8))
        guard case .success(let defaults) = bare else { return XCTFail("\(bare)") }
        XCTAssertEqual(defaults.op, "mail")
        XCTAssertEqual(defaults.account, "")
        XCTAssertEqual(defaults.query, "")
        XCTAssertEqual(defaults.sinceMS, 0)
        XCTAssertEqual(defaults.untilMS, 0)
        XCTAssertEqual(defaults.limit, 40)
        XCTAssertEqual(defaults.messageID, 0)
        XCTAssertTrue(defaults.includeBody)

        let full = AgentJob.parse(Data(#"{"id":"m2","op":"mail","account":"sam@example.com","query":"blue invoice","sinceMS":1700000000000,"untilMS":1700086400000,"limit":15,"messageID":42,"includeBody":false}"#.utf8))
        guard case .success(let job) = full else { return XCTFail("\(full)") }
        XCTAssertEqual(job.account, "sam@example.com")
        XCTAssertEqual(job.query, "blue invoice")
        XCTAssertEqual(job.sinceMS, 1700000000000)
        XCTAssertEqual(job.untilMS, 1700086400000)
        XCTAssertEqual(job.limit, 15)
        XCTAssertEqual(job.messageID, 42)
        XCTAssertFalse(job.includeBody)

        let low = AgentJob.parse(Data(#"{"id":"m3","op":"mail","limit":0}"#.utf8))
        guard case .success(let lowJob) = low else { return XCTFail("\(low)") }
        XCTAssertEqual(lowJob.limit, 1)

        let high = AgentJob.parse(Data(#"{"id":"m4","op":"mail","limit":500}"#.utf8))
        guard case .success(let highJob) = high else { return XCTFail("\(high)") }
        XCTAssertEqual(highJob.limit, 100)

        let longQ = String(repeating: "a", count: 201)
        let badQ = AgentJob.parse(Data(#"{"id":"m5","op":"mail","query":"\#(longQ)"}"#.utf8))
        guard case .failure(.tooLong) = badQ else { return XCTFail("\(badQ)") }

        let badAcct = AgentJob.parse(Data(#"{"id":"m6","op":"mail","account":"\#(longQ)"}"#.utf8))
        guard case .failure(.tooLong) = badAcct else { return XCTFail("\(badAcct)") }

        // Strict validation: booleans, floats, strings, negative/zero messageID, out-of-range pid, inverted range, non-bool includeBody must fail.
        let invalidPayloads = [
            #"{"id":"m7","op":"mail","sinceMS":true}"#,
            #"{"id":"m8","op":"mail","limit":true}"#,
            #"{"id":"m9","op":"mail","messageID":-1}"#,
            #"{"id":"m10","op":"mail","messageID":0}"#,
            #"{"id":"m11","op":"mail","messageID":"abc"}"#,
            #"{"id":"m12","op":"mail","pid":9999999999}"#,
            #"{"id":"m13","op":"mail","pid":-1}"#,
            #"{"id":"m14","op":"mail","limit":12.9}"#,
            #"{"id":"m15","op":"mail","sinceMS":2000,"untilMS":1000}"#,
            #"{"id":"m16","op":"mail","includeBody":"false"}"#,
            #"{"id":"m17","op":"mail","includeBody":0}"#,
        ]
        for raw in invalidPayloads {
            let res = AgentJob.parse(Data(raw.utf8))
            guard case .failure(.badMail) = res else {
                return XCTFail("Expected .badMail for \(raw), got \(res)")
            }
        }
    }

    func testAIOnWebsitesStartsOffInANewCopy() throws {
        let name = "first-start-\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        guard case .success(let mail) = AgentJob.parse(Data(#"{"id":"m","op":"mail"}"#.utf8)) else { return XCTFail() }
        XCTAssertEqual(AgentRules.settleFirstStart(d, alreadyInUse: false), false)
        XCTAssertNotNil(AgentRules(d).refusal(mail))
        // The next start finds a library, but keeps the choice.
        XCTAssertNil(AgentRules.settleFirstStart(d, alreadyInUse: true))
        XCTAssertFalse(AgentRules(d).on)
        d.removeObject(forKey: AgentRules.Key.on)
        XCTAssertEqual(AgentRules.settleFirstStart(d, alreadyInUse: true), true)
        XCTAssertNil(AgentRules(d).refusal(mail))
    }

    func testStripHTMLForAgent() {
        // Large >120 KB style block must not cause body loss.
        let bigStyle = "<style>" + String(repeating: "body { color: red; }\n", count: 7000) + "</style><p>Hello &amp;lt;world&amp;gt;!</p><br><div>Line 2</div>"
        let stripped = AgentMailText.stripHTML(bigStyle)
        XCTAssertTrue(stripped.contains("Hello &lt;world&gt;!"), "got: \(stripped)")
        XCTAssertTrue(stripped.contains("Line 2"), "got: \(stripped)")

        // Unclosed comment or script tag must not eat the remaining email body.
        let unclosed = "Before <!-- comment without end and <script> real text"
        let strippedUnclosed = AgentMailText.stripHTML(unclosed)
        XCTAssertTrue(strippedUnclosed.contains("Before"), "got: \(strippedUnclosed)")
        XCTAssertTrue(strippedUnclosed.contains("real text"), "got: \(strippedUnclosed)")

        // Quoted attribute containing '>' must not leak attribute text, and headings/entities must format cleanly.
        let quotedAttr = #"<h1>Title&hellip;</h1><a title="a > b">Click &copy; &bull; now</a>"#
        let strippedQuoted = AgentMailText.stripHTML(quotedAttr)
        XCTAssertEqual(strippedQuoted, "Title…\nClick © • now")

        // Plain-text comparisons with '<' and '>' must not be stripped as HTML tags.
        XCTAssertEqual(AgentMailText.stripHTML("price < 100 and tax > 10"), "price < 100 and tax > 10")

        // Adversarial repeated unclosed comments/scripts/tags must finish in linear O(n) time.
        let adversarial = String(repeating: "<!--", count: 25_000) + String(repeating: "<script>", count: 25_000) + "ok"
        XCTAssertEqual(AgentMailText.stripHTML(adversarial), "ok")
        let unclosedTags = String(repeating: "<x", count: 250_000)
        XCTAssertEqual(AgentMailText.stripHTML(unclosedTags).count, 6001)
    }

    func testImageStudioReadBoundedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(BoundedFileRead.read(dir, maxBytes: 100), .unreadable)

        let empty = dir.appendingPathComponent("empty.bin")
        try Data().write(to: empty)
        XCTAssertEqual(BoundedFileRead.read(empty, maxBytes: 100), .unreadable)

        let small = dir.appendingPathComponent("small.bin")
        let payload = Data("hello".utf8)
        try payload.write(to: small)
        XCTAssertEqual(BoundedFileRead.read(small, maxBytes: 5), .ok(payload))
        XCTAssertEqual(BoundedFileRead.read(small, maxBytes: 4), .tooLarge)
        XCTAssertEqual(BoundedFileRead.read(small, maxBytes: 0), .unreadable)
        XCTAssertEqual(BoundedFileRead.read(small, maxBytes: Int.max), .unreadable)
    }

    func testOneShotBoxEarlyFinishWithNil() async {
        let box = OneShotBox<String?>()
        box.finish(nil)
        box.finish("ignored")
        let result: String? = await withCheckedContinuation { cont in
            box.install(cont)
        }
        XCTAssertNil(result)
    }
}
