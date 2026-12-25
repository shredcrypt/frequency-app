import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Fanvue sign-in: opens fanvue.com's real login page in your default browser (official OAuth).
@MainActor
@Observable
final class FanvueLogin {
    static let shared = FanvueLogin()
    var status: String?

    static func start(model: AppModel) {
        shared.status = "Opening Fanvue sign-in in your browser…"
        Task {
            do {
                let r = try await model.core.call("fanvue.login", ["space": "work"]) as? [String: Any]
                if let s = r?["url"] as? String, let url = URL(string: s) { AppModel.shared.openLink(url) }
                shared.status = "Finish signing in in your browser…"
            } catch { shared.status = "Fanvue: \(error.localizedDescription)" }
        }
    }

    func finished(_ d: [String: Any]) {
        if d["ok"] as? Bool == true {
            status = "Signed in to Fanvue as \(d["name"] as? String ?? "you") ✓"
            NSApp.activate(ignoringOtherApps: true)
        } else {
            status = d["error"] as? String ?? "Fanvue sign-in didn't finish. Sign in again."
        }
    }

    /// The one line the sign-in card shows. A sign-in that's underway replaces the older reason.
    static func notice(fallback: String) -> String {
        if let s = shared.status, !s.isEmpty, !s.hasPrefix("Signed in to Fanvue") { return s }
        return fallback
    }
}

// MARK: - Post scheduler (same flow as the old Fanvue app: one post a day at the same time)

struct ScheduleItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    var caption = ""
    var captioning = false
    var phase = ""   // uploading / processing / scheduling / done / failed
    var error = ""
}

@MainActor
@Observable
final class FanvueScheduler {
    static let shared = FanvueScheduler()
    var items: [ScheduleItem] = []
    /// The chosen wall-clock time is stored as hour and minute, not as an instant. Changing time
    /// zone therefore keeps "16:30" at 16:30 where the person is.
    private var postHour = 16
    private var postMinute = 30
    var startDate = ScheduleTime.startOfDay(dayOffset: 1)
    var time: Date {
        get { ScheduleTime.next(hour: postHour, minute: postMinute, after: startDate) }
        set {
            let hm = ScheduleTime.hourMinute(of: newValue)
            postHour = hm.hour
            postMinute = hm.minute
        }
    }
    var audience = "subscribers"
    var aiCaptions = true
    var sharedCaption = ""
    var running = false
    var summary = ""
    var accountID: Int64?

    func add(_ urls: [URL]) {
        let ok = urls.filter { ["jpg", "jpeg", "png", "heic", "webp", "gif", "mp4", "mov", "m4v"].contains($0.pathExtension.lowercased()) }
        items += ok.map { ScheduleItem(url: $0) }
        if aiCaptions { captionMissing() }
    }

    func remove(_ id: UUID) { items.removeAll { $0.id == id } }

    func move(_ id: UUID, by d: Int) {
        guard let i = items.firstIndex(where: { $0.id == id }), items.indices.contains(i + d) else { return }
        items.swapAt(i, i + d)
    }

    /// When each item goes out: start day + i days, at the chosen time (your local time). The
    /// calendar does the day arithmetic, so a daylight-saving change keeps the same wall clock.
    func publishDate(_ index: Int) -> Date {
        ScheduleTime.next(hour: postHour, minute: postMinute, dayOffset: index, after: startDate)
    }

    /// Captions one by one with Mistral (images are shrunk to 1536 px first so uploads stay small).
    func captionMissing() {
        Task {
            for item in items where item.caption.isEmpty && !item.captioning && FanvueScheduler.isImage(item.url) {
                await caption(item.id)
            }
        }
    }

    func caption(_ id: UUID) async {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].captioning = true
        items[i].error = ""
        defer { if let j = items.firstIndex(where: { $0.id == id }) { items[j].captioning = false } }
        guard let small = Self.downscaled(items[i].url) else {
            items[i].error = "Couldn't read that image"
            return
        }
        defer { try? FileManager.default.removeItem(at: small) }
        do {
            let text = try await AppModel.shared.core.call("fanvue.caption", ["path": small.path]) as? String ?? ""
            if let j = items.firstIndex(where: { $0.id == id }) { items[j].caption = text }
        } catch {
            if let j = items.firstIndex(where: { $0.id == id }) { items[j].error = error.localizedDescription }
        }
    }

    func schedule() {
        guard let acct = accountID ?? AppModel.shared.accounts.first(where: { $0.network == "fanvue" })?.id else {
            summary = "Sign in to Fanvue first (Settings → Accounts → Fanvue…)"
            return
        }
        running = true
        summary = ""
        let payload: [[String: Any]] = items.enumerated().map { i, it in
            ["path": it.url.path, "caption": aiCaptions ? it.caption : sharedCaption,
             "publish_at": Int64(publishDate(i).timeIntervalSince1970 * 1000)]
        }
        for i in items.indices { items[i].phase = "waiting"; items[i].error = "" }
        Task {
            do { _ = try await AppModel.shared.core.call("fanvue.schedule", ["account_id": acct, "audience": audience, "items": payload]) }
            catch { running = false; summary = error.localizedDescription }
        }
    }

    /// Progress events from the engine.
    func progress(_ d: [String: Any]) {
        if d["finished"] as? Bool == true {
            running = false
            let failed = items.filter { $0.phase == "failed" }.count
            let done = items.filter { $0.phase == "done" }.count
            summary = failed == 0 ? "Scheduled \(done) post\(done == 1 ? "" : "s") on Fanvue ✓ (Fanvue publishes them, even if your Mac is off)"
                                  : "Scheduled \(done), \(failed) failed — see the red notes"
            if failed == 0 { items.removeAll() }
            return
        }
        guard let i = (d["index"] as? NSNumber)?.intValue, items.indices.contains(i) else { return }
        items[i].phase = d["phase"] as? String ?? ""
        items[i].error = d["error"] as? String ?? ""
    }

    static func isImage(_ u: URL) -> Bool { ["jpg", "jpeg", "png", "heic", "webp", "gif"].contains(u.pathExtension.lowercased()) }

    /// A 1536-px JPEG copy for captioning (ImageIO never decodes the full-size bitmap).
    static func downscaled(_ url: URL) -> URL? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                   kCGImageSourceCreateThumbnailWithTransform: true,
                                                                   kCGImageSourceThumbnailMaxPixelSize: 1536] as CFDictionary)
        else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("fv-cap-\(UUID().uuidString).jpg")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out : nil
    }
}

/// A window that exists only while open (no memory used otherwise).
@MainActor
final class FanvueSchedulerWindow: NSObject, NSWindowDelegate {
    static let shared = FanvueSchedulerWindow()
    private var window: NSWindow?

    static func show() { shared.show() }

    func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = NSWindow(contentViewController: NSHostingController(rootView: FanvueSchedulerView().environment(AppModel.shared)))
        w.title = "Schedule Fanvue Posts"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(NSSize(width: 760, height: 640))
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async {
            self.window?.contentViewController = nil
            self.window = nil
            MemoryTrim.soon()
        }
    }
}

struct FanvueSchedulerView: View {
    @Environment(AppModel.self) private var model
    @State private var s = FanvueScheduler.shared
    @State private var dropping = false

    var body: some View {
        @Bindable var s = s
        VStack(spacing: 0) {
            Form {
                Section {
                    let accounts = model.accounts.filter { $0.network == "fanvue" }
                    if accounts.count > 1 {
                        Picker("Account", selection: $s.accountID) {
                            ForEach(accounts) { a in Text(a.displayName).tag(Optional(a.id)) }
                        }
                    }
                    DatePicker("First day", selection: $s.startDate, displayedComponents: .date)
                    DatePicker("Post time (each day)", selection: $s.time, displayedComponents: .hourAndMinute)
                    Picker("Who sees it", selection: $s.audience) {
                        Text("Subscribers").tag("subscribers")
                        Text("Followers & subscribers").tag("followers-and-subscribers")
                    }
                    Toggle("AI captions (Mistral, your caption style)", isOn: $s.aiCaptions)
                        .onChange(of: s.aiCaptions) { _, on in if on { s.captionMissing() } }
                    if !s.aiCaptions { TextField("Caption for every post (optional)", text: $s.sharedCaption) }
                } footer: {
                    Text("Files post in order: one a day at the same time, from the first day. Fanvue publishes them itself, so your Mac can be off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(height: 290)

            if s.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text("Drop photos or videos here").font(.headline)
                    Button("Choose Files…") { pick() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(dropping ? Color.accentColor.opacity(0.08) : .clear)
            } else {
                List {
                    ForEach(Array(s.items.enumerated()), id: \.element.id) { i, item in
                        ScheduleRow(item: item, date: s.publishDate(i), aiCaptions: s.aiCaptions).snooped(8, keepsState: true)
                    }
                }
            }
            Divider()
            HStack {
                Button("Add Files…") { pick() }.disabled(s.running)
                Text(s.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if s.running { ProgressView().controlSize(.small) }
                Button("Schedule \(s.items.count) Post\(s.items.count == 1 ? "" : "s")") { s.schedule() }
                    .buttonStyle(.borderedProminent)
                    .disabled(s.items.isEmpty || s.running || s.items.contains { $0.captioning })
            }
            .padding(12)
        }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { s.add([url]) } }
                }
            }
            return true
        }
    }

    private func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.image, .movie]
        if p.runModal() == .OK { s.add(p.urls) }
    }
}

private struct ScheduleRow: View {
    let item: ScheduleItem
    let date: Date
    let aiCaptions: Bool
    @State private var s = FanvueScheduler.shared
    @State private var thumb: NSImage?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let thumb { Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill) }
                else { Image(systemName: "film").foregroundStyle(.secondary) }
            }
            .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(date.formatted(date: .abbreviated, time: .shortened)).font(.callout.weight(.semibold))
                    Text(item.url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    phaseView
                }
                if aiCaptions {
                    HStack {
                        TextField(item.captioning ? "Writing caption…" : "Caption", text: Binding(
                            get: { s.items.first { $0.id == item.id }?.caption ?? "" },
                            set: { v in if let i = s.items.firstIndex(where: { $0.id == item.id }) { s.items[i].caption = v } }),
                            axis: .vertical)
                            .lineLimit(1...3).disabled(item.captioning)
                        if item.captioning { ProgressView().controlSize(.small) }
                        else if FanvueScheduler.isImage(item.url) {
                            Button { Task { await s.caption(item.id) } } label: { Image(systemName: "sparkles") }
                                .buttonStyle(.borderless).help("New caption")
                        }
                    }
                }
                if !item.error.isEmpty { Text(item.error).font(.caption).foregroundStyle(.red).lineLimit(3) }
            }
            VStack {
                Button { s.move(item.id, by: -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless)
                Button { s.move(item.id, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless)
            }
            Button { s.remove(item.id) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.borderless).disabled(s.running)
        }
        .padding(.vertical, 4)
        .task(id: item.url) {
            thumb = FanvueScheduler.isImage(item.url)
                ? await Thumbnails.shared.thumbnail(path: item.url.path, maxPixel: 160)
                : await Thumbnails.shared.videoFrame(path: item.url.path, maxPixel: 160)
        }
    }

    @ViewBuilder private var phaseView: some View {
        switch item.phase {
        case "uploading", "processing", "scheduling", "waiting":
            HStack(spacing: 4) { ProgressView().controlSize(.mini); Text(item.phase.capitalized).font(.caption) }
        case "done": Label("Scheduled", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        case "failed": Label("Failed", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
        default: EmptyView()
        }
    }
}

// MARK: - Settings → Fanvue

struct FanvueSettings: View {
    @Environment(AppModel.self) private var model
    @State private var hasApp = false
    @State private var hasMistral = false
    @State private var mistralKey = ""
    @State private var prompt = ""
    @State private var status = ""
    @State private var loaded = false

    var body: some View {
        SettingsForm(section: "Fanvue") {
            Section {
                StudioSectionHeader(section: "Fanvue")
            }
            Section {
                let accounts = model.accounts.filter { $0.network == "fanvue" }
                if accounts.isEmpty {
                    Text(hasApp ? "Not signed in yet." : "Needs your own Fanvue app first. The steps are in docs/fanvue-setup.md in the Frequency folder.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(accounts) { a in LabeledContent(a.displayName, value: a.state == "connected" ? "Connected ✓" : a.stateDetail.isEmpty ? a.state : a.stateDetail) }
                }
                HStack {
                    Button(accounts.isEmpty ? "Sign in to Fanvue…" : "Sign in again…") { FanvueLogin.start(model: model) }
                    Button("Schedule Posts…") { FanvueSchedulerWindow.show() }
                }
                if let s = FanvueLogin.shared.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            } header: { SettingsHeader(SettingsIndex.fanvueAccount) }
            Section {
                LabeledContent("Mistral key", value: hasMistral ? "Saved ✓" : "Not set")
                HStack {
                    SecureField("Replace Mistral API key", text: $mistralKey)
                    Button("Save") {
                        Task {
                            do { _ = try await model.core.call("fanvue.setMistralKey", ["key": mistralKey]); hasMistral = !mistralKey.isEmpty; mistralKey = ""; status = "Saved" }
                            catch { status = error.localizedDescription }
                        }
                    }.disabled(mistralKey.isEmpty)
                }
                StudioTextEditor(text: $prompt, height: 160)
                    .onChange(of: prompt) { _, v in if loaded { Task { _ = try? await model.core.call("fanvue.setCaptionPrompt", ["prompt": v]) } } }
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            } header: { SettingsHeader(SettingsIndex.fanvueCaptions) } footer: {
                Text("The style Mistral writes captions in. Edit it any time. AI chat replies for Fanvue are in Settings → AI.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task {
            if let r = try? await model.core.call("fanvue.status") as? [String: Any] {
                hasApp = r["has_app"] as? Bool ?? false
                hasMistral = r["has_mistral"] as? Bool ?? false
                prompt = r["caption_prompt"] as? String ?? ""
            }
            loaded = true
        }
    }
}
