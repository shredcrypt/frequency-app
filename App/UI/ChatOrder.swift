import Foundation

/// The order the message rows are drawn in, and which row starts a new block, for both places the message
/// box can be: at the bottom (oldest first, as always) or at the top (newest first, right under the box).
///
/// A time line always tells the time of the message right below it, and a name belongs to the messages right
/// below it. So both are decided by the row drawn above, whichever way time runs.
enum ChatOrder {
    static let gap: Int64 = 30 * 60 * 1000

    /// Oldest first in, drawn order out.
    static func drawn<M>(_ messages: [M], newestFirst: Bool) -> [M] {
        newestFirst ? messages.reversed() : messages
    }

    /// A time line goes above the first row, and wherever more than half an hour passed between two rows.
    static func startsBlock(_ ts: Int64, above: Int64?) -> Bool {
        guard let above else { return true }
        return abs(ts - above) > gap
    }
}

/// When the command bar offers to move the message box. Only for the start of its own words: "Tom" is also in
/// "bottom", and Return would then move the box instead of opening his chat.
enum BoxPlaceSearch {
    static func matches(_ query: String) -> Bool {
        let words = query.lowercased().split(separator: " ")
        let own = words.filter { w in w.count >= 3 && ["move", "message", "box", "top", "bottom"].contains { $0.hasPrefix(w) } }
        // While the last word is being typed, "Move Message Box to the B" still counts.
        return !own.isEmpty && words.allSatisfy { w in ["move", "message", "box", "to", "the", "top", "bottom"].contains { $0.hasPrefix(w) } }
    }
}

/// Keeps what you are reading in place when the list gets shorter or taller at its top edge.
enum TopEdge {
    /// Within this many points of the start still counts as "at the newest message".
    static let near: CGFloat = 8

    /// Where the list should be scrolled to after its height changed from `old` to `new`. The bottom edge of the
    /// list doesn't move when the box above it grows, so the top edge came down by the difference: scrolling the
    /// same distance leaves every message where it was on the screen. At the newest message it stays at the start.
    /// nil: leave the list alone (`windowResized`: the bottom edge moved, not the top).
    static func offset(_ offset: CGFloat, start: CGFloat, end: CGFloat, old: CGFloat, new: CGFloat, windowResized: Bool) -> CGFloat? {
        guard abs(new - old) > 0.5 else { return nil }
        if offset - start <= near { return abs(offset - start) > 0.5 ? start : nil }
        guard !windowResized else { return nil }
        return min(max(offset + old - new, start), max(start, end))
    }
}
