import Foundation

/// What happens to one new incoming message. Pure decision code (no AppKit), so FrequencyTests
/// compiles it on its own and the app logs the same answer for every message.
enum NotifyRoute: Equatable {
    /// You are looking at this chat right now.
    case viewing
    /// Muted, archived or low priority: no notification on purpose.
    case quiet(String)
    /// Work Mode is on and this chat is personal: held for the digest. `card` = an AI reply card
    /// waits in Pending Replies.
    case heldWorkMode(card: Bool)
    /// AI reply card on screen (bottom right) instead of a notification.
    case card
    /// AI pop-ups paused or Frequency locked: the card waits in Pending and a normal notification shows.
    case cardPending
    /// A normal macOS notification.
    case banner

    struct Input: Equatable {
        var network: String
        var space: String = "personal"
        var muted = false
        var archived = false
        var lowPriority = false
        var viewing = false
        var workMode = false
        /// AI reply cards are set up for this app (key saved, AI on, pop-ups on, app chosen, "cards" mode).
        var aiCards = false
        var aiPaused = false
        var locked = false
    }

    static func decide(_ i: Input) -> NotifyRoute {
        if i.viewing { return .viewing }
        if i.muted { return .quiet("muted") }
        if i.archived { return .quiet("archived") }
        if i.lowPriority { return .quiet("low priority") }
        if i.workMode && i.space != "work" { return .heldWorkMode(card: i.aiCards) }
        if i.aiCards { return (i.aiPaused || i.locked) ? .cardPending : .card }
        return .banner
    }

    /// Plain words for app.log.
    var logText: String {
        switch self {
        case .viewing: return "not shown (chat is open on screen)"
        case .quiet(let why): return "not shown (chat is \(why))"
        case .heldWorkMode(let card): return "held (Work Mode is on and this chat is personal)" + (card ? "; AI card waits in Pending Replies" : "")
        case .card: return "AI reply card shown"
        case .cardPending: return "notification shown; AI card waits in Pending Replies (pop-ups paused or Frequency locked)"
        case .banner: return "notification shown"
        }
    }

    /// Does a macOS notification go up?
    var postsNotification: Bool { self == .banner || self == .cardPending }
}

/// The one card about notifications, if any. Shows nothing when everything is fine.
enum NotifyProblem: Equatable {
    case workModeHolding(count: Int, apps: [String])
    case notificationsOff
    case disappear

    /// `macStyle`: 0 none, 1 banners, 2 alerts (UNAlertStyle raw values).
    static func current(workMode: Bool, heldCount: Int, heldApps: [String], workCardHidden: Bool,
                        macStyle: Int, styleCardDismissed: Bool) -> NotifyProblem? {
        if workMode && heldCount > 0 && !workCardHidden { return .workModeHolding(count: heldCount, apps: heldApps) }
        if macStyle == 0 && !styleCardDismissed { return .notificationsOff }
        if macStyle == 1 && !styleCardDismissed { return .disappear }
        return nil
    }

    var text: String {
        switch self {
        case .workModeHolding(let n, let apps):
            let from = apps.isEmpty ? "" : " from " + Self.list(apps)
            return "Work Mode is on, so \(n) personal message\(n == 1 ? "" : "s")\(from) didn't notify you. They are in your chats. You'll get a summary when Work Mode goes off."
        case .notificationsOff:
            return "macOS is set to show no notifications for this app. To see them: System Settings → Notifications → this app → turn on Allow Notifications and choose Persistent."
        case .disappear:
            return "macOS takes this app's notifications away after a few seconds. To keep them on screen until you close them: System Settings → Notifications → this app → choose Persistent."
        }
    }

    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }
}
