import Foundation
import SwiftData

@MainActor
class Storage {
  static let shared = Storage()

  var container: ModelContainer
  var context: ModelContext { container.mainContext }
  var size: String {
    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).allValues.first?.value as? Int64, size > 1 else {
      return ""
    }

    return ByteCountFormatter().string(fromByteCount: size)
  }

  private let url = URL.applicationSupportDirectory.appending(path: "MacTool/Clipboard.sqlite")

  /// 旧路径(Maccy 时代)。首次启动时把历史库搬到 MacTool 名下。
  private let legacyURL = URL.applicationSupportDirectory.appending(path: "Maccy/Storage.sqlite")

  init() {
    // UI tests must never move or open the user's real clipboard database.
    if !AppRuntime.isRunningXCTest {
      Self.migrateLegacyStoreIfNeeded(from: legacyURL, to: url)
    }

    var config = ModelConfiguration(url: url)

    if AppRuntime.isRunningXCTest || CommandLine.arguments.contains("enable-testing") {
      config = ModelConfiguration(isStoredInMemoryOnly: true)
    }

    do {
      container = try ModelContainer(
        for: HistoryItem.self,
        HistoryItemContent.self,
        ClipboardCollection.self,
        ClipboardCollectionMembership.self,
        ShortcutPhrase.self,
        ShortcutPhraseCandidate.self,
        configurations: config
      )
    } catch let error {
      fatalError("Cannot load database: \(error.localizedDescription).")
    }
  }

  /// 一次性把剪贴板历史库从旧的 Maccy/ 目录搬到 MacTool/ 目录(含 -wal/-shm 边车)。
  /// 幂等:新库已存在则不动;旧库不存在则无操作。必须在 ModelContainer 初始化前调用,
  /// 否则 SwiftData 会在新路径创建空库,导致历史"丢失"。
  private static func migrateLegacyStoreIfNeeded(from legacyURL: URL, to url: URL) {
    let fm = FileManager.default
    guard !fm.fileExists(atPath: url.path) else { return }
    guard fm.fileExists(atPath: legacyURL.path) else { return }

    let destDir = url.deletingLastPathComponent()
    try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)

    for suffix in ["", "-wal", "-shm"] {
      let src = URL(fileURLWithPath: legacyURL.path + suffix)
      let dst = URL(fileURLWithPath: url.path + suffix)
      guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
      do {
        try fm.moveItem(at: src, to: dst)
      } catch {
        NSLog("Clipboard store migration failed for \(suffix.isEmpty ? "main" : suffix): \(error)")
      }
    }
  }
}
