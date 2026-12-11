//
// LauncherApplicationDirectory.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/Launcher
//
// 应用目录缝隙（T44）：形态对齐 T27-05 后端公开面
// （枚举 / 按目标查询 / 激活 / 前台查询），但使用本域自建的值类型；
// 宿主装配层负责把 T27-05 应用目录服务映射到本协议。
// 后端错误结构化透传：PluginError 原样上抛，其余错误收敛为
// dependencyUnavailable（与 T27-05 同口径）。
//

import Foundation
import PluginSDK

// MARK: - 后端缝隙协议

/// 应用目录后端：启动器插件的全部系统访问均经此缝隙注入，
/// 测试以假实现驱动，严禁真实应用查询/激活。
///
/// 实现约束：按目标查询未命中应返回 nil（不抛错，由处理器注明
/// 目标类型转为结构化拒绝且不触达激活）；激活失败抛 `PluginError`；
/// 前台应用存在时返回其快照，不存在时返回 nil。
public protocol LauncherApplicationDirectoryBackend: Sendable {
    /// 枚举全部已安装应用（含运行状态）。
    func listApplications() async throws -> [LauncherApplicationEntry]

    /// 按目标查询应用；未命中返回 nil。
    func application(for target: LauncherLaunchTarget) async throws -> LauncherApplicationEntry?

    /// 激活目标应用（启动或置前）；失败抛 `PluginError`。
    func activate(target: LauncherLaunchTarget) async throws

    /// 查询当前前台应用；无前台应用时返回 nil。
    func frontmostApplication() async throws -> LauncherApplicationEntry?
}

// 类型名超 40 字上限豁免：已发布的公开类型名，不重命名以免破坏装配接线。
/// 默认不可用实现：真实后端接入前显式拒绝，不伪造查询或激活结果。
public struct LauncherUnavailableApplicationDirectoryBackend: LauncherApplicationDirectoryBackend { // swiftlint:disable:this type_name
    /// 公开构造。
    public init() {}

    public func listApplications() async throws -> [LauncherApplicationEntry] {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }

    public func application(
        for target: LauncherLaunchTarget
    ) async throws -> LauncherApplicationEntry? {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }

    public func activate(target: LauncherLaunchTarget) async throws {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }

    public func frontmostApplication() async throws -> LauncherApplicationEntry? {
        throw PluginError.dependencyUnavailable("应用目录真实后端尚未接入")
    }
}

// MARK: - 缝隙共享语义

/// 目录缝隙共享语义：后端错误透传、元数据复核、命中一致性与
/// 未命中结构化错误（与 T27-05 应用原语同口径）。
enum LauncherDirectorySupport {
    /// 调用后端并收敛错误：`PluginError` 原样透传，其余错误包装为
    /// dependencyUnavailable（消息不回显后端原始错误内容）。
    static func callBackend<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.dependencyUnavailable("应用目录后端不可用")
        }
    }

    /// 复核后端条目元数据（bundle ID / 显示名 / 进程标识）。
    static func validateEntry(_ entry: LauncherApplicationEntry) throws {
        try LauncherPluginValidation.validateEntry(entry)
    }

    /// 复核查询结果与请求目标一致（后端元数据一致性校验）。
    static func validateMatch(
        entry: LauncherApplicationEntry,
        target: LauncherLaunchTarget
    ) throws {
        switch target {
        case .bundleID(let bundleID):
            guard entry.bundleID == bundleID else {
                throw PluginError.invalidState(
                    "查询结果与目标不一致（bundleID=\(bundleID)）"
                )
            }
        case .processIdentifier(let processIdentifier):
            guard entry.processIdentifier == processIdentifier else {
                throw PluginError.invalidState(
                    "查询结果与目标不一致（processIdentifier=\(processIdentifier)）"
                )
            }
        }
    }

    /// 未命中错误：结构化注明目标类型与标识值（details 仅含二者）。
    static func notFoundError(
        target: LauncherLaunchTarget,
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.dependencyUnavailable(
            "未找到目标应用：\(target.kindName)=\(target.identifierValue)",
            operationID: operationID,
            details: .object([
                "targetKind": .string(target.kindName),
                "targetValue": .string(target.identifierValue)
            ])
        )
    }
}
