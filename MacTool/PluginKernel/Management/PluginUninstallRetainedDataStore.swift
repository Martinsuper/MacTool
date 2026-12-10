//
// PluginUninstallRetainedDataStore.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 卸载保留数据存储（T34，docs/plugin-implementation-tasks.md T34、
// docs/plugin-architecture.md 第 8、10 节「卸载和清除数据是独立操作」）：
// - 独立于插件管理存储（T31）：仅保存卸载时保留下来的管理记录值
//   （活动版本、授权快照、配置元数据、模式版本、时间戳）与保留时刻，
//   供同插件重新安装后经恢复入口还原记录；
// - 后端只负责整份字节的读取/原子写入（内存与文件双实现，沿 T31
//   PluginManagementBackend 先例）；语义校验、模式版本与损坏诊断由
//   本存储承担，损坏条目绝不静默覆盖、绝不回显原始内容；
// - 恢复时的密钥形态/模式校验由恢复入口再次执行 T31 记录校验
//   （ManagedPluginRecord 公开构造与 PluginManagementStore.upsert），
//   本存储的条目解码同样经 ManagedPluginRecord.decode 复核。
//

import Foundation
import PluginSDK

// MARK: - 保留数据损坏诊断

/// 保留插件数据损坏诊断：仅含字节数、失败类别与期望模式版本，
/// 绝不回显原始内容（docs/plugin-sdk-protocol.md 第 12 节）。
public struct RetainedPluginDataDiagnostic: Error, Sendable, Equatable, CustomStringConvertible {
    /// 损坏数据的字节数。
    public let byteCount: Int
    /// 失败类别（复用管理数据损坏类别枚举）。
    public let category: PluginManagementCorruptionCategory
    /// 本实现期望（支持）的模式版本。
    public let expectedSchemaVersion: Int

    /// 公开构造。
    public init(
        byteCount: Int,
        category: PluginManagementCorruptionCategory,
        expectedSchemaVersion: Int
    ) {
        self.byteCount = byteCount
        self.category = category
        self.expectedSchemaVersion = expectedSchemaVersion
    }

    /// 映射为结构化 `PluginError`（kind: invalidState）；消息与 details
    /// 只含字节数、类别与期望模式版本，不回显任何原始内容。
    public func pluginError() -> PluginError {
        PluginError.invalidState(
            "保留插件数据已损坏（类别 \(category.rawValue)，字节数 \(byteCount)），拒绝恢复或覆盖",
            details: .object([
                "byteCount": .number(.int(Int64(byteCount))),
                "category": .string(category.rawValue),
                "expectedSchemaVersion": .number(.int(Int64(expectedSchemaVersion)))
            ])
        )
    }

    public var description: String {
        "RetainedPluginDataDiagnostic(byteCount: \(byteCount), "
            + "category: \(category.rawValue), "
            + "expectedSchemaVersion: \(expectedSchemaVersion))"
    }
}

// MARK: - 保留条目

/// 单条保留数据：卸载前的管理记录值与保留时刻（注入时钟毫秒）。
/// 记录本身已由 T31 公开构造校验（模式版本、配置元数据密钥形态）；
/// 本构造再复核一遍后才允许落入保留存储。
public struct RetainedPluginDataEntry: Sendable, Equatable, Hashable {
    /// 卸载前的管理记录（版本、启用意图、授权快照、配置元数据、
    /// 模式版本与卸载前时间戳的完整值）。
    public let record: ManagedPluginRecord
    /// 保留时刻（注入时钟读数，写入保留条目时由存储刷新）。
    public let retainedAtMilliseconds: Int64

    /// 序列化键集白名单（精确集合；含内嵌管理记录对象）。
    static let serializedKeys: Set<String> = [
        "pluginID",
        "record",
        "retainedAtMilliseconds"
    ]

    /// 公开构造：校验保留时刻非负，并再次通过 T31 记录校验
    /// （模式版本与配置元数据密钥形态）；非法抛 `invalidState`，
    /// 消息不回显任何配置内容。
    public init(record: ManagedPluginRecord, retainedAtMilliseconds: Int64) throws {
        guard retainedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("保留数据保留时刻非法（负毫秒）")
        }
        try Self.validateRecord(record)
        self.record = record
        self.retainedAtMilliseconds = retainedAtMilliseconds
    }

    /// 内部记录校验：模式版本与配置元数据形态（与
    /// PluginManagementStore.validateRecord 同口径）。
    static func validateRecord(_ record: ManagedPluginRecord) throws {
        guard record.schemaVersion == ManagedPluginRecord.currentSchemaVersion else {
            throw PluginError.invalidState(
                "插件管理记录模式版本不受支持：\(record.schemaVersion)"
                    + "（当前支持 \(ManagedPluginRecord.currentSchemaVersion)）"
            )
        }
        guard record.updatedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("插件管理记录更新时间戳非法（负毫秒）")
        }
        try ManagedPluginRecord.validateConfigurationMetadata(
            record.configurationMetadata
        )
    }

    /// JSON 表示（唯一序列化来源）：内嵌记录复用其自身 JSON 表示。
    var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(record.pluginID.rawValue),
            "record": record.jsonRepresentation,
            "retainedAtMilliseconds": .number(.int(retainedAtMilliseconds))
        ])
    }

    /// 从持久化 JSON 解码：键集精确匹配，内嵌记录经 T31 解码校验
    /// （含密钥形态），且条目插件 ID 须与内嵌记录一致；
    /// 失败归类为形态非法（或模式版本过高），细节由存储层组装诊断。
    static func decode(json: JSONValue) throws -> RetainedPluginDataEntry {
        func invalidShape() -> PluginManagementDecodeFailure {
            .category(.invalidShape)
        }
        guard case .object(let object) = json,
            Set(object.keys) == serializedKeys else {
            throw invalidShape()
        }
        guard case .string(let pluginIDRaw) = object["pluginID"],
            let pluginID = try? PluginID(pluginIDRaw),
            case .number(let retainedNumber) = object["retainedAtMilliseconds"],
            let retainedAtMilliseconds = retainedNumber.intValue,
            retainedAtMilliseconds >= 0,
            let recordJSON = object["record"] else {
            throw invalidShape()
        }
        let record: ManagedPluginRecord
        do {
            record = try ManagedPluginRecord.decode(json: recordJSON)
        } catch {
            throw invalidShape()
        }
        guard record.pluginID == pluginID else {
            throw invalidShape()
        }
        do {
            return try RetainedPluginDataEntry(
                record: record,
                retainedAtMilliseconds: retainedAtMilliseconds
            )
        } catch {
            throw invalidShape()
        }
    }
}

// MARK: - 存储后端

/// 保留插件数据存储后端：读取/原子写入整份保留数据的原始字节；
/// 写入 nil 表示清除全部保留数据。后端不理解条目语义。
public protocol RetainedPluginDataBackend: Sendable {
    /// 读取当前原始字节；从未写入（无数据）时返回 nil。
    func readRetainedData() throws -> Data?

    /// 原子写入整份原始字节；nil 表示清除（删除已存字节）。
    func writeRetainedData(_ data: Data?) throws
}

/// 内存后端：整份字节保存在内存中（测试与无持久化场景）。
public final class InMemoryRetainedPluginDataBackend:
    RetainedPluginDataBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?

    /// 以可选初始字节构造（便于注入损坏数据做诊断测试）。
    public init(initialData: Data? = nil) {
        storedData = initialData
    }

    public func readRetainedData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    public func writeRetainedData(_ data: Data?) throws {
        lock.lock()
        defer { lock.unlock() }
        storedData = data
    }
}

/// 文件后端：字节落盘到注入目录下的固定文件（原子写）；
/// 写入 nil 时删除该文件（不存在时无操作）。
public final class FileRetainedPluginDataBackend:
    RetainedPluginDataBackend, @unchecked Sendable {
    /// 保留数据文件名（固定，避免调用方拼接任意路径）。
    public static let fileName = "plugin-retained-data.json"

    /// 调用方注入的目录（如 Application Support 下的 platform 目录；
    /// 测试注入临时存储根目录）。
    public let directory: URL

    /// 数据文件完整 URL。
    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName)
    }

    /// 公开构造：仅接受目录，文件名固定。
    public init(directory: URL) {
        self.directory = directory
    }

    public func readRetainedData() throws -> Data? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    public func writeRetainedData(_ data: Data?) throws {
        let url = fileURL
        guard let data else {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return
        }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic])
    }
}

// MARK: - 保留数据存储

/// 保留插件数据存储：构造时注入后端与 `OperationClock`
/// （保留时刻取注入时钟）。语义与 T31 PluginManagementStore 对齐：
/// 无数据加载为空集合；损坏进入损坏状态并抛结构化诊断，普通写入
/// 拒绝且原字节不变，仅显式 `replacingCorrupt: true` 可覆盖；
/// 变更由 mutationLock 串行化，后端写入成功后才发布新快照。
public final class RetainedPluginDataStore: @unchecked Sendable {
    /// 当前支持的序列化模式版本。
    public static let currentSchemaVersion = ManagedPluginRecord.currentSchemaVersion

    private let backend: any RetainedPluginDataBackend
    private let clock: any OperationClock

    private let stateLock = NSLock()
    private let mutationLock = NSLock()

    private enum LoadState {
        case notLoaded
        case loaded([PluginID: RetainedPluginDataEntry])
        case corrupt(RetainedPluginDataDiagnostic)
    }

    private var loadState: LoadState = .notLoaded

    /// 以后端与时钟构造（宿主装配入口）。
    public init(backend: any RetainedPluginDataBackend, clock: any OperationClock) {
        self.backend = backend
        self.clock = clock
    }

    /// 以文件目录与时钟构造（与 T31 的目录注入同序，由宿主装配）。
    public convenience init(directory: URL, clock: any OperationClock) {
        self.init(
            backend: FileRetainedPluginDataBackend(directory: directory),
            clock: clock
        )
    }

    /// 当前损坏诊断；非损坏状态（未加载/已加载）返回 nil。
    public var corruptionDiagnostic: RetainedPluginDataDiagnostic? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if case .corrupt(let diagnostic) = loadState {
            return diagnostic
        }
        return nil
    }

    // MARK: - 加载与查询

    /// 从后端重新加载整份保留数据并发布为当前快照：
    /// 无数据时为空集合；损坏时进入损坏状态并抛结构化诊断；
    /// 后端读失败原样透传且当前快照/状态不变。
    @discardableResult
    public func load() throws -> [RetainedPluginDataEntry] {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let data = try backend.readRetainedData()
        guard let data else {
            publish(.loaded([:]))
            return []
        }
        do {
            let decoded = try Self.decodeSnapshot(data)
            publish(.loaded(decoded))
            return Self.sortedEntries(decoded)
        } catch let diagnostic as RetainedPluginDataDiagnostic {
            publish(.corrupt(diagnostic))
            throw diagnostic.pluginError()
        }
    }

    /// 全部保留条目（按插件 ID 排序）；未加载时先从后端加载，
    /// 已损坏时抛存储的同一诊断错误。
    public func allEntries() throws -> [RetainedPluginDataEntry] {
        switch currentLoadState() {
        case .loaded(let entries):
            return Self.sortedEntries(entries)
        case .corrupt(let diagnostic):
            throw diagnostic.pluginError()
        case .notLoaded:
            return try load()
        }
    }

    /// 按插件 ID 查询单条保留条目；不存在返回 nil（语义同 `allEntries`）。
    public func entry(for pluginID: PluginID) throws -> RetainedPluginDataEntry? {
        switch currentLoadState() {
        case .loaded(let entries):
            return entries[pluginID]
        case .corrupt(let diagnostic):
            throw diagnostic.pluginError()
        case .notLoaded:
            return try load().first { $0.record.pluginID == pluginID }
        }
    }

    // MARK: - 变更入口

    /// 以给定记录保留一条数据：保留时刻刷新为注入时钟当前读数，
    /// 同插件既有条目整条替换；返回落盘后的条目。
    @discardableResult
    public func save(
        record: ManagedPluginRecord,
        replacingCorrupt: Bool = false
    ) throws -> RetainedPluginDataEntry {
        try RetainedPluginDataEntry.validateRecord(record)
        let now = try nowMillisecondsChecked()
        let entry = try RetainedPluginDataEntry(
            record: record,
            retainedAtMilliseconds: now
        )
        _ = try mutate(replacingCorrupt: replacingCorrupt) { working in
            working[record.pluginID] = entry
        }
        return entry
    }

    /// 注销指定插件的保留条目（幂等：不存在时仍成功）。
    public func removeEntry(
        for pluginID: PluginID,
        replacingCorrupt: Bool = false
    ) throws {
        _ = try mutate(replacingCorrupt: replacingCorrupt) { working in
            working.removeValue(forKey: pluginID)
        }
    }

    /// 整份替换：以给定条目集合整体替换保留数据（事务回滚与显式
    /// 修复入口）。输入含重复插件 ID 时拒绝；条目保留时刻原样保留，
    /// 不由本入口刷新（回滚须恢复事务前逐项一致的快照）。
    @discardableResult
    public func replaceAll(
        entries: [RetainedPluginDataEntry],
        replacingCorrupt: Bool = false
    ) throws -> [RetainedPluginDataEntry] {
        var replacement: [PluginID: RetainedPluginDataEntry] = [:]
        for entry in entries {
            try RetainedPluginDataEntry.validateRecord(entry.record)
            guard entry.retainedAtMilliseconds >= 0 else {
                throw PluginError.invalidState("保留数据保留时刻非法（负毫秒）")
            }
            let pluginID = entry.record.pluginID
            guard replacement[pluginID] == nil else {
                throw PluginError.invalidState(
                    "保留数据中 PluginID 重复：\(pluginID.rawValue)",
                    details: .object([
                        "pluginID": .string(pluginID.rawValue)
                    ])
                )
            }
            replacement[pluginID] = entry
        }
        let stored = try mutate(replacingCorrupt: replacingCorrupt) { working in
            working = replacement
        }
        return Self.sortedEntries(stored)
    }

    // MARK: - 状态与变更管线（与 T31 PluginManagementStore 同构）

    private func currentLoadState() -> LoadState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadState
    }

    private func publish(_ state: LoadState) {
        stateLock.lock()
        defer { stateLock.unlock() }
        loadState = state
    }

    private func nowMillisecondsChecked() throws -> Int64 {
        let now = clock.nowMilliseconds
        guard now >= 0 else {
            throw PluginError.invalidState("注入时钟读数非法（负毫秒）")
        }
        return now
    }

    private static func sortedEntries(
        _ entries: [PluginID: RetainedPluginDataEntry]
    ) -> [RetainedPluginDataEntry] {
        entries.keys
            .sorted { $0.rawValue < $1.rawValue }
            .compactMap { entries[$0] }
    }

    /// 确保变更基线可用（调用方须持有 mutationLock）。
    private func ensuredBaseline(
        replacingCorrupt: Bool
    ) throws -> [PluginID: RetainedPluginDataEntry] {
        switch currentLoadState() {
        case .loaded(let entries):
            return entries
        case .corrupt(let diagnostic):
            if replacingCorrupt {
                return [:]
            }
            throw diagnostic.pluginError()
        case .notLoaded:
            let data = try backend.readRetainedData()
            guard let data else {
                publish(.loaded([:]))
                return [:]
            }
            do {
                let decoded = try Self.decodeSnapshot(data)
                publish(.loaded(decoded))
                return decoded
            } catch let diagnostic as RetainedPluginDataDiagnostic {
                publish(.corrupt(diagnostic))
                if replacingCorrupt {
                    return [:]
                }
                throw diagnostic.pluginError()
            }
        }
    }

    /// 变更管线（全程持有 mutationLock 串行化，后端 IO 在状态锁外）：
    /// 先取基线、应用变换、编码并写后端，写入成功后才发布新快照。
    private func mutate(
        replacingCorrupt: Bool,
        transform: (inout [PluginID: RetainedPluginDataEntry]) throws -> Void
    ) throws -> [PluginID: RetainedPluginDataEntry] {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        var working = try ensuredBaseline(replacingCorrupt: replacingCorrupt)
        try transform(&working)
        let data = Self.encodeSnapshot(working)
        try backend.writeRetainedData(data)
        publish(.loaded(working))
        return working
    }

    // MARK: - 序列化

    private static func encodeSnapshot(
        _ entries: [PluginID: RetainedPluginDataEntry]
    ) -> Data {
        var elements: [JSONValue] = []
        for pluginID in entries.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let entry = entries[pluginID] {
                elements.append(entry.jsonRepresentation)
            }
        }
        let json: JSONValue = .object([
            "schemaVersion": .number(.int(Int64(currentSchemaVersion))),
            "entries": .array(elements)
        ])
        return Data(StrictJSON.encode(json))
    }

    private static func decodeSnapshot(
        _ data: Data
    ) throws -> [PluginID: RetainedPluginDataEntry] {
        func diagnostic(
            _ category: PluginManagementCorruptionCategory
        ) -> RetainedPluginDataDiagnostic {
            RetainedPluginDataDiagnostic(
                byteCount: data.count,
                category: category,
                expectedSchemaVersion: currentSchemaVersion
            )
        }
        let json: JSONValue
        do {
            json = try StrictJSON.parse(data)
        } catch {
            throw diagnostic(.undecodable)
        }
        guard case .object(let object) = json,
            Set(object.keys) == ["entries", "schemaVersion"] else {
            throw diagnostic(.invalidShape)
        }
        guard case .number(let schemaNumber) = object["schemaVersion"],
            let schemaVersion = schemaNumber.intValue else {
            throw diagnostic(.invalidShape)
        }
        if schemaVersion > currentSchemaVersion {
            throw diagnostic(.unsupportedSchemaVersion)
        }
        guard schemaVersion == currentSchemaVersion,
            case .array(let elements) = object["entries"] else {
            throw diagnostic(.invalidShape)
        }
        var entries: [PluginID: RetainedPluginDataEntry] = [:]
        for element in elements {
            let entry: RetainedPluginDataEntry
            do {
                entry = try RetainedPluginDataEntry.decode(json: element)
            } catch let failure as PluginManagementDecodeFailure {
                switch failure {
                case .category(let category):
                    throw diagnostic(category)
                }
            }
            let pluginID = entry.record.pluginID
            guard entries[pluginID] == nil else {
                throw diagnostic(.duplicatePluginID)
            }
            entries[pluginID] = entry
        }
        return entries
    }
}
