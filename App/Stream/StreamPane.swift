import AppKit
import SwiftUI

/// Stream inside Frequency. One Stream view is shared by the sidebar tab and a separate window;
/// clicking the empty pane moves it there, so only one player engine runs at a time.
public struct StreamPane: View {
    @State private var id = UUID()
    @State private var focus = PageFocus.shared
    @ObservedObject private var router = StreamPaneRouter.shared

    public init() {}

    public var body: some View {
        let showing = MainActor.assumeIsolated { router.activeID == id }
        Group {
            if showing {
                StreamHost(id: id, focusToken: focus.token)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Button { MainActor.assumeIsolated { router.switchTo(id) } } label: {
                    VStack(spacing: 12) {
                        Image(systemName: "rectangle.on.rectangle")
                            .font(.system(size: 28, weight: .light))
                        Text("Stream is open in another tab.")
                            .font(.app(14))
                        Text("Switch Stream here")
                            .font(.app(13, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onAppear { MainActor.assumeIsolated { router.request(id) } }
        .onDisappear { MainActor.assumeIsolated { router.close(id) } }
    }
}

private struct StreamHost: NSViewRepresentable {
    let id: UUID
    let focusToken: Int

    func makeCoordinator() -> UUID { id }

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.setAccessibilityLabel("Stream")
        return host
    }

    func updateNSView(_ container: NSView, context: Context) {
        MainActor.assumeIsolated {
            StreamPaneRouter.shared.attach(id, to: container)
            if PageFocus.shared.isCurrent("stream", token: focusToken) { StreamPaneRouter.shared.focus(id) }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: UUID) {
        MainActor.assumeIsolated { StreamPaneRouter.shared.detach(coordinator, from: nsView) }
    }
}
