import SwiftUI

/// "Keep Everything Loaded": trade memory for speed. While on, Frequency stops un-loading pages,
/// browser profiles and image caches, so coming back to something is instant instead of a
/// reload. Off by default — the app's normal behaviour gives memory back to macOS.
@MainActor
@Observable
final class FlowMode {
    static let shared = FlowMode()
    private static let key = "flowMode.on"

    var on: Bool {
        didSet {
            guard oldValue != on else { return }
            UserDefaults.standard.set(on, forKey: Self.key)
            AppLog.write("flow mode: \(on ? "on (everything stays loaded)" : "off")")
            UsageTelemetry.shared.noteAction("memory_action", detail: on ? "flow_on" : "flow_off")
            Task { await Thumbnails.shared.setBudget(megabytes: on ? 96 : 16) }
            if on {
                BrowserModel.shared.clearIdleTimers()
                YouTubeBrowser.cancelAllUnloadTimers()
            } else {
                MemoryTrim.soon(after: 0.5)
            }
        }
    }

    private init() {
        on = UserDefaults.standard.bool(forKey: Self.key)
        let on = on
        Task { await Thumbnails.shared.setBudget(megabytes: on ? 96 : 16) }
    }
}
