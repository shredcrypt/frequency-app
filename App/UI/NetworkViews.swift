import AppKit
import SwiftUI

struct NetworkBadge: View {
    let network: String
    var size: CGFloat = 14
    var body: some View {
        Image(systemName: Networks.symbol(network))
            .font(.app(size * 0.58, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size.z, height: size.z)
            .background(Networks.color(network), in: Circle())
    }
}

/// A website's own icon in a tab. Falls back to a plain globe until the small icon arrives.
struct FaviconBadge: View {
    let host: String
    var size: CGFloat = 14
    @StateObject private var icons = BrowserFaviconStore.shared

    var body: some View {
        Group {
            if let image = icons.image(for: host) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: size.z, height: size.z)
                    .clipShape(RoundedRectangle(cornerRadius: max(2, size * 0.22)))
            } else {
                Image(systemName: "globe")
                    .font(.app(size * 0.58, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size.z, height: size.z)
                    .background(Color.gray, in: Circle())
            }
        }
        .task(id: host) { await icons.load(host: host) }
    }
}

/// Initials avatar — no image decoding, ~0 memory.
struct Avatar: View {
    let title: String
    let network: String
    var size: CGFloat = 36
    var imagePath: String? = nil
    var badge = true
    @State private var image: NSImage?
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: size.z, height: size.z).clipShape(Circle())
            } else {
                let initials = Self.initials(for: title)
                Circle()
                    .fill(Color(hue: Double(title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % 360) / 360, saturation: 0.35, brightness: 0.75))
                    .overlay(Text(initials).font(.app(size * 0.38, weight: .semibold)).foregroundStyle(.white))
                    .frame(width: size.z, height: size.z)
            }
            if badge {
                NetworkBadge(network: network, size: size * 0.42)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: 2, y: 2)
            }
        }
        .task(id: imagePath) {
            guard let p = imagePath, !p.isEmpty else { image = nil; return }
            image = await Thumbnails.shared.thumbnail(path: p, maxPixel: 128)
        }
    }

    private static func initials(for title: String) -> String {
        var result = ""
        var inWord = false
        for ch in title {
            if ch == " " {
                inWord = false
            } else if !inWord {
                inWord = true
                result.append(ch)
                if result.count == 2 { break }
            }
        }
        return result.isEmpty ? "?" : result.uppercased()
    }
}

enum TimeFormat {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let calendar = Calendar.autoupdatingCurrent
        let timeOnly: DateFormatter
        let weekdayShort: DateFormatter
        let monthDay: DateFormatter
        var todayStartSec: TimeInterval = 0
        var tomorrowStartSec: TimeInterval = 0
        var yesterdayStartSec: TimeInterval = 0
        var cachedTimeZone: TimeZone?

        init() {
            let t = DateFormatter()
            t.locale = .autoupdatingCurrent
            t.calendar = calendar
            t.dateStyle = .none
            t.timeStyle = .short
            timeOnly = t

            let w = DateFormatter()
            w.locale = .autoupdatingCurrent
            w.calendar = calendar
            w.setLocalizedDateFormatFromTemplate("EEE")
            weekdayShort = w

            let m = DateFormatter()
            m.locale = .autoupdatingCurrent
            m.calendar = calendar
            m.setLocalizedDateFormatFromTemplate("MMM d")
            monthDay = m
        }

        func refreshDayBoundsIfNeeded(now: Date) {
            let nowSec = now.timeIntervalSince1970
            let tz = calendar.timeZone
            if nowSec >= todayStartSec && nowSec < tomorrowStartSec && cachedTimeZone == tz {
                return
            }
            let today = calendar.startOfDay(for: now)
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86400)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86400)
            todayStartSec = today.timeIntervalSince1970
            tomorrowStartSec = tomorrow.timeIntervalSince1970
            yesterdayStartSec = yesterday.timeIntervalSince1970
            cachedTimeZone = tz
            timeOnly.timeZone = tz
            weekdayShort.timeZone = tz
            monthDay.timeZone = tz
        }

        func shortLocked(sec: TimeInterval, date d: Date, now: Date) -> String {
            if sec >= todayStartSec && sec < tomorrowStartSec {
                return timeOnly.string(from: d)
            }
            if sec >= yesterdayStartSec && sec < todayStartSec {
                return "Yesterday"
            }
            if sec >= now.timeIntervalSince1970 - 7 * 86400,
               let days = calendar.dateComponents([.day], from: d, to: now).day, days < 7 {
                return weekdayShort.string(from: d)
            }
            return monthDay.string(from: d)
        }
    }

    private static let state = State()

    static func short(_ ms: Int64) -> String {
        let now = Date()
        let sec = Double(ms) / 1000
        let d = Date(timeIntervalSince1970: sec)
        state.lock.lock()
        defer { state.lock.unlock() }
        state.refreshDayBoundsIfNeeded(now: now)
        return state.shortLocked(sec: sec, date: d, now: now)
    }

    /// Divider between message groups: "9:46 AM" today, "Yesterday 9:46 AM", "Mon 9:46 AM", "Nov 3, 9:46 AM".
    static func header(_ ms: Int64) -> String {
        let now = Date()
        let sec = Double(ms) / 1000
        let d = Date(timeIntervalSince1970: sec)
        state.lock.lock()
        defer { state.lock.unlock() }
        state.refreshDayBoundsIfNeeded(now: now)
        if sec >= state.todayStartSec && sec < state.tomorrowStartSec {
            return state.timeOnly.string(from: d)
        }
        return state.shortLocked(sec: sec, date: d, now: now) + " " + state.timeOnly.string(from: d)
    }

    static func time(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        state.lock.lock()
        defer { state.lock.unlock() }
        state.refreshDayBoundsIfNeeded(now: Date())
        return state.timeOnly.string(from: d)
    }
}
