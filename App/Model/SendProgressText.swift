import Foundation

/// The words beside the bar. Pure, so it is tested on its own.
enum SendProgressText {
    static func line(status: String, reason: String, networkName: String, secondsLeft: Int, sent: Int64?, total: Int64?) -> String {
        if status == "queued" {
            if !reason.isEmpty {
                let r = reason == "waiting for connection" ? "Waiting for \(networkName) to connect" : reason
                return r.hasSuffix(".") ? r + " Trying again…" : r + "…"
            }
            return secondsLeft > 1 ? "Goes out in \(secondsLeft) s" : "Sending…"
        }
        guard let sent, let total, total > 0 else { return "Getting ready…" }
        if sent >= total { return "Finishing…" }
        return "Sending \(sent * 100 / total)% · \(size(sent, like: total)) of \(size(total, like: total)) \(unit(total))"
    }

    private static func unit(_ n: Int64) -> String { n >= 1_000_000_000 ? "GB" : n >= 1_000_000 ? "MB" : "KB" }

    private static func size(_ n: Int64, like total: Int64) -> String {
        switch unit(total) {
        case "GB": return String(format: "%.2f", Double(n) / 1e9)
        case "MB": return total >= 10_000_000 ? "\(n / 1_000_000)" : String(format: "%.1f", Double(n) / 1e6)
        default: return "\(max(1, n / 1000))"
        }
    }
}
