import SwiftUI

/// Settings → iPhone. One status line, one next step. The pairing code (4 letters) appears on both
/// the Mac and the phone, so you can see at a glance they're talking to each other.
struct PhoneSettings: View {
    @State private var link = PhoneLink.shared
    @State private var showQR = false
    @State private var confirmReset = false
    @AppStorage("phone.relay") private var relay = PhoneLink.defaultRelay

    var body: some View {
        SettingsForm(section: "iPhone") {
            Section {
                StudioSectionHeader(section: "iPhone")
            }

            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: icon).font(.system(size: 22)).foregroundStyle(color).frame(width: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(headline).font(.system(size: 14, weight: .semibold))
                        Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if !link.pairingTag.isEmpty {
                            Text("Pairing code: \(link.pairingTag)  ·  the iPhone app shows the same code in its Settings")
                                .font(.system(size: 12, weight: .medium)).padding(.top, 2)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                if relay.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("The iPhone app needs a relay server of your own. None is included. If you have one, enter its address under Advanced below.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if link.pairing == nil {
                    Button("Set Up Pairing") { link.newPairing(); showQR = true }.buttonStyle(.borderedProminent)
                } else if showQR, let p = link.pairing, let img = PhoneLink.qrImage(p.qrString) {
                    HStack {
                        Spacer()
                        Image(nsImage: img).interpolation(.none).resizable().frame(width: 200, height: 200)
                            .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 8))
                        Spacer()
                    }
                    Text("On the iPhone: open Frequency → Settings (gear) → Pair Again → Scan. Keep this code private.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Hide Code") { showQR = false }
                } else {
                    Button("Show Pairing Code") { showQR = true }
                }
                if link.pairing != nil {
                    Button("Start Over With a New Code…", role: .destructive) { confirmReset = true }
                        .confirmationDialog("Make a new pairing code?", isPresented: $confirmReset) {
                            Button("New Code", role: .destructive) { link.newPairing(); showQR = true }
                        } message: { Text("Your iPhone stops working with this Mac until you scan the new code.") }
                }
            } header: { SettingsHeader(SettingsIndex.phonePair) }

            Section {
                if let until = link.signedUntil {
                    Label(until < Date() ? "Expired \(until.formatted(date: .abbreviated, time: .shortened)) — renew it now"
                                         : "Works until \(until.formatted(date: .complete, time: .omitted))",
                          systemImage: until < Date() ? "exclamationmark.triangle.fill" : "calendar")
                        .foregroundStyle(until < Date() ? .red : .primary)
                }
                Text("Free Apple accounts make the app stop after 7 days. To renew: unlock the iPhone, then double-click **Install iPhone App** (in the Frequency folder).")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Show Install iPhone App in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Self.installer)])
                }
            } header: { SettingsHeader(SettingsIndex.phoneKeep) }

            Section("Advanced") {
                TextField("Relay address", text: $relay).onSubmit { link.start() }
                Text("Your own free Cloudflare relay. It only passes encrypted data between the Mac and the iPhone. Log: ~/Library/Logs/Frequency/app.log")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    static let installer = (Bundle.main.object(forInfoDictionaryKey: "FQRepoPath") as? String ?? "") + "/Install iPhone App.command"

    private var headline: String {
        if link.pairing == nil { return "Not set up yet" }
        switch link.status {
        case .connected: return link.phones > 0 ? "iPhone connected" : "Ready — waiting for the iPhone app"
        case .connecting: return "Connecting…"
        case .offline: return "No internet connection to the relay"
        case .notConfigured: return link.lastError == nil ? "Not set up yet" : "Pairing problem"
        }
    }

    private var detail: String {
        if let e = link.lastError, link.pairing == nil { return e }
        if link.pairing == nil { return "Pair once and your iPhone shows the same chats, with AI drafts, through this Mac." }
        switch link.status {
        case .connected:
            return link.phones > 0 ? "Everything is working." : "This Mac is online. Open Frequency on the iPhone — it connects in a few seconds."
        case .connecting: return "This takes a few seconds."
        case .offline(let why): return "Retrying by itself. (\(why))"
        case .notConfigured: return ""
        }
    }

    private var icon: String {
        if link.pairing == nil { return "iphone.slash" }
        switch link.status {
        case .connected: return link.phones > 0 ? "checkmark.circle.fill" : "iphone"
        case .connecting: return "arrow.triangle.2.circlepath"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        if link.pairing == nil { return .secondary }
        switch link.status {
        case .connected: return link.phones > 0 ? .green : .blue
        case .connecting: return .secondary
        default: return .orange
        }
    }
}
