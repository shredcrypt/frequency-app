import XCTest

final class AgentJobTests: XCTestCase {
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
    }

    func testHandoffParses() {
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

    func testPatienceMatchesTheScript() {
        func job(_ extra: [String: Any]) -> AgentJob.Request? {
            var o: [String: Any] = ["id": "1", "op": "read", "site": "fansly", "url": "https://fansly.com/"]
            o.merge(extra) { _, new in new }
            return try? AgentJob.parse(AgentJob.encode(o)).get()
        }
        XCTAssertEqual(job([:]).map(AgentJob.patience), 150)
        XCTAssertEqual(job(["clicks": ["wait:Sent", "a"]]).map(AgentJob.patience), 450)
        XCTAssertEqual(job(["site": "profile3", "wait": 100]).map(AgentJob.patience), 280)
        XCTAssertEqual(job(["site": "profile3", "wait": 100, "clicks": ["a"]]).map(AgentJob.patience), 380)
        XCTAssertTrue(AgentJob.runsAlone("instagram"))
        XCTAssertFalse(AgentJob.runsAlone("web"))
    }
}
