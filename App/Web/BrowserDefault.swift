import AppKit

/// Whether links from other apps open in Frequency. Changing it is always a macOS decision —
/// this only asks; the system shows its own confirmation.
@MainActor
enum BrowserDefault {
    private static let probe = URL(string: "https://example.com")!

    static var isDefault: Bool {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    /// Asks macOS to send web links here. `done` runs on the main thread with the real result.
    static func becomeDefault(_ done: @escaping (Bool) -> Void) {
        let app = Bundle.main.bundleURL
        let group = DispatchGroup()
        var worked = true
        for scheme in ["http", "https"] {
            group.enter()
            NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: scheme) { error in
                if let error {
                    AppLog.write("browser default: could not set \(scheme): \(error.localizedDescription)")
                    worked = false
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let now = isDefault
            AppLog.write("browser default: \(now ? "web links open in Frequency" : "macOS did not change the default app")")
            done(worked && now)
        }
    }
}
