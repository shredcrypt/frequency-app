import SwiftUI
import WebKit

/// Fonts and layout sizes that follow the saved interface scale. Keyboard zoom now belongs to the
/// page under the cursor, so this scale is only used to re-lay-out Frequency's own controls.
extension Font {
    @MainActor
    static func app(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: size * AppModel.shared.uiScale, weight: weight, design: design)
    }

    /// Tab labels have their own size (⌘⇧= / ⌘⇧−), so they can grow without moving the tab edges.
    @MainActor
    static func tab(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * AppModel.shared.uiScale * AppModel.shared.tabTextScale, weight: weight)
    }
}

extension CGFloat {
    /// A layout size scaled with the interface zoom.
    @MainActor var z: CGFloat { self * AppModel.shared.uiScale }
}

/// Two different sizes on a web page:
///
/// • Pinch zoom (`magnification`) is the trackpad gesture. It is remembered per page/tab.
/// • Page text (`pageZoom`) is what ⌘= / ⌘− changes, like a normal browser. It re-lays-out the page
///   instead of stretching it, and is remembered per page/tab as well.
@MainActor
enum WebZoom {
    private static let storeKey = "web.zoomByTab"
    private static let textStoreKey = "web.textZoomByPage"

    private static var saved: [String: Double] = {
        (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: NSNumber])?
            .mapValues { $0.doubleValue } ?? [:]
    }()

    private static var textSaved: [String: Double] = {
        (UserDefaults.standard.dictionary(forKey: textStoreKey) as? [String: NSNumber])?
            .mapValues { $0.doubleValue } ?? [:]
    }()

    static let textSteps: [CGFloat] = [0.75, 0.9, 1.0, 1.1, 1.25, 1.5, 2.0]

    static let maxSavedEntries = 256

    static func factor(for key: String) -> CGFloat {
        CGFloat(min(max(saved[key] ?? 1, 1), 4))
    }

    static func textFactor(for key: String) -> CGFloat {
        CGFloat(min(max(textSaved[key] ?? 1, 0.75), 2))
    }

    static func save(_ value: CGFloat, for key: String) {
        guard value.isFinite, !key.isEmpty else { return }
        let rounded = min(max(Double(value), 1), 4)
        let normalized = (rounded * 100).rounded() / 100
        if normalized == 1 {
            guard saved.removeValue(forKey: key) != nil else { return }
        } else {
            guard saved[key] != normalized else { return }
            saved[key] = normalized
            trimIfNeeded(&saved, preserving: key)
        }
        UserDefaults.standard.set(saved, forKey: storeKey)
    }

    static func saveText(_ value: CGFloat, for key: String) {
        guard value.isFinite, !key.isEmpty else { return }
        let rounded = min(max(Double(value), 0.75), 2)
        let normalized = (rounded * 100).rounded() / 100
        if normalized == 1 {
            guard textSaved.removeValue(forKey: key) != nil else { return }
        } else {
            guard textSaved[key] != normalized else { return }
            textSaved[key] = normalized
            trimIfNeeded(&textSaved, preserving: key)
        }
        UserDefaults.standard.set(textSaved, forKey: textStoreKey)
    }

    private static func trimIfNeeded(_ map: inout [String: Double], preserving key: String) {
        guard map.count > maxSavedEntries else { return }
        for k in map.keys where k != key {
            map.removeValue(forKey: k)
            if map.count <= maxSavedEntries { break }
        }
    }

    /// Returns the new factor so the caller can use it on a live view. A sleeping page has no view,
    /// but the saved factor is applied when it wakes.
    static func stepText(_ direction: Int, for key: String?) -> CGFloat? {
        guard let key else { return nil }
        if direction == 0 {
            saveText(1, for: key)
            return 1
        }
        let current = textFactor(for: key)
        let i = textSteps.firstIndex { $0 >= current - 0.001 } ?? 2
        let next = textSteps[Swift.max(0, Swift.min(textSteps.count - 1, i + direction))]
        saveText(next, for: key)
        return next
    }

    /// Call at every WKWebView creation site: views are thrown away to free memory, so setting this
    /// once on a shared configuration would silently stop working after the first unload.
    static func configure(_ webView: WKWebView, key: String?) {
        webView.allowsMagnification = true
        if let key {
            webView.magnification = factor(for: key)
            webView.pageZoom = textFactor(for: key)
        }
    }
}

extension Font {
    /// Sidebar text follows its own size (⌘[ / ⌘]), on top of the app-wide zoom.
    @MainActor
    static func sidebar(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * AppModel.shared.uiScale * AppModel.shared.sidebarScale, weight: weight)
    }
}

extension AppModel {
    static let zoomSteps: [CGFloat] = [0.8, 0.9, 1.0, 1.1, 1.25, 1.4, 1.6]

    func sidebarZoom(_ direction: Int) {
        if direction == 0 { sidebarScale = 1; return }
        let steps = Self.zoomSteps
        let i = steps.firstIndex { $0 >= sidebarScale - 0.001 } ?? 2
        sidebarScale = steps[Swift.max(0, Swift.min(steps.count - 1, i + direction))]
    }
}
