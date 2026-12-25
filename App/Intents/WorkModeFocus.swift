import AppIntents

/// Lets macOS Focus switch Frequency's Work Mode: System Settings → Focus → (e.g.) Work →
/// Focus filters → Add filter → Frequency.
struct FrequencyFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Frequency Work Mode"
    static let description: IntentDescription? = IntentDescription("Show only work chats and mail, and hold personal notifications.")

    @Parameter(title: "Work Mode", default: true)
    var workMode: Bool

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: workMode ? "Work Mode on" : "Work Mode off")
    }

    func perform() async throws -> some IntentResult {
        await MainActor.run { AppModel.shared.workMode = workMode }
        return .result()
    }
}
