import AppKit
import SwiftUI

/// "Copy" in a message's menus, named after what it copies.
struct MessageCopyItems: View {
    let message: MessageRow

    var body: some View {
        let words = MessageCopy.canCopyText(message)
        if MessageCopy.canCopyFiles(message) {
            Button(AppLanguageManager.shared.tr(Self.fileTitle(message))) { MessageCopy.shared.copyFiles(message) }
            if words { Button("Copy Text") { MessageCopy.shared.copyText(message) } }
        } else if words {
            Button("Copy") { MessageCopy.shared.copyText(message) }
        }
    }

    static func fileTitle(_ m: MessageRow) -> String {
        guard m.attachments.count == 1, let mime = m.attachments.first?.mime else { return "Copy All Files" }
        if m.kind == "gif" || mime == "image/gif" { return "Copy GIF" }
        if m.kind == "sticker" { return "Copy Sticker" }
        if mime.hasPrefix("image/") { return "Copy Photo" }
        if mime.hasPrefix("video/") { return "Copy Video" }
        if mime.hasPrefix("audio/") { return "Copy Voice Message" }
        return "Copy File"
    }
}

/// The copy button next to a message. One click for most messages; a photo or file with words under it asks which.
struct MessageCopyButton: View {
    let message: MessageRow

    var body: some View {
        let words = MessageCopy.canCopyText(message), files = MessageCopy.canCopyFiles(message)
        if words && files {
            Menu { MessageCopyItems(message: message) } label: { icon }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Copy")
        } else if words || files {
            Button { MessageCopy.shared.copy(message) } label: { icon }
                .buttonStyle(.borderless).help("Copy")
        }
    }

    private var icon: some View { Image(systemName: "doc.on.doc").font(.app(12)).accessibilityLabel("Copy").modifier(HoverTarget()) }
}

/// The whole height of the grey pill takes the click, not just the lines of the small picture in it.
struct HoverTarget: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(width: CGFloat(21).z, height: CGFloat(23).z).contentShape(Rectangle())
    }
}

/// "Copied", in the spot next to the message where its buttons are, so nothing moves.
struct MessageCopiedLabel: View {
    let phase: MessageCopy.Phase

    var body: some View {
        HStack(spacing: 4) {
            switch phase {
            case .working: ProgressView().controlSize(.mini); Text("Copying…")
            case .done: Image(systemName: "checkmark"); Text("Copied")
            }
        }
        .font(.app(11, weight: .medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .fixedSize()
    }
}

/// Right-clicking the words of a message shows the message's own menu (Copy, Reply, Unsend…). Selectable text would
/// otherwise open macOS's text menu, whose Copy does nothing until you have selected something. With some words
/// selected, that one still opens, so a part can be copied.
struct MessageMenuOnText: NSViewRepresentable {
    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ v: Catcher, context: Context) {}

    final class Catcher: NSView {
        /// For a check, which can't press the real mouse.
        static var pretend: NSEvent?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let e = Self.pretend ?? NSApp.currentEvent,
                  e.type == .rightMouseDown || (e.type == .leftMouseDown && e.modifierFlags.contains(.control)),
                  !wordsSelected else { return nil }
            return super.hitTest(point)
        }

        /// Something is selected in this very message.
        var wordsSelected: Bool {
            guard let v = window?.firstResponder as? NSView, v.window === window,
                  v.convert(v.bounds, to: nil).intersects(convert(bounds.insetBy(dx: 4, dy: 4), to: nil)) else { return false }
            return v.validRequestor(forSendType: .string, returnType: nil) != nil
        }
    }
}
