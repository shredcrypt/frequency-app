import SwiftUI

/// Snooper Mode: everything you can read (tab names, sidebar rows, chats, whole emails, web pages,
/// pictures, AI drafts, your own typed text) is blurred until the pointer is over that item.
/// A visual screen-privacy mode — the data on disk is unchanged.
@MainActor
@Observable
final class Snooper {
    static let shared = Snooper()
    private static let key = "snooper.on"

    var on: Bool {
        didSet {
            guard oldValue != on else { return }
            UserDefaults.standard.set(on, forKey: Self.key)
            AppLog.write("snooper: \(on ? "on" : "off")")
        }
    }

    private init() { on = UserDefaults.standard.bool(forKey: Self.key) }

    func toggle() { on.toggle() }

    /// macOS draws the window's title itself, so it can't be blurred: it says "Frequency" instead of
    /// the person, subject or page while Snooper Mode is on.
    static func windowTitle(_ title: String) -> String { shared.on ? "Frequency" : title }
}

private struct SnoopRevealedKey: EnvironmentKey { static let defaultValue = false }

private extension EnvironmentValues {
    /// The pointer is over the row/tab/card this view belongs to (`snoopArea`).
    var snoopRevealed: Bool {
        get { self[SnoopRevealedKey.self] }
        set { self[SnoopRevealedKey.self] = newValue }
    }
}

/// Blurred while Snooper Mode is on; un-blurs while the pointer is over it (or over its `snoopArea`).
struct SnoopBlur: ViewModifier {
    var radius: CGFloat = 8
    var keepsState = false

    func body(content: Content) -> some View {
        if keepsState || Snooper.shared.on {
            SnoopBlurActive(content: content, radius: radius, on: Snooper.shared.on)
        } else {
            content
        }
    }
}

private struct SnoopBlurActive<Content: View>: View {
    let content: Content
    let radius: CGFloat
    let on: Bool
    @Environment(\.snoopRevealed) private var revealed
    @State private var hovered = false

    var body: some View {
        let hidden = on && !hovered && !revealed
        content
            .blur(radius: hidden ? radius : 0)
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.12), value: hidden)
            .contentShape(Rectangle())
    }
}

/// Tracks the pointer for a whole row, tab or card, so hovering anywhere on it reveals all of it.
private struct SnoopArea: ViewModifier {
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .environment(\.snoopRevealed, hovered)
            .onHover { over in
                // With Snooper Mode off nothing reads this, so the pointer causes no redraws.
                let next = over && Snooper.shared.on
                if hovered != next { hovered = next }
            }
    }
}

extension View {
    /// Apply to anything readable. `keepsState`: for views that hold typed text or a loaded page —
    /// turning Snooper Mode on or off must not build them again.
    func snooped(_ radius: CGFloat = 8, keepsState: Bool = false) -> some View {
        modifier(SnoopBlur(radius: radius, keepsState: keepsState))
    }

    /// Apply to the outside of a row, tab or card whose parts are `snooped`.
    func snoopArea() -> some View { modifier(SnoopArea()) }
}
