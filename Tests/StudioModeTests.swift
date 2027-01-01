import XCTest

final class StudioModeTests: XCTestCase {
    func testStudioSpaceMatchesTabsByWorkflow() {
        XCTAssertTrue(StudioSpace.matchesTab(space: .all, network: "whatsapp", host: nil, isProfile2: false))
        XCTAssertTrue(StudioSpace.matchesTab(space: .all, network: "youtube", host: "www.youtube.com", isProfile2: false))

        XCTAssertTrue(StudioSpace.matchesTab(space: .chats, network: "signal", host: nil, isProfile2: false))
        XCTAssertTrue(StudioSpace.matchesTab(space: .chats, network: "gmail", host: nil, isProfile2: false))
        XCTAssertFalse(StudioSpace.matchesTab(space: .chats, network: "youtube", host: "www.youtube.com", isProfile2: false))

        XCTAssertTrue(StudioSpace.matchesTab(space: .creator, network: "fanvue", host: nil, isProfile2: false))
        XCTAssertTrue(StudioSpace.matchesTab(space: .creator, network: "fansly", host: nil, isProfile2: false))
        XCTAssertTrue(StudioSpace.matchesTab(space: .creator, network: "web", host: "drive.google.com", isProfile2: false))
        XCTAssertFalse(StudioSpace.matchesTab(space: .creator, network: "whatsapp", host: nil, isProfile2: false))

        XCTAssertFalse(StudioSpace.matchesTab(space: .profile2, network: "web", host: "example.com", isProfile2: false))
        XCTAssertTrue(StudioSpace.matchesTab(space: .profile2, network: "youtube", host: "www.youtube.com", isProfile2: true))
        XCTAssertFalse(StudioSpace.matchesTab(space: .profile2, network: "gmail", host: nil, isProfile2: false))
        XCTAssertFalse(StudioSpace.matchesTab(space: .creator, network: "web", host: "drive.google.com", isProfile2: true))
        XCTAssertFalse(StudioSpace.matchesTab(space: .profile2, network: "youtube", host: "www.youtube.com", isProfile2: false))

        XCTAssertTrue(StudioSpace.matchesTab(space: .web, network: "web", host: "news.ycombinator.com", isProfile2: false))
        XCTAssertTrue(StudioSpace.matchesTab(space: .web, network: "youtube", host: "www.youtube.com", isProfile2: false))
        XCTAssertFalse(StudioSpace.matchesTab(space: .web, network: "signal", host: nil, isProfile2: false))
    }

    func testChatListFilterMatching() {
        XCTAssertTrue(ChatListFilter.matches(filter: .all, isUnread: false, hasAIDraft: false, lastFromMe: true, pinned: false))
        XCTAssertTrue(ChatListFilter.matches(filter: .unread, isUnread: true, hasAIDraft: false, lastFromMe: true, pinned: false))
        XCTAssertFalse(ChatListFilter.matches(filter: .unread, isUnread: false, hasAIDraft: true, lastFromMe: false, pinned: true))
        XCTAssertTrue(ChatListFilter.matches(filter: .aiReady, isUnread: false, hasAIDraft: true, lastFromMe: false, pinned: false))
        XCTAssertFalse(ChatListFilter.matches(filter: .aiReady, isUnread: true, hasAIDraft: false, lastFromMe: false, pinned: false))
        XCTAssertTrue(ChatListFilter.matches(filter: .waitingOnMe, isUnread: false, hasAIDraft: false, lastFromMe: false, pinned: false))
        XCTAssertFalse(ChatListFilter.matches(filter: .waitingOnMe, isUnread: true, hasAIDraft: true, lastFromMe: true, pinned: false))
        XCTAssertTrue(ChatListFilter.matches(filter: .pinned, isUnread: false, hasAIDraft: false, lastFromMe: true, pinned: true))
        XCTAssertFalse(ChatListFilter.matches(filter: .pinned, isUnread: true, hasAIDraft: true, lastFromMe: false, pinned: false))

        XCTAssertEqual(ChatListFilter.all.shortTitle, "All")
        XCTAssertEqual(ChatListFilter.unread.shortTitle, "Unread")
        XCTAssertEqual(ChatListFilter.aiReady.shortTitle, "AI")
        XCTAssertEqual(ChatListFilter.waitingOnMe.shortTitle, "Reply")
        XCTAssertEqual(ChatListFilter.pinned.shortTitle, "Pinned")
    }

    func testBlitzNextUnreadPrefersNewestEligibleOtherChat() {
        let candidates = [
            UnreadCandidate(id: 1, network: "telegram", kind: "dm", space: "personal", lastTS: 900, unread: 5, markedUnread: false, muted: true, archived: false, lowPriority: false, hasAIDraft: false),
            UnreadCandidate(id: 2, network: "signal", kind: "dm", space: "personal", lastTS: 800, unread: 1, markedUnread: false, muted: false, archived: false, lowPriority: false, hasAIDraft: true),
            UnreadCandidate(id: 3, network: "whatsapp", kind: "dm", space: "work", lastTS: 850, unread: 0, markedUnread: true, muted: false, archived: false, lowPriority: false, hasAIDraft: false),
            UnreadCandidate(id: 4, network: "fanvue", kind: "dm", space: "work", lastTS: 950, unread: 2, markedUnread: false, muted: false, archived: true, lowPriority: false, hasAIDraft: false),
            UnreadCandidate(id: 5, network: "whatsapp", kind: "dm", space: "work", lastTS: 700, unread: 1, markedUnread: false, muted: false, archived: false, lowPriority: true, hasAIDraft: false),
        ]

        // Muted (1), archived (4), low-priority (5) excluded -> newest eligible is 3.
        XCTAssertEqual(StudioBlitzLogic.nextUnread(from: candidates, currentChatID: nil, workMode: false)?.id, 3)
        // Currently viewing 3 -> picks next eligible (2).
        XCTAssertEqual(StudioBlitzLogic.nextUnread(from: candidates, currentChatID: 3, workMode: false)?.id, 2)
        // Work mode excludes personal chat (2), only 3 remains so it returns 3 even if currently selected.
        XCTAssertEqual(StudioBlitzLogic.nextUnread(from: candidates, currentChatID: 3, workMode: true)?.id, 3)
        XCTAssertNil(StudioBlitzLogic.nextUnread(from: [candidates[0], candidates[3], candidates[4]], currentChatID: nil, workMode: false))
    }

    func testSplitLogicPreventsDuplicatePrimaryAndSecondary() {
        XCTAssertNil(StudioSplitLogic.resolvedSecondary(primary: "youtube", requestedSecondary: nil, fallbackCandidates: ["signal"]))
        XCTAssertEqual(
            StudioSplitLogic.resolvedSecondary(primary: "net:signal", requestedSecondary: "youtube", fallbackCandidates: ["mail"]),
            "youtube"
        )
        XCTAssertEqual(
            StudioSplitLogic.resolvedSecondary(primary: "youtube", requestedSecondary: "youtube", fallbackCandidates: ["youtube", "net:signal", "mail"]),
            "net:signal"
        )
        XCTAssertNil(StudioSplitLogic.resolvedSecondary(primary: "youtube", requestedSecondary: "youtube", fallbackCandidates: ["youtube"]))
    }

    func testSplitLogicPrefersChatLeftAndBrowserRightAndPicksRecentPair() {
        XCTAssertTrue(StudioSplitLogic.isChatPreferred(filterKey: "net:whatsapp"))
        XCTAssertTrue(StudioSplitLogic.isChatPreferred(filterKey: "mail"))
        XCTAssertTrue(StudioSplitLogic.isChatPreferred(filterKey: "ig:123"))
        XCTAssertFalse(StudioSplitLogic.isChatPreferred(filterKey: "web:tab1"))
        XCTAssertFalse(StudioSplitLogic.isChatPreferred(filterKey: "youtube"))
        XCTAssertFalse(StudioSplitLogic.isChatPreferred(filterKey: "stream"))
        XCTAssertFalse(StudioSplitLogic.isChatPreferred(filterKey: "imagestudio"))

        let orderedFromBrowser = StudioSplitLogic.orderedSides(first: "web:tab1", second: "net:whatsapp")
        XCTAssertEqual(orderedFromBrowser.left, "net:whatsapp")
        XCTAssertEqual(orderedFromBrowser.right, "web:tab1")

        let orderedFromChat = StudioSplitLogic.orderedSides(first: "net:signal", second: "youtube")
        XCTAssertEqual(orderedFromChat.left, "net:signal")
        XCTAssertEqual(orderedFromChat.right, "youtube")

        let pair = StudioSplitLogic.pickRecentPair(
            current: "web:tab2",
            recent: ["web:tab2", "web:closed", "net:whatsapp", "mail"],
            alive: ["web:tab2", "net:whatsapp", "mail"]
        )
        XCTAssertEqual(pair?.left, "net:whatsapp")
        XCTAssertEqual(pair?.right, "web:tab2")
    }

    func testMomentumResetAcrossDayBoundaryAndGreeting() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 9, minute: 30))!
        let afternoon = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 14, minute: 0))!
        let evening = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 20, minute: 15))!
        let lateNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 2, minute: 0))!

        XCTAssertEqual(StudioMomentumLogic.greeting(for: morning, calendar: cal), "Good morning")
        XCTAssertEqual(StudioMomentumLogic.greeting(for: afternoon, calendar: cal), "Good afternoon")
        XCTAssertEqual(StudioMomentumLogic.greeting(for: evening, calendar: cal), "Good evening")
        XCTAssertEqual(StudioMomentumLogic.greeting(for: lateNight, calendar: cal), "Late-night flow")

        let sameDay = StudioMomentumLogic.updatedCount(storedDay: "2026-12-08", storedCount: 7, now: evening, calendar: cal, delta: 1)
        XCTAssertEqual(sameDay.day, "2026-12-08")
        XCTAssertEqual(sameDay.count, 8)

        let nextDay = StudioMomentumLogic.updatedCount(storedDay: "2026-12-08", storedCount: 8, now: lateNight, calendar: cal, delta: 1)
        XCTAssertEqual(nextDay.day, "2026-12-09")
        XCTAssertEqual(nextDay.count, 1)
    }

    func testSnippetsParsingAndFiltering() {
        let parsed = StudioSnippetLogic.parse("  On it \n\nSounds good\nOn it\n  Check this out  \n")
        XCTAssertEqual(parsed, ["On it", "Sounds good", "Check this out"])
        XCTAssertEqual(StudioSnippetLogic.matching(query: "sound", in: parsed), ["Sounds good"])
        XCTAssertEqual(StudioSnippetLogic.matching(query: "   ", in: parsed), parsed)
    }

    func testPaletteRankingPrefersTitlePrefixOverSubtitle() {
        let prefixScore = StudioPaletteRanking.score(query: "you", title: "YouTube", subtitle: "Open tab")
        let wordStartScore = StudioPaletteRanking.score(query: "you", title: "Open YouTube", subtitle: "Action")
        let subtitleScore = StudioPaletteRanking.score(query: "you", title: "Video Player", subtitle: "youtube.com")
        let miss = StudioPaletteRanking.score(query: "xyz", title: "YouTube", subtitle: "Browser")

        XCTAssertNotNil(prefixScore)
        XCTAssertNotNil(wordStartScore)
        XCTAssertNotNil(subtitleScore)
        XCTAssertNil(miss)
        XCTAssertGreaterThan(prefixScore!, wordStartScore!)
        XCTAssertGreaterThan(wordStartScore!, subtitleScore!)
    }

    private func marks(_ list: [(String, String?)]) -> [Favorite] {
        list.map { Favorite(title: $0.0, url: "https://\($0.0).com", group: $0.1) }
    }

    func testBookmarkGroupsPutGeneralFirstAndKeepOrder() {
        let items = marks([("a", "Travel"), ("b", nil), ("c", "Profile 2"), ("d", "Travel"), ("e", nil)])
        let out = BookmarkGroups.sections(items)
        XCTAssertEqual(out.map(\.name), ["General", "Travel", "Profile 2"])
        XCTAssertEqual(out.map { $0.items.map(\.title) }, [["b", "e"], ["a", "d"], ["c"]])
        XCTAssertEqual(BookmarkGroups.sections([]), [])
    }

    func testBookmarkMovesBetweenAndInsideGroups() {
        let items = marks([("a", nil), ("b", "Travel"), ("c", nil)])
        let moved = BookmarkGroups.moved(items, id: "https://a.com", to: " travel ")
        XCTAssertEqual(BookmarkGroups.sections(moved).map { $0.items.map(\.title) }, [["c"], ["b", "a"]])
        XCTAssertNil(BookmarkGroups.moved(moved, id: "https://b.com", to: "general").last?.group)
        let nudged = BookmarkGroups.nudged(items, id: "https://c.com", by: -1)
        XCTAssertEqual(BookmarkGroups.sections(nudged)[0].items.map(\.title), ["c", "a"])
        XCTAssertEqual(BookmarkGroups.nudged(items, id: "https://a.com", by: -1), items)
    }

    func testBookmarksSavedBeforeGroupsStillLoad() throws {
        let old = Data(#"[{"title":"A","url":"https://a.com"}]"#.utf8)
        let item = try JSONDecoder().decode([Favorite].self, from: old)[0]
        XCTAssertNil(item.group)
        XCTAssertNil(item.profile)
        XCTAssertEqual(BookmarkProfiles.opening(item.profile, tabProfile: "profile2", tabIsPrivate: false), .here)
    }

    func testBookmarkOpensInTheProfileItWasSavedIn() throws {
        let item = Favorite(title: "Studio", url: "https://studio.youtube.com/", profile: "profile2")
        let back = try JSONDecoder().decode(Favorite.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(back, item)
        XCTAssertEqual(BookmarkProfiles.opening(back.profile, tabProfile: "main", tabIsPrivate: false), .switchTab("profile2"))
        XCTAssertEqual(BookmarkProfiles.opening("profile2", tabProfile: "profile2", tabIsPrivate: false), .here)
        XCTAssertEqual(BookmarkProfiles.opening("main", tabProfile: "profile2", tabIsPrivate: false), .switchTab("main"))
        XCTAssertEqual(BookmarkProfiles.opening("profile2", tabProfile: "main", tabIsPrivate: true), .newTab("profile2"))
        XCTAssertEqual(BookmarkProfiles.opening("main", tabProfile: "main", tabIsPrivate: true), .here)
        XCTAssertEqual(BookmarkProfiles.opening("unknown", tabProfile: "main", tabIsPrivate: false), .here)
        XCTAssertTrue(BookmarkProfiles.matches(saved: nil, current: "profile2"))
        XCTAssertFalse(BookmarkProfiles.matches(saved: "profile2", current: "main"))
        XCTAssertNotEqual(item.id, Favorite(title: "Studio", url: item.url, profile: "main").id)
    }
}
