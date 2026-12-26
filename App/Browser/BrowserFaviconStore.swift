import AppKit
import Foundation
import ImageIO

/// Tiny site icons for tabs. Icons are fetched from the site itself (never a third-party favicon
/// service), kept only in memory, and capped so this cannot grow with browsing history.
///
/// Each host has its own `@Observable` slot so when one favicon arrives, only views displaying
/// that exact host re-render (O(1)) instead of invalidating every tab and bookmark tile (O(N)).
@MainActor
final class BrowserFaviconStore {
    static let shared = BrowserFaviconStore()

    @MainActor
    @Observable
    final class Slot {
        var image: NSImage?
    }

    private var slots: [String: Slot] = [:]
    private var hrefs: [String: String] = [:]
    private var order: [String] = []
    private var loading: Set<String> = []
    private var failed: Set<String> = []
    private let limit = 80
    private let maxSlots = 250
    private let maxFailureCache = 250
    private let maxIconBytes = 2_000_000
    private nonisolated static let maxPixelSize = 64
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 5
        c.timeoutIntervalForResource = 8
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    private init() {}

    func image(for host: String) -> NSImage? {
        let key = Self.key(host)
        guard !key.isEmpty else { return nil }
        return slot(for: key).image
    }

    private func slot(for key: String) -> Slot {
        if let existing = slots[key] { return existing }
        if slots.count >= maxSlots {
            // Prune empty slots that are not currently loading so memory stays bounded.
            slots = slots.filter { $0.value.image != nil || loading.contains($0.key) }
        }
        let created = Slot()
        slots[key] = created
        return created
    }

    /// The page told us which icon it uses. Try that first; `/favicon.ico` is the fallback.
    func remember(host: String, href: String) {
        let key = Self.key(host)
        guard !key.isEmpty, !href.isEmpty else { return }
        if hrefs[key] != href {
            if hrefs.count >= maxFailureCache && slots[key]?.image == nil {
                hrefs = hrefs.filter { slots[$0.key]?.image != nil }
            }
            hrefs[key] = href
            failed.remove(key)
        }
        if slots[key]?.image == nil { Task { await load(host: key) } }
    }

    func load(host: String) async {
        let key = Self.key(host)
        guard !key.isEmpty, slots[key]?.image == nil, !loading.contains(key), !failed.contains(key) else { return }
        loading.insert(key)
        defer { loading.remove(key) }

        let local = key.hasPrefix("localhost") || key.hasPrefix("127.") || key.hasPrefix("0.0.0.0")
        var candidates: [String] = []
        if let href = hrefs[key] { candidates.append(href) }
        candidates.append("\(local ? "http" : "https")://\(key)/favicon.ico")
        if !local { candidates.append("http://\(key)/favicon.ico") }

        for value in candidates {
            guard let url = URL(string: value) else { continue }
            do {
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      !data.isEmpty, data.count <= maxIconBytes else { continue }
                if let image = await Self.decodeDownsampled(data: data) ?? Self.fallbackDownsampled(data: data) {
                    store(image, for: key)
                    return
                }
            } catch {
                continue
            }
        }
        if failed.count >= maxFailureCache { failed.removeAll(keepingCapacity: true) }
        failed.insert(key)
        AppLog.write("browser favicons: no icon found for \(key)")
    }

    nonisolated private static func decodeDownsampled(data: Data) async -> NSImage? {
        await Task.detached(priority: .utility) {
            let sourceOpts: CFDictionary = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts) else { return nil }
            let thumbOpts: CFDictionary = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts) else { return nil }
            let w = max(1, min(32, cgImage.width))
            let h = max(1, min(32, cgImage.height))
            return NSImage(cgImage: cgImage, size: NSSize(width: w, height: h))
        }.value
    }

    private static func fallbackDownsampled(data: Data) -> NSImage? {
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let maxSide = max(image.size.width, image.size.height)
        guard maxSide > CGFloat(maxPixelSize) else { return image }
        let scale = CGFloat(maxPixelSize) / maxSide
        let targetW = max(1, Int((image.size.width * scale).rounded()))
        let targetH = max(1, Int((image.size.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: targetW, pixelsHigh: targetH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: targetW, height: targetH))
        NSGraphicsContext.restoreGraphicsState()
        let downsampled = NSImage(size: NSSize(width: min(32, targetW), height: min(32, targetH)))
        downsampled.addRepresentation(rep)
        return downsampled
    }

    func store(_ image: NSImage, for key: String) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        slot(for: key).image = image
        while order.count > limit {
            let old = order.removeFirst()
            slots[old]?.image = nil
            slots.removeValue(forKey: old)
            hrefs[old] = nil
        }
    }

    /// Accepts a host, an address, or a host with a port. Keeps the port for local dev sites.
    static func key(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let url = URL(string: withScheme), let host = url.host else { return "" }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }
}
