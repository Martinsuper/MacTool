//
// LongShotPinRegistry.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/LongShotPin
//
// 钉图登记（T50）：
// - actor 串行登记：条目 = 资源引用 + 位置点 + 缩放值 + 帧字节数，
//   位置与缩放校验有限非负，字节数 ≥ 1；
// - 列表按钉住时序（登记序号升序）排序，序号永不复用；
// - 条目数与总字节双上限治理：超限拒绝新增、绝不驱逐既有，
//   拒绝以 quotaExceeded 表达；检查顺序冻结为字节校验、标识
//   重复、条目数、总字节；
// - 快照编解码往返全等；解码或恢复校验失败不影响当前登记
//   （恢复在全部校验通过后才整体替换状态）；
// - 本文件仅导入 Foundation 与 PluginSDK。
//

import Foundation
import PluginSDK

// MARK: - 条目标识与位置点

/// 钉图条目标识：非空不透明字符串（调用方生成，登记内唯一）。
public struct LongShotPinEntryID: Sendable, Hashable {
    /// 标识原始值（非空，最长 256 字节）。
    public let rawValue: String

    /// 公开构造：原始值须非空且 ≤ 256 字节，否则抛 `PluginError`（invalidState）。
    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.invalidState("钉图条目标识不能为空")
        }
        guard rawValue.utf8.count <= 256 else {
            throw PluginError.invalidState("钉图条目标识超过 256 字节")
        }
        self.rawValue = rawValue
    }
}

extension LongShotPinEntryID: Codable {
    /// 解码路径同样执行非空与长度校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard !rawValue.isEmpty, rawValue.utf8.count <= 256 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "钉图条目标识非法（空或超过 256 字节）"))
        }
        self.rawValue = rawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 钉图位置点：显示坐标口径的横纵分量，均须有限且非负。
public struct LongShotPinPoint: Sendable, Hashable {
    /// 横坐标（有限、非负）。
    public let x: Double
    /// 纵坐标（有限、非负）。
    public let y: Double

    /// 公开构造：分量须有限且非负，否则抛 `PluginError`（invalidState）。
    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite else {
            throw PluginError.invalidState("钉图位置分量必须为有限数（x: \(x), y: \(y)）")
        }
        guard x >= 0, y >= 0 else {
            throw PluginError.invalidState("钉图位置分量不能为负数（x: \(x), y: \(y)）")
        }
        self.x = x
        self.y = y
    }
}

extension LongShotPinPoint: Codable {
    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    /// 解码路径同样执行有限非负校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decode(Double.self, forKey: .x)
        let y = try container.decode(Double.self, forKey: .y)
        guard x.isFinite, y.isFinite, x >= 0, y >= 0 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "钉图位置非法（非有限或负数）"))
        }
        self.x = x
        self.y = y
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
    }
}

// MARK: - 钉图条目与额度策略

/// 钉图条目：资源引用 + 位置 + 缩放 + 帧字节 + 登记序号。
/// 字节数（单帧正文口径）计入登记总字节上限；序号由登记器
/// 按钉住时序单调签发（自 1 起、永不复用），列表以此排序。
public struct LongShotPinnedItem: Sendable, Hashable {
    /// 条目标识（登记内唯一）。
    public let id: LongShotPinEntryID
    /// 资源引用（T23 资源标识；租约归属由资源面托管，本层不持有租约）。
    public let resourceID: ResourceID
    /// 帧字节数（≥ 1；总字节上限的记账口径）。
    public let byteCount: Int64
    /// 钉图位置点（有限非负，构造时已保证）。
    public let position: LongShotPinPoint
    /// 缩放值（有限非负，构造时校验）。
    public let scale: Double
    /// 登记序号（≥ 1；列表排序键，取消后不复用）。
    public let pinnedSequence: Int64

    /// 公开构造：字节数 ≥ 1、缩放有限非负、序号 ≥ 1，
    /// 否则抛 `PluginError`（invalidState）。
    public init(
        id: LongShotPinEntryID,
        resourceID: ResourceID,
        byteCount: Int64,
        position: LongShotPinPoint,
        scale: Double,
        pinnedSequence: Int64
    ) throws {
        guard byteCount >= 1 else {
            throw PluginError.invalidState("钉图帧字节数必须 ≥ 1")
        }
        guard scale.isFinite, scale >= 0 else {
            throw PluginError.invalidState("钉图缩放值必须为有限非负数")
        }
        guard pinnedSequence >= 1 else {
            throw PluginError.invalidState("钉图登记序号必须 ≥ 1")
        }
        self.id = id
        self.resourceID = resourceID
        self.byteCount = byteCount
        self.position = position
        self.scale = scale
        self.pinnedSequence = pinnedSequence
    }
}

extension LongShotPinnedItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case resourceID
        case byteCount
        case position
        case scale
        case pinnedSequence
    }

    /// 解码路径复用公开构造字段校验（字节 / 缩放 / 序号）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(LongShotPinEntryID.self, forKey: .id)
        let resourceID = try container.decode(ResourceID.self, forKey: .resourceID)
        let byteCount = try container.decode(Int64.self, forKey: .byteCount)
        let position = try container.decode(LongShotPinPoint.self, forKey: .position)
        let scale = try container.decode(Double.self, forKey: .scale)
        let pinnedSequence = try container.decode(Int64.self, forKey: .pinnedSequence)
        guard byteCount >= 1, scale.isFinite, scale >= 0, pinnedSequence >= 1 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "钉图条目非法（字节/缩放/序号）"))
        }
        self.id = id
        self.resourceID = resourceID
        self.byteCount = byteCount
        self.position = position
        self.scale = scale
        self.pinnedSequence = pinnedSequence
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(resourceID, forKey: .resourceID)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encode(position, forKey: .position)
        try container.encode(scale, forKey: .scale)
        try container.encode(pinnedSequence, forKey: .pinnedSequence)
    }
}

/// 钉图登记额度策略：条目数上限与总字节上限（以条目帧字节字段计）。
public struct LongShotPinLimits: Sendable, Hashable {
    /// 条目数上限（≥ 1）。
    public let maxEntryCount: Int
    /// 总字节上限（≥ 1）。
    public let maxTotalBytes: Int64

    /// 1.0 缺省额度：64 条、256 MiB（对齐每插件资源额度口径）。
    public static let defaults = LongShotPinLimits(
        uncheckedMaxEntryCount: 64,
        uncheckedMaxTotalBytes: 256 * 1024 * 1024)

    /// 公开构造：条目数与总字节上限须 ≥ 1，
    /// 否则抛 `PluginError`（invalidState）。
    public init(maxEntryCount: Int, maxTotalBytes: Int64) throws {
        guard maxEntryCount >= 1 else {
            throw PluginError.invalidState("钉图条目数上限必须 ≥ 1")
        }
        guard maxTotalBytes >= 1 else {
            throw PluginError.invalidState("钉图总字节上限必须 ≥ 1")
        }
        self.init(uncheckedMaxEntryCount: maxEntryCount,
                  uncheckedMaxTotalBytes: maxTotalBytes)
    }

    /// 已通过校验的内部构造。
    private init(uncheckedMaxEntryCount: Int, uncheckedMaxTotalBytes: Int64) {
        self.maxEntryCount = uncheckedMaxEntryCount
        self.maxTotalBytes = uncheckedMaxTotalBytes
    }
}

// MARK: - 钉图快照

/// 钉图快照：条目（登记序）+ 下一序号的可恢复值。
/// 编解码往返全等；内部一致性（标识/序号不重复、序号小于下一
/// 序号、总字节不溢出）在构造与解码两条路径复核。
public struct LongShotPinSnapshot: Sendable, Hashable {
    /// 快照格式版本（当前 1；恢复只接受当前版本）。
    public static let currentFormatVersion = 1

    /// 格式版本。
    public let formatVersion: Int
    /// 条目清单（登记器签发时按序号升序）。
    public let entries: [LongShotPinnedItem]
    /// 下一可用登记序号（大于全部既有序号，≥ 1）。
    public let nextSequence: Int64

    /// 公开构造：版本 ≥ 1、内部一致性成立，
    /// 否则抛 `PluginError`（invalidState）。
    public init(
        formatVersion: Int,
        entries: [LongShotPinnedItem],
        nextSequence: Int64
    ) throws {
        guard formatVersion >= 1 else {
            throw PluginError.invalidState("钉图快照格式版本非法：\(formatVersion)")
        }
        guard let reason = Self.inconsistencyReason(
            entries: entries, nextSequence: nextSequence) else {
            self.formatVersion = formatVersion
            self.entries = entries
            self.nextSequence = nextSequence
            return
        }
        throw PluginError.invalidState("钉图快照内部不一致：\(reason)")
    }

    /// 模块内已验证构造（仅供登记器快照）：登记状态恒满足内部一致性
    /// （登记/恢复均在提交前校验），与公开构造的校验前提等价；
    /// 禁止用于外部或未验证状态。
    init(registryValidatedEntries entries: [LongShotPinnedItem], nextSequence: Int64) {
        self.formatVersion = Self.currentFormatVersion
        self.entries = entries
        self.nextSequence = nextSequence
    }

    /// 编码为 JSON 数据（键序确定）；编码失败结构化拒绝。
    public func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(self)
        } catch {
            throw PluginError.invalidState("钉图快照编码失败")
        }
    }

    /// 从 JSON 数据解码；任一字段非法或版本不符结构化拒绝，
    /// 绝不产生半套恢复状态。
    public static func decoded(from data: Data) throws -> LongShotPinSnapshot {
        do {
            return try JSONDecoder().decode(LongShotPinSnapshot.self, from: data)
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.invalidState(
                "钉图快照解码失败（数据非法或版本结构不符）")
        }
    }

    /// 内部一致性检查；返回首个不一致原因（一致返回 nil）。
    /// 纯函数：公开构造与解码路径共用，解码侧再映射为解码错误。
    static func inconsistencyReason(
        entries: [LongShotPinnedItem], nextSequence: Int64
    ) -> String? {
        guard nextSequence >= 1 else { return "下一序号必须 ≥ 1" }
        var seenIDs = Set<LongShotPinEntryID>()
        var seenSequences = Set<Int64>()
        var total: Int64 = 0
        for entry in entries {
            guard seenIDs.insert(entry.id).inserted else { return "条目标识重复" }
            guard seenSequences.insert(entry.pinnedSequence).inserted else {
                return "登记序号重复"
            }
            guard entry.pinnedSequence < nextSequence else {
                return "登记序号不小于下一序号"
            }
            let added = total.addingReportingOverflow(entry.byteCount)
            guard !added.overflow else { return "总字节溢出" }
            total = added.partialValue
        }
        return nil
    }
}

extension LongShotPinSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case entries
        case nextSequence
    }

    /// 解码路径复用公开构造校验并额外要求当前格式版本。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        let entries = try container.decode([LongShotPinnedItem].self, forKey: .entries)
        let nextSequence = try container.decode(Int64.self, forKey: .nextSequence)
        guard formatVersion == Self.currentFormatVersion else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "钉图快照格式版本不符（仅接受当前版本）"))
        }
        guard Self.inconsistencyReason(entries: entries, nextSequence: nextSequence) == nil else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "钉图快照内部不一致（标识/序号/总字节）"))
        }
        self.formatVersion = formatVersion
        self.entries = entries
        self.nextSequence = nextSequence
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(entries, forKey: .entries)
        try container.encode(nextSequence, forKey: .nextSequence)
    }
}

// MARK: - 钉图登记器（actor 串行）

/// 钉图登记器：全部状态由 actor 串行保护。
/// 上限治理口径冻结：超限拒绝新增且不驱逐既有；检查顺序为
/// 字节与缩放值校验、标识重复、条目数上限、总字节上限。
/// 恢复快照在全部校验通过后整体替换登记，失败不触碰现状。
public actor LongShotPinRegistry {
    /// 生效额度策略。
    public let limits: LongShotPinLimits

    private var entriesByID: [LongShotPinEntryID: LongShotPinnedItem] = [:]
    private var nextSequenceValue: Int64 = 1
    private var totalBytesValue: Int64 = 0

    /// 公开构造。
    public init(limits: LongShotPinLimits = .defaults) {
        self.limits = limits
    }

    /// 当前条目数。
    public var entryCount: Int { entriesByID.count }

    /// 当前总字节（以条目帧字节字段计）。
    public var totalByteCount: Int64 { totalBytesValue }

    /// 登记一枚钉图并返回带序号的条目。
    /// 字节数 < 1 或缩放非法抛 invalidState；标识重复抛
    /// invalidState；条目数或总字节超限抛 quotaExceeded，
    /// 且既有登记逐项不变（不驱逐）。
    @discardableResult
    public func pin(
        id: LongShotPinEntryID,
        resourceID: ResourceID,
        byteCount: Int64,
        position: LongShotPinPoint,
        scale: Double
    ) throws -> LongShotPinnedItem {
        guard byteCount >= 1 else {
            throw PluginError.invalidState("钉图帧字节数必须 ≥ 1")
        }
        guard scale.isFinite, scale >= 0 else {
            throw PluginError.invalidState("钉图缩放值必须为有限非负数")
        }
        guard entriesByID[id] == nil else {
            throw PluginError.invalidState(
                "钉图条目标识重复：\(id.rawValue)",
                details: .object([
                    "reason": .string("duplicatePinID"),
                    "pinID": .string(id.rawValue)
                ]))
        }
        guard entriesByID.count < limits.maxEntryCount else {
            throw PluginError.quotaExceeded(
                "钉图条目数已达上限 \(limits.maxEntryCount)",
                details: .object([
                    "reason": .string("pinCountLimitExceeded"),
                    "maxEntryCount": .number(.int(Int64(limits.maxEntryCount))),
                    "entryCount": .number(.int(Int64(entriesByID.count)))
                ]))
        }
        let added = totalBytesValue.addingReportingOverflow(byteCount)
        guard !added.overflow, added.partialValue <= limits.maxTotalBytes else {
            throw PluginError.quotaExceeded(
                "钉图总字节将超过上限 \(limits.maxTotalBytes)",
                details: .object([
                    "reason": .string("pinBytesLimitExceeded"),
                    "maxTotalBytes": .number(.int(limits.maxTotalBytes)),
                    "totalByteCount": .number(.int(totalBytesValue)),
                    "byteCount": .number(.int(byteCount))
                ]))
        }
        guard nextSequenceValue < Int64.max else {
            throw PluginError.invalidState("钉图登记序号已耗尽")
        }
        let entry = try LongShotPinnedItem(
            id: id, resourceID: resourceID, byteCount: byteCount,
            position: position, scale: scale, pinnedSequence: nextSequenceValue)
        entriesByID[id] = entry
        totalBytesValue = added.partialValue
        nextSequenceValue += 1
        return entry
    }

    /// 取消登记：移除并返回是否生效；未知标识返回 false。
    /// 已用序号不复用，后续登记序号继续单调递增。
    @discardableResult
    public func unpin(id: LongShotPinEntryID) -> Bool {
        guard let removed = entriesByID.removeValue(forKey: id) else { return false }
        totalBytesValue -= removed.byteCount
        return true
    }

    /// 条目列表：按登记序号升序（钉住时序口径，冻结）。
    public func list() -> [LongShotPinnedItem] {
        entriesByID.values.sorted { $0.pinnedSequence < $1.pinnedSequence }
    }

    /// 按标识查询条目；不存在返回 nil。
    public func entry(id: LongShotPinEntryID) -> LongShotPinnedItem? {
        entriesByID[id]
    }

    /// 当前快照：条目按序号升序，下一序号原样保留。
    public func snapshot() -> LongShotPinSnapshot {
        // 内部状态恒一致（登记/恢复均在提交前校验），此处必成；
        // 走模块内已验证构造收敛为不可失败构造，避免强行解包与可失败签名外泄。
        LongShotPinSnapshot(
            registryValidatedEntries: list(), nextSequence: nextSequenceValue)
    }

    /// 以快照值整体恢复登记：先校验额度（条目数与总字节），
    /// 通过后才替换；任一失败当前登记逐项不变。
    public func restore(snapshot: LongShotPinSnapshot) throws {
        guard snapshot.formatVersion == LongShotPinSnapshot.currentFormatVersion else {
            throw PluginError.invalidState(
                "钉图快照格式版本不符（仅接受当前版本）：\(snapshot.formatVersion)")
        }
        try ensureWithinLimits(entries: snapshot.entries)
        applyRestored(entries: snapshot.entries, nextSequence: snapshot.nextSequence)
    }

    /// 以编码数据整体恢复登记：先完整解码再校验额度，
    /// 解码或额度失败当前登记逐项不变。
    public func restore(from data: Data) throws {
        let snapshot = try LongShotPinSnapshot.decoded(from: data)
        try ensureWithinLimits(entries: snapshot.entries)
        applyRestored(entries: snapshot.entries, nextSequence: snapshot.nextSequence)
    }

    /// 恢复额度复核：条目数与总字节不得超出当前策略上限。
    private func ensureWithinLimits(entries: [LongShotPinnedItem]) throws {
        guard entries.count <= limits.maxEntryCount else {
            throw PluginError.quotaExceeded(
                "恢复条目数 \(entries.count) 超过上限 \(limits.maxEntryCount)",
                details: .object([
                    "reason": .string("pinCountLimitExceeded"),
                    "maxEntryCount": .number(.int(Int64(limits.maxEntryCount)))
                ]))
        }
        var total: Int64 = 0
        for entry in entries {
            total += entry.byteCount // 快照内部已校验总和不溢出。
        }
        guard total <= limits.maxTotalBytes else {
            throw PluginError.quotaExceeded(
                "恢复总字节 \(total) 超过上限 \(limits.maxTotalBytes)",
                details: .object([
                    "reason": .string("pinBytesLimitExceeded"),
                    "maxTotalBytes": .number(.int(limits.maxTotalBytes)),
                    "totalByteCount": .number(.int(total))
                ]))
        }
    }

    /// 整体替换登记状态（调用方已完成全部校验）。
    private func applyRestored(
        entries: [LongShotPinnedItem], nextSequence: Int64
    ) {
        entriesByID = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.id, $0) })
        totalBytesValue = entries.reduce(Int64(0)) { $0 + $1.byteCount }
        nextSequenceValue = nextSequence
    }
}
