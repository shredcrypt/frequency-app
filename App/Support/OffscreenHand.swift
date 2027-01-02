import AppKit
import SwiftUI

/// Checks only: a window nobody sees, with a pointer of its own. The real pointer, screen and clipboard are never used.
@MainActor
struct OffscreenHand {
    let win: NSWindow

    init(_ view: some View, _ size: NSSize, dark: Bool = false) {
        win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.titled, .fullSizeContentView],
                       backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("offscreen-check")
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isReleasedWhenClosed = false
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentView = NSHostingView(rootView: view.environment(AppModel.shared).background(Color(nsColor: .windowBackgroundColor)))
        win.setContentSize(size)
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
    }

    func close() { win.contentView = nil; win.close() }

    func all<V: NSView>(_ kind: V.Type) -> [V] {
        func walk(_ v: NSView) -> [V] { ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap(walk) }
        return win.contentView.map(walk) ?? []
    }

    /// Where a view is, from the top left of the window.
    func frame(_ v: NSView) -> CGRect {
        let r = v.convert(v.bounds, to: nil)
        return CGRect(x: r.minX, y: win.frame.height - r.maxY, width: r.width, height: r.height)
    }

    private func event(_ type: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: win.frame.height - p.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0)
    }

    /// The pointer comes to a place (from the top left of the window).
    func point(_ p: CGPoint) {
        guard let e = event(.mouseMoved, p), let root = win.contentView else { return }
        func walk(_ v: NSView) {
            for area in v.trackingAreas where area.options.contains(.mouseMoved) {
                for type in [NSEvent.EventType.mouseExited, .mouseEntered] {
                    guard let edge = NSEvent.enterExitEvent(with: type, location: e.locationInWindow, modifierFlags: [], timestamp: e.timestamp, windowNumber: win.windowNumber,
                                                            context: nil, eventNumber: 0, trackingNumber: unsafeBitCast(area, to: Int.self), userData: nil) else { continue }
                    if type == .mouseExited { (area.owner as? NSResponder)?.mouseExited(with: edge) } else { (area.owner as? NSResponder)?.mouseEntered(with: edge) }
                }
                (area.owner as? NSResponder)?.mouseMoved(with: e)
            }
            v.subviews.forEach(walk)
        }
        walk(root)
    }

    func click(_ p: CGPoint) {
        if let down = event(.leftMouseDown, p) { win.sendEvent(down) }
        if let up = event(.leftMouseUp, p) { win.sendEvent(up) }
    }

    /// Selects the word there.
    func doubleClick(_ p: CGPoint) {
        for n in 1...2 {
            // Up is already waiting when a view follows the mouse from its own loop.
            if let up = event(.leftMouseUp, p, clicks: n) { NSApp.postEvent(up, atStart: false) }
            if let down = event(.leftMouseDown, p, clicks: n) { win.sendEvent(down) }
        }
    }

    /// What is drawn in a part of the window.
    func pixels(_ r: CGRect) -> NSBitmapImageRep? {
        guard let v = win.contentView else { return nil }
        let area = v.isFlipped ? r : CGRect(x: r.minX, y: v.bounds.height - r.maxY, width: r.width, height: r.height)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: area) else { return nil }
        v.cacheDisplay(in: area, to: rep)
        return rep
    }

    /// The part that changed between two of those, inside an area of this size.
    static func changed(_ a: NSBitmapImageRep?, _ b: NSBitmapImageRep?, _ size: CGSize) -> CGRect? {
        guard let a, let b, let p = a.bitmapData, let q = b.bitmapData, a.bytesPerRow == b.bytesPerRow, a.pixelsHigh == b.pixelsHigh else { return nil }
        let step = a.bitsPerPixel / 8
        var left = Int.max, right = -1, top = Int.max, bottom = -1
        for y in 0..<a.pixelsHigh { for x in 0..<a.pixelsWide {
            let i = y * a.bytesPerRow + x * step
            if abs(Int(p[i]) - Int(q[i])) + abs(Int(p[i + 1]) - Int(q[i + 1])) > 12 { left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y) }
        } }
        let scale = CGFloat(a.pixelsWide) / size.width
        return right < 0 ? nil : CGRect(x: CGFloat(left) / scale, y: CGFloat(top) / scale, width: CGFloat(right - left + 1) / scale, height: CGFloat(bottom - top + 1) / scale)
    }

    /// The menu a right-click there opens, without opening it (that would show it on the screen).
    func menu(_ p: CGPoint) -> NSMenu? {
        guard let e = event(.rightMouseDown, p), let root = win.contentView else { return nil }
        MessageMenuOnText.Catcher.pretend = e
        defer { MessageMenuOnText.Catcher.pretend = nil }
        var v = root.hitTest(root.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow)
        while let now = v {
            if let m = now.menu(for: e) {
                m.delegate?.menuNeedsUpdate?(m)
                m.update()
                return m
            }
            v = now.superview
        }
        return nil
    }

    /// Chooses an item by its name. False: it isn't there or can't be chosen.
    func choose(_ title: String, in menu: NSMenu?) -> Bool {
        guard let menu, let i = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) else { return false }
        menu.performActionForItem(at: i)
        return true
    }

    func picture(_ url: URL, _ part: CGRect? = nil) {
        guard let v = win.contentView, let rep = pixels(part ?? CGRect(origin: .zero, size: v.bounds.size)) else { return }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
