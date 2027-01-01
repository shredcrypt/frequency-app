import AppKit
import SwiftUI

// Everything for more than one background task: the badge left of the pill, its card with a preview
// of every task, and the Pause → note → Done bar (window, card, and Instagram/Fansly pages).

/// Pause for one sign-in. Press Pause and the AI does nothing more there. Write what it should do
/// differently if you want to, then Done. The note box stays as long as you need.
struct AgentPauseBar: View {
    let lane: String
    let label: String
    /// The current step, or nil when no task is on it right now.
    var step: String?
    /// Opens the window on this task (nil hides the button).
    var watch: (() -> Void)?
    var compact = false
    @State private var activity = AgentActivity.shared

    var body: some View {
        Group {
            if let pause = activity.pauses[lane] {
                @Bindable var pause = pause
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(label) is paused. The AI does nothing here until you press Done.")
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    AgentNotePictureRow(pictures: pause.pictures)
                    HStack(alignment: .bottom, spacing: 8) {
                        AgentNoteField(text: $pause.note, pictures: pause.pictures, axis: .vertical)
                            .lineLimit(1...5)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                        Button("Done") { activity.resume(lane: lane) }
                            .buttonStyle(.borderedProminent)
                            .help("The AI carries on. If you wrote a note, it stops this task and reads the note first.")
                    }
                }
            } else {
                HStack(spacing: 8) {
                    if !compact {
                        Text(step ?? "The AI is using \(label)")
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if let watch { Button("Watch", action: watch).help("See the page the AI is working on") }
                    Button { activity.pause(lane: lane, label: label) } label: { Label("Pause", systemImage: "pause.fill") }
                        .help("Stop the AI here right now and leave it a note")
                }
            }
        }
        .controlSize(compact ? .small : .regular)
    }
}

/// Above an Instagram or Fansly page while the AI uses that account (and for two minutes after).
struct AgentAccountBar: View {
    let profileID: UUID
    let label: String
    @State private var activity = AgentActivity.shared

    var body: some View {
        let lane = InstagramProfiles.lane(profileID)
        let task = activity.tasks.last { $0.lane == lane }
        if task != nil || activity.pauses[lane] != nil || activity.recentLanes.contains(lane) {
            AgentPauseBar(lane: lane, label: label,
                          step: task.map { t in activity.history.jobs.first { $0.id == t.id }?.steps.last?.text ?? "The AI is using \(label)" }
                              ?? "The AI used \(label) just now",
                          watch: task.map { t in { activity.selectedID = t.id; AgentWindowController.shared.show() } })
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.10))
            Divider()
        }
    }
}

/// How many tasks are running. Left of the background task pill; not shown when nothing runs.
struct AgentCountBadge: View {
    let height: CGFloat
    let font: Font
    @State private var activity = AgentActivity.shared
    @State private var showCard = false
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        let idle = activity.pauses.values.filter { p in !activity.tasks.contains { $0.lane == p.lane } }.count
        let count = activity.tasks.count + idle
        if count > 0 {
            let paused = !activity.pauses.isEmpty
            Button {
                hoverTask?.cancel()
                showCard.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: paused ? "pause.fill" : "sparkles").font(.system(size: 9, weight: .bold))
                    Text("\(count)").font(font).monospacedDigit()
                }
                .padding(.horizontal, 8)
                .frame(height: height)
                .background(Capsule().fill((paused ? Color.orange : Color.accentColor).opacity(0.18)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(paused ? "\(count) AI tasks, some paused" : "\(count) AI tasks running")
            .onHover { hover($0) }
            .popover(isPresented: $showCard, arrowEdge: .bottom) {
                AgentTasksCard(close: { showCard = false }).onHover { hover($0) }
            }
        }
    }

    /// The card stays open while the pointer is on it, or while a pause is waiting for a note.
    private func hover(_ inside: Bool) {
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(inside ? 300 : 500))
            if Task.isCancelled { return }
            if inside { showCard = true } else if activity.pauses.isEmpty { showCard = false }
        }
    }
}

/// One row per task: a still of its page, what it is doing, and Pause.
struct AgentTasksCard: View {
    let close: () -> Void
    @State private var activity = AgentActivity.shared

    var body: some View {
        let idle = activity.pauses.values.filter { p in !activity.tasks.contains { $0.lane == p.lane } }.sorted { $0.label < $1.label }
        VStack(alignment: .leading, spacing: 12) {
            ForEach(activity.tasks) { task in
                HStack(alignment: .top, spacing: 10) {
                    Button { open(task) } label: { AgentThumbnail(task: task) }.buttonStyle(.plain).help("Open the live page")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(task.label).font(.callout.weight(.semibold))
                        Text(activity.history.jobs.first { $0.id == task.id }?.steps.last?.text ?? "Starting…")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        if task.handoff != nil {
                            Button("Show What It Needs") { open(task) }.controlSize(.small)
                        } else {
                            AgentPauseBar(lane: task.lane, label: task.label, compact: true)
                        }
                    }
                    .frame(width: 230, alignment: .leading)
                }
            }
            ForEach(idle) { p in AgentPauseBar(lane: p.lane, label: p.label, compact: true).frame(width: 400) }
        }
        .padding(12)
    }

    private func open(_ task: AgentTask) {
        close()
        activity.selectedID = task.id
        if let tab = task.handoff?.tabID { AgentDesk.showHandoffTab(tab); MainWindow.show() }
        else { AgentWindowController.shared.show() }
    }
}

/// A still of one task's page, once every two seconds, only while it is on screen.
private struct AgentThumbnail: View {
    let task: AgentTask
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06))
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Text("Waiting for the page…").font(.caption2).foregroundStyle(.secondary) }
        }
        .frame(width: 160, height: 116)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .task {
            while !Task.isCancelled {
                task.page?.someoneIsLooking()
                if let shot = await task.page?.snapshotImage(width: 320) { image = shot }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// Settings → AI on Websites. The switches are `AgentRules`; they count at once.
struct AgentSettings: View {
    @AppStorage(AgentRules.Key.on) private var on = true
    @AppStorage(AgentRules.Key.press) private var press = true
    @AppStorage(AgentRules.Key.chats) private var chats = true
    @AppStorage(AgentRules.Key.glide) private var glide = true
    @AppStorage(AgentRules.Key.wobble) private var wobble = true
    @AppStorage(AgentRules.Key.pauses) private var pauses = true
    @AppStorage(AgentRules.Key.letters) private var letters = true
    @AppStorage(AgentRules.Key.scroll) private var scroll = true
    @AppStorage(AgentRules.Key.slow) private var slow = false
    @AppStorage(AgentRules.Key.covered) private var covered = true
    @AppStorage(AgentRules.Key.pages) private var pages = AgentJob.maxActive

    private var chosen: AgentRules {
        AgentRules(on: on, press: press, chats: chats, glide: glide, wobble: wobble, pauses: pauses, letters: letters, scroll: scroll,
                   slow: slow, covered: covered, pages: pages)
    }

    var body: some View {
        SettingsForm(section: "AI on Websites") {
            Section {
                StudioSectionHeader(section: "AI on Websites")
            }
            Section {
                SettingToggle(SettingsIndex.aiWeb, isOn: $on)
                Group {
                    SettingToggle(SettingsIndex.aiWebPress, isOn: $press)
                    SettingToggle(SettingsIndex.aiWebChats, isOn: $chats)
                }
                .disabled(!on)
            } header: {
                SettingsHeader(SettingsIndex.aiWeb)
            } footer: {
                SettingHelp("On Instagram, the AI never follows or sends by itself. That always waits for your Send button, whatever you choose here.")
            }
            Section {
                Group {
                    SettingToggle(SettingsIndex.aiWebGlide, isOn: $glide)
                    SettingToggle(SettingsIndex.aiWebWobble, isOn: $wobble).disabled(!glide)
                    SettingToggle(SettingsIndex.aiWebPauses, isOn: $pauses)
                    SettingToggle(SettingsIndex.aiWebLetters, isOn: $letters)
                    SettingToggle(SettingsIndex.aiWebScroll, isOn: $scroll)
                    SettingToggle(SettingsIndex.aiWebSlow, isOn: $slow)
                }
                .disabled(!on || !press)
            } header: {
                SettingsHeader(SettingsIndex.aiWebGlide)
            } footer: {
                SettingHelp("These work the same on every website, Instagram too, also after you press Send there.")
            }
            Section {
                SettingToggle(SettingsIndex.aiWebCovered, isOn: $covered)
                    .disabled(!on || !press)
                VStack(alignment: .leading, spacing: 4) {
                    Picker(SettingsIndex.aiWebPages.title, selection: $pages) {
                        ForEach(1...AgentJob.maxActive, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    SettingHelp(SettingsIndex.aiWebPages)
                }
                .disabled(!on)
                Button("Use Recommended Settings") {
                    for key in AgentRules.Key.all { UserDefaults.standard.removeObject(forKey: key) }
                }
                .disabled(chosen == AgentRules())
            } header: { SettingsHeader(SettingsIndex.aiWebCovered) }
        }
        .onChange(of: chosen) { _, r in
            AppLog.write("settings: AI on Websites on=\(r.on) click=\(r.press) chats=\(r.chats) glide=\(r.glide) wobble=\(r.wobble) pauses=\(r.pauses) letters=\(r.letters) scroll=\(r.scroll) slow=\(r.slow) covered=\(r.covered) pages=\(r.pages)")
        }
    }
}
