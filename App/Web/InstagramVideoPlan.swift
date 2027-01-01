import Foundation

/// What the page said about the video on screen, turned into something that can be fetched. No page and no network here,
/// so the rules can be tested.
struct InstagramVideoPlan: Equatable {
    /// One ready-made file with its sound, or a picture-only file plus its sound (`sound`), which are joined on this Mac.
    let video: URL
    let sound: URL?
    let name: String

    /// The sharpest picture and the best sound in a stream's list, in formats every Mac app can open.
    struct Stream: Equatable {
        let video: URL
        let sound: URL?
        let shortSide: Int
        /// The list has sound this Mac can't put in the file: saving without a word would give a silent video.
        let soundLeftOut: Bool
    }

    /// nil: the page gave nothing that can be fetched.
    init?(answer: [String: Any], now: Date = Date(), allow: (URL) -> Bool = InstagramVideoPlan.allowed) {
        func link(_ key: String) -> URL? {
            (answer[key] as? String).flatMap { URL(string: $0) }.flatMap { allow($0) ? $0 : nil }
        }
        let file = link("file")
        let stream = (answer["manifest"] as? String).flatMap { Self.stream(in: $0, allow: allow) }
        // Instagram's ready-made file is 720 wide at most. Above that, only the stream has the full picture.
        if let stream, !stream.soundLeftOut, file == nil || stream.shortSide > 720 {
            video = stream.video
            sound = stream.sound
        } else if let file {
            video = file
            sound = nil
        } else {
            return nil
        }
        name = Self.name(who: answer["who"] as? String, code: answer["code"] as? String, now: now)
    }

    /// Only Instagram's own file servers. Anything else a page hands over is ignored.
    static func allowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host.hasSuffix(".cdninstagram.com") || host.hasSuffix(".fbcdn.net")
    }

    /// "natgeo DhnuzjmBavF.mp4", so a saved video can be found again on Instagram.
    static func name(who: String?, code: String?, now: Date) -> String {
        func clean(_ s: String?) -> String? {
            let t = (s ?? "").filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }.drop { $0 == "." }.prefix(60)
            return t.isEmpty ? nil : String(t)
        }
        let who = clean(who) ?? "Instagram"
        if let code = clean(code) { return "\(who) \(code).mp4" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(who) \(f.string(from: now)).mp4"
    }

    static func stream(in manifest: String, allow: (URL) -> Bool = InstagramVideoPlan.allowed) -> Stream? {
        guard manifest.utf8.count < 2_000_000, !manifest.contains("<!DOCTYPE"), !manifest.contains("<!ENTITY"),
              let doc = try? XMLDocument(xmlString: manifest, options: [.nodeLoadExternalEntitiesNever]),
              let nodes = try? doc.nodes(forXPath: "//*[local-name()='Representation']") else { return nil }
        var pictures: [(url: URL, side: Int, rate: Int)] = [], sounds: [(url: URL, rate: Int)] = []
        var anySound = false
        for case let rep as XMLElement in nodes {
            func attribute(_ key: String) -> String {
                rep.attribute(forName: key)?.stringValue ?? (rep.parent as? XMLElement)?.attribute(forName: key)?.stringValue ?? ""
            }
            let kind = attribute("mimeType"), codec = attribute("codecs").lowercased(), rate = Int(attribute("bandwidth")) ?? 0
            if kind.hasPrefix("audio/") { anySound = true }
            guard let text = (try? rep.nodes(forXPath: "*[local-name()='BaseURL']"))?.first?.stringValue,
                  let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), allow(url) else { continue }
            if kind.hasPrefix("video/"), ["avc1", "avc3", "hvc1", "hev1"].contains(where: codec.hasPrefix) {
                pictures.append((url, min(Int(attribute("width")) ?? 0, Int(attribute("height")) ?? 0), rate))
            } else if kind.hasPrefix("audio/"), codec.hasPrefix("mp4a") {
                sounds.append((url, rate))
            }
        }
        guard let best = pictures.max(by: { ($0.side, $0.rate) < ($1.side, $1.rate) }) else { return nil }
        let sound = sounds.max { $0.rate < $1.rate }?.url
        return Stream(video: best.url, sound: sound, shortSide: best.side, soundLeftOut: anySound && sound == nil)
    }
}
