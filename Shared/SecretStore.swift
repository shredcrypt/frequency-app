import Foundation
import Security

/// Small secrets (pairing key, tokens) in the Keychain, on this device only (never iCloud-synced).
/// They share one Keychain item with the database key, so a rebuilt app only asks once.
enum SecretStore {
    private static func name(_ key: String) -> String { "link." + key }

    static func get(_ key: String) -> String? { read(key).value }

    /// The value, or why there isn't one (OSStatus: -25300 = not there; anything else = can't read it).
    static func read(_ key: String) -> (value: String?, status: OSStatus) {
        FrequencyKeychain.migrate(name(key), from: "Frequency link", account: key) {
            String(data: $0, encoding: .utf8)
        }
        return FrequencyKeychain.read(name(key))
    }

    static func set(_ key: String, _ value: String?) { FrequencyKeychain.set(name(key), value) }
}
