import Foundation
import Observation

/// A one-shot "the user chose this tab" signal for views that own a real page.
///
/// Clicking a top tab changes the filter, but the web view for the new pane is attached a moment
/// later. The token lets the pane give the keyboard to its page as soon as that view exists —
/// without stealing the keyboard when you switch back normally or open a new tab with ⌘T.
@Observable
final class PageFocus {
    static let shared = PageFocus()

    private(set) var token = 0
    private(set) var key = ""

    private init() {}

    func request(_ filter: InboxFilter) {
        let chosen = Self.key(for: filter)
        guard !chosen.isEmpty else { return }
        key = chosen
        token += 1
        AppLog.write("tab: keyboard moved to the page")
    }

    func isCurrent(_ key: String, token: Int) -> Bool {
        self.key == key && self.token == token
    }

    static func key(for filter: InboxFilter) -> String {
        switch filter {
        case .instagram(let id): return "ig:" + id.uuidString
        case .webPage(let id): return "web:" + id
        case .youtube: return "youtube"
        case .stream: return "stream"
        case .imageStudio: return "imagestudio"
        default: return ""
        }
    }
}
