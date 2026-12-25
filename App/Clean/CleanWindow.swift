import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Clean Photo window. It exists only while open (no memory used otherwise).
@MainActor
final class CleanWindow: NSObject, NSWindowDelegate {
    static let shared = CleanWindow()
    private var window: NSWindow?
    var isOpen: Bool { window != nil }

    static func show(_ pictures: [URL] = []) {
        if !pictures.isEmpty { CleanModel.shared.add(pictures) }
        shared.show()
    }

    private func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = NSWindow(contentViewController: NSHostingController(rootView: CleanView()))
        w.title = "Clean Photo"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(NSSize(width: 600, height: 540))
        w.contentMinSize = NSSize(width: 540, height: 460)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppLog.write("clean: window opened")
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async {
            self.window?.contentViewController = nil
            self.window = nil
            CleanModel.shared.windowClosed()
            MemoryTrim.soon()
        }
    }
}

struct CleanView: View {
    @State private var model = CleanModel.shared
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            if model.items.isEmpty {
                empty
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.items) { CleanRow(item: $0, model: model) }
                        Button { pick() } label: { Label("Add More Photos…", systemImage: "plus") }
                            .buttonStyle(.link).padding(.top, 2)
                    }
                    .padding(14)
                }
            }
            if let problem = model.dropProblem {
                Label(problem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            Divider()
            footer
        }
        .frame(minWidth: 540, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in
            for p in providers {
                FileDrop.load(p) { url in
                    guard let url else {
                        AppLog.write("clean: a dropped file couldn't be read")
                        Task { @MainActor in CleanModel.shared.dropProblem = "That file couldn't be read. Try Choose Photos instead." }
                        return
                    }
                    Task { @MainActor in CleanModel.shared.add([url]) }
                }
            }
            return !providers.isEmpty
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.06)).padding(4).allowsHitTesting(false)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "wand.and.stars").font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
            Text("Drop photos here").font(.title3.weight(.semibold))
            Text("Makes a clean copy with hidden file data removed (location, camera info, XMP, content credentials). Your original isn’t touched.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Choose Photos…") { pick() }.controlSize(.large).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, style: StrokeStyle(lineWidth: 1.5, dash: [6])))
        .padding(14)
    }

    private var footer: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker("Format", selection: $model.format) {
                    ForEach(CleanFormat.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 230)
                .disabled(model.working)
                Toggle("Break pixel marks", isOn: $model.scrub)
                    .toggleStyle(.checkbox)
                    .disabled(model.working)
                    .help("Resamples the picture and adds very fine grain, which can disturb some pixel-level marks. It can’t guarantee every invisible mark is removed, and it may slightly change image quality.")
                Spacer()
                if model.working {
                    Button("Stop") { model.stop() }.controlSize(.large)
                } else if model.waiting.isEmpty, !model.items.isEmpty, model.items.contains(where: { model.result($0) != nil }) {
                    Button("Clear List") { model.clear() }.controlSize(.large)
                } else {
                    Button(model.waiting.count > 1 ? "Clean \(model.waiting.count) Photos" : "Clean") { model.start() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.waiting.isEmpty)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Picker("New file info", selection: $model.metadata) {
                    ForEach(CleanMetadataChoice.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 230)
                .disabled(model.working)
                Text(model.explanation)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
    }

    private func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [.image]
        if p.runModal() == .OK { model.add(p.urls) }
    }
}

private struct CleanRow: View {
    @Bindable var item: CleanItem
    let model: CleanModel

    private var busy: Bool { if case .working = item.stage { return true } else { return false } }

    var body: some View {
        let result = model.result(item)
        HStack(spacing: 12) {
            picture(result)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).snooped(8)
                detail(result)
            }
            Spacer(minLength: 4)
            Button { model.remove(item) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                .buttonStyle(.plain).disabled(busy).opacity(busy ? 0 : 1)
                .help("Take it off this list. No file is deleted.")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder private func picture(_ result: CleanItem.Result?) -> some View {
        let frame = ZStack {
            RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07))
            if let shown = result.flatMap({ item.resultThumbnails[$0.choice] }) ?? item.thumbnail {
                Image(nsImage: shown).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
        .frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 7)).snooped(14)
        if let result {
            frame.onDrag { NSItemProvider(contentsOf: result.url) ?? NSItemProvider() }
                .help("Drag the clean picture anywhere")
        } else {
            frame
        }
    }

    @ViewBuilder private func detail(_ result: CleanItem.Result?) -> some View {
        if case .working = item.stage {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Cleaning…").font(.callout).foregroundStyle(.secondary)
            }
        } else if let result {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Clean copy saved · \(CleanText.size(result.bytes)) · \(result.formatName)").fontWeight(.semibold)
            }
            Text("No camera details written").font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([result.url])
                }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([result.url as NSURL])
                }
                .help("Then paste it into any chat or folder")
            }
            .controlSize(.small)
        } else if case .failed(let why) = item.stage {
            Text(why).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if let source = item.source {
            Text("\(source.width)×\(source.height) · \(source.typeName) · \(CleanText.size(source.bytes))")
                .font(.callout).foregroundStyle(.secondary)
            Text(CleanText.foundLine(source.found))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Reading…").font(.callout).foregroundStyle(.secondary)
        }
    }
}
