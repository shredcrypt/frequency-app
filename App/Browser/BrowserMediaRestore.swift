import Foundation

/// Remembers what Frequency stopped when a browser tab was left, and puts it back when the tab is
/// shown again. X autoplays quiet videos, so a video that was moving before you switched away must be
/// moving when you come back — unmuting it alone left it frozen on a still frame.
///
/// The saved state is per media element and lives in the page only. A video you paused or muted
/// yourself is left alone.
enum BrowserMediaRestore {
    static let pause = """
    (() => {
      window.__frequencyBrowserMedia = window.__frequencyBrowserMedia || new WeakMap();
      const saved = window.__frequencyBrowserMedia;
      let stopped = 0;
      document.querySelectorAll('video,audio').forEach(m => {
        if (saved.has(m)) return;
        const state = { paused: m.paused, muted: m.muted };
        saved.set(m, state);
        try {
          if (!m.paused) { m.pause(); stopped++; }
          if (!m.muted) { m.muted = true; }
        } catch (e) {}
      });
      return stopped;
    })();
    """

    static let resume = """
    (() => {
      const saved = window.__frequencyBrowserMedia;
      if (!saved) return 0;
      let started = 0;
      document.querySelectorAll('video,audio').forEach(m => {
        const state = saved.get(m);
        if (!state) return;
        saved.delete(m);
        try {
          if (!state.muted) { m.muted = false; }
          if (!state.paused) {
            const playing = m.play();
            if (playing && playing.catch) { playing.catch(() => {}); }
            started++;
          }
        } catch (e) {}
      });
      return started;
    })();
    """
}
