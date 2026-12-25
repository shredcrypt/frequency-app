import Foundation

/// What ⌘V should do in a message box, decided from what is on the clipboard.
/// Pure: the AppKit side (`ComposerPaste`) reads the clipboard and carries the choice out.
enum PasteLogic {
    enum Choice: Equatable {
        /// Files copied in Finder (or anywhere that puts real files on the clipboard): attach them.
        case files
        /// A picture with no words of its own (a screenshot, "Copy Image" in a browser): attach it.
        case image
        /// Everything else: the normal text paste.
        case text
    }

    static func decide(hasFiles: Bool, hasImage: Bool, text: String?) -> Choice {
        if hasFiles { return .files }
        guard hasImage else { return .text }
        let words = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if words.isEmpty { return .image }
        // "Copy Image" in a browser also puts the picture's address on the clipboard: the picture is
        // what was copied. Cells from a spreadsheet or a slide come as text plus a picture OF that
        // text: there the words are what you want.
        if isSingleLink(words) { return .image }
        return .text
    }

    static func isSingleLink(_ s: String) -> Bool {
        guard !s.contains(where: \.isWhitespace), let u = URL(string: s), let scheme = u.scheme?.lowercased() else { return false }
        return ["http", "https", "file", "data", "blob"].contains(scheme)
    }

    /// File name for a pasted picture: readable, and unique per paste together with its own folder.
    static func imageName(ext: String, at date: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "Pasted image %02d.%02d.%02d.%@", c.hour ?? 0, c.minute ?? 0, c.second ?? 0, ext)
    }
}
