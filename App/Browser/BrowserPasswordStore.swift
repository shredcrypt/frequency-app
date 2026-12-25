import Foundation
import Security

/// A saved website login. Passwords live in Frequency's one shared Keychain item, never in UserDefaults.
struct BrowserPassword: Codable, Identifiable, Hashable {
    let id: UUID
    var site: String
    var username: String
    var password: String
    var updated: Date
    /// Which profile saved it ("profile2", "profile3", "profile4"). nil = the main profile (all logins saved before profiles).
    var profile: String?

    init(id: UUID = UUID(), site: String, username: String, password: String, updated: Date = Date(),
         profile: String? = nil) {
        self.id = id
        self.profile = profile
        self.site = site
        self.username = username
        self.password = password
        self.updated = updated
    }
}

/// Browser profiles. Each has its own cookies and sign-ins (its own website data store), its own
/// saved logins and its own history, like profiles in a normal browser.
enum BrowserProfile {
    static let main = "main"
    static let profile2 = "profile2"
    static let profile3 = "profile3"
    static let profile4 = "profile4"
}

enum BrowserPasswordStore {
    private static let key = "browser.passwords.v1"
    private static let autofillKey = "browser.passwordAutofill"
    private static let maxSaved = 300
    /// Set only when Frequency cannot read its Keychain item, so the browser can say why no popup appeared.
    private(set) static var lastReadError: String?
    /// Lightweight index of normalized hostnames that have saved logins, avoiding synchronous
    /// `SecItemCopyMatching` Keychain reads on sites with no saved credentials. Stores hosts only.
    private static let cacheLock = NSLock()
    private static var knownSites: Set<String>?

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: autofillKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autofillKey) }
    }

    static func all() -> [BrowserPassword] {
        let (raw, status) = FrequencyKeychain.read(key)
        if status != errSecSuccess && status != errSecItemNotFound {
            let reason = "Keychain error \(status)"
            if lastReadError != reason {
                lastReadError = reason
                AppLog.write("browser passwords: couldn't read saved logins (\(reason))")
            }
            return []
        }
        lastReadError = nil
        // No logins saved yet is the normal case. It must never put a card over the page or stop
        // someone signing in to a website for the first time.
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([BrowserPassword].self, from: data) else {
            updateKnownSites([])
            return []
        }
        updateKnownSites(list)
        return list.sorted { $0.updated > $1.updated }
    }

    /// Same host, or a subdomain of a saved host. `www.` is ignored on both sides.
    /// Only logins saved in the same profile: a profile never sees another profile's logins.
    static func matches(_ rawSite: String, profile: String = BrowserProfile.main) -> [BrowserPassword] {
        let host = normalize(rawSite)
        guard !host.isEmpty else { return [] }
        if !mightMatchKnownSite(host) { return [] }
        return all().filter { p in
            guard (p.profile ?? BrowserProfile.main) == profile else { return false }
            let saved = normalize(p.site)
            return host == saved || host.hasSuffix("." + saved)
        }
    }

    @discardableResult
    static func save(site: String, username: String, password: String, profile: String = BrowserProfile.main) -> Bool {
        guard !username.isEmpty, !password.isEmpty else { return false }
        let host = normalize(site)
        guard !host.isEmpty else { return false }
        var list = all()
        if let i = list.firstIndex(where: { normalize($0.site) == host && $0.username == username
                                            && ($0.profile ?? BrowserProfile.main) == profile }) {
            list[i].password = password
            list[i].updated = Date()
        } else {
            list.append(BrowserPassword(site: host, username: username, password: password,
                                        profile: profile == BrowserProfile.main ? nil : profile))
        }
        if list.count > maxSaved { list = Array(list.prefix(maxSaved)) }
        let ok = persist(list)
        AppLog.write("browser passwords: saved 1 login (total \(list.count))")
        return ok
    }

    @discardableResult
    static func remove(id: UUID) -> Bool {
        var list = all()
        list.removeAll { $0.id == id }
        let ok = persist(list)
        AppLog.write("browser passwords: removed 1 login (total \(list.count))")
        return ok
    }

    static func clear() {
        FrequencyKeychain.set(key, nil)
        updateKnownSites([])
        AppLog.write("browser passwords: cleared all logins")
    }

    private static func persist(_ list: [BrowserPassword]) -> Bool {
        guard let data = try? JSONEncoder().encode(list), let raw = String(data: data, encoding: .utf8) else {
            AppLog.write("browser passwords: couldn't write the saved logins")
            return false
        }
        FrequencyKeychain.set(key, raw)
        guard FrequencyKeychain.value(key) == raw else {
            AppLog.write("browser passwords: couldn't confirm the saved logins were stored")
            return false
        }
        updateKnownSites(list)
        return true
    }

    private static func updateKnownSites(_ list: [BrowserPassword]) {
        let sites = Set(list.map { normalize($0.site) })
        cacheLock.lock()
        knownSites = sites
        cacheLock.unlock()
    }

    private static func mightMatchKnownSite(_ host: String) -> Bool {
        cacheLock.lock()
        let cached = knownSites
        cacheLock.unlock()
        guard let cached else { return true }
        return cached.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Accepts a URL or a bare host; keeps only the lowercase host without `www.` or a port.
    static func normalize(_ value: String) -> String {
        var s = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.contains("://"), let u = URL(string: s), let host = u.host { s = host } else {
            s = s.split(separator: "/").first.map(String.init) ?? s
        }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        if let colon = s.firstIndex(of: ":") { s = String(s[..<colon]) }
        return s
    }
}
