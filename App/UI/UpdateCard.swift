import SwiftUI

/// One calm card under the tab bar: a new version is ready (one button), or what the last update came
/// to after the restart (checked against the running copy, not taken on trust). Nothing otherwise.
struct UpdateCard: View {
    @State private var update = AppUpdate.shared

    var body: some View {
        let lang = AppLanguageManager.shared
        VStack(spacing: 0) {
            if let outcome = update.outcome {
                switch outcome {
                case .confirmed(let version):
                    row(icon: "checkmark.seal.fill", tint: .green,
                        text: String(format: lang.tr("Updated and checked: Frequency is now on version %@, the build that was installed."), version)) {
                        Button(lang.tr("OK")) { update.dismissOutcome() }.controlSize(.small)
                    }
                    .task(id: version) {
                        // Stays long enough to read, then gets out of the way.
                        try? await Task.sleep(for: .seconds(20))
                        if update.outcome == outcome { update.dismissOutcome() }
                    }
                case .failed(let why):
                    row(icon: "exclamationmark.triangle.fill", tint: .orange, text: why) {
                        if update.ready != nil {
                            Button(lang.tr("Try Again")) { update.dismissOutcome(); update.restart() }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                        }
                        Button(lang.tr("OK")) { update.dismissOutcome() }.controlSize(.small)
                    }
                }
            } else if let problem = update.problem {
                row(icon: "exclamationmark.triangle.fill", tint: .orange, text: problem) {
                    if update.messageForAI != nil {
                        Button(lang.tr(update.copiedForAI ? "Copied" : "Copy Message for Your AI")) { update.copyMessageForAI() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                    if update.canRetryBuild {
                        Button(lang.tr("Try Again")) { update.retryBuild() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                    Button(lang.tr("OK")) { update.dismissOutcome() }.controlSize(.small)
                }
            } else if update.phase == .updatingFromGitHub {
                row(icon: "arrow.triangle.2.circlepath", tint: .accentColor,
                    text: lang.tr("Downloading the latest Frequency update from GitHub and building it… Your current tabs stay usable until it's ready to restart.")) {
                    ProgressView().controlSize(.small)
                }
            } else if let ready = update.ready, update.showsCard {
                row(icon: "arrow.triangle.2.circlepath", tint: .accentColor,
                    text: update.autoApplyCountdown.map { String(format: lang.tr("Live update ready (%@). Applying in %ds and restoring your tabs…"), ready.version, $0) }
                        ?? String(format: lang.tr("A new version of Frequency is ready (%@). Restarting takes a few seconds and your tabs come back. If you'd rather wait, it goes in the next time you quit."), ready.version)) {
                    if update.phase == .checking {
                        ProgressView().controlSize(.small)
                        Text(lang.tr("Checking the new version…")).font(.app(12)).foregroundStyle(.secondary)
                    } else if update.autoApplyCountdown != nil {
                        Button(lang.tr("Update Now")) { update.cancelAutoApply(); update.restart() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        Button(lang.tr("Pause")) { update.later() }.controlSize(.small)
                    } else {
                        Button(lang.tr("Restart to Update")) { update.restart() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        Button(lang.tr("Later")) { update.later() }.controlSize(.small)
                    }
                }
            } else if let remote = update.remoteUpdate, update.showsCard {
                row(icon: "arrow.down.circle.fill", tint: .accentColor,
                    text: String(format: lang.tr("A newer version of Frequency is on GitHub (%@). Click Update & Restart to pull, build, and relaunch with your tabs restored."), remote.shortRemoteSHA)) {
                    Button(lang.tr("Update & Restart")) { update.updateFromGitHub() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                    Button(lang.tr("Later")) { update.later() }.controlSize(.small)
                }
            }
        }
    }

    private func row<Buttons: View>(icon: String, tint: Color, text: String,
                                    @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).padding(.top, 2)
            Text(text).font(.app(12)).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            buttons()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(tint.opacity(0.08))
    }
}
