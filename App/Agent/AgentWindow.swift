import AppKit
import SwiftUI
import WebKit

// The background task pill (always in the toolbar), its hover preview, and the "Background task" window.
// The window opens when the pill is clicked, or by itself when a task needs the person ("your turn"):
// then it shows the live page they can click and type in. Otherwise neither it nor the preview can
// change what the job is doing.

// MARK: - Window

/// A normal titled window (not a panel), so ⌘` cycles to it like any other Frequency window and it
/// shows in the Window menu. It exists only while open: closing it frees the views and hands the
/// page back to its invisible home.
@MainActor
final class AgentWindowController: NSObject, NSWindowDelegate {
    static let shared = AgentWindowController()
    private var window: NSWindow?

    var isOpen: Bool { window != nil }

    /// The pill and the "needs you" notification. While a task waits for you in a tab, that tab
    /// is the one place to finish the step, so this goes there instead of opening a second view.
    func showWhereNeeded() {
        if let id = AgentActivity.shared.tasks.lazy.compactMap({ $0.handoff?.tabID }).first, BrowserModel.shared.tabs.contains(where: { $0.id == id }) {
            AgentDesk.showHandoffTab(id)
            MainWindow.show()
            return
        }
        show()
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = makeWindow()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// "Your turn": the window comes up in front without taking the keyboard from the app you are in.
    func presentForHandoff() {
        let w = window ?? makeWindow()
        w.title = "Your turn"
        if w.isMiniaturized { w.deminiaturize(nil) }
        if w.contentLayoutRect.width < 960 || w.contentLayoutRect.height < 720 {
            w.setContentSize(NSSize(width: 960, height: 720))
            w.center()
        }
        // The test app's own check keeps it off the screen.
        if AppHome.isTestApp(AppHome.bundleID), (CommandLine.arguments.contains("--check-popup") || CommandLine.arguments.contains("--check-agent-tasks")) {
            // macOS moves a window with a title bar back onto the display when it is shown, so off the screen is not
            // enough: it is see-through too, and lets clicks pass.
            w.alphaValue = 0
            w.ignoresMouseEvents = true
            w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        }
        // A hidden app (⌘H) shows no windows at all until it is unhidden; this does not take the keyboard.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        w.orderFrontRegardless()
        AppLog.write("agent: showed the page for you to finish (keyboard left where it was)")
    }

    /// Done, closed or timed out: close the window if it only came up to ask.
    func handoffEnded(closeWindow: Bool) {
        window?.title = "Background task"
        if closeWindow { window?.close() }
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingController(rootView: AgentWindowView().snooped(12, keepsState: true))
        let w = NSWindow(contentViewController: host)
        w.title = "Background task"
        w.identifier = NSUserInterfaceItemIdentifier("agent-task")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.minSize = NSSize(width: 520, height: 420)
        w.setContentSize(NSSize(width: 860, height: 640))
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        AppLog.write("agent: background task window opened")
        return w
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        // Closing this window ends the wait only when the page was in it. A wait in a tab goes on:
        // the tab is where the step is finished.
        for t in AgentActivity.shared.tasks where t.handoff?.tabID == nil { t.handoff?.finish(.closed) }
        AppLog.write("agent: background task window closed")
        // Drop the views on the next turn (AppKit is still using the window right now). Dropping them
        // puts the page back offscreen; the job keeps running either way.
        DispatchQueue.main.async {
            closing.contentViewController = nil
            closing.delegate = nil
            Task { @MainActor in MemoryTrim.soon() }
        }
    }
}

/// Holds the agent's web view while the window is open. The page keeps its normal 1100×800 layout
/// (page zoom shrinks it to fit), and a shield on top swallows clicks and scrolls so looking at it can
/// never change what the job does.
final class AgentViewerView: NSView {
    weak var page: AgentPage?
    private let shield = AgentShield()
    /// True on "your turn": the page takes clicks and typing, at its normal size.
    var interactive = false { didSet { shield.isHidden = interactive; needsLayout = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        addSubview(shield)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func host(_ web: NSView) {
        addSubview(web, positioned: .below, relativeTo: shield)
        needsLayout = true
    }

    // SwiftUI makes this view at 0×0 and sizes it afterwards. A size change does not ask AppKit for a
    // new layout by itself, so without these the page stayed 0×0 and "Your turn" showed an empty box.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        shield.frame = bounds
        guard let web = page?.web, web.superview === self, bounds.width > 20, bounds.height > 20 else { return }
        if interactive {
            web.pageZoom = 1
            web.frame = bounds
            return
        }
        let scale = min(bounds.width / 1100, bounds.height / 800)
        let size = NSSize(width: 1100 * scale, height: 800 * scale)
        web.pageZoom = scale
        web.frame = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                           width: size.width, height: size.height)
    }
}

private final class AgentShield: NSView {
    // A hidden shield must not catch clicks: this override replaced AppKit's own hidden check, so on
    // "Your turn" every click on the page was swallowed.
    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override var acceptsFirstResponder: Bool { false }
}

private struct AgentLiveHost: NSViewRepresentable {
    let page: AgentPage?
    var interactive = false

    func makeNSView(context: Context) -> AgentViewerView {
        let view = AgentViewerView(frame: .zero)
        view.interactive = interactive
        page?.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: AgentViewerView, context: Context) {}

    static func dismantleNSView(_ nsView: AgentViewerView, coordinator: ()) {
        nsView.page?.detach(from: nsView)
    }
}

private struct AgentWindowView: View {
    @State private var activity = AgentActivity.shared

    var body: some View {
        VStack(spacing: 0) {
            if activity.tasks.count > 1 {
                Picker("Task", selection: Binding(get: { activity.shown?.id ?? 0 }, set: { activity.selectedID = $0 })) {
                    ForEach(activity.tasks) { t in
                        Text(t.label + (t.handoff != nil ? " (needs you)" : activity.pauses[t.lane] != nil ? " (paused)" : "")).tag(t.id)
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
                .padding([.horizontal, .top], 16)
            }
            if let handoff = activity.shown?.handoff, let tab = handoff.tabID {
                AgentTabHandoffView(handoff: handoff, tabID: tab)
            } else if let task = activity.shown, let handoff = task.handoff {
                AgentHandoffView(handoff: handoff, page: task.page, pageVersion: task.pageVersion)
            } else {
                watching
            }
        }
    }

    /// The task on show, running or finished.
    private var record: AgentJobRecord? {
        activity.shown.flatMap { t in activity.history.jobs.first { $0.id == t.id } } ?? activity.history.latest
    }

    private var watching: some View {
        VStack(alignment: .leading, spacing: 12) {
            TimelineView(.periodic(from: .now, by: activity.isRunning ? 3600 : 30)) { context in
                Text(AgentSummary.headline(record, now: context.date))
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            if let task = activity.shown {
                AgentPauseBar(lane: task.lane, label: task.label, compact: true)
            } else {
                ForEach(activity.pauses.values.sorted { $0.label < $1.label }) { p in
                    AgentPauseBar(lane: p.lane, label: p.label, compact: true)
                }
            }
            ZStack {
                if let task = activity.shown, let page = task.page, !page.adopted {
                    AgentLiveHost(page: page).id("\(task.id)-\(task.pageVersion)")
                } else if activity.livePage?.adopted == true {
                    Text("The task is reading the page in your tab.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !activity.isRunning, let data = activity.lastSnapshot, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Text(activity.isRunning || activity.history.latest == nil ? "No page to show yet." : "No picture of the page was kept.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            AgentStepLog(history: activity.history, job: record)
                .frame(height: 150)
        }
        .padding(16)
    }
}

/// "Your turn": the message, the live page, a note back, and Done.
private struct AgentHandoffView: View {
    @Bindable var handoff: AgentHandoff
    let page: AgentPage?
    let pageVersion: Int
    @State private var lock = AppLock.shared
    @State private var downloads = BrowserDownloads.shared
    /// The newest file when this turn began: only one saved after it is shown.
    @State private var earlier = BrowserDownloads.shared.items.first?.id

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(handoff.message)
                .font(.headline)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if lock.locked {
                Text("Frequency is locked. Unlock it in the main window, then do this here.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AgentLiveHost(page: page, interactive: true)
                    .id("\(handoff.id)-\(pageVersion)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let file = downloads.items.first, file.id != earlier {
                    Label(file.text, systemImage: file.symbol)
                        .font(.callout)
                }
                AgentNotePictureRow(pictures: handoff.pictures)
                HStack(spacing: 8) {
                    AgentNoteField(text: $handoff.note, pictures: handoff.pictures)
                        .textFieldStyle(.roundedBorder)
                    Button("Done") { handoff.finish(.done) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
    }
}

/// "Your turn" while the page is a tab in the main window: the same message, a way to that tab,
/// a note back and Done. No page here, so there is only ever one copy of it.
private struct AgentTabHandoffView: View {
    @Bindable var handoff: AgentHandoff
    let tabID: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(handoff.message)
                .font(.headline)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("The page is open as a tab in the main Frequency window. Finish the step there, then press Done (here or on the bar above that tab).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Show the Tab") {
                AgentDesk.showHandoffTab(tabID)
                MainWindow.show()
            }
            Spacer(minLength: 0)
            AgentNotePictureRow(pictures: handoff.pictures)
            HStack(spacing: 8) {
                AgentNoteField(text: $handoff.note, pictures: handoff.pictures)
                    .textFieldStyle(.roundedBorder)
                Button("Done") { handoff.finish(.done) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
    }
}

private struct AgentStepLog: View {
    let history: AgentHistory
    let job: AgentJobRecord?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if let job {
                    ForEach(Array(job.steps.enumerated()), id: \.offset) { _, step in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(step.at.formatted(date: .omitted, time: .standard))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(step.text).font(.callout)
                            Spacer(minLength: 0)
                        }
                    }
                    if case .failed(let reason) = job.outcome {
                        Text("Ended: \(job.label) \(reason)")
                            .font(.callout.weight(.medium))
                    }
                    let earlier = history.jobs.reversed().filter { $0.id != job.id && !$0.isRunning }
                    if !earlier.isEmpty {
                        Divider().padding(.vertical, 4)
                        Text("Earlier").font(.caption).foregroundStyle(.secondary)
                        ForEach(earlier) { old in
                            Text(AgentSummary.headline(old, now: Date())).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Steps show here while a task runs.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}

// MARK: - Hover preview

/// A small card under the pill: a still of the page (refreshed once a second, only while this card is
/// open) and the full text of what is happening.
struct AgentPreviewCard: View {
    @State private var activity = AgentActivity.shared
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Text(activity.isRunning ? "Waiting for the page…" : "No picture of the page")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 90)
                }
            }
            .frame(width: 320)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            TimelineView(.periodic(from: .now, by: activity.isRunning ? 3600 : 30)) { context in
                Text(AgentSummary.headline(activity.history.latest, now: context.date))
                    .font(.callout)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Click to open the live window.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        // Runs only while the card is on screen; stops by itself when it closes.
        .task {
            if let data = activity.lastSnapshot { image = NSImage(data: data) }
            while !Task.isCancelled {
                if activity.isRunning, let page = activity.livePage {
                    page.someoneIsLooking()
                    if let shot = await page.snapshotImage(width: 320) { image = shot }
                } else if let data = activity.lastSnapshot {
                    image = NSImage(data: data)
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

// MARK: - The pill

/// Always in the toolbar, left of the ⌘J pill. Hover shows a preview; click opens the window.
struct AgentTaskPill: View {
    let height: CGFloat
    let font: Font

    @State private var activity = AgentActivity.shared
    @State private var showPreview = false
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        TimelineView(.periodic(from: .now, by: activity.isRunning ? 3600 : 30)) { context in
            let pill = AgentSummary.pill(activity.history, now: context.date)
            Button {
                hoverTask?.cancel()
                showPreview = false
                AgentWindowController.shared.showWhereNeeded()
            } label: {
                HStack(spacing: 5) {
                    if pill.tone == .running || pill.tone == .failed {
                        Circle().fill(pill.tone == .failed ? Color.orange : Color.accentColor)
                            .frame(width: 6, height: 6)
                    }
                    Text(pill.text)
                        .font(font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 140, alignment: .leading)
                        .snooped(9)
                }
                .foregroundStyle(pill.tone == .idle || pill.tone == .done ? Color.secondary : Color.primary)
                .padding(.horizontal, 10)
                .frame(height: height)
                .background(Capsule().fill(fill(pill.tone)))
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("Background task: \(pill.text)")
            .onHover { inside in hover(inside) }
            .popover(isPresented: $showPreview, arrowEdge: .bottom) { AgentPreviewCard() }
        }
    }

    private func fill(_ tone: AgentSummary.Tone) -> Color {
        switch tone {
        case .running: return Color.accentColor.opacity(0.16)
        case .failed: return Color.orange.opacity(0.16)
        default: return Color.primary.opacity(0.07)
        }
    }

    /// Opens after a short pause, closes shortly after the pointer leaves, so passing over it does nothing.
    private func hover(_ inside: Bool) {
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(inside ? 400 : 200))
            if Task.isCancelled { return }
            showPreview = inside && !AgentWindowController.shared.isOpen
        }
    }
}
