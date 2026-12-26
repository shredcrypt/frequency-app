import Foundation
import SwiftUI

/// Supported UI languages for Frequency.
/// Persisted under `app.language` in `UserDefaults` and mirrored to `AppleLanguages`
/// so both live SwiftUI views and AppKit menus/dialogs follow the chosen language.
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case traditionalChinese = "zh-Hant"

    static let storageKey = "app.language"

    var id: String { rawValue }

    /// Label shown in the Settings language picker (always readable regardless of current language).
    var pickerTitle: String {
        switch self {
        case .system: return "System Default (跟隨系統)"
        case .english: return "English"
        case .traditionalChinese: return "繁體中文"
        }
    }

    /// The `Locale` injected into SwiftUI's `.environment(\.locale, ...)`.
    var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .english: return Locale(identifier: "en")
        case .traditionalChinese: return Locale(identifier: "zh-Hant")
        }
    }

    /// Preferred `.lproj` code to load from `Bundle.main`, or `nil` for system default.
    var lprojCode: String? {
        switch self {
        case .system: return nil
        case .english: return "en"
        case .traditionalChinese: return "zh-Hant"
        }
    }

    static func resolve(stored: String?) -> AppLanguage {
        guard let stored, let lang = AppLanguage(rawValue: stored) else { return .system }
        return lang
    }

    /// Effective language code when resolving strings for `.system` based on preferred languages.
    static func effectiveCode(for language: AppLanguage, preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        if let code = language.lprojCode { return code }
        for lang in preferredLanguages {
            let lower = lang.lowercased()
            if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") || lower.hasPrefix("zh-mo") {
                return "zh-Hant"
            }
            if lower.hasPrefix("en") {
                return "en"
            }
        }
        return "en"
    }
}

@MainActor
@Observable
final class AppLanguageManager {
    static let shared = AppLanguageManager()

    var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            UserDefaults.standard.set(language.rawValue, forKey: AppLanguage.storageKey)
            syncAppleLanguages()
            reloadBundle()
            changedSinceLaunch = (language != launchLanguage)
            AppLog.write("settings: language changed to \(language.rawValue)")
        }
    }

    /// True when the user switched languages during this session (AppKit menu bar items refresh fully on restart).
    private(set) var changedSinceLaunch = false
    @ObservationIgnored private let launchLanguage: AppLanguage
    @ObservationIgnored private var activeBundle: Bundle = .main

    private init() {
        let initial = AppLanguage.resolve(stored: UserDefaults.standard.string(forKey: AppLanguage.storageKey))
        self.language = initial
        self.launchLanguage = initial
        syncAppleLanguages()
        reloadBundle()
    }

    var locale: Locale { language.locale }

    /// Translates a dynamic `String` key using the active `.lproj` bundle (falling back to the key itself).
    func tr(_ key: String) -> String {
        _ = language // register @Observable dependency so SwiftUI views re-render on switch
        guard !key.isEmpty else { return key }
        return activeBundle.localizedString(forKey: key, value: key, table: nil)
    }

    /// Convenience `LocalizedStringKey` for SwiftUI views when passing a dynamic `String`.
    func key(_ text: String) -> LocalizedStringKey {
        LocalizedStringKey(text)
    }

    private func syncAppleLanguages() {
        switch language {
        case .system:
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .english:
            UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        case .traditionalChinese:
            UserDefaults.standard.set(["zh-Hant"], forKey: "AppleLanguages")
        }
    }

    private func reloadBundle() {
        let code = AppLanguage.effectiveCode(for: language)
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let b = Bundle(path: path) {
            activeBundle = b
        } else {
            activeBundle = .main
        }
    }
}
