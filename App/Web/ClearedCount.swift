import Foundation

/// The unread number of a web account (Instagram, Fansly, WeChat), and how much of it was cleared with "Mark Everything
/// as Read". The site itself keeps counting those messages, so only what comes on top of them is shown.
/// A new message is never hidden on purpose: whenever it isn't clear what the site's number means, all of it is shown.
struct ClearedCount: Equatable {
    /// What the site says.
    private(set) var site = 0
    /// How many of those you cleared here.
    private(set) var cleared: Int
    /// The page is loading: its number starts at 0 and only then jumps to the real one.
    private var opened: Date?

    init(cleared: Int = 0) { self.cleared = max(0, cleared) }

    var shown: Int { max(0, site - cleared) }

    mutating func clear() { cleared = site }

    mutating func pageOpening(at now: Date = Date()) { opened = now }

    mutating func report(_ n: Int, at now: Date = Date()) {
        defer { site = max(0, n) }
        guard let started = opened else {
            cleared = min(cleared, max(0, n)) // read on the phone or on the page: those are gone for good
            return
        }
        guard n > 0 else { return }
        opened = nil
        // Fewer than were cleared, or a number that came long after the page: these are other messages.
        if n < cleared || now.timeIntervalSince(started) > 60 { cleared = 0 }
    }
}
