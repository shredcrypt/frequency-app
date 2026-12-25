import AppKit
import UniformTypeIdentifiers

/// ⌘V in a message box with a picture or files on the clipboard attaches them.
///
/// Why this exists: the chat box is a SwiftUI text field. While you type in it, AppKit's own
/// editor holds the keyboard and its Paste only knows text, so a screenshot on the clipboard did
/// nothing at all (SwiftUI's paste hook is not asked while the editor has the keyboard).
/// The key is looked at before the editor gets it; text is left completely alone.
@MainActor
enum ComposerPaste {
    private struct Target {
        let token: UUID
        let add: ([URL]) -> Void
    }
    private struct Editor {
        weak var textView: NSTextView?
        let add: ([URL]) -> Void
    }
    /// The chat box that has the keyboard, per window (the main window and a separate tab window
    /// can each have one).
    private static var targets: [Int: Target] = [:]
    /// Email editors that are open. One is the target while it is the thing being typed in.
    private static var editors: [Editor] = []
    private static var monitor: Any?

    /// A chat box got the keyboard in this window.
    static func focus(window: NSWindow?, token: UUID, add: @escaping ([URL]) -> Void) {
        guard let window else { return }
        targets[window.windowNumber] = Target(token: token, add: add)
    }

    /// It lost the keyboard. Only clears its own entry: the next box may already have taken over.
    static func blur(window: NSWindow?, token: UUID) {
        guard let window, targets[window.windowNumber]?.token == token else { return }
        targets[window.windowNumber] = nil
    }

    /// The email editor: pasted pictures and files become attachments of that email.
    static func registerEditor(_ textView: NSTextView, add: @escaping ([URL]) -> Void) {
        editors.removeAll { $0.textView == nil || $0.textView === textView }
        editors.append(Editor(textView: textView, add: add))
    }

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command, (event.charactersIgnoringModifiers ?? "").lowercased() == "v" else { return event }
            return handle(window: event.window ?? NSApp.keyWindow, pasteboard: .general) ? nil : event
        }
    }

    /// True when the paste was taken (files or a picture were attached, or could not be and the
    /// person was told). False = not ours: the normal text paste goes ahead.
    @discardableResult
    static func handle(window: NSWindow?, pasteboard pb: NSPasteboard) -> Bool {
        // Something must really be typed in right now.
        guard let window, let typing = window.firstResponder as? NSTextView else { return false }
        editors.removeAll { $0.textView == nil }
        if let mail = editors.first(where: { $0.textView === typing }) { return attach(from: pb, add: mail.add) }
        // A chat box is typed in through AppKit's shared editor for text fields.
        guard typing.isFieldEditor, let target = targets[window.windowNumber] else { return false }
        return attach(from: pb, add: target.add)
    }

    /// Reads the clipboard and attaches what `PasteLogic` says. Also used by Edit ▸ Paste.
    @discardableResult
    static func attach(from pb: NSPasteboard, add: ([URL]) -> Void) -> Bool {
        let files = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let picture = pictureData(pb)
        switch PasteLogic.decide(hasFiles: !files.isEmpty, hasImage: picture != nil, text: pb.string(forType: .string)) {
        case .text:
            return false
        case .files:
            add(files)
            AppLog.write("paste: attached files count=\(files.count)")
            return true
        case .image:
            guard let picture else { return false }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyPastes/\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent(PasteLogic.imageName(ext: picture.ext))
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try picture.data.write(to: url)
                add([url])
                AppLog.write("paste: attached a picture type=\(picture.ext) bytes=\(picture.data.count)")
            } catch {
                AppLog.write("paste: picture could not be saved: \(error.localizedDescription)")
                AppModel.shared.notice = "The picture on the clipboard couldn't be attached (\(error.localizedDescription)). Save it as a file and drag it in instead."
            }
            return true
        }
    }

    /// The picture on the clipboard in the best form it was copied in. PNG, JPEG, GIF and HEIC are
    /// kept as they are (a GIF stays animated); anything else (TIFF from a screenshot or Preview)
    /// becomes PNG.
    static func pictureData(_ pb: NSPasteboard) -> (data: Data, ext: String)? {
        let keep: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "png"),
            (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "jpg"),
            (NSPasteboard.PasteboardType(UTType.gif.identifier), "gif"),
            (NSPasteboard.PasteboardType(UTType.heic.identifier), "heic"),
        ]
        for (type, ext) in keep {
            if let d = pb.data(forType: type), !d.isEmpty { return (d, ext) }
        }
        if let tiff = pb.data(forType: .tiff), !tiff.isEmpty,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        return nil
    }
}

import SwiftUI

/// Tells a SwiftUI view which window it is in (a chat box can be in the main window or in a
/// separate tab window).
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView { Probe(onWindow) }
    func updateNSView(_ nsView: NSView, context: Context) {}
    private final class Probe: NSView {
        let onWindow: (NSWindow?) -> Void
        init(_ f: @escaping (NSWindow?) -> Void) { onWindow = f; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onWindow(window) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
