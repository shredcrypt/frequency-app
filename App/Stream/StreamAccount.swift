import AppKit
import Security

// MARK: - Stremio account API (api.strem.io)

enum StreamAPIError: LocalizedError {
    case wrongLogin, expired, offline, server(String)
    var errorDescription: String? {
        switch self {
        case .wrongLogin: return "That email and password don't match a Stremio account. Check them and try again."
        case .expired: return "Your sign-in has expired. Please sign in again."
        case .offline: return "Can't reach Stremio right now. Check your internet connection and try again."
        case .server(let m): return "Stremio couldn't do that right now (\(m)). Please try again in a moment."
        }
    }
}

enum StreamStremioAPI {
    /// Ephemeral: nothing about the account (key, library) is cached on disk by URLSession.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        return URLSession(configuration: c)
    }()

    static func call(_ method: String, _ body: StreamJSON, isLogin: Bool = false) async throws -> Any {
        var r = URLRequest(url: URL(string: "https://api.strem.io/api/\(method)")!, timeoutInterval: 25)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: r) } catch {
            let failure = StreamNet.isOffline(error) ? StreamAPIError.offline : StreamAPIError.server(error.localizedDescription)
            AppLog.write("stream: Stremio \(method) failed: \(failure.localizedDescription)")
            throw failure
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? StreamJSON else {
            AppLog.write("stream: Stremio \(method) sent an unreadable answer")
            throw StreamAPIError.server("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        if let e = obj.dict("error") {
            let msg = e.str("message") ?? "unknown error"
            let m = msg.lowercased()
            if isLogin {
                if m.contains("passphrase") || m.contains("password") || m.contains("not found") || m.contains("wrong") || m.contains("invalid") {
                    throw StreamAPIError.wrongLogin
                }
                throw StreamAPIError.server(msg)
            }
            if m.contains("session") || m.contains("auth") || e.int("code") == 1 { throw StreamAPIError.expired }
            throw StreamAPIError.server(msg)
        }
        guard let res = obj["result"] else { throw StreamAPIError.server("empty reply") }
        return res
    }
}

// MARK: - Library item (kept as the raw StreamJSON so fields we don't know about survive a round-trip)

struct StreamLibItem {
    let raw: StreamJSON
    var id: String { raw.str("_id") ?? "" }
    var name: String { raw.str("name") ?? id }
    var type: String { raw.str("type") ?? "movie" }
    var poster: URL? { .web(raw.str("poster")) }
    var shape: StreamPosterShape { StreamPosterShape(raw.str("posterShape")) }
    var removed: Bool { raw.bool("removed") }
    var temp: Bool { raw.bool("temp") }
    var state: StreamJSON { raw.dict("state") ?? [:] }
    /// Seconds.
    var offset: Double { (state.num("timeOffset") ?? 0) / 1000 }
    var duration: Double { (state.num("duration") ?? 0) / 1000 }
    var videoId: String? { state.str("video_id") }
    var mtime: Date { StreamISO.date(raw.str("_mtime")) ?? .distantPast }
    var lastWatched: Date { StreamISO.date(state.str("lastWatched")) ?? mtime }

    var inLibrary: Bool { !removed && !temp }
    /// Same rule as the official apps.
    var inContinueWatching: Bool { type != "other" && (!removed || temp) && offset > 0 }
    var progress: Double? { duration > 0 ? min(1, offset / duration) : nil }
    var preview: StreamMetaPreview { StreamMetaPreview(id: id, type: type, name: name, poster: poster, shape: shape) }
    var ref: StreamMetaRef { StreamMetaRef(id: id, type: type, name: name, poster: poster, background: nil, shape: shape) }
}

// MARK: - StreamAccount: session, add-ons, library, progress sync

@MainActor
final class StreamAccount {
    static let shared = StreamAccount()
    static let didChange = Notification.Name("LeanStream.accountChanged")
    static let libraryDidChange = Notification.Name("LeanStream.libraryChanged")

    enum Mode: Equatable { case signedOut, guest, user }

    private(set) var mode: Mode = .signedOut
    private(set) var email: String?
    private var authKey: String?
    private(set) var addons: [StreamAddon] = []
    private var items: [String: StreamJSON] = [:]
    /// Banner text (offline, refresh problems). nil = all good.
    private(set) var status: String?
    /// Shown on the sign-in screen after a sign-out we didn't ask for.
    var signInMessage: String?

    private var lastRefresh: Date?
    private var refreshing = false
    private var pending: Set<String> = []     // library items changed here but not yet saved to the account
    private var pushing = false
    private var pushAgain = false
    private var saveWork: DispatchWorkItem?

    private static let defaultAddonURLs = ["https://v3-cinemeta.strem.io/manifest.json",
                                           "https://opensubtitles-v3.strem.io/manifest.json"]

    private var filePrefix: String { mode == .guest ? "guest-" : "" }

    // MARK: lifecycle

    func restore() {
        // The same account is shared by the Stream tab and any separate Stream window.
        guard mode == .signedOut else { return }
        let saved = StreamKeychain.read("authKey")
        if let key = saved.value {
            authKey = key
            mode = .user
            // The email is only a label. If the old suite lost it, the login form's last email
            // is a safe fallback; neither is used to decide whether we are signed in.
            email = StreamDefaults.shared.string(forKey: "email")
                ?? StreamDefaults.shared.string(forKey: "lastEmail")
            signInMessage = nil
            AppLog.write("stream: saved sign-in restored")
        } else if saved.status != errSecItemNotFound {
            // The key may still be there; the Keychain just could not be read yet. Never delete it.
            signInMessage = "Couldn't read the saved sign-in on this Mac. Unlock your Mac, then reopen Stream."
            AppLog.write("stream: couldn't read the saved sign-in (Keychain status \(saved.status))")
            return
        } else if StreamDefaults.shared.bool(forKey: "guest") {
            mode = .guest
            signInMessage = nil
            AppLog.write("stream: guest mode restored")
        } else {
            // A stale email label must never make the app look signed in when there is no saved key.
            StreamDefaults.shared.removeObject(forKey: "email")
            AppLog.write("stream: no saved sign-in on this Mac")
            return
        }
        loadCaches()
        Task { await refresh() }
    }

    private func loadCaches() {
        addons = (StreamDisk.read("\(filePrefix)addons.json") as? [StreamJSON] ?? []).compactMap(StreamAddon.init(json:))
        items = [:]
        for it in StreamDisk.read("\(filePrefix)library.json") as? [StreamJSON] ?? [] {
            if let id = it.str("_id") { items[id] = it }
        }
        pending = Set(StreamDisk.read("\(filePrefix)pending.json") as? [String] ?? [])
    }

    func signIn(email: String, password: String) async throws {
        let r = try await StreamStremioAPI.call("login", ["type": "Login", "email": email, "password": password, "facebook": false], isLogin: true)
        guard let res = r as? StreamJSON, let key = res.str("authKey") else { throw StreamAPIError.server("unexpected reply") }
        guard StreamKeychain.set(key, for: "authKey") else {
            AppLog.write("stream: could not save the sign-in to the Keychain")
            throw StreamAPIError.server("couldn't save the sign-in to your Keychain")
        }
        let em = res.dict("user")?.str("email") ?? email
        StreamDefaults.shared.set(em, forKey: "email")
        StreamDefaults.shared.set(false, forKey: "guest")
        authKey = key
        self.email = em
        mode = .user
        signInMessage = nil
        items = [:]; addons = []; pending = []
        StreamLastStreams.clear()
        await refresh(force: true)
        AppLog.write("stream: signed in")
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Test hook: pretend to be signed in with a given key (used to check the expired-sign-in path).
    /// Never replaces a real sign-in.
    func debugUseKey(_ key: String) {
        guard mode != .user, StreamKeychain.get("authKey") == nil, StreamKeychain.set(key, for: "authKey") else {
            AppLog.write("stream: developer sign-in key was ignored (a real sign-in already exists)")
            return
        }
        StreamDefaults.shared.set(false, forKey: "guest")
        StreamDefaults.shared.set("test@example.invalid", forKey: "email")
        authKey = key; email = "test@example.invalid"; mode = .user
        items = [:]; addons = []; pending = []
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        Task { await refresh(force: true) }
    }

    func startGuest() {
        StreamDefaults.shared.set(true, forKey: "guest")
        mode = .guest
        signInMessage = nil
        loadCaches()
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        Task { await refresh(force: true) }
    }

    /// Saves anything still unsent, then forgets the account on this Mac.
    func signOut(message: String? = nil) {
        let key = authKey
        let wasUser = mode == .user
        let finish = { [weak self] in
            guard let self else { return }
            if wasUser, let key { Task.detached { _ = try? await StreamStremioAPI.call("logout", ["type": "Logout", "authKey": key]) } }
            self.forget(message: message)
        }
        if wasUser && !pending.isEmpty { flushPending(timeout: 4, then: finish) } else { finish() }
    }

    /// The account said our key is no longer valid.
    private func expire() {
        AppLog.write("stream: sign-in expired; back to the sign-in screen")
        forget(message: StreamAPIError.expired.errorDescription)
    }

    private func forget(message: String?) {
        if mode == .user {
            StreamKeychain.delete("authKey")
            for f in ["addons.json", "library.json", "pending.json"] { StreamDisk.remove(f) }
            StreamLastStreams.clear()
        } else if mode == .guest {
            StreamDefaults.shared.set(false, forKey: "guest")
        }
        StreamDefaults.shared.removeObject(forKey: "email")
        authKey = nil; email = nil
        items = [:]; addons = []; pending = []
        status = nil
        mode = .signedOut
        signInMessage = message
        StreamAddonClient.purge()
        AppLog.write("stream: signed out")
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    // MARK: refresh

    func refreshIfStale() {
        guard mode != .signedOut else { return }
        if let t = lastRefresh, Date().timeIntervalSince(t) < 600 { return }
        Task { await refresh() }
    }

    func refresh(force: Bool = false) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let addonsBefore = addons.map(\.transportUrl)
        switch mode {
        case .signedOut:
            return
        case .guest:
            if addons.isEmpty || force {
                var list: [StreamAddon] = []
                for u in Self.defaultAddonURLs {
                    if let m = try? await StreamNet.getJSON(URL(string: u)!), let a = StreamAddon(transportUrl: u, manifest: m) { list.append(a) }
                }
                if !list.isEmpty { addons = list; StreamDisk.write(list.map(\.json), "guest-addons.json"); status = nil }
                else if addons.isEmpty { status = "Can't reach the internet right now." }
            }
        case .user:
            guard let key = authKey else { return }
            do {
                async let a = StreamStremioAPI.call("addonCollectionGet", ["type": "AddonCollectionGet", "authKey": key, "update": true])
                async let l = StreamStremioAPI.call("datastoreGet", ["authKey": key, "collection": "libraryItem", "ids": [String](), "all": true])
                let (ar, lr) = try await (a, l)
                guard mode == .user, authKey == key else { return }
                let list = ((ar as? StreamJSON)?.dicts("addons") ?? []).compactMap { d -> StreamAddon? in
                    guard let t = d.str("transportUrl"), let m = d.dict("manifest") else { return nil }
                    return StreamAddon(transportUrl: t, manifest: m)
                }
                if !list.isEmpty { addons = list; StreamDisk.write(list.map(\.json), "addons.json") }
                merge(server: (lr as? [Any] ?? []).compactMap { $0 as? StreamJSON })
                status = nil
            } catch StreamAPIError.expired {
                expire(); return
            } catch StreamAPIError.offline {
                status = "You're offline. Showing what was saved on this Mac."
                AppLog.write("stream: offline; showing what was saved on this Mac")
            } catch {
                status = (error as? LocalizedError)?.errorDescription ?? "Couldn't refresh from Stremio."
                AppLog.write("stream: refresh failed: \(status ?? "")")
            }
        }
        lastRefresh = Date()
        if addons.map(\.transportUrl) != addonsBefore {
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
        NotificationCenter.default.post(name: Self.libraryDidChange, object: nil)
        flushPending()
    }

    /// Server copy wins unless we changed the item here more recently and haven't sent it yet.
    private func merge(server: [StreamJSON]) {
        var merged: [String: StreamJSON] = [:]
        for it in server { if let id = it.str("_id") { merged[id] = it } }
        for id in pending {
            guard let local = items[id] else { pending.remove(id); continue }
            let lm = StreamISO.date(local.str("_mtime")) ?? .distantPast
            if let s = merged[id], (StreamISO.date(s.str("_mtime")) ?? .distantPast) > lm {
                pending.remove(id)
            } else {
                merged[id] = local
            }
        }
        items = merged
        saveSoon()
    }

    // MARK: reading

    func item(_ id: String) -> StreamLibItem? { items[id].map(StreamLibItem.init) }

    var continueWatching: [StreamLibItem] {
        items.values.compactMap { raw -> (StreamLibItem, Date)? in
            let item = StreamLibItem(raw: raw)
            return item.inContinueWatching ? (item, item.lastWatched) : nil
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }
    var library: [StreamLibItem] {
        items.values.compactMap { raw -> (StreamLibItem, Date)? in
            let item = StreamLibItem(raw: raw)
            return item.inLibrary ? (item, item.mtime) : nil
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }
    var libraryCount: Int { items.values.filter { StreamLibItem(raw: $0).inLibrary }.count }

    // MARK: writing

    private func newItem(_ ref: StreamMetaRef) -> StreamJSON {
        let now = StreamISO.string()
        return ["_id": ref.id, "name": ref.name, "type": ref.type,
                "poster": ref.poster?.absoluteString ?? NSNull(), "posterShape": ref.shape.rawValue,
                "removed": true, "temp": true, "_ctime": now, "_mtime": now,
                "state": ["lastWatched": now, "timeWatched": 0, "timeOffset": 0, "overallTimeWatched": 0,
                          "timesWatched": 0, "flaggedWatched": 0, "duration": 0,
                          "video_id": NSNull(), "watched": NSNull(), "noNotif": false] as StreamJSON,
                "behaviorHints": ["defaultVideoId": NSNull(), "featuredVideoId": NSNull(), "hasScheduledVideos": false] as StreamJSON]
    }

    private func intValue(_ any: Any?) -> Int {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(Double(s) ?? 0) }
        return 0
    }

    /// Records where playback is. All numbers are written as whole milliseconds (the account expects integers).
    func recordProgress(_ ref: StreamMetaRef, videoId: String, position: Double, duration: Double,
                        watched: Double, finished: Bool, countView: Bool, push: Bool) {
        guard mode != .signedOut, duration > 0, position.isFinite else { return }
        var it = items[ref.id] ?? newItem(ref)
        var st = it.dict("state") ?? [:]
        if st.str("video_id") != videoId {
            st["video_id"] = videoId
            st["timeWatched"] = 0
        }
        let now = StreamISO.string()
        st["timeOffset"] = finished ? 0 : Int(max(0, position) * 1000)
        st["duration"] = Int(duration * 1000)
        st["lastWatched"] = now
        let add = Int(max(0, watched) * 1000)
        st["timeWatched"] = intValue(st["timeWatched"]) + add
        st["overallTimeWatched"] = intValue(st["overallTimeWatched"]) + add
        if countView {
            st["timesWatched"] = intValue(st["timesWatched"]) + 1
            if ref.type == "movie" { st["flaggedWatched"] = 1 }
        }
        it["state"] = st
        if it.str("name") == nil { it["name"] = ref.name }
        it["_mtime"] = now
        items[ref.id] = it
        pending.insert(ref.id)
        NotificationCenter.default.post(name: Self.libraryDidChange, object: nil)
        if push { saveNow(); flushPending() } else { saveSoon() }
    }

    func setInLibrary(_ ref: StreamMetaRef, _ inLibrary: Bool) {
        guard mode != .signedOut else { return }
        var it = items[ref.id] ?? newItem(ref)
        it["removed"] = !inLibrary
        it["temp"] = false
        if inLibrary, it.str("poster") == nil, let p = ref.poster { it["poster"] = p.absoluteString }
        it["_mtime"] = StreamISO.string()
        items[ref.id] = it
        pending.insert(ref.id)
        NotificationCenter.default.post(name: Self.libraryDidChange, object: nil)
        saveNow(); flushPending()
    }

    /// "Remove from Continue Watching" — keeps the item, forgets the position.
    func dismissContinueWatching(_ id: String) {
        guard var it = items[id] else { return }
        var st = it.dict("state") ?? [:]
        st["timeOffset"] = 0
        it["state"] = st
        it["_mtime"] = StreamISO.string()
        items[id] = it
        pending.insert(id)
        NotificationCenter.default.post(name: Self.libraryDidChange, object: nil)
        saveNow(); flushPending()
    }

    // MARK: saving

    private func saveSoon() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
    }

    func saveNow() {
        saveWork?.cancel(); saveWork = nil
        guard mode != .signedOut else { return }
        StreamDisk.write(Array(items.values), "\(filePrefix)library.json")
        StreamDisk.write(Array(pending), "\(filePrefix)pending.json")
    }

    /// Sends changed library items to the account. Calls `then` when done or after `timeout` seconds.
    func flushPending(timeout: Double? = nil, then: (() -> Void)? = nil) {
        var done = false
        let finish: () -> Void = { if !done { done = true; then?() } }
        if let timeout { DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: finish) }
        guard mode == .user, let key = authKey, !pending.isEmpty else {
            if mode == .guest { pending = [] }
            finish(); return
        }
        if pushing { pushAgain = true; if timeout == nil { finish() }; return }
        pushing = true
        let ids = Array(pending)
        let snapshot = ids.compactMap { id in items[id].map { (id, $0.str("_mtime")) } }
        let changes = ids.compactMap { items[$0] }
        Task {
            do {
                _ = try await StreamStremioAPI.call("datastorePut", ["authKey": key, "collection": "libraryItem", "changes": changes])
                for (id, m) in snapshot where items[id]?.str("_mtime") == m { pending.remove(id) }
                StreamDisk.write(Array(pending), "pending.json")
            } catch StreamAPIError.expired {
                pushing = false; finish(); expire(); return
            } catch {
                // Kept in `pending`; retried on the next refresh / checkpoint.
                AppLog.write("stream: could not send saved progress yet (\(error.localizedDescription)); will retry")
            }
            pushing = false
            if pushAgain { pushAgain = false; flushPending() }
            finish()
        }
    }
}

// MARK: - Last stream per video, so "Resume" can start straight away

@MainActor
enum StreamLastStreams {
    private static var map: [String: StreamJSON]?
    private static let file = "streams.json"

    private static func load() -> [String: StreamJSON] {
        if let m = map { return m }
        let m = StreamDisk.read(file) as? [String: StreamJSON] ?? [:]
        map = m
        return m
    }
    static func get(_ videoId: String) -> StreamItem? {
        guard let e = load()[videoId], let raw = e.dict("stream") else { return nil }
        return StreamItem(raw, addon: e.str("addon") ?? "Add-on")
    }
    static func set(_ videoId: String, _ s: StreamItem) {
        var m = load()
        m[videoId] = ["stream": s.raw, "addon": s.addon, "t": Date().timeIntervalSince1970]
        if m.count > 150 {
            let keep = m.sorted { ($0.value.num("t") ?? 0) > ($1.value.num("t") ?? 0) }.prefix(100)
            m = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        map = m
        StreamDisk.write(m, file)
    }
    static func forget(_ videoId: String) {
        var m = load(); m[videoId] = nil; map = m; StreamDisk.write(m, file)
    }
    static func clear() { map = [:]; StreamDisk.remove(file) }
}
