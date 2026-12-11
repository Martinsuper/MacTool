//
// ClipboardDomainStore.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ClipboardDomain
//
// 剪贴板领域存储（T46，docs/plugin-implementation-tasks.md T46）：
// - 公开 actor 串行访问全部状态，不占用调用方线程；时间戳一律取自
//   注入的 OperationClock，绝不使用真实 Task.sleep 或系统挂钟；
// - 变更管线：内存变换 → 编码 → 后端写 → 成功才发布（写失败内存
//   快照与损坏状态不变，后端错误原样透传）；损坏数据加载进入损坏
//   状态并抛结构化诊断（仅字节数/类别/期望模式版本，不回显内容、
//   不静默覆盖），仅显式 replacingCorrupt: true 可覆盖（与 T31 同口径）；
// - 去重按内容键（格式种类与字节的确定性规范编码摘要）：命中仅刷新
//   最近使用与使用计数，不新增条目；容量按条目数与总字节双限，
//   按最近使用时间淘汰（并列按创建时间序，其次条目标识序保证确定性），
//   淘汰计数在变更结果中可观测；刚记录的条目不在本次淘汰范围内；
// - 归档：导出模式版本 + 载荷摘要 + 确定性排序编码的字节，导入支持
//   整替/合并双模式（合并按内容键去重并计新增数），摘要不符或版本
//   不支持结构化拒绝且现状不变。
//

import CryptoKit
import Foundation
import PluginSDK

/// 剪贴板领域存储：actor 串行访问，构造时注入整份字节后端、
/// `OperationClock` 与额度（目录形态便捷构造与 T31 同序：
/// 目录在前、时钟在后，由宿主装配）。
public actor ClipboardDomainStore {
    /// 当前支持的序列化模式版本。
    public static let currentSchemaVersion = 1

    /// 本次装配的领域额度。
    public let limits: ClipboardDomainLimits

    private let backend: any ClipboardDomainBackend
    private let clock: any OperationClock

    /// 内存快照：条目按标识索引，短语集保持存储顺序
    /// （触发匹配按序返回的依据）。
    private struct Snapshot {
        var entries: [ClipboardEntryID: ClipboardEntry] = [:]
        var phraseSets: [ClipboardPhraseSet] = []
    }

    /// 加载状态：未加载 / 已加载快照 / 已损坏（携带诊断）。
    private enum LoadState {
        case notLoaded
        case loaded(Snapshot)
        case corrupt(ClipboardDomainCorruptionDiagnostic)
    }

    private var loadState: LoadState = .notLoaded

    /// 以后端、时钟与额度构造（宿主装配入口）。
    public init(
        backend: any ClipboardDomainBackend,
        clock: any OperationClock,
        limits: ClipboardDomainLimits = ClipboardDomainLimits.defaults
    ) {
        self.backend = backend
        self.clock = clock
        self.limits = limits
    }

    /// 以文件目录、时钟与额度构造（与 T31 的目录注入同序）。
    public init(
        directory: URL,
        clock: any OperationClock,
        limits: ClipboardDomainLimits = ClipboardDomainLimits.defaults
    ) {
        self.backend = FileClipboardDomainBackend(directory: directory)
        self.clock = clock
        self.limits = limits
    }

    /// 当前损坏诊断；非损坏状态（未加载/已加载）返回 nil。
    public var corruptionDiagnostic: ClipboardDomainCorruptionDiagnostic? {
        if case .corrupt(let diagnostic) = loadState {
            return diagnostic
        }
        return nil
    }

    // MARK: - 加载与查询

    /// 从后端重新加载整份领域数据并发布为当前快照：
    /// 无数据时为空存储；损坏时进入损坏状态并抛结构化诊断；
    /// 后端读失败原样透传且当前快照/状态不变。
    @discardableResult
    public func load() throws -> ClipboardStoreStatistics {
        let data = try backend.readClipboardDomainData()
        guard let data else {
            let empty = Snapshot()
            loadState = .loaded(empty)
            return Self.statistics(of: empty)
        }
        do {
            let decoded = try Self.decodeSnapshotData(data, limits: limits)
            loadState = .loaded(decoded)
            return Self.statistics(of: decoded)
        } catch let diagnostic as ClipboardDomainCorruptionDiagnostic {
            loadState = .corrupt(diagnostic)
            throw diagnostic.pluginError()
        }
    }

    /// 全部条目（最近使用倒序，并列按创建时间倒序、条目标识升序，
    /// 确定性排序）；未加载时先从后端加载，已损坏时抛同一诊断。
    public func allEntries() throws -> [ClipboardEntry] {
        Self.recentFirst(Array(try ensuredSnapshot(replacingCorrupt: false).entries.values))
    }

    /// 按条目标识查询单条条目；不存在返回 nil。
    public func entry(id: ClipboardEntryID) throws -> ClipboardEntry? {
        try ensuredSnapshot(replacingCorrupt: false).entries[id]
    }

    /// 存储统计快照（条目数、总字节、短语集数）。
    public func statistics() throws -> ClipboardStoreStatistics {
        Self.statistics(of: try ensuredSnapshot(replacingCorrupt: false))
    }

    /// 统一查询：文本子串（大小写不敏感，仅文本格式解码内容，
    /// 文本为空串时返回空结果）与格式种类（满足任一即命中，
    /// 空集合返回空结果）可组合为 AND；两参数皆 nil 时等同
    /// `allEntries()`。结果为最近使用倒序的确定性排序。
    public func query(
        text: String? = nil,
        formatIdentifiers: Set<String>? = nil
    ) throws -> [ClipboardEntry] {
        let snapshot = try ensuredSnapshot(replacingCorrupt: false)
        var entries = Array(snapshot.entries.values)
        if let formatIdentifiers {
            guard !formatIdentifiers.isEmpty else { return [] }
            entries = entries.filter { entry in
                entry.formats.contains { formatIdentifiers.contains($0.uniformTypeIdentifier) }
            }
        }
        if let text {
            let needle = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return [] }
            entries = entries.filter { entry in
                entry.textContents.contains { $0.lowercased().contains(needle) }
            }
        }
        return Self.recentFirst(entries)
    }

    /// 文本子串搜索（大小写不敏感，限文本格式解码内容）；
    /// 查询为空时返回空结果。
    public func search(text: String) throws -> [ClipboardEntry] {
        try query(text: text)
    }

    /// 格式种类过滤（满足任一格式即命中，空集合返回空结果）。
    public func entries(containingAnyFormat formatIdentifiers: Set<String>) throws -> [ClipboardEntry] {
        try query(formatIdentifiers: formatIdentifiers)
    }

    // MARK: - 条目变更

    /// 记录一组格式数据（时间戳取注入时钟当前读数）：内容键命中
    /// 既有条目时仅刷新其最近使用与使用计数并返回既有条目
    /// （`isNewEntry` 为 false）；新增时执行双限容量治理（条目数
    /// 与总字节，按最近使用淘汰，并列按创建时间序），被淘汰条目
    /// 在结果中可观测。单条目字节超过存储总上限时以 quotaExceeded
    /// 拒绝且不产生条目。显式 `entryID` 与既有异内容条目冲突时拒绝。
    public func record(
        formats: [ClipboardFormatData],
        entryID: ClipboardEntryID? = nil,
        replacingCorrupt: Bool = false
    ) throws -> ClipboardRecordResult {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        let now = try nowMillisecondsChecked()
        let probeID = try entryID ?? ClipboardEntryID(UUID().uuidString)
        let probe = try ClipboardEntry(
            id: probeID,
            createdAtMilliseconds: now,
            lastUsedAtMilliseconds: now,
            formats: formats,
            useCount: 1,
            limits: limits
        )
        if let existing = working.entries.values.first(where: { $0.contentKey == probe.contentKey }) {
            let refreshed = try existing.markingUsed(atMilliseconds: now)
            working.entries[existing.id] = refreshed
            try commit(working)
            return ClipboardRecordResult(entry: refreshed, isNewEntry: false, evictedEntryIDs: [])
        }
        guard working.entries[probe.id] == nil else {
            throw PluginError.invalidState(
                "剪贴板条目标识已存在（异内容冲突）：\(probe.id.rawValue)"
            )
        }
        guard probe.totalByteCount <= limits.maxTotalBytes else {
            throw PluginError.quotaExceeded(
                "剪贴板单条目字节 \(probe.totalByteCount) 超过存储总量上限 "
                    + "\(limits.maxTotalBytes)",
                details: .object([
                    "byteCount": .number(.int(probe.totalByteCount)),
                    "limit": .number(.int(limits.maxTotalBytes))
                ])
            )
        }
        working.entries[probe.id] = probe
        let evicted = Self.evictToLimits(
            snapshot: &working, protecting: [probe.id], limits: limits
        )
        try commit(working)
        return ClipboardRecordResult(entry: probe, isNewEntry: true, evictedEntryIDs: evicted)
    }

    /// 标记条目已使用：最近使用刷新为注入时钟读数、使用计数递增
    /// 并持久化；条目不存在时结构化拒绝。
    @discardableResult
    public func recordUse(
        entryID: ClipboardEntryID,
        replacingCorrupt: Bool = false
    ) throws -> ClipboardEntry {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        guard let existing = working.entries[entryID] else {
            throw PluginError.invalidState(
                "剪贴板条目不存在：\(entryID.rawValue)",
                details: .object(["entryID": .string(entryID.rawValue)])
            )
        }
        let updated = try existing.markingUsed(atMilliseconds: try nowMillisecondsChecked())
        working.entries[entryID] = updated
        try commit(working)
        return updated
    }

    /// 删除条目（不存在时返回 false 幂等）。
    @discardableResult
    public func removeEntry(
        id: ClipboardEntryID,
        replacingCorrupt: Bool = false
    ) throws -> Bool {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        guard working.entries.removeValue(forKey: id) != nil else {
            return false
        }
        try commit(working)
        return true
    }

    // MARK: - 短语集 CRUD 与触发匹配

    /// 全部短语集（保持存储顺序）。
    public func allPhraseSets() throws -> [ClipboardPhraseSet] {
        try ensuredSnapshot(replacingCorrupt: false).phraseSets
    }

    /// 按短语集标识查询；不存在返回 nil。
    public func phraseSet(id: ClipboardPhraseSetID) throws -> ClipboardPhraseSet? {
        try ensuredSnapshot(replacingCorrupt: false).phraseSets.first { $0.id == id }
    }

    /// 新增或更新短语集（按标识 upsert；既有标识保持存储位置，
    /// 新标识追加至末尾；集合内触发词唯一性由短语集构造复核）。
    @discardableResult
    public func savePhraseSet(
        _ phraseSet: ClipboardPhraseSet,
        replacingCorrupt: Bool = false
    ) throws -> ClipboardPhraseSet {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        if let index = working.phraseSets.firstIndex(where: { $0.id == phraseSet.id }) {
            working.phraseSets[index] = phraseSet
        } else {
            working.phraseSets.append(phraseSet)
        }
        try commit(working)
        return phraseSet
    }

    /// 删除短语集（不存在时返回 false 幂等）。
    @discardableResult
    public func removePhraseSet(
        id: ClipboardPhraseSetID,
        replacingCorrupt: Bool = false
    ) throws -> Bool {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        guard let index = working.phraseSets.firstIndex(where: { $0.id == id }) else {
            return false
        }
        working.phraseSets.remove(at: index)
        try commit(working)
        return true
    }

    /// 向短语集新增短语：集合不存在或集合内出现重复触发词
    /// （去空白、大小写不敏感）时拒绝且现状不变。
    @discardableResult
    public func addPhrase(
        _ phrase: ClipboardPhrase,
        toPhraseSet phraseSetID: ClipboardPhraseSetID,
        replacingCorrupt: Bool = false
    ) throws -> ClipboardPhraseSet {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        guard let index = working.phraseSets.firstIndex(where: { $0.id == phraseSetID }) else {
            throw PluginError.invalidState(
                "剪贴板短语集不存在：\(phraseSetID.rawValue)",
                details: .object(["phraseSetID": .string(phraseSetID.rawValue)])
            )
        }
        let current = working.phraseSets[index]
        let updated = try ClipboardPhraseSet(
            id: current.id,
            name: current.name,
            phrases: current.phrases + [phrase]
        )
        working.phraseSets[index] = updated
        try commit(working)
        return updated
    }

    /// 从短语集删除短语（按触发词去空白、大小写不敏感匹配）；
    /// 短语不存在返回 false，短语集不存在时结构化拒绝。
    @discardableResult
    public func removePhrase(
        trigger: String,
        fromPhraseSet phraseSetID: ClipboardPhraseSetID,
        replacingCorrupt: Bool = false
    ) throws -> Bool {
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        guard let index = working.phraseSets.firstIndex(where: { $0.id == phraseSetID }) else {
            throw PluginError.invalidState(
                "剪贴板短语集不存在：\(phraseSetID.rawValue)",
                details: .object(["phraseSetID": .string(phraseSetID.rawValue)])
            )
        }
        let needle = trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = working.phraseSets[index]
        let remaining = current.phrases.filter { $0.normalizedTrigger != needle }
        guard remaining.count != current.phrases.count else {
            return false
        }
        let updated = try ClipboardPhraseSet(
            id: current.id,
            name: current.name,
            phrases: remaining
        )
        working.phraseSets[index] = updated
        try commit(working)
        return true
    }

    /// 短语触发精确匹配：触发词去除首尾空白后按大小写不敏感全等
    /// 命中（查询为空时返回空结果）；同触发词在多个短语集出现时
    /// 按短语集存储顺序返回。
    public func phraseMatches(trigger: String) throws -> [ClipboardPhraseMatch] {
        let snapshot = try ensuredSnapshot(replacingCorrupt: false)
        let needle = trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        var matches: [ClipboardPhraseMatch] = []
        for phraseSet in snapshot.phraseSets {
            for phrase in phraseSet.phrases where phrase.normalizedTrigger == needle {
                matches.append(ClipboardPhraseMatch(phraseSetID: phraseSet.id, phrase: phrase))
            }
        }
        return matches
    }

    // MARK: - 归档

    /// 导出归档字节：模式版本 + 载荷摘要 + 确定性排序编码
    /// （条目按标识排序、短语集保持存储顺序）。
    public func exportArchive() throws -> Data {
        let snapshot = try ensuredSnapshot(replacingCorrupt: false)
        let payload = Self.snapshotJSON(snapshot)
        let digest = FeatureDigest.sha256Hex(Data(StrictJSON.encode(payload)))
        let root: JSONValue = .object([
            "payload": payload,
            "payloadSHA256": .string(digest),
            "schemaVersion": .number(.int(Int64(Self.currentSchemaVersion)))
        ])
        return Data(StrictJSON.encode(root))
    }

    /// 导入归档字节：先完成模式版本、载荷摘要与整份形态校验
    /// （任一不符结构化拒绝且现状不变），再按模式应用：
    /// 整替以归档内容整体替换并执行容量治理；合并按内容键去重
    /// 并入（重复跳过计数、新增计数可观测，条目标识与异内容
    /// 条目冲突时整单拒绝），短语集按标识替换或追加。
    public func importArchive(
        _ data: Data,
        mode: ClipboardArchiveImportMode,
        replacingCorrupt: Bool = false
    ) throws -> ClipboardArchiveImportResult {
        let archive = try Self.decodeArchive(data, limits: limits)
        for entry in archive.entries.values {
            try entry.validateLimits(limits)
        }
        var working = try ensuredSnapshot(replacingCorrupt: replacingCorrupt)
        let addedEntryCount: Int
        let skippedDuplicateEntryCount: Int
        let evictedEntryIDs: [ClipboardEntryID]
        switch mode {
        case .replace:
            working = archive
            evictedEntryIDs = Self.evictToLimits(snapshot: &working, protecting: [], limits: limits)
            addedEntryCount = archive.entries.count
            skippedDuplicateEntryCount = 0
        case .merge:
            var knownContentKeys = Set(working.entries.values.map(\.contentKey))
            var added = 0
            var skipped = 0
            var addedIDs: [ClipboardEntryID] = []
            let orderedArchiveEntries = archive.entries.values.sorted {
                if $0.createdAtMilliseconds != $1.createdAtMilliseconds {
                    return $0.createdAtMilliseconds < $1.createdAtMilliseconds
                }
                return $0.id.rawValue < $1.id.rawValue
            }
            for entry in orderedArchiveEntries {
                if knownContentKeys.contains(entry.contentKey) {
                    skipped += 1
                    continue
                }
                guard working.entries[entry.id] == nil else {
                    throw PluginError.invalidState(
                        "归档条目标识与既有异内容条目冲突：\(entry.id.rawValue)",
                        details: .object([
                            "category": .string(
                                ClipboardDomainCorruptionCategory.duplicateEntryID.rawValue
                            ),
                            "entryID": .string(entry.id.rawValue)
                        ])
                    )
                }
                working.entries[entry.id] = entry
                knownContentKeys.insert(entry.contentKey)
                addedIDs.append(entry.id)
                added += 1
            }
            for phraseSet in archive.phraseSets {
                if let index = working.phraseSets.firstIndex(where: { $0.id == phraseSet.id }) {
                    working.phraseSets[index] = phraseSet
                } else {
                    working.phraseSets.append(phraseSet)
                }
            }
            evictedEntryIDs = Self.evictToLimits(
                snapshot: &working, protecting: Set(addedIDs), limits: limits
            )
            addedEntryCount = added
            skippedDuplicateEntryCount = skipped
        }
        try commit(working)
        let stats = Self.statistics(of: working)
        return ClipboardArchiveImportResult(
            mode: mode,
            addedEntryCount: addedEntryCount,
            skippedDuplicateEntryCount: skippedDuplicateEntryCount,
            evictedEntryCount: evictedEntryIDs.count,
            entryCount: stats.entryCount,
            phraseSetCount: stats.phraseSetCount
        )
    }

    // MARK: - 状态与变更管线

    private func nowMillisecondsChecked() throws -> Int64 {
        let now = clock.nowMilliseconds
        guard now >= 0 else {
            throw PluginError.invalidState("注入时钟读数非法（负毫秒）")
        }
        return now
    }

    /// 确保变更/查询基线可用：损坏状态普通访问拒绝并抛同一诊断，
    /// 显式 `replacingCorrupt` 时以空快照为基线覆盖。
    private func ensuredSnapshot(replacingCorrupt: Bool) throws -> Snapshot {
        switch loadState {
        case .loaded(let snapshot):
            return snapshot
        case .corrupt(let diagnostic):
            if replacingCorrupt {
                return Snapshot()
            }
            throw diagnostic.pluginError()
        case .notLoaded:
            let data = try backend.readClipboardDomainData()
            guard let data else {
                let empty = Snapshot()
                loadState = .loaded(empty)
                return empty
            }
            do {
                let decoded = try Self.decodeSnapshotData(data, limits: limits)
                loadState = .loaded(decoded)
                return decoded
            } catch let diagnostic as ClipboardDomainCorruptionDiagnostic {
                loadState = .corrupt(diagnostic)
                if replacingCorrupt {
                    return Snapshot()
                }
                throw diagnostic.pluginError()
            }
        }
    }

    /// 变更管线后段：编码并写后端，写入成功后才发布新快照
    /// （写失败原样透传，内存快照与损坏状态保持不变）。
    private func commit(_ snapshot: Snapshot) throws {
        let data = Self.encodeSnapshot(snapshot)
        try backend.writeClipboardDomainData(data)
        loadState = .loaded(snapshot)
    }

    // MARK: - 排序、容量治理与统计

    /// 最近使用倒序的确定性排序：最近使用降序、创建时间降序、
    /// 条目标识升序。
    private static func recentFirst(_ entries: [ClipboardEntry]) -> [ClipboardEntry] {
        entries.sorted {
            if $0.lastUsedAtMilliseconds != $1.lastUsedAtMilliseconds {
                return $0.lastUsedAtMilliseconds > $1.lastUsedAtMilliseconds
            }
            if $0.createdAtMilliseconds != $1.createdAtMilliseconds {
                return $0.createdAtMilliseconds > $1.createdAtMilliseconds
            }
            return $0.id.rawValue < $1.id.rawValue
        }
    }

    private static func totalByteCount(of snapshot: Snapshot) -> Int64 {
        snapshot.entries.values.reduce(Int64(0)) { $0 + $1.totalByteCount }
    }

    private static func statistics(of snapshot: Snapshot) -> ClipboardStoreStatistics {
        ClipboardStoreStatistics(
            entryCount: snapshot.entries.count,
            totalByteCount: totalByteCount(of: snapshot),
            phraseSetCount: snapshot.phraseSets.count
        )
    }

    /// 双限容量治理：条目数或总字节超限时按最近使用时间升序
    /// （并列按创建时间升序、其次条目标识升序）逐条淘汰；
    /// `protecting` 内条目（本次刚记录/合并新增）不参与本次淘汰。
    private static func evictToLimits(
        snapshot: inout Snapshot,
        protecting: Set<ClipboardEntryID>,
        limits: ClipboardDomainLimits
    ) -> [ClipboardEntryID] {
        var evicted: [ClipboardEntryID] = []
        while snapshot.entries.count > limits.maxEntryCount
            || totalByteCount(of: snapshot) > limits.maxTotalBytes {
            let candidates = snapshot.entries.values
                .filter { !protecting.contains($0.id) }
                .sorted {
                    if $0.lastUsedAtMilliseconds != $1.lastUsedAtMilliseconds {
                        return $0.lastUsedAtMilliseconds < $1.lastUsedAtMilliseconds
                    }
                    if $0.createdAtMilliseconds != $1.createdAtMilliseconds {
                        return $0.createdAtMilliseconds < $1.createdAtMilliseconds
                    }
                    return $0.id.rawValue < $1.id.rawValue
                }
            guard let victim = candidates.first else { break }
            snapshot.entries.removeValue(forKey: victim.id)
            evicted.append(victim.id)
        }
        return evicted
    }

    // MARK: - 编解码

    /// 整份快照 JSON（条目按标识排序、短语集保持存储顺序）。
    private static func snapshotJSON(_ snapshot: Snapshot) -> JSONValue {
        let orderedEntries = snapshot.entries.keys
            .sorted { $0.rawValue < $1.rawValue }
            .compactMap { snapshot.entries[$0] }
        return .object([
            "entries": .array(orderedEntries.map(\.jsonRepresentation)),
            "phraseSets": .array(snapshot.phraseSets.map(\.jsonRepresentation)),
            "schemaVersion": .number(.int(Int64(currentSchemaVersion)))
        ])
    }

    private static func encodeSnapshot(_ snapshot: Snapshot) -> Data {
        Data(StrictJSON.encode(snapshotJSON(snapshot)))
    }

    /// 按额度推导有界解码参数：字节上限覆盖 Base64 膨胀后的整份
    /// 快照（双限内的条目总量），并夹紧到实现可接受范围。
    private static func decodeBounds(limits: ClipboardDomainLimits) -> JSONDecodeBounds {
        let miB: Int64 = 1024 * 1024
        var estimated: Int64 = miB
        estimated += min(limits.maxTotalBytes, 128 * miB) * 2
        estimated += min(Int64(limits.maxEntryCount), 1_000_000) * 8192
        let clampedBytes = min(max(estimated, miB), 512 * miB)
        let entryElements = min(Int64(limits.maxEntryCount), 1_000_000)
        let elements = min(max(entryElements * 8 + 65_536, 65_536), 1_000_000)
        let stringLength = min(
            max(min(limits.maxFormatItemBytes, 32 * miB) * 2, miB),
            64 * miB
        )
        return JSONDecodeBounds(
            maxBytes: Int(clampedBytes),
            maxDepth: 64,
            maxStringLength: Int(stringLength),
            maxContainerElements: Int(elements)
        )
    }

    private static func diagnostic(
        _ category: ClipboardDomainCorruptionCategory,
        byteCount: Int
    ) -> ClipboardDomainCorruptionDiagnostic {
        ClipboardDomainCorruptionDiagnostic(
            byteCount: byteCount,
            category: category,
            expectedSchemaVersion: currentSchemaVersion
        )
    }

    private static func decodeSnapshotData(
        _ data: Data,
        limits: ClipboardDomainLimits
    ) throws -> Snapshot {
        let json: JSONValue
        do {
            json = try StrictJSON.parse(data, bounds: decodeBounds(limits: limits))
        } catch {
            throw diagnostic(.undecodable, byteCount: data.count)
        }
        return try decodeSnapshotJSON(json, byteCount: data.count)
    }

    /// 快照对象解码：键集精确匹配、模式版本校验、重复标识/内容键/
    /// 短语集标识拒绝；失败统一以类别化诊断组装（不回显内容）。
    private static func decodeSnapshotJSON(
        _ json: JSONValue,
        byteCount: Int
    ) throws -> Snapshot {
        guard case .object(let object) = json,
            Set(object.keys) == ["entries", "phraseSets", "schemaVersion"] else {
            throw diagnostic(.invalidShape, byteCount: byteCount)
        }
        guard case .number(let schemaNumber) = object["schemaVersion"],
            let schemaVersion = schemaNumber.intValue else {
            throw diagnostic(.invalidShape, byteCount: byteCount)
        }
        if schemaVersion > Int64(currentSchemaVersion) {
            throw diagnostic(.unsupportedSchemaVersion, byteCount: byteCount)
        }
        guard schemaVersion == Int64(currentSchemaVersion),
            case .array(let entryElements) = object["entries"],
            case .array(let phraseSetElements) = object["phraseSets"] else {
            throw diagnostic(.invalidShape, byteCount: byteCount)
        }
        var snapshot = Snapshot()
        var seenContentKeys = Set<String>()
        for element in entryElements {
            let entry: ClipboardEntry
            do {
                entry = try ClipboardEntry.decode(json: element)
            } catch let failure as ClipboardDomainDecodeFailure {
                switch failure {
                case .category(let category):
                    throw diagnostic(category, byteCount: byteCount)
                }
            } catch {
                throw diagnostic(.invalidShape, byteCount: byteCount)
            }
            guard snapshot.entries[entry.id] == nil else {
                throw diagnostic(.duplicateEntryID, byteCount: byteCount)
            }
            guard seenContentKeys.insert(entry.contentKey).inserted else {
                throw diagnostic(.duplicateContentKey, byteCount: byteCount)
            }
            snapshot.entries[entry.id] = entry
        }
        var seenPhraseSetIDs = Set<ClipboardPhraseSetID>()
        for element in phraseSetElements {
            let phraseSet: ClipboardPhraseSet
            do {
                phraseSet = try ClipboardPhraseSet.decode(json: element)
            } catch let failure as ClipboardDomainDecodeFailure {
                switch failure {
                case .category(let category):
                    throw diagnostic(category, byteCount: byteCount)
                }
            } catch {
                throw diagnostic(.invalidShape, byteCount: byteCount)
            }
            guard seenPhraseSetIDs.insert(phraseSet.id).inserted else {
                throw diagnostic(.duplicatePhraseSetID, byteCount: byteCount)
            }
            snapshot.phraseSets.append(phraseSet)
        }
        return snapshot
    }

    /// 归档解码：模式版本 → 载荷摘要 → 整份形态校验，任一不符以
    /// 结构化 PluginError 拒绝（类别化 details，不回显内容）。
    private static func decodeArchive(
        _ data: Data,
        limits: ClipboardDomainLimits
    ) throws -> Snapshot {
        let json: JSONValue
        do {
            json = try StrictJSON.parse(data, bounds: decodeBounds(limits: limits))
        } catch {
            throw diagnostic(.undecodable, byteCount: data.count).pluginError()
        }
        guard case .object(let object) = json,
            Set(object.keys) == ["payload", "payloadSHA256", "schemaVersion"] else {
            throw diagnostic(.invalidShape, byteCount: data.count).pluginError()
        }
        guard case .number(let schemaNumber) = object["schemaVersion"],
            let schemaVersion = schemaNumber.intValue else {
            throw diagnostic(.invalidShape, byteCount: data.count).pluginError()
        }
        if schemaVersion > Int64(currentSchemaVersion) {
            throw diagnostic(.unsupportedSchemaVersion, byteCount: data.count).pluginError()
        }
        guard schemaVersion == Int64(currentSchemaVersion),
            case .string(let declaredDigest) = object["payloadSHA256"],
            case .object = object["payload"] else {
            throw diagnostic(.invalidShape, byteCount: data.count).pluginError()
        }
        let payload = object["payload"] ?? .null
        let computedDigest = FeatureDigest.sha256Hex(
            Data(StrictJSON.encode(payload))
        )
        guard computedDigest == declaredDigest else {
            throw diagnostic(.digestMismatch, byteCount: data.count).pluginError()
        }
        do {
            return try decodeSnapshotJSON(payload, byteCount: data.count)
        } catch let diagnostic as ClipboardDomainCorruptionDiagnostic {
            throw diagnostic.pluginError()
        }
    }
}
