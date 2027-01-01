import AppKit
import SwiftUI

enum TunnelModeConfirm {
    @MainActor
    static func confirmDirectConnection(for profile: IGProfile) -> Bool {
        guard profile.requireVPN else { return true }
        let box = NSAlert()
        box.messageText = "Turn off VPN for \(profile.name)?"
        box.informativeText = "This account will reload directly on your Mac's connection and share your Mac's IP address."
        box.addButton(withTitle: "Turn Off VPN").hasDestructiveAction = true
        box.addButton(withTitle: "Cancel")
        return box.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    static func confirmSharedMacVPN(for profile: IGProfile) -> Bool {
        if !TunnelPolicy.mayUseOwnTunnel(site: profile.site) || (profile.requireVPN && profile.vpnMode == .system) { return true }
        let box = NSAlert()
        box.messageText = "Use Mac's shared VPN for \(profile.name)?"
        box.informativeText = "This connects \(profile.name) through your Mac's VPN instead of its own tunnel, sharing the Mac VPN's IP address with your Mac and every other account using it."
        box.addButton(withTitle: "Use Shared VPN").hasDestructiveAction = true
        box.addButton(withTitle: "Cancel")
        return box.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    static func confirmDuplicateIPOverride(profileName: String, otherAccount: String, ip: String) -> Bool {
        let box = NSAlert()
        box.messageText = "Open \(profileName) on shared address \(ip)?"
        box.informativeText = "\(profileName) will share \(ip) with \(otherAccount). Pick a different tunnel instead unless you are sure."
        box.addButton(withTitle: "Open Anyway").hasDestructiveAction = true
        box.addButton(withTitle: "Cancel")
        return box.runModal() == .alertFirstButtonReturn
    }
}

enum TunnelImportFeedback {
    @MainActor
    static func report(imported: [SavedTunnel], skipped: Int, errors: [String], to model: AppModel) {
        if !errors.isEmpty {
            let added = imported.isEmpty ? [] : ["Added \(imported.count) VPN tunnel\(imported.count == 1 ? "" : "s"). Not added:"]
            model.notice = (added + errors).joined(separator: "\n")
        } else if !imported.isEmpty {
            let skipNote = skipped > 0 ? " (\(skipped) already saved)" : ""
            model.notice = "Added \(imported.count) VPN tunnel\(imported.count == 1 ? "" : "s")\(skipNote)."
        } else if skipped > 0 {
            model.notice = "Those VPN files were already imported."
        }
    }
}

/// Shared VPN tunnel submenu for sidebar, top-bar tab, and Settings account rows.
struct ProfileVPNMenu: View {
    let profile: IGProfile
    @State private var ig = InstagramProfiles.shared
    @State private var tm = TunnelManager.shared
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu(ownTunnel ? "VPN Tunnel" : "VPN") {
            Text(statusLine)
            if profile.usesDedicatedTunnel { Text("Voice and video calls are off in this tab") }
            Divider()
            if ownTunnel { tunnelItems }
            Button {
                if TunnelModeConfirm.confirmSharedMacVPN(for: profile) {
                    ig.setVPNMode(profile.id, .system)
                }
            } label: {
                HStack {
                    if profile.requireVPN && profile.vpnMode == .system { Image(systemName: "checkmark") }
                    Text(ownTunnel ? "Use Mac's Shared VPN" : "Only Connect With Mac's VPN On")
                }
            }
            Button {
                if TunnelModeConfirm.confirmDirectConnection(for: profile) {
                    ig.setVPNMode(profile.id, .off)
                }
            } label: {
                HStack {
                    if !profile.requireVPN || profile.vpnMode == .off { Image(systemName: "checkmark") }
                    Text("No VPN (Direct)")
                }
            }
        }
    }

    /// Fansly and WeChat only know the Mac's own VPN (see `TunnelPolicy.mayUseOwnTunnel`).
    private var ownTunnel: Bool { TunnelPolicy.mayUseOwnTunnel(site: profile.site) }

    @ViewBuilder
    private var tunnelItems: some View {
            if tm.tunnels.isEmpty {
                Button("No VPN tunnels imported yet") {}.disabled(true)
            } else {
                let refs = ig.profileRefs()
                ForEach(tm.tunnels) { t in
                    let selected = profile.usesDedicatedTunnel && profile.tunnelID == t.id
                    let owner = TunnelPolicy.assignedOwner(of: t.id, excluding: profile.id, profiles: refs)
                    let sharedEP = TunnelPolicy.sharedEndpointOwner(for: t, excluding: profile.id, tunnels: tm.tunnels, profiles: refs)
                    let macVPN = tm.activeSystemVPNs.contains(t.name)
                    Button {
                        ig.setTunnel(profile.id, tunnelID: t.id)
                    } label: {
                        HStack {
                            if selected { Image(systemName: "checkmark") }
                            Text(menuLabel(for: t, owner: owner, sharedEP: sharedEP, macVPN: macVPN))
                        }
                    }
                    .disabled(owner != nil)
                }
            }
            Divider()
            Button("Import VPN Files…") {
                presentImportAndNotice(assignSingleTo: profile.id)
            }
            if profile.usesDedicatedTunnel, let tid = profile.tunnelID,
               tm.tunnels.first(where: { $0.id == tid })?.state == .connected {
                Button("Check Connection") {
                    Task {
                        switch await tm.checkTunnel(tid) {
                        case .success(let info):
                            let loc = info.country.isEmpty ? "" : " (\(info.country))"
                            model.notice = "\(profile.name) is on \(info.ip)\(loc) · \(info.latencyMS) ms"
                        case .failure(let err):
                            model.notice = err.message
                        }
                    }
                }
            }
            Divider()
    }

    private var statusLine: String {
        switch ig.accessState(for: profile) {
        case .ready:
            if profile.vpnMode == .off { return "No VPN (direct connection)" }
            if profile.vpnMode == .system { return "Using Mac's shared VPN" }
            if let t = tm.tunnels.first(where: { $0.id == profile.tunnelID }) {
                let loc = t.country.isEmpty ? "" : " (\(t.country))"
                return t.exitIP.isEmpty ? t.name : "\(t.name) · \(t.exitIP)\(loc)"
            }
            return "Connected"
        case .stopped(let name): return "\(name) · asleep"
        case .connecting(let name): return "Connecting \(name)…"
        case .reconnecting(let name): return "Reconnecting \(name)…"
        case .confirmingAddress: return "Checking your Mac's own address…"
        case .needsSystemVPN: return "Waiting for Mac's VPN"
        case .needsTunnelSelection: return "No tunnel picked yet"
        case .tunnelMissing: return "Picked tunnel was removed"
        case .tunnelError(let name, _, _): return "\(name) · disconnected"
        case .duplicateIP(let name, let ip, _, _): return "\(name) · same IP (\(ip))"
        }
    }

    private func menuLabel(for t: SavedTunnel, owner: String?, sharedEP: String?, macVPN: Bool) -> String {
        if let owner { return "\(t.name) — used by \(owner)" }
        var tags: [String] = []
        if !t.exitIP.isEmpty {
            tags.append(t.country.isEmpty ? t.exitIP : "\(t.exitIP), \(t.country)")
        }
        if macVPN { tags.append("on Mac VPN") }
        if let sharedEP { tags.append("same server as \(sharedEP)") }
        return tags.isEmpty ? t.name : "\(t.name) (\(tags.joined(separator: " · ")))"
    }

    private func presentImportAndNotice(assignSingleTo profileID: UUID?) {
        tm.presentImportPanel { imported, skipped, errors in
            if imported.count == 1, let pid = profileID,
               let cur = ig.profiles.first(where: { $0.id == pid }), cur.tunnelID == nil {
                ig.setTunnel(pid, tunnelID: imported[0].id)
            }
            TunnelImportFeedback.report(imported: imported, skipped: skipped, errors: errors, to: model)
        }
    }
}

/// Calm, plain-words card shown inside an Instagram/Fansly pane whenever a tunnel needs attention.
struct TunnelPickerCard: View {
    let profile: IGProfile
    let missing: Bool
    @State private var ig = InstagramProfiles.shared
    @State private var tm = TunnelManager.shared
    @Environment(AppModel.self) private var model

    var body: some View {
        let refs = ig.profileRefs()
        VStack(spacing: 14) {
            Image(systemName: "lock.shield").font(.app(38)).foregroundStyle(.secondary)
            Text(missing ? "Pick another VPN tunnel for \(profile.name)" : "Pick a VPN tunnel for \(profile.name)")
                .font(.app(15, weight: .semibold))
            Text("Each Instagram account uses its own VPN tunnel and IP address, separate from your Mac and other tabs.")
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)

            if tm.tunnels.isEmpty {
                Button("Import VPN Files…") { importFiles() }
                    .buttonStyle(.borderedProminent)
                sharedVPNButton
            } else {
                Group {
                    if tm.tunnels.count > 4 {
                        ScrollView { tunnelRows(refs: refs) }
                            .frame(maxWidth: 420, maxHeight: 240)
                    } else {
                        tunnelRows(refs: refs)
                            .frame(maxWidth: 420)
                    }
                }

                HStack(spacing: 12) {
                    Button("Import VPN Files…") { importFiles() }
                    sharedVPNButton
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { tm.refreshSystemVPNs() }
    }

    private var sharedVPNButton: some View {
        Button("Use Mac's Shared VPN") {
            if TunnelModeConfirm.confirmSharedMacVPN(for: profile) {
                ig.setVPNMode(profile.id, .system)
            }
        }
        .buttonStyle(.borderless).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func tunnelRows(refs: [TunnelProfileRef]) -> some View {
        VStack(spacing: 6) {
            ForEach(tm.tunnels) { t in
                let owner = TunnelPolicy.assignedOwner(of: t.id, excluding: profile.id, profiles: refs)
                let sharedEP = TunnelPolicy.sharedEndpointOwner(for: t, excluding: profile.id, tunnels: tm.tunnels, profiles: refs)
                let macVPN = tm.activeSystemVPNs.contains(t.name)
                Button {
                    ig.setTunnel(profile.id, tunnelID: t.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: owner == nil ? "shield.lefthalf.filled" : "lock.fill")
                            .foregroundStyle(owner == nil ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name).font(.app(13, weight: .medium))
                            Text(rowSubtitle(t, owner: owner, sharedEP: sharedEP, macVPN: macVPN))
                                .font(.app(11)).foregroundStyle(macVPN || sharedEP != nil ? .orange : .secondary)
                        }
                        Spacer()
                        if owner == nil {
                            Text("Use").font(.app(12, weight: .medium)).foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(owner == nil ? 0.05 : 0.02)))
                }
                .buttonStyle(.plain)
                .disabled(owner != nil)
            }
        }
    }

    private func rowSubtitle(_ t: SavedTunnel, owner: String?, sharedEP: String?, macVPN: Bool) -> String {
        if let owner { return "Used by \(owner)" }
        var parts: [String] = []
        if !t.exitIP.isEmpty {
            let loc = t.country.isEmpty ? "" : " (\(t.country))"
            parts.append("IP address \(t.exitIP)\(loc)")
        } else {
            parts.append("Ready to connect")
        }
        if macVPN { parts.append("active on Mac VPN") }
        if let sharedEP { parts.append("same server as \(sharedEP)") }
        return parts.joined(separator: " · ")
    }

    private func importFiles() {
        tm.presentImportPanel { imported, skipped, errors in
            if imported.count == 1, profile.tunnelID == nil {
                ig.setTunnel(profile.id, tunnelID: imported[0].id)
            }
            TunnelImportFeedback.report(imported: imported, skipped: skipped, errors: errors, to: model)
        }
    }
}

struct TunnelConnectingCard: View {
    let profile: IGProfile
    let tunnelName: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text("Connecting \(tunnelName)…").font(.app(15, weight: .semibold))
            Text("Checking the tunnel and its IP address before opening \(profile.name).")
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            ChangeTunnelMenu(profile: profile, label: "Change Tunnel…")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct TunnelReconnectingCard: View {
    let profile: IGProfile
    let tunnelName: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text("Reconnecting \(tunnelName)…").font(.app(15, weight: .semibold))
            Text("Your page is paused until the tunnel comes back so it won't use your Mac's address.")
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420)
            ChangeTunnelMenu(profile: profile, label: "Change Tunnel…")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct TunnelErrorCard: View {
    let profile: IGProfile
    let tunnelName: String
    let message: String
    var canRetry: Bool = true
    @State private var ig = InstagramProfiles.shared

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").font(.app(36)).foregroundStyle(.orange)
            Text(canRetry ? "\(tunnelName) couldn't connect" : "\(profile.name) can't be opened safely")
                .font(.app(15, weight: .semibold))
            Text(message)
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 440)
            HStack(spacing: 10) {
                if canRetry {
                    Button("Try Again") { ig.wake(profile.id, userInitiated: true) }
                        .buttonStyle(.borderedProminent)
                }
                ChangeTunnelMenu(profile: profile, label: "Change Tunnel…")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The tunnel is fine; what is missing is the Mac's own address to compare it with. Opens by itself.
struct AddressCheckCard: View {
    let profile: IGProfile
    let tunnelName: String
    let failed: Bool

    var body: some View {
        VStack(spacing: 12) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.app(36)).foregroundStyle(.orange)
            } else {
                ProgressView().controlSize(.regular)
            }
            Text(failed ? "Couldn't check your Mac's own address" : "Checking your Mac's own address…")
                .font(.app(15, weight: .semibold))
            Text("\(tunnelName) is connected. Before \(profile.name) opens, Frequency makes sure its address is different from your Mac's."
                 + (failed ? " It keeps trying and opens the page by itself. Check your Mac's internet connection." : ""))
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 440)
            if failed {
                Button("Try Again") { MacAddressWatch.shared.tryNow() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// The site's page didn't load. With a tunnel: although the tunnel is up.
struct PageLoadErrorCard: View {
    let profile: IGProfile
    let message: String
    @State private var ig = InstagramProfiles.shared

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").font(.app(36)).foregroundStyle(.orange)
            Text("\(profile.name)'s page didn't load").font(.app(15, weight: .semibold))
            Text(message)
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 440)
            HStack(spacing: 10) {
                Button("Try Again") { ig.reload(profile.id) }.buttonStyle(.borderedProminent)
                if profile.usesDedicatedTunnel { ChangeTunnelMenu(profile: profile, label: "Change Tunnel…") }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// The site hasn't answered yet. The page is being opened again by itself.
struct PageSlowCard: View {
    let profile: IGProfile

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text("Opening \(profile.name)…").font(.app(15, weight: .semibold))
            Text("\(profile.siteName) is slow to answer. Frequency keeps trying, you don't have to do anything.")
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 440)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct DuplicateIPCard: View {
    let profile: IGProfile
    let tunnelName: String
    let ip: String
    let otherAccount: String
    var otherID: UUID? = nil
    @State private var ig = InstagramProfiles.shared
    @State private var tm = TunnelManager.shared

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").font(.app(36)).foregroundStyle(.orange)
            Text("Same IP address as \(otherAccount)").font(.app(15, weight: .semibold))
            Text(otherID == nil
                 ? "\(tunnelName) connected to \(ip), which \(otherAccount) is already using. Pick a different tunnel so each account stays on its own address."
                 : "\(tunnelName) connected to \(ip). \(otherAccount) uses that address, or used it in the last 30 days. Pick a different tunnel so each account stays on its own address.")
                .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 440)
            HStack(spacing: 10) {
                ChangeTunnelMenu(profile: profile, label: "Pick Another Tunnel")
                    .buttonStyle(.borderedProminent)
                if let otherID {
                    Button("Open Anyway") {
                        if TunnelModeConfirm.confirmDuplicateIPOverride(profileName: profile.name, otherAccount: otherAccount, ip: ip) {
                            tm.allowDuplicate(profileID: profile.id, otherID: otherID, ip: ip)
                            ig.wake(profile.id, userInitiated: true)
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ChangeTunnelMenu: View {
    let profile: IGProfile
    let label: String
    @State private var ig = InstagramProfiles.shared
    @State private var tm = TunnelManager.shared
    @Environment(AppModel.self) private var model

    var body: some View {
        let refs = ig.profileRefs()
        Menu(label) {
            ForEach(tm.tunnels) { t in
                let owner = TunnelPolicy.assignedOwner(of: t.id, excluding: profile.id, profiles: refs)
                let macVPN = tm.activeSystemVPNs.contains(t.name)
                let sharedEP = TunnelPolicy.sharedEndpointOwner(for: t, excluding: profile.id, tunnels: tm.tunnels, profiles: refs)
                let note = owner.map { "\(t.name) — used by \($0)" } ?? {
                    var tags: [String] = []
                    if macVPN { tags.append("on Mac VPN") }
                    if let sharedEP { tags.append("same server as \(sharedEP)") }
                    return tags.isEmpty ? t.name : "\(t.name) (\(tags.joined(separator: " · ")))"
                }()
                Button(note) {
                    ig.setTunnel(profile.id, tunnelID: t.id)
                }
                .disabled(owner != nil)
            }
            Divider()
            Button("Import VPN Files…") {
                tm.presentImportPanel { imported, skipped, errors in
                    if imported.count == 1, profile.tunnelID == nil {
                        ig.setTunnel(profile.id, tunnelID: imported[0].id)
                    }
                    TunnelImportFeedback.report(imported: imported, skipped: skipped, errors: errors, to: model)
                }
            }
            Button("Use Mac's Shared VPN") {
                if TunnelModeConfirm.confirmSharedMacVPN(for: profile) {
                    ig.setVPNMode(profile.id, .system)
                }
            }
        }
    }
}
