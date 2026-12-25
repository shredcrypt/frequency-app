import SwiftUI

/// One calm card under the tab bar: a new version is ready (one button), or what the last update came
/// to after the restart (checked against the running copy, not taken on trust). Nothing otherwise.
struct UpdateCard: View {
    @State private var update = AppUpdate.shared

    var body: some View {
        VStack(spacing: 0) {
            if let outcome = update.outcome {
                switch outcome {
                case .confirmed(let version):
                    row(icon: "checkmark.seal.fill", tint: .green,
                        text: "Updated and checked: Frequency is now on version \(version), the build that was installed.") {
                        Button("OK") { update.dismissOutcome() }.controlSize(.small)
                    }
                    .task(id: version) {
                        // Stays long enough to read, then gets out of the way.
                        try? await Task.sleep(for: .seconds(20))
                        if update.outcome == outcome { update.dismissOutcome() }
                    }
                case .failed(let why):
                    row(icon: "exclamationmark.triangle.fill", tint: .orange, text: why) {
                        if update.ready != nil {
                            Button("Try Again") { update.dismissOutcome(); update.restart() }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                        }
                        Button("OK") { update.dismissOutcome() }.controlSize(.small)
                    }
                }
            } else if let problem = update.problem {
                row(icon: "exclamationmark.triangle.fill", tint: .orange, text: problem) {
                    Button("OK") { update.dismissOutcome() }.controlSize(.small)
                }
            } else if let ready = update.ready, update.showsCard {
                row(icon: "arrow.triangle.2.circlepath", tint: .accentColor,
                    text: update.autoApplyCountdown.map { "Live update ready (\(ready.version)). Applying in \($0)s and restoring your tabs…" }
                        ?? "A new version of Frequency is ready (\(ready.version)). Restarting takes a few seconds and your tabs come back. If you'd rather wait, it goes in the next time you quit.") {
                    if update.phase == .checking {
                        ProgressView().controlSize(.small)
                        Text("Checking the new version…").font(.app(12)).foregroundStyle(.secondary)
                    } else if update.autoApplyCountdown != nil {
                        Button("Update Now") { update.cancelAutoApply(); update.restart() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Pause") { update.later() }.controlSize(.small)
                    } else {
                        Button("Restart to Update") { update.restart() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Later") { update.later() }.controlSize(.small)
                    }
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
