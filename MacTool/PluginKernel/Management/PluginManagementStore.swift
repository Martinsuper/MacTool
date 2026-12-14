//
// PluginManagementStore.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 插件管理数据存储（T31，docs/plugin-implementation-tasks.md T31、
// docs/plugin-architecture.md 第 8、10 节）：
// - 持久化「安装目录、活动版本、启用意图、授权、配置与 schema 元数据」，
//   重启保留用户意图；只保存可序列化意图，绝不持久化运行句柄；
// - 序列化形态为带模式版本的单对象（StrictJSON 编码，记录按插件 ID
//   确定性排序）；无数据时加载为空集合；
// - 损坏不静默覆盖：字节不可解码、形态非法、模式版本过高或插件 ID
//   重复时加载抛结构化诊断（仅字节数/类别/期望模式版本），存储进入
//   损坏状态，其后的普通保存同样拒绝且原字节不变；仅显式
//   replacingCorrupt: true 的保存可覆盖损坏数据；
// - 线程安全：状态由 stateLock 保护，变更由 mutationLock 串行化；
//   后端读写在状态锁外执行，写入成功后才发布新快照，失败时
//   内存快照（与损坏状态）保持不变。
//

import Darwin
import Foundation
import PluginSDK

/// 插件管理数据存储：构造时注入后端与 `OperationClock`
/// （目录形态便捷构造与 T13 同序：目录在前、时钟在后，由宿主装配）。
public final class PluginManagementStore: @unchecked Sendable {
    /// 当前支持的序列化模式版本。
    public static let currentSchemaVersion = ManagedPluginRecord.currentSchemaVersion

    private let backend: any PluginManagementBackend
    private let clock: any OperationClock

    /// 状态锁：仅保护短时的内存状态读写，后端 IO 永不在此锁内执行。
    private let stateLock = NSLock()
    /// 变更锁：串行化加载与写入（持有期间不持有状态锁执行 IO），
    /// 避免并发变更以同一基线互相覆盖（丢失更新）。
    private let mutationLock = NSLock()
    /// 跨进程文件锁 URL（仅目录构造时设置）：与 CLI 安装工具共用同一把
    /// 文件锁串行化 plugin-management.json 的读改写临界区（M9）。
    private var fileLockURL: URL?

    /// 加载状态：未加载 / 已加载快照 / 已损坏（携带诊断）。
    private enum LoadState {
        case notLoaded
        case loaded([PluginID: ManagedPluginRecord])
        case corrupt(PluginManagementCorruptionDiagnostic)
    }

    private var loadState: LoadState = .notLoaded

    /// 以后端与时钟构造（宿主装配入口）。
    public init(backend: any PluginManagementBackend, clock: any OperationClock) {
        self.backend = backend
        self.clock = clock
    }

    /// 以文件目录与时钟构造（与 T13 的目录注入同序，由宿主装配）。
    public convenience init(directory: URL, clock: any OperationClock) {
        self.init(
            backend: FilePluginManagementBackend(directory: directory),
            clock: clock
        )
        fileLockURL = directory.appendingPathComponent("plugin-management.lock")
    }

    /// 当前损坏诊断；非损坏状态（未加载/已加载）返回 nil。
    public var corruptionDiagnostic: PluginManagementCorruptionDiagnostic? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if case .corrupt(let diagnostic) = loadState {
            return diagnostic
        }
        return nil
    }

    // MARK: - 加载与查询

    /// 从后端重新加载整份管理数据并发布为当前快照：
    /// 无数据时为空集合；损坏时进入损坏状态并抛结构化诊断；
    /// 后端读失败原样透传且当前快照/状态不变。
    @discardableResult
    public func load() throws -> [ManagedPluginRecord] {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let data = try backend.readManagementData()
        guard let data else {
            publish(.loaded([:]))
            return []
        }
        do {
            let decoded = try Self.decodeSnapshot(data)
            publish(.loaded(decoded))
            return Self.sortedRecords(decoded)
        } catch let diagnostic as PluginManagementCorruptionDiagnostic {
            publish(.corrupt(diagnostic))
            throw diagnostic.pluginError()
        }
    }

    /// 全部管理记录（按插件 ID 排序）；未加载时先从后端加载，
    /// 已损坏时抛存储的同一诊断错误。
    public func allRecords() throws -> [ManagedPluginRecord] {
        switch currentLoadState() {
        case .loaded(let records):
            return Self.sortedRecords(records)
        case .corrupt(let diagnostic):
            throw diagnostic.pluginError()
        case .notLoaded:
            return try load()
        }
    }

    /// 按插件 ID 查询单条记录；不存在返回 nil（语义同 `allRecords`）。
    public func record(for pluginID: PluginID) throws -> ManagedPluginRecord? {
        switch currentLoadState() {
        case .loaded(let records):
            return records[pluginID]
        case .corrupt(let diagnostic):
            throw diagnostic.pluginError()
        case .notLoaded:
            return try load().first { $0.pluginID == pluginID }
        }
    }

    // MARK: - 变更入口

    /// 整份保存：以给定记录集合整体替换持久化数据（记录按插件 ID
    /// 排序落盘）。输入含重复插件 ID 时拒绝（结构化错误）。
    /// 存储已损坏时普通保存拒绝且原字节不变；仅
    /// `replacingCorrupt: true` 可覆盖损坏数据。
    @discardableResult
    public func save(
        records: [ManagedPluginRecord],
        replacingCorrupt: Bool = false
    ) throws -> [ManagedPluginRecord] {
        var replacement: [PluginID: ManagedPluginRecord] = [:]
        for record in records {
            try Self.validateRecord(record)
            guard replacement[record.pluginID] == nil else {
                throw PluginError.invalidState(
                    "插件管理记录中 PluginID 重复：\(record.pluginID.rawValue)",
                    details: .object([
                        "pluginID": .string(record.pluginID.rawValue)
                    ])
                )
            }
            replacement[record.pluginID] = record
        }
        let stored = try mutate(replacingCorrupt: replacingCorrupt) { working in
            working = replacement
        }
        return Self.sortedRecords(stored)
    }

    /// 记录级 upsert：按插件 ID 插入或整条替换；存储的记录时间戳
    /// 刷新为注入时钟当前读数，返回存储后的记录。
    @discardableResult
    public func upsert(
        _ record: ManagedPluginRecord,
        replacingCorrupt: Bool = false
    ) throws -> ManagedPluginRecord {
        try Self.validateRecord(record)
        let stamped = record.withUpdatedAtMilliseconds(try nowMillisecondsChecked())
        _ = try mutate(replacingCorrupt: replacingCorrupt) { working in
            working[record.pluginID] = stamped
        }
        return stamped
    }

    /// 记录级变更：切换启用意图并刷新时间戳；记录不存在时拒绝。
    @discardableResult
    public func setEnabledIntent(
        _ enabledIntent: Bool,
        for pluginID: PluginID,
        replacingCorrupt: Bool = false
    ) throws -> ManagedPluginRecord {
        let now = try nowMillisecondsChecked()
        let stored = try mutate(replacingCorrupt: replacingCorrupt) { working in
            guard let existing = working[pluginID] else {
                throw Self.missingRecordError(pluginID: pluginID)
            }
            working[pluginID] = existing
                .withEnabledIntent(enabledIntent)
                .withUpdatedAtMilliseconds(now)
        }
        guard let updated = stored[pluginID] else {
            throw Self.missingRecordError(pluginID: pluginID)
        }
        return updated
    }

    /// 记录级变更：切换活动版本并刷新时间戳；记录不存在时拒绝。
    @discardableResult
    public func setActiveVersion(
        _ activeVersion: SemanticVersion,
        for pluginID: PluginID,
        replacingCorrupt: Bool = false
    ) throws -> ManagedPluginRecord {
        let now = try nowMillisecondsChecked()
        let stored = try mutate(replacingCorrupt: replacingCorrupt) { working in
            guard let existing = working[pluginID] else {
                throw Self.missingRecordError(pluginID: pluginID)
            }
            working[pluginID] = existing
                .withActiveVersion(activeVersion)
                .withUpdatedAtMilliseconds(now)
        }
        guard let updated = stored[pluginID] else {
            throw Self.missingRecordError(pluginID: pluginID)
        }
        return updated
    }

    // MARK: - 状态与变更管线（mutate 自行串行化；ensuredBaseline 须在持有变更锁时调用）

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

    /// 读取注入时钟并校验非负（负读数视为时钟实现非法）。
    private func nowMillisecondsChecked() throws -> Int64 {
        let now = clock.nowMilliseconds
        guard now >= 0 else {
            throw PluginError.invalidState("注入时钟读数非法（负毫秒）")
        }
        return now
    }

    /// 记录校验（公开构造已校验，此处为整份保存/upsert 的二道防线）。
    private static func validateRecord(_ record: ManagedPluginRecord) throws {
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

    private static func missingRecordError(pluginID: PluginID) -> PluginError {
        PluginError.invalidState(
            "未找到插件管理记录：\(pluginID.rawValue)",
            details: .object(["pluginID": .string(pluginID.rawValue)])
        )
    }

    private static func sortedRecords(
        _ records: [PluginID: ManagedPluginRecord]
    ) -> [ManagedPluginRecord] {
        records.keys
            .sorted { $0.rawValue < $1.rawValue }
            .compactMap { records[$0] }
    }

    /// 确保变更基线可用（调用方须持有 mutationLock）：
    /// 已加载返回快照；已损坏时普通变更拒绝、显式替换以空基线继续；
    /// 未加载时从后端读取（读失败透传、状态不变；解码失败进入
    /// 损坏状态并抛诊断，显式替换时以空基线继续、待写入成功后发布）。
    private func ensuredBaseline(
        replacingCorrupt: Bool
    ) throws -> [PluginID: ManagedPluginRecord] {
        switch currentLoadState() {
        case .loaded(let records):
            return records
        case .corrupt(let diagnostic):
            if replacingCorrupt {
                return [:]
            }
            throw diagnostic.pluginError()
        case .notLoaded:
            let data = try backend.readManagementData()
            guard let data else {
                publish(.loaded([:]))
                return [:]
            }
            do {
                let decoded = try Self.decodeSnapshot(data)
                publish(.loaded(decoded))
                return decoded
            } catch let diagnostic as PluginManagementCorruptionDiagnostic {
                publish(.corrupt(diagnostic))
                if replacingCorrupt {
                    return [:]
                }
                throw diagnostic.pluginError()
            }
        }
    }

    /// 变更管线（全程持有 mutationLock 串行化，后端 IO 在状态锁外）：
    /// 先取基线、应用变换、编码并写后端，写入成功后才发布新快照；
    /// 任一步失败均不改变内存快照（损坏状态亦保持不变），
    /// 后端错误原样透传。
    private func mutate(
        replacingCorrupt: Bool,
        transform: (inout [PluginID: ManagedPluginRecord]) throws -> Void
    ) throws -> [PluginID: ManagedPluginRecord] {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        // 跨进程文件锁覆盖基线读取→变换→落盘的完整临界区（M9）：宿主与
        // PluginTool 两个写入进程由此串行，后写者不会以旧基线整表覆盖先写者。
        let fileLockFD = Self.acquireFileLock(at: fileLockURL)
        defer {
            if let fileLockFD {
                Darwin.lockf(fileLockFD, F_ULOCK, 0)
                Darwin.close(fileLockFD)
            }
        }
        var working = try ensuredBaseline(replacingCorrupt: replacingCorrupt)
        try transform(&working)
        let data = Self.encodeSnapshot(working)
        try backend.writeManagementData(data)
        publish(.loaded(working))
        return working
    }

    /// 取得跨进程文件锁（无锁 URL 时返回 nil 跳过；打开/加锁失败同样跳过，
    /// 退回进程内锁语义）。
    private static func acquireFileLock(at url: URL?) -> Int32? {
        guard let url else { return nil }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        if Darwin.lockf(fd, F_LOCK, 0) != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    // MARK: - 序列化

    /// 编码整份快照为带模式版本的单对象字节（记录按插件 ID 排序）。
    private static func encodeSnapshot(
        _ records: [PluginID: ManagedPluginRecord]
    ) -> Data {
        var elements: [JSONValue] = []
        for pluginID in records.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let record = records[pluginID] {
                elements.append(record.jsonRepresentation)
            }
        }
        let json: JSONValue = .object([
            "schemaVersion": .number(.int(Int64(currentSchemaVersion))),
            "records": .array(elements)
        ])
        return Data(StrictJSON.encode(json))
    }

    /// 解码整份快照字节；失败统一抛携带字节数/类别/期望模式版本的
    /// 损坏诊断（不回显内容）。
    private static func decodeSnapshot(
        _ data: Data
    ) throws -> [PluginID: ManagedPluginRecord] {
        func diagnostic(
            _ category: PluginManagementCorruptionCategory
        ) -> PluginManagementCorruptionDiagnostic {
            PluginManagementCorruptionDiagnostic(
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
            Set(object.keys) == ["records", "schemaVersion"] else {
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
            case .array(let elements) = object["records"] else {
            throw diagnostic(.invalidShape)
        }
        var records: [PluginID: ManagedPluginRecord] = [:]
        for element in elements {
            let record: ManagedPluginRecord
            do {
                record = try ManagedPluginRecord.decode(json: element)
            } catch let failure as PluginManagementDecodeFailure {
                switch failure {
                case .category(let category):
                    throw diagnostic(category)
                }
            }
            guard records[record.pluginID] == nil else {
                throw diagnostic(.duplicatePluginID)
            }
            records[record.pluginID] = record
        }
        return records
    }
}
