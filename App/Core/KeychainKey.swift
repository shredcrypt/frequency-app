import Foundation
import Security

/// The 256-bit database key lives only in this Mac's Keychain (never iCloud-synced). It is handed
/// to the core over its stdin pipe — never via arguments or environment. All saved secrets share
/// one Keychain item, so a rebuilt app asks for the Mac password once, not once per secret.
enum KeychainKey {
    private final class KeyCache: @unchecked Sendable {
        private let lock = NSLock()
        private var key: Data?

        func getOrLoad(_ load: () throws -> Data) throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            if let key { return key }
            let loaded = try load()
            key = loaded
            return loaded
        }
    }

    private static let cache = KeyCache()

    static func databaseKey() throws -> Data {
        try cache.getOrLoad {
            FrequencyKeychain.migrate("db", from: "Frequency database key", account: "v1") { $0.base64EncodedString() }
            if let saved = FrequencyKeychain.value("db"), let key = Data(base64Encoded: saved), key.count == 32 {
                AppLog.write("keychain: database key read from the single saved item")
                return key
            }
            if !AppHome.keepsKeysInKeychain(bundleID: AppHome.bundleID) { setAsideOldTestLibrary() }
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw NSError(domain: "Frequency", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not generate a key"])
            }
            let key = Data(bytes)
            FrequencyKeychain.set("db", key.base64EncodedString())
            AppLog.write("keychain: made a new database key in the single saved item")
            return key
        }
    }
}

extension KeychainKey {
    /// The test app used to keep its key in the Keychain (and asked for the Mac password on every
    /// rebuild). Its old empty library was locked with that key, so it is moved aside once and a new
    /// one starts. Only ever touches the test app's own folder.
    fileprivate static func setAsideOldTestLibrary() {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        let dir = AppHome.supportURL(bundleID: AppHome.bundleID)
        guard dir.lastPathComponent == AppHome.supportFolder(bundleID: AppHome.testBundleID) else { return }
        let fm = FileManager.default
        let names = ["frequency.db", "frequency.db-shm", "frequency.db-wal", "state.db", "state.db-shm", "state.db-wal"]
        let present = names.filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
        guard !present.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let aside = dir.appendingPathComponent("old-library-\(stamp)", isDirectory: true)
        do {
            try fm.createDirectory(at: aside, withIntermediateDirectories: true)
            for name in present {
                try fm.moveItem(at: dir.appendingPathComponent(name), to: aside.appendingPathComponent(name))
            }
            AppLog.write("test app: keys now kept in a file, not the Keychain; moved the old empty library aside")
        } catch {
            AppLog.write("test app: couldn't move the old library aside: \(error.localizedDescription)")
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
