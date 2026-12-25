import Foundation

/// Since macOS Ventura most chat.db rows keep their text only in `attributedBody`,
/// an NSAttributedString archived as a legacy "typedstream".
enum AttributedBody {
    static func decode(_ data: Data) -> String? {
        if let s = decodeWithUnarchiver(data), !s.isEmpty { return s }
        return decodeManually(data)
    }

    /// Apple's own decoder for typedstream archives.
    private static func decodeWithUnarchiver(_ data: Data) -> String? {
        guard let cls = NSClassFromString("NSUnarchiver") as? NSObject.Type else { return nil }
        let sel = NSSelectorFromString("unarchiveObjectWithData:")
        guard cls.responds(to: sel),
              let obj = cls.perform(sel, with: data)?.takeUnretainedValue() else { return nil }
        if let a = obj as? NSAttributedString { return a.string }
        return nil
    }

    /// Fallback: the string follows the "NSString" class marker, then 5 bytes, then a length prefix.
    private static func decodeManually(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard let start = find(marker, in: bytes) else { return nil }
        var i = start + marker.count + 5
        guard i < bytes.count else { return nil }
        var length = 0
        switch bytes[i] {
        case 0x81:
            guard i + 2 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8; i += 3
        case 0x82:
            guard i + 4 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) << 16 | Int(bytes[i + 4]) << 24; i += 5
        default:
            length = Int(bytes[i]); i += 1
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(decoding: bytes[i..<i + length], as: UTF8.self)
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] {
            if Array(hay[i..<i + needle.count]) == needle { return i }
        }
        return nil
    }
}
