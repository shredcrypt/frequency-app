import AppKit

enum StreamContentType {
    static func plural(_ t: String) -> String {
        switch t {
        case "movie": return "Movies"
        case "series": return "Series"
        case "channel": return "Channels"
        case "tv": return "TV"
        case "anime": return "Anime"
        default: return t.capitalized
        }
    }
}

enum StreamPosterShape: String {
    case poster, landscape, square
    init(_ s: String?) {
        switch s {
        case "landscape": self = .landscape
        case "square": self = .square
        default: self = .poster
        }
    }
    /// On-screen artwork size in points.
    var size: NSSize {
        switch self {
        case .poster: return NSSize(width: 132, height: 198)
        case .landscape: return NSSize(width: 236, height: 133)
        case .square: return NSSize(width: 160, height: 160)
        }
    }
}

/// One tile in a catalog.
struct StreamMetaPreview: Hashable {
    let id: String
    let type: String
    let name: String
    let poster: URL?
    let shape: StreamPosterShape
    let year: String?

    init?(_ j: StreamJSON) {
        guard let id = j.str("id"), let type = j.str("type") else { return nil }
        self.id = id
        self.type = type
        name = j.str("name") ?? id
        poster = .web(j.str("poster"))
        shape = StreamPosterShape(j.str("posterShape"))
        year = j.str("releaseInfo") ?? j.str("year")
    }
    init(id: String, type: String, name: String, poster: URL?, shape: StreamPosterShape, year: String? = nil) {
        self.id = id; self.type = type; self.name = name; self.poster = poster; self.shape = shape; self.year = year
    }
    var ref: StreamMetaRef { StreamMetaRef(id: id, type: type, name: name, poster: poster, background: nil, shape: shape) }
}

/// The few facts about a title that travel between screens.
struct StreamMetaRef {
    let id: String
    let type: String
    let name: String
    let poster: URL?
    let background: URL?
    let shape: StreamPosterShape
}

struct StreamVideo {
    let id: String
    let title: String
    let season: Int?
    let episode: Int?
    let released: Date?
    let thumbnail: URL?
    let overview: String?

    init?(_ j: StreamJSON) {
        guard let id = j.str("id") else { return nil }
        self.id = id
        season = j.int("season")
        episode = j.int("episode") ?? j.int("number")
        let t = j.str("title") ?? j.str("name")
        title = t ?? (episode.map { "Episode \($0)" } ?? "StreamVideo")
        released = StreamISO.date(j.str("released") ?? j.str("firstAired"))
        thumbnail = .web(j.str("thumbnail"))
        overview = j.str("overview") ?? j.str("description")
    }

    /// "S1 E3"
    var code: String? {
        guard let e = episode else { return nil }
        if let s = season { return s == 0 ? "Special \(e)" : "S\(s) E\(e)" }
        return "E\(e)"
    }
    var isUpcoming: Bool { (released ?? .distantPast) > Date() }
}

struct StreamMetaDetail {
    let id: String
    let type: String
    let name: String
    let poster: URL?
    let background: URL?
    let shape: StreamPosterShape
    let description: String?
    let releaseInfo: String?
    let runtime: String?
    let rating: String?
    let genres: [String]
    let videos: [StreamVideo]
    let defaultVideoId: String?

    init?(_ j: StreamJSON) {
        guard let id = j.str("id"), let type = j.str("type") else { return nil }
        self.id = id
        self.type = type
        name = j.str("name") ?? id
        poster = .web(j.str("poster"))
        background = .web(j.str("background"))
        shape = StreamPosterShape(j.str("posterShape"))
        description = j.str("description")
        releaseInfo = j.str("releaseInfo") ?? j.str("year")
        runtime = j.str("runtime")
        rating = j.str("imdbRating")
        var g = j.strs("genres")
        if g.isEmpty { g = j.strs("genre") }
        if g.isEmpty { g = j.dicts("links").filter { $0.str("category") == "Genres" }.compactMap { $0.str("name") } }
        genres = g
        defaultVideoId = j.dict("behaviorHints")?.str("defaultVideoId")
        // Sort by season then episode; specials (season 0) last; keep add-on order otherwise.
        let vids = j.dicts("videos").compactMap(StreamVideo.init)
        videos = vids.enumerated().sorted { a, b in
            let sa = a.element.season.map { $0 == 0 ? Int.max : $0 } ?? -1
            let sb = b.element.season.map { $0 == 0 ? Int.max : $0 } ?? -1
            if sa != sb { return sa < sb }
            let ea = a.element.episode ?? Int.max, eb = b.element.episode ?? Int.max
            if ea != eb { return ea < eb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Movies (and single-video items) play the title itself.
    var hasEpisodes: Bool { !(videos.isEmpty || (videos.count == 1 && videos[0].id == id)) && defaultVideoId == nil }
    var movieVideoId: String { defaultVideoId ?? id }
    var ref: StreamMetaRef { StreamMetaRef(id: id, type: type, name: name, poster: poster, background: background, shape: shape) }

    /// Season numbers in display order (specials last). nil-season videos form one group (-1).
    var seasons: [Int] {
        var seen: [Int] = []
        for v in videos { let s = v.season ?? -1; if !seen.contains(s) { seen.append(s) } }
        return seen
    }
    func videos(inSeason s: Int) -> [StreamVideo] { videos.filter { ($0.season ?? -1) == s } }
    func video(_ id: String?) -> StreamVideo? { id.flatMap { vid in videos.first { $0.id == vid } } }
    /// The episode after this one (skipping into the next season, never into specials).
    func next(after id: String) -> StreamVideo? {
        guard let i = videos.firstIndex(where: { $0.id == id }), i + 1 < videos.count else { return nil }
        let n = videos[i + 1]
        if n.season == 0 && videos[i].season != 0 { return nil }
        return n
    }
}

/// One playback option an add-on offered.
struct StreamItem {
    enum Kind { case playable(URL), external(URL), unsupported }
    let raw: StreamJSON
    let addon: String
    let name: String
    let detail: String
    let kind: Kind
    let headers: [String: String]
    let bingeGroup: String?
    let filename: String?

    init(_ j: StreamJSON, addon: String) {
        raw = j
        self.addon = addon
        name = j.str("name") ?? addon
        detail = j.str("description") ?? j.str("title") ?? ""
        let hints = j.dict("behaviorHints") ?? [:]
        bingeGroup = hints.str("bingeGroup")
        filename = hints.str("filename")
        var h: [String: String] = [:]
        if let req = hints.dict("proxyHeaders")?.dict("request") {
            for (k, v) in req { if let s = v as? String { h[k] = s } }
        }
        headers = h
        if let u = URL.web(j.str("url")), !StreamItem.needsStremioServer(u) {
            kind = .playable(u)
        } else if let ext = URL.web(j.str("externalUrl")) {
            kind = .external(ext)
        } else if let yt = j.str("ytId"), let u = URL(string: "https://www.youtube.com/watch?v=\(yt)") {
            kind = .external(u)
        } else {
            // Torrents (infoHash / magnet), archives, Usenet… all need a streaming engine this app doesn't have.
            kind = .unsupported
        }
    }

    /// Links that point at the official app's local streaming server (it isn't running here).
    static func needsStremioServer(_ u: URL) -> Bool {
        let host = u.host?.lowercased() ?? ""
        return (host == "127.0.0.1" || host == "localhost") && [11470, 12470].contains(u.port ?? 0)
    }

    var isPlayable: Bool { if case .playable = kind { return true }; return false }
    var url: URL? {
        switch kind {
        case .playable(let u), .external(let u): return u
        case .unsupported: return nil
        }
    }
}

struct StreamSubtitle {
    let id: String
    let url: URL
    let lang: String
    let addon: String
}

struct StreamCatalog {
    let addonBase: String
    let addonName: String
    let type: String
    let id: String
    let name: String
    let extras: [String]
    let required: [String]
    let genres: [String]

    init?(_ j: StreamJSON, addonBase: String, addonName: String) {
        guard let type = j.str("type"), let id = j.str("id") else { return nil }
        self.addonBase = addonBase
        self.addonName = addonName
        self.type = type
        self.id = id
        name = j.str("name") ?? StreamContentType.plural(type)
        var ex: [String] = [], req: [String] = [], gen: [String] = []
        for e in j.dicts("extra") {
            guard let n = e.str("name") else { continue }
            ex.append(n)
            if e.bool("isRequired") { req.append(n) }
            if n == "genre" { gen = e.strs("options") }
        }
        ex += j.strs("extraSupported").filter { !ex.contains($0) }
        req += j.strs("extraRequired").filter { !req.contains($0) }
        if gen.isEmpty { gen = j.strs("genres") }
        extras = ex
        required = req
        genres = gen
    }

    var onHome: Bool { required.isEmpty }
    var searchable: Bool { extras.contains("search") }
    var pageable: Bool { extras.contains("skip") }
    var title: String { "\(name) · \(StreamContentType.plural(type))" }
    var key: String { "\(addonBase)|\(type)|\(id)" }

    func url(extra: [(String, String)] = []) -> URL {
        var path = "\(addonBase)/catalog/\(StreamAddon.enc(type))/\(StreamAddon.enc(id))"
        if !extra.isEmpty {
            path += "/" + extra.map { "\($0.0)=\(StreamAddon.encComponent($0.1))" }.joined(separator: "&")
        }
        return URL(string: path + ".json")!
    }
}

struct StreamAddon {
    struct Resource { let name: String; let types: [String]?; let idPrefixes: [String]? }

    let transportUrl: String
    let base: String
    let manifest: StreamJSON
    let resources: [Resource]
    let catalogs: [StreamCatalog]

    init?(transportUrl: String, manifest: StreamJSON) {
        guard let u = URL(string: transportUrl), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        self.transportUrl = transportUrl
        var b = transportUrl
        if let q = b.firstIndex(of: "?") { b = String(b[..<q]) }
        if b.hasSuffix("/manifest.json") { b = String(b.dropLast("/manifest.json".count)) }
        while b.hasSuffix("/") { b.removeLast() }
        base = b
        self.manifest = manifest
        resources = (manifest["resources"] as? [Any] ?? []).compactMap { r in
            if let s = r as? String { return Resource(name: s, types: nil, idPrefixes: nil) }
            if let d = r as? StreamJSON, let n = d.str("name") {
                return Resource(name: n, types: d["types"] as? [String], idPrefixes: d["idPrefixes"] as? [String])
            }
            return nil
        }
        let name = manifest.str("name") ?? "Add-on"
        catalogs = manifest.dicts("catalogs").compactMap { StreamCatalog($0, addonBase: b, addonName: name) }
    }
    init?(json: StreamJSON) {
        guard let t = json.str("transportUrl"), let m = json.dict("manifest") else { return nil }
        self.init(transportUrl: t, manifest: m)
    }
    var json: StreamJSON { ["transportUrl": transportUrl, "manifest": manifest] }

    var name: String { manifest.str("name") ?? "Add-on" }
    /// Add-ons served by the official app's local server can't be reached from here.
    var isLocalOnly: Bool {
        let host = URL(string: transportUrl)?.host?.lowercased() ?? ""
        return host == "127.0.0.1" || host == "localhost"
    }

    func supports(_ resource: String, type: String, id: String) -> Bool {
        guard !isLocalOnly, let r = resources.first(where: { $0.name == resource }) else { return false }
        let types = r.types ?? manifest.strs("types")
        if !types.isEmpty && !types.contains(type) { return false }
        let prefixes = r.idPrefixes ?? (manifest["idPrefixes"] as? [String])
        if let p = prefixes, !p.isEmpty, !p.contains(where: { id.hasPrefix($0) }) { return false }
        return true
    }

    func url(_ resource: String, type: String, id: String, extra: [(String, String)] = []) -> URL {
        var path = "\(base)/\(resource)/\(StreamAddon.enc(type))/\(StreamAddon.enc(id))"
        if !extra.isEmpty { path += "/" + extra.map { "\($0.0)=\(StreamAddon.encComponent($0.1))" }.joined(separator: "&") }
        return URL(string: path + ".json")!
    }

    static func enc(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
    /// Like JavaScript's encodeURIComponent (what the add-on SDK expects).
    static func encComponent(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

/// Things worth taking a request for playback.
struct StreamPlayRequest {
    var ref: StreamMetaRef
    var videoId: String
    var video: StreamVideo?
    var stream: StreamItem
    var start: Double
    var next: StreamVideo?
    /// Playing a link remembered from last time (it may have expired).
    var fromSaved: Bool

    var title: String {
        if let v = video, let code = v.code { return "\(ref.name) — \(code) · \(v.title)" }
        return ref.name
    }
}
