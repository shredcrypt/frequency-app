import AppKit
import WebKit
import XCTest

/// A tab must show one page, fitted to the tab. A second page left in the same holder is what
/// drew X under the YouTube bar.
final class PageMountTests: XCTestCase {
    func testPlaceKeepsOnlyTheCurrentPageAndFitsTheHolder() {
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let leftover = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 4000))
        let current = WKWebView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        holder.addSubview(leftover)

        PageMount.place(current, in: holder)

        XCTAssertEqual(holder.subviews.count, 1)
        XCTAssertTrue(holder.subviews.first === current)
        XCTAssertNil(leftover.superview)
        XCTAssertEqual(current.frame, holder.bounds)
    }

    func testWebPagesDoesNotLookInsideAPage() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let page = WKWebView(frame: root.bounds)
        root.addSubview(page)
        XCTAssertEqual(PageMount.webPages(in: root).count, 1)
    }

    func testDarkSurfaceColorIs212121InDarkMode() {
        let dark = NSAppearance(named: .darkAqua)
        let color = PageMount.surfaceColor(for: dark).usingColorSpace(.sRGB)!
        XCTAssertEqual(Int((color.redComponent * 255).rounded()), 0x21)
        XCTAssertEqual(Int((color.greenComponent * 255).rounded()), 0x21)
        XCTAssertEqual(Int((color.blueComponent * 255).rounded()), 0x21)

        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        holder.appearance = dark
        PageMount.applyDarkSafeBackground(to: holder)
        XCTAssertTrue(holder.wantsLayer)
        XCTAssertNotNil(holder.layer?.backgroundColor)
    }

    func testContentRuleCacheVersionedIdentifierTracksContentChanges() {
        let a = ContentRuleCache.versionedIdentifier(base: "test-rules", json: #"[{"trigger":{"url-filter":"a"},"action":{"type":"block"}}]"#)
        let a2 = ContentRuleCache.versionedIdentifier(base: "test-rules", json: #"[{"trigger":{"url-filter":"a"},"action":{"type":"block"}}]"#)
        let b = ContentRuleCache.versionedIdentifier(base: "test-rules", json: #"[{"trigger":{"url-filter":"b"},"action":{"type":"block"}}]"#)
        XCTAssertEqual(a, a2)
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix("test-rules-"))
    }

    @MainActor
    func testContentRuleCacheHitsDiskStoreAfterColdCompileAndIsMuchFaster() async throws {
        // Use an isolated temporary rule store so we leave zero state in the default WebKit store.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("freq-rule-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        guard let store = WKContentRuleListStore(url: tempDir) else {
            XCTFail("Failed to create temporary WKContentRuleListStore")
            return
        }

        // Build a realistic 2,500-rule privacy/ad-blocker list comparable to production WebKit blocklists.
        let rulesJSON = "[" + (0..<2500).map { i in
            #"{"trigger":{"url-filter":"https?://([^/]+\\.)?tracker\#(i)\\.example\\.com/v\#(i % 7)/.*","load-type":["third-party"]},"action":{"type":"block"}}"#
        }.joined(separator: ",") + "]"

        ContentRuleCache.clearMemoryCache()
        var firstFromCache = true
        let t0 = CFAbsoluteTimeGetCurrent()
        _ = try await ContentRuleCache.load(baseIdentifier: "test-privacy", json: rulesJSON, store: store) { firstFromCache = $0 }
        let compileMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        XCTAssertFalse(firstFromCache, "First load into an empty store must compile")

        // Second call with warm in-memory cache must hit immediately.
        var secondFromCache = false
        let tMem = CFAbsoluteTimeGetCurrent()
        _ = try await ContentRuleCache.load(baseIdentifier: "test-privacy", json: rulesJSON, store: store) { secondFromCache = $0 }
        let memHitMs = (CFAbsoluteTimeGetCurrent() - tMem) * 1000
        XCTAssertTrue(secondFromCache)

        // Simulate a fresh app launch by clearing in-memory cache; WebKit's on-disk bytecode lookup must hit.
        ContentRuleCache.clearMemoryCache()
        var diskFromCache = false
        let t1 = CFAbsoluteTimeGetCurrent()
        _ = try await ContentRuleCache.load(baseIdentifier: "test-privacy", json: rulesJSON, store: store) { diskFromCache = $0 }
        let diskLookupMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        let speedup = compileMs / max(diskLookupMs, 0.01)
        XCTAssertTrue(diskFromCache, "Re-load after memory clear must hit WebKit on-disk compiled cache")
        XCTAssertLessThan(diskLookupMs, compileMs / 10.0, "On-disk rule lookup (\(diskLookupMs)ms) should be much faster than cold compile (\(compileMs)ms)")
        print("PERF ContentRuleCache (2,500 rules): cold compile=\(String(format: "%.2f", compileMs))ms, disk lookup=\(String(format: "%.2f", diskLookupMs))ms (\(String(format: "%.1fx", speedup))), memory hit=\(String(format: "%.3f", memHitMs))ms")
    }

    @MainActor
    func testContentRuleCacheDeduplicatesConcurrentLoads() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("freq-rule-dedup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        guard let store = WKContentRuleListStore(url: tempDir) else {
            XCTFail("Failed to create temporary WKContentRuleListStore")
            return
        }
        let rulesJSON = #"[{"trigger":{"url-filter":"https?://ads\\.example\\.com"},"action":{"type":"block"}}]"#
        ContentRuleCache.clearMemoryCache()
        ContentRuleCache.resetCompileCountForTesting()
        var reportedFromCache: [Bool] = []
        let ids: Set<ObjectIdentifier> = try await withThrowingTaskGroup(of: ObjectIdentifier.self) { group in
            for _ in 0..<8 {
                group.addTask { @MainActor in
                    let list = try await ContentRuleCache.load(baseIdentifier: "test-dedup", json: rulesJSON, store: store) { fromCache in
                        reportedFromCache.append(fromCache)
                    }
                    return ObjectIdentifier(list)
                }
            }
            var seen = Set<ObjectIdentifier>()
            for try await oid in group { seen.insert(oid) }
            return seen
        }
        XCTAssertEqual(ContentRuleCache.compileCountForTesting, 1, "Concurrent callers for the same rule list must share a single compilation")
        XCTAssertEqual(ids.count, 1, "All coalesced callers must receive the exact same WKContentRuleList instance")
        XCTAssertTrue(reportedFromCache.allSatisfy { !$0 }, "Coalesced callers waiting on a cold compile must accurately report fromCache=false")
    }

    @MainActor
    func testContentRuleCacheIsolatesDistinctStores() async throws {
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("freq-store-a-\(UUID().uuidString)")
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("freq-store-b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        guard let storeA = WKContentRuleListStore(url: dirA),
              let storeB = WKContentRuleListStore(url: dirB) else {
            XCTFail("Failed to create temporary WKContentRuleListStore instances")
            return
        }
        let rulesJSON = #"[{"trigger":{"url-filter":"https?://track\\.example\\.com"},"action":{"type":"block"}}]"#
        ContentRuleCache.clearMemoryCache()
        ContentRuleCache.resetCompileCountForTesting()

        var fromCacheA = true
        var fromCacheB = true
        _ = try await ContentRuleCache.load(baseIdentifier: "isolated", json: rulesJSON, store: storeA) { fromCacheA = $0 }
        _ = try await ContentRuleCache.load(baseIdentifier: "isolated", json: rulesJSON, store: storeB) { fromCacheB = $0 }
        XCTAssertFalse(fromCacheA)
        XCTAssertFalse(fromCacheB, "A second distinct store must not reuse another store's compiled entry")
        XCTAssertEqual(ContentRuleCache.compileCountForTesting, 2)
    }

    @MainActor
    func testContentRuleCacheCapsMemoryPerStore() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("freq-store-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        guard let store = WKContentRuleListStore(url: tempDir) else {
            XCTFail("Failed to create temporary WKContentRuleListStore")
            return
        }
        ContentRuleCache.clearMemoryCache()
        for i in 0..<(ContentRuleCache.maxEntriesPerStore + 4) {
            let json = #"[{"trigger":{"url-filter":"https?://cap\#(i)\\.example\\.com"},"action":{"type":"block"}}]"#
            _ = try await ContentRuleCache.load(baseIdentifier: "cap-\(i)", json: json, store: store)
        }
        XCTAssertEqual(ContentRuleCache.memoryCountForTesting(in: store), ContentRuleCache.maxEntriesPerStore,
                       "In-process rule cache must stay bounded at maxEntriesPerStore")
    }

    @MainActor
    func testChangedRulesReplaceTheOldListOnDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freq-store-old-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: dir))
        func rules(_ host: String) -> String { #"[{"trigger":{"url-filter":"\#(host)"},"action":{"type":"block"}}]"# }
        ContentRuleCache.clearMemoryCache()
        _ = try await store.compileContentRuleList(forIdentifier: "ads", encodedContentRuleList: rules("before")) // saved without a hash
        _ = try await ContentRuleCache.load(baseIdentifier: "ads-other", json: rules("x"), store: store)
        _ = try await ContentRuleCache.load(baseIdentifier: "ads", json: rules("one"), store: store)
        _ = try await ContentRuleCache.load(baseIdentifier: "ads", json: rules("two"), store: store)
        let left = Set(await store.availableIdentifiers() ?? [])
        XCTAssertEqual(left, [ContentRuleCache.versionedIdentifier(base: "ads", json: rules("two")),
                              ContentRuleCache.versionedIdentifier(base: "ads-other", json: rules("x"))])
    }
}
