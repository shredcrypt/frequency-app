import CoreGraphics
import Foundation

/// Pure decision rules for Stream background playback and the floating mini player.
/// Kept free of AppKit windows so unit tests can verify every branch directly.
enum StreamPlaybackPolicy {
    enum LeaveTabAction: Equatable {
        case keepPlayingInBackground
        case keepInMiniPlayer
        case suspend
    }

    static let defaultAspect: CGFloat = 16.0 / 9.0
    static let minAspect: CGFloat = 0.5
    static let maxAspect: CGFloat = 3.0
    static let defaultWidth: CGFloat = 420
    static let minWidth: CGFloat = 260
    static let maxWidth: CGFloat = 960
    static let screenMargin: CGFloat = 20

    /// What Stream should do when the user switches away from the Stream tab.
    /// Active playback (or loading/buffering towards playback) keeps going in the background,
    /// and an open mini player always stays alive. Paused/asleep/failed/ended tabs without a
    /// mini player suspend immediately to free memory.
    static func leaveTabAction(hasPlayer: Bool,
                               asleep: Bool,
                               paused: Bool,
                               failed: Bool,
                               ended: Bool,
                               inMiniPlayer: Bool) -> LeaveTabAction {
        guard hasPlayer else { return .suspend }
        if inMiniPlayer { return .keepInMiniPlayer }
        if !asleep && !paused && !failed && !ended { return .keepPlayingInBackground }
        return .suspend
    }

    static func canEnterMiniPlayer(hasPlayer: Bool, asleep: Bool, failed: Bool) -> Bool {
        hasPlayer && !asleep && !failed
    }

    static func shouldSleep(hasPlayer: Bool, asleep: Bool, paused: Bool, failed: Bool, ended: Bool) -> Bool {
        hasPlayer && !asleep && (paused || failed || ended)
    }

    /// Returns a safe width/height aspect ratio for the mini player window.
    static func normalizedAspectRatio(width: Int, height: Int) -> CGFloat {
        guard width > 0, height > 0 else { return defaultAspect }
        let raw = CGFloat(width) / CGFloat(height)
        guard raw.isFinite, raw > 0 else { return defaultAspect }
        return min(max(raw, minAspect), maxAspect)
    }

    /// Computes a clamped, on-screen mini player frame matching the video's aspect ratio.
    static func miniPlayerInitialFrame(saved: CGRect?,
                                       videoAspect: CGFloat,
                                       visibleFrame: CGRect) -> CGRect {
        let aspect = (videoAspect.isFinite && videoAspect > 0)
            ? min(max(videoAspect, minAspect), maxAspect)
            : defaultAspect

        let maxAllowedW = max(minWidth, min(maxWidth, visibleFrame.width - screenMargin * 2))
        let maxAllowedH = max(minWidth / maxAspect, visibleFrame.height - screenMargin * 2)

        func clampedSize(forWidth requestedW: CGFloat) -> CGSize {
            var w = min(max(requestedW, minWidth), maxAllowedW)
            var h = w / aspect
            if h > maxAllowedH {
                h = maxAllowedH
                w = h * aspect
            }
            return CGSize(width: round(w), height: round(h))
        }

        if let saved,
           saved.width.isFinite, saved.height.isFinite,
           saved.origin.x.isFinite, saved.origin.y.isFinite,
           saved.width >= 200, saved.height >= 100 {
            let size = clampedSize(forWidth: saved.width)
            let x = min(max(saved.origin.x, visibleFrame.minX + 8),
                        max(visibleFrame.minX + 8, visibleFrame.maxX - size.width - 8))
            let y = min(max(saved.origin.y, visibleFrame.minY + 8),
                        max(visibleFrame.minY + 8, visibleFrame.maxY - size.height - 8))
            return CGRect(origin: CGPoint(x: round(x), y: round(y)), size: size)
        }

        let size = clampedSize(forWidth: defaultWidth)
        let x = max(visibleFrame.minX + screenMargin, visibleFrame.maxX - size.width - screenMargin)
        let y = max(visibleFrame.minY + screenMargin, visibleFrame.minY + screenMargin)
        return CGRect(origin: CGPoint(x: round(x), y: round(y)), size: size)
    }
}
