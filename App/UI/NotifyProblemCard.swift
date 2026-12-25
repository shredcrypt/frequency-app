import AppKit
import SwiftUI

/// What the notification card needs to know. Held messages only count while Work Mode is on.
@MainActor
@Observable
final class NotifyStatus {
    static let shared = NotifyStatus()
    private(set) var heldCount = 0
    private(set) var heldApps: [String] = []
    /// UNAlertStyle raw value: 0 off, 1 temporary (banners), 2 persistent (alerts).
    var macStyleRaw = 2
    /// "Keep Work Mode On": hide the Work Mode card until Work Mode is turned off and on again.
    var workCardHidden = false
    /// "Got It" on the macOS style card: shown once, then only in Settings → Notifications.
    var styleCardDismissed = UserDefaults.standard.bool(forKey: "notif.styleCardDismissed") {
        didSet { UserDefaults.standard.set(styleCardDismissed, forKey: "notif.styleCardDismissed") }
    }

    func held(app: String) {
        heldCount += 1
        if !heldApps.contains(app) { heldApps.append(app) }
    }

    func clearHeld() {
        heldCount = 0
        heldApps = []
    }

    func problem(workMode: Bool) -> NotifyProblem? {
        NotifyProblem.current(workMode: workMode, heldCount: heldCount, heldApps: heldApps, workCardHidden: workCardHidden,
                              macStyle: macStyleRaw, styleCardDismissed: styleCardDismissed)
    }

    static func openMacSettings() {
        let id = Bundle.main.bundleIdentifier ?? "local.frequency.app"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!)
    }
}

/// One calm card above the chats when notifications aren't reaching you. Nothing when all is fine.
/// It waits a few seconds before showing the macOS style card, so it never flashes at launch.
struct NotifyProblemCard: View {
    @Environment(AppModel.self) private var model
    @State private var status = NotifyStatus.shared
    @State private var settled = false

    var body: some View {
        // A VStack, not a Group: a Group's .task goes to its children, and with no card there are none.
        VStack(spacing: 0) {
            if let p = status.problem(workMode: model.workMode), settled || isWorkMode(p) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: isWorkMode(p) ? "briefcase.fill" : "bell.badge")
                        .foregroundStyle(.orange).padding(.top, 2)
                    Text(p.text).font(.app(12)).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isWorkMode(p) {
                        Button("Turn Off Work Mode") {
                            AppLog.write("notify card: Turn Off Work Mode")
                            model.workMode = false
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Keep It On") {
                            AppLog.write("notify card: keep Work Mode on")
                            status.workCardHidden = true
                        }
                        .controlSize(.small)
                    } else {
                        Button("Open Notification Settings") {
                            AppLog.write("notify card: open macOS notification settings")
                            NotifyStatus.openMacSettings()
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Got It") {
                            AppLog.write("notify card: style card dismissed")
                            status.styleCardDismissed = true
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.orange.opacity(0.08))
                .onAppear { AppLog.write("notify card shown: \(p.text)") }
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(4))
            settled = true
        }
    }

    private func isWorkMode(_ p: NotifyProblem) -> Bool {
        if case .workModeHolding = p { return true }
        return false
    }
}
