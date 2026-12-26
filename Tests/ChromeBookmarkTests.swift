import XCTest

/// The JSON is what Chrome 159 itself wrote for made-up bookmarks (dates left out).
final class ChromeBookmarkTests: XCTestCase {
    func testADamagedOrLockedListIsNeverLost() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("saved-list-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("bookmarks.json")

        let missing = SavedList.read([Favorite].self, from: file)
        XCTAssertNil(missing.list)
        XCTAssertNil(missing.problem, "a first start is not a problem")

        try Data(#"[{"title":"A","url":"https://example.com"}]"#.utf8).write(to: file)
        XCTAssertEqual(SavedList.read([Favorite].self, from: file).list?.map(\.url), ["https://example.com"])

        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        guard case .untouched = SavedList.read([Favorite].self, from: file).problem else { return XCTFail("a locked file must stay where it is") }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertNotNil(SavedList.read([Favorite].self, from: file).list)

        let damaged = Data(#"[{"title":"A","url":"https://exam"#.utf8)
        try damaged.write(to: file)
        let read = SavedList.read([Favorite].self, from: file, now: Date(timeIntervalSince1970: 7))
        XCTAssertNil(read.list)
        XCTAssertEqual(read.problem, .keptAs("bookmarks-damaged-7.json"))
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("bookmarks-damaged-7.json")), damaged)
    }

    func testAChosenFileThatIsNoBookmarksFileSaysSo() throws {
        XCTAssertThrowsError(try ChromeBookmarkParser.parseChosen(data: Data("just some notes".utf8)))
        XCTAssertEqual(try ChromeBookmarkParser.parseChosen(data: Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL></DL>".utf8)).count, 0)
    }

    func testAChosenFileThatIsDamagedSaysSo() throws {
        XCTAssertThrowsError(try ChromeBookmarkParser.parseChosen(data: Data(#"{"roots": {"bookmark_bar": {"chil"#.utf8)))
        let page = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF=\"https://example.com/a\">A</A></DL>".utf8)
        XCTAssertEqual(try ChromeBookmarkParser.parseChosen(data: page).map(\.url), ["https://example.com/a"])
        let json = Data(#"{"roots":{"other":{"type":"folder","name":"Other","children":[{"type":"url","name":"B","url":"https://example.com/b"}]}}}"#.utf8)
        XCTAssertEqual(try ChromeBookmarkParser.parseChosen(data: json).map(\.url), ["https://example.com/b"])
    }

    private static let chromeFile = #"""
    {
     "roots": {
      "bookmark_bar": {
       "children": [
        {
         "guid": "519718c2-df88-45aa-8fe6-a394244905b1",
         "id": "5",
         "name": "Example Home",
         "type": "url",
         "url": "https://example.com/"
        },
        {
         "guid": "5652898f-c721-4afc-a299-a028618794a7",
         "id": "6",
         "name": "Tom & \"Jerry\" <3",
         "type": "url",
         "url": "https://example.com/a?x=1&y=2"
        },
        {
         "children": [
          {
           "guid": "3e2140b0-247b-4c70-aa7c-c1c26d2886f0",
           "id": "8",
           "name": "Inbox",
           "type": "url",
           "url": "https://mail.example.com/u/0/#inbox"
          },
          {
           "guid": "8737fe4f-55f1-4b4d-86fa-adb6dc5e4700",
           "id": "9",
           "name": "Label",
           "type": "url",
           "url": "https://mail.example.com/u/0/#label/Clients"
          },
          {
           "children": [
            {
             "guid": "06198881-152f-4221-ab0e-a59f848cf8ae",
             "id": "11",
             "name": "书籤 ✨",
             "type": "url",
             "url": "https://xn--r8jz45g.jp/%E3%83%91%E3%82%B9"
            }
           ],
           "guid": "4f25e590-0cba-41cf-93bb-329a0d22ab3f",
           "id": "10",
           "name": "Research",
           "type": "folder"
          }
         ],
         "guid": "1552dfce-be46-456f-9cc4-2ab0c8a711f1",
         "id": "7",
         "name": "Work",
         "type": "folder"
        },
        {
         "guid": "74f3503d-17dc-49c4-b520-157396a790ac",
         "id": "12",
         "name": "Script",
         "type": "url",
         "url": "javascript:alert(1)"
        },
        {
         "guid": "2eceaf3b-4e21-482b-97b5-ee4e902fa623",
         "id": "13",
         "name": "Settings",
         "type": "url",
         "url": "chrome://settings/"
        }
       ],
       "guid": "0bc5d13f-2cba-5d74-951f-3f233fe6c908",
       "id": "1",
       "name": "Bookmarks Bar",
       "type": "folder"
      },
      "other": {
       "children": [
        {
         "guid": "1b8b56c4-89a4-4b03-8707-a014d85aee49",
         "id": "14",
         "name": "Other one",
         "type": "url",
         "url": "https://other.example.com/Page"
        },
        {
         "guid": "c7e748ee-8cb5-4e90-9623-9a0b81b2ab7d",
         "id": "15",
         "name": "Other two, capital differs",
         "type": "url",
         "url": "https://other.example.com/page"
        },
        {
         "guid": "19d59437-b319-435a-81fc-37646451a71d",
         "id": "16",
         "name": "",
         "type": "url",
         "url": "https://untitled.example.com/x"
        },
        {
         "children": [],
         "guid": "143f9797-4393-4879-a365-e365f3c52fe8",
         "id": "17",
         "name": "Empty folder",
         "type": "folder"
        }
       ],
       "guid": "82b081ec-3dd3-529c-8475-ab6c344590dd",
       "id": "2",
       "name": "Other Bookmarks",
       "type": "folder"
      },
      "synced": {
       "children": [],
       "guid": "4cf2e351-0e85-532b-bb37-df045d8f8d0f",
       "id": "3",
       "name": "Mobile Bookmarks",
       "type": "folder"
      }
     },
     "version": 1
    }
    """#

    /// The layout of Chrome's own "Export bookmarks".
    private static let exported = #"""
    <!DOCTYPE NETSCAPE-Bookmark-file-1>
    <!-- This is an automatically generated file. -->
    <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
    <TITLE>Bookmarks</TITLE>
    <H1>Bookmarks</H1>
    <DL><p>
        <DT><H3 ADD_DATE="1" LAST_MODIFIED="2" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
        <DL><p>
            <DT><A HREF="https://example.com/" ADD_DATE="1" ICON="data:image/png;base64,iVBOR/+=">Example Home</A>
            <DT><A HREF="https://example.com/a?x=1&y=2" ADD_DATE="1">Tom &amp; &quot;Jerry&quot; &lt;3</A>
            <DT><H3 ADD_DATE="1" LAST_MODIFIED="2">Work</H3>
            <DL><p>
                <DT><A HREF="https://mail.example.com/u/0/#inbox" ADD_DATE="1">Inbox</A>
                <DT><H3 ADD_DATE="1" LAST_MODIFIED="2">Research &amp; more</H3>
                <DL><p>
                    <DT><A HREF="https://research.example.com/" ADD_DATE="1">Paper</A>
                </DL><p>
                <DT><A HREF="https://mail.example.com/u/0/#label/Clients" ADD_DATE="1">Label</A>
            </DL><p>
            <DT><A HREF="javascript:alert(1)" ADD_DATE="1">Script</A>
        </DL><p>
        <DT><A HREF="https://other.example.com/Page" ADD_DATE="1">Says &amp;lt; twice</A>
        <DT><A HREF="https://untitled.example.com/x" ADD_DATE="1"></A>
    </DL><p>
    """#

    private func rows(_ items: [Favorite]) -> [String] { items.map { "\($0.group ?? "-") | \($0.title) | \($0.url)" } }

    func testChromesOwnFileKeepsFoldersAndSkipsWhatIsNotAWebPage() throws {
        let items = try ChromeBookmarkParser.parse(data: Data(Self.chromeFile.utf8))
        XCTAssertEqual(rows(items), [
            "- | Example Home | https://example.com/",
            "- | Tom & \"Jerry\" <3 | https://example.com/a?x=1&y=2",
            "Work | Inbox | https://mail.example.com/u/0/#inbox",
            "Work | Label | https://mail.example.com/u/0/#label/Clients",
            "Research | 书籤 ✨ | https://xn--r8jz45g.jp/%E3%83%91%E3%82%B9",
            "- | Other one | https://other.example.com/Page",
            "- | Other two, capital differs | https://other.example.com/page",
            "- | untitled.example.com | https://untitled.example.com/x",
        ])
    }

    func testAnExportedFileKeepsItsFolders() {
        XCTAssertEqual(rows(ChromeBookmarkParser.parseHTML(Self.exported)), [
            "- | Example Home | https://example.com/",
            "- | Tom & \"Jerry\" <3 | https://example.com/a?x=1&y=2",
            "Work | Inbox | https://mail.example.com/u/0/#inbox",
            "Research & more | Paper | https://research.example.com/",
            "Work | Label | https://mail.example.com/u/0/#label/Clients",
            "- | Says &lt; twice | https://other.example.com/Page",
            "- | untitled.example.com | https://untitled.example.com/x",
        ])
    }

    func testTheSamePageTwiceComesInOnce() {
        let urls = ["https://Example.com", "https://example.com/", "https://example.com/#", "https://example.com/#a"]
        let kept = ChromeBookmarkParser.dedupe(urls.map { Favorite(title: "x", url: $0) })
        XCTAssertEqual(kept.map(\.url), ["https://Example.com", "https://example.com/#a"])
    }

    func testAFileThatIsNotBookmarksIsRefused() {
        XCTAssertThrowsError(try ChromeBookmarkParser.parse(data: Data("{}".utf8)))
        XCTAssertThrowsError(try ChromeBookmarkParser.parse(data: Data("hello".utf8)))
        XCTAssertEqual(ChromeBookmarkParser.parseHTML("<html><p>hello</p></html>"), [])
    }

    func testFindsEveryProfileAndTheOnesFromTheGoogleAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chrome-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["Profile 10/Bookmarks", "Profile 2/Bookmarks", "Default/AccountBookmarks", "Default/Bookmarks",
                     "Default/EncryptedBookmarks2", "Crashpad/Bookmarks"] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
        }
        XCTAssertEqual(ChromeBookmarkParser.discoverFiles(chromeRoot: root).map { $0.pathComponents.suffix(2).joined(separator: "/") },
                       ["Default/Bookmarks", "Default/AccountBookmarks", "Profile 2/Bookmarks", "Profile 10/Bookmarks"])
        XCTAssertEqual(ChromeBookmarkParser.discoverFiles(chromeRoot: root.appendingPathComponent("missing")), [])
    }
}
