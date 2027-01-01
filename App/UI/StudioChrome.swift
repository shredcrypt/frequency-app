import AppKit
import SwiftUI

// Studio Mode's unified chrome: floating tab bar with Spaces, adaptive toolbar, Now Playing pill,
// and the built-in Split View. Every piece reads state that already exists (no timers, no polling,
// no extra web views), so turning Studio on adds no constant memory cost.

/// Font size that follows the person's text size but never grows past 115%, so small chrome
/// (Space pills, toolbar labels) cannot overflow at the largest zoom.
@MainActor
private func studioChromeFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
    .system(size: size * min(max(AppModel.shared.uiScale, 0.8), 1.15), weight: weight)
}

// MARK: - Tab bar

/// Floating, Apple-style tab strip: the only tab bar Frequency has (Studio is always on). Uses the
/// same equal-share `TabLayout` math and `TabLayoutProbe` as the old strip.
struct StudioTabBar: View {
    @Environment(AppModel.self) private var model
    @State private var ig = InstagramProfiles.shared
    @State private var renamingIG: UUID?
    @State private var newIGName = ""
    var compact = false
    @AppStorage(TabWidth.storageKey) private var tabWidthRaw = TabWidth.medium.rawValue

    var body: some View {
        let studio = StudioMode.shared
        let allTop = model.tabs
        let tabs = model.tabsShown(allTop, space: studio.activeSpace)
        // ⌘1–⌘9 count positions on the whole top strip, so the hint follows that numbering.
        let numberByID = Dictionary(allTop.enumerated().map { ($0.element.id, $0.offset) },
                                    uniquingKeysWith: { first, _ in first })
        let inset: CGFloat = compact ? 4 : 8
        let baseSpacing: CGFloat = compact ? 2 : 4
        HStack(spacing: compact ? 4 : 6) {
            if !allTop.isEmpty {
                StudioSpacePicker(compact: compact)
            }
            GeometryReader { geo in
                let available = max(0, geo.size.width)
                let preferred = TabWidth.width(tabWidthRaw)
                let spacing = TabLayout.spacing(available: available,
                                                count: tabs.count,
                                                preferred: preferred,
                                                baseGap: baseSpacing)
                let width = TabLayout.width(available: available,
                                            count: tabs.count,
                                            preferred: preferred,
                                            gap: spacing)
                HStack(spacing: spacing) {
                    ForEach(tabs) { t in
                        StudioTabPill(tab: t, number: numberByID[t.id], selected: model.filter == t.filter,
                                      count: model.unread(for: t), asleep: igAsleep(t),
                                      compact: compact, width: width,
                                      onClose: TabContextMenu.isClosable(t) ? { TabContextMenu.close(t, model: model) } : nil)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)),
                                removal: .opacity.combined(with: .scale(scale: 0.92))
                            ))
                            // Says where this tab is drawn, for dragging (`TabDrag`).
                            .background(TabProbe(id: t.id, title: t.title, zone: .top))
                            .contextMenu {
                                TabContextMenu(tab: t, location: .topBar,
                                               onRenameIG: { id, name in
                                                   newIGName = name
                                                   renamingIG = id
                                               },
                                               onClose: TabContextMenu.isClosable(t) ? { TabContextMenu.close(t, model: model) } : nil)
                            }
                    }
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.88), value: tabs.map(\.id))
                .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                .background(TabLayoutProbe(count: tabs.count,
                                           available: available,
                                           tabWidth: width,
                                           gap: spacing))
            }
            StudioNewTabButton(compact: compact)
        }
        .padding(.horizontal, inset)
        .padding(.vertical, compact ? 3 : 6)
        .frame(height: compact ? 32 : 42)
        .clipped()
        .background(.bar)
        // The whole bar takes a dropped tab, also when it has no tabs left.
        .background(TabArea(kind: .top))
        .alert("Rename profile", isPresented: Binding(get: { renamingIG != nil }, set: { if !$0 { renamingIG = nil } })) {
            TextField(ig.nameHint(renamingIG), text: $newIGName)
            Button("Save") {
                if let id = renamingIG { ig.rename(id, to: newIGName) }
                renamingIG = nil
            }
            Button("Cancel", role: .cancel) { renamingIG = nil }
        }
    }

    private func igAsleep(_ t: AppTab) -> Bool {
        if case .instagram(let id) = t.filter { return !ig.isLive(id) }
        return false
    }
}

/// One small pill instead of five buttons: the icon (and name, once filtered) of the chosen
/// Space, with the full list one click away. Shown on the top bar, and in the sidebar's "Tabs"
/// header while the top bar is put away.
struct StudioSpacePicker: View {
    var compact = false

    var body: some View {
        let active = StudioMode.shared.activeSpace
        let filtered = active != .all
        let selection = Binding<StudioSpace>(
            get: { StudioMode.shared.activeSpace },
            set: { space in
                guard space != StudioMode.shared.activeSpace else { return }
                StudioMode.shared.activeSpace = space
                if space == .profile2 { ProfileTabs.showExisting(\.profile2) }
                if space == .profile3 { ProfileTabs.showExisting(\.profile3) }
                if space == .profile4 { ProfileTabs.showExisting(\.profile4) }
                AppLog.write("studio: space \(space.rawValue)")
                UsageTelemetry.shared.noteAction("space_select", detail: space.rawValue)
            }
        )
        Menu {
            Picker("Show tabs for", selection: selection) {
                ForEach(StudioSpace.allCases) { space in
                    Label(space.title, systemImage: space.symbol).tag(space)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: active.symbol)
                    .font(studioChromeFont(compact ? 10 : 11, weight: .semibold))
                if filtered && !compact {
                    Text(active.title)
                        .font(studioChromeFont(11, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: "chevron.down")
                    .font(studioChromeFont(compact ? 7 : 7.5, weight: .bold))
                    .opacity(0.7)
            }
            .padding(.horizontal, filtered && !compact ? 9 : 7)
            .frame(height: compact ? 22 : 26)
            .foregroundStyle(filtered ? Color.accentColor : Color.secondary)
            .background(Capsule().fill(filtered ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06)))
            .overlay(Capsule().strokeBorder(filtered ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.08),
                                            lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(filtered ? "Showing \(active.title) tabs — click to pick another Space" : "Show the tabs of one Space")
    }
}

/// The "+" that opens a new browser tab. On the top bar, and in the sidebar's "Tabs" header.
struct StudioNewTabButton: View {
    @Environment(AppModel.self) private var model
    var compact = false

    var body: some View {
        Button { model.newBrowserTab() } label: {
            Image(systemName: "plus")
                .font(studioChromeFont(compact ? 11 : 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: compact ? 22 : 26, height: compact ? 22 : 26)
                .contentShape(Circle())
        }
        .buttonStyle(StudioChromeIconStyle(shape: .circle))
        .help("New Browser Tab (⌘T)")
    }
}

/// One floating pill tab. Hover state lives in `StudioTabChrome`, so moving the pointer across the
/// strip never re-evaluates this body.
private struct StudioTabPill: View {
    @Environment(AppModel.self) private var model
    let tab: AppTab
    let number: Int?
    let selected: Bool
    let count: Int
    let asleep: Bool
    var compact = false
    let width: CGFloat
    let onClose: (() -> Void)?

    private var showTitle: Bool { width >= TabLayout.titleThreshold }
    private var showBadge: Bool { width >= 88 }
    private var canShowClose: Bool { onClose != nil && width >= 88 }

    private var isProfile2: Bool {
        if case .webPage(let id) = tab.filter { return BrowserModel.shared.isProfile2Page(id) }
        return false
    }

    private var isProfile3: Bool {
        if case .webPage(let id) = tab.filter { return BrowserModel.shared.isProfile3Page(id) }
        return false
    }

    private var isProfile4: Bool {
        if case .webPage(let id) = tab.filter { return BrowserModel.shared.isProfile4Page(id) }
        return false
    }

    var body: some View {
        let soundOn = model.audioPlaying(for: tab)
        let trailingIcons = (soundOn && showTitle ? 1 : 0) + (canShowClose ? 1 : 0)
        let hPad: CGFloat = showTitle ? (compact ? 8 : 11) : (width < 14 ? 0 : 2)
        let maxIcon: CGFloat = compact ? 13 : 15
        let iconRoom = max(4, width - hPad * 2 - 2) / max(1, model.uiScale)
        let iconSize = showTitle ? nil : max(4, min(maxIcon, iconRoom))
        Button { model.openTab(tab) } label: {
            HStack(spacing: compact ? 5 : 7) {
                TabIcon(tab: tab, compact: compact, size: iconSize)
                if showTitle {
                    Text(tab.title)
                        .font(.tab(compact ? 12 : 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.78))
                        .lineLimit(1)
                    if isProfile2, width >= 145 {
                        Text("Profile 2")
                            .font(.tab(9, weight: .semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.purple.opacity(0.16), in: Capsule())
                            .fixedSize()
                    }
                    if isProfile3, width >= 130 {
                        Text("Profile 3")
                            .font(.tab(9, weight: .semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.teal.opacity(0.16), in: Capsule())
                            .fixedSize()
                    }
                    if isProfile4, width >= 145 {
                        Text("Profile 4")
                            .font(.tab(9, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .fixedSize()
                    }
                    Spacer(minLength: 2)
                }
                if showBadge {
                    TabCountBadge(tab: tab, count: count, asleep: asleep, selected: false)
                }
            }
            .padding(.leading, hPad)
            .padding(.trailing, showTitle ? (trailingIcons > 0 ? CGFloat(trailingIcons) * 20 + 4 : (compact ? 8 : 11)) : hPad)
            .snooped(9)
            .frame(width: width, alignment: showTitle ? .leading : .center)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .modifier(StudioTabChrome(selected: selected, accent: Networks.color(tab.network), width: width,
                                  soundOn: soundOn && showTitle, compact: compact,
                                  mute: { model.muteAudio(for: tab) },
                                  onClose: canShowClose ? onClose : nil))
        .frame(width: width)
        .clipped()
        .contentShape(Rectangle())
        .snoopArea()
    }

    private var helpText: String {
        if case .instagram(let id) = tab.filter,
           let p = InstagramProfiles.shared.profiles.first(where: { $0.id == id }) {
            return InstagramProfiles.shared.tabHelp(for: p)
        }
        if let number, number < 9 { return "\(tab.title) (⌘\(number + 1)) — right-click for more" }
        return tab.title
    }
}

/// Background, hover, mute and close button for a Studio tab pill.
private struct StudioTabChrome: ViewModifier {
    let selected: Bool
    let accent: Color
    let width: CGFloat
    let soundOn: Bool
    let compact: Bool
    let mute: () -> Void
    let onClose: (() -> Void)?
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let indicatorInset = width > 4 ? min(14, max(3, width * 0.22)) : 0
        content
            .background {
                if selected {
                    shape
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.92))
                        .shadow(color: .black.opacity(0.12), radius: 2.5, x: 0, y: 1)
                        .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                } else {
                    shape.fill(hovering ? Color.primary.opacity(0.07) : Color.clear)
                }
            }
            .overlay(alignment: .bottom) {
                if selected {
                    Capsule()
                        .fill(accent)
                        .frame(height: 2)
                        .padding(.horizontal, indicatorInset)
                        .padding(.bottom, 1)
                }
            }
            .overlay(alignment: .trailing) {
                HStack(spacing: 2) {
                    if soundOn {
                        Button(action: mute) {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                                .frame(width: 18, height: 18)
                                .contentShape(Circle())
                        }
                        .buttonStyle(StudioChromeIconStyle(shape: .circle))
                        .help("Mute this tab")
                    }
                    if let onClose {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: compact ? 8.5 : 9, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Circle())
                        }
                        .buttonStyle(StudioChromeIconStyle(shape: .circle))
                        .help("Close tab (⌘W)")
                        // Kept in the layout while hidden so the title never jumps on hover.
                        .opacity(hovering || selected ? 1 : 0)
                        .allowsHitTesting(hovering || selected)
                    }
                }
                .padding(.trailing, compact ? 4 : 6)
            }
            .onHover { hovering = $0 }
    }
}

/// Small icon button with a soft hover tint (circle or rounded square).
private struct StudioChromeIconStyle: ButtonStyle {
    enum Shape { case circle, rounded }
    var shape: Shape = .rounded
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        StudioChromeIconBody(label: configuration.label, pressed: configuration.isPressed,
                             shape: shape, active: active)
    }
}

/// Hover state must live in a real view (a `ButtonStyle` cannot hold `@State`).
private struct StudioChromeIconBody<Label: View>: View {
    let label: Label
    let pressed: Bool
    let shape: StudioChromeIconStyle.Shape
    let active: Bool
    @State private var hovering = false

    var body: some View {
        let fill: Color = active
            ? Color.accentColor.opacity(0.18)
            : (pressed ? Color.primary.opacity(0.14) : (hovering ? Color.primary.opacity(0.08) : .clear))
        label
            .foregroundStyle(active ? Color.accentColor : Color.primary)
            .background {
                switch shape {
                case .circle: Circle().fill(fill)
                case .rounded: RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill)
                }
            }
            .onHover { hovering = $0 }
    }
}

// MARK: - Now Playing

/// Compact control for whatever is playing in an already-open YouTube or browser tab that is NOT
/// on screen. Hidden whenever that tab is visible (main pane or either side of Split View): the
/// page's own player is right there, so a second control would only repeat it.
/// Reads existing state only: no polling, no extra views, no timers.
struct StudioNowPlayingPill: View {
    @Environment(AppModel.self) private var model

    /// The media to show a pill for, or nil when there is none or its tab is already visible.
    @MainActor
    static func visibleMedia(model: AppModel) -> StudioMediaInfo? {
        let studio = StudioMode.shared
        guard studio.showNowPlaying,
              let media = StudioMediaController.activeMedia(currentFilter: model.filter),
              !studio.isVisibleOnScreen(media.filter) else { return nil }
        return media
    }

    var body: some View {
        if let media = Self.visibleMedia(model: model) {
            pill(media)
        }
    }

    private func pill(_ media: StudioMediaInfo) -> some View {
        let tint: Color = media.isPlaying ? Color(red: 0.98, green: 0.22, blue: 0.42) : .secondary
        return HStack(spacing: 0) {
            Button {
                model.filter = media.filter
                AppLog.write("studio: now playing → jumped to its tab")
            } label: {
                HStack(spacing: 5) {
                    StudioEqualizerBars(color: tint)
                    Text(media.title)
                        .font(studioChromeFont(11.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 112, alignment: .leading)
                        .snooped(9)
                }
                .padding(.leading, 6).padding(.trailing, 2)
                .frame(height: studioToolbarControl)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(media.subtitle): \(media.title) — click to open its tab, right-click to skip")

            pillButton(media.isPlaying ? "pause.fill" : "play.fill", help: media.isPlaying ? "Pause (⌥⌘P)" : "Play (⌥⌘P)") {
                media.toggle()
            }
            if StudioMode.shared.allowSplit {
                pillButton("rectangle.split.2x1", help: "Show it beside this tab (Split View)") {
                    StudioMode.shared.openSplit(media.filter, via: "now_playing")
                }
            }
        }
        .layoutPriority(0)
        .contextMenu {
            Button("Back 10 Seconds") { media.seekBack() }
            Button("Forward 10 Seconds") { media.seekForward() }
            Button("Mute") { media.mute() }
            Divider()
            Button("Open Its Tab") { model.filter = media.filter }
            if StudioMode.shared.allowSplit {
                Button("Show Beside This Tab") { StudioMode.shared.openSplit(media.filter, via: "now_playing") }
            }
        }
    }

    private func pillButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(studioChromeFont(11, weight: .semibold))
                .frame(width: 20, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(StudioChromeIconStyle(shape: .circle))
        .help(help)
    }
}

/// Three still bars. Deliberately not animated: a looping animation redraws every frame forever.
private struct StudioEqualizerBars: View {
    let color: Color
    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach([0.55, 1.0, 0.75], id: \.self) { h in
                RoundedRectangle(cornerRadius: 1)
                    .fill(color)
                    .frame(width: 2.5, height: 11 * h)
            }
        }
        .frame(width: 11, height: 11, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

// MARK: - Toolbar

// The toolbar is four separate groups (RootView puts each in its own `ToolbarItemGroup`), so macOS
// spaces and draws them as separate pieces instead of one crammed row:
//   1. Status     – background task (always), unread jump (⌘J) and Now Playing
//   2. Contextual – page/email actions that work on what is on screen right now
//   3. Navigate   – Split View, ⌘K, +
//   4. Utilities  – All inboxes, memory, separate window, settings (`MainToolbarButtons`)

/// Group 1: the background task pill (always), unread jump, and Now Playing.
/// Nothing here uses `fixedSize`: that drew the ⌘J pill out of its slot and over the window title.
struct StudioToolbarStatus: View {
    @Environment(AppModel.self) private var model

    /// Always true: the background task pill is always shown.
    @MainActor
    static func hasContent(model: AppModel) -> Bool { true }

    var body: some View {
        // The glass is drawn tight around this group. The filled pills used to be the full
        // height of that glass, so the blue one sat on the left edge. They are shorter than
        // the row, and the row keeps a margin, so the pill sits inside the glass.
        HStack(spacing: 6) {
            // Always here, left of the ⌘J pill: what the background task is doing (or did last).
            // The badge counts the tasks running now; hover it for a preview and Pause for each one.
            OutboxButton(height: studioToolbarPill, font: studioChromeFont(11.5, weight: .semibold))
            AgentCountBadge(height: studioToolbarPill, font: studioChromeFont(11.5, weight: .semibold))
            AgentTaskPill(height: studioToolbarPill, font: studioChromeFont(11.5, weight: .medium))
            if StudioMode.shared.showBlitz && model.unreadTotal > 0 {
                Button {
                    model.jumpToNextUnread()
                    UsageTelemetry.shared.noteAction("toolbar_action", detail: "blitz", extra: ["via": "toolbar"])
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill").font(studioChromeFont(10, weight: .bold))
                        Text("\(model.unreadTotal) · ⌘J")
                            .font(studioChromeFont(11.5, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: studioToolbarPill)
                    .background(Capsule().fill(Color.accentColor))
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .layoutPriority(2)
                .help("\(model.unreadTotal) unread — jump to the next unread chat (⌘J)")
            }
            StudioNowPlayingPill()
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(minHeight: studioToolbarControl)
    }
}

private let studioToolbarControl: CGFloat = 26
private let studioToolbarPill: CGFloat = 20

/// Group 2: actions for the page or email on screen. Chat actions (archive, Work/Personal) live in
/// the chat's own header, so they are not repeated here.
struct StudioToolbarContextual: View {
    @Environment(AppModel.self) private var model

    @MainActor
    static func hasContent(model: AppModel) -> Bool {
        model.canGoBackToMessages || model.canReloadCurrentPage || model.canSleepCurrentPage
            || (model.filter.isChatFilter && model.selectedChat?.kind == "mail_thread")
    }

    var body: some View {
        HStack(spacing: 2) {
            InstagramSaveButtons()
            if case .instagram(let id) = model.filter, InstagramProfiles.shared.isLive(id),
               InstagramProfiles.shared.profiles.first(where: { $0.id == id })?.isWeChat == true { BrowserDownloadsMenu() }
            if model.canGoBackToMessages {
                StudioToolButton(symbol: "tray", help: "Back to messages") { model.backToMessages() }
            }
            if model.canReloadCurrentPage {
                StudioToolButton(symbol: "arrow.clockwise", help: "Reload this page (⌘R)") { model.reloadCurrentPage() }
            }
            if model.canSleepCurrentPage {
                let asleep = model.currentPageIsAsleep
                StudioToolButton(symbol: asleep ? "sun.max" : "moon.zzz",
                                 help: asleep ? "Wake this page" : "Sleep (free this page's memory)") {
                    model.sleepWakeCurrentPage()
                }
            }
            // Only while a chat list is on screen, so it never acts on a hidden email.
            if model.filter.isChatFilter, model.selectedChat?.kind == "mail_thread" {
                StudioToolButton(symbol: "envelope.badge", help: "Mark as Unread (⌘⇧U)") { model.markSelectedChatUnread() }
            }
        }
    }
}

/// Save Video and, next to it, the same Downloads button browser pages have (they show their own).
private struct InstagramSaveButtons: View {
    @Environment(AppModel.self) private var model

    @MainActor
    static func hasContent(model: AppModel) -> Bool { InstagramSave.isShown(for: model.filter) }

    var body: some View {
        if Self.hasContent(model: model) {
            Button {
                InstagramSave.shared.save(from: model.filter)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.to.line").font(.system(size: 12, weight: .medium))
                    Text("Save Video").font(studioChromeFont(11.5, weight: .medium)).lineLimit(1).fixedSize()
                }
                .padding(.horizontal, 6)
                .frame(height: studioToolbarControl)
                .contentShape(Rectangle())
            }
            .buttonStyle(StudioChromeIconStyle(shape: .rounded))
            .help("Save the video on screen to Downloads")
            if case .instagram = model.filter { BrowserDownloadsMenu() }
        }
    }
}

/// Group 3: Split View, the ⌘K command bar, and +.
struct StudioToolbarNavigate: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let studio = StudioMode.shared
        HStack(spacing: 4) {
            if studio.allowSplit {
                splitButton(active: studio.splitFilter != nil)
            }
            Button {
                let opening = !model.paletteOpen
                model.paletteOpen.toggle()
                if opening { UsageTelemetry.shared.noteAction("toolbar_action", detail: "command_bar", extra: ["via": "toolbar"]) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").font(studioChromeFont(11, weight: .semibold))
                    Text("⌘K").font(studioChromeFont(11, weight: .medium)).lineLimit(1).fixedSize()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .frame(height: studioToolbarControl)
                .contentShape(Capsule())
            }
            .buttonStyle(StudioChromeIconStyle(shape: .rounded))
            .help("Jump to any chat, tab or setting (⌘K)")
            addMenu
        }
    }

    private func splitButton(active: Bool) -> some View {
        Menu {
            Button(active ? "Close Split View" : "Split with Best Match") { toggleSplit() }
            Divider()
            Section("Show beside this tab") {
                ForEach(StudioSplitTargets.options(model: model)) { option in
                    Button {
                        StudioMode.shared.openSplit(option.filter, via: "toolbar_menu")
                        UsageTelemetry.shared.noteAction("toolbar_action", detail: "split", extra: ["via": "toolbar_menu"])
                    } label: {
                        Label(option.title, systemImage: option.symbol)
                    }
                }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : Color.primary)
        } primaryAction: {
            toggleSplit()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 2)
        .frame(height: studioToolbarControl)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(active ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .help(active ? "Close Split View (⌘\\) — click the arrow to pick the other side"
                     : "Split View (⌘\\) — click the arrow to pick what goes beside this tab")
    }

    private func toggleSplit() {
        let wasOpen = StudioMode.shared.splitFilter != nil
        StudioMode.shared.toggleSmartSplit(primary: model.filter, via: "toolbar")
        UsageTelemetry.shared.noteAction("toolbar_action", detail: "split",
                                         extra: ["via": "toolbar", "result": wasOpen ? "close" : "open"])
    }

    private var addMenu: some View {
        Menu {
            Button("New Browser Tab (⌘T)") { model.newBrowserTab() }
            Divider()
            Button("Add Instagram Account") {
                model.addWebAccount(site: "instagram")
            }
            Button("Add Fansly Account") {
                model.addWebAccount(site: "fansly")
            }
            Button("Add WeChat Account") {
                model.addWebAccount(site: "wechat")
            }
            Button("Open Stream") { model.filter = .stream }
            Divider()
            Button("Add Account…") { SettingsWindow.show() }
        } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: studioToolbarControl)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add an account or a page")
    }
}

/// Group 4: All inboxes, shrink video, memory, separate window, settings.
struct StudioToolbarUtilities: View {
    @Environment(AppModel.self) private var model
    @State private var showMemory = false
    let popOut: (InboxFilter) -> Void

    var body: some View {
        HStack(spacing: 2) {
            if model.filter != .mail {
                StudioToolButton(symbol: "envelope", help: "All inboxes") { model.filter = .mail }
            }
            StudioToolButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Shrink a video (and flip it)") {
                ShrinkWindow.show()
                UsageTelemetry.shared.noteAction("toolbar_action", detail: "shrink", extra: ["via": "toolbar"])
            }
            StudioToolButton(symbol: "wand.and.stars", help: "Clean a photo (remove hidden data and pixel marks)") {
                CleanWindow.show()
                UsageTelemetry.shared.noteAction("toolbar_action", detail: "clean", extra: ["via": "toolbar"])
            }
            StudioToolButton(symbol: "sparkles.rectangle.stack", help: "Image Studio (make or edit a picture)") {
                ImageStudioWindow.show()
                UsageTelemetry.shared.noteAction("toolbar_action", detail: "image_studio", extra: ["via": "toolbar"])
            }
            StudioToolButton(symbol: "memorychip", help: "See how much memory each tab is using") {
                showMemory.toggle()
                if showMemory { UsageTelemetry.shared.noteAction("toolbar_action", detail: "memory_open", extra: ["via": "toolbar"]) }
            }
            .popover(isPresented: $showMemory, arrowEdge: .bottom) {
                MemoryPanel().frame(width: 430, height: 540)
            }
            StudioToolButton(symbol: "rectangle.on.rectangle", help: "Open this tab in its own window") {
                popOut(model.filter)
            }
            // A tab dragged here (from the top bar or the sidebar) opens in its own window.
            .background(TabArea(kind: .ownWindow))
            StudioToolButton(symbol: "gearshape", help: "Settings") { SettingsWindow.show() }
            StudioRestartButton()
        }
    }
}

/// Restarts Frequency at once, into the new version when one is ready (then it is tinted). Never builds.
private struct StudioRestartButton: View {
    @State private var update = AppUpdate.shared

    var body: some View {
        StudioToolButton(symbol: "arrow.triangle.2.circlepath",
                         help: update.ready.map { "Restart into the new version (\($0.version))" } ?? "Restart Frequency") {
            update.restartNow()
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(update.ready != nil ? Color.accentColor.opacity(0.22) : Color.clear)
        )
    }
}

private struct StudioToolButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: studioToolbarControl)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioChromeIconStyle(shape: .rounded))
        .help(help)
    }
}

// MARK: - Split View

/// Everything that can go on the other side of Split View, never including the tab you are on.
@MainActor
enum StudioSplitTargets {
    struct Option: Identifiable {
        let id: String
        let filter: InboxFilter
        let title: String
        let symbol: String
    }

    static func options(model: AppModel) -> [Option] {
        var out: [Option] = []
        var seen = Set<String>()
        func add(_ filter: InboxFilter, _ title: String, _ symbol: String) {
            guard filter != model.filter else { return }
            let key = StudioMode.filterKey(filter)
            guard seen.insert(key).inserted else { return }
            out.append(Option(id: key, filter: filter, title: title, symbol: symbol))
        }
        add(.all, "All Chats", "tray.full")
        add(.mail, "Mail", "envelope")
        add(.work, "Work", "briefcase")
        for tab in model.allTabs {
            add(tab.filter, tab.title, symbol(for: tab.filter, network: tab.network))
        }
        return out
    }

    static func title(for filter: InboxFilter, model: AppModel) -> String {
        if let tab = model.allTabs.first(where: { $0.filter == filter }) { return tab.title }
        switch filter {
        case .all: return "All Chats"
        case .work: return "Work"
        case .personal: return "Personal"
        case .archive: return "Archive"
        case .lowPriority: return "Low Priority"
        case .mail: return "Mail"
        case .mailbox: return "Mail"
        case .account(let id):
            return model.accounts.first { $0.id == id }?.remoteID ?? "Inbox"
        case .network(let n): return Networks.name(n)
        case .youtube: return "YouTube"
        case .stream: return "Stream"
        case .history: return "History"
        case .imageStudio: return "Image Studio"
        case .webPage: return "Page"
        case .instagram: return "Profile"
        }
    }

    static func symbol(for filter: InboxFilter, network: String) -> String {
        switch filter {
        case .all: return "tray.full"
        case .work: return "briefcase"
        case .personal: return "person"
        case .archive: return "archivebox"
        case .lowPriority: return "arrow.down.circle"
        case .mail, .mailbox, .account: return "envelope"
        case .webPage: return network == "youtube" ? "play.rectangle" : "globe"
        case .youtube: return "play.rectangle"
        case .stream: return "film.stack"
        case .history: return "clock"
        case .imageStudio: return "sparkles.rectangle.stack"
        case .instagram: return network == "wechat" ? Networks.symbol(network) : "camera"
        case .network(let n): return Networks.symbol(n)
        }
    }
}

/// Two panes side by side. The primary side is the tab you are on; the secondary side is a
/// different tab (web pages, YouTube…) or a self-contained chat reader.
/// Room is made, never squeezed: the mail sidebar folds away while Split is open (RootView), the
/// primary chat list becomes a 64-pt avatar rail, and each side's minimum width matches what it
/// holds, so nothing is clipped.
struct StudioSplitWorkspace: View {
    @Environment(AppModel.self) private var model
    let secondary: InboxFilter
    /// The split-side chat reader starts with just the conversation (its list is one click away),
    /// so a freshly opened, narrow split side never clips.
    @State private var showList = false

    /// Rail (64) + divider + chat detail (320). Expanded list (250) + chat detail (340).
    private var primaryMinWidth: CGFloat {
        guard !model.filter.isFullPane else { return 380 }
        return StudioMode.shared.splitPrimaryListExpanded ? 595 : 385
    }

    private var primaryIdealWidth: CGFloat {
        guard !model.filter.isFullPane else { return 680 }
        return StudioMode.shared.splitPrimaryListExpanded ? 760 : 740
    }

    /// The split-side chat reader with its list showing needs list (205) + detail (280).
    private var secondaryMinWidth: CGFloat {
        (!secondary.isFullPane && showList) ? 486 : 340
    }

    var body: some View {
        let studio = StudioMode.shared
        if secondary == model.filter || !isAlive(secondary) {
            // Never mount the same page twice, and never show a tab that was closed.
            PaneHost(filter: model.filter, showChatList: true)
                .onAppear { dropStaleSplit() }
        } else {
            HSplitView {
                PaneHost(filter: model.filter, showChatList: true,
                         inSplit: true,
                         primaryListExpanded: studio.splitPrimaryListExpanded,
                         onTogglePrimaryList: {
                             studio.splitPrimaryListExpanded.toggle()
                             AppLog.write("studio: split chat list \(studio.splitPrimaryListExpanded ? "expanded" : "folded to the avatar rail")")
                         })
                    .frame(minWidth: primaryMinWidth, idealWidth: primaryIdealWidth, maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 0) {
                    header
                    Divider()
                    Group {
                        if secondary.isFullPane {
                            PaneHost(filter: secondary, showChatList: false)
                        } else {
                            SplitChatPane(filter: secondary, showList: showList)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(minWidth: secondaryMinWidth,
                       idealWidth: secondary.isFullPane ? (studio.splitPrimaryListExpanded ? 640 : 680) : 480,
                       maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func dropStaleSplit() {
        // Ask for the side as it is now: during a swap this view can still hold the old one, and
        // judging by that closed Split View right after the arrows were clicked.
        guard let current = StudioMode.shared.splitFilter,
              current == model.filter || !isAlive(current) else { return }
        AppLog.write("studio: split side was unavailable, leaving split view")
        StudioMode.shared.closeSplit()
    }

    private func isAlive(_ filter: InboxFilter) -> Bool {
        switch filter {
        case .webPage(let id): return BrowserModel.shared.tabs.contains { $0.id == id }
        case .youtube: return model.youtubeTabOpen
        case .history: return model.historyTabOpen
        case .imageStudio: return model.imageStudioTabOpen
        case .instagram(let id): return InstagramProfiles.shared.profiles.contains { $0.id == id }
        default: return true
        }
    }

    private var header: some View {
        let tab = model.allTabs.first { $0.filter == secondary }
        return HStack(spacing: 8) {
            if !secondary.isFullPane {
                Button { showList.toggle() } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioChromeIconStyle(shape: .rounded, active: showList))
                .help(showList ? "Hide the chat list" : "Show the chat list")
            }
            Menu {
                ForEach(StudioSplitTargets.options(model: model)) { option in
                    Button {
                        StudioMode.shared.openSplit(option.filter, via: "split_header")
                    } label: {
                        Label(option.title, systemImage: option.symbol)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if let tab {
                        TabIcon(tab: tab, size: 14)
                    } else {
                        Image(systemName: StudioSplitTargets.symbol(for: secondary, network: ""))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(StudioSplitTargets.title(for: secondary, model: model))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .snooped(9)
            .help("Choose what shows on this side")
            Spacer(minLength: 4)
            Button { StudioMode.shared.swapSplitSides() } label: {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioChromeIconStyle(shape: .rounded))
            .help("Swap sides")
            Button { StudioMode.shared.closeSplit() } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioChromeIconStyle(shape: .rounded))
            .help("Close Split View (⌘\\)")
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(.bar)
    }
}

/// The primary side's chat list while Split View is open: a 64-pt column of avatars, so the chat
/// itself keeps its room. Same chats and filter as the full list; one click expands it.
struct StudioSplitChatRail: View {
    @Environment(AppModel.self) private var model
    let onExpand: () -> Void
    @State private var unreadOnly = false

    private var railChats: [ChatRow] {
        let studio = StudioMode.shared
        let drafts = AIDrafts.shared.drafts
        let useFilter = studio.showBlitz && studio.chatFilter != .all
        guard useFilter || unreadOnly else { return model.chats }
        return model.chats.filter { chat in
            if unreadOnly && !chat.isUnread { return false }
            guard useFilter else { return true }
            return ChatListFilter.matches(filter: studio.chatFilter,
                                          isUnread: chat.isUnread,
                                          hasAIDraft: drafts[chat.id] != nil,
                                          lastFromMe: chat.lastFromMe,
                                          pinned: chat.pinned)
        }
    }

    var body: some View {
        let chats = railChats
        let unreadCount = model.chats.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Button(action: onExpand) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 36, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioChromeIconStyle(shape: .rounded))
                .help("Show the full chat list")
                unreadPill(count: unreadCount)
            }
            .padding(.vertical, 8)
            Divider().padding(.horizontal, 10)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(chats) { chat in
                        if chat.id == chats.last?.id && model.chats.count >= model.chatLimit {
                            Color.clear.frame(height: 1).onAppear { model.chatLimit += 200 }
                        }
                        StudioSplitRailRow(chat: chat,
                                           selected: model.selectedChatID == chat.id,
                                           hasDraft: AIDrafts.shared.drafts[chat.id] != nil) {
                            model.selectedChatID = chat.id
                        }
                    }
                }
                .padding(.vertical, 8)
            }
            .overlay {
                if chats.isEmpty {
                    Text(unreadOnly ? "No unread" : "No chats")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(4)
                }
            }
        }
        .frame(width: 64)
        .frame(maxHeight: .infinity)
        .background(.background.opacity(0.4))
    }

    private func unreadPill(count: Int) -> some View {
        Button {
            unreadOnly.toggle()
            AppLog.write("studio: split rail unread-only \(unreadOnly ? "on" : "off")")
        } label: {
            HStack(spacing: 3) {
                Circle()
                    .fill(count > 0 ? Color.accentColor : Color.secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text(count > 99 ? "99+" : "\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(unreadOnly ? Color.white : Color.primary)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Capsule().fill(unreadOnly ? Color.accentColor : Color.primary.opacity(0.07)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(unreadOnly ? "Showing unread chats only — click to show all"
                         : "\(count) unread — click to show unread chats only")
    }
}

/// One avatar in the split rail. Hover state lives here so moving the pointer never redraws the rail.
private struct StudioSplitRailRow: View {
    let chat: ChatRow
    let selected: Bool
    let hasDraft: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let unread = chat.unread > 0 ? Int(chat.unread) : (chat.markedUnread ? 1 : 0)
        let name = chat.title.isEmpty ? Networks.name(chat.network) : chat.title
        Button(action: action) {
            Avatar(title: name, network: chat.network, size: 38, imagePath: chat.avatarPath)
                .task(id: chat.id) { if chat.avatarPath == nil { AppModel.shared.requestAvatar(chat.id) } }
                .padding(3)
                .overlay(
                    Circle().strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 2)
                )
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)")
                            .font(.system(size: 9, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 4)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Capsule().fill(chat.isMuted ? Color.secondary : Color.accentColor))
                            .overlay(Capsule().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 3, y: -2)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if hasDraft {
                        Circle()
                            .fill(Color.purple)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .help("AI reply ready")
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.14)
                                       : (hovering ? Color.primary.opacity(0.08) : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .snooped(9)
        .help("\(name)\(chat.lastPreview.isEmpty ? "" : " — \(chat.lastPreview)")")
        .contextMenu { ChatContextMenu(chat: chat) }
    }
}

/// A small chat/mail reader for the split side. It keeps its own selection and messages, so it
/// never changes the chat open on the main side.
struct SplitChatPane: View {
    @Environment(AppModel.self) private var model
    let filter: InboxFilter
    var showList = true
    @State private var chats: [ChatRow] = []
    @State private var selectedChatID: Int64?
    @State private var messages: [MessageRow] = []
    @State private var loaded = false
    @State private var reloadTask: Task<Void, Never>?
    @State private var chatsGen = 0
    @State private var messagesGen = 0

    private var selectedChat: ChatRow? {
        guard let id = selectedChatID else { return nil }
        return chats.first { $0.id == id }
    }

    var body: some View {
        HStack(spacing: 0) {
            if showList {
                list
                    .frame(width: 205)
                Divider()
            }
            detail
                .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { loadChats(reloadSelectedMessages: true) }
        .onDisappear { reloadTask?.cancel(); reloadTask = nil }
        .onChange(of: filter) { _, _ in
            reloadTask?.cancel()
            selectedChatID = nil
            messages = []
            loadChats(reloadSelectedMessages: false)
        }
        .onChange(of: model.chatsRevision) { _, _ in
            reloadTask?.cancel()
            reloadTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                loadChats(reloadSelectedMessages: false)
            }
        }
        .onChange(of: selectedChatID) { _, _ in loadMessages() }
    }

    @ViewBuilder private var detail: some View {
        if let chat = selectedChat {
            if chat.kind == "mail_thread" {
                MailThreadView(chat: chat, overrideMessages: messages).id(chat.id)
            } else {
                ConversationView(chat: chat, overrideMessages: messages, isSecondarySplit: true).id(chat.id)
            }
        } else if model.db == nil {
            message("Chats haven't loaded yet. They will appear here as soon as Frequency finishes starting.")
        } else if loaded && chats.isEmpty {
            message("There are no chats in \(StudioSplitTargets.title(for: filter, model: model)) yet.")
        } else {
            message("Pick a chat on the left.")
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(chats) { chat in
                    SplitChatRow(chat: chat, selected: chat.id == selectedChatID) {
                        selectedChatID = chat.id
                    }
                }
            }
            .padding(6)
        }
        .background(.background.opacity(0.4))
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadChats(reloadSelectedMessages: Bool) {
        guard let db = model.db else {
            if !loaded { AppLog.write("studio: split chat side has no database yet") }
            loaded = true
            if !chats.isEmpty { chats = [] }
            return
        }
        chatsGen &+= 1
        let gen = chatsGen
        let currentFilter = filter
        let previousSelected = selectedChatID.flatMap { id in chats.first(where: { $0.id == id }) }
        Task { @MainActor in
            let next = await db.read { $0.chats(filter: currentFilter, limit: 120) }
            guard chatsGen == gen else { return }
            if next != chats { chats = next }
            loaded = true
            if let sid = selectedChatID {
                guard let updatedSelected = next.first(where: { $0.id == sid }) else {
                    selectedChatID = nil
                    messages = []
                    return
                }
                if reloadSelectedMessages || messages.isEmpty || previousSelected != updatedSelected {
                    loadMessages()
                }
            }
        }
    }

    private func loadMessages() {
        messagesGen &+= 1
        let gen = messagesGen
        guard let db = model.db, let sid = selectedChatID else {
            if !messages.isEmpty { messages = [] }
            return
        }
        Task { @MainActor in
            let next = await db.read { $0.messages(chatID: sid, limit: 120) }
            guard messagesGen == gen, selectedChatID == sid else { return }
            if next != messages { messages = next }
        }
    }
}

private struct SplitChatRow: View {
    let chat: ChatRow
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                NetworkBadge(network: chat.network, size: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(chat.title.isEmpty ? Networks.name(chat.network) : chat.title)
                        .font(.app(12, weight: chat.isUnread ? .semibold : .regular))
                        .lineLimit(1)
                    if !chat.lastPreview.isEmpty {
                        Text(chat.lastPreview)
                            .font(.app(11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if chat.isUnread {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .snooped(9)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.16) : (hovering ? Color.primary.opacity(0.05) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.28) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
