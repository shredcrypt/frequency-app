import AppKit
import Observation
import SwiftUI

/// Where the message box is in a chat: at the bottom, or at the top right under the chat's name with the newest
/// message right under it (everything you look at while chatting is then at the top of the screen).
///
/// At the bottom unless you move it (Settings → Chat, or ⌥⌘B). Frequency Test starts with it at the top.
@MainActor @Observable
final class MessageBoxPlace {
    static let shared = MessageBoxPlace()
    static let key = "chat.boxAtTop"

    private(set) var atTop: Bool

    private init() {
        // The `--check-…` runs measure the usual layout unless they ask for this one.
        let checking = CommandLine.arguments.contains { $0.hasPrefix("--check-") || $0.hasPrefix("--capture-") }
        atTop = !checking && (UserDefaults.standard.object(forKey: Self.key) as? Bool ?? AppHome.isTestApp(AppHome.bundleID))
    }

    /// `save: false` is for checks: the person's own choice stays as it is.
    func set(_ top: Bool, via: String, save: Bool = true) {
        guard top != atTop else { return }
        atTop = top
        if save { UserDefaults.standard.set(top, forKey: Self.key) }
        AppLog.write("chat: message box moved to the \(top ? "top" : "bottom") (\(via))")
    }

    /// What the menu and the command bar say.
    var moveTitle: String { atTop ? "Move Message Box to the Bottom" : "Move Message Box to the Top" }
}

/// The message list under a box that is at the top: it starts at the newest message and stays there while you are
/// at it. While you read older messages, a growing box, an AI draft or "typing…" never moves what you read.
struct NewestAtTop: ViewModifier {
    let proxy: ScrollViewProxy
    let newest: Int64?
    let follower: TopFollower
    /// Set by `--check-box-top` only: where each message is on the screen.
    static var place: ReadingPlace?

    func body(content: Content) -> some View {
        content.environment(\.readingPlace, Self.place).onChange(of: newest) { _, id in
            // A new message (theirs or yours) always brings you to it, as with the box at the bottom.
            guard let id else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { proxy.scrollTo(id, anchor: .top) }
            follower.toStart()
        }
    }

    /// Behind the lazy stack: finds the list's real scroll view.
    struct Watcher: NSViewRepresentable {
        let follower: TopFollower
        func makeNSView(context: Context) -> Hook { Hook() }
        func updateNSView(_ v: Hook, context: Context) { v.follower = follower; v.connect() }
        static func dismantleNSView(_ v: Hook, coordinator: ()) { v.follower?.detach(from: v.list) }

        final class Hook: NSView {
            weak var follower: TopFollower?
            private(set) weak var list: NSScrollView?
            override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); connect() }
            func connect() {
                guard window != nil, let s = enclosingScrollView else { return }
                list = s
                follower?.attach(s)
            }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}

/// Watches the real AppKit scroll view of a newest-first list (SwiftUI's own idea of where it is can't be trusted
/// after a resize, see `NewestInView`).
@MainActor final class TopFollower {
    private weak var scroll: NSScrollView?
    private var watchers: [NSObjectProtocol] = []
    /// Where the list belongs until the layout under way is done: SwiftUI puts its own, older offset back in the
    /// same pass, right after the list was moved.
    private var target: CGFloat?
    private var moving = false
    private var visible: CGFloat = 0
    private var windowHeight: CGFloat = 0

    func attach(_ s: NSScrollView) {
        guard s !== scroll else { return }
        stopWatching()
        scroll = s
        let clip = s.contentView
        visible = clip.bounds.height
        windowHeight = s.window?.frame.height ?? 0
        clip.postsFrameChangedNotifications = true
        clip.postsBoundsChangedNotifications = true
        let c = NotificationCenter.default
        watchers = [
            c.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.resized() }
            },
            c.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.hold() }
            },
        ]
    }

    /// A list that is taken away after a new one came in its place (the box was moved and moved back) must not
    /// end the watching of the new one.
    func detach(from s: NSScrollView?) {
        if s == nil || s === scroll { stopWatching() }
    }

    private func stopWatching() {
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        target = nil
        scroll = nil
    }

    /// To the newest message.
    func toStart() {
        guard let s = scroll else { return }
        target = nil
        go(s, to: edge(s, -10_000_000))
    }

    private func resized() {
        guard let s = scroll else { return }
        let height = s.contentView.bounds.height, window = s.window?.frame.height ?? 0
        defer { visible = height; windowHeight = window }
        // The list can change its height more than once in a pass: go on from where it belongs, not from where it was put.
        if let y = TopEdge.offset(target ?? s.contentView.bounds.minY, start: edge(s, -10_000_000), end: edge(s, 10_000_000),
                                  old: visible, new: height, windowResized: abs(window - windowHeight) > 0.5) {
            if target == nil {
                RunLoop.main.perform(inModes: [.common]) { [weak self] in MainActor.assumeIsolated { self?.settle() } }
            }
            target = y
            go(s, to: y)
        }
    }

    private func hold() {
        guard let s = scroll, let target, !moving else { return }
        go(s, to: target)
    }

    /// The pass is over: from here on the list is free to scroll.
    private func settle() {
        hold()
        target = nil
    }

    /// How far the list can scroll that way (insets included).
    private func edge(_ s: NSScrollView, _ y: CGFloat) -> CGFloat {
        var r = s.contentView.bounds
        r.origin.y = y
        return s.contentView.constrainBoundsRect(r).origin.y
    }

    private func go(_ s: NSScrollView, to y: CGFloat) {
        let clip = s.contentView
        guard abs(clip.bounds.origin.y - y) > 0.5 else { return }
        moving = true
        defer { moving = false }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        s.reflectScrolledClipView(clip)
    }
}
