//
// PluginPlatformHost+SingleActivation.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 宿主单插件激活与命令入口（T40 增量，docs/plugin-implementation-tasks.md T40）：
// - activatePlugin：单插件按需激活（宿主关闭拒绝、已激活幂等、激活失败
//   结构化透传且不影响其余插件状态）；
// - invokeCommand：按命令 ID 定位归属插件，未激活先休眠激活再经激活
//   缝隙执行命令；
// - 尾部静态辅助：结构化错误归一/类别、执行方式标识、消费方与环成员
//   提取、跳过排序、期限计算与重复关闭标记（宿主组装共用，模块内可见）。
// 自 PluginPlatformHost.swift 拆出（原 T40 增量命令入口区段与尾部辅助区段）。
//

import Foundation
import PluginSDK

extension PluginPlatformHost {
    // MARK: - 单插件激活与命令入口（T40 增量）

    /// 当前已激活插件（激活次序副本）：供菜单快照等只读消费方取得
    /// 激活集合，不改变任何宿主状态。
    public func activatedPluginIDs() -> [PluginID] {
        activatedPluginIDsInOrder
    }

    /// 单插件激活入口（供菜单/热键等按需触发复用）：已激活时幂等
    /// 直接返回；未激活时经目录或既有单插件装配路径取得清单后调用
    /// 激活缝隙；激活失败以结构化错误透传（PluginError 原样透传，
    /// 其余错误以 dependencyUnavailable 包装），且不改变其余插件
    /// 状态。宿主已关闭时拒绝并不激活；激活期间关闭启动的，已激活
    /// 对象立即回收并拒绝，不记入激活集合。
    public func activatePlugin(pluginID: PluginID) async throws {
        try await activatePlugin(pluginID: pluginID, validatingUpdate: false)
    }

    public func validateUpdatedPlugin(pluginID: PluginID) async throws {
        try await activatePlugin(pluginID: pluginID, validatingUpdate: true)
    }

    private func activatePlugin(pluginID: PluginID, validatingUpdate: Bool) async throws {
        try await lifecycleLocks.acquire(pluginID)
        defer { lifecycleLocks.release(pluginID) }
        if maintenancePlugins.contains(pluginID) && !validatingUpdate {
            throw PluginError.invalidState("插件正在维护，暂不接受新调用")
        }
        guard !isShutdown else {
            throw PluginError.invalidState(
                "宿主已关闭，无法激活插件 \(pluginID.rawValue)"
            )
        }
        let manifest = try manifestForSingleActivation(pluginID: pluginID)
        if activatedPluginIDsInOrder.contains(pluginID) { return }
        do {
            try await activator.activate(pluginID: pluginID, manifest: manifest)
        } catch {
            let category = Self.errorCategory(of: error)
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .activationFailed,
                pluginID: pluginID,
                category: category,
                executionKind: Self.executionKind(of: manifest.execution),
                message: "插件 \(pluginID.rawValue) 单插件激活失败"
                    + "（类别 \(category)），其余插件状态不受影响"
            ))
            throw Self.structuredPluginError(
                error, context: "插件 \(pluginID.rawValue) 激活失败"
            )
        }
        if isShutdown {
            // 关闭屏障可能已在本插件名下完成快照：立即回收已激活
            // 对象（不记入激活集合、不泄漏出关闭屏障）并结构化拒绝。
            try? await activator.deactivate(pluginID: pluginID, reason: .shutdown)
            throw PluginError.invalidState(
                "宿主已关闭，插件 \(pluginID.rawValue) 激活已回收"
            )
        }
        if !activatedPluginIDsInOrder.contains(pluginID) {
            activatedPluginIDsInOrder.append(pluginID)
        }
        if !plannedShutdownOrder.contains(pluginID) {
            plannedShutdownOrder.append(pluginID)
        }
    }

    /// 按命令 ID 的无参调用入口（T40）：先由描述目录定位命令归属
    /// 插件（目录未登记时经既有单插件装配路径逐个装配启用意图插件
    /// 再定位）；目标插件未激活时先经单插件激活入口休眠激活，失败
    /// 结构化透传且不执行命令；已激活直接执行。执行最终经激活器
    /// 缝隙的无参 executeCommand 分发（生产激活器桥接到 JSON 版并
    /// 丢弃输出）；需要命令输出的调用方应使用带 JSON 版重载。
    /// 未重写该面的激活器命中协议缺省实现的结构化拒绝。
    public func invokeCommand(commandID: CommandID) async throws {
        guard !isShutdown else {
            throw PluginError.invalidState(
                "宿主已关闭，无法执行命令 \(commandID.rawValue)"
            )
        }
        let pluginID = try ownerPluginID(forCommand: commandID)
        try await activatePlugin(pluginID: pluginID)
        do {
            try await activator.executeCommand(
                pluginID: pluginID, commandID: commandID
            )
        } catch {
            throw Self.structuredPluginError(
                error,
                context: "插件 \(pluginID.rawValue) "
                    + "命令 \(commandID.rawValue) 执行失败"
            )
        }
    }

    /// JSON command entry shared by menus, tools and workflow nodes.
    public func invokeCommand(
        commandID: CommandID, input: JSONValue, options: CallOptions
    ) async throws -> JSONValue {
        let pluginID = try ownerPluginID(forCommand: commandID)
        try await activatePlugin(pluginID: pluginID)
        return try await activator.executeCommand(
            pluginID: pluginID, commandID: commandID, input: input, options: options
        )
    }

    /// Stop through the host so every consumer observes the same runtime state.
    public func deactivatePlugin(pluginID: PluginID, reason: DeactivationReason) async throws {
        try await lifecycleLocks.acquire(pluginID)
        defer { lifecycleLocks.release(pluginID) }
        guard activatedPluginIDsInOrder.contains(pluginID) else { return }
        try await activator.deactivate(pluginID: pluginID, reason: reason)
        activatedPluginIDsInOrder.removeAll { $0 == pluginID }
        plannedShutdownOrder.removeAll { $0 == pluginID }
    }

    public func disablePlugin(pluginID: PluginID) async throws {
        let enabled = try managementStore.allRecords().filter { $0.enabledIntent && $0.pluginID != pluginID }.map(\.pluginID)
        _ = try dependencyResolverPlan(enabledPluginIDs: enabled)
        _ = try managementStore.setEnabledIntent(false, for: pluginID)
        do { try await deactivatePlugin(pluginID: pluginID, reason: .disabled) }
        catch {
            _ = try managementStore.setEnabledIntent(true, for: pluginID)
            throw error
        }
    }

    public func beginMaintenance(pluginID: PluginID) async throws -> Bool {
        guard !maintenancePlugins.contains(pluginID) else { throw PluginError.invalidState("插件已有维护操作") }
        maintenancePlugins.insert(pluginID)
        let wasActive = activatedPluginIDsInOrder.contains(pluginID)
        do {
            try await deactivatePlugin(pluginID: pluginID, reason: .update)
            return wasActive
        } catch { maintenancePlugins.remove(pluginID); throw error }
    }

    public func endMaintenance(pluginID: PluginID) { maintenancePlugins.remove(pluginID) }

    public func enabledPluginIDs() throws -> [PluginID] {
        try managementStore.allRecords().filter(\.enabledIntent).map(\.pluginID)
    }

    /// 单插件激活的清单取得：目录已有直接返回；否则经管理记录的
    /// 既有装配路径（包定位 → 清单加载 → 完整性核验 → 目录注册，
    /// 与 bootstrap 同口径）取得。未登记或用户停用意图时以
    /// invalidState 结构化拒绝（停用意图不被休眠激活覆盖）。
    private func manifestForSingleActivation(pluginID: PluginID) throws -> PluginManifest {
        let records: [ManagedPluginRecord]
        do {
            records = try managementStore.load()
        } catch {
            throw PluginError.dependencyUnavailable(
                "插件管理数据不可用，无法装配插件 \(pluginID.rawValue)"
            )
        }
        guard let record = records.first(where: { $0.pluginID == pluginID }) else {
            throw PluginError.invalidState(
                "插件未登记：\(pluginID.rawValue)",
                details: .object(["pluginID": .string(pluginID.rawValue)])
            )
        }
        guard record.enabledIntent else {
            throw PluginError.invalidState(
                "插件已停用（用户意图），不予激活：\(pluginID.rawValue)"
            )
        }
        if let manifest = catalog.manifest(for: pluginID) { return manifest }
        guard let manifest = assembleManifest(for: record) else {
            throw PluginError.dependencyUnavailable(
                "插件 \(pluginID.rawValue) 装配失败"
            )
        }
        return manifest
    }

    /// 命令归属定位：目录命中直接返回；未命中时按插件 ID 次序逐个
    /// 装配启用意图且未登记的插件（注册只登记描述、不创建实例），
    /// 任一装配后命中即返回；全部未命中以 invalidState 拒绝。
    private func ownerPluginID(forCommand commandID: CommandID) throws -> PluginID {
        if let indexed = catalog.command(for: commandID) {
            return indexed.pluginID
        }
        let records: [ManagedPluginRecord]
        do {
            records = try managementStore.load()
        } catch {
            throw PluginError.dependencyUnavailable(
                "插件管理数据不可用，无法定位命令 \(commandID.rawValue)"
            )
        }
        let candidates = records
            .filter { $0.enabledIntent && catalog.manifest(for: $0.pluginID) == nil }
            .sorted { $0.pluginID.rawValue < $1.pluginID.rawValue }
        for record in candidates {
            var skipped: [PluginPlatformSkippedPlugin] = []
            guard let manifest = loadVerifiedManifest(
                for: record, skipped: &skipped
            ) else {
                continue
            }
            // 仅命令归属插件才登记入目录：其余候选不产生副作用。
            guard manifest.contributions.commands.contains(where: { $0.id == commandID })
            else { continue }
            _ = registerAssembledManifest(manifest)
            if let indexed = catalog.command(for: commandID) {
                return indexed.pluginID
            }
        }
        throw PluginError.invalidState(
            "命令未登记：\(commandID.rawValue)",
            details: .object(["commandID": .string(commandID.rawValue)])
        )
    }

    /// 单插件装配（与 bootstrap 同口径）：定位并核验包、加载清单、
    /// 目录注册；成功返回目录清单，失败已由 loadVerifiedManifest /
    /// 本函数记录诊断并返回 nil（调用方据此结构化拒绝）。
    private func assembleManifest(for record: ManagedPluginRecord) -> PluginManifest? {
        var skipped: [PluginPlatformSkippedPlugin] = []
        guard let manifest = loadVerifiedManifest(for: record, skipped: &skipped) else {
            return nil
        }
        return registerAssembledManifest(manifest)
    }

    /// 目录注册已核验清单：成功（或已被并发装配登记）返回目录清单；
    /// 其余注册失败记录诊断并返回 nil。
    private func registerAssembledManifest(_ manifest: PluginManifest) -> PluginManifest? {
        do {
            try catalog.register(manifest)
        } catch {
            if let existing = catalog.manifest(for: manifest.id) {
                return existing
            }
            let category = Self.errorCategory(of: error)
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .catalogRegistrationFailed,
                pluginID: manifest.id,
                category: category,
                executionKind: Self.executionKind(of: manifest.execution),
                message: "插件 \(manifest.id.rawValue) 目录注册失败"
                    + "（类别 \(category)），装配放弃"
            ))
            return nil
        }
        return catalog.manifest(for: manifest.id) ?? manifest
    }

    /// 结构化错误归一：PluginError 原样透传；其余错误包装为
    /// dependencyUnavailable（只带类别令牌，不回显原始错误文本）。
    static func structuredPluginError(
        _ error: Error, context: String
    ) -> PluginError {
        if let pluginError = error as? PluginError {
            return pluginError
        }
        return PluginError.dependencyUnavailable(
            "\(context)（类别 \(errorCategory(of: error))）"
        )
    }

    // MARK: - 辅助

    /// 管理数据损坏类别：优先取 T31 诊断类别，其次结构化错误
    /// kind，最后兜底令牌；不回显任何原始内容。
    func managementCorruptionCategory(of error: Error) -> String {
        if let diagnostic = managementStore.corruptionDiagnostic {
            return diagnostic.category.rawValue
        }
        return Self.errorCategory(of: error)
    }

    /// 脱敏错误类别令牌：优先完整性等错误的 reason 细节，其次结构
    /// 化 kind 原始值，最后兜底 "unknown"。
    static func errorCategory(of error: Error) -> String {
        guard let pluginError = error as? PluginError else {
            return "unknown"
        }
        if case .object(let details) = pluginError.details,
            case .string(let reason)? = details["reason"] {
            return reason
        }
        if case .object(let details) = pluginError.details,
            case .string(let category)? = details["category"] {
            return category
        }
        return pluginError.kind?.rawValue ?? "unknown"
    }

    /// 执行方式诊断标识。
    static func executionKind(of execution: PluginExecution) -> String {
        switch execution {
        case .inProcess: return "inProcess"
        case .process: return "process"
        case .declarative: return "declarative"
        case .extensionHost: return "extensionHost"
        }
    }

    /// 从 dependencyUnavailable 错误细节取消费方插件 ID。
    static func consumerPluginID(from error: PluginError) -> PluginID? {
        guard case .object(let details) = error.details,
            case .string(let raw)? = details["consumerPluginID"] else {
            return nil
        }
        return try? PluginID(raw)
    }

    /// 从循环依赖错误细节取环成员插件 ID。
    static func cyclePluginIDs(from error: PluginError) -> [PluginID]? {
        guard case .object(let details) = error.details,
            case .array(let values)? = details["cycle"] else {
            return nil
        }
        var result: [PluginID] = []
        for value in values {
            guard case .string(let raw) = value, let pluginID = try? PluginID(raw) else {
                return nil
            }
            result.append(pluginID)
        }
        return result.isEmpty ? nil : result
    }

    /// 跳过条目按插件 ID 排序（确定性汇总）。
    static func sortedSkipped(
        _ skipped: [PluginPlatformSkippedPlugin]
    ) -> [PluginPlatformSkippedPlugin] {
        skipped.sorted { $0.pluginID.rawValue < $1.pluginID.rawValue }
    }

    /// 期限计算（溢出钳制到 Int64.max；负期限按立即到期）。
    static func deadline(
        millisecondsFromNow milliseconds: Int64,
        clock: any PluginPlatformClock
    ) -> Int64 {
        let clamped = max(0, milliseconds)
        let (result, overflow) = clock.nowMilliseconds
            .addingReportingOverflow(clamped)
        return overflow ? Int64.max : result
    }

    /// 重复关闭的缓存返回标记（汇总字段不变，仅标记幂等）。
    static func markedAlreadyShutdown(
        _ report: PluginPlatformShutdownReport
    ) -> PluginPlatformShutdownReport {
        PluginPlatformShutdownReport(
            deactivatedPluginIDs: report.deactivatedPluginIDs,
            failedPluginIDs: report.failedPluginIDs,
            abandonedPluginIDs: report.abandonedPluginIDs,
            timedOut: report.timedOut,
            alreadyShutdown: true
        )
    }
}
