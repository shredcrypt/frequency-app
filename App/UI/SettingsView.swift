import UserNotifications
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("settings.tab") private var tab = "Accounts"
    @AppStorage("lock.enabled") private var lockEnabled = false
    @State private var studio = StudioMode.shared
    @State private var flow = FlowMode.shared
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 236)
                .background(.ultraThinMaterial)
                .overlay(alignment: .trailing) {
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)
                }

            // Only the open tab exists; the others aren't built until you click them.
            Group {
                if searching {
                    SettingsSearchResults(query: query) { open($0) }
                } else {
                    switch tab {
                    case "Studio Mode": StudioModeSettings()
                    case "Mail": MailSettings()
                    case "Chat": ChatSettings()
                    case "Layout": LayoutSettings()
                    case "Browser": BrowserSettings()
                    case "Notifications": NotificationSettings()
                    case "AI": AISettings()
                    case "AI on Websites": AgentSettings()
                    case "Fanvue": FanvueSettings()
                    case "iPhone": PhoneSettings()
                    case "Safety": SafetySettings()
                    case "Privacy": PrivacySettings()
                    default: AccountsSettings()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 820, minHeight: 580)
        .background {
            Button("") { searchFocused = true }.keyboardShortcut("f").opacity(0).allowsHitTesting(false)
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            searchBox
                .padding(.horizontal, 12)
                .padding(.top, 36)
                .padding(.bottom, 10)

            studioFeaturedButton
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(StudioSectionMeta.sidebarGroups, id: \.self) { group in
                        let items = SettingsSearch.sections.filter { StudioSectionMeta.info(for: $0).group == group }
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AppLanguageManager.shared.tr(group).uppercased())
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .tracking(0.6)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 3)

                                ForEach(items, id: \.self) { name in
                                    let meta = StudioSectionMeta.info(for: name)
                                    SettingsSidebarRow(
                                        meta: meta,
                                        selected: !searching && tab == name
                                    ) {
                                        query = ""
                                        tab = name
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }

            sidebarFooter
        }
    }

    private var studioFeaturedButton: some View {
        let meta = StudioSectionMeta.info(for: "Studio Mode")
        let selected = !searching && tab == "Studio Mode"
        return SettingsFeaturedRow(
            meta: meta,
            selected: selected
        ) {
            query = ""
            tab = "Studio Mode"
        }
    }

    private var sidebarFooter: some View {
        let connected = model.accounts.filter { $0.state == "connected" }.count
        return VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(connected > 0 ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6.5, height: 6.5)
                    Text("\(connected) connected")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                StudioStatusPill(
                    text: flow.on ? "Flow" : "Eco",
                    color: flow.on ? .blue : .secondary,
                    symbol: flow.on ? "bolt.fill" : "leaf.fill"
                )
                Image(systemName: lockEnabled ? "lock.fill" : "lock.open")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(lockEnabled ? Color.accentColor : Color.secondary.opacity(0.55))
                    .help(lockEnabled ? "Touch ID lock is on" : "Touch ID lock is off")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    private var searchBox: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Search settings", text: $query)
                .font(.system(size: 13))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onExitCommand { query = "" }
                .onSubmit { if let first = SettingsSearch.matches(query, translate: { AppLanguageManager.shared.tr($0) }).first { open(first) } }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    /// Opens the tab a search result lives on and scrolls to its group.
    private func open(_ e: SettingsEntry) {
        SettingsJump.target = e
        AppLog.write("settings: search opened \(e.place)")
        query = ""
        tab = e.section
    }
}

private struct SettingsFeaturedRow: View {
    let meta: StudioSectionDescriptor
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                StudioIconBadge(symbol: meta.symbol, gradient: meta.gradient, size: 26, cornerRadius: 6.5)
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppLanguageManager.shared.tr(meta.section))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("Modern workspace")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.18) : (hovering ? Color.primary.opacity(0.07) : Color.primary.opacity(0.04)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(AppLanguageManager.shared.tr("Studio Mode"))
    }
}

private struct SettingsSidebarRow: View {
    let meta: StudioSectionDescriptor
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                StudioIconBadge(symbol: meta.symbol, gradient: meta.gradient, size: 22, cornerRadius: 5.5)
                Text(AppLanguageManager.shared.tr(meta.section))
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.18) : (hovering ? Color.primary.opacity(0.06) : .clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(meta.section)
    }
}

/// Crisp, consistently styled text editor for Settings panes (independent of chat `uiScale`).
struct StudioTextEditor: View {
    @Binding var text: String
    var height: CGFloat = 95

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 12.5))
            .scrollContentBackground(.hidden)
            .padding(8)
            .frame(height: height)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )
    }
}

/// Settings → Studio Mode: overview, quick actions, feature toggles, telemetry, and quick snippets.
struct StudioModeSettings: View {
    @Environment(AppModel.self) private var model
    @State private var studio = StudioMode.shared
    @State private var telemetry = UsageTelemetry.shared
    @State private var summary: TelemetrySummary?

    var body: some View {
        @Bindable var studio = studio
        SettingsForm(section: "Studio Mode") {
            Section {
                StudioSectionHeader(section: "Studio Mode")
            }

            Section {
                StudioCard(padding: 14, cornerRadius: 12) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Studio Mode")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Frequency's always-on workspace for Signal, WhatsApp, Fanvue, background YouTube, split view, and fast inbox triage.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: 8) {
                            StudioStatusPill(text: "0 MB RAM overhead", color: .blue, symbol: "memorychip")
                            StudioStatusPill(text: "Split View · Blitz · Media Pill", color: .purple, symbol: "sparkles")
                        }
                    }
                }
            } header: { SettingsHeader(SettingsIndex.studioMode) }

            Section("Quick actions") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button {
                            studio.toggleSmartSplit(primary: model.filter)
                        } label: {
                            Label {
                                Text(verbatim: "Toggle Split View (⌘\\)")
                                    .font(.system(size: 12, weight: .medium))
                            } icon: {
                                Image(systemName: "rectangle.split.2x1")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(!studio.allowSplit)

                        Button {
                            model.jumpToNextUnread()
                        } label: {
                            Label("Jump to Next Unread (⌘J)", systemImage: "bolt.fill")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)

                        Button {
                            model.paletteOpen = true
                        } label: {
                            Label("Open Command Bar (⌘K)", systemImage: "magnifyingglass")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                SettingToggle(SettingsIndex.studioChrome, isOn: $studio.unifiedChrome)
                SettingToggle(SettingsIndex.studioNowPlaying, isOn: $studio.nowPlayingPill)
                SettingToggle(SettingsIndex.studioSplit, isOn: $studio.splitViewEnabled)
                SettingToggle(SettingsIndex.studioBlitz, isOn: $studio.unreadBlitz)
                SettingToggle(SettingsIndex.studioMission, isOn: $studio.missionControl)
                SettingToggle(SettingsIndex.studioPalette, isOn: $studio.universalPalette)
                SettingToggle(SettingsIndex.studioMomentum, isOn: $studio.replyMomentum)
            } header: {
                SettingsHeader(SettingsIndex.studioChrome)
            }

            Section {
                Toggle("Record local usage telemetry", isOn: Binding(
                    get: { telemetry.enabled },
                    set: { telemetry.enabled = $0 }
                ))
                if let summary {
                    LabeledContent("Events logged", value: "\(summary.totalEvents)")
                    if let rate = summary.aiAcceptanceRate {
                        LabeledContent("AI acceptance rate", value: "\(Int((rate * 100).rounded()))% (\(summary.aiAcceptedCount)/\(summary.aiOutcomeCount))")
                    } else {
                        LabeledContent("AI acceptance rate", value: "No AI outcomes yet")
                    }
                    if let ms = summary.medianAILatencyMs {
                        LabeledContent("Median AI speed", value: String(format: "%.1fs", Double(ms) / 1000.0))
                    } else {
                        LabeledContent("Median AI speed", value: "—")
                    }
                    LabeledContent("Log size", value: ByteCountFormatter.string(fromByteCount: summary.fileSizeBytes, countStyle: .file))
                } else {
                    Text("Loading local usage summary…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button("Reveal Log in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([UsageTelemetry.shared.fileURL])
                    }
                    .controlSize(.small)
                    Button("Clear Usage Log", role: .destructive) {
                        Task {
                            await UsageTelemetry.shared.clearAll()
                            summary = await UsageTelemetry.shared.loadSummary()
                        }
                    }
                    .controlSize(.small)
                    .disabled((summary?.totalEvents ?? 0) == 0 && (summary?.fileSizeBytes ?? 0) == 0)
                }
            } header: {
                SettingsHeader(SettingsIndex.studioTelemetry)
            } footer: {
                SettingHelp(SettingsIndex.studioTelemetry)
            }

            Section {
                StudioTextEditor(text: $studio.snippetsRaw, height: 95)
                HStack {
                    SettingHelp(SettingsIndex.studioSnippets)
                    Spacer(minLength: 12)
                    Button("Reset defaults") {
                        studio.snippetsRaw = StudioSnippetLogic.defaultRaw
                    }
                    .controlSize(.small)
                }
            } header: { SettingsHeader(SettingsIndex.studioSnippets) }
        }
        .task {
            summary = await UsageTelemetry.shared.loadSummary()
        }
    }
}

/// The setting picked in search, waiting for its tab to appear and scroll to it.
@MainActor enum SettingsJump {
    static var target: SettingsEntry?
}

/// Matching settings from every tab, each with the tab (and group) it's on. Click one to go there.
struct SettingsSearchResults: View {
    let query: String
    let open: (SettingsEntry) -> Void

    var body: some View {
        let lang = AppLanguageManager.shared
        let results = SettingsSearch.matches(query, translate: { lang.tr($0) })
        if results.isEmpty {
            Text(String(format: lang.tr("No settings match “%@”."), query.trimmingCharacters(in: .whitespacesAndNewlines)))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Form {
                Section {
                    ForEach(results) { e in
                        let meta = StudioSectionMeta.info(for: e.section)
                        let titleText = lang.tr(e.title)
                        let helpText = e.help.isEmpty ? "" : lang.tr(e.help)
                        let placeText = (e.group.isEmpty || e.group == e.section)
                            ? lang.tr(e.section)
                            : "\(lang.tr(e.section)) › \(lang.tr(e.group))"
                        Button { open(e) } label: {
                            HStack(alignment: .center, spacing: 10) {
                                StudioIconBadge(symbol: meta.symbol, gradient: meta.gradient, size: 24, cornerRadius: 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(titleText)
                                        .font(.system(size: 13, weight: .medium))
                                    if !helpText.isEmpty {
                                        Text(helpText)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 12)
                                Text(placeText)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(titleText), \(placeText)")
                    }
                } header: {
                    Text(results.count == 1 ? lang.tr("1 setting") : String(format: lang.tr("%d settings"), results.count))
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// A grouped settings form that scrolls to the group a search result pointed at.
/// Each Section uses `SettingsHeader` so this can find it.
struct SettingsForm<Content: View>: View {
    let section: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            Form { content }
                .formStyle(.grouped)
                .onAppear {
                    guard let e = SettingsJump.target, e.section == section else { return }
                    SettingsJump.target = nil
                    // Twice: the first pass can run before the form has laid out its lower groups.
                    for delay in [0.15, 0.5] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            withAnimation { proxy.scrollTo(e.group, anchor: .top) }
                        }
                    }
                }
        }
    }
}

/// A switch with its label and, under it, one short line of help (from `SettingsIndex`).
struct SettingToggle: View {
    let entry: SettingsEntry
    @Binding var isOn: Bool
    init(_ entry: SettingsEntry, isOn: Binding<Bool>) { self.entry = entry; _isOn = isOn }

    var body: some View {
        let lang = AppLanguageManager.shared
        Toggle(isOn: $isOn) {
            Text(lang.tr(entry.title))
            if !entry.help.isEmpty { Text(lang.tr(entry.help)) }
        }
    }
}

/// A section heading that search can scroll to.
struct SettingsHeader: View {
    let entry: SettingsEntry
    init(_ entry: SettingsEntry) { self.entry = entry }
    var body: some View { Text(AppLanguageManager.shared.tr(entry.group)).id(entry.group) }
}

/// Grey help under a control that isn't a switch (a picker, slider or list).
struct SettingHelp: View {
    let text: String
    init(_ entry: SettingsEntry) { text = entry.help }
    init(_ text: String) { self.text = text }
    var body: some View {
        if !text.isEmpty {
            Text(AppLanguageManager.shared.tr(text)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct AccountsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var linking: String?
    @State private var cookieLogin: String?
    var body: some View {
        SettingsForm(section: "Accounts") {
            Section {
                StudioSectionHeader(section: "Accounts")
            }
            Section {
                if model.accounts.isEmpty {
                    Text("No accounts connected yet.").foregroundStyle(.secondary)
                }
                ForEach(model.accounts) { a in
                    HStack {
                        NetworkBadge(network: a.network, size: 20)
                        VStack(alignment: .leading) {
                            Text(a.displayName.isEmpty ? Networks.name(a.network) : a.displayName)
                            Text(a.state == "connected" ? "Connected" : (a.stateDetail.isEmpty ? a.state.capitalized : a.stateDetail))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Picker("", selection: Binding(get: { a.space }, set: { model.setAccountSpace(a.id, $0) })) {
                            Text("Personal").tag("personal")
                            Text("Work").tag("work")
                        }
                        .pickerStyle(.segmented).frame(width: 150)
                        Toggle("", isOn: Binding(get: { a.enabled }, set: { model.setAccountEnabled(a.id, $0) })).labelsHidden()
                    }
                }
            } header: { SettingsHeader(SettingsIndex.accounts) } footer: { SettingHelp(SettingsIndex.accounts) }
            if !InstagramProfiles.shared.profiles.isEmpty {
                Section {
                    ForEach(InstagramProfiles.shared.profiles) { p in
                        HStack {
                            NetworkBadge(network: p.site, size: 20)
                            VStack(alignment: .leading) {
                                Text(p.name)
                                Text(profileDetail(p)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ProfileVPNMenu(profile: p)
                            Picker("", selection: Binding(get: { p.space }, set: { InstagramProfiles.shared.setSpace(p.id, $0) })) {
                                Text("Personal").tag("personal")
                                Text("Work").tag("work")
                            }
                            .pickerStyle(.segmented).frame(width: 150)
                        }
                    }
                } header: { SettingsHeader(SettingsIndex.profiles) }
            }
            VPNTunnelsSettingsSection()
            Section {
                LabeledContent("With a QR code") {
                    HStack {
                        Button { linking = "whatsapp" } label: { Label("WhatsApp…", systemImage: "qrcode") }
                        Button { linking = "signal" } label: { Label("Signal…", systemImage: "qrcode") }
                        Button { linking = "telegram" } label: { Label("Telegram…", systemImage: "qrcode") }
                    }
                }
                LabeledContent("Sign in on their page") {
                    HStack {
                        Button { cookieLogin = "messenger" } label: { Label("Messenger…", systemImage: "person.badge.key") }
                        Button { cookieLogin = "linkedin" } label: { Label("LinkedIn…", systemImage: "person.badge.key") }
                        Button { FanvueLogin.start(model: model) } label: { Label("Fanvue…", systemImage: "heart") }
                    }
                }
                LabeledContent("Browser profile") {
                    HStack {
                        Button { model.addWebAccount(site: "instagram") } label: {
                            Label("Instagram", systemImage: "camera")
                        }
                        Button { model.addWebAccount(site: "fansly") } label: {
                            Label("Fansly", systemImage: "star")
                        }
                        Button { model.addWebAccount(site: "wechat") } label: {
                            Label("WeChat", systemImage: "ellipsis.bubble")
                        }
                    }
                }
                if let s = FanvueLogin.shared.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            } header: { SettingsHeader(SettingsIndex.linkApp) } footer: { SettingHelp(SettingsIndex.linkApp) }
        }
        .sheet(item: Binding(get: { cookieLogin.map(LinkTarget.init) }, set: { cookieLogin = $0?.id })) { t in
            CookieLoginSheet(network: t.id, isPresented: Binding(get: { cookieLogin != nil }, set: { if !$0 { cookieLogin = nil } })).environment(model)
        }
        .sheet(item: Binding(get: { linking.map(LinkTarget.init) }, set: { linking = $0?.id })) { t in
            LinkSheet(network: t.id, isPresented: Binding(get: { linking != nil }, set: { if !$0 { linking = nil } })).environment(model)
        }
    }
}

/// Settings → Safety: per-app rate limits. "Safe" = half of each platform's threshold (2× margin).
struct SafetySettings: View {
    @Environment(AppModel.self) private var model
    @State private var nets: [NetLimits] = []
    @State private var loadError = ""

    struct Rule: Decodable, Hashable { let name: String; let action: String; let scope: String; let limit: Int; let window: Int64 }
    struct Config: Codable, Hashable { var enabled: Bool; var preset: String; var factor: Double? }
    struct Usage: Decodable, Hashable { let rule: Rule; let count: Int }
    struct NetLimits: Decodable, Hashable, Identifiable {
        var network: String
        var config: Config
        var rules: [Rule]?
        var base: [Rule]?
        var usage: [String: [Usage]?]?
        var id: String { network }
    }

    var body: some View {
        SettingsForm(section: "Safety") {
            Section {
                StudioSectionHeader(section: "Safety")
            }
            Section {
                SettingHelp(SettingsIndex.safety)
                SettingHelp("Enter always works: a message over the limit shows a small clock and goes out when its turn comes. Right-click it → Send Now to skip the wait.")
                if !loadError.isEmpty {
                    Label(loadError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: { SettingsHeader(SettingsIndex.safety) }
            ForEach($nets) { $n in
                Section {
                    Toggle(isOn: $n.config.enabled) {
                        HStack { NetworkBadge(network: n.network, size: 18); Text(Networks.name(n.network)).font(.headline) }
                    }
                    .onChange(of: n.config) { _, c in save(n.network, c) }
                    if n.config.enabled {
                        Picker("How careful", selection: $n.config.preset) {
                            Text("Safe (2×)").tag("safe")
                            Text("Extra-safe (4×)").tag("extra_safe")
                            Text("Custom").tag("custom")
                        }
                        .pickerStyle(.segmented)
                        if n.config.preset == "custom" {
                            HStack {
                                Text("Slower")
                                Slider(value: Binding(get: { n.config.factor ?? 1 }, set: { n.config.factor = $0 }), in: 0.25...8)
                                Text("×\(String(format: "%.2g", n.config.factor ?? 1)) wait")
                                    .monospacedDigit().frame(width: 70, alignment: .trailing)
                            }
                        }
                        ForEach(n.rules ?? [], id: \.self) { r in
                            HStack {
                                Text(r.name)
                                Spacer()
                                Text(describe(r)).foregroundStyle(.secondary).monospacedDigit()
                                if let used = usage(n, r) { Text("· \(used)/\(r.limit) now").foregroundStyle(.tertiary).monospacedDigit() }
                            }
                            .font(.callout)
                        }
                    }
                }
            }
        }
        .task { await load() }
    }

    private func describe(_ r: Rule) -> String {
        let secs = Double(r.window) / 1e9
        let w: String
        switch secs {
        case ..<60: w = "\(Int(secs.rounded())) s"
        case ..<3600: w = secs == 60 ? "min" : "\(Int((secs / 60).rounded())) min"
        case ..<86400: w = secs == 3600 ? "hour" : "\(Int((secs / 3600).rounded())) h"
        default: w = secs == 86400 ? "day" : "\(Int((secs / 86400).rounded())) days"
        }
        return "\(r.limit) / \(w)"
    }

    private func usage(_ n: NetLimits, _ r: Rule) -> Int? {
        guard r.scope == "account", let u = n.usage?.values.compactMap({ $0 }).first else { return nil }
        return u.first { $0.rule.name == r.name }?.count
    }

    private func load() async {
        do {
            let res = try await model.core.call("ratelimit.get")
            let data = try JSONSerialization.data(withJSONObject: res ?? [])
            nets = try JSONDecoder().decode([NetLimits].self, from: data)
            loadError = ""
        } catch {
            loadError = "Couldn't load the sending limits: \(error.localizedDescription)"
            AppLog.write("settings: safety limits failed to load: \(error.localizedDescription)")
        }
    }

    private func save(_ network: String, _ c: Config) {
        Task {
            var cfg: [String: Any] = ["enabled": c.enabled, "preset": c.preset]
            if let f = c.factor { cfg["factor"] = f }
            do { try await model.core.call("ratelimit.set", ["network": network, "config": cfg]) }
            catch {
                loadError = "Couldn't save the \(Networks.name(network)) limit: \(error.localizedDescription)"
                AppLog.write("settings: safety limit save failed network=\(network): \(error.localizedDescription)")
            }
            await load()
        }
    }
}

struct PrivacySettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("lock.enabled") private var lockEnabled = false
    @AppStorage("lock.idleMinutes") private var lockIdle = 15
    @State private var snooper = Snooper.shared
    @State private var linkPreviews = true
    @State private var sendReceipts = true

    var body: some View {
        SettingsForm(section: "Privacy") {
            Section {
                StudioSectionHeader(section: "Privacy")
            }
            Section {
                SettingToggle(SettingsIndex.snooper, isOn: Binding(get: { snooper.on }, set: { snooper.on = $0 }))
            } header: { SettingsHeader(SettingsIndex.snooper) }
            Section {
                SettingToggle(SettingsIndex.lock, isOn: $lockEnabled)
                Picker(AppLanguageManager.shared.tr(SettingsIndex.lockAfter.title), selection: $lockIdle) {
                    Text("5 minutes").tag(5); Text("15 minutes").tag(15); Text("1 hour").tag(60); Text("4 hours").tag(240)
                }.disabled(!lockEnabled)
            } header: { SettingsHeader(SettingsIndex.lock) }
            Section {
                SettingToggle(SettingsIndex.linkPreviews, isOn: $linkPreviews)
                    .onChange(of: linkPreviews) { _, v in setCore("privacy.link_previews", v) }
                SettingToggle(SettingsIndex.readReceipts, isOn: $sendReceipts)
                    .onChange(of: sendReceipts) { _, v in setCore("privacy.send_read_receipts", v) }
            } header: { SettingsHeader(SettingsIndex.linkPreviews) }
            Section {
                LabeledContent("Database", value: "Encrypted (SQLCipher, AES-256)")
                LabeledContent("Key", value: "Your login Keychain, this Mac only")
                LabeledContent("Servers", value: "None. Everything stays on this Mac.")
            } header: { SettingsHeader(SettingsIndex.storage) }
        }
        .task {
            if let v = try? await model.core.call("settings.get", ["key": "privacy.send_read_receipts"]) as? String { sendReceipts = v != "false" }
        }
    }

    private func setCore(_ key: String, _ on: Bool) {
        Task {
            do { try await model.core.call("settings.set", ["key": key, "value": on ? "true" : "false"]) }
            catch { AppLog.write("settings: \(key) save failed: \(error.localizedDescription)") }
        }
    }
}

/// Settings → Browser: web pages, website passwords and YouTube.
struct BrowserSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("yt.lean") private var ytLean = true
    @AppStorage("yt.blockTelemetry") private var ytTracking = true
    @AppStorage("yt.forceH264") private var ytH264 = true
    @AppStorage("yt.showQueue") private var ytQueue = true
    @AppStorage("yt.showComments") private var ytComments = false
    @State private var browser = BrowserModel.shared
    @State private var favorites = BrowserFavorites.shared
    @State private var linksAreDefault = BrowserDefault.isDefault
    @State private var defaultLinkMessage = ""
    @State private var savedPasswords: [BrowserPassword] = []
    @State private var showAddPassword = false
    @State private var keepSite = ""
    @State private var neverSaveSite = ""

    var body: some View {
        SettingsForm(section: "Browser") {
            Section {
                StudioSectionHeader(section: "Browser")
            }
            Section {
                HStack(spacing: 8) {
                    Button {
                        Task { await ChromeImport.importFavorites() }
                    } label: {
                        Label(AppLanguageManager.shared.tr("Import Chrome Bookmarks…"), systemImage: "square.and.arrow.down")
                    }
                    Button {
                        Task { await SafariImport.importFavorites() }
                    } label: {
                        Label(AppLanguageManager.shared.tr("Import Safari Bookmarks…"), systemImage: "safari")
                    }
                }
                if let msg = favorites.message, !msg.isEmpty {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: { SettingsHeader(SettingsIndex.importBookmarks) } footer: {
                SettingHelp(SettingsIndex.importBookmarks)
            }
            Section {
                SettingToggle(SettingsIndex.blockAds, isOn: $browser.blockAds)
                if linksAreDefault {
                    LabeledContent("Default browser", value: "Frequency")
                } else {
                    LabeledContent {
                        Button(AppLanguageManager.shared.tr(SettingsIndex.defaultBrowser.title)) {
                            defaultLinkMessage = ""
                            BrowserDefault.becomeDefault { worked in
                                linksAreDefault = BrowserDefault.isDefault
                                if !worked {
                                    defaultLinkMessage = "macOS didn't change it. You can also set Frequency in System Settings → Desktop & Dock → Default web browser."
                                    AppLog.write("settings: make default browser failed (macOS didn't change it)")
                                }
                            }
                        }
                    } label: {
                        Text("Default browser")
                        Text(SettingsIndex.defaultBrowser.help)
                    }
                    if !defaultLinkMessage.isEmpty {
                        Text(defaultLinkMessage).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: { SettingsHeader(SettingsIndex.blockAds) }
            .onAppear { linksAreDefault = BrowserDefault.isDefault }
            Section {
                SettingToggle(SettingsIndex.passwords, isOn: Binding(
                    get: { BrowserPasswordStore.enabled },
                    set: {
                        BrowserPasswordStore.enabled = $0
                        if !$0 { browser.clearPasswordOffers() }
                    }
                ))
                ForEach(savedPasswords) { p in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.site).font(.system(size: 13))
                            Text(p.username).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("••••••").font(.system(size: 12)).foregroundStyle(.secondary)
                        Button("Remove") { BrowserPasswordStore.remove(id: p.id); savedPasswords = BrowserPasswordStore.all() }
                            .buttonStyle(.borderless)
                    }
                }
                Button(AppLanguageManager.shared.tr(SettingsIndex.addPassword.title)) { showAddPassword = true }
                Divider()
                ForEach(browser.neverSaveHosts, id: \.self) { host in
                    HStack(spacing: 8) {
                        Text(host).font(.system(size: 13))
                        Spacer()
                        Button("Remove") { browser.allowSavingLogin(for: host) }
                            .buttonStyle(.borderless)
                    }
                }
                HStack(spacing: 8) {
                    TextField("Never save here, e.g. bank.example", text: $neverSaveSite)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        browser.neverSaveLogin(for: neverSaveSite)
                        neverSaveSite = ""
                    }
                    .disabled(neverSaveSite.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: { SettingsHeader(SettingsIndex.passwords) } footer: {
                SettingHelp(SettingsIndex.neverSaveSites.help)
            }
            Section {
                SettingToggle(SettingsIndex.browserKeepAll, isOn: Binding(
                    get: { FlowMode.shared.on },
                    set: { FlowMode.shared.on = $0 }
                ))
                ForEach(browser.keepHosts, id: \.self) { host in
                    HStack(spacing: 8) {
                        Text(host).font(.system(size: 13))
                        Spacer()
                        Button("Remove") { browser.setKept(false, for: host) }
                            .buttonStyle(.borderless)
                    }
                }
                HStack(spacing: 8) {
                    TextField("Keep loaded, e.g. cloudflare.com", text: $keepSite)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        browser.setKept(true, for: keepSite)
                        keepSite = ""
                    }
                    .disabled(keepSite.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: { SettingsHeader(SettingsIndex.keepSites) } footer: {
                SettingHelp(SettingsIndex.keepSites.help)
            }
            Section {
                SettingToggle(SettingsIndex.ytLean, isOn: $ytLean)
                SettingToggle(SettingsIndex.ytComments, isOn: $ytComments)
                SettingToggle(SettingsIndex.ytQueue, isOn: $ytQueue)
                SettingToggle(SettingsIndex.ytTracking, isOn: $ytTracking)
                SettingToggle(SettingsIndex.ytH264, isOn: $ytH264)
                HStack {
                    Button(AppLanguageManager.shared.tr(SettingsIndex.ytRecommended.title)) {
                        ytLean = true
                        ytComments = false
                        ytQueue = true
                        ytTracking = true
                        ytH264 = true
                        AppLog.write("youtube: recommended settings restored")
                    }
                    Spacer()
                    Button("Open YouTube") { model.filter = .youtube }
                }
            } header: { SettingsHeader(SettingsIndex.ytLean) } footer: {
                SettingHelp("For the YouTube tab and YouTube pages in the browser. Open YouTube pages reload when you change these.")
            }
        }
        .onAppear { savedPasswords = BrowserPasswordStore.all() }
        .sheet(isPresented: $showAddPassword) {
            AddBrowserPasswordView { savedPasswords = BrowserPasswordStore.all() }
        }
        .onChange(of: ytLean) { _, _ in reloadYouTube() }
        .onChange(of: ytComments) { _, _ in reloadYouTube() }
        .onChange(of: ytQueue) { _, _ in reloadYouTube() }
        .onChange(of: ytTracking) { _, _ in reloadYouTube() }
        .onChange(of: ytH264) { _, _ in reloadYouTube() }
    }

    private func reloadYouTube() {
        YouTubeBrowser.reloadAllForSettings()
    }
}

private struct AddBrowserPasswordView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var site = ""
    @State private var username = ""
    @State private var password = ""
    let saved: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a website password").font(.app(16, weight: .semibold))
            TextField("Website, e.g. example.com", text: $site)
            TextField("Email or username", text: $username)
                .textContentType(.username)
            SecureField("Password", text: $password)
                .textContentType(.password)
            Text("Saved in Frequency's login Keychain on this Mac. Nothing is sent anywhere.")
                .font(.app(11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    BrowserPasswordStore.save(site: site, username: username, password: password)
                    saved()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(site.isEmpty || username.isEmpty || password.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var lock = AppLock.shared

    var body: some View {
        @Bindable var model = model
        if lock.locked {
            Text("Frequency is locked")
            Divider()
            Button("Open Frequency to Unlock") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Divider()
            Button("Quit Frequency") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } else {
            Text(model.unreadTotal == 0 ? "No unread chats" : "\(model.unreadTotal) unread chat\(model.unreadTotal == 1 ? "" : "s")")
            Divider()
            ForEach(model.chats.filter(\.isUnread).prefix(8)) { c in
                Button("\(Networks.name(c.network)) · \(c.title)") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    model.selectedChatID = c.id
                }
            }
            Button("Jump to Next Unread") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                model.jumpToNextUnread()
            }
            Divider()
            Toggle("Work Mode", isOn: $model.workMode)
            Toggle("Snooper Mode", isOn: Binding(get: { Snooper.shared.on }, set: { Snooper.shared.on = $0 }))
            Toggle("Keep Everything Loaded", isOn: Binding(get: { FlowMode.shared.on }, set: { FlowMode.shared.on = $0 }))
            Menu("Layout: \(model.layoutMode.title)") {
                ForEach(LayoutMode.allCases) { mode in
                    Button(mode.title) { model.layoutMode = mode }
                }
            }
            Button("Free Page Memory") {
                for tab in model.allTabs where tab.filter.isFullPane { model.unloadTab(tab) }
            }
            Button("Open Frequency") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            if let ready = AppUpdate.shared.ready {
                Button("Restart to Update (\(ready.version))") { AppUpdate.shared.restart() }
            }
            Divider()
            if !AIOverlay.shared.pending.isEmpty {
                Menu("Pending Replies (\(AIOverlay.shared.pending.count))") {
                    ForEach(AIOverlay.shared.pending) { c in
                        Button("\(Networks.name(c.network)) · \(c.title)") { AIOverlay.shared.reopen(c.id) }
                    }
                    Divider()
                    Button("Show All") { AIOverlay.shared.reopenAll() }
                    Button("Clear") { AIOverlay.shared.clearPending() }
                }
            }
            if AIDrafts.shared.popupsPaused {
                Button("Resume AI Pop-ups") { AIDrafts.shared.pause(nil) }
            } else {
                Menu("Pause AI Pop-ups") {
                    Button("For 1 Hour") { AIDrafts.shared.pause(Date().addingTimeInterval(3600)) }
                    Button("Until Tomorrow") { AIDrafts.shared.pause(ScheduleTime.next(hour: 8, minute: 0, dayOffset: 1)) }
                    Button("Until I Turn Them Back On") { AIDrafts.shared.pause(.distantFuture) }
                }
            }
            Button("Lock Frequency") { AppLock.shared.locked = true }
            Button("Quit Frequency") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}

struct LinkTarget: Identifiable { let id: String }

struct ChatSettings: View {
    @Environment(AppModel.self) private var model
    @State private var gifKey = ""
    @State private var hasKey = false
    @State private var status = ""
    @AppStorage("ig.pacing") private var igPacing = true
    @AppStorage("chat.unarchiveOnNew") private var unarchive = false
    @State private var studio = StudioMode.shared

    var body: some View {
        @Bindable var studio = studio
        SettingsForm(section: "Chat") {
            Section {
                StudioSectionHeader(section: "Chat")
            }
            Section {
                SettingToggle(SettingsIndex.boxAtTop, isOn: Binding(get: { MessageBoxPlace.shared.atTop }, set: { MessageBoxPlace.shared.set($0, via: "settings") }))
            } header: { SettingsHeader(SettingsIndex.boxAtTop) }
            Section {
                if hasKey {
                    HStack {
                        LabeledContent(AppLanguageManager.shared.tr(SettingsIndex.gif.title), value: AppLanguageManager.shared.tr("Key saved ✓"))
                        Button("Remove key", role: .destructive) {
                            Task {
                                do { try await model.core.call("gif.setKey", ["key": ""]); hasKey = false; status = "Removed" }
                                catch { status = "Couldn't remove the key: \(error.localizedDescription)"; AppLog.write("settings: gif key remove failed: \(error.localizedDescription)") }
                            }
                        }
                    }
                }
                SecureField("Tenor key (AIza…) or GIPHY key", text: $gifKey)
                HStack {
                    Button("Save key") {
                        Task {
                            do { try await model.core.call("gif.setKey", ["key": gifKey]); gifKey = ""; hasKey = true; status = "Saved" }
                            catch { status = "Couldn't save the key: \(error.localizedDescription)"; AppLog.write("settings: gif key save failed: \(error.localizedDescription)") }
                        }
                    }.disabled(gifKey.isEmpty)
                    Text(status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } header: { SettingsHeader(SettingsIndex.gif) } footer: {
                SettingHelp("Tenor: Google Cloud Console → enable “Tenor API” → Credentials → Create API key. GIPHY: developers.giphy.com → Create an App → API key.")
            }
            Section {
                SettingToggle(SettingsIndex.unarchive, isOn: $unarchive)
                    .onChange(of: unarchive) { _, v in
                        Task {
                            do { try await model.core.call("settings.set", ["key": "chat.unarchiveOnNew", "value": v ? "1" : "0"]) }
                            catch { AppLog.write("settings: chat.unarchiveOnNew save failed: \(error.localizedDescription)") }
                        }
                    }
            } header: { SettingsHeader(SettingsIndex.unarchive) }
            Section {
                SettingToggle(SettingsIndex.igPacing, isOn: $igPacing)
            } header: { SettingsHeader(SettingsIndex.igPacing) }
            Section("Quick Snippets (Studio Mode)") {
                StudioTextEditor(text: $studio.snippetsRaw, height: 95)
                HStack {
                    SettingHelp("One snippet per line. Shown via the bolt button or typing / in a chat.")
                    Spacer(minLength: 12)
                    Button("Reset defaults") {
                        studio.snippetsRaw = StudioSnippetLogic.defaultRaw
                    }
                    .controlSize(.small)
                }
            }
        }
        .task { hasKey = (try? await model.core.call("gif.hasKey")) as? Bool ?? false }
    }
}

/// Settings → Layout: tab width and text sizes, the page strip, compact layout, and memory.
struct LayoutSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("browser.stripMode") private var browserStrip = BrowserStripMode.none.rawValue
    @AppStorage(TabWidth.storageKey) private var tabWidthRaw = TabWidth.medium.rawValue
    @State private var flow = FlowMode.shared
    @State private var languageManager = AppLanguageManager.shared

    var body: some View {
        @Bindable var model = model
        @Bindable var languageManager = languageManager
        SettingsForm(section: "Layout") {
            Section {
                StudioSectionHeader(section: "Layout")
            }
            Section {
                Picker(selection: $languageManager.language) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.pickerTitle).tag(lang)
                    }
                } label: {
                    Text(languageManager.tr(SettingsIndex.language.title))
                    Text(languageManager.tr(SettingsIndex.language.help))
                }
                if languageManager.changedSinceLaunch {
                    HStack(spacing: 8) {
                        Text(languageManager.tr("Most screens update immediately. Restart Frequency to update the macOS menu bar."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(languageManager.tr("Restart Frequency")) {
                            AppUpdate.shared.restartNow()
                        }
                        .controlSize(.small)
                    }
                }
            } header: { SettingsHeader(SettingsIndex.language) }
            Section {
                Picker(selection: $tabWidthRaw) {
                    ForEach(TabWidth.allCases) { width in
                        Text(languageManager.tr(width.title)).tag(width.rawValue)
                    }
                } label: {
                    Text(languageManager.tr(SettingsIndex.tabWidth.title))
                    Text(languageManager.tr(SettingsIndex.tabWidth.help))
                }
                sizeSlider(SettingsIndex.tabText, value: $model.tabTextScale)
            } header: { SettingsHeader(SettingsIndex.tabWidth) }
            Section {
                sizeSlider(SettingsIndex.sidebarText, value: $model.sidebarScale)
            } header: { SettingsHeader(SettingsIndex.sidebarText) }
            Section {
                Picker(selection: $browserStrip) {
                    ForEach(BrowserStripMode.allCases) { mode in
                        Text(languageManager.tr(mode.title)).tag(mode.rawValue)
                    }
                } label: {
                    Text(languageManager.tr(SettingsIndex.pageStrip.title))
                    Text(languageManager.tr(SettingsIndex.pageStrip.help))
                }
                LabeledContent {
                    Text("⌘=  ⌘−  ⌘0").foregroundStyle(.secondary)
                } label: {
                    Text(languageManager.tr(SettingsIndex.pageZoom.title))
                    Text(languageManager.tr(SettingsIndex.pageZoom.help))
                }
            } header: { SettingsHeader(SettingsIndex.pageStrip) }
            Section {
                SettingToggle(SettingsIndex.compactMail, isOn: $model.compactMailSidebar)
                SettingToggle(SettingsIndex.compactTabsAboveMail, isOn: Binding(
                    get: { model.tabsAboveMail(compact: true) },
                    set: { model.setSidebarTabsAboveMail($0, via: "settings") }
                ))
            } header: { SettingsHeader(SettingsIndex.compactMail) }
            Section {
                SettingToggle(SettingsIndex.keepLoaded, isOn: Binding(get: { flow.on }, set: { flow.on = $0 }))
            } header: { SettingsHeader(SettingsIndex.keepLoaded) }
        }
    }

    private func sizeSlider(_ e: SettingsEntry, value: Binding<CGFloat>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(languageManager.tr(e.title))
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: 0.8...1.6, step: 0.05)
            SettingHelp(e)
        }
    }
}

@MainActor
private func profileDetail(_ p: IGProfile) -> String {
    let sleep: String = p.sleepAfter == 0 ? "stays live" : "sleeps after \(p.sleepAfter) min"
    var parts = [p.siteName, sleep]
    if p.usesDedicatedTunnel {
        if let t = TunnelManager.shared.tunnels.first(where: { $0.id == p.tunnelID }) {
            parts.append(t.exitIP.isEmpty ? t.name : "\(t.name) · \(t.exitIP)")
        } else {
            parts.append("no tunnel picked")
        }
    } else if p.requireVPN {
        parts.append("Mac VPN")
    }
    return parts.joined(separator: " · ")
}

struct VPNTunnelsSettingsSection: View {
    @State private var tm = TunnelManager.shared
    @State private var ig = InstagramProfiles.shared
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if tm.tunnels.isEmpty {
                Text("No VPN tunnels imported yet.").foregroundStyle(.secondary)
            } else {
                let refs = ig.profileRefs()
                ForEach(tm.tunnels) { t in
                    let owner = TunnelPolicy.assignedOwner(of: t.id, excluding: UUID(), profiles: refs)
                    let macVPN = tm.activeSystemVPNs.contains(t.name)
                    HStack(spacing: 10) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(t.state == .connected ? .green : (t.state == .error ? .orange : .secondary))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name)
                            Text(tunnelSubtitle(t, owner: owner, macVPN: macVPN))
                                .font(.caption)
                                .foregroundStyle(t.state == .error || macVPN ? .orange : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if t.state == .connected {
                            Button("Check") {
                                Task {
                                    switch await tm.checkTunnel(t.id) {
                                    case .success(let info):
                                        let loc = info.country.isEmpty ? "" : " (\(info.country))"
                                        model.notice = "\(t.name) · \(info.ip)\(loc) · \(info.latencyMS) ms"
                                    case .failure(let err):
                                        model.notice = err.message
                                    }
                                }
                            }
                            .controlSize(.small)
                        }
                        Button("Remove", role: .destructive) {
                            confirmRemove(t, owner: owner)
                        }
                        .controlSize(.small)
                    }
                }
            }
            Button {
                tm.presentImportPanel { imported, skipped, errors in
                    TunnelImportFeedback.report(imported: imported, skipped: skipped, errors: errors, to: model)
                }
            } label: {
                Label("Import VPN Files…", systemImage: "plus.circle")
            }
        } header: { SettingsHeader(SettingsIndex.vpnTunnels) } footer: { SettingHelp(SettingsIndex.vpnTunnels) }
        .onAppear { tm.refreshSystemVPNs() }
    }

    private func confirmRemove(_ t: SavedTunnel, owner: String?) {
        let box = NSAlert()
        box.messageText = "Remove VPN tunnel “\(t.name)”?"
        box.informativeText = owner.map {
            "This disconnects \($0) right away and removes the saved VPN file from Frequency."
        } ?? "This removes the saved VPN file from Frequency."
        box.addButton(withTitle: "Remove").hasDestructiveAction = true
        box.addButton(withTitle: "Cancel")
        guard box.runModal() == .alertFirstButtonReturn else { return }
        Task {
            if let err = await tm.deleteTunnel(t.id) { model.notice = err }
        }
    }

    private func tunnelSubtitle(_ t: SavedTunnel, owner: String?, macVPN: Bool) -> String {
        var parts: [String] = []
        if let owner { parts.append("Used by \(owner)") }
        switch t.state {
        case .connected:
            let loc = t.country.isEmpty ? "" : " (\(t.country))"
            parts.append("IP address \(t.exitIP)\(loc)")
        case .reconnecting:
            parts.append("Reconnecting…")
        case .connecting:
            if !t.endpointHost.isEmpty { parts.append("Server \(t.endpointHost)") }
            parts.append("Connecting…")
        case .error:
            if !t.endpointHost.isEmpty { parts.append("Server \(t.endpointHost)") }
            parts.append(t.error.isEmpty ? "Disconnected" : t.error)
        case .stopped:
            if !t.endpointHost.isEmpty { parts.append("Server \(t.endpointHost)") }
        }
        if macVPN { parts.append("Active on Mac VPN") }
        return parts.joined(separator: " · ")
    }
}


/// Per-app: stay on screen or disappear, and how they stack in Notification Center.
struct NotificationSettings: View {
    @AppStorage("hideNotificationContent") private var hideContent = false
    @AppStorage(NotificationSoundPolicy.userDefaultsKey) private var soundsEnabled = true
    @State private var sounds = NotificationSounds.shared
    @State private var refresh = 0 // redraw after a change (the values live in UserDefaults per app)
    @State private var macStyle: UNAlertStyle = Notifier.shared.macStyle

    var body: some View {
        SettingsForm(section: "Notifications") {
            Section {
                StudioSectionHeader(section: "Notifications")
            }
            Section {
                switch macStyle {
                case .alert:
                    Label("macOS Alert Style is Persistent, so every notification stays on screen until you close it or read the chat.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.callout)
                default:
                    VStack(alignment: .leading, spacing: 6) {
                        Label(macStyle == .none ? "macOS is set to show nothing on the desktop for Frequency." : "macOS Alert Style is Temporary, so every notification disappears after a few seconds, even the ones set to stay.",
                              systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("In System Settings → Notifications → Frequency, tick **Desktop** and set **Alert Style** to **Persistent**.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Open Frequency's macOS Notification Settings…") { openMacSettings() }
                    }
                    .padding(.vertical, 2)
                }
            } header: { SettingsHeader(SettingsIndex.notifMac) }
            Section {
                ForEach(NotifPrefs.apps, id: \.key) { app in
                    NotificationAppRow(key: app.key, name: app.name, network: app.networks[0], refresh: $refresh)
                }
            } header: {
                SettingsHeader(SettingsIndex.notifPerApp)
            } footer: {
                SettingHelp("All notifications stay on screen until you close them or read the chat. “By person” stacks each person's messages together; for email, each sender.")
            }
            Section {
                SettingToggle(SettingsIndex.notifSounds, isOn: $soundsEnabled)
                    .onChange(of: soundsEnabled) { _, on in
                        if !on { NotificationSounds.shared.stopCallRingtone() }
                    }
                SettingToggle(SettingsIndex.hideText, isOn: $hideContent)
                LabeledContent(AppLanguageManager.shared.tr(SettingsIndex.testNotif.title)) {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack {
                            Button("Test Email") {
                                Notifier.shared.postSimple(title: "Frequency", body: "Email-style test: this one stays until you close it.", tag: "test-\(Date().timeIntervalSince1970)", work: true, network: "gmail")
                            }
                            Button("Test WhatsApp") {
                                Notifier.shared.postSimple(title: "Frequency", body: "WhatsApp test: this one stays until you close it.", tag: "test-\(Date().timeIntervalSince1970)", work: true, network: "whatsapp")
                            }
                            Button("Test Signal") {
                                Notifier.shared.postSimple(title: "Frequency", body: "Signal test: checks Signal's notification sound.", tag: "test-\(Date().timeIntervalSince1970)", work: true, network: "signal")
                            }
                        }
                        HStack {
                            Button("Test Other Apps") {
                                Notifier.shared.postSimple(title: "Frequency", body: "Other apps test: the sound every other app uses.", tag: "test-\(Date().timeIntervalSince1970)", work: true, network: "telegram")
                            }
                            Button(sounds.isPreviewRinging ? "Stop Call Ring" : "Test WhatsApp Call Ring") {
                                if sounds.isPreviewRinging {
                                    sounds.stopCallRingtone(callID: "preview")
                                } else {
                                    sounds.startCallRingtone(callID: "preview", isPreview: true)
                                }
                            }
                        }
                    }
                }
                Button("Open macOS Notification Settings…") { openMacSettings() }
            } header: { SettingsHeader(SettingsIndex.notifSounds) }
        }
        .id(refresh)
        .onAppear { recheck() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in recheck() }
    }

    private func recheck() {
        Notifier.shared.refreshMacStyle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { macStyle = Notifier.shared.macStyle }
    }

    private func openMacSettings() {
        NotifyStatus.openMacSettings()
    }
}

struct NotificationAppRow: View {
    let key: String
    let name: String
    let network: String
    @Binding var refresh: Int

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: key == "mail" ? "envelope.fill" : Networks.symbol(network))
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(key == "mail" ? Color.red : Networks.color(network), in: RoundedRectangle(cornerRadius: 6))
            Text(name)
            Spacer()
            Text("Stays on screen")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { NotifPrefs.grouping(network) },
                set: { UserDefaults.standard.set($0, forKey: "notif.group.\(key)"); refresh += 1 })) {
                Text(key == "mail" ? "Stack by sender" : "Stack by person").tag("conversation")
                Text(key == "mail" ? "Stack by inbox" : "Stack by app").tag("app")
            }
            .labelsHidden().fixedSize()
        }
    }
}
