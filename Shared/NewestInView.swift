import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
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
/// Where to scroll to: the newest message itself, never a marker below the messages. A lazy stack only guesses
/// the height of rows it hasn't built, so the end of the list is a guess too, and `--check-chat-open` saw one
/// about twice too tall (11,195 pt for 5,921 pt of messages). A marker below the messages sits at the end of
/// that guess: the chat opened on the empty space there, with none of its messages built, until a scroll made
/// SwiftUI measure again. Going to a message makes SwiftUI build that message, and then the end is real.
/// (A marker as the last row *inside* the lazy stack doesn't help; that was tried and opened blank too.)
///
/// Older messages added above the ones you are reading: a scroll view keeps its distance from the top, so you were
/// thrown back a whole page. The message at the top of the screen is kept exactly where it was (`ReadingPlace`).
///
/// Use: `.modifier(NewestInView(proxy:messages:))` on the ScrollView, `.messageRow(id, newest:, space:)` on every
/// message, `.background(NewestInView.Watcher())` on the LazyVStack, and nothing below the last message: no
/// bottom padding and no other row (`space` is for that).
struct NewestInView: ViewModifier {
    let proxy: ScrollViewProxy
    private let ends: Ends
    @State private var place = ReadingPlace()
    #if os(macOS)
    @State private var follower = BottomFollower()
    #else
    @State private var following = true
    /// A finger is on the list, or it is still gliding.
    @State private var person = false
    @State private var glide = Glide()
    #endif

    private struct Ends: Equatable { var oldest, newest: AnyHashable?; var count: Int }

    init<Messages: BidirectionalCollection>(proxy: ScrollViewProxy, messages: Messages) where Messages.Element: Identifiable {
        self.proxy = proxy
        ends = Ends(oldest: messages.first.map { AnyHashable($0.id) }, newest: messages.last.map { AnyHashable($0.id) }, count: messages.count)
    }

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .defaultScrollAnchor(.bottom)
            .environment(\.bottomFollower, follower)
            .environment(\.readingPlace, place)
            // Also when the messages are there from the start (coming back to a tab).
            .onChange(of: ends, initial: true) { old, new in
                if old == new || old.newest != new.newest {
                    guard new.newest != nil else { return }
                    follower.following = true
                    toNewest()
                    follower.pin()
                } else if old.oldest != new.oldest, new.count > old.count, !follower.following {
                    keepPlace()
                }
            }
        #else
        content
            .defaultScrollAnchor(.bottom)
            .environment(\.glide, glide)
            .environment(\.readingPlace, place)
            .onChange(of: ends, initial: true) { old, new in
                if old == new || old.newest != new.newest {
                    guard new.newest != nil else { return }
                    following = true
                    toNewest()
                } else if old.oldest != new.oldest, new.count > old.count, !following {
                    keepPlace()
                }
            }
            .onScrollPhaseChange { _, phase in person = phase != .idle }
            .onScrollGeometryChange(for: ScrollEdge.self) { g in
                ScrollEdge(offset: g.contentOffset.y, visible: g.containerSize.height,
                           content: g.contentSize.height, gap: g.contentSize.height - g.visibleRect.maxY)
            } action: { moved(from: $0, to: $1) }
        #endif
    }

    #if !os(macOS)
    private func moved(from old: ScrollEdge, to new: ScrollEdge) {
        // Tapping the top of the screen glides up without a scroll phase, and so may VoiceOver. The list's own
        // corrections, and every scroll done here, are jumps, never a glide.
        let person = person || glide.isOn || (UIAccessibility.isVoiceOverRunning && ScrollEdge.wentUp(old, new))
        let step = ScrollEdge.step(old: old, new: new, following: following, person: person)
        if step.following != following { following = step.following }
        if step.repin { toNewest() }
    }
    #endif

    /// No animation: an animated scroll aimed at a row the lazy stack hasn't measured yet can land short,
    /// and its in-between positions would look like the person scrolling away.
    private func toNewest() {
        if let id = ends.newest { go(to: id, .bottom) }
    }

    /// Older messages came in above: the message at the top of the screen stays where it is.
    private func keepPlace() {
        if let (id, spot) = place.top { go(to: id, spot.anchor) }
    }

    private func go(to id: AnyHashable, _ anchor: UnitPoint) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { proxy.scrollTo(id, anchor: anchor) }
    }

    /// Behind the lazy stack (always there, unlike its rows): it finds the real scroll view.
    struct Watcher: View {
        #if os(macOS)
        @Environment(\.bottomFollower) private var follower
        var body: some View { FollowerHook(follower: follower) }
        #else
        @Environment(\.glide) private var glide
        var body: some View { GlideHook(glide: glide) }
        #endif
    }
}

extension View {
    /// One message of the list. The newest one has the empty room under the list inside it (`space`), so its
    /// bottom edge is the end of the list and going to it goes all the way down.
    func messageRow<ID: Hashable>(_ id: ID, newest: Bool, space: CGFloat) -> some View {
        padding(.bottom, newest ? space : 0).background(RowSpot(id: AnyHashable(id))).id(id)
    }
}

/// Where the messages that are built right now sit on the screen.
@MainActor final class ReadingPlace {
    struct Spot: Equatable {
        /// Distance from the top of the visible area to the top of the message (below 0: partly scrolled away).
        var top: CGFloat
        var height: CGFloat
        var visible: CGFloat

        /// What to give `scrollTo` to have the message end up here again. It lines up one point of the message with
        /// the same point of the visible area, `y` of the way down both, so `top + y * height == y * visible`.
        /// A message exactly as tall as the visible area has no such point; its top goes to the top.
        var anchor: UnitPoint {
            let spare = visible - height
            return abs(spare) < 1 ? .top : UnitPoint(x: 0.5, y: top / spare)
        }
    }

    var spots: [AnyHashable: Spot] = [:] { didSet { Self.lastUsed = self } }
    /// The list that moved last, for `--check-chat-open`.
    private(set) static weak var lastUsed: ReadingPlace?

    /// The first message that starts on the screen, or the one that fills it.
    var top: (id: AnyHashable, spot: Spot)? {
        let seen = spots.filter { $0.value.top < $0.value.visible && $0.value.top + $0.value.height > 0 }
        let best = seen.filter { $0.value.top >= 0 }.min { $0.value.top < $1.value.top } ?? seen.max { $0.value.top < $1.value.top }
        return best.map { ($0.key, $0.value) }
    }
}

private struct RowSpot: View {
    let id: AnyHashable
    @Environment(\.readingPlace) private var place
    var body: some View {
        Color.clear
            .onGeometryChange(for: ReadingPlace.Spot.self) { g in
                let f = g.frame(in: .scrollView)
                return ReadingPlace.Spot(top: f.minY, height: f.height, visible: g.bounds(of: .scrollView)?.height ?? 0)
            } action: { place?.spots[id] = $0 }
            .onDisappear { place?.spots[id] = nil }
    }
}

private struct ReadingPlaceKey: EnvironmentKey {
    static let defaultValue: ReadingPlace? = nil
}

extension EnvironmentValues {
    var readingPlace: ReadingPlace? {
        get { self[ReadingPlaceKey.self] }
        set { self[ReadingPlaceKey.self] = newValue }
    }
}

/// Keeping what you loaded when a chat is read again.
enum LoadedPages {
    /// `newest` is the latest page, read again. Older pages stay as long as the two touch; if so much arrived
    /// that they don't, there would be a hole between them, so only the new page is kept (nil: nothing was kept).
    static func older<M: Identifiable>(than newest: [M], in loaded: [M], ts: (M) -> Int64) -> [M]? {
        let ids = Set(newest.map(\.id))
        guard let first = newest.first, loaded.contains(where: { ids.contains($0.id) }) else { return nil }
        let kept = loaded.filter { ts($0) <= ts(first) && !ids.contains($0.id) }
        return kept.isEmpty ? nil : kept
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
    /// whether to scroll back down to it now. `person`: somebody is scrolling this list right now. Without
    /// that, a move is the list's own doing (rows got measured, the space for it changed) and never a reason
    /// to stop following: taking those for scrolling is how a chat could open above its newest message.
    static func step(old: ScrollEdge, new: ScrollEdge, following: Bool, person: Bool) -> (following: Bool, repin: Bool) {
        let moved = abs(new.offset - old.offset) > 0.5
        if person, moved { return (new.gap <= near, false) }
        let follow = following || (moved && !resized(old, new) && !wentUp(old, new) && new.gap <= near)
        return (follow, follow && new.gap > 0.5)
    }

    /// Away from the newest message, with nothing resized that would explain it.
    static func wentUp(_ old: ScrollEdge, _ new: ScrollEdge) -> Bool {
        new.offset < old.offset - 0.5 && new.gap > 0.5 && !resized(old, new)
    }

    static func resized(_ old: ScrollEdge, _ new: ScrollEdge) -> Bool {
        abs(new.visible - old.visible) > 0.5 || abs(new.content - old.content) > 0.5
    }
}

#if !os(macOS)
/// Whether the iPhone's real scroll view is gliding somewhere right now.
@MainActor final class Glide {
    weak var scroll: UIScrollView?
    var isOn: Bool { scroll?.isScrollAnimating ?? false }
}

private struct GlideKey: EnvironmentKey {
    static let defaultValue: Glide? = nil
}

extension EnvironmentValues {
    var glide: Glide? {
        get { self[GlideKey.self] }
        set { self[GlideKey.self] = newValue }
    }
}

/// An invisible view inside the list that finds the list's real scroll view.
private struct GlideHook: UIViewRepresentable {
    let glide: Glide?
    func makeUIView(context: Context) -> Hook { let v = Hook(); v.isUserInteractionEnabled = false; return v }
    func updateUIView(_ v: Hook, context: Context) { v.glide = glide; v.connect() }

    final class Hook: UIView {
        weak var glide: Glide?
        override func didMoveToWindow() { super.didMoveToWindow(); connect() }
        func connect() {
            guard window != nil else { return }
            var v = superview
            while let u = v, !(u is UIScrollView) { v = u.superview }
            glide?.scroll = v as? UIScrollView
        }
    }
}
#endif

#if os(macOS)
/// Watches the real AppKit scroll view of one chat list and keeps it at the end while following.
@MainActor final class BottomFollower {
    var following = true
    private weak var scroll: NSScrollView?
    private var last: ScrollEdge?
    private var watchers: [NSObjectProtocol] = []
    private var pinning = false
    /// Between macOS's "somebody began scrolling" and "stopped" (wheel, trackpad with its glide, scroll bar).
    private var scrolling = false
    /// The list went up by itself and nothing else changed yet: see `changed`.
    private var unexplained = false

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
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
            watchers.append(c.addObserver(forName: name, object: s, queue: nil) { [weak self] n in
                let name = n.name
                MainActor.assumeIsolated { self?.personScrolled(name) }
            })
        }
        last = reading()
        if following { pin() }
    }

    func detach() {
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        scroll = nil
        last = nil
        scrolling = false
        unexplained = false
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

    /// Plain mouse wheels only send "did scroll", without a beginning and an end.
    private func personScrolled(_ name: Notification.Name) {
        scrolling = name == NSScrollView.willStartLiveScrollNotification || (scrolling && name != NSScrollView.didEndLiveScrollNotification)
        guard name == NSScrollView.didLiveScrollNotification, let now = reading() else { return }
        unexplained = false
        following = now.gap <= ScrollEdge.near
        last = now
    }

    /// Ways to scroll that macOS doesn't announce: selecting text past the edge, Page Up and Home, VoiceOver.
    private var person: Bool {
        if scrolling || NSWorkspace.shared.isVoiceOverEnabled { return true }
        guard let s = scroll, let e = NSApp.currentEvent, e.window === s.window else { return false }
        switch e.type {
        case .leftMouseDragged:
            let x = s.convert(e.locationInWindow, from: nil).x
            return NSEvent.pressedMouseButtons & 1 == 1 && x >= 0 && x <= s.bounds.width
        case .keyDown: return e.keyCode == 116 || e.keyCode == 115
        default: return false
        }
    }

    private func changed() {
        guard !pinning, let new = reading() else { return }
        defer { last = reading() }
        guard let old = last else { return }
        let person = person
        if ScrollEdge.resized(old, new) {
            unexplained = false
        } else if following, !person, new.gap > ScrollEdge.near {
            // Going up with nothing resized is either the first half of the list measuring its rows (the size
            // follows in the same pass) or a way of scrolling not known here. Wait for the end of the pass.
            unexplained = true
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.unexplained else { return }
                    self.unexplained = false
                    self.following = false
                }
            }
            return
        }
        let step = ScrollEdge.step(old: old, new: new, following: following, person: person)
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
