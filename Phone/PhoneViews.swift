import AVFoundation
import SwiftUI

struct PhoneRoot: View {
    @Environment(PhoneStore.self) private var store
    var body: some View {
        if store.pairing == nil { PairView() } else { MainView() }
    }
}

// MARK: - Main: tabs across the top, like Frequency on the Mac

struct MainView: View {
    @Environment(PhoneStore.self) private var store
    @State private var nav = PhoneNav.shared
    @State private var showSettings = false
    @AppStorage("fansly.on") private var fanslyOn = true

    private var tabs: [String] {
        var t = [""] + store.networks
        if fanslyOn, !t.contains("fansly") { t.append("fansly") }
        return t
    }

    var body: some View {
        NavigationStack(path: $nav.path) {
            VStack(spacing: 0) {
                StatusCard()
                TabStrip(tabs: tabs, selected: $nav.tab)
                Divider()
                if nav.tab == "fansly" {
                    FanslyTab()
                } else if nav.tab == "fanvue" && !store.macOnline && FanvueDirect.shared.ready {
                    FanvueDirectList()
                } else {
                    ChatList(tab: nav.tab)
                }
            }
            .navigationTitle(nav.tab.isEmpty ? "Frequency" : Networks.name(nav.tab))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .navigationDestination(for: Int64.self) { id in ChatView(chatID: id) }
            .sheet(isPresented: $showSettings) { PhoneSettingsView() }
        }
        .onChange(of: nav.tab) { _, t in store.selectedTab = t; if t != "fansly" { store.loadChats(tab: t) } }
    }
}

/// Shown only when something needs you: what happened, in plain words, and what to do.
struct StatusCard: View {
    @Environment(PhoneStore.self) private var store
    @State private var pairAgain = false
    var body: some View {
        let mac = store.macName.isEmpty ? "your Mac" : store.macName
        switch store.linkState {
        case .ok, .notPaired:
            EmptyView()
        case .connecting:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Connecting to \(mac)…").font(.subheadline).foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
        case .noInternet:
            card(icon: "wifi.slash", title: "No internet", text: "Frequency will reconnect by itself when you're back online.") {
                Button("Try Again") { store.retry() }.buttonStyle(.borderedProminent)
            }
        case .macAway:
            card(icon: "laptopcomputer.slash", title: "Can't reach \(mac)",
                 text: "Check that \(mac) is awake and Frequency is open on it.\n\nPairing code on this iPhone: \(store.pairingTag). On the Mac, Frequency → Settings → iPhone must show the same code. If it doesn't, tap Pair Again.") {
                HStack {
                    Button("Try Again") { store.retry() }.buttonStyle(.borderedProminent)
                    Button("Pair Again") { pairAgain = true }.buttonStyle(.bordered)
                }
            }
            .sheet(isPresented: $pairAgain) { RePairSheet() }
        }
    }

    private func card<B: View>(icon: String, title: String, text: String, @ViewBuilder buttons: () -> B) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.headline)
            Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            buttons()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12).padding(.top, 6)
    }
}

/// Scan the Mac's code again (replaces the old pairing).
struct RePairSheet: View {
    @Environment(PhoneStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("On your Mac: Frequency → Settings → iPhone → Show Pairing Code. Then scan it here.")
                    .multilineTextAlignment(.center).padding(.horizontal)
                Button("Scan Pairing Code") { scanning = true }.buttonStyle(.borderedProminent).controlSize(.large)
                PasteButton(payloadType: String.self) { items in
                    if let s = items.first, let p = Link.Pairing(qr: s) { store.pair(p); dismiss() } else { error = "That isn't a Frequency pairing code." }
                }
                if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            }
            .padding(.top, 30).frame(maxHeight: .infinity, alignment: .top)
            .navigationTitle("Pair Again").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .sheet(isPresented: $scanning) {
                QRScanner { code in
                    scanning = false
                    if let p = Link.Pairing(qr: code) { store.pair(p); dismiss() } else { error = "That isn't a Frequency pairing code." }
                }.ignoresSafeArea()
            }
        }
    }
}

struct TabStrip: View {
    @Environment(PhoneStore.self) private var store
    let tabs: [String]
    @Binding var selected: String
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tabs, id: \.self) { t in
                    let unread = (store.chats[t] ?? []).reduce(0) { $0 + ($1.unread > 0 ? 1 : 0) }
                    Button { selected = t } label: {
                        HStack(spacing: 5) {
                            if !t.isEmpty { Image(systemName: Networks.symbol(t)).font(.caption) }
                            Text(t.isEmpty ? "All" : Networks.name(t)).font(.subheadline.weight(selected == t ? .semibold : .regular))
                            if unread > 0 && !t.isEmpty {
                                Text("\(unread)").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Networks.color(t), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(selected == t ? (t.isEmpty ? Color.accentColor : Networks.color(t)).opacity(0.18) : Color.clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }
}

// MARK: - Chat list

struct ChatList: View {
    @Environment(PhoneStore.self) private var store
    let tab: String
    var body: some View {
        let list = store.chats[tab] ?? (tab.isEmpty ? [] : (store.chats[""] ?? []).filter { $0.network == tab })
        List(list) { c in
            NavigationLink(value: c.id) { ChatRowView(chat: c) }
                .swipeActions { if c.unread > 0 { Button("Read") { store.markRead(c.id) }.tint(.blue) } }
        }
        .listStyle(.plain)
        .refreshable { store.loadChats(tab: tab) }
        .overlay {
            // When the Mac isn't connected the status card above already says so: one message, not two.
            if list.isEmpty && store.macOnline {
                ContentUnavailableView("No chats here", systemImage: "bubble.left.and.bubble.right")
            }
        }
    }
}

struct Initials: View {
    let title: String
    let network: String
    var size: CGFloat = 44
    var body: some View {
        let i = title.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
        ZStack(alignment: .bottomTrailing) {
            Circle().fill(Networks.color(network).opacity(0.85))
                .overlay(Text(i.isEmpty ? "?" : i).font(.system(size: size * 0.36, weight: .semibold)).foregroundStyle(.white))
                .frame(width: size, height: size)
            Image(systemName: Networks.symbol(network)).font(.system(size: size * 0.2, weight: .bold)).foregroundStyle(.white)
                .frame(width: size * 0.36, height: size * 0.36)
                .background(Networks.color(network), in: Circle())
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
        }
    }
}

struct ChatRowView: View {
    let chat: Link.Chat
    var body: some View {
        HStack(spacing: 12) {
            Initials(title: chat.title, network: chat.network)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(chat.title).font(.body.weight(chat.unread > 0 ? .semibold : .regular)).lineLimit(1)
                    Spacer()
                    Text(Self.time(chat.ts)).font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    if chat.hasDraft { Image(systemName: "sparkles").font(.caption).foregroundStyle(.purple) }
                    Text((chat.fromMe ? "You: " : "") + chat.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 4)
                    if chat.unread > 0 {
                        Text("\(chat.unread)").font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(Networks.color(chat.network), in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    static func time(_ ts: Int64) -> String {
        let d = Date(timeIntervalSince1970: Double(ts) / 1000)
        if Calendar.current.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.day().month(.abbreviated))
    }
}

// MARK: - Conversation

struct ChatView: View {
    @Environment(PhoneStore.self) private var store
    let chatID: Int64
    @State private var text = ""
    @State private var aiFilled: String?
    /// You changed the AI's text, and the chat has moved on since that draft.
    @State private var movedOn = false
    /// When the AI text in the box was written (seconds since 1970).
    @State private var aiWrittenAt: Double?
    @State private var sending = false
    @State private var armed = false      // Send is off for the first second (no accidental taps)
    @State private var error: String?
    @State private var viewer: Int64?
    @FocusState private var focused: Bool

    private var chat: Link.Chat? { store.chats.values.lazy.compactMap { $0.first { $0.id == chatID } }.first }
    private var list: [Link.Message] { store.messages[chatID] ?? [] }
    private var draft: Link.Draft? { store.drafts[chatID] }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if store.hasMore[chatID] == true {
                            Button("Earlier messages") { store.loadOlder(chatID) }.font(.footnote).padding(6)
                        }
                        if list.isEmpty {
                            ContentUnavailableView(store.macOnline ? "Loading messages…" : "Messages come from your Mac",
                                                   systemImage: store.macOnline ? "ellipsis.bubble" : "laptopcomputer",
                                                   description: Text(store.macOnline ? "" : "Your Mac isn't connected right now, so this chat can't load. Go back for what to do."))
                                .padding(.top, 80)
                        }
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, m in
                            if i == 0 || !Calendar.current.isDate(Self.day(m.ts), inSameDayAs: Self.day(list[i - 1].ts)) {
                                Text(ChatRowView.time(m.ts) == Self.clock(m.ts) ? "Today" : ChatRowView.time(m.ts))
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
                            }
                            Bubble(m: m, network: chat?.network ?? "", group: chat?.isGroup ?? false, open: { viewer = $0 })
                                .messageRow(m.id, newest: i == list.count - 1, space: 8)
                        }
                    }
                    .padding(.horizontal, 10).padding(.top, 8)
                    .background(NewestInView.Watcher())
                }
                .scrollDismissesKeyboard(.interactively)
                // The keyboard, the AI draft and the box below shrink this list; the newest message stays in view.
                .modifier(NewestInView(proxy: proxy, messages: list))
            }
            composer
        }
        .navigationTitle(chat?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.openChat = chatID
            store.loadMessages(chatID)
            if (chat?.unread ?? 0) > 0 { store.markRead(chatID) }
            store.requestDraft(chatID, regenerate: false)
            Task { try? await Task.sleep(for: .seconds(1)); armed = true }
        }
        .onDisappear { if store.openChat == chatID { store.openChat = nil } }
        .onChange(of: draft) { _, d in fill(d) }
        .task { // an untouched AI draft leaves the box once it is an hour old, also while the chat stays open
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                dropIfOld()
            }
        }
        .sheet(item: Binding(get: { viewer.map(ImageID.init) }, set: { viewer = $0?.id })) { v in FullImage(id: v.id) }
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if let d = draft, d.state == "drafting" {
                Label("Drafting a reply…", systemImage: "sparkles").font(.caption).foregroundStyle(.purple).frame(maxWidth: .infinity, alignment: .leading)
            } else if let d = draft, d.state == "failed" {
                Text("AI draft failed: \(d.detail)").font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            // What the Mac's check said about the AI text in the box (checked, not checked, may not fit, its
            // age, a backup, a new draft that failed): the same words as on the Mac, orange unless it fits.
            if let d = draft, d.state == "ready" || d.state == "drafting", !d.detail.isEmpty, !(aiFilled ?? "").isEmpty, text == aiFilled {
                let fine = d.detail == "checked" || d.detail.hasSuffix("· checked")
                Label(d.detail, systemImage: fine ? "checkmark.seal" : "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(fine ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if movedOn {
                Label("They wrote again or you replied since the AI draft: your text is kept, read it before sending.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }
            HStack(alignment: .bottom, spacing: 8) {
                Button { store.requestDraft(chatID, regenerate: true) } label: { Image(systemName: "sparkles").font(.title3) }
                    .tint(.purple).disabled(!store.macOnline)
                TextField(store.macOnline ? "Message" : "Mac not connected", text: $text, axis: .vertical)
                    .lineLimit(1...6).focused($focused)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                Button(action: send) {
                    if sending { ProgressView() } else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
                }
                .tint(Networks.color(chat?.network ?? ""))
                .disabled(!armed || sending || !store.macOnline || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }

    static func day(_ ts: Int64) -> Date { Date(timeIntervalSince1970: Double(ts) / 1000) }
    static func clock(_ ts: Int64) -> String { day(ts).formatted(date: .omitted, time: .shortened) }

    /// The AI draft goes into the box only if it's empty or still holds the previous AI draft. When the
    /// Mac has no draft that fits any more (they wrote again, you replied), the AI's untouched text
    /// leaves the box; text you changed stays, with a line saying the chat moved on.
    private func fill(_ d: Link.Draft?) {
        guard let d, d.state == "ready", !d.text.isEmpty else {
            if d?.text.isEmpty ?? true, !(aiFilled ?? "").isEmpty {
                if text == aiFilled { text = "" } else if !text.isEmpty { movedOn = true }
                aiFilled = nil
            }
            return
        }
        if let at = d.writtenAt, Date().timeIntervalSince1970 - at > 3600 { return } // over an hour old: never into the box
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == aiFilled {
            if text != d.text { rearm() } // new words in the box: Send waits a second, so a tap meant for before can't send them
            text = d.text; aiFilled = d.text; aiWrittenAt = d.writtenAt; movedOn = false
        }
    }

    private func rearm() {
        armed = false
        Task { try? await Task.sleep(for: .seconds(1)); armed = true }
    }

    /// An hour after it was written, the AI's untouched text leaves the box (as on the Mac); a line says why.
    private func dropIfOld() {
        guard let at = aiWrittenAt, let filled = aiFilled, text == filled, Date().timeIntervalSince1970 - at > 3600 else { return }
        text = ""; aiFilled = nil; aiWrittenAt = nil
        error = "The AI draft was over an hour old, so it left the box. Tap ✨ for one that fits now."
    }

    private func send() {
        dropIfOld() // (an hour-old AI draft never goes out as it is)
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !sending else { return }
        sending = true; error = nil
        store.send(t, chatID: chatID, replyTo: nil) { ok, err in
            sending = false
            if ok { text = ""; aiFilled = nil; movedOn = false } else { error = err ?? "Not sent" }
        }
    }
}

struct ImageID: Identifiable { let id: Int64 }

struct Bubble: View {
    let m: Link.Message
    let network: String
    let group: Bool
    let open: (Int64) -> Void
    var body: some View {
        HStack {
            if m.fromMe { Spacer(minLength: 50) }
            VStack(alignment: m.fromMe ? .trailing : .leading, spacing: 4) {
                if group && !m.fromMe && !m.sender.isEmpty { Text(m.sender).font(.caption.bold()).foregroundStyle(.secondary) }
                ForEach(m.attachments, id: \.id) { a in
                    if a.kind == "image" || a.kind == "video" {
                        Thumb(id: a.id, video: a.kind == "video").onTapGesture { if a.kind == "image" { open(a.id) } }
                    } else {
                        Label(a.name.isEmpty ? a.kind.capitalized : a.name, systemImage: a.kind == "audio" ? "waveform" : "doc")
                            .font(.footnote).padding(8).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                if m.deleted {
                    Text("Message deleted").italic().font(.callout).foregroundStyle(.secondary)
                } else if !m.text.isEmpty {
                    Text(m.text)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(m.fromMe ? .white : .primary)
                        .background(m.fromMe ? Networks.color(network) : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                        .textSelection(.enabled)
                }
                Text(ChatView.clock(m.ts) + (m.fromMe && m.status == "read" ? " · Read" : "")).font(.caption2).foregroundStyle(.tertiary)
            }
            if !m.fromMe { Spacer(minLength: 50) }
        }
    }
}

/// Picture preview: asked from the Mac at screen size when it scrolls into view; cached small.
struct Thumb: View {
    @Environment(PhoneStore.self) private var store
    let id: Int64
    let video: Bool
    @State private var img: UIImage?
    @State private var failed = false
    var body: some View {
        ZStack {
            if let img {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Rectangle().fill(Color(.secondarySystemBackground))
                    .overlay { if failed { Image(systemName: video ? "video" : "photo").foregroundStyle(.secondary) } else { ProgressView() } }
            }
            if video { Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white.opacity(0.9)) }
        }
        .frame(width: 220, height: 220).clipShape(RoundedRectangle(cornerRadius: 14))
        .onAppear { store.image(id, maxPixel: 600) { i in img = i; failed = i == nil } }
        .onDisappear { img = nil } // the cache keeps a few; off-screen ones are let go
    }
}

struct FullImage: View {
    @Environment(PhoneStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: Int64
    @State private var img: UIImage?
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let img { Image(uiImage: img).resizable().scaledToFit() } else { ProgressView().tint(.white) }
        }
        .onTapGesture { dismiss() }
        .onAppear { store.image(id, maxPixel: 1600) { img = $0 } }
    }
}

// MARK: - Pairing

struct PairView: View {
    @Environment(PhoneStore.self) private var store
    @State private var scanning = false
    @State private var error: String?
    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 54)).foregroundStyle(.tint)
            Text("Connect to your Mac").font(.title2.bold())
            Text("On your Mac open Frequency → Settings → iPhone → Show Pairing Code, then scan it here.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 30)
            Button("Scan Pairing Code") { scanning = true }.buttonStyle(.borderedProminent).controlSize(.large)
            // The system Paste button reads the clipboard without iOS's "Allow Paste?" prompt.
            PasteButton(payloadType: String.self) { items in
                if let s = items.first, let p = Link.Pairing(qr: s) { store.pair(p) } else { error = "That isn't a Frequency pairing code." }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            Spacer()
        }
        .sheet(isPresented: $scanning) {
            QRScanner { code in
                scanning = false
                if let p = Link.Pairing(qr: code) { store.pair(p) } else { error = "That isn't a Frequency pairing code." }
            }
            .ignoresSafeArea()
        }
    }
}

struct QRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerVC { let v = ScannerVC(); v.found = found; return v }
    func updateUIViewController(_ vc: ScannerVC, context: Context) {}

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: ((String) -> Void)?
        private let session = AVCaptureSession()
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let cam = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: cam),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            guard session.canAddOutput(out) else { return }
            session.addOutput(out)
            out.setMetadataObjectsDelegate(self, queue: .main)
            out.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
        }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); session.stopRunning() }
        func metadataOutput(_ o: AVCaptureMetadataOutput, didOutput objs: [AVMetadataObject], from c: AVCaptureConnection) {
            guard let s = (objs.first as? AVMetadataMachineReadableCodeObject)?.stringValue, let f = found else { return }
            found = nil
            session.stopRunning()
            f(s)
        }
    }
}

// MARK: - Settings

struct PhoneSettingsView: View {
    @Environment(PhoneStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("fansly.on") private var fanslyOn = true
    @State private var fv = FanvueDirect.shared
    @State private var confirmUnpair = false
    @State private var pairAgain = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Paired with", value: store.macName.isEmpty ? "Mac" : store.macName)
                    LabeledContent("Status", value: store.macOnline ? "Connected" : "Not connected")
                    LabeledContent("Pairing code", value: store.pairingTag)
                    Button("Pair Again") { pairAgain = true }
                } header: { Text("Mac") } footer: { Text("The Mac shows the same pairing code in Frequency → Settings → iPhone.") }
                Section {
                    Toggle("Fansly tab", isOn: $fanslyOn)
                    Button("Sign Out of Fansly on This iPhone", role: .destructive) { FanslyWeb.shared.signOut() }
                } header: { Text("Fansly") } footer: { Text("Fansly runs on the iPhone itself, so it works even while the Mac sleeps. It's unloaded when you leave the tab, so it costs no memory then.") }
                Section {
                    if fv.ready {
                        LabeledContent("Backup sign-in", value: fv.accountName)
                        Button("Remove Fanvue Backup", role: .destructive) { fv.remove() }
                    } else {
                        Button("Set Up Fanvue Backup") { fv.request() }.disabled(!store.macOnline)
                    }
                    if let s = fv.status { Text(s).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Fanvue while the Mac sleeps") } footer: {
                    Text("Your Mac opens a Fanvue sign-in in its browser. That second sign-in belongs to this iPhone only, so the two never sign each other out.")
                }
                Section {
                    Button("Unpair This iPhone", role: .destructive) { confirmUnpair = true }
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $pairAgain) { RePairSheet() }
            .confirmationDialog("Unpair from your Mac?", isPresented: $confirmUnpair) {
                Button("Unpair", role: .destructive) { store.unpair(); dismiss() }
            }
        }
    }
}
