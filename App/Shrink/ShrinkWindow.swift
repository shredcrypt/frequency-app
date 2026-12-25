import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Shrink Video window. It exists only while open (no memory used otherwise).
@MainActor
final class ShrinkWindow: NSObject, NSWindowDelegate {
    static let shared = ShrinkWindow()
    private var window: NSWindow?
    var isOpen: Bool { window != nil }

    /// `chat`: the videos are waiting in that chat's message box; the small copies go back there.
    static func show(_ videos: [URL] = [], chat: Int64? = nil) {
        if !videos.isEmpty { ShrinkModel.shared.add(videos, chat: chat) }
        shared.show()
    }

    private func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = NSWindow(contentViewController: NSHostingController(rootView: ShrinkView()))
        w.title = "Shrink Video"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(NSSize(width: 540, height: 480))
        w.contentMinSize = NSSize(width: 480, height: 400)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppLog.write("shrink: window opened")
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async {
            self.window?.contentViewController = nil
            self.window = nil
            ShrinkModel.shared.windowClosed()
            MemoryTrim.soon()
        }
    }
}

struct ShrinkView: View {
    @State private var model = ShrinkModel.shared
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            if model.items.isEmpty {
                empty
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.items) { ShrinkRow(item: $0, model: model) }
                        Button { pick() } label: { Label("Add More Videos…", systemImage: "plus") }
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
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .movie], isTargeted: $dropping) { providers in
            for p in providers {
                FileDrop.load(p) { url in
                    guard let url else {
                        AppLog.write("shrink: a dropped file couldn't be read")
                        Task { @MainActor in ShrinkModel.shared.dropProblem = "That file couldn't be read. Try Choose Videos instead." }
                        return
                    }
                    Task { @MainActor in ShrinkModel.shared.add([url]) }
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
            Image(systemName: "film").font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
            Text("Drop videos here").font(.title3.weight(.semibold))
            Text("Makes a much smaller copy on this Mac. Your original isn't touched.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Choose Videos…") { pick() }.controlSize(.large).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, style: StrokeStyle(lineWidth: 1.5, dash: [6])))
        .padding(14)
    }

    private var footer: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker("Size", selection: $model.size) {
                    ForEach(ShrinkSize.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                .disabled(model.working)
                Spacer()
                if model.working {
                    Button("Stop") { model.stop() }.controlSize(.large)
                } else if model.waiting.isEmpty, !model.items.isEmpty, model.items.contains(where: { model.result($0) != nil }) {
                    Button("Clear List") { model.clear() }.controlSize(.large)
                } else {
                    Button(model.waiting.count > 1 ? "Shrink \(model.waiting.count) Videos" : "Shrink") { model.start() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.waiting.isEmpty)
                }
            }
            Text(model.size.explanation).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
    }

    private func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [.movie]
        if p.runModal() == .OK { model.add(p.urls) }
    }
}

private struct ShrinkRow: View {
    @Bindable var item: ShrinkItem
    let model: ShrinkModel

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
            if item.source != nil {
                Toggle(isOn: $item.flip) {
                    Label(item.flip ? "Flipped" : "Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .toggleStyle(.button).disabled(busy)
                .help("Mirror the video: left becomes right")
            }
            Button { model.remove(item) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                .buttonStyle(.plain).disabled(busy).opacity(busy ? 0 : 1)
                .help("Take it off this list. No file is deleted.")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder private func picture(_ result: ShrinkItem.Result?) -> some View {
        let frame = ZStack {
            RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07))
            if let image = item.thumbnail {
                Image(nsImage: image).resizable().scaledToFit()
                    .scaleEffect(x: item.flip ? -1 : 1) // shows what you will get, before you make it
            } else {
                Image(systemName: "film").foregroundStyle(.tertiary)
            }
        }
        .frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 7)).snooped(14)
        if let result {
            frame.onDrag { NSItemProvider(contentsOf: result.url) ?? NSItemProvider() }
                .help("Drag the small video anywhere")
        } else {
            frame
        }
    }

    @ViewBuilder private func detail(_ result: ShrinkItem.Result?) -> some View {
        if case .working(let done) = item.stage {
            ProgressView(value: done).frame(maxWidth: 220)
            Text("\(Int(done * 100))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        } else if let result, let source = item.source {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("\(ShrinkText.size(source.bytes)) → \(ShrinkText.size(result.bytes))").fontWeight(.semibold)
                if let saved = ShrinkText.saved(from: source.bytes, to: result.bytes) {
                    Text(saved).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            Text(item.inMessageBox ? "The small one is now in your message box." : "Saved in Downloads.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([result.url as NSURL])
                }
                .help("Then paste it into any chat or folder")
            }
            .controlSize(.small)
        } else if case .failed(let why) = item.stage {
            Text(why).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if let source = item.source, model.alreadySmall(item) {
            Text("\(ShrinkText.size(source.bytes)). Already this small." + (model.size == .tiny ? "" : " Tiny may still help."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if let source = item.source, let plan = model.plan(item) {
            Text("\(ShrinkText.size(source.bytes)) → about \(ShrinkText.size(plan.estimatedBytes))").font(.callout).foregroundStyle(.secondary)
        } else {
            Text("Reading…").font(.callout).foregroundStyle(.secondary)
        }
    }
}
