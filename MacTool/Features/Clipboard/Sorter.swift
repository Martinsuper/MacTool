import AppKit
import Defaults

// swiftlint:disable identifier_name
// swiftlint:disable type_name
class Sorter {
  enum By: String, CaseIterable, Identifiable, CustomStringConvertible, Defaults.Serializable {
    case lastCopiedAt
    case firstCopiedAt
    case numberOfCopies

    var id: Self { self }

    var description: String {
      switch self {
      case .lastCopiedAt:
        return NSLocalizedString("LastCopiedAt", tableName: "StorageSettings", comment: "")
      case .firstCopiedAt:
        return NSLocalizedString("FirstCopiedAt", tableName: "StorageSettings", comment: "")
      case .numberOfCopies:
        return NSLocalizedString("NumberOfCopies", tableName: "StorageSettings", comment: "")
      }
    }
  }

  func sort(_ items: [HistoryItem], by: By = Defaults[.sortBy]) -> [HistoryItem] {
    return items
      .sorted(by: { return bySortingAlgorithm($0, $1, by) })
      .sorted(by: byPinned)
  }

  func sortDescriptors(by: By = Defaults[.sortBy]) -> [SortDescriptor<HistoryItem>] {
    switch by {
    case .firstCopiedAt:
      return [SortDescriptor(\HistoryItem.firstCopiedAt, order: .reverse)]
    case .numberOfCopies:
      return [SortDescriptor(\HistoryItem.numberOfCopies, order: .reverse)]
    case .lastCopiedAt:
      return [SortDescriptor(\HistoryItem.lastCopiedAt, order: .reverse)]
    }
  }

  /// 在已按 `sort` 顺序排好的 `sortedItems` 中为 `newItem` 找到插入下标,插入后整体顺序仍与
  /// `sort` 一致。要求 `sortedItems` 已是 `sort` 的输出(调用方 `History.all` 始终保持有序)。
  /// 等价于 `sort(sortedItems + [newItem]).firstIndex(of: newItem)`,但省去全量重排 +
  /// 数组拷贝:`sort` 的两趟(先算法序、后 pinned 分区)组合起来就是"先按分区、再按算法序"
  /// 的字典序,可用单一"应排在前"判定线性扫描得到同样结果。
  func insertionIndex(for newItem: HistoryItem, into sortedItems: [HistoryItem], by: By = Defaults[.sortBy]) -> Int {
    func orderedBefore(_ lhs: HistoryItem, _ rhs: HistoryItem) -> Bool {
      let lhsPinned = lhs.pin != nil
      let rhsPinned = rhs.pin != nil
      if lhsPinned != rhsPinned {
        // 不同分区:与 byPinned 一致。pinTo == .bottom 时未固定在前,否则固定在前。
        return Defaults[.pinTo] == .bottom ? !lhsPinned : lhsPinned
      }
      return bySortingAlgorithm(lhs, rhs, by)
    }
    // 找第一个"newItem 应排在它前面"的位置。平局(同分区同排序键)时 orderedBefore 为 false,
    // newItem 落在相等项之后,与原实现(把 newItem 追加末尾后做稳定排序)一致。
    return sortedItems.firstIndex(where: { orderedBefore(newItem, $0) }) ?? sortedItems.count
  }

  private func bySortingAlgorithm(_ lhs: HistoryItem, _ rhs: HistoryItem, _ by: By) -> Bool {
    switch by {
    case .firstCopiedAt:
      return lhs.firstCopiedAt > rhs.firstCopiedAt
    case .numberOfCopies:
      return lhs.numberOfCopies > rhs.numberOfCopies
    default:
      return lhs.lastCopiedAt > rhs.lastCopiedAt
    }
  }

  private func byPinned(_ lhs: HistoryItem, _ rhs: HistoryItem) -> Bool {
    if Defaults[.pinTo] == .bottom {
      return (lhs.pin == nil) && (rhs.pin != nil)
    } else {
      return (lhs.pin != nil) && (rhs.pin == nil)
    }
  }
}
// swiftlint:enable identifier_name
// swiftlint:enable type_name
