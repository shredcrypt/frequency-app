import AppKit
import ImageIO
import os

/// Cancels an in-flight image load (cell reused / scrolled away).
final class StreamImageToken: @unchecked Sendable {
    fileprivate var task: URLSessionDataTask?
    private let cancelLock = OSAllocatedUnfairLock(initialState: false)
    var cancelled: Bool { cancelLock.withLock { $0 } }
    func cancel() {
        cancelLock.withLock { $0 = true }
        task?.cancel()
    }
}

/// Posters are decoded straight to their on-screen pixel size (a 2000px poster never sits in RAM),
/// kept in a small cost-limited cache; the originals live only in the disk HTTP cache.
@MainActor
final class StreamImages {
    static let shared = StreamImages()
    private let cache = NSCache<NSString, NSImage>()
    private let decodeQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "LeanStream.decode"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()

    init() {
        cache.totalCostLimit = 28 << 20
        cache.countLimit = 250
    }

    func purge() { cache.removeAllObjects() }

    @discardableResult
    func load(_ url: URL?, points: NSSize, scale: CGFloat = 2, _ done: @escaping (NSImage?) -> Void) -> StreamImageToken? {
        guard let url else { done(nil); return nil }
        let maxPixel = max(1, Int(max(points.width, points.height) * scale))
        let keyString = "\(maxPixel)|\(url.absoluteString)"
        if let hit = cache.object(forKey: keyString as NSString) { done(hit); return nil }
        let token = StreamImageToken()
        let queue = decodeQueue
        let task = StreamNet.session.dataTask(with: url) { data, _, _ in
            guard let data, !token.cancelled else {
                DispatchQueue.main.async { if !token.cancelled { done(nil) } }
                return
            }
            queue.addOperation {
                guard !token.cancelled else { return }
                let decoded = StreamImages.decode(data, maxPixel: maxPixel)
                if decoded == nil {
                    AppLog.write("stream: a poster could not be decoded; showing its title instead")
                }
                DispatchQueue.main.async {
                    if let (img, cost) = decoded { StreamImages.shared.cache.setObject(img, forKey: keyString as NSString, cost: cost) }
                    if !token.cancelled { done(decoded?.0) }
                }
            }
        }
        token.task = task
        task.resume()
        return token
    }

    nonisolated static func decode(_ data: Data, maxPixel: Int) -> (NSImage, Int)? {
        guard maxPixel > 0,
              let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return (NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), cg.bytesPerRow * cg.height)
    }
}
