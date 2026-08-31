import AppIntents

struct Select: AppIntent, CustomIntentMigratedAppIntent {
  static let intentClassName = "SelectIntent"

  static var title: LocalizedStringResource = "Select Item in Clipboard History"
  static var description = IntentDescription("""
  Selects an item in MacTool clipboard history.
  Depending on MacTool settings, it might trigger pasting of the selected item.
  """)

  static var parameterSummary: some ParameterSummary {
    Summary("Select \(\.$number) Item in Clipboard History")
  }

  @Parameter(title: "Number", default: 1, requestValueDialog: "What is the number of the item?")
  var number: Int

  private let positionOffset = 1

  func perform() async throws -> some IntentResult & ReturnsValue<String> {
    let index = number - positionOffset
    let item = await MainActor.run {
      let items = AppState.shared.history.items
      return items.indices.contains(index) ? items[index] : nil
    }
    guard let item else {
      throw AppIntentError.notFound
    }

    let value = item.title
    await AppState.shared.history.select(item)

    return .result(value: value)
  }
}
