import Foundation

/// One tab you closed, kept so ⌘⇧T can bring it back. Only the address and a few flags are kept,
/// never the page itself, so this costs a few hundred bytes per entry.
struct ClosedTab: Equatable {
    enum Kind: Equatable {
        /// A browser page (a YouTube page tab is a browser page with a YouTube address).
        case page(address: String, title: String, pinned: Bool, separateData: Bool, profile2: Bool = false, profile3: Bool = false,
                  profile4: Bool = false)
        /// The original YouTube tab (⌘⇧Y).
        case youtube
    }
    let kind: Kind
}

/// Most recently closed tab on top. Repeated ⌘⇧T walks back in order, like Safari and Chrome.
/// Kept in memory only (forgotten when Frequency quits) and capped so it never grows.
struct ClosedTabs {
    static let limit = 20
    private(set) var items: [ClosedTab] = []

    var isEmpty: Bool { items.isEmpty }

    /// A blank page (no address) isn't worth bringing back, so it's skipped. Returns whether it was kept.
    @discardableResult
    mutating func push(_ tab: ClosedTab) -> Bool {
        if case .page(let address, _, _, _, _, _, _) = tab.kind,
           address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        items.append(tab)
        if items.count > Self.limit { items.removeFirst(items.count - Self.limit) }
        return true
    }

    mutating func pop() -> ClosedTab? { items.popLast() }
}
