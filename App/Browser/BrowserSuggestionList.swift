import SwiftUI

/// The list under the address field. The highlighted row is what Enter opens.
struct BrowserSuggestionList: View {
    let suggestions: BrowserSuggestions
    let highlight: Int
    let choose: (BrowserSuggestion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.items.enumerated()), id: \.element.id) { index, item in
                Button { choose(item) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.kind == .site ? "globe" : "clock")
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(item.label).font(.app(13)).lineLimit(1)
                        if !item.detail.isEmpty {
                            Text(item.detail).font(.app(11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if index == highlight {
                            Text("Enter").font(.app(10)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(index == highlight ? Color.accentColor.opacity(0.22) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(item.label)")
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 9).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(.separator, lineWidth: 1))
        .shadow(radius: 6, y: 3)
    }
}

/// Where the address field sits, so the list can line up under it inside the page area.
struct AddressFieldFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}
