import AppKit
import WebKit

/// Makes WebKit's media lock a plain on/off switch.
///
/// `setAllMediaPlaybackSuspended(true)` is a lock (every play is refused, even your own click), and
/// WebKit COUNTS the locks: lock, lock, unlock leaves the page locked. Leaving a tab locked twice
/// and coming back unlocked once, so the video sat frozen while Frequency believed it was free.
/// Every lock and unlock on a Frequency page comes through this override, whoever calls it, so
/// WebKit's count is only ever 0 or 1 and `mediaLocked` is always the truth.
class MediaLockWebView: WKWebView {
    private(set) var mediaLocked = false

    override func setAllMediaPlaybackSuspended(_ suspended: Bool, completionHandler: (() -> Void)? = nil) {
        guard suspended != mediaLocked else { completionHandler?(); return }
        mediaLocked = suspended
        super.setAllMediaPlaybackSuspended(suspended, completionHandler: completionHandler)
    }
}
