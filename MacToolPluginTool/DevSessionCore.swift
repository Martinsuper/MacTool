//
// DevSessionCore.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T37 开发会话核心（全部可由测试经假缝隙直接驱动）：
// - 缝隙协议：进程控制器（按包目录启停、回传 PID 与日志行）、目录监听
//   （手动假实现供测试）、原生重建器（重建宿主/原生插件）；
// - 生命周期：start 先以 T36 validate 口径校验清单，非法拒绝启动；
//   process 型经控制器启动，inProcess 型经重建器构建后记录宿主代次，
//   declarative 型无进程仅记录代次；重复 start 结构化拒绝，杜绝重复
//   实例；stop 幂等：停进程（如有）、停监听、清活跃记录；
// - 变更重载：先重新校验清单，非法时保留旧代次运行并记录错误（不停旧
//   进程）；校验通过后外部进程型必须先停旧 PID 再启动新进程并递增代次，
//   启动失败不残留半截活跃实例；原生型先重建、成功才递增宿主代次。
// 进程日志行、校验错误、启停与代次切换均入有界日志存储（写入脱敏）。

import Foundation
import PluginSDK

// MARK: - 缝隙协议

/// 进程控制器：按包目录启动插件进程并回传 PID，按 PID 停止与查询存活。
/// 生产实现用 Foundation Process 无 shell 直启 manifest 声明的入口
/// 可执行文件，stderr 行注入日志存储（见 DevSessionProduction）。
public protocol DevProcessControlling: AnyObject, Sendable {
    /// 在包目录下直启入口可执行文件；成功返回 PID，并经回调回传 stderr 行。
    func launch(
        executableURL: URL,
        workingDirectory: URL,
        onLogLine: @escaping @Sendable (String) -> Void
    ) throws -> Int32

    /// 按 PID 停止进程（不存在或已退出时无副作用）。
    func stop(processIdentifier: Int32)

    /// 按 PID 查询存活。
    func isRunning(processIdentifier: Int32) -> Bool
}

/// 目录监听：变更事件为包根相对路径集合。
/// 测试用手动假实现同步触发；生产用 DispatchSource 文件系统事件。
public protocol DevDirectoryWatching: AnyObject, Sendable {
    /// 是否处于监听中。
    var isRunning: Bool { get }
    /// 开始监听；变更到达时以相对路径集合回调（可重复调用，无重复注册）。
    func start(onChange: @escaping @Sendable (Set<String>) -> Void)
    /// 停止监听（幂等）。
    func stop()
}

/// 原生重建器：重建宿主/原生插件；失败经结构化错误拒绝（不冒充成功）。
public protocol DevNativeRebuilding: AnyObject, Sendable {
    /// 重建包目录对应的原生插件（宿主代次由会话在成功后递增）。
    func rebuild(packageDirectory: URL, pluginID: String) throws
}

// MARK: - 会话核心

/// 开发调试会话：清单校验、进程/原生/声明式分流启停、变更监听重载、
/// PID 注册表与日志面板数据的单一持有者。全部状态由内部锁保护；
/// 监听回调与手动触发共用同一条重载路径，行为确定性一致。
public final class DevSession: @unchecked Sendable {
    /// 包目录（清单与入口所在根目录）。
    public let packageDirectory: URL
    /// 日志存储（容量与时钟可注入）。
    public let logStore: DevLogStore

    private let tool: PackageTool
    private let controller: any DevProcessControlling
    private let watcher: any DevDirectoryWatching
    private let rebuilder: any DevNativeRebuilding

    private let lock = NSLock()
    private var active: DevActiveRecord?
    private var currentGeneration = 0
    private var switches = 0

    /// 公开构造：三缝隙与日志存储全部注入；工具复用 T36 同一校验口径。
    public init(
        packageDirectory: URL,
        tool: PackageTool = PackageTool(),
        controller: any DevProcessControlling,
        watcher: any DevDirectoryWatching,
        rebuilder: any DevNativeRebuilding,
        logStore: DevLogStore = DevLogStore()
    ) {
        self.packageDirectory = packageDirectory.standardizedFileURL
        self.tool = tool
        self.controller = controller
        self.watcher = watcher
        self.rebuilder = rebuilder
        self.logStore = logStore
    }

    // MARK: 可观测面

    /// 当前活跃记录（插件 ID、PID（可空）、代次、启动时间戳）。
    public var activeRecord: DevActiveRecord? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// 是否有活跃实例。
    public var isActive: Bool {
        activeRecord != nil
    }

    /// 历史代次切换计数（重载成功递增；首次启动与 stop 不计数，跨停启保留）。
    public var generationSwitchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return switches
    }

    /// 诊断快照（活跃记录 + 切换计数 + 日志规模）。
    public func snapshot() -> DevSessionSnapshot {
        lock.lock()
        let record = active
        let count = switches
        lock.unlock()
        return DevSessionSnapshot(
            activeRecord: record,
            generationSwitchCount: count,
            logEntryCount: logStore.entryCount
        )
    }

    // MARK: 生命周期

    /// 启动会话：先以 T36 validate 口径校验清单（失败拒绝启动、错误入日志），
    /// 再按执行形态分流：process 经控制器启动、inProcess 经重建器构建、
    /// declarative 仅记录代次。已有活跃实例时结构化拒绝，绝不产生重复实例；
    /// 启动失败不残留半截活跃实例（监听不启动）。
    @discardableResult
    public func start() throws -> DevActiveRecord {
        lock.lock()
        defer { lock.unlock() }
        if let existing = active {
            appendLog(.lifecycle, "start rejected: alreadyActive plugin=\(existing.pluginID) generation=\(existing.generation)")
            throw DevSessionError.alreadyActive
        }
        let validated = try validateManifestLocked()
        let record: DevActiveRecord
        switch validated.executionMode {
        case PluginExecutionMode.process.rawValue:
            record = try launchProcessLocked(validated: validated, generation: 1)
        case PluginExecutionMode.inProcess.rawValue:
            try rebuildNativeLocked(pluginID: validated.pluginID)
            record = makeRecord(validated: validated, processIdentifier: nil, generation: 1)
        default:
            record = makeRecord(validated: validated, processIdentifier: nil, generation: 1)
        }
        currentGeneration = 1
        active = record
        watcher.start { [weak self] changedPaths in
            _ = self?.handleDirectoryChange(changedPaths)
        }
        appendLog(.lifecycle, startedMessage(record: record, prefix: "started"))
        return record
    }

    /// 停止会话（幂等）：停进程（如有）、停监听、清活跃记录。
    /// 无活跃实例时直接返回，不重复调用控制器/监听的停止面。
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard let record = active else { return }
        if let pid = record.processIdentifier {
            controller.stop(processIdentifier: pid)
        }
        watcher.stop()
        active = nil
        currentGeneration = 0
        appendLog(.lifecycle, "stopped plugin=\(record.pluginID) generation=\(record.generation) pid=\(describePid(record.processIdentifier))")
    }

    // MARK: 变更重载

    /// 手动触发一次重载（与监听事件共用同一路径；空集合表示无明细的变更）。
    @discardableResult
    public func reload() -> DevReloadOutcome {
        handleDirectoryChange([])
    }

    /// 变更到达时的重载决策（监听回调与测试手动触发的单一入口）：
    /// 先重新校验清单——非法时保留旧代次运行并记录结构化错误日志（不停止
    /// 旧进程、不停监听）；校验通过后 process 型必须先停旧 PID 再启动新
    /// 进程并递增代次（次序确定，控制器调用可由测试记录断言），启动失败
    /// 记录错误且不残留半截活跃实例；原生型先重建、成功才递增宿主代次，
    /// 重建失败保留旧代次；声明式仅递增代次。
    @discardableResult
    public func handleDirectoryChange(_ changedPaths: Set<String>) -> DevReloadOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard let current = active else {
            appendLog(.reload, "reload ignored: noActiveSession changed=\(changedPaths.sorted().joined(separator: ","))")
            return .noActiveSession
        }
        let validated: PackageToolValidateResult
        do {
            validated = try validateManifestLocked()
        } catch let error as DevSessionError {
            // 校验失败已由 validateManifestLocked 入日志；旧代次原样保留。
            if case .validationFailed(let category, _) = error {
                return .keptPreviousInvalidManifest(category: category)
            }
            return .keptPreviousInvalidManifest(category: error.category)
        } catch {
            return .keptPreviousInvalidManifest(category: "unknown")
        }
        let nextGeneration = current.generation + 1
        switch validated.executionMode {
        case PluginExecutionMode.process.rawValue:
            return reloadProcessLocked(validated: validated, current: current, nextGeneration: nextGeneration)
        case PluginExecutionMode.inProcess.rawValue:
            do {
                try rebuildNativeLocked(pluginID: validated.pluginID)
            } catch let error as DevSessionError {
                return .keptPreviousNativeRebuildFailure(detail: error.description)
            } catch {
                return .keptPreviousNativeRebuildFailure(detail: "[nativeRebuildFailed] 原生重建失败")
            }
            return finishReloadLocked(
                validated: validated, current: current, nextGeneration: nextGeneration
            )
        default:
            return finishReloadLocked(
                validated: validated, current: current, nextGeneration: nextGeneration
            )
        }
    }

    // MARK: 内部实现（调用方持有锁）

    private func reloadProcessLocked(
        validated: PackageToolValidateResult,
        current: DevActiveRecord,
        nextGeneration: Int
    ) -> DevReloadOutcome {
        // 入口选择失败时保留旧进程运行（校验已过，此分支为纵深防御）。
        guard selectedEntrypoint(of: validated) != nil else {
            appendLog(.process, "process reload rejected: entrypointMissing plugin=\(validated.pluginID)")
            return .processStartFailed(detail: "[entrypointMissing] 执行入口不存在或不是普通文件")
        }
        // 必须先停止旧 PID 再启动新进程（次序由控制器调用记录可断言）。
        if let oldPid = current.processIdentifier {
            controller.stop(processIdentifier: oldPid)
            appendLog(.lifecycle, "stopped previous plugin=\(current.pluginID) generation=\(current.generation) pid=\(oldPid)")
        }
        let record: DevActiveRecord
        do {
            record = try launchProcessLocked(validated: validated, generation: nextGeneration)
        } catch let error as DevSessionError {
            // 启动失败：不残留半截活跃实例；监听一并停止，杜绝后续误触发。
            active = nil
            currentGeneration = 0
            watcher.stop()
            return .processStartFailed(detail: error.description)
        } catch {
            active = nil
            currentGeneration = 0
            watcher.stop()
            return .processStartFailed(detail: "[processStartFailed] 进程启动失败")
        }
        return adoptReloadedLocked(record: record, previous: current)
    }

    private func finishReloadLocked(
        validated: PackageToolValidateResult,
        current: DevActiveRecord,
        nextGeneration: Int
    ) -> DevReloadOutcome {
        // 模式由 process 变为非 process 时，先停旧进程再切换记录（单实例）。
        if let oldPid = current.processIdentifier {
            controller.stop(processIdentifier: oldPid)
            appendLog(.lifecycle, "stopped previous plugin=\(current.pluginID) generation=\(current.generation) pid=\(oldPid)")
        }
        let record = makeRecord(validated: validated, processIdentifier: nil, generation: nextGeneration)
        return adoptReloadedLocked(record: record, previous: current)
    }

    private func adoptReloadedLocked(record: DevActiveRecord, previous: DevActiveRecord) -> DevReloadOutcome {
        currentGeneration = record.generation
        active = record
        switches += 1
        appendLog(.reload, "reloaded plugin=\(record.pluginID) from generation=\(previous.generation) to generation=\(record.generation) pid=\(describePid(record.processIdentifier)) mode=\(record.executionMode)")
        appendLog(.lifecycle, startedMessage(record: record, prefix: "started"))
        return .reloaded(record: record)
    }

    /// 以 T36 同一口径校验清单：失败先入结构化错误日志，再映射为
    /// DevSessionError 抛出（start 路径据此拒绝启动，reload 路径据此保留旧代次）。
    private func validateManifestLocked() throws -> PackageToolValidateResult {
        do {
            return try tool.validatePackage(at: packageDirectory)
        } catch let error as PackageToolError {
            appendLog(.validation, "validation failed [\(error.category)] \(error.description)")
            throw DevSessionError.validationFailed(category: error.category, detail: error.description)
        } catch {
            appendLog(.validation, "validation failed [unknown] 清单校验失败")
            throw DevSessionError.validationFailed(category: "unknown", detail: "清单校验失败")
        }
    }

    private func launchProcessLocked(
        validated: PackageToolValidateResult,
        generation: Int
    ) throws -> DevActiveRecord {
        guard let relativePath = selectedEntrypoint(of: validated) else {
            appendLog(.process, "process start failed [entrypointMissing] plugin=\(validated.pluginID)")
            throw DevSessionError.processStartFailed(
                category: DevProcessLaunchError.entrypointMissing.category,
                detail: DevProcessLaunchError.entrypointMissing.description
            )
        }
        let executableURL = PackageTool.url(packageDirectory, relativePath: relativePath)
        let logStore = self.logStore
        let pid: Int32
        do {
            pid = try controller.launch(
                executableURL: executableURL,
                workingDirectory: packageDirectory,
                onLogLine: { line in
                    logStore.append(source: .process, message: line)
                }
            )
        } catch let error as DevProcessLaunchError {
            appendLog(.process, "process start failed [\(error.category)] \(error.description) plugin=\(validated.pluginID)")
            throw DevSessionError.processStartFailed(category: error.category, detail: error.description)
        } catch {
            appendLog(.process, "process start failed [launchFailed] plugin=\(validated.pluginID)")
            throw DevSessionError.processStartFailed(
                category: DevProcessLaunchError.launchFailed("进程启动失败").category,
                detail: "进程启动失败"
            )
        }
        return makeRecord(validated: validated, processIdentifier: pid, generation: generation)
    }

    private func rebuildNativeLocked(pluginID: String) throws {
        do {
            try rebuilder.rebuild(packageDirectory: packageDirectory, pluginID: pluginID)
        } catch let error as DevNativeRebuildError {
            appendLog(.native, "native rebuild failed [\(error.category)] \(error.description) plugin=\(pluginID)")
            throw DevSessionError.nativeRebuildFailed(category: error.category, detail: error.description)
        } catch {
            appendLog(.native, "native rebuild failed [failed] plugin=\(pluginID)")
            throw DevSessionError.nativeRebuildFailed(category: "failed", detail: "原生重建失败")
        }
    }

    private func makeRecord(
        validated: PackageToolValidateResult,
        processIdentifier: Int32?,
        generation: Int
    ) -> DevActiveRecord {
        DevActiveRecord(
            pluginID: validated.pluginID,
            version: validated.version,
            executionMode: validated.executionMode,
            processIdentifier: processIdentifier,
            generation: generation,
            startedAtMilliseconds: logStore.nowMilliseconds()
        )
    }

    /// 入口选择：优先含宿主架构标识的路径，否则取排序后第一项（确定性）。
    private func selectedEntrypoint(of validated: PackageToolValidateResult) -> String? {
        let paths = validated.entrypointPaths.sorted()
        if let preferred = paths.first(where: { $0.contains(tool.hostArchitecture) }) {
            return preferred
        }
        return paths.first
    }

    private func appendLog(_ source: DevLogSource, _ message: String) {
        logStore.append(source: source, message: message)
    }

    private func startedMessage(record: DevActiveRecord, prefix: String) -> String {
        "\(prefix) plugin=\(record.pluginID)@\(record.version) mode=\(record.executionMode) generation=\(record.generation) pid=\(describePid(record.processIdentifier))"
    }

    private func describePid(_ pid: Int32?) -> String {
        pid.map(String.init) ?? "-"
    }
}
