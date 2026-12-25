import Foundation
import Security

/// All of Frequency's small secrets live in ONE Keychain item on this device. After a rebuild,
/// macOS asks for the Mac password once instead of once for the database key, once for the iPhone
/// pairing key and once for Stream. Nothing here is iCloud-synced.
enum FrequencyKeychain {
    private static var service: String { AppHome.keychainService(bundleID: AppHome.bundleID) }
    private static let account = "v1"

    static func value(_ name: String) -> String? {
        guard let stored = try? read() else { return nil }
        return stored[name]
    }

    static func read(_ name: String) -> (value: String?, status: OSStatus) {
        guard let stored = try? read() else { return (nil, errSecIO) }
        if let v = stored[name] { return (v, errSecSuccess) }
        return (nil, errSecItemNotFound)
    }

    static func set(_ name: String, _ value: String?) {
        guard var stored = try? read() else { return }
        if let value { stored[name] = value } else { stored.removeValue(forKey: name) }
        try? write(stored)
    }

    /// Move a secret out of an old separate Keychain item into the shared one, then remove it.
    /// This keeps sign-ins and the encrypted database intact across the one changeover.
    static func migrate(_ name: String, from oldService: String, account oldAccount: String,
                        decode: (Data) -> String?) {
        // The empty test app must never read or delete a key that belongs to the real app.
        guard !AppHome.isTestApp(AppHome.bundleID) else { return }
        guard var stored = try? read(), stored[name] == nil else { return }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oldService,
            kSecAttrAccount as String: oldAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let value = decode(data) else { return }
        stored[name] = value
        guard (try? write(stored)) != nil else { return }
        let del: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oldService,
            kSecAttrAccount as String: oldAccount,
        ]
        SecItemDelete(del as CFDictionary)
    }

    /// The test app's keys file (see AppHome.keepsKeysInKeychain). Never the real app's.
    private static var usesFile: Bool { !AppHome.keepsKeysInKeychain(bundleID: AppHome.bundleID) }

    private static var fileURL: URL {
        AppHome.supportURL(bundleID: AppHome.bundleID)
            .appendingPathComponent(AppHome.testKeysFileName)
    }

    /// True when this copy has no saved keys yet (used by the test app's one-time move off the Keychain).
    static var hasNoSavedKeys: Bool { ((try? read()) ?? [:]).isEmpty }

    private static func readFile() throws -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: String]) ?? [:]
    }

    private static func writeFile(_ values: [String: String]) throws {
        let data = try JSONSerialization.data(withJSONObject: values, options: [])
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private static func read() throws -> [String: String] {
        if usesFile { return try readFile() }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return [:] }
        guard st == errSecSuccess, let data = out as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(st), userInfo: [NSLocalizedDescriptionKey: "Keychain error \(st)"])
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: String]) ?? [:]
    }

    private static func write(_ values: [String: String]) throws {
        if usesFile { return try writeFile(values) }
        let data = try JSONSerialization.data(withJSONObject: values, options: [])
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        var add = base
        add[kSecAttrSynchronizable as String] = false
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "Frequency saved keys"
        add[kSecValueData as String] = data
        let st = SecItemAdd(add as CFDictionary, nil)
        if st == errSecSuccess { return }
        if st == errSecDuplicateItem {
            let update: [String: Any] = [kSecValueData as String: data]
            let u = SecItemUpdate(base as CFDictionary, update as CFDictionary)
            guard u == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(u), userInfo: [NSLocalizedDescriptionKey: "Keychain error \(u)"])
            }
            return
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(st), userInfo: [NSLocalizedDescriptionKey: "Keychain error \(st)"])
    }
}
