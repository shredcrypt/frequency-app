import SwiftUI

/// Mission Control empty state shown when no chat is selected and Studio Mode's Mission Control is active.
struct StudioEmptyStateView: View {
    @Environment(AppModel.self) private var model

    init() {}

    var body: some View {
        let studio = StudioMode.shared
        let summary = model.allUnreadSummary()
        let hasUnread = model.unreadTotal > 0 || !summary.isEmpty

        VStack(spacing: 0) {
            Spacer(minLength: 20)

            VStack(spacing: 18) {
                headerView(studio: studio)

                unreadPulseCard(summary: summary, hasUnread: hasUnread)

                if studio.showMomentum {
                    momentumPill(count: studio.repliesToday)
                }

                if let a = model.accounts.first(where: { $0.state == "needs_login" || $0.state == "error" }),
                   !model.tabBarShowsProblem(for: a.network) {
                    AccountProblemView(account: a)
                }
            }
            .frame(maxWidth: 460)
            .padding(.horizontal, 24)

            Spacer(minLength: 20)

            shortcutStrip
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func headerView(studio: StudioMode) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                StudioStatusPill(
                    text: "Studio",
                    color: Color(red: 0.56, green: 0.32, blue: 0.96),
                    symbol: "wand.and.stars"
                )
                if model.workMode {
                    StudioStatusPill(text: "Work Mode", color: .blue, symbol: "briefcase.fill")
                }
            }
            Text(StudioMomentumLogic.greeting(for: Date()))
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.primary)
        }
    }

    private func unreadPulseCard(
        summary: [(key: String, label: String, network: String, count: Int, filter: InboxFilter)],
        hasUnread: Bool
    ) -> some View {
        StudioCard(padding: 18, cornerRadius: 14) {
            VStack(spacing: 14) {
                if hasUnread {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 7, height: 7)
                        Text("Live Unread Pulse")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        let total = max(model.unreadTotal, summary.reduce(0) { $0 + $1.count })
                        Text("\(total) unread")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                    }

                    if !summary.isEmpty {
                        StudioFlowLayout(spacing: 7) {
                            ForEach(summary, id: \.key) { item in
                                let tint = Networks.color(item.network)
                                Button {
                                    model.filter = item.filter
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(tint)
                                            .frame(width: 7, height: 7)
                                        Text("\(item.label) · \(item.count)")
                                            .font(.system(size: 12, weight: .medium))
                                            .monospacedDigit()
                                    }
                                }
                                .buttonStyle(StudioHoverPillStyle(active: model.filter == item.filter, tint: tint))
                                .snooped(9)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button {
                        model.jumpToNextUnread()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text("Jump to Next Unread")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer(minLength: 4)
                            Text("⌘J")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(
                            LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.84)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(.white.opacity(0.20), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.green)
                        Text("All caught up")
                            .font(.system(size: 16, weight: .semibold))
                        Text(model.workMode
                             ? "No unread work messages right now."
                             : "Select a conversation or press ⌘K to jump anywhere.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func momentumPill(count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "paperplane.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Replies sent today: \(count)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
    }

    private var shortcutStrip: some View {
        // Beside an open page the column is narrow: show fewer shortcuts there, never broken words.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                shortcutItem("⌘J", "Next Unread")
                shortcutItem("⌘\\", "Split View")
                shortcutItem("⌘K", "Command Bar")
                shortcutItem("⌘E", "Archive")
            }
            HStack(spacing: 16) {
                shortcutItem("⌘J", "Next Unread")
                shortcutItem("⌘K", "Command Bar")
            }
            Color.clear.frame(width: 0, height: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private func shortcutItem(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
            Text(label)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// Compact horizontal scrollable filter pills above the chat list in Studio Mode.
struct StudioChatFilterBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let studio = StudioMode.shared
        let aiDrafts = AIDrafts.shared.drafts
        let unreadCount = model.chats.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
        let aiReadyCount = model.chats.reduce(0) { $0 + (aiDrafts[$1.id] != nil ? 1 : 0) }

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(ChatListFilter.allCases) { item in
                    let isSelected = studio.chatFilter == item
                    let badge = badgeCount(for: item, unreadCount: unreadCount, aiReadyCount: aiReadyCount)
                    Button {
                        studio.chatFilter = item
                        UsageTelemetry.shared.noteAction("filter_select", detail: item.rawValue)
                    } label: {
                        HStack(spacing: 3.5) {
                            Text(item.shortTitle)
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                            if let badge, badge > 0 {
                                Text("\(badge)")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 0.5)
                                    .background(
                                        isSelected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.08),
                                        in: Capsule()
                                    )
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                lineWidth: 0.75
                            )
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 7)
        }
    }

    private func badgeCount(for filter: ChatListFilter, unreadCount: Int, aiReadyCount: Int) -> Int? {
        switch filter {
        case .unread: return unreadCount
        case .aiReady: return aiReadyCount
        default: return nil
        }
    }
}

/// Quick-insert snippet capsule strip above the composer when toggled or triggered by `/`.
struct StudioSnippetsBar: View {
    let query: String
    let onInsert: (String) -> Void

    @State private var showAdd = false
    @State private var newSnippet = ""

    var body: some View {
        let studio = StudioMode.shared
        let items = StudioSnippetLogic.matching(query: query, in: studio.snippets)

        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    if items.isEmpty {
                        Text(query.isEmpty ? "No snippets yet" : "No snippets matching \"/\(query)\"")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(items, id: \.self) { snippet in
                            Button {
                                onInsert(snippet)
                            } label: {
                                Text(snippet)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .buttonStyle(StudioHoverPillStyle(active: false, tint: .accentColor))
                            .contextMenu {
                                Button("Remove Snippet", role: .destructive) {
                                    studio.removeSnippet(snippet)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 1)
            }

            Button {
                newSnippet = ""
                showAdd = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .help("Add quick snippet")
            .popover(isPresented: $showAdd, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("New Quick Snippet")
                        .font(.system(size: 12.5, weight: .semibold))
                    TextField("e.g. On my way!", text: $newSnippet)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .onSubmit { saveNewSnippet() }
                    HStack {
                        Spacer()
                        Button("Cancel") { showAdd = false }
                            .controlSize(.small)
                        Button("Add") { saveNewSnippet() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(newSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(12)
            }
        }
        .padding(.horizontal, 10)
    }

    private func saveNewSnippet() {
        let trimmed = newSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        StudioMode.shared.addSnippet(trimmed)
        newSnippet = ""
        showAdd = false
    }
}

/// Lightweight macOS 14-compatible wrapping flow layout for unread network pills.
private struct StudioFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
