import XCTest

final class BrowserSitePolicyTests: XCTestCase {
    // MARK: YouTube hosts

    func testYouTubeHosts() {
        let yes = [
            "https://youtube.com/",
            "https://www.youtube.com/watch?v=abc",
            "https://m.youtube.com/watch?v=abc",
            "https://music.youtube.com/watch?v=abc",
            "https://www.youtube.com:443/feed/subscriptions",
            "https://youtu.be/abc",
            "https://www.youtu.be/abc",
            "https://youtube-nocookie.com/embed/abc",
            "https://www.youtube-nocookie.com/embed/abc",
            "http://www.youtube.com/",
        ]
        for address in yes {
            XCTAssertTrue(BrowserSitePolicy.isYouTube(address), address)
            XCTAssertTrue(BrowserSitePolicy.isLeanTube(address), address)
            XCTAssertNil(BrowserSitePolicy.autoplayPolicy(for: address), address)
        }
    }

    func testLookalikesAreNotYouTube() {
        let no = [
            "https://notyoutube.com/",
            "https://youtube.com.evil.com/",
            "https://evil.youtube.com.attacker.com/",
            "https://notyoutube-nocookie.com/",
            "https://youtu.be.evil.com/",
            "https://example.com/youtube.com",
            "https://www.google.com/search?q=youtube",
            "youtube.com",
            "",
            "not a url",
        ]
        for address in no {
            XCTAssertFalse(BrowserSitePolicy.isYouTube(address), address)
            XCTAssertFalse(BrowserSitePolicy.isLeanTube(address), address)
            XCTAssertNotEqual(BrowserSitePolicy.autoplayPolicy(for: address), BrowserSitePolicy.autoplayAllow, address)
        }
    }

    // MARK: X and Twitter

    func testQuietVideoHosts() {
        let yes = [
            "https://x.com/home",
            "https://www.x.com/",
            "https://mobile.x.com/",
            "https://twitter.com/home",
            "https://www.twitter.com/",
            "https://mobile.twitter.com/",
        ]
        for address in yes {
            XCTAssertTrue(BrowserSitePolicy.isQuietVideoSite(address), address)
            XCTAssertEqual(BrowserSitePolicy.autoplayPolicy(for: address), BrowserSitePolicy.autoplayQuiet, address)
            XCTAssertFalse(BrowserSitePolicy.isLeanTube(address), address)
            XCTAssertFalse(BrowserSitePolicy.isYouTube(address), address)
        }
    }

    /// A player inside an iframe (Reddit's) only obeys a choice set on that iframe's own
    /// navigation. The browser must therefore offer the choice to every frame, not just the top
    /// page. Proved against WebKit in PlaybackPolicyTests.
    func testEveryFrameGetsTheVideoChoice() {
        XCTAssertTrue(BrowserSitePolicy.handsVideoChoiceToFrame)
    }

    func testRedditIsAllowedSoundNotJustQuiet() {
        for address in ["https://www.reddit.com/", "https://reddit.com/r/videos/", "https://v.redd.it/x"] {
            XCTAssertEqual(BrowserSitePolicy.autoplayPolicy(for: address), BrowserSitePolicy.autoplayAllow, address)
        }
        for address in ["https://x.com/", "https://twitter.com/"] {
            XCTAssertEqual(BrowserSitePolicy.autoplayPolicy(for: address), BrowserSitePolicy.autoplayQuiet, address)
        }
    }

    func testQuietVideoLookalikes() {
        let no = [
            "https://notx.com/",
            "https://x.com.evil.com/",
            "https://nottwitter.com/",
            "https://twitter.com.evil.com/",
            "https://example.com/x.com",
            "https://www.youtube.com/",
        ]
        for address in no {
            XCTAssertFalse(BrowserSitePolicy.isQuietVideoSite(address), address)
            XCTAssertNotEqual(BrowserSitePolicy.autoplayPolicy(for: address), BrowserSitePolicy.autoplayQuiet, address)
        }
    }

    func testOtherSitesWaitForAClick() {
        XCTAssertNil(BrowserSitePolicy.autoplayPolicy(for: "https://example.com/"))
        XCTAssertNil(BrowserSitePolicy.autoplayPolicy(for: "https://vimeo.com/"))
        XCTAssertNil(BrowserSitePolicy.autoplayPolicy(for: "https://www.google.com/"))
        XCTAssertFalse(BrowserSitePolicy.isLeanTube("https://studio.youtube.com/"))
        XCTAssertFalse(BrowserSitePolicy.isLeanTube("https://www.studio.youtube.com/channel/abc"))
        XCTAssertFalse(BrowserSitePolicy.isLeanTube("https://accounts.youtube.com/"))
        XCTAssertTrue(BrowserSitePolicy.isYouTube("https://studio.youtube.com/"))
        XCTAssertTrue(BrowserSitePolicy.isYouTube("https://accounts.youtube.com/"))
        XCTAssertTrue(BrowserSitePolicy.keepsYouTubeRedirect("https://studio.youtube.com/"))
        XCTAssertTrue(BrowserSitePolicy.keepsYouTubeRedirect("https://accounts.youtube.com/"))
        XCTAssertTrue(BrowserSitePolicy.keepsYouTubeRedirect("https://accounts.google.com/"))
        XCTAssertFalse(BrowserSitePolicy.keepsYouTubeRedirect("https://www.youtube.com/watch?v=abc"))
        XCTAssertFalse(BrowserSitePolicy.keepsYouTubeRedirect("https://www.reddit.com/"))
        XCTAssertTrue(BrowserSitePolicy.isAdPopup("https://ad.doubleclick.net/pagead"))
        XCTAssertTrue(BrowserSitePolicy.isAdPopup("https://googleads.g.doubleclick.net/pagead"))
        XCTAssertFalse(BrowserSitePolicy.isAdPopup("https://studio.youtube.com/"))
        XCTAssertFalse(BrowserSitePolicy.isAdPopup("https://www.youtube.com/watch?v=abc"))
        XCTAssertFalse(BrowserSitePolicy.isAdPopup("https://notdoubleclick.net/"))
        XCTAssertFalse(BrowserSitePolicy.isAdPopup("https://accounts.google.com/"))
        XCTAssertEqual(BrowserSitePolicy.autoplayAllow, 1)
        XCTAssertEqual(BrowserSitePolicy.autoplayQuiet, 2)
        XCTAssertNotEqual(BrowserSitePolicy.autoplayAllow, BrowserSitePolicy.autoplayQuiet)
    }

    // MARK: a click that asks for a new window always does something

    private func choice(_ address: String?, link: Bool = true,
                        sized: Bool = false) -> BrowserNewWindowChoice {
        BrowserSitePolicy.newWindowChoice(address: address, linkClick: link, hasSize: sized)
    }

    func testRedditMessageAModOpensAsANewPage() {
        // Reddit's "Message a Mod" is a link that asks for a new window.
        XCTAssertEqual(choice("https://www.reddit.com/message/compose?to=r/AskReddit"), .newTab)
        XCTAssertEqual(choice("https://example.com/"), .newTab)
        XCTAssertEqual(choice("http://example.com/"), .newTab)
    }

    func testSignInAndSizedWindowsGetARealWindow() {
        // A page that asks for a size (sign-in, payment, chat pop-out) needs to talk back to its page.
        XCTAssertEqual(choice("https://accounts.google.com/o/oauth2/v2/auth", link: false, sized: true), .window)
        XCTAssertEqual(choice("https://elevenlabs.io/app/sign-in", link: false, sized: true), .window)
        XCTAssertEqual(choice("https://www.paypal.com/checkoutnow", link: true, sized: true), .window)
    }

    func testScriptWindowsWithoutASizeOpenAsALiveTab() {
        // A script that opens a page (or a blank page it fills in later) gets a new tab that
        // WebKit still links to the opener, like Safari. It is never a separate window.
        XCTAssertEqual(choice("about:blank", link: false), .liveTab)
        XCTAssertEqual(choice("", link: false), .liveTab)
        XCTAssertEqual(choice(nil, link: false), .liveTab)
        XCTAssertEqual(choice("https://example.com/share", link: false), .liveTab)
        XCTAssertEqual(choice("blob:https://example.com/abc", link: true), .liveTab)
    }

    func testAgodaSearchOpensAsATabNotAWindow() {
        // Agoda's Search button calls window.open(results) from a script with no size.
        let results = "https://www.agoda.com/search?city=1&checkIn=2030-01-01&los=1&rooms=1&adults=2"
        XCTAssertEqual(choice(results, link: false, sized: false), .liveTab)
        // A sized pop-up (payment, chat) on the same site still gets a real window.
        XCTAssertEqual(choice(results, link: false, sized: true), .window)
    }

    func testALinkClickAlwaysOpensANewPageBecauseThereIsNoPageLimit() {
        // No cap: a clicked link is a new page even when many pages are already open.
        XCTAssertEqual(choice("https://www.reddit.com/message/compose"), .newTab)
        XCTAssertEqual(choice("https://example.com/one"), .newTab)
    }

    func testAdPopupsAreRefusedNoMatterHowTheyOpen() {
        let ads = [
            "https://adservice.google.com/pagead",
            "https://googleads.g.doubleclick.net/pagead",
            "https://www.googlesyndication.com/pagead",
            "https://analytics.google.com/",
            "https://www.taboola.com/x",
        ]
        for address in ads {
            XCTAssertEqual(choice(address), .refuse, address)
            XCTAssertEqual(choice(address, link: false, sized: true), .refuse, address)
        }
        // Lookalikes are ordinary sites, not ads.
        XCTAssertEqual(choice("https://notdoubleclick.net/"), .newTab)
        XCTAssertEqual(choice("https://accounts.google.com/", link: false, sized: true), .window)
    }

    func testRequestedWindowSizeStaysOnScreen() {
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: 500, height: 600).width, 500)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: 500, height: 600).height, 600)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: 10, height: 10).width, 320)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: 10, height: 10).height, 240)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: 9000, height: 9000).width, 1600)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: 9000, height: 9000).height, 1200)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: nil, height: nil).width, 1000)
        XCTAssertEqual(BrowserSitePolicy.requestedWindowSize(width: nil, height: nil).height, 760)
    }

    func testYouTubeOutsideLinksOpenTheRealSite() {
        XCTAssertEqual(
            BrowserSitePolicy.unwrapRedirect("https://www.youtube.com/redirect?event=video_description&q=https%3A%2F%2Fexample.com%2Fpage&v=abc"),
            "https://example.com/page")
        // Not a web address, or not YouTube: left alone.
        XCTAssertEqual(BrowserSitePolicy.unwrapRedirect("https://www.youtube.com/redirect?q=javascript%3Aalert(1)"),
                       "https://www.youtube.com/redirect?q=javascript%3Aalert(1)")
        XCTAssertEqual(BrowserSitePolicy.unwrapRedirect("https://evil.com/redirect?q=https%3A%2F%2Fexample.com"),
                       "https://evil.com/redirect?q=https%3A%2F%2Fexample.com")
        XCTAssertEqual(BrowserSitePolicy.unwrapRedirect("https://www.youtube.com/watch?v=abc"),
                       "https://www.youtube.com/watch?v=abc")
    }

    // MARK: YouTube pages

    func testTypingYouTubeOpensAYouTubePage() {
        for address in ["https://youtube.com", "https://www.youtube.com/", "https://youtu.be/abc",
                        "https://m.youtube.com/watch?v=1", "https://music.youtube.com/"] {
            XCTAssertTrue(BrowserSitePolicy.isLeanTube(address), address)
        }
    }

    func testYouTubeAddressesSkipTheServerRedirect() {
        XCTAssertEqual(BrowserSitePolicy.canonicalYouTube("https://youtube.com"), "https://www.youtube.com/")
        XCTAssertEqual(BrowserSitePolicy.canonicalYouTube("http://youtube.com/"), "https://www.youtube.com/")
        XCTAssertEqual(BrowserSitePolicy.canonicalYouTube("https://youtube.com/watch?v=abc"),
                       "https://www.youtube.com/watch?v=abc")
        XCTAssertEqual(BrowserSitePolicy.canonicalYouTube("https://m.youtube.com/watch?v=abc"),
                       "https://www.youtube.com/watch?v=abc")
        XCTAssertEqual(BrowserSitePolicy.canonicalYouTube("https://youtu.be/dQw4w9WgXcQ?si=abcd&t=30"),
                       "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=30")
        XCTAssertEqual(BrowserSitePolicy.canonicalYouTube("https://youtu.be/"), "https://www.youtube.com/")
        // Already final, or not YouTube's redirecting hosts: unchanged.
        for same in ["https://www.youtube.com/watch?v=abc", "https://music.youtube.com/",
                     "https://studio.youtube.com/", "https://example.com/", "not a url"] {
            XCTAssertEqual(BrowserSitePolicy.canonicalYouTube(same), same)
        }
    }

    func testOnlyStudioTurnsAYouTubePageBackIntoAnOrdinaryPage() {
        XCTAssertTrue(BrowserSitePolicy.leavesLeanTube("https://studio.youtube.com/channel/x"))
        // Signing in passes through YouTube's account page; the page keeps its player.
        XCTAssertFalse(BrowserSitePolicy.leavesLeanTube("https://accounts.youtube.com/accounts/SetSID"))
        XCTAssertFalse(BrowserSitePolicy.leavesLeanTube("https://accounts.google.com/"))
        XCTAssertFalse(BrowserSitePolicy.leavesLeanTube("https://www.youtube.com/watch?v=1"))
        XCTAssertFalse(BrowserSitePolicy.leavesLeanTube("https://studio.youtube.com.evil.com/"))
    }

    // MARK: saved logins

    func testSavedLoginFillsTheEmailAndThePassword() {
        let fields: [(id: String, isPassword: Bool)] = [
            ("email", false),
            ("secret", true),
        ]
        let pairs = BrowserSitePolicy.loginFillPairs(fields: fields, username: "check@example.test", password: "local-only")
        XCTAssertEqual(pairs, [["email", "check@example.test"], ["secret", "local-only"]])
    }

    func testSavedLoginUsesTheFirstEmailWhenAPageHasTwo() {
        let fields: [(id: String, isPassword: Bool)] = [
            ("secret", true),
            ("email", false),
            ("backup", false),
        ]
        let pairs = BrowserSitePolicy.loginFillPairs(fields: fields, username: "one@example.test", password: "local-only")
        XCTAssertEqual(pairs, [["email", "one@example.test"], ["secret", "local-only"]])
    }

    func testSavedLoginFillsOnlyTheBoxesThatExist() {
        XCTAssertEqual(
            BrowserSitePolicy.loginFillPairs(fields: [("email", false)], username: "a@example.test", password: "local-only"),
            [["email", "a@example.test"]]
        )
        XCTAssertEqual(
            BrowserSitePolicy.loginFillPairs(fields: [("secret", true)], username: "a@example.test", password: "local-only"),
            [["secret", "local-only"]]
        )
        XCTAssertEqual(
            BrowserSitePolicy.loginFillPairs(fields: [], username: "a@example.test", password: "local-only"),
            []
        )
    }

    func testSavedLoginCardSitsUnderTheEmailField() {
        let frame = BrowserSitePolicy.loginPopupFrame(
            containerWidth: 800, containerHeight: 600,
            fieldX: 40, fieldY: 50, fieldWidth: 280, fieldHeight: 36,
            loginCount: 1
        )
        XCTAssertEqual(frame.x, 40)
        XCTAssertEqual(frame.y, 92)
        XCTAssertEqual(frame.width, 300)
        XCTAssertEqual(frame.height, 88)
        XCTAssertGreaterThan(frame.y, 50 + 36)
    }

    func testSavedLoginCardMovesAboveAFieldAtTheBottom() {
        let frame = BrowserSitePolicy.loginPopupFrame(
            containerWidth: 800, containerHeight: 600,
            fieldX: 40, fieldY: 540, fieldWidth: 280, fieldHeight: 36,
            loginCount: 1
        )
        XCTAssertLessThan(frame.y + frame.height, 540)
        XCTAssertGreaterThanOrEqual(frame.x, 8)
        XCTAssertLessThanOrEqual(frame.x + frame.width, 792)
    }

    // MARK: app links

    func testLocalHtmlPathBecomesAFileLink() {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("frequency-local-page-\(UUID().uuidString).html")
        try? "<html><title>local</title></html>".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(BrowserSitePolicy.localPageAddress(file.path), file.absoluteString)
        XCTAssertEqual(BrowserSitePolicy.localPageAddress(file.absoluteString), file.absoluteString)
        XCTAssertNil(BrowserSitePolicy.localPageAddress("/tmp/no-such-frequency-page.html"))
        XCTAssertNil(BrowserSitePolicy.localPageAddress("https://example.com/a.html"))
        XCTAssertNil(BrowserSitePolicy.localPageAddress("cats"))
        let other = file.deletingPathExtension().appendingPathExtension("pdf")
        XCTAssertNil(BrowserSitePolicy.localPageAddress(other.path))
    }

    func testOldImageStudioLinkIsRecognised() {
        let old = "/Users/nobody/Frequency/tools/openrouter-image-studio/index.html"
        XCTAssertTrue(BrowserSitePolicy.isOldImageStudioPage("file://" + old))
        XCTAssertTrue(BrowserSitePolicy.isOldImageStudioPage(old))
        XCTAssertFalse(BrowserSitePolicy.isOldImageStudioPage("https://example.com" + old))
        XCTAssertFalse(BrowserSitePolicy.isOldImageStudioPage("file:///Users/nobody/other/index.html"))
        XCTAssertFalse(BrowserSitePolicy.isOldImageStudioPage("cats"))
    }

    func testPageSchemes() {
        for scheme in ["http", "https", "HTTP", "about", "file", "data", "blob"] {
            XCTAssertTrue(BrowserSitePolicy.isPageScheme(scheme), scheme)
        }
        for scheme in ["cursorauth", "cursor", "javascript", "mailto", "open", ""] {
            XCTAssertFalse(BrowserSitePolicy.isPageScheme(scheme), scheme)
        }
    }

    // MARK: downloads

    func testRedirectsAreFollowedEvenWhenTheyLookLikeFiles() {
        for status in [300, 301, 302, 303, 307, 308] {
            let choice = BrowserSitePolicy.responseChoice(
                mainFrame: true, statusCode: status,
                contentDisposition: "attachment; filename=app.dmg", canShowMIMEType: false)
            XCTAssertEqual(choice, .allow, "status \(status)")
        }
    }

    func testAttachmentIsSavedEvenWhenWebKitCouldShowIt() {
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: 200,
                                             contentDisposition: "attachment; filename=notes.html",
                                             canShowMIMEType: true),
            .download)
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: false, statusCode: 200,
                                             contentDisposition: "Attachment; filename=file.dmg",
                                             canShowMIMEType: true),
            .download)
    }

    func testUnshowableMainFrameIsSaved() {
        for name in ["application/octet-stream", "application/x-apple-diskimage"] {
            XCTAssertEqual(
                BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: 200,
                                                 contentDisposition: nil, canShowMIMEType: false),
                .download, name)
        }
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: nil,
                                             contentDisposition: nil, canShowMIMEType: false),
            .download)
    }

    func testUnshowableFrameInsideAPageIsNotSaved() {
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: false, statusCode: 200,
                                             contentDisposition: nil, canShowMIMEType: false),
            .allow)
    }

    func testOrdinaryPagesAreShown() {
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: 200,
                                             contentDisposition: nil, canShowMIMEType: true),
            .allow)
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: 200,
                                             contentDisposition: "inline", canShowMIMEType: true),
            .allow)
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: 200,
                                             contentDisposition: " inline; filename=a.html",
                                             canShowMIMEType: true),
            .allow)
    }

    func testYouTubePageIsNotTreatedAsADownload() {
        XCTAssertEqual(
            BrowserSitePolicy.responseChoice(mainFrame: true, statusCode: 200,
                                             contentDisposition: nil, canShowMIMEType: true),
            .allow)
        XCTAssertTrue(BrowserSitePolicy.isLeanTube("https://www.youtube.com/watch?v=abc"))
        XCTAssertNil(BrowserSitePolicy.autoplayPolicy(for: "https://www.youtube.com/watch?v=abc"))
    }

    // MARK: lean layout shared by both YouTube surfaces

    func testCommentsFollowTheSwitch() {
        XCTAssertTrue(BrowserSitePolicy.hidesComments(lean: true, showComments: false))
        XCTAssertFalse(BrowserSitePolicy.hidesComments(lean: true, showComments: true))
        XCTAssertFalse(BrowserSitePolicy.hidesComments(lean: false, showComments: false))
        XCTAssertFalse(BrowserSitePolicy.hidesComments(lean: false, showComments: true))
        XCTAssertTrue(BrowserSitePolicy.commentHideCSS(lean: true, showComments: false).contains("#comments"))
        XCTAssertTrue(BrowserSitePolicy.commentHideCSS(lean: true, showComments: false).contains("ytd-comments"))
        XCTAssertEqual(BrowserSitePolicy.commentHideCSS(lean: true, showComments: true), "")
        XCTAssertEqual(BrowserSitePolicy.commentHideCSS(lean: false, showComments: false), "")
    }

    func testLeanCSSMatchesTheYouTubeTab() {
        let hidden = BrowserSitePolicy.leanCSS(showQueue: true, showComments: false)
        let shown = BrowserSitePolicy.leanCSS(showQueue: true, showComments: true)
        let noQueue = BrowserSitePolicy.leanCSS(showQueue: false, showComments: false)

        for css in [hidden, shown, noQueue] {
            XCTAssertTrue(css.contains("#cinematics"), "ambient canvas stays out")
            XCTAssertTrue(css.contains("#chat"), "live chat stays out")
            XCTAssertTrue(css.contains("ytd-reel-shelf-renderer"), "Shorts shelves stay out")
            XCTAssertTrue(css.contains("ytd-video-preview"), "hover previews stay out")
            XCTAssertTrue(css.contains("#player-ads"), "player ads stay out")
            XCTAssertFalse(css.contains("video {"), "the player itself is not hidden")
        }
        XCTAssertTrue(hidden.contains("#comments"))
        XCTAssertTrue(hidden.contains("ytd-comment-section-renderer"))
        XCTAssertFalse(shown.contains("#comments"))
        XCTAssertFalse(shown.contains("ytd-comments"))
        XCTAssertTrue(noQueue.contains("#secondary, #related"))
        XCTAssertFalse(hidden.contains("#secondary, #related"))
        XCTAssertTrue(hidden.contains("frequency-has-queue"))
        XCTAssertTrue(hidden.contains("ytd-playlist-panel-renderer"))
    }

    /// Ambient mode off and captions off are not part of the lean setting: one script, always added.
    func testYouTubeDefaultsDoNotDependOnLean() {
        let js = BrowserSitePolicy.youTubeDefaultsJS
        // Its own style element: the lean script rewrites #frequency-lean-css and would wipe a shared one.
        XCTAssertTrue(js.contains("frequency-yt-defaults"))
        XCTAssertFalse(js.contains("frequency-lean-css"))
        XCTAssertTrue(js.contains("#cinematics"))
        XCTAssertTrue(BrowserSitePolicy.youTubeDefaultsCSS.contains("display: none !important"))
        // Cinema-shaped videos: the column may shrink, in every mode, so the title isn't cut off.
        XCTAssertTrue(BrowserSitePolicy.youTubeDefaultsCSS.contains("[is-extra-wide-video_][is-two-columns_] #primary { min-width: 0 !important; }"))
        // The player calls read from YouTube's own player, not invented ones.
        XCTAssertTrue(js.contains("isSubtitlesOn"))
        XCTAssertTrue(js.contains("toggleSubtitles"))
        XCTAssertFalse(js.contains("updateCinematicSettings"), "that call only shows or hides YouTube's menu row")
        // Your own choice is respected: real clicks and the c key only, never while typing.
        XCTAssertTrue(js.contains("isTrusted"))
        XCTAssertTrue(js.contains("isContentEditable"))
    }

    // MARK: links that name their profile

    func testAMarkedLinkNamesItsProfileAndLosesTheMark() {
        let link = BrowserSitePolicy.profileLink("https://x.com/theprofile2?a=1#fq=profile2")
        XCTAssertEqual(link?.address, "https://x.com/theprofile2?a=1")
        XCTAssertEqual(link?.profile, "profile2")
        XCTAssertEqual(BrowserSitePolicy.profileLink("https://www.fanvue.com/someone#fq=profile3")?.profile, "profile3")
        XCTAssertEqual(BrowserSitePolicy.profileLink("https://fansly.com/#fq=fansly-2")?.profile, "fansly-2")
        XCTAssertEqual(BrowserSitePolicy.accountMark("fansly")?.number, 1)
        for bad in ["fansly-0", "fansly-", "fansly-x", "fansly-1-2", "signal"] { XCTAssertNil(BrowserSitePolicy.accountMark(bad), bad) }
        for bad in ["https://x.com/#fq=other", "https://x.com/#fq=", "https://x.com/#top", "https://x.com/", "http://x.com/#fq=profile3", "javascript:alert(1)#fq=profile3"] {
            XCTAssertNil(BrowserSitePolicy.profileLink(bad), bad)
        }
    }

    func testOnlyClaudePagesMayPickAProfile() {
        for ok in ["claude.ai", "www.claude.ai", "abc.claudeusercontent.com"] { XCTAssertTrue(BrowserSitePolicy.mayPickProfile(host: ok), ok) }
        for bad in [nil, "", "x.com", "notclaude.ai", "claude.ai.evil.com", "reddit.com"] { XCTAssertFalse(BrowserSitePolicy.mayPickProfile(host: bad), bad ?? "nil") }
    }

    // MARK: a page on this Mac that doesn't answer

    func testEndedSignInSaysSoAndNeverShowsTheCode() throws {
        for address in ["http://127.0.0.1:49233/oauth2callback?state=abc&code=SECRET",
                        "http://localhost:63424/callback?code=SECRET&state=abc",
                        "http://localhost:3000/callback?code=SECRET",
                        "http://[::1]:8085/?error=access_denied&state=abc"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertTrue(BrowserSitePolicy.isSignInReturn(url), address)
            XCTAssertEqual(BrowserSitePolicy.nothingRunning(at: url), BrowserSitePolicy.signInEnded)
        }
        XCTAssertFalse(BrowserSitePolicy.signInEnded.contains("Reload"))
    }

    func testLocalSiteNamesOnlyItsOwnPlace() throws {
        let url = try XCTUnwrap(URL(string: "http://localhost:5173/products?code=SALE10"))
        XCTAssertFalse(BrowserSitePolicy.isSignInReturn(url))
        XCTAssertEqual(BrowserSitePolicy.nothingRunning(at: url),
                       "Nothing is running at localhost:5173. Start your local site, then press Reload.")
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/callback?code=a&state=b"))
        XCTAssertFalse(BrowserSitePolicy.isSignInReturn(google))
    }

    // MARK: the YouTube queue

    private let queueIDs = ["dQw4w9WgXcQ", "jNQXAC9IVRw", "9bZkp7q19f0", "jNQXAC9IVRw"]

    func testQueueSurvivesSaving() throws {
        let q = try XCTUnwrap(YouTubeQueue(ids: queueIDs, current: 2))
        XCTAssertEqual(YouTubeQueue(record: q.record), q)
        XCTAssertNil(YouTubeQueue(ids: ["dQw4w9WgXcQ"], current: 0), "one video is not a queue")
        XCTAssertNil(YouTubeQueue(ids: queueIDs, current: 4))
        XCTAssertNil(YouTubeQueue(ids: ["dQw4w9WgXcQ", "');alert(1)"], current: 0))
        XCTAssertNil(YouTubeQueue(record: nil))
    }

    func testQueueFindsItsPlaceFromTheAddress() throws {
        let q = try XCTUnwrap(YouTubeQueue(ids: queueIDs, current: 2))
        XCTAssertEqual(q.place(of: "https://www.youtube.com/watch?v=9bZkp7q19f0&list=TLPQabc&index=3"), 2)
        XCTAssertEqual(q.place(of: "https://youtu.be/dQw4w9WgXcQ"), 0)
        // The same video twice: the place nearest the last one known.
        XCTAssertNotNil(q.place(of: "https://www.youtube.com/watch?v=jNQXAC9IVRw"))
        XCTAssertEqual(YouTubeQueue(ids: queueIDs, current: 3)?.place(of: "https://www.youtube.com/watch?v=jNQXAC9IVRw"), 3)
        XCTAssertNil(q.place(of: "https://www.youtube.com/watch?v=OPf0YbXqDm0"))
        XCTAssertNil(q.place(of: "https://www.youtube.com/"))
        XCTAssertNil(q.place(of: ""))
        XCTAssertNil(q.place(of: "https://example.com/watch?v=9bZkp7q19f0"))
    }

    func testHugeQueueKeepsThePartAroundTheCurrentVideo() throws {
        let ids = (0..<500).map { String(format: "video%06d", $0) }
        for at in [0, 30, 250, 499] {
            let q = try XCTUnwrap(YouTubeQueue(ids: ids, current: at))
            XCTAssertEqual(q.ids.count, YouTubeQueue.maxVideos)
            XCTAssertEqual(q.ids[q.current], ids[at])
        }
    }
}
