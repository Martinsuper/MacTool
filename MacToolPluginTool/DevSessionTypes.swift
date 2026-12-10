//
// DevSessionTypes.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T37 开发调试会话公共类型：日志存储（有界环形、写入脱敏）、活跃记录、
// 结构化错误、重载结果与进程/原生重建缝隙的失败类型。
// 全部类型可由测试直接驱动；日志条目写入前经 PlatformServices 的
// DiagnosticsRedactor 脱敏，秘密形态不留存。

import Foundation
import PlatformServices

// MARK: - 时钟注入

/// 时间戳供应闭包（毫秒）：会话与日志共用，测试注入确定性假时钟。
public typealias DevTimestampProvider = @Sendable () -> Int64

// MARK: - 日志面板数据

/// 日志来源类别。
public enum DevLogSource: String, Sendable, CaseIterable {
    /// 外部插件进程 stderr 行。
    case process
    /// 清单校验错误。
    case validation
    /// 启停与代次切换（生命周期）。
    case lifecycle
    /// 变更重载决策。
    case reload
    /// 原生重建（宿主构建）。
    case native
}

/// 单条日志：序号、注入时钟时间戳、来源类别与已脱敏消息。
public struct DevLogEntry: Sendable, Equatable {
    /// 单调递增序号（从 1 起，覆盖后不复用）。
    public let sequence: Int64
    /// 注入时钟毫秒时间戳。
    public let timestampMilliseconds: Int64
    /// 来源类别。
    public let source: DevLogSource
    /// 已脱敏消息（DiagnosticsRedactor 处理后留存）。
    public let message: String

    public init(sequence: Int64, timestampMilliseconds: Int64, source: DevLogSource, message: String) {
        self.sequence = sequence
        self.timestampMilliseconds = timestampMilliseconds
        self.source = source
        self.message = message
    }
}

/// 有界环形日志存储：容量可注入、覆盖最旧、确定性顺序查询。
/// 消息写入时经 DiagnosticsRedactor 脱敏（秘密形态不留存）。
public final class DevLogStore: @unchecked Sendable {
    /// 默认容量。
    public static let defaultCapacity = 200

    /// 容量（至少 1）。
    public let capacity: Int

    private let timestampProvider: DevTimestampProvider
    private let lock = NSLock()
    private var ring: [DevLogEntry?]
    private var head = 0
    private var storedCount = 0
    private var nextSequence: Int64 = 1

    public init(
        capacity: Int = DevLogStore.defaultCapacity,
        timestampProvider: @escaping DevTimestampProvider = DevLogStore.systemTimestampProvider
    ) {
        self.capacity = max(1, capacity)
        self.timestampProvider = timestampProvider
        self.ring = Array(repeating: nil, count: max(1, capacity))
    }

    /// 系统时钟供应（生产默认；测试注入假时钟）。
    public static func systemTimestampProvider() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// 当前注入时钟读数（毫秒）。
    public func nowMilliseconds() -> Int64 {
        timestampProvider()
    }

    /// 留存条目数（不超过容量）。
    public var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCount
    }

    /// 写入一条日志：先脱敏再留存；环形覆盖最旧条目。
    public func append(source: DevLogSource, message: String) {
        let entry = DevLogEntry(
            sequence: 0,
            timestampMilliseconds: timestampProvider(),
            source: source,
            message: DiagnosticsRedactor.redact(message)
        )
        lock.lock()
        let sequenced = DevLogEntry(
            sequence: nextSequence,
            timestampMilliseconds: entry.timestampMilliseconds,
            source: entry.source,
            message: entry.message
        )
        nextSequence += 1
        if storedCount < capacity {
            ring[(head + storedCount) % capacity] = sequenced
            storedCount += 1
        } else {
            ring[head] = sequenced
            head = (head + 1) % capacity
        }
        lock.unlock()
    }

    /// 确定性顺序查询：由最旧到最新。
    public func entries() -> [DevLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return (0..<storedCount).compactMap { offset in
            ring[(head + offset) % capacity]
        }
    }
}

// MARK: - 活跃记录与快照

/// 当前活跃实例记录（PID 注册表可观测面）。
public struct DevActiveRecord: Sendable, Equatable {
    /// 插件 ID（清单声明）。
    public let pluginID: String
    /// 插件版本（清单声明）。
    public let version: String
    /// 执行方式名（inProcess/process/declarative）。
    public let executionMode: String
    /// 进程 PID（inProcess/declarative 为 nil）。
    public let processIdentifier: Int32?
    /// 运行代次（从 1 起；原生型即宿主代次）。
    public let generation: Int
    /// 启动时刻（注入时钟毫秒）。
    public let startedAtMilliseconds: Int64

    public init(
        pluginID: String,
        version: String,
        executionMode: String,
        processIdentifier: Int32?,
        generation: Int,
        startedAtMilliseconds: Int64
    ) {
        self.pluginID = pluginID
        self.version = version
        self.executionMode = executionMode
        self.processIdentifier = processIdentifier
        self.generation = generation
        self.startedAtMilliseconds = startedAtMilliseconds
    }
}

/// 会话诊断快照：活跃记录、历史代次切换计数与日志规模。
public struct DevSessionSnapshot: Sendable, Equatable {
    /// 当前活跃记录（无活跃实例时为 nil）。
    public let activeRecord: DevActiveRecord?
    /// 历史代次切换次数（重载成功递增，不含首次启动）。
    public let generationSwitchCount: Int
    /// 当前留存日志条目数。
    public let logEntryCount: Int

    public init(activeRecord: DevActiveRecord?, generationSwitchCount: Int, logEntryCount: Int) {
        self.activeRecord = activeRecord
        self.generationSwitchCount = generationSwitchCount
        self.logEntryCount = logEntryCount
    }
}

// MARK: - 结构化错误

/// 进程启动缝隙失败（类别 + 不含绝对路径的诊断）。
public enum DevProcessLaunchError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 入口可执行文件不存在或不是普通文件。
    case entrypointMissing
    /// 启动失败（载荷为固定类别文案，不回显底层错误正文）。
    case launchFailed(String)

    /// 机器可判定类别名。
    public var category: String {
        switch self {
        case .entrypointMissing: return "entrypointMissing"
        case .launchFailed: return "launchFailed"
        }
    }

    public var description: String {
        switch self {
        case .entrypointMissing:
            return "[entrypointMissing] 执行入口不存在或不是普通文件"
        case .launchFailed(let detail):
            return "[launchFailed] \(detail)"
        }
    }
}

/// 原生重建缝隙失败（类别 + 诊断）。
public enum DevNativeRebuildError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 未配置原生重建器（诚实拒绝，绝不冒充重建成功）。
    case unconfigured
    /// 重建失败（载荷为诊断文案，写入日志前经脱敏）。
    case failed(String)

    /// 机器可判定类别名。
    public var category: String {
        switch self {
        case .unconfigured: return "unconfigured"
        case .failed: return "failed"
        }
    }

    public var description: String {
        switch self {
        case .unconfigured:
            return "[unconfigured] 未配置原生重建器"
        case .failed(let detail):
            return "[failed] \(detail)"
        }
    }
}

/// 开发会话错误：类别 + 已净化诊断，绝不携带包目录绝对路径。
public enum DevSessionError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 已有活跃实例，重复启动拒绝（杜绝重复实例）。
    case alreadyActive
    /// 清单校验失败（category 为 T36 PackageToolError 类别，detail 为其已净化描述）。
    case validationFailed(category: String, detail: String)
    /// 进程启动失败（category 为启动缝隙类别）。
    case processStartFailed(category: String, detail: String)
    /// 原生重建失败（category 为重建缝隙类别）。
    case nativeRebuildFailed(category: String, detail: String)

    /// 机器可判定类别名。
    public var category: String {
        switch self {
        case .alreadyActive: return "alreadyActive"
        case .validationFailed: return "validationFailed"
        case .processStartFailed: return "processStartFailed"
        case .nativeRebuildFailed: return "nativeRebuildFailed"
        }
    }

    public var description: String {
        switch self {
        case .alreadyActive:
            return "[alreadyActive] 已有活跃实例，拒绝重复启动"
        case .validationFailed(_, let detail):
            return "[validationFailed] 清单校验失败：\(detail)"
        case .processStartFailed(let category, let detail):
            return "[processStartFailed] 进程启动失败 [\(category)]：\(detail)"
        case .nativeRebuildFailed(let category, let detail):
            return "[nativeRebuildFailed] 原生重建失败 [\(category)]：\(detail)"
        }
    }
}

// MARK: - 重载结果

/// 变更重载结果（触发方与测试可观测的确定性结论）。
public enum DevReloadOutcome: Equatable, Sendable {
    /// 重载成功（新代次活跃记录）。
    case reloaded(record: DevActiveRecord)
    /// 清单非法：保留旧代次继续运行，错误已入日志。
    case keptPreviousInvalidManifest(category: String)
    /// 原生重建失败：保留旧代次继续运行，错误已入日志。
    case keptPreviousNativeRebuildFailure(detail: String)
    /// 进程启动失败：旧进程已停，无半截活跃实例，错误已入日志。
    case processStartFailed(detail: String)
    /// 无活跃会话（如已 stop 后触发），未做任何启停。
    case noActiveSession
}
