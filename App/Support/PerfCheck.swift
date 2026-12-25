import AppKit
import WebKit

/// Test app only (`--check-perf`): measures the changed paths inside
/// the real compiled FrequencyTest binary with zero visible windows. Silent in Frequency.
@MainActor
enum PerfCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-perf") else { return }
        Task { @MainActor in
            await run()
        }
    }

    /// Measures maximum MainActor event-loop lag (ms) via a 1 ms timer while `work` runs to completion.
    private static func measureMainActorLag<T>(during work: () async throws -> T) async rethrows -> (result: T, maxLagMs: Double, wallMs: Double, ticks: Int) {
        var lastTick = CFAbsoluteTimeGetCurrent()
        var maxLagMs: Double = 0
        var ticks = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(1), repeating: .milliseconds(1), leeway: .microseconds(200))
        timer.setEventHandler {
            let now = CFAbsoluteTimeGetCurrent()
            let lagMs = max(0, (now - lastTick) * 1000 - 1.0)
            if lagMs > maxLagMs { maxLagMs = lagMs }
            lastTick = now
            ticks += 1
        }
        timer.resume()
        let wallStart = CFAbsoluteTimeGetCurrent()
        let result = try await work()
        let end = CFAbsoluteTimeGetCurrent()
        let wallMs = (end - wallStart) * 1000
        timer.cancel()
        // A block that lasts until the work ends never lets the timer fire, so count the last gap too.
        maxLagMs = max(maxLagMs, (end - lastTick) * 1000 - 1.0)
        return (result, maxLagMs, wallMs, ticks)
    }

    private static func run() async {
        AppLog.write("perf check: start")
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("freq-perf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        do {
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let key = Data(repeating: 0x2A, count: 32)
            let legacyURL = tmpDir.appendingPathComponent("legacy-v5.db")
            let v6URL = tmpDir.appendingPathComponent("modern-v6.db")
            try Database.writePerfFixture(url: legacyURL, key: key, withMailFlags: false, threadCount: 1500)
            try Database.writePerfFixture(url: v6URL, key: key, withMailFlags: true, threadCount: 1500)

            // 1. Startup: synchronous SQLCipher open on MainActor vs Database.openAsync off MainActor
            // (measured with a 1ms MainActor heartbeat across the entire awaited open).
            // Three rounds each, median, after the app's own launch work has settled.
            try await Task.sleep(for: .seconds(2))
            var syncLags: [Double] = [], asyncRuns: [(maxLagMs: Double, wallMs: Double, ticks: Int)] = []
            for _ in 0..<3 {
                syncLags.append(try await measureMainActorLag { try Database(url: v6URL, key: key) }.maxLagMs)
                let r = try await measureMainActorLag { try await Database.openAsync(url: v6URL, key: key) }
                asyncRuns.append((r.maxLagMs, r.wallMs, r.ticks))
            }
            let syncOpenMainMs = syncLags.sorted()[1]
            let asyncOpen = asyncRuns.sorted { $0.maxLagMs < $1.maxLagMs }[1]
            let v6DB = try await Database.openAsync(url: v6URL, key: key)
            let startupLagRatio = syncOpenMainMs / max(asyncOpen.maxLagMs, 0.1)
            AppLog.write(String(format: "perf check: PERF Startup MainActor max lag: sync=%.2fms vs openAsync=%.2fms (%.1fx lower lag, wall=%.1fms, ticks=%d)",
                                syncOpenMainMs, asyncOpen.maxLagMs, startupLagRatio, asyncOpen.wallMs, asyncOpen.ticks))

            // 2. SQLite Swift queries: pre-v6 fallback compatibility + v6 mail_flags parity & speedup.
            let legacyDB = try await Database.openAsync(url: legacyURL, key: key)
            let legacyOk = !legacyDB.hasMailFlags
            let v6Ok = v6DB.hasMailFlags
            let legacyArchive = legacyDB.chats(filter: .archive, limit: 200)
            let v6Archive = v6DB.chats(filter: .archive, limit: 200)
            let legacySent = legacyDB.chats(filter: .mailbox(1, "SENT"), limit: 200)
            let v6Sent = v6DB.chats(filter: .mailbox(1, "SENT"), limit: 200)
            let archiveParity = legacyArchive.map(\.id) == v6Archive.map(\.id) && !v6Archive.isEmpty
            let sentParity = legacySent.map(\.id) == v6Sent.map(\.id) && !v6Sent.isEmpty
            let iters = 15
            let tOld = CFAbsoluteTimeGetCurrent()
            for _ in 0..<iters { _ = legacyDB.chats(filter: .mailbox(1, "SENT"), limit: 200) }
            let oldSentMs = (CFAbsoluteTimeGetCurrent() - tOld) * 1000 / Double(iters)
            let tNew = CFAbsoluteTimeGetCurrent()
            for _ in 0..<iters { _ = v6DB.chats(filter: .mailbox(1, "SENT"), limit: 200) }
            let newSentMs = (CFAbsoluteTimeGetCurrent() - tNew) * 1000 / Double(iters)
            let sentSpeedup = oldSentMs / max(newSentMs, 0.01)
            AppLog.write(String(format: "perf check: PERF SQLite Swift Sent (1,500 threads): legacy=%.2fms vs mail_flags=%.2fms (%.1fx) | compat legacyHasFlags=%@ v6HasFlags=%@ parity=%@",
                                oldSentMs, newSentMs, sentSpeedup, "\(legacyOk)", "\(v6Ok)", "\(archiveParity && sentParity)"))

            // 3. MainActor responsiveness: 25 heavy legacy queries synchronously on MainActor vs off-main via db.read,
            // measuring MainActor heartbeat max lag over the entire awaited run, plus readIfNotCancelled skip check.
            let syncReads = await measureMainActorLag {
                for _ in 0..<25 { _ = legacyDB.chats(filter: .mailbox(1, "SENT"), limit: 200) }
            }
            let mainSyncBlockMs = syncReads.maxLagMs

            let asyncReads = await measureMainActorLag {
                var allOffMain = true
                for _ in 0..<25 {
                    let off = await legacyDB.read { db -> Bool in
                        _ = db.chats(filter: .mailbox(1, "SENT"), limit: 200)
                        return !Thread.isMainThread
                    }
                    if !off { allOffMain = false }
                }
                return allOffMain
            }
            let ranOffMain = asyncReads.result
            let cancelledTask = Task<Int?, Never> {
                try? await Task.sleep(for: .milliseconds(50))
                return await v6DB.readIfNotCancelled { _ in 1 }
            }
            cancelledTask.cancel()
            let skippedCancelled = await cancelledTask.value == nil
            let lagRatio = mainSyncBlockMs / max(asyncReads.maxLagMs, 0.1)
            AppLog.write(String(format: "perf check: PERF MainActor DB max lag (25 queries): sync=%.2fms vs db.read=%.2fms (%.1fx lower lag, wall=%.1fms, offMain=%@, cancelSkip=%@)",
                                mainSyncBlockMs, asyncReads.maxLagMs, lagRatio, asyncReads.wallMs, "\(ranOffMain)", "\(skippedCancelled)"))

            // One read queue: how long a list waits when it is asked for right behind a search. With the main
            // thread doing both, as before, it waited just as long and the window was stuck as well.
            var waits: [Double] = [], searchHits = 0
            for _ in 0..<9 {
                async let search = v6DB.read { $0.search("hello").count }
                await Task.yield()
                let t = CFAbsoluteTimeGetCurrent()
                _ = await v6DB.read { $0.chats(filter: .mailbox(1, "SENT"), limit: 200).count }
                waits.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
                searchHits = await search
            }
            AppLog.write(String(format: "perf check: PERF list behind a search on the one read queue (1,500 threads): median=%.2fms worst=%.2fms (search hits=%d)",
                                waits.sorted()[4], waits.max() ?? 0, searchHits))

            // 4. WebKit ContentRuleCache (2,500 rules) cold compile vs on-disk bytecode lookup.
            let ruleDir = tmpDir.appendingPathComponent("webkit-rules")
            try FileManager.default.createDirectory(at: ruleDir, withIntermediateDirectories: true)
            if let ruleStore = WKContentRuleListStore(url: ruleDir) {
                let rulesJSON = "[" + (0..<2500).map { i in
                    #"{"trigger":{"url-filter":"https?://([^/]+\\.)?tracker\#(i)\\.example\\.com/v\#(i % 7)/.*","load-type":["third-party"]},"action":{"type":"block"}}"#
                }.joined(separator: ",") + "]"
                ContentRuleCache.clearMemoryCache()
                let tCompile = CFAbsoluteTimeGetCurrent()
                _ = try await ContentRuleCache.load(baseIdentifier: "perf-privacy", json: rulesJSON, store: ruleStore)
                let compileMs = (CFAbsoluteTimeGetCurrent() - tCompile) * 1000
                ContentRuleCache.clearMemoryCache()
                let tDisk = CFAbsoluteTimeGetCurrent()
                var hitDisk = false
                _ = try await ContentRuleCache.load(baseIdentifier: "perf-privacy", json: rulesJSON, store: ruleStore) { hitDisk = $0 }
                let diskMs = (CFAbsoluteTimeGetCurrent() - tDisk) * 1000
                AppLog.write(String(format: "perf check: PERF WebKit ContentRuleCache (2,500 rules): compile=%.2fms vs disk=%.2fms (%.1fx, hitDisk=%@)",
                                    compileMs, diskMs, compileMs / max(diskMs, 0.01), "\(hitDisk)"))
            }

            // The same with Frequency's own ad and tracker list. The first one is only to get WebKit going.
            if let store = WKContentRuleListStore(url: ruleDir) {
                let real = try BrowserModel.privacyRulesJSON()
                let count = (try JSONSerialization.jsonObject(with: Data(real.utf8)) as? [Any])?.count ?? 0
                var compiles: [Double] = [], lookups: [Double] = []
                for i in 0..<6 {
                    ContentRuleCache.clearMemoryCache()
                    var t = CFAbsoluteTimeGetCurrent()
                    _ = try await ContentRuleCache.load(baseIdentifier: "perf-real-\(i)", json: real, store: store)
                    let compile = (CFAbsoluteTimeGetCurrent() - t) * 1000
                    ContentRuleCache.clearMemoryCache()
                    t = CFAbsoluteTimeGetCurrent()
                    _ = try await ContentRuleCache.load(baseIdentifier: "perf-real-\(i)", json: real, store: store)
                    if i > 0 { compiles.append(compile); lookups.append((CFAbsoluteTimeGetCurrent() - t) * 1000) }
                }
                let c = compiles.sorted()[2], l = lookups.sorted()[2]
                AppLog.write(String(format: "perf check: PERF Frequency's own ad list (%d rules): compile=%.2fms vs disk=%.2fms (%.1fx)", count, c, l, c / max(l, 0.01)))
            }

            // 5. A one-row lookup on the main thread that has to wait behind a big search on the read queue.
            var stalls: [Double] = []
            for _ in 0..<9 {
                async let search = v6DB.read { $0.search("hello").count }
                await Task.yield()
                let t = CFAbsoluteTimeGetCurrent()
                _ = v6DB.chat(7)
                stalls.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
                _ = await search
            }
            let searchAlone = CFAbsoluteTimeGetCurrent()
            _ = v6DB.search("hello")
            AppLog.write(String(format: "perf check: PERF main-thread lookup behind a 7,500-match search: median=%.2fms worst=%.2fms (that search on the main thread, as before: %.2fms)",
                                stalls.sorted()[4], stalls.max() ?? 0, (CFAbsoluteTimeGetCurrent() - searchAlone) * 1000))

            let allPass = searchHits > 0 && legacyOk && v6Ok && archiveParity && sentParity && ranOffMain && skippedCancelled
            AppLog.write("perf check: \(allPass ? "PASS" : "FAIL") — all paths give the same results as before")
        } catch {
            AppLog.write("perf check: FAIL — \(error)")
        }
        AppLog.write("perf check: done")
    }
}
