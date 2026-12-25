import XCTest

/// A closed composer with text asks to be saved; a saved draft comes back when the same reply is
/// opened again. An empty composer is simply closed.
@MainActor
final class ComposerDraftStoreTests: XCTestCase {
    private var folder: URL!
    private var file: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("frequency-draft-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("drafts.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAnEmptyDraftDoesNotNeedSaving() {
        XCTAssertTrue(SavedDraft(key: "new", accountID: 1).isEmpty)
        var withBody = SavedDraft(key: "new", accountID: 1)
        withBody.body = "Hello"
        XCTAssertFalse(withBody.isEmpty)
        var withTo = SavedDraft(key: "new", accountID: 1)
        withTo.to = "someone@example.com"
        XCTAssertFalse(withTo.isEmpty)
        var withSubject = SavedDraft(key: "new", accountID: 1)
        withSubject.subject = "Lunch"
        XCTAssertFalse(withSubject.isEmpty)
    }

    func testASavedDraftSurvivesARestart() {
        let store = ComposerDraftStore(url: file)
        store.save(SavedDraft(key: "reply:1:2", accountID: 7, to: "a@b.com",
                              subject: "Re: Hi", body: "See you then"))
        let reopened = ComposerDraftStore(url: file)
        let draft = reopened.draft(for: "reply:1:2")
        XCTAssertEqual(draft?.body, "See you then")
        XCTAssertEqual(draft?.to, "a@b.com")
        XCTAssertEqual(draft?.subject, "Re: Hi")
        XCTAssertEqual(draft?.accountID, 7)
    }

    func testDiscardRemovesTheDraft() {
        let store = ComposerDraftStore(url: file)
        store.save(SavedDraft(key: "new", accountID: 1, body: "throw me away"))
        XCTAssertNotNil(store.draft(for: "new"))
        store.remove("new")
        XCTAssertNil(store.draft(for: "new"))
        XCTAssertNil(ComposerDraftStore(url: file).draft(for: "new"))
    }

    func testNewerDraftWinsWhenTwoShareAKey() {
        let store = ComposerDraftStore(url: file)
        var old = SavedDraft(key: "new", accountID: 1, body: "old")
        old.updatedAt = 1
        var new = SavedDraft(key: "new", accountID: 1, body: "new")
        new.updatedAt = 2
        store.save(old)
        store.save(new)
        XCTAssertEqual(store.draft(for: "new")?.body, "new")
    }

    func testSavedDraftPreservesSendAsAliasAndOwningAccount() {
        let store = ComposerDraftStore(url: file)
        store.save(SavedDraft(key: "new", accountID: 1, from: "Sam <sam@example.com>",
                              to: "friend@example.com", subject: "Hello", body: "Draft body"))
        store.save(SavedDraft(key: "reply:4:9", accountID: 1, from: "sam@example.com",
                              to: "client@example.com", subject: "Re: Hello", inReplyTo: 9, body: "Reply body"))

        let reopened = ComposerDraftStore(url: file)
        let newDraft = reopened.draft(for: "new")
        XCTAssertEqual(newDraft?.accountID, 1)
        XCTAssertEqual(newDraft?.from, "Sam <sam@example.com>")

        let replyDraft = reopened.draft(for: "reply:4:9")
        XCTAssertEqual(replyDraft?.accountID, 1)
        XCTAssertEqual(replyDraft?.from, "sam@example.com")
    }
}
