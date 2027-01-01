import SwiftUI

/// Shared metadata so the Settings sidebar and Settings detail headers stay 100% consistent.
struct StudioSectionDescriptor {
    let section: String
    let group: String
    let symbol: String
    let gradient: [Color]
    let subtitle: String
}

enum StudioSectionMeta {
    static let all: [StudioSectionDescriptor] = [
        StudioSectionDescriptor(
            section: "Studio Mode",
            group: "Featured",
            symbol: "wand.and.stars",
            gradient: [Color(red: 0.45, green: 0.34, blue: 0.98), Color(red: 0.78, green: 0.25, blue: 0.90)],
            subtitle: "A sleeker, faster Frequency built around how you actually message, browse, and run your work."
        ),
        StudioSectionDescriptor(
            section: "Accounts",
            group: "Essentials",
            symbol: "person.2.fill",
            gradient: [Color(red: 0.16, green: 0.56, blue: 0.98), Color(red: 0.10, green: 0.39, blue: 0.88)],
            subtitle: "Manage linked messengers, Instagram, Fansly & WeChat profiles, and Work vs. Personal routing."
        ),
        StudioSectionDescriptor(
            section: "Mail",
            group: "Essentials",
            symbol: "envelope.fill",
            gradient: [Color(red: 0.24, green: 0.62, blue: 0.99), Color(red: 0.12, green: 0.44, blue: 0.92)],
            subtitle: "Direct Gmail push sync, IMAP mailboxes, signatures, undo-send timing, and quick replies."
        ),
        StudioSectionDescriptor(
            section: "Chat",
            group: "Essentials",
            symbol: "bubble.left.and.bubble.right.fill",
            gradient: [Color(red: 0.18, green: 0.80, blue: 0.44), Color(red: 0.08, green: 0.64, blue: 0.32)],
            subtitle: "GIF search keys, archive behavior, Instagram pacing, and Studio quick snippets."
        ),
        StudioSectionDescriptor(
            section: "Notifications",
            group: "Essentials",
            symbol: "bell.badge.fill",
            gradient: [Color(red: 0.98, green: 0.28, blue: 0.26), Color(red: 0.85, green: 0.16, blue: 0.18)],
            subtitle: "Control macOS alert persistence, per-app stacking, and message previews."
        ),
        StudioSectionDescriptor(
            section: "Layout",
            group: "Workspace",
            symbol: "rectangle.3.group.fill",
            gradient: [Color(red: 0.36, green: 0.44, blue: 0.96), Color(red: 0.24, green: 0.30, blue: 0.84)],
            subtitle: "Tab proportions, text sizes, sidebar density, and page memory retention."
        ),
        StudioSectionDescriptor(
            section: "Browser",
            group: "Workspace",
            symbol: "globe",
            gradient: [Color(red: 0.12, green: 0.67, blue: 0.96), Color(red: 0.08, green: 0.49, blue: 0.88)],
            subtitle: "Ad & tracker blocking, Touch ID logins, kept sites, and lean YouTube playback."
        ),
        StudioSectionDescriptor(
            section: "AI",
            group: "Workspace",
            symbol: "sparkles",
            gradient: [Color(red: 0.65, green: 0.28, blue: 0.96), Color(red: 0.46, green: 0.18, blue: 0.86)],
            subtitle: "OpenRouter draft models, pop-up reply cards, tone rules, and per-app overrides."
        ),
        StudioSectionDescriptor(
            section: "AI on Websites",
            group: "Workspace",
            symbol: "cursorarrow.rays",
            gradient: [Color(red: 0.95, green: 0.42, blue: 0.55), Color(red: 0.80, green: 0.24, blue: 0.44)],
            subtitle: "What the AI may do when it uses a website for you, and how fast."
        ),
        StudioSectionDescriptor(
            section: "Fanvue",
            group: "Workspace",
            symbol: "heart.fill",
            gradient: [Color(red: 0.18, green: 0.76, blue: 0.48), Color(red: 0.09, green: 0.58, blue: 0.36)],
            subtitle: "Creator OAuth sign-in, daily post scheduler, and Mistral Pixtral caption styling."
        ),
        StudioSectionDescriptor(
            section: "iPhone",
            group: "Devices & Security",
            symbol: "iphone",
            gradient: [Color(red: 0.35, green: 0.38, blue: 0.46), Color(red: 0.22, green: 0.24, blue: 0.30)],
            subtitle: "Encrypted iPhone companion pairing, 7-day sideload renewal, and your own Cloudflare relay."
        ),
        StudioSectionDescriptor(
            section: "Safety",
            group: "Devices & Security",
            symbol: "gauge.with.dots.needle.33percent",
            gradient: [Color(red: 0.98, green: 0.62, blue: 0.14), Color(red: 0.90, green: 0.45, blue: 0.08)],
            subtitle: "Per-platform pacing limits so outbound volume stays safely under rate ceilings."
        ),
        StudioSectionDescriptor(
            section: "Privacy",
            group: "Devices & Security",
            symbol: "lock.fill",
            gradient: [Color(red: 0.18, green: 0.54, blue: 0.96), Color(red: 0.10, green: 0.36, blue: 0.78)],
            subtitle: "Snooper blur cover, Touch ID auto-lock, read receipts, and local AES-256 storage."
        ),
    ]

    static func info(for section: String) -> StudioSectionDescriptor {
        all.first { $0.section == section } ?? StudioSectionDescriptor(
            section: section,
            group: "Workspace",
            symbol: "gearshape.fill",
            gradient: [.gray, .secondary],
            subtitle: ""
        )
    }

    static let sidebarGroups: [String] = ["Essentials", "Workspace", "Devices & Security"]
}

/// Apple System Settings-style rounded gradient squircle icon badge.
/// Uses fixed `.system(size:)` sizing so `uiScale = 1.4` never distorts settings chrome.
struct StudioIconBadge: View {
    let symbol: String
    let gradient: [Color]
    var size: CGFloat = 24
    var cornerRadius: CGFloat = 6

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
            Image(systemName: symbol)
                .font(.system(size: size * 0.54, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

/// Crisp top banner inside every Settings pane, matching modern macOS System Settings.
struct StudioSectionHeader: View {
    let title: String
    let subtitle: String
    let symbol: String
    let gradient: [Color]
    var badgeText: String? = nil
    var badgeColor: Color = .green

    init(section: String, badgeText: String? = nil, badgeColor: Color = .green) {
        let meta = StudioSectionMeta.info(for: section)
        self.title = meta.section
        self.subtitle = meta.subtitle
        self.symbol = meta.symbol
        self.gradient = meta.gradient
        self.badgeText = badgeText
        self.badgeColor = badgeColor
    }

    init(title: String, subtitle: String, symbol: String, gradient: [Color], badgeText: String? = nil, badgeColor: Color = .green) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.gradient = gradient
        self.badgeText = badgeText
        self.badgeColor = badgeColor
    }

    var body: some View {
        let lang = AppLanguageManager.shared
        HStack(alignment: .center, spacing: 14) {
            StudioIconBadge(symbol: symbol, gradient: gradient, size: 42, cornerRadius: 10.5)
                .shadow(color: (gradient.first ?? .accentColor).opacity(0.24), radius: 6, y: 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(lang.tr(title))
                        .font(.system(size: 19, weight: .bold))
                    if let badgeText, !badgeText.isEmpty {
                        StudioStatusPill(text: lang.tr(badgeText), color: badgeColor)
                    }
                }
                if !subtitle.isEmpty {
                    Text(lang.tr(subtitle))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

/// Elevated grouped surface with macOS 14-compatible subtle border and continuous corner radius.
struct StudioCard<Content: View>: View {
    var padding: CGFloat = 14
    var cornerRadius: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.68))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
    }
}

/// Compact capsule status badge with fixed crisp font.
struct StudioStatusPill: View {
    let text: String
    let color: Color
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }
}

/// Responsive pill button style with subtle hover tint and press feedback.
struct StudioHoverPillStyle: ButtonStyle {
    var active: Bool = false
    var tint: Color = .accentColor
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(active ? tint.opacity(0.18) : (hovering ? Color.primary.opacity(0.08) : Color.primary.opacity(0.04)))
            )
            .overlay(
                Capsule()
                    .strokeBorder(active ? tint.opacity(0.45) : Color.primary.opacity(hovering ? 0.14 : 0.06), lineWidth: 0.75)
            )
            .foregroundStyle(active ? tint : .primary)
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}
