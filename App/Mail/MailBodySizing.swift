import Foundation

/// How much room one email body gets in the conversation. WebKit reports the page's own height;
/// a page that hasn't been measured yet still gets a usable box, and a very long email stops at
/// `maximum` (it scrolls inside) so one message can't bury the rest of the thread.
enum MailBodySizing {
    static let minimum: CGFloat = 120
    /// Practically no cap: the conversation scrolls, so a long email simply makes the thread
    /// longer. This only stops a broken page from claiming a million points.
    static let maximum: CGFloat = 20_000

    static func height(measured: CGFloat) -> CGFloat {
        guard measured.isFinite, measured > 0 else { return minimum }
        return min(max(measured.rounded(.up) + 1, minimum), maximum)
    }
}
