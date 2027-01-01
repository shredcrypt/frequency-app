import AppKit
import ImageIO
import SwiftUI

/// "Your turn" bar above a page the agent handed over: what it needs, in full (never cut off with
/// "…"), a note box and Done. One view, used by browser tabs (both toolbars) so the message always
/// reads the same in the same place.
struct AgentHandoffBar: View {
    let handoff: AgentHandoff

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.teal).padding(.top, 2)
            VStack(alignment: .leading, spacing: 7) {
                Text(handoff.message.isEmpty ? "The agent needs you to finish something on this page, then press Done." : handoff.message)
                    .font(.system(size: 12.5, weight: .medium))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)   // wraps; every line shows
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                AgentNotePictureRow(pictures: handoff.pictures)
                HStack(spacing: 8) {
                    AgentNoteField(text: Binding(get: { handoff.note }, set: { handoff.note = $0 }), pictures: handoff.pictures)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12))
                        .frame(minWidth: 160, maxWidth: 420)
                        .onSubmit { handoff.finish(.done) }
                    Button("Done") { handoff.finish(.done) }
                        .buttonStyle(.borderedProminent).tint(.teal)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .help("Tell the agent you have finished (⌘Return)")
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.teal.opacity(0.10))
    }
}

/// What you left for the AI: words, screenshots, or both.
struct AgentNote: Equatable {
    var text = ""
    /// Full paths of the pictures, saved next to the replies.
    var pictures: [String] = []

    /// The same two fields in every answer that carries a note.
    var reply: [String: Any] { pictures.isEmpty ? ["userNote": text] : ["userNote": text, "userPictures": pictures] }
    /// For the sentence that tells the AI to follow the note first.
    var said: String {
        let look = pictures.isEmpty ? "" : "(look at the pictures in userPictures)"
        return [text, look].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// The screenshots pasted into one note box. Each is saved in the agent folder at once, as a kind of
/// picture every AI can open.
@MainActor
@Observable
final class AgentNotePictures {
    private(set) var files: [URL] = []
    /// Why the last paste didn't work, in plain words, shown under the box.
    private(set) var problem: String?
    static let most = 6
    var isEmpty: Bool { files.isEmpty }

    func add(_ urls: [URL]) {
        problem = nil
        Self.removeOld()
        for url in urls {
            // A pasted picture comes as a copy of our own, which isn't needed after this. Finder's files are left alone.
            defer { OutgoingFiles.discardCopy(url) }
            guard files.count < Self.most else {
                problem = "Only \(Self.most) pictures fit in one note."
                AppLog.write("agent: note picture refused: already \(Self.most)")
                return
            }
            guard let picture = Self.readable(url) else {
                problem = "\(url.lastPathComponent) isn't a picture, so it wasn't added. Only pictures can go with a note."
                AppLog.write("agent: note picture refused: not a picture type=\(url.pathExtension)")
                continue
            }
            let file = AgentDesk.folder().appendingPathComponent("note-\(UUID().uuidString).\(picture.ext)")
            do {
                try picture.data.write(to: file, options: .atomic)
                files.append(file)
                AppLog.write("agent: note picture added bytes=\(picture.data.count)")
            } catch {
                problem = "The picture couldn't be added (\(error.localizedDescription)). Try again."
                AppLog.write("agent: note picture couldn't be saved: \(error.localizedDescription)")
            }
        }
    }

    func remove(_ file: URL) {
        files.removeAll { $0 == file }
        problem = nil
        do { try FileManager.default.removeItem(at: file) } catch {
            AppLog.write("agent: a note picture couldn't be deleted: \(error.localizedDescription)")
        }
    }

    /// PNG, JPEG, GIF and WebP stay as they are; any other picture (HEIC, TIFF) becomes PNG. Nil: not a picture.
    private static func readable(_ url: URL) -> (data: Data, ext: String)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source) as String? else { return nil }
        let same = ["public.png": "png", "public.jpeg": "jpg", "com.compuserve.gif": "gif", "org.webmproject.webp": "webp"]
        if let ext = same[type], let data = try? Data(contentsOf: url) { return (data, ext) }
        guard type != "com.adobe.pdf", let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        return (png, "png")
    }

    /// Pictures of notes are kept for a day, so the AI has time to look. Also run when Frequency starts.
    nonisolated static func removeOld() {
        let all = (try? FileManager.default.contentsOfDirectory(at: AgentDesk.folder(), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in all where file.lastPathComponent.hasPrefix("note-") {
            let made = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if Date().timeIntervalSince(made) > 86_400 { try? FileManager.default.removeItem(at: file) }
        }
    }
}

/// The note box of every "Your turn" and Pause: type, or paste a screenshot with ⌘V.
struct AgentNoteField: View {
    @Binding var text: String
    let pictures: AgentNotePictures
    var axis: Axis = .horizontal
    @FocusState private var focused: Bool
    @State private var window: NSWindow?
    @State private var token = UUID()

    var body: some View {
        TextField("Note for the AI (optional), ⌘V adds a screenshot", text: $text, axis: axis)
            .focused($focused)
            // Edit ▸ Paste. ⌘V while typing is taken by ComposerPaste before the text editor sees it.
            .onPasteCommand(of: [.fileURL, .png, .tiff, .jpeg, .plainText]) { _ in
                if ComposerPaste.attach(from: .general, add: pictures.add) { return }
                if let words = NSPasteboard.general.string(forType: .string) { text += words }
            }
            .background(WindowReader { w in window = w; if focused { listen(true) } })
            .onChange(of: focused) { _, on in listen(on) }
            .onDisappear { listen(false) }
    }

    private func listen(_ on: Bool) {
        if on { ComposerPaste.focus(window: window, token: token, add: pictures.add) }
        else { ComposerPaste.blur(window: window, token: token) }
    }
}

/// The pasted screenshots, small, each with a button to take it out again. Takes no room while there are none.
struct AgentNotePictureRow: View {
    let pictures: AgentNotePictures

    var body: some View {
        if !pictures.isEmpty || pictures.problem != nil {
            VStack(alignment: .leading, spacing: 6) {
                if !pictures.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(pictures.files, id: \.self) { file in
                            AgentNoteThumb(file: file) { pictures.remove(file) }
                        }
                    }
                }
                if let problem = pictures.problem {
                    Text(problem)
                        .font(.callout).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct AgentNoteThumb: View {
    let file: URL
    let remove: () -> Void
    @State private var image: NSImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let image { Image(nsImage: image).resizable().scaledToFill() } else { Color.primary.opacity(0.08) }
            }
            .frame(width: 60, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
            .accessibilityLabel("Screenshot for the AI")
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.65))
            }
            .buttonStyle(.plain).padding(2)
            .help("Take this picture out")
            .accessibilityLabel("Take this picture out")
        }
        .onAppear {
            // A small copy only: a full-screen screenshot is 20 MB or more once it is unpacked.
            guard image == nil, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 240] as CFDictionary) else { return }
            image = NSImage(cgImage: small, size: .zero)
        }
    }
}
