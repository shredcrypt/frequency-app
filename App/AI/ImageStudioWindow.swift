import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Native Image Studio window (OpenRouter / Seedream 4.5 Edit).
/// Exists only while open so it uses zero memory when closed.
@MainActor
final class ImageStudioWindow: NSObject, NSWindowDelegate {
    static let shared = ImageStudioWindow()
    private var window: NSWindow?
    var isOpen: Bool { window != nil }

    static func show() {
        shared.open()
    }

    private func open() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        ImageStudioStore.shared.windowOpened()
        let w = NSWindow(contentViewController: NSHostingController(rootView: ImageStudioView()))
        w.title = "Image Studio"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(NSSize(width: 1080, height: 720))
        w.contentMinSize = NSSize(width: 820, height: 560)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppLog.write("image-studio: window opened")
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async {
            self.window?.contentViewController = nil
            self.window = nil
            ImageStudioStore.shared.windowClosed()
            MemoryTrim.soon()
        }
    }
}

struct ImageStudioView: View {
    @State private var store = ImageStudioStore.shared
    @State private var dropping = false
    @State private var urlText = ""

    var body: some View {
        HSplitView {
            controlsPane
                .frame(minWidth: 320, idealWidth: 360, maxWidth: 420)
            outputPane
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 820, minHeight: 560)
        .sheet(isPresented: $store.showKeySheet) {
            ImageStudioKeySheet(store: store)
        }
    }

    // MARK: - Left controls pane

    private var controlsPane: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Playground", systemImage: "play.circle.fill")
                    .font(.system(size: 16, weight: .bold))
                Spacer()
                Button {
                    Task { await store.syncModels() }
                } label: {
                    if store.syncingModels {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("Sync").font(.system(size: 11.5, weight: .medium))
                    }
                }
                .controlSize(.small)
                .help("Refresh image models from OpenRouter")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    modelCard
                    promptSection
                    imagesSection
                    sizeCard
                }
                .padding(16)
            }

            Divider()

            runBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var modelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Model").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(store.isEditMode ? "edit" : "generate")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(store.isEditMode ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08))
                    )
                    .foregroundStyle(store.isEditMode ? Color.accentColor : Color.secondary)
            }
            Picker("Model", selection: $store.selectedModelID) {
                ForEach(store.models) { m in
                    Text(m.id).tag(m.id)
                }
            }
            .labelsHidden()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Prompt").font(.system(size: 12, weight: .semibold))
                Text("*").foregroundStyle(.red)
                Spacer()
                Text("⌘↩ to run").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            TextEditor(text: $store.prompt)
                .font(.system(size: 13))
                .frame(minHeight: 88, maxHeight: 150)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        }
    }

    private var imagesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Source Images").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(store.refs.count) / \(store.selectedModel.maxRefs)")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            if !store.refs.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68, maximum: 80), spacing: 8)], spacing: 8) {
                    ForEach(store.refs) { ref in
                        ZStack(alignment: .topTrailing) {
                            Group {
                                if let preview = ref.preview {
                                    Image(nsImage: preview)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Color.primary.opacity(0.08)
                                        .overlay(Image(systemName: "link").foregroundStyle(.secondary))
                                }
                            }
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                            Button {
                                store.removeRef(ref.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(.white, Color.black.opacity(0.65))
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                        }
                    }
                }
            }

            VStack(spacing: 6) {
                Image(systemName: "arrow.up.doc")
                    .font(.system(size: 18))
                    .foregroundStyle(dropping ? Color.accentColor : Color.secondary)
                Text("Drop images here, or click to upload")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(dropping ? Color.accentColor : Color.secondary)
                HStack(spacing: 8) {
                    Button("Choose…") { pickImages() }.controlSize(.small)
                    Button("Paste") { store.pasteImageFromClipboard() }.controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(dropping ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(dropping ? Color.accentColor : Color.primary.opacity(0.18),
                                  style: StrokeStyle(lineWidth: dropping ? 2 : 1, dash: [5]))
            )
            .contentShape(Rectangle())
            .onTapGesture { pickImages() }
            .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in
                for p in providers {
                    FileDrop.load(p) { url in
                        guard let url else { return }
                        Task { @MainActor in store.addFileURLs([url]) }
                    }
                }
                return !providers.isEmpty
            }

            HStack(spacing: 6) {
                TextField("Or enter image URL…", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        store.addImageURLString(urlText)
                        urlText = ""
                    }
                Button("Add") {
                    store.addImageURLString(urlText)
                    urlText = ""
                }
                .controlSize(.small)
            }
        }
    }

    private var sizeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Aspect Ratio").font(.system(size: 12, weight: .semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 50), spacing: 6)], spacing: 6) {
                ForEach(ImageStudioStore.aspectRatios, id: \.self) { ratio in
                    pillButton(ratio, selected: store.aspectRatio == ratio) {
                        store.aspectRatio = ratio
                    }
                }
            }
            Text("Resolution").font(.system(size: 12, weight: .semibold))
            HStack(spacing: 6) {
                ForEach(ImageStudioStore.resolutions, id: \.self) { res in
                    pillButton(res, selected: store.resolution == res) {
                        store.resolution = res
                    }
                }
                Spacer()
            }
            Text("Seed (optional)").font(.system(size: 12, weight: .semibold))
            TextField("Random", text: $store.seedText)
                .textFieldStyle(.roundedBorder)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private func pillButton(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .padding(.horizontal, 8)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.accentColor : Color.primary.opacity(0.06)))
                .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private var runBar: some View {
        HStack(spacing: 8) {
            Button {
                store.run()
            } label: {
                HStack(spacing: 6) {
                    if store.running {
                        ProgressView().controlSize(.small)
                        Text(String(format: "Running %.1fs", store.elapsedSeconds))
                    } else {
                        Image(systemName: "play.fill").font(.system(size: 11))
                        Text("Run")
                        if !store.selectedModel.priceHint.isEmpty {
                            Text(store.selectedModel.priceHint)
                                .opacity(0.85)
                                .fontWeight(.regular)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.return, modifiers: [.command])
            .disabled(store.running)

            Button {
                store.resetInputs()
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .controlSize(.large)
            .help("Clear prompt and images")
        }
        .padding(14)
    }

    // MARK: - Right output pane

    private var outputPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(store.selectedHistoryItem?.model ?? store.selectedModelID)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                if store.currentImage != nil, let item = store.selectedHistoryItem {
                    if store.currentSourceImage != nil {
                        Button(store.compareMode ? "Single" : "Compare") {
                            store.compareMode.toggle()
                        }
                        .controlSize(.small)
                    }
                    Button("Use as Source") { store.useCurrentAsSource() }
                        .controlSize(.small)
                    Button("Copy") {
                        if let img = store.currentImage {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.writeObjects([img])
                        }
                    }
                    .controlSize(.small)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([store.fileURL(for: item)])
                    }
                    .controlSize(.small)
                }
                Button {
                    store.keyStatusText = ""
                    store.showKeySheet = true
                } label: {
                    Label(store.hasKey ? "Key" : "Add Key", systemImage: store.hasKey ? "key.fill" : "key")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ZStack {
                Color.primary.opacity(0.025)
                if store.running {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text(store.statusText.isEmpty ? "Sending to \(store.selectedModelID)…" : store.statusText)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else if let err = store.errorMessage {
                    errorCard(err)
                } else if !store.hasKey && store.currentImage == nil {
                    missingKeyCard
                } else if let img = store.currentImage, let item = store.selectedHistoryItem {
                    resultCanvas(img: img, item: item)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("Drop a source image and write a prompt")
                            .font(.headline).foregroundStyle(.secondary)
                        Text("Generated images are automatically run through Clean Photo and saved directly to Downloads.")
                            .font(.callout).foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(14)

            if !store.history.isEmpty {
                Divider()
                recentStrip
            }
        }
    }

    private var missingKeyCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 30))
                .foregroundStyle(Color.accentColor)
            Text("Add your OpenRouter API key")
                .font(.headline)
            Text("Your key is stored in your Mac's Keychain (never in a browser). You can create one at openrouter.ai/keys.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button("Set Up Key") {
                store.keyStatusText = ""
                store.showKeySheet = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(24)
    }

    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 420)
            if store.errorAction == .openKeySettings {
                Button("Open Key Settings") {
                    store.keyStatusText = ""
                    store.showKeySheet = true
                }
                .buttonStyle(.borderedProminent)
            } else if store.errorAction == .topUpCredits {
                Button("Add Credits on OpenRouter") {
                    if let url = URL(string: "https://openrouter.ai/settings/credits") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.3), lineWidth: 1))
    }

    private func resultCanvas(img: NSImage, item: ImageStudioHistoryItem) -> some View {
        VStack(spacing: 10) {
            if store.compareMode, let src = store.currentSourceImage {
                HStack(spacing: 12) {
                    VStack(spacing: 4) {
                        Text("Source").font(.caption).foregroundStyle(.secondary)
                        Image(nsImage: src).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(spacing: 4) {
                        Text("Edited").font(.caption).foregroundStyle(.secondary)
                        Image(nsImage: img).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            } else {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 10) {
                Label("Cleaned · Downloads", systemImage: "checkmark.shield.fill")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.blue.opacity(0.14)))
                    .foregroundStyle(.blue)
                if let cost = item.cost {
                    Text(String(format: "$%.4f", cost))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.16)))
                        .foregroundStyle(.green)
                }
                Text(item.aspectRatio).font(.caption).foregroundStyle(.secondary)
                Text(item.resolution).font(.caption).foregroundStyle(.secondary)
                Text(item.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
        }
    }

    private var recentStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("RECENT GENERATIONS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(store.history.count) item\(store.history.count == 1 ? "" : "s")")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.history.prefix(24)) { item in
                        Button {
                            store.selectHistoryItem(item)
                        } label: {
                            Group {
                                if let thumb = store.thumbnail(for: item) {
                                    Image(nsImage: thumb).resizable().scaledToFill()
                                } else {
                                    Color.primary.opacity(0.08)
                                }
                            }
                            .frame(width: 58, height: 58)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(store.selectedItemID == item.id ? Color.accentColor : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([store.fileURL(for: item)]) }
                            Button("Delete", role: .destructive) { store.deleteHistoryItem(item) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func pickImages() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK {
            store.addFileURLs(panel.urls)
        }
    }
}

private struct ImageStudioKeySheet: View {
    @Bindable var store: ImageStudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var keyInput = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("OpenRouter API Key").font(.headline)
            Text("Stored in your Mac's Keychain inside Frequency's single saved item. Never iCloud-synced or saved in a browser.")
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField("sk-or-v1-…", text: $keyInput)
                .textFieldStyle(.roundedBorder)
            if !store.keyStatusText.isEmpty {
                Text(store.keyStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                SwiftUI.Link("Create key at openrouter.ai", destination: URL(string: "https://openrouter.ai/keys")!)
                    .font(.caption)
                Spacer()
                if store.hasKey {
                    Button("Remove", role: .destructive) { store.saveKey("") }
                }
                Button("Test") {
                    Task { await store.testKey(keyInput) }
                }
                Button("Save") {
                    store.saveKey(keyInput)
                    keyInput = ""
                    if store.hasKey { dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
