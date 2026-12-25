import CoreGraphics

/// The two reorderable sidebar sections (`Tabs` and `Mail`).
enum SidebarSection: String, Equatable {
    case tabs
    case mail
}

/// Where a dragged sidebar section (`Tabs` or `Mail`) would land, and where to draw the line.
struct SidebarSectionDropTarget: Equatable {
    var tabsAboveMail: Bool
    var line: CGRect
}

/// Where a dragged tab would land, and where to draw the line that shows it.
struct TabDropTarget: Equatable {
    enum Place: Equatable {
        case zone(TabZone)
        /// The "own window" button.
        case ownWindow
        /// The strip at the window's left edge, shown while the sidebar is put away.
        case showSidebar
    }
    var place: Place
    /// The tab it lands in front of. Nil = at the end.
    var before: String?
    /// A thin rectangle to draw (same coordinates as the frames given). Zero for buttons.
    var line: CGRect
    /// Non-nil when dropping a tab should also move the Tabs section above or below Mail.
    var moveTabsAboveMail: Bool? = nil
}

/// Pure geometry for dragging tabs. All rectangles are in one coordinate space whose y grows
/// UPWARD (AppKit window coordinates). Covered by unit tests.
enum TabDropLogic {
    struct Item: Equatable {
        var id: String
        var frame: CGRect
    }

    /// A press becomes a drag after the pointer has moved this far, so a click is never a drag.
    static let threshold: CGFloat = 5

    static func began(from a: CGPoint, to b: CGPoint) -> Bool {
        hypot(b.x - a.x, b.y - a.y) > threshold
    }

    /// - top / side: the tabs drawn in each place (the dragged one included).
    /// - topArea / sideArea: the whole drop area of each place; nil = not on screen.
    /// - mailSection: the part of `Mail` on screen, in the layouts where `Tabs` can sit above or
    ///   below it (nil = it can't, or `Mail` is scrolled away: then only the rows are reordered).
    /// - firstSide: the sidebar's first tab, which may be scrolled out of view.
    ///   A tab let go on the far half of `Mail` takes the `Tabs` section to that side of it.
    static func target(at p: CGPoint, top: [Item], side: [Item], topArea: CGRect?, sideArea: CGRect?,
                       ownWindow: CGRect? = nil, showSidebar: CGRect? = nil,
                       mailSection: CGRect? = nil, tabsAboveMail: Bool = true,
                       firstSide: String? = nil) -> TabDropTarget? {
        if let ownWindow, ownWindow.insetBy(dx: -4, dy: -4).contains(p) {
            return TabDropTarget(place: .ownWindow, before: nil, line: .zero)
        }
        if let topArea, topArea.contains(p) {
            let tabs = top.sorted { $0.frame.minX < $1.frame.minX }
            if let hit = tabs.first(where: { p.x < $0.frame.midX }) {
                return TabDropTarget(place: .zone(.top), before: hit.id,
                                     line: CGRect(x: hit.frame.minX - 3, y: hit.frame.minY, width: 3, height: hit.frame.height))
            }
            if let last = tabs.last {
                return TabDropTarget(place: .zone(.top), before: nil,
                                     line: CGRect(x: last.frame.maxX + 1, y: last.frame.minY, width: 3, height: last.frame.height))
            }
            return TabDropTarget(place: .zone(.top), before: nil,
                                 line: CGRect(x: topArea.minX + 8, y: topArea.minY + 6, width: 3, height: max(4, topArea.height - 12)))
        }
        if let sideArea, sideArea.contains(p) {
            // Rows from the top of the screen down: larger y first.
            let rows = side.sorted { $0.frame.maxY > $1.frame.maxY }
            let inset: CGFloat = 8
            let width = max(4, sideArea.width - inset * 2)
            if !tabsAboveMail, let mailSection, p.y >= mailSection.midY {
                let y = min(sideArea.maxY - 3, mailSection.maxY)
                return TabDropTarget(place: .zone(.sidebar), before: firstSide ?? rows.first?.id,
                                     line: CGRect(x: sideArea.minX + inset, y: y, width: width, height: 3),
                                     moveTabsAboveMail: true)
            } else if tabsAboveMail, let mailSection, p.y <= mailSection.midY {
                let y = max(sideArea.minY + 3, mailSection.minY - 3)
                return TabDropTarget(place: .zone(.sidebar), before: nil,
                                     line: CGRect(x: sideArea.minX + inset, y: y, width: width, height: 3),
                                     moveTabsAboveMail: false)
            }
            if let hit = rows.first(where: { p.y > $0.frame.midY }) {
                return TabDropTarget(place: .zone(.sidebar), before: hit.id,
                                     line: CGRect(x: sideArea.minX + inset, y: hit.frame.maxY, width: width, height: 3))
            }
            if let last = rows.last {
                return TabDropTarget(place: .zone(.sidebar), before: nil,
                                     line: CGRect(x: sideArea.minX + inset, y: last.frame.minY - 3, width: width, height: 3))
            }
            let emptyY: CGFloat = (!tabsAboveMail && mailSection != nil)
                ? max(sideArea.minY + 4, (mailSection?.minY ?? sideArea.maxY) - 6)
                : sideArea.maxY - 12
            return TabDropTarget(place: .zone(.sidebar), before: nil,
                                 line: CGRect(x: sideArea.minX + inset, y: emptyY, width: width, height: 3))
        }
        if let showSidebar, showSidebar.contains(p) {
            return TabDropTarget(place: .showSidebar, before: nil, line: .zero)
        }
        return nil
    }

    /// Dragging the `Tabs` or `Mail` section header inside the sidebar to put one above the other.
    static func sectionTarget(dragging section: SidebarSection, at p: CGPoint, sideArea: CGRect?,
                              mailSection: CGRect?, tabsSection: CGRect?,
                              tabsAboveMail: Bool = false) -> SidebarSectionDropTarget? {
        guard let sideArea, sideArea.contains(p) else { return nil }
        let inset: CGFloat = 8
        let width = max(4, sideArea.width - inset * 2)
        func line(y: CGFloat) -> CGRect {
            let clamped = min(max(y, sideArea.minY + 2), sideArea.maxY - 3)
            return CGRect(x: sideArea.minX + inset, y: clamped, width: width, height: 3)
        }
        let other: CGRect? = section == .tabs ? mailSection : tabsSection
        if let other {
            let aboveOther = p.y >= other.midY
            let targetTabsAboveMail = section == .tabs ? aboveOther : !aboveOther
            let y = aboveOther ? other.maxY : other.minY - 3
            return SidebarSectionDropTarget(tabsAboveMail: targetTabsAboveMail, line: line(y: y))
        }
        // The other section is scrolled out of view: dragging to the edge where it sits moves past it.
        let otherIsAbove = (section == .tabs && !tabsAboveMail) || (section == .mail && tabsAboveMail)
        if otherIsAbove, p.y >= sideArea.maxY - 64 {
            return SidebarSectionDropTarget(tabsAboveMail: section == .tabs, line: line(y: sideArea.maxY - 3))
        }
        if !otherIsAbove, p.y <= sideArea.minY + 64 {
            return SidebarSectionDropTarget(tabsAboveMail: section != .tabs, line: line(y: sideArea.minY + 2))
        }
        return nil
    }
}
