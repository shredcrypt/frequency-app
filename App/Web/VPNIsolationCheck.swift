import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-vpn-isolation <out-dir> --vpn-files <folder with US-1.conf and UK-1.conf>`): verifies two simultaneous live WireGuard
/// tunnels inside FrequencyTest, distinct exit IPs, zero HTTP/3 & WebRTC leaks, cookie isolation,
/// fail-closed kill switch, background AgentPage tunnel routing, secret-free logs, and UI cards.
@MainActor
enum VPNIsolationCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID),
              let i = args.firstIndex(of: "--check-vpn-isolation"),
              args.indices.contains(i + 1) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1], isDirectory: true)) }
    }

    private final class ProbeNavDelegate: NSObject, WKNavigationDelegate {
        var didFinish = false
        var didFail = false
        var errorCode = 0
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { didFinish = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            didFail = true; errorCode = ns.code
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            didFail = true; errorCode = ns.code
        }
    }

    private static func run(_ outDir: URL) async {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            AppLog.write("check vpn-isolation: \(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " " + detail)")
            if !ok { failures += 1 }
        }

        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        // Wait for frequency-core and initial tunnel list.
        for _ in 0..<100 where !AppModel.shared.core.isReady || !TunnelManager.shared.tunnelsLoaded {
            try? await Task.sleep(for: .milliseconds(100))
        }
        check("core_ready", AppModel.shared.core.isReady && TunnelManager.shared.tunnelsLoaded)

        let ig = InstagramProfiles.shared
        let tm = TunnelManager.shared
        let staleProfiles = ig.profiles.filter { $0.name.hasPrefix("account.") || $0.name.hasPrefix("Outbox check ") }
        for sp in staleProfiles { ig.remove(sp.id) }
        let staleTunnels = tm.tunnels.filter { $0.name.hasPrefix("US-1") || $0.name.hasPrefix("UK-1") || $0.name == "DeadTestWG" }
        for st in staleTunnels { _ = await tm.deleteTunnel(st.id) }
        if !staleProfiles.isEmpty || !staleTunnels.isEmpty {
            try? await Task.sleep(for: .milliseconds(500))
        }

        // Not from Downloads: macOS asks the person about that folder again after every rebuild, and the check would hang on it.
        let files = CommandLine.arguments.firstIndex(of: "--vpn-files").flatMap { i in
            CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : nil
        } ?? outDir.path
        let conf1URL = URL(fileURLWithPath: files).appendingPathComponent("US-1.conf")
        let conf2URL = URL(fileURLWithPath: files).appendingPathComponent("UK-1.conf")
        let conf1Raw = (try? String(contentsOf: conf1URL, encoding: .utf8)) ?? ""
        let conf2Raw = (try? String(contentsOf: conf2URL, encoding: .utf8)) ?? ""
        let secretSnippets = extractSecrets(from: [conf1Raw, conf2Raw])

        // 0. Measure baseline Mac egress IP and frequency-core RSS before tunnels start.
        let macBaselineIP = await fetchMacBaselineIP()
        let rssBeforeMB = coreRSSMB()
        let mac = MacAddressWatch.shared
        check("mac_address_confirmed", await mac.confirm(within: 30), mac.status.lastKnown ?? "none")
        AppLog.write("check vpn-isolation: mac baseline ip=\(macBaselineIP ?? "none") core_rss_before_mb=\(rssBeforeMB.map { String(format: "%.1f", $0) } ?? "?")")
        check("webkit_hardening_available", TunnelManager.webKitHardeningError() == nil)

        // 1. Import two WireGuard configs into FrequencyTest's encrypted SQLCipher DB.
        let oldCheckHome = InstagramProfiles.checkHome
        InstagramProfiles.checkHome = URL(string: "https://cloudflare.com/cdn-cgi/trace")

        // An account on the Mac's own connection leaves its addresses behind too, with no tunnel running or even saved.
        ig.forgetRemovedAccounts()
        if let realIP = mac.status.lastKnown {
            let noneSaved = tm.tunnels.isEmpty
            let sharedID = ig.addProfile(site: "instagram")
            ig.rename(sharedID, to: "account.shared")
            func noted(_ ip: String) async -> Bool {
                for _ in 0..<150 {
                    if ig.addressUses[sharedID]?.contains(where: { $0.ip == ip }) == true { return true }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return false
            }
            func macMoves(to ip: String) { mac.testAnswer { ip }; mac.networkChanged() }
            ig.setVPNMode(sharedID, .off)
            ig.wake(sharedID)
            let opened = await noted(realIP)
            macMoves(to: "198.51.100.77")
            let moved = await noted("198.51.100.77")
            ig.sleep(sharedID)

            // A real background ask, kept open long enough for the address to change under it.
            mac.testAnswer { "198.51.100.78" }
            let page = InstagramProfiles.checkHome!
            var job = AgentJob.Request(id: "vpn-check-shared", op: "read", site: "instagram", account: "account.shared",
                                       url: page.absoluteString, steps: [], script: "", seconds: 25)
            job.hold = 12
            job.clicks = ["body"]
            let target = AgentDesk.Target(store: WKWebsiteDataStore(forIdentifier: sharedID), who: "account.shared", label: "account.shared",
                                          lane: InstagramProfiles.lane(sharedID), url: page, profileID: sharedID)
            let run = AgentRun(job: job, target: target, legacy: false, asked: Date())
            var running = true
            let going = Task { await run.go(); running = false }
            let background = await noted("198.51.100.78")
            try? await Task.sleep(for: .seconds(3))
            let pageWasOpen = running && run.page != nil
            macMoves(to: "198.51.100.79")
            let backgroundMoved = await noted("198.51.100.79")
            await going.value
            try? FileManager.default.removeItem(at: AgentDesk.replies.appendingPathComponent("vpn-check-shared.json"))
            let quiet = !ig.needsMacAddress

            // The Mac's VPN goes off: what only runs over that VPN stops at once, and what waited in line doesn't open.
            for site in ["instagram", "fansly"] {
                let id = site == "instagram" ? sharedID : ig.addProfile(site: site)
                ig.setVPNMode(id, .system)
                func ask(_ name: String) -> AgentRun {
                    var job = job
                    job.id = "vpn-check-\(name)"; job.site = site
                    return AgentRun(job: job, target: AgentDesk.Target(store: WKWebsiteDataStore(forIdentifier: id), who: site, label: site,
                                                                       lane: InstagramProfiles.lane(id), url: page, profileID: id), legacy: false, asked: Date())
                }
                VPNWatch.shared.pretend(up: true)
                let open = ask("drop"), from = Date()
                var ended = false
                AgentDesk.shared.checkRuns.append(open)
                let working = Task { await open.go(); ended = true }
                for _ in 0..<100 where open.page?.web?.url?.host == nil { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(2))
                let wasOpen = !ended && open.page?.web != nil
                VPNWatch.shared.pretend(up: false)
                let pageGone = open.page?.web == nil
                await working.value
                let quick = Date().timeIntervalSince(from) < 25
                let late = ask("late"), lateFrom = Date()
                await late.go() // a page would stay open for 12 seconds
                let neverOpened = Date().timeIntervalSince(lateFrom) < 2
                let why = ["drop", "late"].map { name -> String in
                    let file = AgentDesk.replies.appendingPathComponent("vpn-check-\(name).json")
                    defer { try? FileManager.default.removeItem(at: file) }
                    let reply = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                    return reply?["ok"] as? Bool == false ? reply?["error"] as? String ?? "" : "ok"
                }
                AgentDesk.shared.checkRuns.removeAll()
                VPNWatch.shared.pretend(up: nil)
                if id != sharedID { ig.remove(id) }
                check("\(site)_background_page_stops_when_the_mac_vpn_drops", wasOpen && pageGone && quick && neverOpened && why.allSatisfy { $0.contains("VPN") },
                      "open=\(wasOpen) gone=\(pageGone) quick=\(quick) never_opened=\(neverOpened) said=\(why)")
            }

            ig.remove(sharedID)
            let kept = ig.removedAccounts.first { $0.id == sharedID }?.uses.count ?? 0
            mac.testAnswer(nil)
            mac.networkChanged()
            check("addresses_on_the_mac_connection_are_noted", noneSaved && opened && moved && background && pageWasOpen && backgroundMoved && quiet && kept == 4,
                  "none_saved=\(noneSaved) opened=\(opened) moved=\(moved) background=\(background) page_open=\(pageWasOpen) background_moved=\(backgroundMoved) quiet_after=\(quiet) kept=\(kept)")
        }

        let impRes = await tm.importFiles([conf1URL, conf2URL])
        let allImported = tm.tunnels
        guard let t1 = allImported.first(where: { $0.name.hasPrefix("US-1") }),
              let t2 = allImported.first(where: { $0.name.hasPrefix("UK-1") }) else {
            check("imported_two_tunnels", false, "errors=\(impRes.errors)")
            finishAndExit(outDir: outDir, failures: failures, cleanProfiles: [], cleanTunnels: [], restoreHome: oldCheckHome)
            return
        }
        check("imported_two_tunnels", impRes.errors.isEmpty, "t1=\(t1.name) t2=\(t2.name)")

        let p1ID = ig.addProfile(site: "instagram")
        let p2ID = ig.addProfile(site: "instagram")
        let p3ID = ig.addProfile(site: "instagram")
        ig.rename(p1ID, to: "account.us")
        ig.rename(p2ID, to: "account.uk")
        ig.rename(p3ID, to: "account.unassigned")

        // Keep clean state after test finishes.
        let cleanProfiles = [p1ID, p2ID, p3ID]
        let cleanTunnels = [t1.id, t2.id]

        // 2. Check double-assignment block before waking.
        ig.setTunnel(p1ID, tunnelID: t1.id)
        ig.setTunnel(p2ID, tunnelID: t2.id)
        let blockedOwner = TunnelPolicy.assignedOwner(of: t2.id, excluding: p1ID, profiles: ig.profileRefs())
        check("double_assignment_blocked", blockedOwner == "account.uk", "owner=\(blockedOwner ?? "nil")")
        // Attempt to assign t2 to p1 must be ignored.
        ig.setTunnel(p1ID, tunnelID: t2.id)
        check("set_tunnel_rejects_used_tunnel", ig.profiles.first { $0.id == p1ID }?.tunnelID == t1.id)

        // Render picker and real failure error card while both profiles exist.
        if let p1 = ig.profiles.first(where: { $0.id == p1ID }) {
            await picture(TunnelPickerCard(profile: p1, missing: false).environment(AppModel.shared),
                          CGSize(width: 520, height: 340), outDir.appendingPathComponent("picker-card.png"))
        }

        // Probe a real unreachable WireGuard tunnel and capture its plain-English error for error-card.png.
        let realFailMsg = await probeUnreachableTunnelError()
        let plainError = !realFailMsg.isEmpty
            && !realFailMsg.localizedCaseInsensitiveContains("http")
            && !realFailMsg.localizedCaseInsensitiveContains("context ")
            && !realFailMsg.localizedCaseInsensitiveContains("deadline")
            && !realFailMsg.localizedCaseInsensitiveContains("eof")
            && !realFailMsg.localizedCaseInsensitiveContains("wireguard")
            && !realFailMsg.localizedCaseInsensitiveContains("webrtc")
        check("plain_english_tunnel_error", plainError, realFailMsg)
        if let p1 = ig.profiles.first(where: { $0.id == p1ID }) {
            await picture(TunnelErrorCard(profile: p1, tunnelName: "DeadTestWG", message: realFailMsg).environment(AppModel.shared),
                          CGSize(width: 520, height: 320), outDir.appendingPathComponent("error-card.png"))
        }

        // 3. Wake both accounts simultaneously and verify distinct live exit IPs, no HTTP/3, no WebRTC.
        ig.wake(p1ID, userInitiated: true)
        ig.wake(p2ID, userInitiated: true)
        let (wv1, trace1) = await waitForTrace(profileID: p1ID, timeout: 35)
        let (wv2, trace2) = await waitForTrace(profileID: p2ID, timeout: 35)

        let ip1 = trace1["ip"] ?? ""
        let ip2 = trace2["ip"] ?? ""
        let loc1 = trace1["loc"] ?? ""
        let loc2 = trace2["loc"] ?? ""
        let http1 = trace1["http"] ?? ""
        let http2 = trace2["http"] ?? ""
        check("two_distinct_live_exit_ips",
              !ip1.isEmpty && !ip2.isEmpty && ip1 != ip2 && ip1 != (macBaselineIP ?? "") && ip2 != (macBaselineIP ?? "") && loc1 == "US" && loc2 == "GB",
              "ip1=\(ip1)(\(loc1)) ip2=\(ip2)(\(loc2)) mac=\(macBaselineIP ?? "?")")
        check("no_http3_bypass",
              !http1.lowercased().contains("http/3") && !http2.lowercased().contains("http/3") && !http1.isEmpty && !http2.isEmpty,
              "http1=\(http1) http2=\(http2)")

        let rtc1 = (try? await wv1?.evaluateJavaScript("typeof window.RTCPeerConnection")) as? String ?? "err"
        let rtc2 = (try? await wv2?.evaluateJavaScript("typeof window.RTCPeerConnection")) as? String ?? "err"
        let wt1 = (try? await wv1?.evaluateJavaScript("typeof window.WebTransport")) as? String ?? "err"
        let wt2 = (try? await wv2?.evaluateJavaScript("typeof window.WebTransport")) as? String ?? "err"
        check("zero_webrtc_leak",
              TunnelManager.runtimeHardeningVerified && rtc1 == "undefined" && rtc2 == "undefined" && wt1 == "undefined" && wt2 == "undefined",
              "verified=\(TunnelManager.runtimeHardeningVerified) rtc1=\(rtc1) rtc2=\(rtc2) wt1=\(wt1) wt2=\(wt2)")

        let c1Res = (try? await AppModel.shared.core.call("vpn.check", ["id": t1.id])) as? [String: Any]
        let c2Res = (try? await AppModel.shared.core.call("vpn.check", ["id": t2.id])) as? [String: Any]
        let dom1 = (c1Res?["domain_dials"] as? NSNumber)?.intValue ?? 0
        let ipDials1 = (c1Res?["ip_dials"] as? NSNumber)?.intValue ?? -1
        let dom2 = (c2Res?["domain_dials"] as? NSNumber)?.intValue ?? 0
        let ipDials2 = (c2Res?["ip_dials"] as? NSNumber)?.intValue ?? -1
        check("remote_dns_inside_tunnel",
              dom1 >= 1 && ipDials1 == 0 && dom2 >= 1 && ipDials2 == 0,
              "t1(dom=\(dom1),ip=\(ipDials1)) t2(dom=\(dom2),ip=\(ipDials2))")
        let rssTwoMB = coreRSSMB()
        let deltaStr = (rssBeforeMB != nil && rssTwoMB != nil) ? String(format: "%.1f", rssTwoMB! - rssBeforeMB!) : "?"
        AppLog.write("check vpn-isolation: core_rss_2tunnels_mb=\(rssTwoMB.map { String(format: "%.1f", $0) } ?? "?") delta_mb=\(deltaStr)")

        // Render Settings VPN Tunnels section while live.
        await picture(Form { VPNTunnelsSettingsSection() }.formStyle(.grouped).environment(AppModel.shared),
                      CGSize(width: 580, height: 280), outDir.appendingPathComponent("settings-vpn.png"))

        // 4. Verify cookie isolation, popup WebRTC hardening, and real Mac-IP collision enforcement.
        if let c1 = HTTPCookie(properties: [.name: "iso_probe", .value: "only_p1", .domain: ".example.com", .path: "/", .expires: Date().addingTimeInterval(3600)]) {
            let store1 = WKWebsiteDataStore(forIdentifier: p1ID)
            let store2 = WKWebsiteDataStore(forIdentifier: p2ID)
            await store1.httpCookieStore.setCookie(c1)
            let s1Has = await store1.httpCookieStore.allCookies().contains { $0.name == "iso_probe" }
            let s2Has = await store2.httpCookieStore.allCookies().contains { $0.name == "iso_probe" }
            check("cookie_isolation", s1Has && !s2Has, "s1=\(s1Has) s2=\(s2Has)")
        } else {
            check("cookie_isolation", false, "cookie init failed")
        }

        // Open an isolated popup window belonging to p2 and verify hardening + collision auto-close + real duplicate-ip-card.
        let popupCfg = WKWebViewConfiguration()
        popupCfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: p2ID)
        let popupHardened = TunnelManager.hardenWebConfiguration(popupCfg, isolatedTunnel: true)
        let popupWV = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: popupCfg)
        let parentWin = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: NSSize(width: 400, height: 300)),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        parentWin.isReleasedWhenClosed = false
        parentWin.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        PopupWindows.shared.present(popupWV, title: "Sign in", width: 400, height: 300, relativeTo: parentWin)
        popupWV.load(URLRequest(url: URL(string: "about:blank")!))
        try? await Task.sleep(for: .milliseconds(400))
        let popupRTC = (try? await popupWV.evaluateJavaScript("typeof window.RTCPeerConnection")) as? String ?? "err"
        let popupWT = (try? await popupWV.evaluateJavaScript("typeof window.WebTransport")) as? String ?? "err"
        check("popup_hardening_and_open",
              popupHardened && popupRTC == "undefined" && popupWT == "undefined" && PopupWindows.shared.isShowing(popupWV),
              "rtc=\(popupRTC) wt=\(popupWT)")
        check("no_system_link_previews", wv1?.allowsLinkPreview == false && wv2?.allowsLinkPreview == false && !popupWV.allowsLinkPreview)

        // Live sockets and video, which Instagram uses, work through the tunnel.
        if let wv2 {
            let before = await dials(t2.id)
            let live = await trafficProbe(wv2)
            let after = await dials(t2.id)
            check("websocket_and_video_go_through_tunnel",
                  live["socket"] == "open" && live["video"] == "loaded" && after.names >= before.names + 2 && after.numbers == 0,
                  "\(live) names \(before.names)->\(after.names) numbers=\(after.numbers)")
        }

        // The network changes and the Mac's own address can't be looked up for a while: open pages stay as they are,
        // nothing new opens, and the tab that waited opens by itself afterwards.
        let realIP = macBaselineIP ?? mac.status.lastKnown ?? ""
        let kept1 = ig.webViews[p1ID]
        mac.testAnswer { "" }
        mac.networkChanged()
        try? await Task.sleep(for: .milliseconds(300))
        let calm = ig.profiles.filter { $0.id == p1ID || $0.id == p2ID }.allSatisfy { ig.accessState(for: $0) == .ready }
        for _ in 0..<80 {
            if case .rechecking(_, true) = mac.status { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let saidFailed = mac.status == .rechecking(last: realIP, failed: true)
        check("lookup_failure_keeps_open_pages",
              calm && saidFailed && kept1 != nil && ig.webViews[p1ID] === kept1 && ig.isLive(p2ID), "status=\(mac.status)")
        ig.sleep(p2ID)
        ig.wake(p2ID)
        for _ in 0..<150 where ig.wakingIDs.contains(p2ID) { try? await Task.sleep(for: .milliseconds(100)) }
        let waiting = ig.profiles.first { $0.id == p2ID }.map { ig.accessState(for: $0) }
        check("nothing_new_opens_unconfirmed", !ig.isLive(p2ID) && waiting == .confirmingAddress(name: t2.name, failed: true), "\(String(describing: waiting))")
        let refusal = AgentDesk.blocked(lane: InstagramProfiles.lane(p2ID)) ?? ""
        check("send_refused_unconfirmed", refusal.contains("Nothing went out"), refusal)
        if let p2 = ig.profiles.first(where: { $0.id == p2ID }) {
            await picture(AddressCheckCard(profile: p2, tunnelName: t2.name, failed: true).environment(AppModel.shared),
                          CGSize(width: 520, height: 320), outDir.appendingPathComponent("address-card.png"))
        }
        mac.testAnswer { realIP }
        mac.tryNow()
        let (_, reopened) = await waitForTrace(profileID: p2ID, timeout: 25)
        check("waiting_tab_opens_by_itself", reopened["ip"] == ip2 && ig.webViews[p1ID] === kept1, "ip=\(reopened["ip"] ?? "")")

        // The tunnel drops while a page is loading: that page is loaded again when it is back, a finished one is not touched.
        if let now = tm.tunnels.first(where: { $0.id == t2.id }), let wv2Now = ig.webViews[p2ID], let wv1Now = ig.webViews[p1ID] {
            _ = try? await wv1Now.evaluateJavaScript("window.fqKept = 'yes'")
            wv2Now.load(TunnelManager.makeIsolatedRequest(url: URL(string: "https://cloudflare.com/cdn-cgi/trace?cutoff=1")!))
            try? await Task.sleep(for: .milliseconds(120)) // under way, not answered yet
            tm.handleEvent(event(now, .reconnecting))
            let remembered = AccountPageLoads.shared.isInterrupted(p2ID)
            let shown = ig.profiles.first { $0.id == p2ID }.map { ig.accessState(for: $0) }
            try? await Task.sleep(for: .milliseconds(500))
            let stoppedHere = !wv2Now.isLoading
            tm.handleEvent(event(now, .connected))
            var again: [String: String] = [:]
            for _ in 0..<80 where again["ip"] == nil {
                if wv2Now.url?.query == "cutoff=1" { again = await evalTrace(wv2Now) }
                try? await Task.sleep(for: .milliseconds(250))
            }
            let untouched = (try? await wv1Now.evaluateJavaScript("window.fqKept")) as? String == "yes"
            check("cut_off_page_loads_again",
                  remembered && stoppedHere && shown == .reconnecting(name: t2.name) && again["ip"] == ip2 && ig.webViews[p2ID] === wv2Now && untouched,
                  "remembered=\(remembered) stopped=\(stoppedHere) ip=\(again["ip"] ?? "") untouched=\(untouched)")

            // A site that can't be reached through a working tunnel says so, and Try Again is offered.
            wv2Now.load(TunnelManager.makeIsolatedRequest(url: URL(string: "https://frequency-check.invalid/")!))
            for _ in 0..<200 where AccountPageLoads.shared.failed[p2ID] == nil { try? await Task.sleep(for: .milliseconds(100)) }
            let said = AccountPageLoads.shared.failed[p2ID]?.message ?? ""
            check("failed_load_says_so", said.contains(t2.name), said)
            if let p2 = ig.profiles.first(where: { $0.id == p2ID }) {
                await picture(PageLoadErrorCard(profile: p2, message: said).environment(AppModel.shared),
                              CGSize(width: 520, height: 320), outDir.appendingPathComponent("page-error-card.png"))
            }
        } else {
            check("cut_off_page_loads_again", false, "missing page")
        }

        // The page dies during its leak check: a new page opens by itself. Twice in a row: it says so, Try Again works,
        // and no other account is closed for it.
        if let p1Before = ig.webViews[p1ID] {
            ig.sleep(p2ID)
            TunnelManager.testLeakChecks = [.noAnswer]
            ig.wake(p2ID)
            let (_, healed) = await waitForTrace(profileID: p2ID, timeout: 25)
            ig.sleep(p2ID)
            TunnelManager.testLeakChecks = [.noAnswer, .noAnswer]
            ig.wake(p2ID)
            for _ in 0..<150 where AccountPageLoads.shared.failed[p2ID] == nil { try? await Task.sleep(for: .milliseconds(100)) }
            let said = AccountPageLoads.shared.failed[p2ID]?.message ?? ""
            let nothingLoaded = ig.webViews[p2ID]?.url == nil
            ig.reload(p2ID)
            let (_, retried) = await waitForTrace(profileID: p2ID, timeout: 25)
            check("dead_page_is_not_a_leak",
                  healed["ip"] == ip2 && said.contains("Try again") && nothingLoaded && retried["ip"] == ip2
                  && TunnelManager.webKitHardeningError() == nil && ig.webViews[p1ID] === p1Before,
                  "healed=\(healed["ip"] ?? "") empty=\(nothingLoaded) retried=\(retried["ip"] ?? "") said=\(said.prefix(50))")
        } else {
            check("dead_page_is_not_a_leak", false, "missing page")
        }

        // The tunnel comes back on the address of the other account: the page closes and the address is never approved.
        if let now = tm.tunnels.first(where: { $0.id == t2.id }) {
            var moved = now
            moved.exitIP = ip1
            moved.held = true
            tm.handleEvent(event(moved, .connected))
            try? await Task.sleep(for: .milliseconds(700))
            let clash = ig.profiles.first { $0.id == p2ID }.map { ig.accessState(for: $0) }
            let closed = !ig.isLive(p2ID) && ig.isLive(p1ID)
            let stillHeld = tm.tunnels.first { $0.id == t2.id }.map { $0.held || $0.state == .stopped } ?? false
            tm.handleEvent(event(now, .connected))
            ig.wake(p2ID, userInitiated: true)
            let (_, back) = await waitForTrace(profileID: p2ID, timeout: 25)
            var isClash = false
            if case .duplicateIP(_, _, "account.us", _) = clash { isClash = true }
            if case .stopped = clash { isClash = true }
            check("changed_address_is_compared_first", closed && stillHeld && isClash && back["ip"] == ip2,
                  "closed=\(closed) held=\(stillHeld) state=\(String(describing: clash)) back=\(back["ip"] ?? "")")
        }

        // Simulate Mac VPN matching p2's exit IP mid-session: p1 stays live, p2 sleeps, popup closes, real duplicate card renders.
        mac.testAnswer { ip2 }
        mac.tryNow()
        for _ in 0..<50 where mac.status != .known(ip2) { try? await Task.sleep(for: .milliseconds(50)) }
        if let p1 = ig.profiles.first(where: { $0.id == p1ID }),
           let p2 = ig.profiles.first(where: { $0.id == p2ID }) {
            let p1State = ig.accessState(for: p1)
            let p2State = ig.accessState(for: p2)
            let popupClosed = !PopupWindows.shared.isShowing(popupWV)
            var matchedRealDup = false
            if case .duplicateIP(let tName, let dupIP, let otherAcc, let otherID) = p2State {
                matchedRealDup = (dupIP == ip2 && otherID == nil)
                await picture(DuplicateIPCard(profile: p2, tunnelName: tName, ip: dupIP, otherAccount: otherAcc, otherID: otherID).environment(AppModel.shared),
                              CGSize(width: 520, height: 320), outDir.appendingPathComponent("duplicate-ip-card.png"))
            }
            check("mid_session_mac_collision_closes_tab_and_popup",
                  p1State == .ready && ig.isLive(p1ID) && !ig.isLive(p2ID) && popupClosed && matchedRealDup,
                  "p1Live=\(ig.isLive(p1ID)) p2Live=\(ig.isLive(p2ID)) popupClosed=\(popupClosed) dup=\(matchedRealDup)")
        } else {
            check("mid_session_mac_collision_closes_tab_and_popup", false, "missing profile")
        }
        parentWin.close()

        // Back to the Mac's real address. With the clash gone, the account opens again when its tab is opened.
        mac.testAnswer(nil)
        mac.tryNow()
        for _ in 0..<150 where mac.status != .known(realIP) { try? await Task.sleep(for: .milliseconds(100)) }
        ig.wake(p2ID, userInitiated: true)
        let (wv2Recovered, _) = await waitForTrace(profileID: p2ID, timeout: 25)
        check("profile2_reopens_after_collision_cleared", wv2Recovered != nil && ig.isLive(p2ID))

        // 5. Fail-closed kill switch: stop Tunnel 1, verify Profile 1 cannot load direct (never leaks Mac IP),
        //    while Profile 2 stays connected cleanly on its UK IP.
        _ = try? await AppModel.shared.core.call("vpn.stop", ["id": t1.id])
        try? await Task.sleep(for: .milliseconds(800))
        check("profile1_slept_on_tunnel_stop", !ig.isLive(p1ID) && ig.isLive(p2ID))

        if let p1 = ig.profiles.first(where: { $0.id == p1ID }) {
            let store1 = WKWebsiteDataStore(forIdentifier: p1ID)
            let applied = tm.applyProxy(for: p1, to: store1)
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = store1
            TunnelManager.hardenWebConfiguration(cfg, isolatedTunnel: true)
            let killWV = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: cfg)
            let nav = ProbeNavDelegate()
            killWV.navigationDelegate = nav
            killWV.load(TunnelManager.makeIsolatedRequest(url: URL(string: "https://cloudflare.com/cdn-cgi/trace?kill=1")!))
            for _ in 0..<80 where !nav.didFail && !nav.didFinish {
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Sockets and video from a page of this account have no way out either.
            killWV.navigationDelegate = nil
            killWV.loadHTMLString("<body>closed</body>", baseURL: URL(string: "https://example.com/"))
            try? await Task.sleep(for: .milliseconds(800))
            let closed = await trafficProbe(killWV)
            check("websocket_and_video_fail_closed", closed["socket"] == "failed" && closed["video"]?.hasPrefix("failed") == true, "\(closed)")
            check("fail_closed_kill_switch", !applied && nav.didFail && !nav.didFinish, "applied=\(applied) fail=\(nav.didFail) err=\(nav.errorCode) finish=\(nav.didFinish)")
        }

        // Verify Profile 2 still loads over its UK tunnel while Profile 1's tunnel is down!
        if let wv2Active = ig.webViews[p2ID] ?? wv2 {
            wv2Active.load(TunnelManager.makeIsolatedRequest(url: URL(string: "https://cloudflare.com/cdn-cgi/trace?stillup=1")!))
            let trace2Still = await waitForTraceInView(wv2Active, timeout: 20)
            check("profile2_unaffected_by_profile1_stop", trace2Still["ip"] == ip2 && trace2Still["loc"] == "GB", "ip=\(trace2Still["ip"] ?? "")")
        } else {
            check("profile2_unaffected_by_profile1_stop", false, "wv2 nil")
        }

        // The first account's tunnel is off now, but Instagram has seen it on that address, so the second one can't open there.
        if let now = tm.tunnels.first(where: { $0.id == t2.id }) {
            var moved = now
            moved.exitIP = ip1
            moved.held = true
            tm.handleEvent(event(moved, .connected))
            try? await Task.sleep(for: .milliseconds(400))
            let state = ig.profiles.first { $0.id == p2ID }.map { TunnelPolicy.earlierUser(of: ip1, than: $0.id, among: ig.profileRefs(), now: Date())?.name }
            let closed = !ig.isLive(p2ID)
            let opened = tm.tunnels.first { $0.id == t1.id }?.state
            tm.handleEvent(event(now, .connected))
            ig.wake(p2ID, userInitiated: true)
            let (_, back) = await waitForTrace(profileID: p2ID, timeout: 25)
            check("address_of_a_sleeping_account_stays_taken", closed && opened == .stopped && state == "account.us" && back["ip"] == ip2,
                  "closed=\(closed) first_tunnel=\(String(describing: opened)) taken_by=\(String(describing: state))")
        }

        // Switching away while a tunnel is still connecting is no failure of that tunnel, and coming back right away works.
        let first = Task { await tm.acquire(tunnelID: t1.id, lease: "check-switch") }
        try? await Task.sleep(for: .milliseconds(120))
        tm.release(tunnelID: t1.id, lease: "check-switch", immediate: true)
        _ = await first.value
        let afterSwitch = tm.tunnels.first { $0.id == t1.id }?.state
        let second = Task { await tm.acquire(tunnelID: t1.id, lease: "check-switch") }
        try? await Task.sleep(for: .milliseconds(60))
        tm.release(tunnelID: t1.id, lease: "check-switch", immediate: true)
        let third = await tm.acquire(tunnelID: t1.id, lease: "check-switch")
        _ = await second.value
        var cameBack = false
        if case .success = third { cameBack = tm.tunnels.first { $0.id == t1.id }?.state == .connected }
        tm.release(tunnelID: t1.id, lease: "check-switch", immediate: true)
        check("switching_while_connecting_is_no_error", afterSwitch == .stopped && cameBack, "after=\(String(describing: afterSwitch)) back=\(cameBack)")

        // Fansly can't be put on a tunnel of its own, because its downloads would go around it.
        let fansly = ig.addProfile(site: "fansly")
        ig.setTunnel(fansly, tunnelID: t1.id)
        let refused = ig.profiles.first { $0.id == fansly }.map { $0.vpnMode == .system && $0.tunnelID == nil } ?? false
        ig.remove(fansly)
        check("fansly_stays_on_the_mac_vpn", refused)

        // 6. AgentDesk/AgentRun check:
        //    (a) Verify unassigned dedicated profile refuses background reads;
        //    (b) Sleep p2 (stopping t2), then run an AgentPage load through TunnelManager lease + AgentPage.load.
        let deskRefused = await checkAgentUnassignedRefusal(accountName: "account.unassigned")
        check("agent_refuses_unassigned_tunnel", deskRefused)

        ig.sleep(p2ID, immediateTunnelStop: true)
        for _ in 0..<50 where tm.tunnels.first(where: { $0.id == t2.id })?.state != .stopped {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let agentResult = await runAgentPageOverTunnel(profileID: p2ID, tunnelID: t2.id, expectedIP: ip2)
        check("agent_background_read_uses_tunnel", agentResult.ok, agentResult.detail)

        // A new account that takes over the tunnel of a removed one doesn't open on that account's address without asking.
        ig.remove(p1ID)
        ig.setTunnel(p3ID, tunnelID: t1.id)
        ig.wake(p3ID, userInitiated: true)
        var heir: TunnelAccessState?
        for _ in 0..<250 {
            heir = ig.profiles.first { $0.id == p3ID }.map { ig.accessState(for: $0) }
            if case .duplicateIP = heir { break }
            if ig.isLive(p3ID) { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let taken = heir == .duplicateIP(name: t1.name, ip: ip1, otherAccount: "account.us (removed)", otherID: p1ID)
        check("address_of_a_removed_account_stays_taken", taken && !ig.isLive(p3ID), "state=\(String(describing: heir))")
        tm.allowDuplicate(profileID: p3ID, otherID: p1ID, ip: ip1)
        ig.wake(p3ID, userInitiated: true)
        let (_, anyway) = await waitForTrace(profileID: p3ID, timeout: 25)
        check("open_anyway_still_works", anyway["ip"] == ip1, "ip=\(anyway["ip"] ?? "none")")

        // From the Mac's own connection to a tunnel: nothing may go on using the connections that are still open.
        do {
            func toTunnel() { // the address belongs to the removed account, which was allowed above
                ig.setTunnel(p3ID, tunnelID: t1.id)
                tm.allowDuplicate(profileID: p3ID, otherID: p1ID, ip: ip1)
            }
            ig.setVPNMode(p3ID, .off)
            ig.wake(p3ID, userInitiated: true)
            let (_, direct) = await waitForTrace(profileID: p3ID, timeout: 25)
            var holder: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: p3ID)
            let same = holder === ig.webViews[p3ID]?.configuration.websiteDataStore
            toTunnel()
            ig.wake(p3ID, userInitiated: true)
            var waited = true
            for _ in 0..<60 {
                if ig.isLive(p3ID) { waited = false }
                try? await Task.sleep(for: .milliseconds(100))
            }
            withExtendedLifetime(holder) {}
            holder = nil
            let (_, tunnelled) = await waitForTrace(profileID: p3ID, timeout: 40)
            check("no_old_connection_after_switching_to_a_tunnel", direct["ip"]?.isEmpty == false && direct["ip"] != ip1 && same && waited && tunnelled["ip"] == ip1,
                  "direct=\(direct["ip"] ?? "none") same_store=\(same) waited=\(waited) then=\(tunnelled["ip"] ?? "none")")

            // The same with one background ask at work and another one waiting in line.
            ig.setVPNMode(p3ID, .off)
            func ask(_ name: String) -> AgentRun {
                var job = AgentJob.Request(id: "vpn-check-\(name)", op: "read", site: "instagram", account: "account.unassigned",
                                           url: "https://cloudflare.com/cdn-cgi/trace?\(name)", steps: [], script: "", seconds: 25)
                job.clicks = ["body"]; job.hold = name == "busy" ? 25 : 0
                return AgentRun(job: job, target: AgentDesk.Target(store: WKWebsiteDataStore(forIdentifier: p3ID), who: "account.unassigned", label: "Instagram 3",
                                                                   lane: InstagramProfiles.lane(p3ID), url: URL(string: job.url), profileID: p3ID), legacy: false, asked: Date())
            }
            let busy = ask("busy")
            AgentDesk.shared.checkRuns = [busy]
            let working = Task { await busy.go() }
            for _ in 0..<100 where busy.page?.web?.url?.host == nil { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(1))
            let queued = AgentDesk.Target(store: WKWebsiteDataStore(forIdentifier: p3ID), who: "account.unassigned", label: "Instagram 3",
                                          lane: InstagramProfiles.lane(p3ID), url: URL(string: "https://cloudflare.com/cdn-cgi/trace?next"), profileID: p3ID)
            toTunnel()
            await working.value
            AgentDesk.shared.checkRuns = []
            withExtendedLifetime(queued) {}
            await ask("next").go()
            let file = AgentDesk.replies.appendingPathComponent("vpn-check-next.json")
            let reply = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            for name in ["busy", "next"] { try? FileManager.default.removeItem(at: AgentDesk.replies.appendingPathComponent("vpn-check-\(name).json")) }
            check("queued_ask_uses_the_new_tunnel", reply.contains("ip=\(ip1)"), "tunnel=\(reply.contains("ip=\(ip1)")) answered=\(!reply.isEmpty)")
        }

        // 7. Verify zero secrets in FrequencyTest logs.
        let logLeak = checkLogsForSecrets(secretSnippets)
        check("no_secrets_in_logs", logLeak == nil, logLeak ?? "")

        finishAndExit(outDir: outDir, failures: failures, cleanProfiles: cleanProfiles, cleanTunnels: cleanTunnels, restoreHome: oldCheckHome)
    }

    private static func dials(_ tunnelID: String) async -> (names: Int, numbers: Int) {
        let reply = (try? await AppModel.shared.core.call("vpn.check", ["id": tunnelID])) as? [String: Any]
        return ((reply?["domain_dials"] as? NSNumber)?.intValue ?? 0, (reply?["ip_dials"] as? NSNumber)?.intValue ?? -1)
    }

    private static func event(_ t: SavedTunnel, _ state: TunnelRunState) -> [String: Any] {
        ["id": t.id, "name": t.name, "endpoint": t.endpoint, "has_ipv6": t.hasIPv6, "state": state.rawValue,
         "exit_ip": t.exitIP, "country": t.country, "error": "", "held": t.held, "created_at": t.createdAt]
    }

    /// Opens a live socket and the start of a streamed video from inside the page.
    private static func trafficProbe(_ web: WKWebView) async -> [String: String] {
        let js = """
        const wait = (start) => new Promise(done => { const t = setTimeout(() => done('no answer'), 15000); start(r => { clearTimeout(t); done(r); }); });
        const socket = wait(done => { const s = new WebSocket('wss://ws.postman-echo.com/raw');
            s.onopen = () => { done('open'); s.close(); }; s.onerror = () => done('failed'); });
        const video = wait(done => { const v = document.createElement('video'); v.muted = true; v.preload = 'auto';
            v.onloadedmetadata = () => done('loaded'); v.onerror = () => done('failed ' + (v.error ? v.error.code + ' ' + v.error.message : ''));
            v.src = 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8';
            document.body.appendChild(v); v.load(); });
        return { socket: await socket, video: await video };
        """
        // WebKit doesn't load video for a page that is in no window. This one is far off every screen.
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        web.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        win.contentView?.addSubview(web)
        win.orderFront(nil)
        defer { web.removeFromSuperview(); win.close() }
        return (try? await web.callAsyncJavaScript(js, contentWorld: .page)) as? [String: String] ?? [:]
    }

    private static func finishAndExit(outDir: URL, failures: Int, cleanProfiles: [UUID], cleanTunnels: [String], restoreHome: URL?) {
        Task { @MainActor in
            InstagramProfiles.checkHome = restoreHome
            for pid in cleanProfiles { InstagramProfiles.shared.remove(pid) }
            InstagramProfiles.shared.forgetRemovedAccounts()
            for tid in cleanTunnels { _ = await TunnelManager.shared.deleteTunnel(tid) }
            try? await Task.sleep(for: .milliseconds(800))
            AppLog.write("check vpn-isolation: done failures=\(failures)")
            NSApp.terminate(nil)
        }
    }

    private static func waitForTrace(profileID: UUID, timeout: TimeInterval) async -> (WKWebView?, [String: String]) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let wv = InstagramProfiles.shared.webViews[profileID] {
                let parsed = await evalTrace(wv)
                if let ip = parsed["ip"], !ip.isEmpty {
                    return (wv, parsed)
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return (InstagramProfiles.shared.webViews[profileID], [:])
    }

    private static func waitForTraceInView(_ wv: WKWebView, timeout: TimeInterval) async -> [String: String] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let parsed = await evalTrace(wv)
            if let ip = parsed["ip"], !ip.isEmpty { return parsed }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return [:]
    }

    private static func evalTrace(_ wv: WKWebView) async -> [String: String] {
        guard let urlStr = wv.url?.absoluteString, urlStr.contains("cdn-cgi/trace"),
              let body = try? await wv.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String else {
            return [:]
        }
        var out: [String: String] = [:]
        for line in body.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                out[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return out
    }

    private static func fetchMacBaselineIP() async -> String? {
        guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: cfg)
        guard let (data, _) = try? await session.data(from: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            if line.hasPrefix("ip=") { return String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return nil
    }

    private static func checkAgentUnassignedRefusal(accountName: String) async -> Bool {
        let id = "vpn-check-" + UUID().uuidString
        let req: [String: Any] = [
            "id": id,
            "op": "read",
            "site": "instagram",
            "account": accountName,
            "url": "https://www.instagram.com/direct/inbox/",
            "seconds": 15,
        ]
        let reqFile = AgentDesk.requests.appendingPathComponent("\(id).json")
        let repFile = AgentDesk.replies.appendingPathComponent("\(id).json")
        try? AgentJob.encode(req).write(to: reqFile, options: .atomic)
        for _ in 0..<80 {
            if let data = try? Data(contentsOf: repFile),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                try? FileManager.default.removeItem(at: repFile)
                let ok = (obj["ok"] as? Bool) ?? true
                let err = (obj["error"] as? String) ?? ""
                return !ok && err.localizedCaseInsensitiveContains("Pick a VPN tunnel")
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private static func runAgentPageOverTunnel(profileID: UUID, tunnelID: String, expectedIP: String) async -> (ok: Bool, detail: String) {
        guard let profile = InstagramProfiles.shared.profiles.first(where: { $0.id == profileID }) else {
            return (false, "missing profile")
        }
        let lease = "agent:check-\(UUID().uuidString)"
        let acquired = await TunnelManager.shared.acquire(tunnelID: tunnelID, lease: lease)
        defer { TunnelManager.shared.release(tunnelID: tunnelID, lease: lease, immediate: true) }
        guard case .success = acquired else {
            return (false, "acquire failed")
        }
        let store = WKWebsiteDataStore(forIdentifier: profileID)
        guard TunnelManager.shared.applyProxy(for: profile, to: store) else {
            return (false, "applyProxy failed")
        }
        let traceURL = URL(string: "https://cloudflare.com/cdn-cgi/trace?agent=1")!
        let job = AgentJob.Request(id: "vpn-agent-page", op: "read", site: "instagram", account: profile.name,
                                   url: traceURL.absoluteString, steps: [], script: "", seconds: 25)
        let target = AgentDesk.Target(store: store, who: profile.name, label: "Instagram 2",
                                      lane: InstagramProfiles.lane(profileID), url: traceURL,
                                      profileID: profileID, isolatedTunnel: true)
        let run = AgentRun(job: job, target: target, legacy: false, asked: Date())
        let page = AgentPage()
        defer {
            page.close()
            AgentActivity.shared.finish(run.task, failure: nil, note: nil)
        }
        do {
            try await page.load(traceURL, for: run, store: store, timeout: 25, likeATab: false, isolatedTunnel: true)
            let body = try await page.text()
            let rtc = (try? await page.web?.evaluateJavaScript("typeof window.RTCPeerConnection")) as? String ?? "err"
            let wt = (try? await page.web?.evaluateJavaScript("typeof window.WebTransport")) as? String ?? "err"
            let hasExpectedIP = body.contains("ip=\(expectedIP)") && body.contains("loc=GB")
            return (hasExpectedIP && rtc == "undefined" && wt == "undefined", "rtc=\(rtc) wt=\(wt) matchedIP=\(hasExpectedIP)")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private static func extractSecrets(from configs: [String]) -> [String] {
        var out: [String] = []
        for raw in configs {
            for line in raw.split(separator: "\n") {
                let s = line.trimmingCharacters(in: .whitespaces)
                for prefix in ["PrivateKey", "PresharedKey"] {
                    if s.lowercased().hasPrefix(prefix.lowercased()), let eq = s.firstIndex(of: "=") {
                        let val = String(s[s.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                        if val.count >= 16 { out.append(val) }
                    }
                }
            }
        }
        return out
    }

    private static func checkLogsForSecrets(_ secrets: [String]) -> String? {
        let logDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/\(AppHome.logFolder(bundleID: AppHome.bundleID))")
        for file in ["app.log", "core.log"] {
            let url = logDir.appendingPathComponent(file)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for secret in secrets where text.contains(secret) {
                return "\(file) leaked a WireGuard secret!"
            }
        }
        return nil
    }

    private static func picture(_ view: some View, _ size: CGSize, _ url: URL) async {
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(600))
        if let v = win.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        win.contentView = nil
        win.close()
    }

    private static func probeUnreachableTunnelError() async -> String {
        let tm = TunnelManager.shared
        // RFC 5737 TEST-NET-1 unreachable endpoint + dummy test keys (never used in production).
        let deadConf = """
        [Interface]
        PrivateKey = YWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWE=
        Address = 10.2.0.2/32
        DNS = 10.2.0.1

        [Peer]
        PublicKey = YmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmI=
        Endpoint = 192.0.2.1:51820
        AllowedIPs = 0.0.0.0/0
        """
        let res = try? await AppModel.shared.core.call("vpn.import", ["items": [["name": "DeadTestWG", "config": deadConf]]])
        await tm.refreshTunnels()
        guard let dict = res as? [String: Any],
              let items = dict["items"] as? [[String: Any]],
              let tunnelDict = items.first?["tunnel"] as? [String: Any],
              let tid = tunnelDict["id"] as? String else {
            return "Couldn't import test config."
        }
        let outcome = await tm.acquire(tunnelID: tid, lease: "check-dead")
        tm.release(tunnelID: tid, lease: "check-dead", immediate: true)
        _ = await tm.deleteTunnel(tid)
        switch outcome {
        case .success:
            return ""
        case .failure(let err):
            return err.message
        }
    }

    private static func coreRSSMB() -> Double? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-ax", "-o", "rss=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") {
            if line.contains("FrequencyTest.app/Contents/Helpers/frequency-core") {
                let kbStr = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first ?? ""
                if let kb = Double(kbStr) { return kb / 1024.0 }
            }
        }
        return nil
    }
}
