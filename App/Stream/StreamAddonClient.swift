import Foundation

/// The public Stremio add-on protocol: catalog / meta / stream / subtitles, plain HTTP GETs.
/// Answers are kept in small in-memory caches (count-limited) so going Back is instant,
/// and in the disk HTTP cache so they don't cost RAM.
enum StreamAddonClient {
    final class Box<T> { let value: T; init(_ v: T) { value = v } }
    enum Failure: LocalizedError {
        case noAddon(String), notFound
        var errorDescription: String? {
            switch self {
            case .noAddon(let what): return "None of your add-ons can show \(what) for this title."
            case .notFound: return "Your add-ons didn't find this title."
            }
        }
    }

    private static let metas: NSCache<NSString, Box<StreamMetaDetail>> = { let c = NSCache<NSString, Box<StreamMetaDetail>>(); c.countLimit = 6; return c }()
    private static let catalogs: NSCache<NSString, Box<[StreamMetaPreview]>> = { let c = NSCache<NSString, Box<[StreamMetaPreview]>>(); c.countLimit = 40; return c }()

    static func purge() { metas.removeAllObjects(); catalogs.removeAllObjects() }

    // MARK: catalog

    static func cachedCatalog(_ c: StreamCatalog, extra: [(String, String)] = []) -> [StreamMetaPreview]? {
        catalogs.object(forKey: c.url(extra: extra).absoluteString as NSString)?.value
    }

    static func catalog(_ c: StreamCatalog, extra: [(String, String)] = []) async throws -> [StreamMetaPreview] {
        let url = c.url(extra: extra)
        if let hit = catalogs.object(forKey: url.absoluteString as NSString) { return hit.value }
        let j = try await StreamNet.getJSON(url)
        var seen = Set<String>()
        let list = j.dicts("metas").compactMap(StreamMetaPreview.init).filter { seen.insert($0.id).inserted }
        catalogs.setObject(Box(list), forKey: url.absoluteString as NSString)
        return list
    }

    // MARK: meta

    static func cachedMeta(type: String, id: String) -> StreamMetaDetail? {
        metas.object(forKey: "\(type)/\(id)" as NSString)?.value
    }

    static func meta(type: String, id: String, addons: [StreamAddon]) async throws -> StreamMetaDetail {
        let key = "\(type)/\(id)" as NSString
        if let hit = metas.object(forKey: key) { return hit.value }
        let candidates = addons.filter { $0.supports("meta", type: type, id: id) }
        guard !candidates.isEmpty else {
            AppLog.write("stream: no add-on can show details for this title")
            throw Failure.noAddon("details")
        }
        var lastError: Error = Failure.notFound
        for a in candidates {
            do {
                let j = try await StreamNet.getJSON(a.url("meta", type: type, id: id))
                if let m = j.dict("meta").flatMap(StreamMetaDetail.init) {
                    metas.setObject(Box(m), forKey: key)
                    return m
                }
            } catch { lastError = error }
        }
        throw lastError
    }

    // MARK: streams

    /// Asks every add-on that serves streams for this id, in parallel. `onResult` runs on the main
    /// thread once per add-on (index = position among `candidates`). Returns the tasks so they can be cancelled.
    @MainActor
    static func streams(type: String, id: String, candidates: [StreamAddon],
                        onResult: @escaping @MainActor (Int, Result<[StreamItem], Error>) -> Void) -> [Task<Void, Never>] {
        candidates.enumerated().map { i, a in
            Task { @MainActor in
                let r: Result<[StreamItem], Error>
                do {
                    let j = try await StreamNet.getJSON(a.url("stream", type: type, id: id), timeout: 25)
                    r = .success(j.dicts("streams").map { StreamItem($0, addon: a.name) })
                } catch { r = .failure(error) }
                guard !Task.isCancelled else { return }
                onResult(i, r)
            }
        }
    }

    static func streamAddons(type: String, id: String, addons: [StreamAddon]) -> [StreamAddon] {
        addons.filter { $0.supports("stream", type: type, id: id) }
    }

    /// All streams from all add-ons (used for "next episode"), waiting at most `timeout` seconds.
    static func allStreams(type: String, id: String, addons: [StreamAddon], timeout: Double = 15) async -> [StreamItem] {
        let candidates = streamAddons(type: type, id: id, addons: addons)
        return await withTaskGroup(of: (Int, [StreamItem]).self) { group in
            for (i, a) in candidates.enumerated() {
                group.addTask {
                    let j = try? await StreamNet.getJSON(a.url("stream", type: type, id: id), timeout: timeout)
                    return (i, (j?.dicts("streams") ?? []).map { StreamItem($0, addon: a.name) })
                }
            }
            var byIndex: [Int: [StreamItem]] = [:]
            for await (i, s) in group { byIndex[i] = s }
            return byIndex.keys.sorted().flatMap { byIndex[$0]! }
        }
    }

    // MARK: subtitles

    static func subtitles(type: String, id: String, addons: [StreamAddon], filename: String?) async -> [StreamSubtitle] {
        let candidates = addons.filter { $0.supports("subtitles", type: type, id: id) }
        var extra: [(String, String)] = []
        if let f = filename { extra.append(("filename", f)) }
        return await withTaskGroup(of: (Int, [StreamSubtitle]).self) { group in
            for (i, a) in candidates.enumerated() {
                group.addTask {
                    let j = try? await StreamNet.getJSON(a.url("subtitles", type: type, id: id, extra: extra), timeout: 15)
                    let subs = (j?.dicts("subtitles") ?? []).compactMap { s -> StreamSubtitle? in
                        guard let u = URL.web(s.str("url")) else { return nil }
                        return StreamSubtitle(id: s.str("id") ?? u.absoluteString, url: u, lang: s.str("lang") ?? "und", addon: a.name)
                    }
                    return (i, subs)
                }
            }
            var byIndex: [Int: [StreamSubtitle]] = [:]
            for await (i, s) in group { byIndex[i] = s }
            return byIndex.keys.sorted().flatMap { byIndex[$0]! }
        }
    }
}
