import SwiftData
import SwiftUI

struct QuickPhrasesSettingsPane: View {
  @Environment(AppState.self) private var appState
  @Environment(\.modelContext) private var modelContext

  @State private var phrases: [ShortcutPhrase] = []
  @State private var selection: UUID?
  @State private var draft: QuickPhraseDraft?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("维护搜索框中可输入的快捷短语及其候选粘贴内容。")
          .foregroundStyle(.secondary)
        Text("\(phrases.count) 条")
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("quick-phrase-count")
        Spacer()
        Button("新增快捷短语") {
          draft = QuickPhraseDraft()
        }
        .accessibilityIdentifier("quick-phrase-add")
      }

      List(selection: $selection) {
        ForEach(phrases) { phrase in
          HStack {
            Text(phrase.trigger)
              .accessibilityIdentifier("quick-phrase-row-\(phrase.normalizedTrigger)")
            Spacer()
            Text("\(phrase.sortedCandidates.count) 个候选")
              .foregroundStyle(.secondary)
          }
          .tag(phrase.id)
          .accessibilityIdentifier("quick-phrase-row-\(phrase.normalizedTrigger)")
          .contextMenu {
            Button("编辑") {
              draft = QuickPhraseDraft(phrase: phrase)
            }
            Button("删除", role: .destructive) {
              delete(phrase)
            }
          }
        }
        .onDelete { offsets in
          offsets.map { phrases[$0] }.forEach(delete)
        }
      }
      .frame(minHeight: 260)
      .accessibilityIdentifier("quick-phrase-list")

      HStack {
        if let phrase = phrases.first(where: { $0.id == selection }) {
          Button("编辑") {
            draft = QuickPhraseDraft(phrase: phrase)
          }
          .accessibilityIdentifier("quick-phrase-edit")

          Button("删除", role: .destructive) {
            delete(phrase)
          }
          .accessibilityIdentifier("quick-phrase-delete")
        }
        Spacer()
      }
    }
    .frame(minWidth: 500, minHeight: 400)
    .padding()
    .sheet(item: $draft) { draft in
      QuickPhraseEditor(draft: draft) { trigger, candidates, phrase in
        save(trigger: trigger, candidates: candidates, phrase: phrase)
      }
    }
    .onAppear {
      reloadPhrases()
    }
  }

  private func reloadPhrases() {
    try? appState.history.reloadShortcutPhrases()
    phrases = appState.history.shortcutPhrases
  }

  private func save(trigger: String, candidates: [String], phrase: ShortcutPhrase?) -> String? {
    let trimmedTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedTrigger = ShortcutPhrase.normalize(trimmedTrigger)
    guard !normalizedTrigger.isEmpty else {
      return "请输入快捷短语。"
    }

    let validCandidates = candidates.filter {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard !validCandidates.isEmpty else {
      return "请至少保留一个非空候选内容。"
    }

    if phrases.contains(where: { $0.normalizedTrigger == normalizedTrigger && $0.id != phrase?.id }) {
      return "该快捷短语已存在。"
    }

    let savedPhrase: ShortcutPhrase
    if let phrase {
      phrase.trigger = trimmedTrigger
      phrase.normalizedTrigger = normalizedTrigger
      phrase.updatedAt = .now
      phrase.candidates.forEach(modelContext.delete)
      phrase.candidates.removeAll()
      savedPhrase = phrase
    } else {
      savedPhrase = ShortcutPhrase(trigger: trimmedTrigger)
      modelContext.insert(savedPhrase)
    }

    for content in validCandidates {
      let candidate = ShortcutPhraseCandidate(content: content)
      candidate.phrase = savedPhrase
      savedPhrase.candidates.append(candidate)
      modelContext.insert(candidate)
    }

    do {
      try modelContext.save()
      reloadPhrases()
      selection = savedPhrase.id
      return nil
    } catch {
      return "保存失败，请重试。"
    }
  }

  private func delete(_ phrase: ShortcutPhrase) {
    modelContext.delete(phrase)
    do {
      try modelContext.save()
      reloadPhrases()
      if selection == phrase.id {
        selection = nil
      }
    } catch {
      return
    }
  }
}

private struct QuickPhraseDraft: Identifiable {
  let id = UUID()
  let phrase: ShortcutPhrase?
  let trigger: String
  let candidates: [String]

  init(phrase: ShortcutPhrase? = nil) {
    self.phrase = phrase
    trigger = phrase?.trigger ?? ""
    candidates = phrase?.sortedCandidates.map(\.content) ?? [""]
  }
}

private struct QuickPhraseEditor: View {
  let draft: QuickPhraseDraft
  let save: (String, [String], ShortcutPhrase?) -> String?

  @Environment(\.dismiss) private var dismiss

  @State private var trigger: String
  @State private var candidates: [String]
  @State private var errorMessage: String?

  init(draft: QuickPhraseDraft, save: @escaping (String, [String], ShortcutPhrase?) -> String?) {
    self.draft = draft
    self.save = save
    _trigger = State(initialValue: draft.trigger)
    _candidates = State(initialValue: draft.candidates)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(draft.phrase == nil ? "新增快捷短语" : "编辑快捷短语")
        .font(.headline)

      TextField("快捷短语", text: $trigger)
        .accessibilityIdentifier("quick-phrase-trigger")

      Text("候选内容")
        .font(.subheadline)

      ForEach(candidates.indices, id: \.self) { index in
        HStack {
          TextField("候选内容", text: Binding(
            get: { candidates[index] },
            set: { candidates[index] = $0 }
          ))
          .accessibilityIdentifier("quick-phrase-candidate-\(index)")

          Button(role: .destructive) {
            candidates.remove(at: index)
          } label: {
            Image(systemName: "minus.circle")
          }
          .disabled(candidates.count == 1)
        }
      }

      Button("添加候选") {
        candidates.append("")
      }
      .accessibilityIdentifier("quick-phrase-add-candidate")

      if let errorMessage {
        Text(errorMessage)
          .foregroundStyle(.red)
      }

      HStack {
        Spacer()
        Button("取消") {
          dismiss()
        }
        Button("保存") {
          if let errorMessage = save(trigger, candidates, draft.phrase) {
            self.errorMessage = errorMessage
          } else {
            dismiss()
          }
        }
        .keyboardShortcut(.defaultAction)
        .accessibilityIdentifier("quick-phrase-save")
      }
    }
    .padding()
    .frame(width: 420)
  }
}
