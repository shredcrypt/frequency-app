import SwiftUI

/// Three ways to arrange the same tabs. Nothing is duplicated: switching only changes the chrome.
enum LayoutMode: String, CaseIterable, Identifiable {
    case sidebar
    case tabs
    case compact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sidebar: return "Sidebar"
        case .tabs: return "Tabs"
        case .compact: return "Compact"
        }
    }

    var symbol: String {
        switch self {
        case .sidebar: return "sidebar.left"
        case .tabs: return "rectangle.topthird.inset.filled"
        case .compact: return "rectangle.leadingthird.inset.filled"
        }
    }

    /// Short labels for the narrow compact column; the full name stays in the tooltip.
    var shortTitle: String {
        switch self {
        case .sidebar: return "Side"
        case .tabs: return "Tabs"
        case .compact: return "Comp"
        }
    }
}

/// Always-visible layout buttons for the bottom of every sidebar, adapting cleanly to narrow widths
/// (full labels -> short labels -> icons only) so the sidebar never clips horizontally.
struct LayoutSwitcher: View {
    @Environment(AppModel.self) private var model
    var compact = false

    private enum LabelStyle { case full, short, iconOnly }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !compact {
                switcherRow(style: .full)
            }
            switcherRow(style: .short)
            switcherRow(style: .iconOnly)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityLabel("Layout")
    }

    private func switcherRow(style: LabelStyle) -> some View {
        let isCompactRow = compact || style != .full
        let lang = AppLanguageManager.shared
        return HStack(spacing: isCompactRow ? 2 : 4) {
            ForEach(LayoutMode.allCases) { mode in
                let fullTitle = lang.tr(mode.title)
                let label = lang.tr(style == .full ? mode.title : mode.shortTitle)
                Button { model.layoutMode = mode } label: {
                    HStack(spacing: isCompactRow ? 3 : 4) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: style == .iconOnly ? 11 : (isCompactRow ? 9.5 : 10.5)))
                        if style != .iconOnly {
                            Text(label)
                                .font(.system(size: isCompactRow ? 10.5 : 11, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, style == .iconOnly ? 7 : (isCompactRow ? 5 : 6))
                    .padding(.vertical, style == .iconOnly ? 4 : 3.5)
                    .background(model.layoutMode == mode ? Color.accentColor.opacity(0.16) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.layoutMode == mode ? Color.accentColor : .secondary)
                .help(String(format: lang.tr("%@ layout"), fullTitle))
            }
        }
    }
}

extension AppModel {
    /// The mode shown in the menu and the layout switcher. Derived from the two persisted flags so
    /// older preferences keep working.
    var layoutMode: LayoutMode {
        get { compactLayout ? .compact : (tabsMode ? .tabs : .sidebar) }
        set {
            guard newValue != layoutMode else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: "layout.mode")
            compactLayout = newValue == .compact
            tabsMode = newValue != .sidebar
            AppLog.write("layout: switched to \(newValue.rawValue)")
        }
    }

    func cycleLayout() {
        let all = LayoutMode.allCases
        let i = all.firstIndex(of: layoutMode) ?? 0
        layoutMode = all[(i + 1) % all.count]
    }
}
