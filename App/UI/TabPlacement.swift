import Foundation

/// The two places a tab can be.
enum TabZone: String, Equatable {
    case top
    case sidebar
}

/// Where every tab is: one order for all tabs, plus the list of those kept in the sidebar.
/// Pure (no app state), so every rule here is covered by unit tests, including thousands of
/// random drags: a tab can never be lost, duplicated or stuck in one place.
struct TabPlacement: Equatable {
    /// Every tab id that exists, in the order tabs are kept.
    private(set) var order: [String]
    /// Ids kept in the sidebar, in sidebar order. Only tabs that exist.
    private(set) var sidebar: [String]

    init(order: [String], sidebar: [String]) {
        var seen = Set<String>()
        self.order = order.filter { seen.insert($0).inserted }
        let exists = seen
        var seenSide = Set<String>()
        self.sidebar = sidebar.filter { exists.contains($0) && seenSide.insert($0).inserted }
    }

    /// Tabs on the top bar, left to right.
    var top: [String] {
        let side = Set(sidebar)
        return order.filter { !side.contains($0) }
    }

    func zone(of id: String) -> TabZone? {
        guard order.contains(id) else { return nil }
        return sidebar.contains(id) ? .sidebar : .top
    }

    /// Put `id` in `zone`, in front of `before`. `before` nil (or not a tab of that zone) = at the end.
    /// Dropping a tab on itself changes nothing.
    mutating func move(_ id: String, to zone: TabZone, before: String?) {
        guard order.contains(id) else { return }
        if before == id, self.zone(of: id) == zone { return }
        let anchor = before == id ? nil : before
        sidebar.removeAll { $0 == id }
        switch zone {
        case .sidebar:
            let at = anchor.flatMap { sidebar.firstIndex(of: $0) } ?? sidebar.count
            sidebar.insert(id, at: at)
        case .top:
            order.removeAll { $0 == id }
            let side = Set(sidebar)
            if let anchor, !side.contains(anchor), let at = order.firstIndex(of: anchor) {
                order.insert(id, at: at)
            } else if let last = order.lastIndex(where: { !side.contains($0) }) {
                order.insert(id, at: last + 1)
            } else {
                order.append(id)
            }
        }
    }

    /// Where a brand-new tab goes (⌘T, a link, a page a site opened): always the end of the top
    /// bar, wherever the tab you are on is. Drag it (or "Move to Sidebar") to put it in the sidebar.
    func placeForNew(current: String?, sidebarUsable: Bool) -> (zone: TabZone, before: String?) {
        (.top, nil)
    }

    /// Adds a tab that is not known yet, by the rule above. A known tab is left where it is.
    mutating func add(_ id: String, current: String?, sidebarUsable: Bool) {
        guard !order.contains(id) else { return }
        let place = placeForNew(current: current, sidebarUsable: sidebarUsable)
        order.append(id)
        if place.zone == .sidebar { move(id, to: .sidebar, before: place.before) }
    }

    mutating func remove(_ id: String) {
        order.removeAll { $0 == id }
        sidebar.removeAll { $0 == id }
    }

    /// The top bar is put away (more room for the page) only when every tab is in the sidebar
    /// and the sidebar is on screen to show them.
    func hidesTopBar(sidebarUsable: Bool) -> Bool {
        sidebarUsable && top.isEmpty && !sidebar.isEmpty
    }

    /// The tab to show after `id` closes: the next one in the same place, else the one before it,
    /// else the nearest tab in the other place. Nil when it was the only tab.
    func afterClosing(_ id: String, sidebarUsable: Bool) -> String? {
        guard order.contains(id) else { return nil }
        guard sidebarUsable else { return Self.neighbour(of: id, in: order) }
        if sidebar.contains(id) {
            return Self.neighbour(of: id, in: sidebar) ?? top.last
        }
        return Self.neighbour(of: id, in: top) ?? sidebar.first
    }

    private static func neighbour(of id: String, in list: [String]) -> String? {
        guard let at = list.firstIndex(of: id), list.count > 1 else { return nil }
        return list.indices.contains(at + 1) ? list[at + 1] : list[at - 1]
    }

    /// The tabs ⌘1–⌘9 count: the top bar as drawn; when it is empty, the sidebar's tabs.
    func numbered(sidebarUsable: Bool) -> [String] {
        guard sidebarUsable else { return order }
        let t = top
        return t.isEmpty ? sidebar : t
    }

    mutating func moveAll(to zone: TabZone) {
        switch zone {
        case .sidebar: sidebar = sidebar + top
        case .top:
            // Sidebar tabs go to the end of the top bar, in their sidebar order.
            let moving = sidebar
            sidebar = []
            order.removeAll { moving.contains($0) }
            order.append(contentsOf: moving)
        }
    }
}
