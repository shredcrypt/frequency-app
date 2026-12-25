import SwiftUI

/// Test app only: reports what the top tab strip actually laid out, so a check can prove every
/// tab shares the window instead of scrolling off screen. Silent in Frequency.
struct TabLayoutProbe: View {
    let count: Int
    let available: CGFloat
    let tabWidth: CGFloat
    var gap: CGFloat = TabLayout.gap

    var body: some View {
        Color.clear
            .onAppear { report() }
            .onChange(of: count) { _, _ in report() }
            .onChange(of: available) { _, _ in report() }
    }

    private func report() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-tabs") else { return }
        let total = TabLayout.totalWidth(count: count, tabWidth: tabWidth, gap: gap)
        AppLog.write("check tabs: count=\(count) room=\(Int(available)) each=\(Int(tabWidth)) "
                     + "gap=\(Int(gap)) total=\(Int(total)) fits=\(total <= available + 0.5)")
    }
}
