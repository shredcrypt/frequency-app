import AppKit
import SwiftUI

/// Dragging tabs between the top bar and the sidebar, and reordering them in either place.
///
/// Why Frequency does this itself instead of using macOS drag and drop: the system drag was
/// started by SwiftUI in one part of the window and could not be seen by the other part (a tab
/// in the sidebar could never be dropped on the top bar), and the clipboard it travels on was
/// not readable while it was over the sidebar. Here the mouse is simply followed: press on a
/// tab, move more than 5 points, and the tab under the pointer when you let go decides where it
/// lands. Nothing runs while no tab is being pressed; there is no timer.
@MainActor
@Observable
final class TabDrag {
    static let shared = TabDrag()

    /// True while a tab is being dragged. The top bar shows itself for the drag when it is put away.
    private(set) var active = false
    /// Non-nil while a sidebar section header ("Tabs" or "Mail") is being dragged.
    private(set) var draggingSection: SidebarSection?
    /// The sidebar is put away: the left edge of the window offers to bring it back.
    private(set) var offersSidebar = false

    private enum DragKind {
        case tab(id: String)
        case section(SidebarSection)
    }

    private var isDragging: Bool { active || draggingSection != nil }

    @ObservationIgnored private var probes = NSHashTable<TabProbeView>.weakObjects()
    @ObservationIgnored private var areas = NSHashTable<TabAreaView>.weakObjects()
    @ObservationIgnored private var sectionHandles = NSHashTable<SidebarSectionHandleView>.weakObjects()
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var resign: NSObjectProtocol?
    @ObservationIgnored private var pressed: (kind: DragKind, title: String, start: NSPoint, window: NSWindow)?
    @ObservationIgnored private var overlay: TabDragOverlay?
    @ObservationIgnored private var lastDrop: Double = 0
    /// Checks turn this off: a drop on the own-window button is written down, and no window opens.
    @ObservationIgnored var opensWindows = true
    @ObservationIgnored private(set) var ownWindowDrops = 0

    /// A click that ends a drag must not also choose the tab it started on.
    var justDropped: Bool { ProcessInfo.processInfo.systemUptime - lastDrop < 0.35 }

    func register(_ probe: TabProbeView) { probes.add(probe) }
    func register(_ area: TabAreaView) { areas.add(area) }
    func register(_ handle: SidebarSectionHandleView) { sectionHandles.add(handle) }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) ?? event }
        }
        resign = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel(why: "Frequency was left") }
        }
    }

    // MARK: events

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown:
            if isDragging { cancel(why: "a new press began") }
            pressed = nil
            guard let window = event.window else { return event }
            if let probe = probe(at: event.locationInWindow, in: window) {
                pressed = (.tab(id: probe.tabID), probe.title, event.locationInWindow, window)
            } else if let handle = sectionHandle(at: event.locationInWindow, in: window) {
                pressed = (.section(handle.section), handle.title, event.locationInWindow, window)
            }
            return event
        case .leftMouseDragged:
            guard let pressed, event.window === pressed.window || event.window == nil else { return event }
            let point = self.point(of: event, in: pressed.window)
            if !isDragging {
                guard TabDropLogic.began(from: pressed.start, to: point) else { return event }
                begin()
            }
            update(at: point)
            // Swallowed, so nothing else (text selection, another drag) starts under the pointer.
            return nil
        case .leftMouseUp:
            guard let pressed else { return event }
            if isDragging { drop(at: point(of: event, in: pressed.window)) }
            self.pressed = nil
            // The release goes on, so the button that was pressed is let go of normally.
            return event
        case .keyDown:
            guard isDragging, event.keyCode == 53 else { return event }   // Esc
            cancel(why: "Esc")
            return nil
        default:
            return event
        }
    }

    private func point(of event: NSEvent, in window: NSWindow) -> NSPoint {
        if event.window === window { return event.locationInWindow }
        return window.convertPoint(fromScreen: NSEvent.mouseLocation)
    }

    private func begin() {
        guard let pressed else { return }
        switch pressed.kind {
        case .tab:
            active = true
            // The sidebar is put away: offer the left edge as the way to it.
            offersSidebar = area(.sidebar, in: pressed.window) == nil
            overlay = TabDragOverlay(over: pressed.window, title: pressed.title)
            AppLog.write("tab drag: started \(pressed.title)")
        case .section(let section):
            draggingSection = section
            offersSidebar = false
            overlay = TabDragOverlay(over: pressed.window, title: pressed.title)
            AppLog.write("sidebar drag: started \(pressed.title) section")
        }
    }

    private func update(at point: NSPoint) {
        guard let pressed else { return }
        switch pressed.kind {
        case .tab:
            let target = self.target(at: point, in: pressed.window)
            overlay?.show(pointer: point, line: target?.line ?? .zero,
                          edge: offersSidebar ? edgeStrip(in: pressed.window) : nil,
                          edgeLit: target?.place == .showSidebar)
        case .section(let section):
            let target = self.sectionTarget(dragging: section, at: point, in: pressed.window)
            overlay?.show(pointer: point, line: target?.line ?? .zero, edge: nil, edgeLit: false)
        }
    }

    private func drop(at point: NSPoint) {
        guard let pressed else { return }
        switch pressed.kind {
        case .tab(let id):
            let target = self.target(at: point, in: pressed.window)
            end()
            lastDrop = ProcessInfo.processInfo.systemUptime
            guard let target else {
                AppLog.write("tab drag: let go outside the tabs; \(pressed.title) stays where it was")
                return
            }
            let model = AppModel.shared
            switch target.place {
            case .zone(let zone):
                if zone == .sidebar, let moveTabs = target.moveTabsAboveMail {
                    model.setSidebarTabsAboveMail(moveTabs, via: "tab drag")
                }
                model.placeTab(id, zone: zone, before: target.before, via: "drag")
            case .showSidebar:
                model.moveTabToSidebar(id)
            case .ownWindow:
                ownWindowDrops += 1
                guard opensWindows else {
                    AppLog.write("tab drag: \(pressed.title) dropped on the own-window button (check: no window is opened)")
                    return
                }
                if let tab = model.allTabs.first(where: { $0.id == id }) {
                    AppLog.write("tab drag: \(pressed.title) dropped on the own-window button")
                    model.popOutRequest = tab.filter
                }
            }
        case .section(let section):
            let target = self.sectionTarget(dragging: section, at: point, in: pressed.window)
            end()
            lastDrop = ProcessInfo.processInfo.systemUptime
            guard let target else {
                AppLog.write("sidebar drag: let go outside the sidebar; \(pressed.title) stays where it was")
                return
            }
            AppModel.shared.setSidebarTabsAboveMail(target.tabsAboveMail, via: "drag")
        }
    }

    func cancel(why: String) {
        guard isDragging || pressed != nil else { return }
        if active { AppLog.write("tab drag: cancelled (\(why))") }
        else if draggingSection != nil { AppLog.write("sidebar drag: cancelled (\(why))") }
        end()
        pressed = nil
    }

    private func end() {
        overlay?.close()
        overlay = nil
        active = false
        draggingSection = nil
        offersSidebar = false
    }

    // MARK: what is where

    private func frame(_ view: NSView) -> NSRect? {
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return nil }
        // Views no longer clip by themselves (macOS 14+), so `visibleRect` alone is the whole
        // container the view sits in. Cut to the view's own bounds, or every tab "is" the whole bar.
        let visible = view.visibleRect.intersection(view.bounds)
        guard visible.width > 1, visible.height > 1 else { return nil }
        return view.convert(visible, to: nil)
    }

    private func probe(at point: NSPoint, in window: NSWindow) -> TabProbeView? {
        probes.allObjects.first { $0.window === window && (frame($0)?.contains(point) ?? false) }
    }

    private func sectionHandle(at point: NSPoint, in window: NSWindow) -> SidebarSectionHandleView? {
        sectionHandles.allObjects.first { $0.enabled && $0.window === window && (frame($0)?.contains(point) ?? false) }
    }

    private func area(_ kind: TabAreaView.Kind, in window: NSWindow) -> NSRect? {
        areas.allObjects.first { $0.kind == kind && $0.window === window && frame($0) != nil }.flatMap(frame)
    }

    private func items(_ zone: TabZone, in window: NSWindow) -> [TabDropLogic.Item] {
        probes.allObjects.compactMap { p in
            guard p.zone == zone, p.window === window, let f = frame(p) else { return nil }
            return TabDropLogic.Item(id: p.tabID, frame: f)
        }
    }

    private func edgeStrip(in window: NSWindow) -> NSRect {
        let content = window.contentLayoutRect
        return NSRect(x: 0, y: 0, width: 64, height: content.height)
    }

    private func target(at point: NSPoint, in window: NSWindow) -> TabDropTarget? {
        let model = AppModel.shared
        let canReorder = model.compactLayout || model.tabsMode
        return TabDropLogic.target(at: point, top: items(.top, in: window), side: items(.sidebar, in: window),
                                   topArea: area(.top, in: window), sideArea: area(.sidebar, in: window),
                                   ownWindow: area(.ownWindow, in: window),
                                   showSidebar: offersSidebar ? edgeStrip(in: window) : nil,
                                   mailSection: canReorder ? area(.mailSection, in: window) : nil,
                                   tabsAboveMail: canReorder ? model.currentSidebarTabsAboveMail : true,
                                   firstSide: model.sidebarTabs.first?.id)
    }

    private func sectionTarget(dragging section: SidebarSection, at point: NSPoint, in window: NSWindow) -> SidebarSectionDropTarget? {
        TabDropLogic.sectionTarget(dragging: section, at: point, sideArea: area(.sidebar, in: window),
                                   mailSection: area(.mailSection, in: window),
                                   tabsSection: area(.tabsSection, in: window),
                                   tabsAboveMail: AppModel.shared.currentSidebarTabsAboveMail)
    }

    /// For checks: where each tab and sidebar section is drawn right now, in window points.
    func drawn(_ zone: TabZone, in window: NSWindow) -> [TabDropLogic.Item] { items(zone, in: window) }
    func drawnArea(_ zone: TabZone, in window: NSWindow) -> NSRect? { area(zone == .top ? .top : .sidebar, in: window) }
    func drawnOwnWindowButton(in window: NSWindow) -> NSRect? { area(.ownWindow, in: window) }
    func drawnSection(_ section: SidebarSection, in window: NSWindow) -> NSRect? {
        area(section == .mail ? .mailSection : .tabsSection, in: window)
    }
    func drawnSectionHandle(_ section: SidebarSection, in window: NSWindow) -> NSRect? {
        sectionHandles.allObjects.first { $0.enabled && $0.section == section && $0.window === window && frame($0) != nil }.flatMap(frame)
    }
}

// MARK: - Probes (invisible AppKit views that say where things are)

/// Sits behind one tab. Never takes a click.
final class TabProbeView: NSView {
    var tabID = ""
    var title = ""
    var zone = TabZone.top
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { MainActor.assumeIsolated { TabDrag.shared.register(self) } }
    }
}

struct TabProbe: NSViewRepresentable {
    let id: String
    let title: String
    let zone: TabZone
    func makeNSView(context: Context) -> TabProbeView {
        let v = TabProbeView()
        v.tabID = id; v.title = title; v.zone = zone
        return v
    }
    func updateNSView(_ v: TabProbeView, context: Context) {
        v.tabID = id; v.title = title; v.zone = zone
    }
}

/// Sits behind a sidebar section header ("Tabs" or "Mail") so dragging it reorders the sections.
final class SidebarSectionHandleView: NSView {
    var section = SidebarSection.tabs
    var title = ""
    var enabled = true
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { MainActor.assumeIsolated { TabDrag.shared.register(self) } }
    }
}

struct SidebarSectionHandle: NSViewRepresentable {
    let section: SidebarSection
    let title: String
    var enabled = true
    func makeNSView(context: Context) -> SidebarSectionHandleView {
        let v = SidebarSectionHandleView()
        v.section = section; v.title = title; v.enabled = enabled
        return v
    }
    func updateNSView(_ v: SidebarSectionHandleView, context: Context) {
        v.section = section; v.title = title; v.enabled = enabled
    }
}

/// Sits behind a whole place a tab can be dropped on: the top bar, the sidebar column, a button,
/// or a sidebar section (`Mail`, `Tabs`).
final class TabAreaView: NSView {
    enum Kind { case top, sidebar, ownWindow, mailSection, tabsSection }
    var kind = Kind.top
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { MainActor.assumeIsolated { TabDrag.shared.register(self) } }
    }
}

struct TabArea: NSViewRepresentable {
    let kind: TabAreaView.Kind
    func makeNSView(context: Context) -> TabAreaView {
        let v = TabAreaView()
        v.kind = kind
        return v
    }
    func updateNSView(_ v: TabAreaView, context: Context) { v.kind = kind }
}

// MARK: - What you see while dragging

/// A see-through window over the main one: the tab's name following the pointer, a line where it
/// will land, and (sidebar put away) a strip on the left edge. It never takes a click.
@MainActor
final class TabDragOverlay {
    private let panel: NSPanel
    private let line = CALayer()
    private let ghost = CATextLayer()
    private let ghostBack = CALayer()
    private let edge = CATextLayer()
    private weak var parent: NSWindow?

    init(over window: NSWindow, title: String) {
        parent = window
        panel = NSPanel(contentRect: window.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        let root = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        root.wantsLayer = true
        panel.contentView = root
        let scale = window.backingScaleFactor
        let accent = NSColor.controlAccentColor

        line.backgroundColor = accent.cgColor
        line.cornerRadius = 1.5
        line.isHidden = true

        edge.string = "Sidebar"
        edge.fontSize = 12
        edge.alignmentMode = .center
        edge.contentsScale = scale
        edge.cornerRadius = 10
        edge.borderWidth = 1.5
        edge.isHidden = true

        ghostBack.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.96).cgColor
        ghostBack.cornerRadius = 9
        ghostBack.borderWidth = 1
        ghostBack.borderColor = accent.withAlphaComponent(0.7).cgColor
        ghostBack.shadowOpacity = 0.25
        ghostBack.shadowRadius = 6
        ghostBack.shadowOffset = CGSize(width: 0, height: -2)
        let shown = title.count > 28 ? String(title.prefix(27)) + "…" : title
        ghost.string = shown
        ghost.fontSize = 12
        ghost.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        ghost.foregroundColor = NSColor.labelColor.cgColor
        ghost.alignmentMode = .center
        ghost.truncationMode = .end
        ghost.contentsScale = scale
        let width = min(220, max(70, CGFloat(shown.count) * 7.2 + 24))
        ghostBack.bounds = CGRect(x: 0, y: 0, width: width, height: 26)
        ghost.frame = CGRect(x: 6, y: 5, width: width - 12, height: 16)
        ghostBack.addSublayer(ghost)
        ghostBack.isHidden = true

        for l in [edge, line, ghostBack] as [CALayer] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "frame": NSNull()]
            root.layer?.addSublayer(l)
        }
        window.addChildWindow(panel, ordered: .above)
    }

    /// Points are in the main window's coordinates (the overlay covers exactly that window).
    func show(pointer: NSPoint, line rect: CGRect, edge strip: CGRect?, edgeLit: Bool) {
        ghostBack.isHidden = false
        ghostBack.position = CGPoint(x: pointer.x + 14 + ghostBack.bounds.width / 2, y: pointer.y - 18)
        line.isHidden = rect.isEmpty
        if !rect.isEmpty { line.frame = rect }
        if let strip {
            let accent = NSColor.controlAccentColor
            edge.isHidden = false
            edge.frame = strip.insetBy(dx: 6, dy: 10)
            edge.backgroundColor = accent.withAlphaComponent(edgeLit ? 0.30 : 0.12).cgColor
            edge.borderColor = accent.withAlphaComponent(edgeLit ? 0.9 : 0.45).cgColor
            edge.foregroundColor = NSColor.labelColor.cgColor
        } else {
            edge.isHidden = true
        }
    }

    func close() {
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
    }
}
