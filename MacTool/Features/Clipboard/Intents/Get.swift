import Foundation
import AppIntents

private struct HistoryItemSnapshot: Sendable {
  let text: String?
  let htmlData: Data?
  let fileURL: URL?
  let imageData: Data?
  let rtfData: Data?
}

struct Get: AppIntent, CustomIntentMigratedAppIntent {
  static let intentClassName = "GetIntent"

  static var title: LocalizedStringResource = "Get Item from Clipboard History"
  static var description = IntentDescription("""
  Gets an item from MacTool clipboard history.
  The returned item can be used to access its plain/rich/HTML text, image contents or file location.
  """)

  @Parameter(title: "Selected", default: true)
  var selected: Bool

  @Parameter(title: "Number", default: 1)
  var number: Int

  private let positionOffset = 1

  static var parameterSummary: some ParameterSummary {
    When(\.$selected, .equalTo, false) {
      Summary {
        \.$number
        \.$selected
      }
    } otherwise: {
      Summary {
        \.$selected
      }
    }
  }

  func perform() async throws -> some IntentResult & ReturnsValue<HistoryItemAppEntity> {
    let snapshot: HistoryItemSnapshot? = await MainActor.run {
      let item: HistoryItem?
      if selected {
        item = AppState.shared.navigator.selection.first?.item
      } else {
        let index = number - positionOffset
        guard AppState.shared.history.items.indices.contains(index) else { return nil }
        item = AppState.shared.history.items[index].item
      }

      guard let item else { return nil }
      return HistoryItemSnapshot(
        text: item.text,
        htmlData: item.htmlData,
        fileURL: item.fileURLs.first,
        imageData: item.imageData,
        rtfData: item.rtfData
      )
    }

    guard let snapshot else {
      throw AppIntentError.notFound
    }

    let intentItem = HistoryItemAppEntity()
    intentItem.text = snapshot.text

    if let html = snapshot.htmlData {
      intentItem.html = String(data: html, encoding: .utf8)
    }

    if let fileURL = snapshot.fileURL {
      intentItem.file = fileURL
    }

    if let imageData = snapshot.imageData {
      let file = URL.documentsDirectory.appending(path: "image.png")
      try imageData.write(to: file, options: [.atomic, .completeFileProtection])
      intentItem.image = file
    }

    if let rtf = snapshot.rtfData {
      intentItem.richText = String(data: rtf, encoding: .utf8)
    }

    return .result(value: intentItem)
  }
}
