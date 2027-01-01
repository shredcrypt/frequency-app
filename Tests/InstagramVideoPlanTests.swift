import XCTest

final class InstagramVideoPlanTests: XCTestCase {
    private let cdn = "https://scontent-xyz1-1.cdninstagram.com/"

    private func manifest(_ pictures: [(String, Int, Int, String)], sound: String? = "mp4a.40.5") -> String {
        let reps = pictures.map { name, w, h, codec in
            "<Representation bandwidth=\"\(w * 1000)\" codecs=\"\(codec)\" mimeType=\"video/mp4\" width=\"\(w)\" height=\"\(h)\"><BaseURL>\(cdn)\(name).mp4?a=1&amp;b=2</BaseURL></Representation>"
        }.joined()
        let audio = sound.map { "<AdaptationSet><Representation bandwidth=\"69000\" codecs=\"\($0)\" mimeType=\"audio/mp4\"><BaseURL>\(cdn)sound.mp4</BaseURL></Representation></AdaptationSet>" } ?? ""
        return "<?xml version=\"1.0\"?><MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\"><Period><AdaptationSet>\(reps)</AdaptationSet>\(audio)</Period></MPD>"
    }

    func testReadyFileIsUsedWhenTheStreamIsNoSharper() {
        let p = InstagramVideoPlan(answer: ["file": cdn + "a.mp4", "manifest": manifest([("v", 720, 1280, "avc1.64001f")]), "who": "sam", "code": "Dh-1_x"])
        XCTAssertEqual(p?.video.lastPathComponent, "a.mp4")
        XCTAssertNil(p?.sound)
        XCTAssertEqual(p?.name, "sam Dh-1_x.mp4")
    }

    func testSharperStreamWinsAndKeepsItsSound() {
        let p = InstagramVideoPlan(answer: ["file": cdn + "a.mp4", "manifest": manifest([("low", 720, 1280, "avc1.64001f"), ("top", 1080, 1920, "avc1.640028")])])
        XCTAssertEqual(p?.video.absoluteString, cdn + "top.mp4?a=1&b=2")
        XCTAssertEqual(p?.sound?.lastPathComponent, "sound.mp4")
    }

    func testFormatsTheMacCantOpenAreLeftOut() {
        let s = InstagramVideoPlan.stream(in: manifest([("vp9", 1080, 1920, "vp09.00.40.08"), ("h264", 720, 1280, "avc1.64001f")]))
        XCTAssertEqual(s?.video.lastPathComponent, "h264.mp4")
    }

    func testNeverSavesSilentlyWithoutTheSound() {
        let odd = manifest([("top", 1080, 1920, "avc1.640028")], sound: "opus")
        XCTAssertEqual(InstagramVideoPlan(answer: ["file": cdn + "a.mp4", "manifest": odd])?.video.lastPathComponent, "a.mp4")
        XCTAssertNil(InstagramVideoPlan(answer: ["manifest": odd]))
        // A video that has no sound at all is fine.
        XCTAssertNotNil(InstagramVideoPlan(answer: ["manifest": manifest([("top", 1080, 1920, "avc1.640028")], sound: nil)]))
    }

    func testOnlyInstagramsFileServers() {
        for bad in ["http://a.cdninstagram.com/a.mp4", "https://evil.com/a.mp4", "https://cdninstagram.com.evil.com/a.mp4", "https://evilcdninstagram.com/a.mp4",
                    "https://u:p@a.cdninstagram.com/a.mp4", "https://a.cdninstagram.com:8443/a.mp4", "file:///etc/passwd"] {
            XCTAssertNil(InstagramVideoPlan(answer: ["file": bad]), bad)
        }
        XCTAssertNotNil(InstagramVideoPlan(answer: ["file": "https://instagram.fdps1-1.fna.fbcdn.net/a.mp4"]))
    }

    func testNamesAreSafe() {
        let t = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(InstagramVideoPlan.name(who: "../../x", code: "a/b", now: t), "x ab.mp4")
        XCTAssertFalse(InstagramVideoPlan.name(who: "../../x", code: "a/b", now: t).contains("/"))
        XCTAssertFalse(InstagramVideoPlan.name(who: "...", code: nil, now: t).hasPrefix("."))
        XCTAssertTrue(InstagramVideoPlan.name(who: nil, code: nil, now: t).hasPrefix("Instagram "))
    }

    func testBrokenListIsNotAVideo() {
        XCTAssertNil(InstagramVideoPlan.stream(in: "<MPD"))
        XCTAssertNil(InstagramVideoPlan.stream(in: ""))
        XCTAssertNil(InstagramVideoPlan(answer: [:]))
    }
}
