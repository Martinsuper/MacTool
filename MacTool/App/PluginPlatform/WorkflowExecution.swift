//
// WorkflowExecution.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 声明式工作流执行接线（T43）：把内核 WorkflowExecutor 的节点执行缝隙
// （WorkflowNodeExecuting）接到宿主既有命令入口——单插件定位 +
// 按需激活 + T40 invokeCommand 链路（只读消费既有公开面：
// PluginCatalog.command(for:) 查询归属、PluginPlatformHost
// .invokeCommand 完成激活与命令分发），不改既有文件、不改对象图持有
// 关系；工厂入口为 ProductionPluginPlatform 的增量扩展
// makeWorkflowExecutor()（与 T41/T42 增量工厂同口径）。
//
// 授权口径冻结：WorkflowExecutor.run 的 authorizedCommands 必须由
// 宿主装配侧按「调用方声明 ∩ 宿主授予」交集计算后传入（见
// WorkflowCommandAuthorization）；节点命令不在集内即以
// permissionDenied 失败且绝不调用执行缝隙（非授权不继承，调用方
// 不得借工作流放大授权）。调用方声明取自声明式插件清单的 commands
// 贡献集合，宿主授予取自宿主策略的授予集合；任一侧缺失即不在集内。
//
// 诚实边界：既有 invokeCommand 链路（PluginPlatformHost
// .invokeCommand → PluginPlatformActivator.executeCommand
// (pluginID:commandID:)）尚无参数/输出面——生产激活器亦未实现
// 该执行面（缺省即 dependencyUnavailable）。故本适配器在完成归属
// 查询与激活/命令路径调用后，以 dependencyUnavailable 结构化
// 失败表达“输出通道未接入”，绝不以空值冒充节点输出；待命令路由
// 补齐 JSONValue 参数/输出通道后，只需替换本适配器内部实现。
//
// 本文件导入平台模块（PluginKernel / PluginSDK），属 App 接线层
// 允许范围；不导入 SwiftUI/AppKit，不新增窗口，不改 AppDelegate。

import Foundation
import PluginKernel
import PluginSDK

// MARK: - 本轮授权集计算（宿主装配侧口径）

/// 工作流本轮授权命令集：宿主装配侧交集口径。
enum WorkflowCommandAuthorization {
    /// 计算本轮授权命令集 = 调用方清单声明集 ∩ 宿主授予集。
    /// 与能力授权的交集口径一致（调用方 ∩ 授予，绝不放大）：
    /// 工作流声明的命令不在宿主授予内、或宿主授予了调用方未声明的
    /// 命令，都不进入本轮授权集，执行器将以 permissionDenied 拒绝且
    /// 零调用执行缝隙。
    static func authorizedCommands(
        declaredByCaller: Set<CommandID>,
        grantedByHost: Set<CommandID>
    ) -> Set<CommandID> {
        declaredByCaller.intersection(grantedByHost)
    }
}

// MARK: - 节点执行缝隙生产适配器

/// 工作流节点执行适配器：经宿主目录查询归属 + 宿主 invokeCommand
/// 链路（单插件按需激活 + 命令入口）执行节点命令；输出通道未接入
/// 期间以 dependencyUnavailable 结构化失败（见文件头诚实边界）。
final class HostWorkflowNodeExecutor: WorkflowNodeExecuting, @unchecked Sendable {
    /// 宿主组装核心（与生产对象图同实例）。
    private let host: PluginPlatformHost
    /// 描述目录（归属查询）。
    private let catalog: PluginCatalog

    /// 公开构造（注入宿主既有对象图实例）。
    init(host: PluginPlatformHost, catalog: PluginCatalog) {
        self.host = host
        self.catalog = catalog
    }

    /// 执行节点命令：先以描述目录核对命令归属已登记，再经宿主
    /// invokeCommand 完成单插件定位、按需激活与命令分发；链路无
    /// 输出面，故成功到达此处时仍以 dependencyUnavailable 失败，
    /// 绝不以空值冒充节点输出供下游引用（与执行器参数映射条款
    /// 一致：引用目标未成功不得以空值冒充）。
    func executeNode(
        commandID: CommandID,
        params: [String: JSONValue],
        context: WorkflowNodeExecutionContext
    ) async throws -> JSONValue {
        guard catalog.command(for: commandID) != nil else {
            throw PluginError.invalidState(
                "工作流节点命令未在描述目录登记：\(commandID.rawValue)"
            )
        }
        // 单插件定位 + 按需激活 + 命令入口（T40 链路，只读消费）。
        try await host.invokeCommand(commandID: commandID)
        throw PluginError.dependencyUnavailable(
            "工作流节点输出通道未接入：命令 \(commandID.rawValue)"
                + "（宿主 invokeCommand 链路尚无参数/输出面，"
                + "待命令路由补齐 JSONValue 通道后替换本适配器）"
        )
    }
}

// MARK: - 生产装配增量工厂

extension ProductionPluginPlatform {
    /// 工作流执行器装配工厂（T43 增量）：以既有对象图（同一宿主、
    /// 同一描述目录）拼装节点执行适配器与注入时钟适配的执行器，
    /// 不改变既有对象图持有关系。时钟以新的系统单调时钟实例组装
    /// 生产平台时钟（读数同源于系统单调时间，跨实例可比）。
    /// 调用方须按 WorkflowCommandAuthorization 的交集口径计算
    /// 本轮授权命令集后传入 run(...)（冻结口径见文件头）。
    func makeWorkflowExecutor() -> WorkflowExecutor {
        WorkflowExecutor(
            nodeExecutor: HostWorkflowNodeExecutor(host: host, catalog: catalog),
            clock: ProductionPluginPlatformClock(
                monotonicClock: SystemMonotonicOperationClock()
            )
        )
    }
}
