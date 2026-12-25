import SwiftUI

/// "Your turn" bar above a page the agent handed over: what it needs, in full (never cut off with
/// "…"), a note box and Done. One view, used by browser tabs (both toolbars) so the message always
/// reads the same in the same place.
struct AgentHandoffBar: View {
    let handoff: AgentHandoff

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.teal).padding(.top, 2)
            VStack(alignment: .leading, spacing: 7) {
                Text(handoff.message.isEmpty ? "The agent needs you to finish something on this page, then press Done." : handoff.message)
                    .font(.system(size: 12.5, weight: .medium))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)   // wraps; every line shows
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    TextField("Note for the agent (optional)", text: Binding(get: { handoff.note }, set: { handoff.note = $0 }))
                        .textFieldStyle(.roundedBorder).font(.system(size: 12))
                        .frame(minWidth: 160, maxWidth: 420)
                        .onSubmit { handoff.finish(.done) }
                    Button("Done") { handoff.finish(.done) }
                        .buttonStyle(.borderedProminent).tint(.teal)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .help("Tell the agent you have finished (⌘Return)")
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.teal.opacity(0.10))
    }
}
