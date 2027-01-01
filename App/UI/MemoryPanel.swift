import SwiftUI

/// On-demand memory report. WebKit helpers are reparented to launchd, so they cannot be found by
/// walking Frequency's children; WebKit's data-store path in `lsof` is what tells us which tab owns
/// each helper. Chat tabs run inside Frequency itself and cannot have an exact per-tab number.
struct MemoryPanel: View {
    @Environment(AppModel.self) private var model
    @State private var browser = BrowserModel.shared
    @State private var flow = FlowMode.shared
    @State private var sample = MemorySample()
    @State private var busy = false

    private static let youtubeStore = "b7c2a5e8-4a3d-4f19-9a6e-60c1f2d4e8b1"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Memory", systemImage: "memorychip").font(.app(15, weight: .semibold))
                Spacer()
                Button { Task { await refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless).disabled(busy).help("Measure again")
            }
            Text(busy ? "Measuring…" : "Measured just now. Web pages have their own processes; chats share Frequency's.")
                .font(.caption).foregroundStyle(.secondary)

            Toggle(isOn: Binding(get: { flow.on }, set: { flow.on = $0 })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keep Everything Loaded").font(.app(12, weight: .medium))
                    Text(flow.on ? "On — pages stay in memory on purpose, so switching is instant."
                                 : "Off — pages you leave fall asleep to save memory.")
                        .font(.caption).foregroundStyle(flow.on ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .help("Same switch as Chats → Keep Everything Loaded (⇧⌘L)")

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Every tab, including the ones moved into the sidebar.
                    section("Tabs") {
                        ForEach(model.allTabs) { tab in
                            row(title: tab.title,
                                detail: detail(for: tab),
                                mb: memory(for: tab),
                                systemImage: icon(for: tab))
                        }
                    }

                    if !browser.tabs.isEmpty {
                        section("Browser pages") {
                            ForEach(browser.tabs) { tab in
                                row(title: tab.title.isEmpty ? "Untitled page" : tab.title,
                                    detail: tab.unloaded ? "Memory freed — click to load" : (tab.pinned ? "Kept open" : "Frees memory after 5 minutes away"),
                                    mb: sample.browserByID[tab.id] ?? 0,
                                    systemImage: tab.pinned ? "pin.fill" : "globe")
                            }
                        }
                    }

                    section("Total") {
                        row(title: "Frequency and its pages",
                            detail: "Everything counted together",
                            mb: sample.appMB + sample.webTotal,
                            systemImage: "app.badge")
                        row(title: "Shared WebKit pages",
                            detail: "Mail previews or helpers not tied to one tab",
                            mb: sample.otherMB,
                            systemImage: "square.stack.3d.up")
                    }
                }
            }

            HStack {
                Button("Free page memory") { freePageMemory() }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                Spacer()
                Text("Chat memory is shared — no made-up numbers.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .task { await refresh() }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.app(11, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(title: String, detail: String, mb: Int, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).font(.app(12)).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.app(12, weight: .medium)).lineLimit(1).snooped(9)
                Text(detail).font(.app(10)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            Text(mb == 0 ? "—" : "\(mb) MB").font(.app(12, weight: .semibold)).monospacedDigit()
        }
        .padding(.vertical, 3)
        .snoopArea()
    }

    private func icon(for tab: AppTab) -> String {
        switch tab.filter {
        case .webPage(_): return "globe"
        case .youtube: return "play.rectangle"
        case .stream: return "film.stack"
        case .history: return "clock.arrow.circlepath"
        case .imageStudio: return "sparkles.rectangle.stack"
        case .instagram: return "bubble.left.and.bubble.right"
        default: return "message"
        }
    }

    private func detail(for tab: AppTab) -> String {
        switch tab.filter {
        case .instagram(let id):
            let ig = InstagramProfiles.shared
            guard ig.isLive(id) else { return "Asleep — no page loaded" }
            if let p = ig.profiles.first(where: { $0.id == id }), p.usesDedicatedTunnel,
               let t = TunnelManager.shared.tunnels.first(where: { $0.id == p.tunnelID }) {
                return t.exitIP.isEmpty ? "Own page + \(t.name) tunnel" : "Own page + \(t.name) (\(t.exitIP))"
            }
            return "Its own page and process"
        case .webPage(let id):
            return browser.tabs.first { $0.id == id }?.unloaded == false ? "Its own page and process" : "Asleep — no page loaded"
        case .youtube:
            return YouTubeBrowser.shared.closed ? "Closed — no page loaded" : "Own page, separate sign-in"
        case .stream:
            return "Player stops when you leave the tab"
        case .history:
            return "A local list — no page loaded"
        case .imageStudio:
            return "Shares Frequency's memory. Freed when you close it"
        case .network, .all, .work, .personal, .archive, .lowPriority, .mail, .account, .mailbox:
            return "Shared with all chats in Frequency"
        }
    }

    private func memory(for tab: AppTab) -> Int {
        switch tab.filter {
        case .instagram(let id):
            return InstagramProfiles.shared.isLive(id) ? (sample.webByStore[id.uuidString.lowercased()] ?? 0) : 0
        case .youtube:
            return YouTubeBrowser.shared.closed ? 0 : (sample.webByStore[Self.youtubeStore] ?? 0)
        case .webPage(let id):
            return sample.browserByID[id] ?? 0
        case .stream:
            return 0 // the player reports its own number while it is active
        case .history:
            return 0 // SwiftUI list, no separate page
        case .imageStudio:
            return 0 // counted in Frequency itself
        case .network, .all, .work, .personal, .archive, .lowPriority, .mail, .account, .mailbox:
            return sample.appMB
        }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        async let sampled = MemorySampler.sample()
        async let perPageTask = BrowserMemory.probe()
        var result = await sampled
        let perPage = await perPageTask
        var browserByID: [String: Int] = [:]
        for (key, value) in perPage where key != "__other" { browserByID[key] = value }
        // BrowserMemory's "__other" counts every WebKit page not in a browser tab (YouTube,
        // Instagram, mail). Our own sampler already attributes those, so adding it would double count.
        result.browserByID = browserByID
        sample = result
        busy = false
        AppLog.write("memory: panel measured \(result.appMB + result.webTotal) MB across Frequency and its pages")
    }

    private func freePageMemory() {
        var freed = 0
        for tab in model.allTabs { // top bar and sidebar alike
            switch tab.filter {
            case .instagram, .webPage(_), .youtube:
                model.unloadTab(tab)
                freed += 1
            default: break
            }
        }
        AppLog.write("memory: freed page memory on request pages=\(freed)")
        UsageTelemetry.shared.noteAction("memory_action", detail: "free_all", extra: ["pages": freed, "via": "memory_panel"])
        Task { await refresh() }
    }
}

struct MemorySample {
    var appMB = 0
    var webTotal = 0
    var otherMB = 0
    var webByStore: [String: Int] = [:]
    var browserByID: [String: Int] = [:]
}

enum MemorySampler {
    static func sample() async -> MemorySample {
        let bundlePath = Bundle.main.bundlePath
        let bundleID = Bundle.main.bundleIdentifier ?? "local.frequency.app"
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let selfPID = Int(ProcessInfo.processInfo.processIdentifier)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = measureSync(bundlePath: bundlePath, bundleID: bundleID, homePath: homePath, selfPID: selfPID)
                continuation.resume(returning: result)
            }
        }
    }

    /// One page's WebKit memory, by its data-store id. Used by the YouTube memory check.
    static func webMB(forStore store: String) async -> Int {
        let s = await sample()
        return s.webByStore[store.lowercased()] ?? 0
    }

    static func webTotalMB() async -> Int {
        await sample().webTotal
    }

    private static func measureSync(bundlePath: String, bundleID: String, homePath: String, selfPID: Int) -> MemorySample {
        // 1. Single `ps` invocation to discover WebKit helpers and Frequency processes.
        let psOut = runProcess("/bin/ps", ["-ax", "-o", "pid=,comm="])
        var webkitPIDs: [Int] = []
        var appPIDs: [Int] = []
        for line in psOut.split(separator: "\n") {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard let sp = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }),
                  let pid = Int(trimmed[..<sp]) else { continue }
            let comm = trimmed[sp...].drop(while: { $0 == " " || $0 == "\t" })
            if comm.contains("com.apple.WebKit.WebContent")
                || comm.contains("com.apple.WebKit.GPU")
                || comm.contains("com.apple.WebKit.Networking") {
                webkitPIDs.append(pid)
            } else if comm.hasPrefix(bundlePath) {
                appPIDs.append(pid)
            }
        }

        // 2. Single batched `lsof -Fn` across all WebKit PIDs to attribute Frequency's helpers and WebsiteDataStore UUIDs.
        var webStoreByPID: [Int: String] = [:]
        if !webkitPIDs.isEmpty {
            let pidArg = webkitPIDs.map(String.init).joined(separator: ",")
            let lsofOut = runProcess("/usr/sbin/lsof", ["-Fn", "-p", pidArg])
            let webkitMarker = "\(homePath)/Library/WebKit/\(bundleID)"
            var currentPID = -1
            var belongsToApp = false
            var storeUUID: String?

            func flushCurrent() {
                if currentPID > 0, belongsToApp {
                    webStoreByPID[currentPID] = (storeUUID ?? "shared").lowercased()
                }
            }

            for line in lsofOut.split(separator: "\n") {
                if line.first == "p" {
                    flushCurrent()
                    currentPID = Int(line.dropFirst()) ?? -1
                    belongsToApp = false
                    storeUUID = nil
                } else if line.first == "n", currentPID > 0 {
                    let path = line.dropFirst()
                    if !belongsToApp, path.contains(webkitMarker) {
                        belongsToApp = true
                    }
                    if storeUUID == nil, let range = path.range(of: "WebsiteDataStore/") {
                        let after = path[range.upperBound...]
                        if after.count >= 36 {
                            let candidate = String(after.prefix(36))
                            if UUID(uuidString: candidate) != nil {
                                storeUUID = candidate
                            }
                        }
                    }
                }
            }
            flushCurrent()
        }

        // 3. Measure self in-process via task_vm_info; measure all other matching PIDs in ONE `footprint` call.
        var footprintsKB: [Int: Int] = [:]
        var selfAppMeasured = false
        if appPIDs.contains(selfPID) || appPIDs.isEmpty {
            if let bytes = selfFootprintBytes() {
                footprintsKB[selfPID] = Int(bytes / 1024)
                selfAppMeasured = true
            }
        }

        var targetPIDs: [Int] = Array(webStoreByPID.keys)
        for pid in appPIDs where pid != selfPID || !selfAppMeasured {
            targetPIDs.append(pid)
        }

        if !targetPIDs.isEmpty {
            var args = ["-f", "bytes", "--noCategories"]
            args.append(contentsOf: targetPIDs.map(String.init))
            let fpOut = runProcess("/usr/bin/footprint", args)
            parseFootprints(fpOut, into: &footprintsKB)
        }

        if footprintsKB.isEmpty && appPIDs.isEmpty && webStoreByPID.isEmpty {
            AppLog.write("memory: could not measure processes (footprint/lsof returned nothing)")
        }

        var result = MemorySample()
        var attributed = 0
        for pid in appPIDs {
            result.appMB += (footprintsKB[pid] ?? 0) / 1024
        }
        if appPIDs.isEmpty, let selfKB = footprintsKB[selfPID] {
            result.appMB += selfKB / 1024
        }
        for (pid, key) in webStoreByPID {
            let mb = (footprintsKB[pid] ?? 0) / 1024
            result.webTotal += mb
            result.webByStore[key, default: 0] += mb
            if key != "shared" { attributed += mb }
        }
        // Any helper not tied to one of our data stores is shown separately, never hidden.
        result.otherMB += max(0, result.webTotal - attributed)
        return result
    }

    private static func selfFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : nil
    }

    private static func parseFootprints(_ output: String, into map: inout [Int: Int]) {
        for line in output.split(separator: "\n") {
            guard let fpRange = line.range(of: "Footprint:"),
                  let openBracket = line.range(of: "[", options: .backwards, range: line.startIndex..<fpRange.lowerBound),
                  let closeBracket = line.range(of: "]:", range: openBracket.upperBound..<fpRange.lowerBound),
                  let pid = Int(line[openBracket.upperBound..<closeBracket.lowerBound]) else { continue }
            let tail = line[fpRange.upperBound...]
            let parts = tail.split(separator: " ", omittingEmptySubsequences: true)
            guard let val = parts.first.flatMap({ Double($0) }) else { continue }
            let unit = parts.dropFirst().first
            let kb: Double
            switch unit {
            case "GB": kb = val * 1_048_576
            case "MB": kb = val * 1024
            case "KB": kb = val
            default: kb = val / 1024 // bytes (-f bytes)
            }
            map[pid] = Int(kb)
        }
    }

    private static func runProcess(_ path: String, _ arguments: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}
