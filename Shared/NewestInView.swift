import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Keeps a chat's newest message in view (Mac and iPhone).
///
/// Why this exists: things keep appearing under the message list right after a message arrives: the AI
/// draft bar (about 90 pt), "typing…", the reply bar, attached files, a text box growing to several
/// lines, the iPhone keyboard. Each one shrinks the list from the bottom. Photos and link previews that
/// finish loading grow the content the same way. A scroll view keeps its top edge where it is, so the
/// newest message slid out of view and had to be scrolled to.
///
/// On the Mac, SwiftUI's own "stay at the bottom" doesn't hold: after the list shrinks, SwiftUI reports
/// that it is at the bottom while the real AppKit scroll view underneath never moved (measured in
/// `--check-chat-bottom`: SwiftUI said 0 pt hidden, the screen showed 48–88 pt hidden). So on the Mac the
/// real `NSScrollView` is watched and moved directly (`BottomFollower`).
///
/// The rule: while you are at the newest message, you stay there through every size change, from
/// whatever cause. Once you scroll up to read older messages, size changes leave you where you are.
/// A new message always brings you to it (as before).
///
/// Use: `.modifier(NewestInView(proxy:newestID:))` on the ScrollView, and `NewestInView.End()` as the
/// last view inside it (outside any lazy stack).
struct NewestInView: ViewModifier {
    static let bottomID = "newest-in-view-bottom"

    let proxy: ScrollViewProxy
    let newestID: AnyHashable?
    #if os(macOS)
    @State private var follower = BottomFollower()
    #else
    @State private var following = true
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .defaultScrollAnchor(.bottom)
            .environment(\.bottomFollower, follower)
            .onChange(of: newestID) { _, id in
                guard id != nil else { return }
                follower.following = true
                toBottom()
                follower.pin()
            }
        #else
        content
            .defaultScrollAnchor(.bottom)
            .onChange(of: newestID) { _, id in
                guard id != nil else { return }
                following = true
                toBottom()
            }
            .onScrollGeometryChange(for: ScrollEdge.self) { g in
                ScrollEdge(offset: g.contentOffset.y, visible: g.containerSize.height,
                           content: g.contentSize.height, gap: g.contentSize.height - g.visibleRect.maxY)
            } action: { old, new in
                let step = ScrollEdge.step(old: old, new: new, following: following)
                if step.following != following { following = step.following }
                if step.repin { toBottom() }
            }
        #endif
    }

    /// No animation: an animated scroll aimed at a row the lazy stack hasn't measured yet can land short,
    /// and its in-between positions would look like the person scrolling away.
    private func toBottom() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
    }

    /// The last view inside the ScrollView: the place to scroll to, and on the Mac the hook that finds the
    /// real scroll view.
    struct End: View {
        #if os(macOS)
        @Environment(\.bottomFollower) private var follower
        #endif
        var body: some View {
            #if os(macOS)
            Color.clear.frame(height: 1).id(NewestInView.bottomID)
                .background(FollowerHook(follower: follower))
            #else
            Color.clear.frame(height: 1).id(NewestInView.bottomID)
            #endif
        }
    }
}

/// One reading of where the chat list is scrolled to. `gap` = how far the end of the list is below the
/// visible area (0 when the newest message is in view).
struct ScrollEdge: Equatable {
    var offset: CGFloat
    var visible: CGFloat
    var content: CGFloat
    var gap: CGFloat

    /// After you scroll, within this many points of the end still counts as "at the newest message".
    static let near: CGFloat = 8

    /// What to do after the list moved or changed size: keep following the newest message or not, and
    /// whether to scroll back down to it now.
    static func step(old: ScrollEdge, new: ScrollEdge, following: Bool) -> (following: Bool, repin: Bool) {
        let resized = abs(new.visible - old.visible) > 0.5 || abs(new.content - old.content) > 0.5
        let movedUp = new.offset < old.offset - 0.5
        // A size change alone: keep following (and go back down) if you were at the newest message.
        // A size change can also pull the list up by itself (it grew taller and there is less to scroll);
        // that is still a size change while the end stays in view.
        if resized && (!movedUp || new.gap <= near) { return (following, following && new.gap > 0.5) }
        // You scrolled: follow only if you are (back) at the end.
        return (new.gap <= near, false)
    }
}

#if os(macOS)
/// Watches the real AppKit scroll view of one chat list and keeps it at the end while following.
@MainActor final class BottomFollower {
    var following = true
    private weak var scroll: NSScrollView?
    private var last: ScrollEdge?
    private var watchers: [NSObjectProtocol] = []
    private var pinning = false

    func attach(_ s: NSScrollView?) {
        guard let s, s !== scroll else { return }
        detach()
        scroll = s
        let clip = s.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let c = NotificationCenter.default
        let changed: @Sendable (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.changed() } }
        watchers.append(c.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil, using: changed))
        watchers.append(c.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: nil, using: changed))
        if let doc = s.documentView {
            doc.postsFrameChangedNotifications = true
            watchers.append(c.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: nil, using: changed))
        }
        last = reading()
        if following { pin() }
    }

    func detach() {
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        scroll = nil
        last = nil
    }

    /// Where the clip view's origin is when the end of the list is in view (insets included).
    private func endOrigin(_ s: NSScrollView) -> CGFloat {
        let clip = s.contentView
        let flipped = s.documentView?.isFlipped ?? true
        var r = clip.bounds
        r.origin.y = flipped ? 10_000_000 : -10_000_000
        return clip.constrainBoundsRect(r).origin.y
    }

    private func reading() -> ScrollEdge? {
        guard let s = scroll, let doc = s.documentView else { return nil }
        let b = s.contentView.bounds
        let flipped = doc.isFlipped
        let end = endOrigin(s)
        return ScrollEdge(offset: flipped ? b.minY : doc.frame.height - b.maxY, visible: b.height,
                          content: doc.frame.height, gap: flipped ? end - b.minY : b.minY - end)
    }

    private func changed() {
        guard !pinning, let new = reading() else { return }
        defer { last = reading() }
        guard let old = last else { return }
        let step = ScrollEdge.step(old: old, new: new, following: following)
        following = step.following
        if step.repin { pin() }
    }

    /// Moves the real scroll view to the end of the list.
    func pin() {
        guard let s = scroll, !pinning else { return }
        pinning = true
        defer { pinning = false; last = reading() }
        let clip = s.contentView
        let y = endOrigin(s)
        guard abs(clip.bounds.origin.y - y) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        s.reflectScrolledClipView(clip)
    }
}

private struct BottomFollowerKey: EnvironmentKey {
    static let defaultValue: BottomFollower? = nil
}

extension EnvironmentValues {
    var bottomFollower: BottomFollower? {
        get { self[BottomFollowerKey.self] }
        set { self[BottomFollowerKey.self] = newValue }
    }
}

/// An invisible view inside the list that hands the list's real scroll view to the follower.
private struct FollowerHook: NSViewRepresentable {
    let follower: BottomFollower?
    func makeNSView(context: Context) -> Hook { Hook() }
    func updateNSView(_ v: Hook, context: Context) {
        v.follower = follower
        v.connect()
    }
    static func dismantleNSView(_ v: Hook, coordinator: ()) { v.follower?.detach() }

    final class Hook: NSView {
        weak var follower: BottomFollower?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); connect() }
        func connect() {
            guard window != nil else { return }
            follower?.attach(enclosingScrollView)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
