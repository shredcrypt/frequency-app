import CoreGraphics

/// Safari-style tab bar layout: tabs always expand to fill the full available width of the strip,
/// and smoothly shrink together as more tabs are opened so every tab stays visible and clickable
/// without sideways scrolling or clipping.
enum TabLayout {
    static let gap: CGFloat = 4
    /// Below this a tab shows only its icon. It is not a floor: with very many tabs they keep
    /// shrinking so that every one of them still fits and can be clicked.
    static let titleThreshold: CGFloat = 64

    /// Gap between tabs. Keeps `baseGap` when tabs have room and shrinks when crowded so gaps
    /// never eat all the width or push tabs past the strip's trailing edge.
    static func spacing(available: CGFloat, count: Int, preferred: CGFloat = 140,
                        baseGap: CGFloat = TabLayout.gap) -> CGFloat {
        guard count > 1, available.isFinite, available > 0 else { return baseGap }
        let slot = available / CGFloat(count)
        var gap: CGFloat
        if slot >= 20 {
            gap = baseGap
        } else if slot >= 12 {
            gap = min(baseGap, 2)
        } else if slot >= 6 {
            gap = min(baseGap, 1)
        } else {
            gap = 0
        }
        if gap * CGFloat(count - 1) >= available * 0.5 {
            gap = 0
        }
        return gap
    }

    /// Safari-style equal-share width: every tab expands to fill 100% of the available bar width,
    /// shrinking smoothly as more tabs open. When there are no tabs (or no measured room yet),
    /// `preferred` is returned as a sensible fallback.
    static func width(available: CGFloat, count: Int, preferred: CGFloat = 140,
                      gap: CGFloat = TabLayout.gap) -> CGFloat {
        guard count > 0 else { return preferred }
        guard available.isFinite, available > 0 else { return preferred }
        let gaps = gap * CGFloat(max(0, count - 1))
        let usable = max(0, available - gaps)
        return usable / CGFloat(count)
    }

    /// The total width the strip needs at the given tab width.
    static func totalWidth(count: Int, tabWidth: CGFloat, gap: CGFloat = TabLayout.gap) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * tabWidth + gap * CGFloat(count - 1)
    }

    /// True when the tabs fit without any tab being clipped.
    static func fits(available: CGFloat, count: Int, preferred: CGFloat = 140,
                     gap: CGFloat = TabLayout.gap) -> Bool {
        totalWidth(count: count, tabWidth: width(available: available, count: count,
                                                 preferred: preferred, gap: gap),
                   gap: gap) <= available + 0.5
    }
}
