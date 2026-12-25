import XCTest

final class PasteLogicTests: XCTestCase {
    func testScreenshotIsAttached() {
        // ⌘⇧⌃4 puts only picture data on the clipboard.
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: true, text: nil), .image)
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: true, text: "  \n"), .image)
    }

    func testFinderFilesAreAttachedEvenWithNameAndIcon() {
        // Finder copy: the file, its name as text, and its icon as a picture.
        XCTAssertEqual(PasteLogic.decide(hasFiles: true, hasImage: true, text: "Report.pdf"), .files)
        XCTAssertEqual(PasteLogic.decide(hasFiles: true, hasImage: false, text: nil), .files)
    }

    func testPlainTextPastesAsText() {
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: false, text: "hello"), .text)
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: false, text: nil), .text)
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: false, text: "https://example.com"), .text)
    }

    func testCopyImageFromBrowserIsThePicture() {
        // Safari/Chrome "Copy Image": picture data plus the picture's address.
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: true, text: "https://example.com/cat.png"), .image)
    }

    func testSpreadsheetCellsStayText() {
        // Numbers/Excel/Keynote: the words, plus a picture of the words.
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: true, text: "Total\t42"), .text)
        XCTAssertEqual(PasteLogic.decide(hasFiles: false, hasImage: true, text: "a sentence with words"), .text)
    }

    func testSingleLink() {
        XCTAssertTrue(PasteLogic.isSingleLink("https://a.b/c.png"))
        XCTAssertFalse(PasteLogic.isSingleLink("see https://a.b/c.png"))
        XCTAssertFalse(PasteLogic.isSingleLink("word"))
    }

    func testImageName() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let d = Date(timeIntervalSince1970: 3 * 3600 + 4 * 60 + 5)
        XCTAssertEqual(PasteLogic.imageName(ext: "png", at: d, calendar: cal), "Pasted image 03.04.05.png")
    }
}
