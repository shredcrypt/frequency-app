import SwiftUI

/// Calm incoming-call bar under the tab strip when a WhatsApp call rings.
struct WhatsAppCallBanner: View {
    @State private var calls = WhatsAppCalls.shared

    var body: some View {
        if let call = calls.incoming {
            HStack(spacing: 10) {
                Image(systemName: call.isVideo ? "video.fill" : "phone.arrow.down.left.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Networks.color("whatsapp")))
                VStack(alignment: .leading, spacing: 1) {
                    Text(call.callerName)
                        .font(.app(12.5, weight: .semibold))
                        .lineLimit(1)
                    Text("Incoming WhatsApp \(call.isGroup ? "group " : "")\(call.isVideo ? "video" : "voice") call")
                        .font(.app(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    calls.answerIncoming()
                } label: {
                    Label("Answer", systemImage: call.isVideo ? "video.fill" : "phone.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(Networks.color("whatsapp"))
                .controlSize(.small)
                if WhatsAppCalls.desktopAppAvailable {
                    Button("WhatsApp App") {
                        calls.answerIncoming(useDesktop: true)
                    }
                    .controlSize(.small)
                }
                Button(role: .destructive) {
                    calls.declineIncoming()
                } label: {
                    Label("Decline", systemImage: "phone.down.fill")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Networks.color("whatsapp").opacity(0.10))
            Divider()
        }
    }
}
