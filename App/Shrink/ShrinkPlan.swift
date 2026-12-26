import CoreGraphics
import Foundation

/// How small to make a video. The middle one copies what WhatsApp does.
///
/// Measured on 16 Dec 2026 from 18 real videos that came through WhatsApp (each carries WhatsApp's own
/// `beam` mark): H.264, longest side 848, the video's own frame rate, about 1.22 Mbit/s whatever is
/// in the picture, and AAC sound at 44.1 kHz and about 64 kbit/s. WhatsApp publishes none of this.
enum ShrinkSize: String, CaseIterable, Identifiable {
    case tiny, whatsapp, hd

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tiny: return "Tiny"
        case .whatsapp: return "WhatsApp"
        case .hd: return "HD"
        }
    }

    /// One line under the picker.
    var explanation: String {
        switch self {
        case .tiny: return "Half of WhatsApp's size, close to the same look. Plays on phones and Macs, but a few websites refuse it."
        case .whatsapp: return "Same size and look as a video sent on WhatsApp. Plays everywhere."
        case .hd: return "Sharper, about twice the size of WhatsApp. Plays everywhere."
        }
    }

    var longSide: Double { self == .hd ? 1280 : 848 }
    /// Bits per second for a full 16:9 picture at `longSide`.
    var videoBitrate: Double {
        switch self {
        case .tiny: return 500_000
        case .whatsapp: return 1_220_000
        case .hd: return 2_300_000
        }
    }
    var audioBitrate: Int {
        // 64 is the least Apple's AAC encoder accepts for stereo (48 fails with "Cannot Encode Media").
        self == .hd ? 96_000 : 64_000
    }
    /// HEVC needs about half the bits for the same look. H.264 is what plays everywhere.
    var usesHEVC: Bool { self == .tiny }
}

/// What is in the original, as far as the plan needs it.
struct ShrinkSource: Equatable {
    /// The picture as you see it (already turned upright).
    var width: Double
    var height: Double
    var fps: Double
    var seconds: Double
    var videoBitrate: Double
    var hasAudio: Bool
    var bytes: Int64
}

/// Exactly what will be made. Worked out first, so the size can be shown before anything runs.
struct ShrinkPlan: Equatable {
    var width: Int
    var height: Int
    var fps: Double
    var videoBitrate: Int
    var audioBitrate: Int
    var hevc: Bool
    var estimatedBytes: Int64

    static func make(_ s: ShrinkSource, size: ShrinkSize) -> ShrinkPlan {
        let long = max(s.width, s.height, 1)
        let scale = min(1, size.longSide / long) // never made bigger than it was
        let w = even(s.width * scale), h = even(s.height * scale)

        // 60 and 50 pictures a second become 30 and 25: an even step, so movement stays smooth.
        let sourceFPS = s.fps > 0 ? s.fps : 30
        let step = max(1, (sourceFPS / 30 - 0.1).rounded(.up))
        let fps = sourceFPS / step

        // A smaller picture needs fewer bits, but a little more for each dot.
        let full = size.longSide * (size.longSide * 9 / 16)
        let dots = Double(w * h) / full
        var video = size.videoBitrate * pow(min(dots, 1.4), 0.75)
        // Never spend more than the original had: it can't look better, only be bigger.
        if s.videoBitrate > 0 { video = min(video, s.videoBitrate) }
        video = max(video, 60_000)

        let audio = s.hasAudio ? size.audioBitrate : 0
        let bytes = (video + Double(audio)) * max(0, s.seconds) / 8
        return ShrinkPlan(width: w, height: h, fps: fps, videoBitrate: Int(video), audioBitrate: audio,
                          hevc: size.usesHEVC, estimatedBytes: Int64(bytes))
    }

    /// Less than a tenth to win isn't worth making the picture worse.
    func isWorthIt(for s: ShrinkSource) -> Bool { s.bytes <= 0 || Double(estimatedBytes) < Double(s.bytes) * 0.9 }

    /// Video sizes must be even numbers.
    private static func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
}

enum ShrinkText {
    private static let lock = NSLock()
    private static let kbFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB]
        return f
    }()
    private static let mbFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB]
        return f
    }()

    /// "412 MB", "9.6 MB", "840 KB": the same numbers Finder shows.
    static func size(_ bytes: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return (bytes < 1_000_000 ? kbFormatter : mbFormatter).string(fromByteCount: bytes)
    }

    /// "98% smaller". Nil when it isn't really smaller.
    static func saved(from old: Int64, to new: Int64) -> String? {
        guard old > 0, new < old else { return nil }
        let percent = Int((Double(old - new) / Double(old) * 100).rounded(.down))
        return percent >= 1 ? "\(percent)% smaller" : nil
    }

    /// A neutral name so the original filename never leaks a place, date, person or device.
    /// "Beach.MOV" → "Small Video.mp4", then "Small Video 2.mp4" when that name is taken.
    static func outputName(for original: String, flipped: Bool, taken: (String) -> Bool) -> String {
        let stem = flipped ? "Small Video Flipped" : "Small Video"
        var name = stem + ".mp4"
        var n = 2
        while taken(name) { name = "\(stem) \(n).mp4"; n += 1 }
        return name
    }
}

/// Turns, scales and (if asked) mirrors each picture so it exactly fills the new size.
enum ShrinkGeometry {
    static func transform(natural: CGSize, preferred: CGAffineTransform, output: CGSize, flip: Bool) -> CGAffineTransform {
        let upright = CGRect(origin: .zero, size: natural).applying(preferred)
        guard upright.width > 0, upright.height > 0 else { return .identity }
        var t = preferred
            .concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY))
            .concatenating(CGAffineTransform(scaleX: output.width / upright.width, y: output.height / upright.height))
        if flip {
            t = t.concatenating(CGAffineTransform(scaleX: -1, y: 1))
                .concatenating(CGAffineTransform(translationX: output.width, y: 0))
        }
        return t
    }
}
