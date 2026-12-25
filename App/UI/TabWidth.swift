import SwiftUI

/// One width shared by every tab button, so a short title and a long title take the same room.
/// Stored as a name rather than a raw number so the choices stay predictable.
enum TabWidth: String, CaseIterable, Identifiable {
    case short
    case medium
    case long
    case extraLong

    static let storageKey = "ui.tabWidth"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .short: return "Short"
        case .medium: return "Medium"
        case .long: return "Long"
        case .extraLong: return "Extra long"
        }
    }

    var points: CGFloat {
        switch self {
        case .short: return 110
        case .medium: return 140
        case .long: return 180
        case .extraLong: return 220
        }
    }

    static func width(_ raw: String?) -> CGFloat {
        (raw.flatMap(TabWidth.init(rawValue:)) ?? .medium).points
    }
}
