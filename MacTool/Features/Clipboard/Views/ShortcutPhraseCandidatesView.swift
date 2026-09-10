import SwiftUI

struct ShortcutPhraseCandidatesView: View {
  let candidates: [ShortcutPhraseCandidate]

  @Environment(AppState.self) private var appState

  var body: some View {
    if !candidates.isEmpty {
      VStack(alignment: .leading, spacing: 0) {
        Text("快捷短语")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10)
          .padding(.top, Popup.verticalSeparatorPadding)
          .padding(.bottom, 4)

        ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
          ListItemView(
            id: candidate.id,
            selectionId: candidate.id,
            appIcon: nil,
            image: nil,
            accessoryImage: nil,
            attributedTitle: nil,
            shortcuts: [],
            isSelected: appState.navigator.isSelected(candidate),
            selectionIndex: nil
          ) {
            Text(verbatim: candidate.content)
          }
          .accessibilityIdentifier("clipboard-shortcut-candidate-\(index)")
          .onTapGesture {
            appState.history.select(candidate)
          }
        }

        Divider()
          .padding(.horizontal, Popup.horizontalSeparatorPadding)
          .padding(.vertical, Popup.verticalSeparatorPadding)
      }
      .accessibilityIdentifier("clipboard-shortcut-candidates")
    }
  }
}
