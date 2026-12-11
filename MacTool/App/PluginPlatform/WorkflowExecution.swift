// Workflow nodes forward parameters, budgets, cancellation and actual results
// through the same host command entry used by menus and tool pages.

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
/// 链路（单插件按需激活 + 命令入口）执行节点命令，并把命令返回的
/// JSONValue 作为节点真实输出回传（生产激活器已实现带结果的
/// executeCommand；未重写该面的激活器才命中协议缺省的
/// dependencyUnavailable）。
final class HostWorkflowNodeExecutor: WorkflowNodeExecuting, @unchecked Sendable {
    /// 宿主组装核心（与生产对象图同实例）。
    private weak var host: PluginPlatformHost?
    /// 描述目录（归属查询）。
    private let catalog: PluginCatalog

    /// 公开构造（注入宿主既有对象图实例）。
    init(host: PluginPlatformHost, catalog: PluginCatalog) {
        self.host = host
        self.catalog = catalog
    }

    /// 执行节点命令：先以描述目录核对命令归属已登记，再经宿主
    /// JSON 版 invokeCommand 完成单插件定位、按需激活与命令分发，
    /// 并原样返回命令的 JSONValue 输出供下游引用（与执行器参数
    /// 映射条款一致：引用目标未成功即抛错，不得以空值冒充）。
    func executeNode(
        commandID: CommandID,
        params: [String: JSONValue],
        context: WorkflowNodeExecutionContext
    ) async throws -> JSONValue {
        guard let host else { throw PluginError.invalidState("宿主已释放") }
        guard catalog.command(for: commandID) != nil else {
            throw PluginError.invalidState(
                "工作流节点命令未在描述目录登记：\(commandID.rawValue)"
            )
        }
        let options = try CallOptions(
            requestedTotalBudgetMs: min(30_000, context.remainingOverallMilliseconds ?? 30_000),
            sessionConcurrencyKey: context.workflowID
        )
        return try await host.invokeCommand(commandID: commandID, input: .object(params), options: options)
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
