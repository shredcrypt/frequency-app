import Foundation
#if os(macOS)
import Security
#endif

/// Where this copy of Frequency keeps its files. The test app is a separate empty app.
/// It must not read the real app's chats, saved keys, or log.
enum AppHome {
    static let testBundleID = "local.frequency.testapp"

    static func isTestApp(_ bundleID: String) -> Bool { bundleID == testBundleID }

    /// A web link sent by the empty test app must not open in the real app. Launching or quitting
    /// the test app was handing Frequency a link and switching the page you were on.
    static func shouldOpenLink(fromBundleID sender: String?) -> Bool {
        sender != testBundleID
    }

    static func supportFolder(bundleID: String) -> String {
        isTestApp(bundleID) ? "FrequencyTest" : "Frequency"
    }

    static func logFolder(bundleID: String) -> String {
        isTestApp(bundleID) ? "FrequencyTest" : "Frequency"
    }

    static func keychainService(bundleID: String) -> String {
        isTestApp(bundleID) ? "Frequency test keys" : "Frequency keys"
    }

    /// The real apps keep secrets in the Keychain. The empty test app holds nothing personal, so its
    /// keys live in a file in its own folder: a rebuilt test app never asks for the Mac password.
    static func keepsKeysInKeychain(bundleID: String) -> Bool { !isTestApp(bundleID) }

    static let testKeysFileName = "test-keys.json"

    #if os(macOS)
    /// WebKit keeps one Keychain entry of its own per app, to protect what web pages save. Every rebuilt test app counts as
    /// a stranger to the entry the last build made, so macOS asked for the Mac password again and again. The test app may
    /// never ask: an entry it can't read is thrown away (it only protects test pages) and WebKit makes a new one.
    /// Call before any page exists.
    /// Gives how throwing an old entry away went, or nil when there was none to throw away.
    static func neverAskForPasswordInTestApp() -> OSStatus? {
        guard isTestApp(bundleID) else { return nil }
        SecKeychainSetUserInteractionAllowed(false) // this app only; macOS refuses quietly instead of asking
        let entry: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: "com.apple.WebKit.WebCrypto.master+" + testBundleID]
        func ask(_ what: CFString) -> (OSStatus, CFTypeRef?) {
            var out: CFTypeRef?
            return (SecItemCopyMatching(entry.merging([what as String: true]) { $1 } as CFDictionary, &out), out)
        }
        let status = ask(kSecReturnData).0
        guard status != errSecSuccess, status != errSecItemNotFound, let item = ask(kSecReturnRef).1,
              CFGetTypeID(item) == SecKeychainItemGetTypeID() else { return nil }
        // SecItemDelete refuses another build's entry; this older call doesn't.
        return SecKeychainItemDelete(item as! SecKeychainItem)
    }
    #endif

    static var bundleID: String { Bundle.main.bundleIdentifier ?? "" }

    /// `~/Library/Application Support/Frequency` or `…/FrequencyTest`. Every file the app owns
    /// goes through here, so the test app can never read or write the real library.
    static func supportURL(bundleID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(supportFolder(bundleID: bundleID), isDirectory: true)
    }

    /// Your Downloads folder, or the test app's own folder inside its library. Anything that saves a file goes through
    /// here: the test app may never touch the real Downloads, which makes macOS ask for permission on screen.
    static func downloadsURL(bundleID: String) -> URL {
        if isTestApp(bundleID) {
            let own = supportURL(bundleID: bundleID).appendingPathComponent("Downloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            return own
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    static var downloadsURL: URL { downloadsURL(bundleID: bundleID) }

    /// `~/Library/Logs/Frequency` or `…/FrequencyTest` on the Mac. The iPhone app keeps the same
    /// folder name inside its own Library.
    static func logsURL(bundleID: String) -> URL {
        #if os(iOS)
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Logs/\(logFolder(bundleID: bundleID))", isDirectory: true)
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(logFolder(bundleID: bundleID))", isDirectory: true)
        #endif
    }

    /// A cache folder named after the bundle, so two copies never share saved pages or images.
    static func cachesURL(bundleID: String) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(isTestApp(bundleID) ? supportFolder(bundleID: bundleID) : bundleID,
                                           isDirectory: true)
    }

    /// The test app's Stream data stays separate too; the real app keeps its old folder so saved
    /// responses are not lost.
    static func streamSupportURL(bundleID: String) -> URL {
        if isTestApp(bundleID) {
            return supportURL(bundleID: bundleID).appendingPathComponent("Stream", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("LeanStream", isDirectory: true)
    }

    static func streamCachesURL(bundleID: String) -> URL {
        if isTestApp(bundleID) {
            return cachesURL(bundleID: bundleID).appendingPathComponent("Stream", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("local.leanstream.app", isDirectory: true)
    }

    /// Stream's saved settings suite. The real app keeps the old suite so the sign-in and volume
    /// survive; the test app gets its own, so it can never change the real app's Stream settings.
    static func streamDefaultsSuite(bundleID: String) -> String {
        isTestApp(bundleID) ? "local.frequency.testapp.stream" : "local.leanstream.app"
    }
}
