import AppKit

/// Gives the iPhone its own Fanvue sign-in for when the Mac is asleep. You sign in once more in this
/// Mac's browser (that's the approval); the result is never stored on the Mac — it goes to the phone,
/// end-to-end encrypted, with the AI settings so the phone writes drafts the same way.
@MainActor
final class FanvueBackup {
    static let shared = FanvueBackup()
    private var reply: ((Link.ToPhone) -> Void)?

    func requested(_ reply: @escaping (Link.ToPhone) -> Void) {
        self.reply = reply
        Task {
            do {
                let r = try await AppModel.shared.core.call("fanvue.backupLogin") as? [String: Any]
                guard let s = r?["url"] as? String, let url = URL(string: s) else { throw URLError(.badURL) }
                AppModel.shared.openLink(url)
                AppModel.shared.notice = "Your iPhone asked for a Fanvue backup sign-in — finish it in the browser."
            } catch {
                reply(.fanvueBackup(nil, error: error.localizedDescription))
                self.reply = nil
            }
        }
    }

    /// The core's "fanvue_backup" event.
    func finished(_ d: [String: Any]) {
        guard let reply else { return }
        self.reply = nil
        guard d["ok"] as? Bool == true, let sess = (d["session"] as? String)?.data(using: .utf8),
              let tok = try? JSONSerialization.jsonObject(with: sess) as? [String: Any],
              let access = tok["access"] as? String, let refresh = tok["refresh"] as? String else {
            reply(.fanvueBackup(nil, error: d["error"] as? String ?? "Sign-in failed"))
            return
        }
        Task {
            var ai: Link.AIConfig?
            if let c = try? await AppModel.shared.core.call("ai.phoneConfig") as? [String: Any], let key = c["key"] as? String, !key.isEmpty {
                ai = Link.AIConfig(key: key, models: c["models"] as? [String] ?? [], system: c["system"] as? String ?? "",
                                   noPeriods: c["no_periods"] as? Bool ?? false, oneParagraph: c["one_paragraph"] as? Bool ?? false,
                                   context: (c["context"] as? NSNumber)?.intValue ?? 20)
            }
            let b = Link.FanvueBackup(clientID: d["client_id"] as? String ?? "", clientSecret: d["client_secret"] as? String ?? "",
                                      accessToken: access, refreshToken: refresh,
                                      expiry: (tok["expiry"] as? NSNumber)?.int64Value ?? 0,
                                      accountName: d["name"] as? String ?? "Fanvue", me: d["me"] as? String ?? "", ai: ai)
            reply(.fanvueBackup(b, error: nil))
            AppModel.shared.notice = "Fanvue backup sent to your iPhone ✓"
        }
    }
}
