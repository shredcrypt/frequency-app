import AppKit
import SwiftUI

/// Studio Mode start page for a blank browser tab ("Mission Control").
/// Reads only state that is already in memory (unread count, bookmarks, history, open media):
/// no disk reads, no network, no timers. It is built when a blank tab is shown and freed with it.
struct StudioHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var favorites = BrowserFavorites.shared
    @State private var history = BrowserHistory.shared
    @State private var studio = StudioMode.shared

    let onOpen: (String) -> Void
    let onOpenNewTab: (String) -> Void
    /// A bookmark was picked; true means in a new tab.
    let onPick: (Favorite, Bool) -> Void

    private let recentColumns = [GridItem(.adaptive(minimum: 220, maximum: 360), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                launchers
                bookmarksSection
                recentSection
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 36)
            .frame(maxWidth: 840, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(StudioMomentumLogic.greeting(for: Date()))
                .font(.system(size: 26, weight: .bold, design: .rounded))
            HStack(spacing: 8) {
                unreadPill
                if studio.showMomentum {
                    StudioStatusPill(text: "Replies today: \(studio.repliesToday)", color: .green, symbol: "checkmark.bubble")
                }
                if let media = StudioMediaController.activeMedia(currentFilter: model.filter) {
                    nowPlayingPill(media)
                }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder private var unreadPill: some View {
        if model.unreadTotal > 0 {
            Button {
                model.jumpToNextUnread()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("\(model.unreadTotal) unread · Jump ⌘J")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.accentColor, in: Capsule())
                .shadow(color: Color.accentColor.opacity(0.35), radius: 5, y: 1)
            }
            .buttonStyle(.plain)
            .help("Open the next chat waiting for you")
        } else {
            StudioStatusPill(text: "Inbox calm", color: .secondary, symbol: "checkmark.circle")
        }
    }

    private func nowPlayingPill(_ media: StudioMediaInfo) -> some View {
        HStack(spacing: 6) {
            Button { media.toggle() } label: {
                Image(systemName: media.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help(media.isPlaying ? "Pause" : "Play")
            Button {
                model.filter = media.filter
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: media.isYouTube ? "play.rectangle.fill" : "waveform")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(media.isYouTube ? Color.red : Color.accentColor)
                    Text(media.title)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .help("Go to \(media.subtitle)")
        }
        .padding(.leading, 3)
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
    }

    // MARK: quick launchers

    private var launchers: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if hasNetwork("signal") {
                    launcher("Signal", symbol: Networks.symbol("signal"), tint: Networks.color("signal")) {
                        model.filter = .network("signal")
                    }
                }
                if hasNetwork("whatsapp") {
                    launcher("WhatsApp", symbol: Networks.symbol("whatsapp"), tint: Networks.color("whatsapp")) {
                        model.filter = .network("whatsapp")
                    }
                }
                launcher("All Mail", symbol: "tray.2.fill", tint: .blue) { model.filter = .mail }
                launcher("YouTube", symbol: "play.rectangle.fill", tint: .red) { model.filter = .youtube }
                launcher("Fanvue Scheduler", symbol: "calendar.badge.plus", tint: .green) { FanvueSchedulerWindow.show() }
                launcher("Shrink Video", symbol: "arrow.down.right.and.arrow.up.left", tint: .orange) { ShrinkWindow.show() }
                launcher("Clean Photo", symbol: "wand.and.stars", tint: .teal) { CleanWindow.show() }
                launcher("Image Studio", symbol: "sparkles.rectangle.stack", tint: .indigo) { ImageStudioWindow.show() }
                if studio.allowSplit {
                    launcher(studio.splitFilter == nil ? "Split View ⌘\\" : "Close Split ⌘\\",
                             symbol: "rectangle.split.2x1", tint: .purple) {
                        studio.toggleSmartSplit(primary: model.filter)
                    }
                }
            }
        }
    }

    private func hasNetwork(_ network: String) -> Bool {
        model.accounts.contains { $0.enabled && $0.network == network }
    }

    private func launcher(_ title: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
        }
        .buttonStyle(StudioHoverPillStyle())
    }

    // MARK: bookmarks

    @ViewBuilder private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Bookmarks", symbol: "star.fill")
            if favorites.items.isEmpty {
                Text("No bookmarks yet. Click the star in the address bar to add this page here.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                BookmarkSectionsView(onPick: onPick)
            }
        }
    }

    // MARK: jump back in

    /// The six most recent distinct pages. `items` is already newest first and de-duplicated.
    private var recentPages: [HistoryItem] {
        var seen = Set<String>()
        var out: [HistoryItem] = []
        for item in history.items {
            let key = BrowserFavorites.canonical(item.url)
            guard seen.insert(key).inserted else { continue }
            out.append(item)
            if out.count == 6 { break }
        }
        return out
    }

    @ViewBuilder private var recentSection: some View {
        let pages = recentPages
        if !pages.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Jump Back In", symbol: "clock.arrow.circlepath")
                LazyVGrid(columns: recentColumns, alignment: .leading, spacing: 12) {
                    ForEach(pages) { item in
                        StudioRecentCard(
                            item: item,
                            onOpen: { onOpen(item.url) },
                            onOpenNewTab: { onOpenNewTab(item.url) }
                        )
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

/// A recently visited page: icon, title and site, on a translucent card.
private struct StudioRecentCard: View {
    let item: HistoryItem
    let onOpen: () -> Void
    let onOpenNewTab: () -> Void
    @State private var hovering = false

    private var host: String {
        BrowserModel.faviconHost(for: item.url) ?? BrowserFavorites.host(of: item.url)
    }

    private var displayHost: String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var body: some View {
        Button {
            if NSEvent.modifierFlags.contains(.command) { onOpenNewTab() } else { onOpen() }
        } label: {
            HStack(spacing: 10) {
                FaviconBadge(host: host, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title.isEmpty ? displayHost : item.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(displayHost)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.regularMaterial)
            )
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.06 : 0.0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hovering ? 0.16 : 0.07), lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(item.url)\n⌘-click opens a new tab")
        .contextMenu {
            Button("Open") { onOpen() }
            Button("Open in New Tab") { onOpenNewTab() }
        }
    }
}

/// Coloured first-letter square used until a site's own icon arrives.
struct StudioMonogram: View {
    let text: String
    let host: String
    var size: CGFloat = 34

    private var letter: String {
        let base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = base.isEmpty ? host : base
        let first = String(source.prefix(1)).uppercased()
        return first.isEmpty ? "★" : first
    }

    private var color: Color {
        let hash = host.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return Color(hue: Double(hash % 360) / 360.0, saturation: 0.45, brightness: 0.58)
    }

    var body: some View {
        Text(letter)
            .font(.system(size: size * 0.62, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [color.opacity(0.85), color], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            )
    }
}
