import AppKit
import CryptoKit
import WebKit

/// Puts one web page into its holder and takes every other page out of that holder.
///
/// A page you already left was staying in the window. The next tab drew on top of it, so YouTube's
/// bar showed with X (or another site) still filling the page. The old page is only removed from
/// the window. It stays in memory until its own timer frees it.
enum PageMount {
    /// `#212121` in dark mode so a waking or empty host container never flashes bright white.
    static let darkSurfaceColor = NSColor(srgbRed: 0x21 / 255.0, green: 0x21 / 255.0, blue: 0x21 / 255.0, alpha: 1.0)

    static func surfaceColor(for appearance: NSAppearance?) -> NSColor {
        let dark = appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? darkSurfaceColor : .windowBackgroundColor
    }

    static func applyDarkSafeBackground(to holder: NSView) {
        holder.wantsLayer = true
        let color = surfaceColor(for: holder.effectiveAppearance)
        holder.effectiveAppearance.performAsCurrentDrawingAppearance {
            holder.layer?.backgroundColor = color.cgColor
        }
    }

    static func place(_ page: WKWebView, in holder: NSView) {
        holder.clipsToBounds = true
        applyDarkSafeBackground(to: holder)
        for other in holder.subviews where other is WKWebView && other !== page {
            other.removeFromSuperview()
        }
        if page.superview !== holder {
            page.removeFromSuperview()
            holder.addSubview(page)
        }
        page.autoresizingMask = [.width, .height]
        if page.frame != holder.bounds {
            page.frame = holder.bounds
        }
    }

    /// Web pages in this view, not pages nested inside another page.
    static func webPages(in root: NSView) -> [WKWebView] {
        var found: [WKWebView] = []
        func walk(_ view: NSView) {
            if let page = view as? WKWebView {
                found.append(page)
                return
            }
            for child in view.subviews { walk(child) }
        }
        walk(root)
        return found
    }
}

/// Caches compiled WebKit content rule lists across app launches using content-hashed identifiers.
/// Looks up precompiled bytecode from `WKContentRuleListStore` (~0.5–1 ms) before falling back to
/// rule compilation, automatically invalidating whenever the rule JSON changes.
/// In-memory entries per store are bounded (`maxEntriesPerStore = 16`) to keep RAM flat.
@MainActor
enum ContentRuleCache {
    static let maxEntriesPerStore = 16

    private final class StoreBucket {
        var memory: [String: WKContentRuleList] = [:]
        var order: [String] = []
        var inFlight: [String: Task<(list: WKContentRuleList, fromCache: Bool), Error>] = [:]

        func insert(_ list: WKContentRuleList, for id: String) {
            if memory[id] == nil {
                if order.count >= ContentRuleCache.maxEntriesPerStore {
                    let evicted = order.removeFirst()
                    memory.removeValue(forKey: evicted)
                }
                order.append(id)
            }
            memory[id] = list
        }
    }

    /// Weak-keyed by `WKContentRuleListStore` instance so freed stores automatically evict their
    /// cached entries and never alias a later store allocated at the same address.
    private static let buckets = NSMapTable<WKContentRuleListStore, StoreBucket>.weakToStrongObjects()
    private(set) static var compileCountForTesting = 0

    private static func bucket(for store: WKContentRuleListStore) -> StoreBucket {
        if let existing = buckets.object(forKey: store) { return existing }
        let created = StoreBucket()
        buckets.setObject(created, forKey: store)
        return created
    }

    /// Deterministic hardware-accelerated SHA-256 prefix so any change to `json` produces a distinct WebKit store id.
    nonisolated static func versionedIdentifier(base: String, json: String) -> String {
        let digest = SHA256.hash(data: Data(json.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(base)-\(hex)"
    }

    /// Loads a compiled rule list from in-memory cache, then WebKit's on-disk bytecode store,
    /// compiling from `json` only on a cache miss. Concurrent callers for the same store & id share one task.
    static func load(
        baseIdentifier: String,
        json: String,
        store: WKContentRuleListStore? = nil,
        onResolved: ((_ fromCache: Bool) -> Void)? = nil
    ) async throws -> WKContentRuleList {
        guard let store = store ?? WKContentRuleListStore.default() else {
            throw NSError(domain: "ContentRuleCache", code: 2, userInfo: [NSLocalizedDescriptionKey: "WKContentRuleListStore.default() is unavailable"])
        }
        let id = versionedIdentifier(base: baseIdentifier, json: json)
        let bucket = bucket(for: store)
        if let cached = bucket.memory[id] {
            onResolved?(true)
            return cached
        }
        if let existing = bucket.inFlight[id] {
            let result = try await existing.value
            onResolved?(result.fromCache)
            return result.list
        }
        let task = Task<(list: WKContentRuleList, fromCache: Bool), Error> { @MainActor in
            if let existing = await lookUp(id, in: store) {
                bucket.insert(existing, for: id)
                return (existing, true)
            }
            compileCountForTesting &+= 1
            guard let compiled = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) else {
                throw NSError(domain: "ContentRuleCache", code: 1, userInfo: [NSLocalizedDescriptionKey: "WebKit returned nil for content rule list \(id)"])
            }
            await removeOlder(than: id, base: baseIdentifier, in: store)
            bucket.insert(compiled, for: id)
            return (compiled, false)
        }
        bucket.inFlight[id] = task
        defer { bucket.inFlight[id] = nil }
        let result = try await task.value
        onResolved?(result.fromCache)
        return result.list
    }

    /// A changed list gets a new id, so take the versions it replaces off the disk: `base` itself (how lists were
    /// saved before ids had a hash) and `base-` plus 16 hex digits. Pages already using one keep it.
    private static func removeOlder(than id: String, base: String, in store: WKContentRuleListStore) async {
        for old in await store.availableIdentifiers() ?? [] where old != id && isVersion(old, of: base) {
            do { try await store.removeContentRuleList(forIdentifier: old) } catch {
                AppLog.write("web rules: couldn't remove the old list \(old): \(error.localizedDescription)")
            }
        }
    }

    nonisolated static func isVersion(_ id: String, of base: String) -> Bool {
        if id == base { return true }
        guard id.hasPrefix(base + "-") else { return false }
        let hash = id.dropFirst(base.count + 1)
        return hash.count == 16 && hash.allSatisfy { $0.isHexDigit }
    }

    private static func lookUp(_ id: String, in store: WKContentRuleListStore) async -> WKContentRuleList? {
        await withCheckedContinuation { cont in
            store.lookUpContentRuleList(forIdentifier: id) { list, _ in
                cont.resume(returning: list)
            }
        }
    }

    /// Clears only the in-process cache (used by tests to exercise disk lookup vs compilation).
    static func clearMemoryCache() {
        buckets.removeAllObjects()
    }

    static func resetCompileCountForTesting() {
        compileCountForTesting = 0
    }

    static func memoryCountForTesting(in store: WKContentRuleListStore) -> Int {
        buckets.object(forKey: store)?.memory.count ?? 0
    }
}
