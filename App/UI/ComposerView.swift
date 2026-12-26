import SwiftUI
import UniformTypeIdentifiers

/// Enter sends — always. Shift+Enter adds a new line. Rate limiting never blocks the key:
/// over-limit messages just get the small clock until their slot arrives.
/// Attach with 📎, drag files anywhere onto the conversation, or paste (⌘V) images/files.
struct ComposerView: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    var isSecondarySplit = false
    @State private var text = ""
    @State private var showGIF = false
    @State private var showVault = false
    @State private var showTemplates = false
    @State private var showSnippets = false
    @State private var ai = AIDrafts.shared
    /// The AI text we put in the box (so we know whether you've edited it).
    @State private var aiFilled: String?
    /// When an AI draft last went into the box: Enter in the next second is taken for one meant for
    /// before it, so a draft you haven't read never goes out.
    @State private var aiFilledAt = Date.distantPast
    /// What you had typed before "Use" put the AI's draft over it.
    @State private var replacedText: String?
    @State private var usedSnippet = false
    @State private var userEdited = false
    @FocusState private var focused: Bool
    /// The window this box is in, and its own mark, so ⌘V with a picture lands in the right chat.
    @State private var hostWindow: NSWindow?
    @State private var pasteToken = UUID()

    private var files: [URL] { model.pendingFiles[chat.id] ?? [] }

    private var atTop: Bool { MessageBoxPlace.shared.atTop }
    /// The icons line up with the first line of text at the top, and with the last one at the bottom, so they
    /// don't move while a long text grows the box.
    private var iconEdge: Edge.Set { atTop ? .top : .bottom }
    private var studioActive: Bool { StudioMode.shared.isActive }
    private var slashMode: Bool { studioActive && text.hasPrefix("/") }

    var body: some View {
        // The box itself stays put in both places: what belongs to it (an AI draft, the message you reply to,
        // attached files) opens towards the messages, nearest first.
        VStack(spacing: 6) {
            if !atTop { aiDraft; aiReplaced; aiOutdated; snippets; replying; attached }
            HStack(alignment: atTop ? .top : .bottom, spacing: 6) {
                Button { pick() } label: {
                    Image(systemName: "paperclip").font(.app(16)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).fixedSize().padding(iconEdge, 7).help("Attach files or photos (or drag them in, or paste)")
                if chat.network == "fanvue" {
                    Button { showVault = true } label: { Image(systemName: "photo.stack").font(.app(15)).foregroundStyle(.secondary) }
                        .buttonStyle(.plain).fixedSize().padding(iconEdge, 7).help("Send from your Fanvue vault (free or locked with a price)")
                        .sheet(isPresented: $showVault) { VaultPicker(chat: chat, text: $text).environment(model) }
                    Button { showTemplates = true } label: { Image(systemName: "text.bubble").font(.app(15)).foregroundStyle(.secondary) }
                        .buttonStyle(.plain).fixedSize().padding(iconEdge, 7).help("Your saved replies from Fanvue")
                        .popover(isPresented: $showTemplates, arrowEdge: atTop ? .bottom : .top) {
                            FanvueTemplatesPicker(chat: chat, text: $text).environment(model)
                        }
                }
                if chat.kind != "mail_thread" {
                    Button {
                        if ai.hasKey || PracticeChats.isMine(chat.id) { ai.regenerate(chat.id) } else { SettingsWindow.show(tab: "AI") }
                    } label: {
                        if ai.working.contains(chat.id) {
                            ProgressView().controlSize(.mini).frame(width: 16, height: 16)
                        } else {
                            Image(systemName: "sparkles").font(.app(15)).foregroundStyle(.purple)
                        }
                    }
                    .buttonStyle(.plain).fixedSize().padding(iconEdge, 7)
                    .disabled(ai.working.contains(chat.id) || (ai.hasKey && ai.failureWaits(chat.id))) // (the reason shown holds until its time)
                    .help(ai.hasKey || PracticeChats.isMine(chat.id) ? "Draft a reply with AI (never sent automatically)" : "Add your OpenRouter key in Settings → AI")
                }
                do {
                    Button { showGIF = true } label: {
                        Text("GIF")
                            .font(.app(10, weight: .bold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary, lineWidth: 1.2))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).fixedSize().padding(iconEdge, 9).help("Search GIFs")
                    .popover(isPresented: $showGIF, arrowEdge: atTop ? .bottom : .top) {
                        GIFPicker(chatID: chat.id, isPresented: $showGIF) {
                            Task { try? await Task.sleep(for: .milliseconds(150)); focused = true }
                        }.environment(model)
                    }
                }
                if studioActive {
                    Button { showSnippets.toggle() } label: {
                        Image(systemName: "bolt.fill")
                            .font(.app(14))
                            .foregroundStyle((showSnippets || slashMode) ? Networks.color(chat.network) : .secondary)
                    }
                    .buttonStyle(.plain).fixedSize().padding(iconEdge, 8).help("Quick snippets (or type / to filter)")
                }
                TextField(files.isEmpty ? messagePlaceholder : AppLanguageManager.shared.tr("Add a caption…"), text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.app(13))
                    .lineLimit(1...8)
                    .focused($focused)
                    .snooped(9)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                        send()
                        return .handled
                    }
                    .onPasteCommand(of: [.fileURL, .png, .tiff, .jpeg, .plainText]) { providers in paste(providers) }
                    .background(WindowReader { w in hostWindow = w; if focused { notePasteFocus(true) } })
                    .onChange(of: focused) { _, on in
                        notePasteFocus(on)
                        // You're back in the box: an AI draft left in it for over an hour is written again
                        // for now (it leaves the box; the new one comes in its place).
                        if on, oldAIDraftInBox { ai.load(chat, db: model.db) }
                    }
                    .onChange(of: chat.id) { _, _ in if focused { notePasteFocus(true) } }
                    .onDisappear { notePasteFocus(false) }
                    .padding(.horizontal, studioActive ? 13 : 12).padding(.vertical, studioActive ? 8.5 : 8)
                    .frame(minWidth: 90, maxWidth: .infinity)
                    .layoutPriority(1)
                    .background(
                        Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: studioActive ? 20 : 18, style: .continuous)
                    )
                    .overlay {
                        if studioActive {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(
                                    focused ? Networks.color(chat.network).opacity(0.55) : Color.primary.opacity(0.10),
                                    lineWidth: focused ? 1.5 : 0.75
                                )
                        } else {
                            RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.quaternary)
                        }
                    }
                    .shadow(
                        color: studioActive ? (focused ? Networks.color(chat.network).opacity(0.12) : .black.opacity(0.04)) : .clear,
                        radius: focused ? 6 : 2,
                        y: 1
                    )
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.app(26))
                        .foregroundStyle(canSend ? Networks.color(chat.network) : Color.secondary)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .layoutPriority(2)
            }
            if atTop { attached; replying; snippets; aiOutdated; aiReplaced; aiDraft }
        }
        .padding(10)
        // Opening a chat or tapping Reply puts the cursor in the primary box. Done a beat later: the click that
        // opened the chat is still being handled by the chat list, which would keep the keyboard otherwise.
        .task(id: model.replyingTo[chat.id]?.id) {
            guard !isSecondarySplit else { return }
            for delay in [60, 250] {
                try? await Task.sleep(for: .milliseconds(delay))
                if Task.isCancelled { return }
                if !focused { focused = true }
            }
        }
        .onAppear {
            text = chat.draft
            userEdited = false
            if let back = model.returnedCaption.removeValue(forKey: chat.id) { // typed in a pop-up, then opened here
                text = addToBox(text, back, aiDraft: nil)
                userEdited = true
            }
            ai.load(chat, db: model.db)
            if !isSecondarySplit {
                focused = true
                fillAI(ai.drafts[chat.id]?.text)
            }
        }
        .onChange(of: text) { oldValue, newValue in
            if newValue.isEmpty { ai.outdated[chat.id] = nil }
            if focused && newValue != aiFilled {
                userEdited = true
            }
            // AI reply record: what you did to the AI text in the box (collection only).
            if focused, let filled = aiFilled, !filled.isEmpty {
                if newValue.isEmpty && !oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    AIDrafts.note(chat.id, "cleared_draft", "box: " + oldValue)
                } else if oldValue == filled && newValue != filled {
                    AIDrafts.note(chat.id, "typed_in_box")
                } else if oldValue.isEmpty && !newValue.isEmpty && newValue != filled {
                    AIDrafts.note(chat.id, "typed_in_box", "after_clear")
                }
            }
        }
        .onChange(of: ai.drafts[chat.id]?.text) { _, t in
            // The draft was taken away as out of date: an untouched copy in the box goes with it.
            if t == nil, let filled = aiFilled, text == filled {
                text = ""
                aiFilled = nil
                return
            }
            guard !isSecondarySplit || focused else { return }
            fillAI(t)
        }
        // A file that couldn't be sent comes back here with its caption, so nothing has to be typed again.
        .onChange(of: model.returnedCaption[chat.id]) { _, back in
            guard let back else { return }
            model.returnedCaption[chat.id] = nil
            text = addToBox(text, back, aiDraft: aiFilled)
            aiFilled = nil
            userEdited = true
        }
        .onDisappear {
            guard userEdited else { return }
            let keep = text == aiFilled ? "" : text // an untouched AI draft isn't your draft
            if keep != chat.draft { model.saveDraft(chat.id, keep) }
        }
    }

    @ViewBuilder private var aiDraft: some View {
        AIDraftBar(chat: chat, inBox: aiFilled != nil && text == aiFilled, clear: {
            text = ""; aiFilled = nil; usedSnippet = false; userEdited = true
        }) { t in
            // Your own words, if the AI's draft goes over them, can be put back.
            let mine = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !mine.isEmpty, text != aiFilled { replacedText = text }
            text = t; aiFilled = t; usedSnippet = false; userEdited = true; focused = true
        }
    }

    @ViewBuilder private var aiReplaced: some View {
        if let mine = replacedText, text == aiFilled {
            HStack(spacing: 8) {
                Text("Your text: \u{201C}\(mine)\u{201D}").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button("Put it back") { text = mine; aiFilled = nil; replacedText = nil; userEdited = true; focused = true }
                    .controlSize(.small).fixedSize()
            }
            .padding(.horizontal, 14)
        }
    }

    @ViewBuilder private var aiOutdated: some View {
        if let w = ai.outdated[chat.id]?.warning, aiFilled != nil, text != aiFilled, !text.isEmpty {
            // You changed the AI's draft, and then they wrote: your text stays, like in the pop-up.
            Label(w, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
        }
    }

    @ViewBuilder private var snippets: some View {
        if studioActive && (showSnippets || slashMode) {
            StudioSnippetsBar(query: slashMode ? String(text.dropFirst()) : "") { snippet in
                insertSnippet(snippet)
            }
        }
    }

    @ViewBuilder private var replying: some View {
        if let r = model.replyingTo[chat.id] {
            HStack(spacing: 8) {
                Image(systemName: "arrowshape.turn.up.left.fill").foregroundStyle(Networks.color(chat.network))
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(format: AppLanguageManager.shared.tr("Replying to %@"), r.isFromMe ? AppLanguageManager.shared.tr("yourself") : (r.senderName.isEmpty ? chat.title : r.senderName))).font(.app(11, weight: .semibold))
                    Text(r.body.isEmpty ? "Attachment" : r.body).font(.app(11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { model.replyingTo[chat.id] = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
        }
    }

    @ViewBuilder private var attached: some View {
        if !files.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(files, id: \.self) { f in PendingFileTile(url: f, shrink: { ShrinkWindow.show([f], chat: chat.id) }) { model.removePending(f, chat: chat.id) } }
                }
                .padding(.horizontal, 10)
            }
        }
    }

    /// Puts the AI's draft straight into the box — only if the box is empty or still holds the previous AI draft.
    private func fillAI(_ t: String?) {
        guard let t, !t.isEmpty else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == aiFilled {
            if t != text { aiFilledAt = Date() }
            text = t
            aiFilled = t
            ai.outdated[chat.id] = nil
        }
    }

    private var messagePlaceholder: String {
        if chat.title.count > 16 {
            return "Message \(chat.title.prefix(15))…"
        }
        return "Message \(chat.title)"
    }

    private func insertSnippet(_ snippet: String) {
        if text.hasPrefix("/") || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = snippet
        } else {
            let sep = (text.hasSuffix(" ") || text.hasSuffix("\n")) ? "" : " "
            text += sep + snippet
        }
        aiFilled = nil
        usedSnippet = true
        userEdited = true
        showSnippets = false
        focused = true
        UsageTelemetry.shared.noteAction("snippet_use", detail: chat.network)
    }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty }

    /// The box holds the AI's draft, untouched, written over an hour ago.
    private var oldAIDraftInBox: Bool {
        guard let filled = aiFilled, text == filled, let d = ai.drafts[chat.id] else { return false }
        return AIDraft.ageWarning(d.writtenAt) != nil
    }

    private func send() {
        guard canSend else { return }
        if oldAIDraftInBox { // "tonight" or "on my way" from hours ago: not sent as it is
            AppLog.write("composer: chat=\(chat.id) send stopped: the AI draft in the box is over an hour old; a new one is written")
            NSSound.beep()
            ai.load(chat, db: model.db)
            return
        }
        if let filled = aiFilled, text == filled, Date().timeIntervalSince(aiFilledAt) < 1 {
            AppLog.write("composer: chat=\(chat.id) send ignored: the AI draft went into the box \(Int(Date().timeIntervalSince(aiFilledAt) * 1000)) ms ago")
            NSSound.beep()
            return
        }
        let t = text
        let draftedAtSend = aiFilled
        let draftMeta = ai.drafts[chat.id]
        let snippetUsed = usedSnippet
        let hadAttachment = !files.isEmpty
        text = ""
        usedSnippet = false
        userEdited = false
        replacedText = nil
        if aiFilled != nil { aiFilled = nil; ai.sent(chat.id) }
        model.send(t, to: chat.id, replyTo: model.replyingTo[chat.id]?.remoteID, files: files,
                   surface: draftedAtSend != nil ? "composer_ai" : "composer",
                   editedInCard: draftedAtSend.map { $0 != t } ?? false)
        model.pendingFiles[chat.id] = nil
        model.replyingTo[chat.id] = nil
        if let drafted = draftedAtSend, !drafted.isEmpty {
            let ratio = TelemetryPrivacy.editRatio(drafted: drafted, sent: t)
            let outcome = ratio == 0 ? "sent_as_is" : (ratio < 0.75 ? "sent_edited" : "sent_replaced")
            UsageTelemetry.shared.noteAIDraftOutcome(
                network: chat.network,
                outcome: outcome,
                model: draftMeta?.model ?? "",
                editRatio: ratio,
                tone: draftMeta?.tone,
                surface: "composer"
            )
        }
        UsageTelemetry.shared.noteChatSend(
            network: chat.network,
            usedSnippet: snippetUsed,
            hadAttachment: hadAttachment,
            inSplit: StudioMode.shared.splitFilter != nil
        )
    }

    private func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        if p.runModal() == .OK { model.addPending(p.urls, chat: chat.id) }
    }

    /// Edit ▸ Paste (and any paste SwiftUI hands over itself). ⌘V while typing is taken by
    /// `ComposerPaste` before the text editor sees it; both use the same rules.
    private func paste(_ providers: [NSItemProvider]) {
        let pb = NSPasteboard.general
        let chatID = chat.id
        AppLog.write("paste: SwiftUI paste command reached the chat box")
        if ComposerPaste.attach(from: pb, add: { model.addPending($0, chat: chatID) }) { return }
        if let s = pb.string(forType: .string) { text += s }
    }

    /// Tells `ComposerPaste` which chat ⌘V belongs to while this box has the keyboard.
    private func notePasteFocus(_ on: Bool) {
        let chatID = chat.id
        if on { ComposerPaste.focus(window: hostWindow, token: pasteToken) { urls in AppModel.shared.addPending(urls, chat: chatID) } }
        else { ComposerPaste.blur(window: hostWindow, token: pasteToken) }
    }
}

/// Drop files anywhere on a conversation to attach them. Works with Finder (real files) and with
/// Photos and similar apps, which hand over a *promise* of a file that is written out on request.
struct FileDropModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    let chatID: Int64
    @State private var targeted = false
    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, .image, .movie, .audio, .pdf], delegate: FileDrop(chatID: chatID, model: model, targeted: $targeted))
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.06))
                        .overlay(Label("Drop to attach", systemImage: "paperclip").font(.title3).padding(12).background(.regularMaterial, in: Capsule()))
                        .padding(8).allowsHitTesting(false)
                }
            }
    }
}

struct FileDrop: DropDelegate {
    let chatID: Int64
    let model: AppModel
    @Binding var targeted: Bool

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL, .image, .movie, .audio, .pdf]) }
    func dropEntered(info: DropInfo) { targeted = true }
    func dropExited(info: DropInfo) { targeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        let providers = info.itemProviders(for: [.fileURL, .image, .movie, .audio, .pdf])
        guard !providers.isEmpty else { return false }
        let chat = chatID, model = model
        for p in providers {
            Self.load(p) { url in
                guard let url else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { model.addPending([url], chat: chat) } }
            }
        }
        return true
    }

    /// A real file (Finder) is used where it is; a promised one (Photos) is copied to a temp folder first.
    nonisolated static func load(_ p: NSItemProvider, done: @escaping @Sendable (URL?) -> Void) {
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { done(url) } else { loadRepresentation(p, done: done) }
            }
            return
        }
        loadRepresentation(p, done: done)
    }

    nonisolated private static func loadRepresentation(_ p: NSItemProvider, done: @escaping @Sendable (URL?) -> Void) {
        // Prefer the original (movie, then image, audio, pdf), in the type the sender registered first.
        let wanted: [UTType] = [.movie, .image, .audio, .pdf]
        let types = p.registeredTypeIdentifiers.compactMap(UTType.init)
        guard let type = wanted.lazy.compactMap({ w in types.first { $0.conforms(to: w) } }).first else { done(nil); return }
        _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { tmp, _ in
            // The system deletes `tmp` when this returns: copy it out now.
            guard let tmp else { done(nil); return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyDrops/\(UUID().uuidString)", isDirectory: true)
            var name = p.suggestedName ?? tmp.deletingPathExtension().lastPathComponent
            if URL(fileURLWithPath: name).pathExtension.isEmpty, let ext = type.preferredFilenameExtension ?? (tmp.pathExtension.isEmpty ? nil : tmp.pathExtension) {
                name += "." + ext
            }
            let dest = dir.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: tmp, to: dest)
                done(dest)
            } catch { done(nil) }
        }
    }
}
