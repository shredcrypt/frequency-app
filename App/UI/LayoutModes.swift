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

/// Always-visible layout buttons for the bottom of every sidebar, including compact's narrow column.
struct LayoutSwitcher: View {
    @Environment(AppModel.self) private var model
    var compact = false

    var body: some View {
        Group {
            if compact {
                ViewThatFits(in: .horizontal) {
                    switcherRow(iconOnly: false)
                    switcherRow(iconOnly: true)
                }
            } else {
                switcherRow(iconOnly: false)
            }
        }
        .accessibilityLabel("Layout")
    }

    private func switcherRow(iconOnly: Bool) -> some View {
        HStack(spacing: compact ? 2 : 4) {
            ForEach(LayoutMode.allCases) { mode in
                Button { model.layoutMode = mode } label: {
                    HStack(spacing: compact ? 3 : 4) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: iconOnly ? 11 : (compact ? 9.5 : 10.5)))
                        if !iconOnly {
                            Text(compact ? mode.shortTitle : mode.title)
                                .font(.system(size: compact ? 10.5 : 11, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, iconOnly ? 7 : (compact ? 5 : 6))
                    .padding(.vertical, iconOnly ? 4 : 3.5)
                    .background(model.layoutMode == mode ? Color.accentColor.opacity(0.16) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.layoutMode == mode ? Color.accentColor : .secondary)
                .help("\(mode.title) layout")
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
