import SwiftUI

// ⌘K action panel: an overlay command list over the popup. Lists text
// transforms for the current item (context-ordered) plus merge actions when
// ≥2 items are ⌘-click-marked. Own search box, ↑↓ to move, ⏎ to run, esc to
// close. Overlay (not sheet/popover) because the host is a borderless NSPanel.
struct ActionPanelView: View {
  @State private var appState = AppState.shared
  @State private var query = ""
  @State private var highlighted = 0
  @FocusState private var searchFocused: Bool

  private enum Row: Identifiable {
    case transform(TextTransform)
    case merge(AppState.MergeSeparator, count: Int)

    var id: String {
      switch self {
      case .transform(let t): return "t.\(t.id)"
      case .merge(let sep, _): return "m.\(sep)"
      }
    }

    var title: String {
      switch self {
      case .transform(let t): return t.title
      case .merge(let sep, let count):
        let sepName: String
        switch sep {
        case .newline: sepName = "newlines"
        case .comma: sepName = "commas"
        case .space: sepName = "spaces"
        }
        return "Merge \(count) items (\(sepName))"
      }
    }

    var systemImage: String {
      switch self {
      case .transform(let t): return t.systemImage
      case .merge: return "arrow.triangle.merge"
      }
    }
  }

  private var allRows: [Row] {
    var rows: [Row] = []
    let mergeCount = appState.navigator.markedForMerge.count
    if mergeCount >= 2 {
      rows.append(.merge(.newline, count: mergeCount))
      rows.append(.merge(.comma, count: mergeCount))
      rows.append(.merge(.space, count: mergeCount))
    }
    if let source = appState.actionSourceText {
      rows += TextTransform.ordered(for: source).map { Row.transform($0) }
    }
    return rows
  }

  private var rows: [Row] {
    guard !query.isEmpty else { return allRows }
    return allRows.filter { $0.title.localizedCaseInsensitiveContains(query) }
  }

  var body: some View {
    ZStack {
      // Dim + click-catcher to dismiss.
      Color.black.opacity(0.25)
        .ignoresSafeArea()
        .onTapGesture { appState.actionPanelPresented = false }

      VStack(spacing: 0) {
        HStack(spacing: 6) {
          Image(systemName: "wand.and.stars")
            .foregroundStyle(.secondary)
          TextField("Run action…", text: $query)
            .textFieldStyle(.plain)
            .focused($searchFocused)
            .onSubmit { runHighlighted() }
        }
        .padding(10)

        Divider()

        if rows.isEmpty {
          Text("No actions available")
            .foregroundStyle(.secondary)
            .padding(20)
        } else {
          ScrollViewReader { proxy in
            ScrollView {
              LazyVStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                  rowView(row, isHighlighted: index == highlighted)
                    .id(index)
                    .onTapGesture { run(row) }
                }
              }
            }
            .frame(maxHeight: 260)
            .onChange(of: highlighted) {
              proxy.scrollTo(highlighted, anchor: .center)
            }
          }
        }
      }
      .frame(width: 360)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
      .overlay(
        RoundedRectangle(cornerRadius: 12)
          .stroke(Color.primary.opacity(0.1), lineWidth: 1)
      )
      .shadow(radius: 20)
    }
    .onAppear {
      highlighted = 0
      searchFocused = true
    }
    .onChange(of: query) { highlighted = 0 }
    .onKeyPress(.downArrow) {
      if !rows.isEmpty { highlighted = min(highlighted + 1, rows.count - 1) }
      return .handled
    }
    .onKeyPress(.upArrow) {
      highlighted = max(highlighted - 1, 0)
      return .handled
    }
    .onKeyPress(.escape) {
      appState.actionPanelPresented = false
      return .handled
    }
  }

  private func rowView(_ row: Row, isHighlighted: Bool) -> some View {
    HStack(spacing: 8) {
      Image(systemName: row.systemImage)
        .frame(width: 18)
        .foregroundStyle(isHighlighted ? Color.white : Color.secondary)
      Text(row.title)
        .foregroundStyle(isHighlighted ? Color.white : Color.primary)
      Spacer()
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .background(isHighlighted ? Color.accentColor : Color.clear)
    .contentShape(Rectangle())
  }

  private func runHighlighted() {
    guard highlighted < rows.count else { return }
    run(rows[highlighted])
  }

  private func run(_ row: Row) {
    switch row {
    case .transform(let t):
      appState.applyTransform(t)
    case .merge(let sep, _):
      appState.mergeMarkedItems(separator: sep, paste: false)
    }
  }
}
