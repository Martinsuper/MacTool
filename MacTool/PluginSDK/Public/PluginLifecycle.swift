//
// PluginLifecycle.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 模块、生命周期与注册契约（docs/plugin-sdk-protocol.md 第 3 节）：
// - PluginModule：只组装 Handler/Provider，不启动系统监听、不执行
//   业务调用；register 是激活期在 MainActor 上的同步绑定阶段；
// - NativePlugin：生命周期在 MainActor；激活可异步；失败后也允许
//   执行清理（deactivate 幂等，未激活完成的实例也能清理）；
// - PluginRegistrar：每次激活专属；只接受清单已声明的 ID；提交后
//   不可追加绑定；
// - CommandHandler / ServiceProvider：使用可发送值（Sendable）；耗时
//   工作进入明确执行域；UI 访问通过 MainActor 能力接口。
// 上下文对象（OperationContext 等）按第 4 节定义为面向协议的接口，
// 处理器签名使用 `any OperationContext`，便于 TestKit 注入测试替身。
//

import CoreTypes
import Foundation

// MARK: - 模块与生命周期

/// 插件模块：把命令与服务的实现绑定到注册器。
/// Module 只组装 Handler，不启动监听、不执行业务调用。
@MainActor
public protocol PluginModule {
    /// 绑定本模块声明的命令与服务实现；只允许绑定清单已声明的 ID。
    func register(in registrar: any PluginRegistrar) throws
}

/// 原生插件实例：生命周期在 MainActor；激活可异步；部分失败时
/// 宿主仍会调用 deactivate 完成清理。
@MainActor
public protocol NativePlugin: AnyObject {
    /// 激活：注册运行处理器、订阅必要状态；失败可抛错。
    func activate(context: any PluginContext) async throws
    /// 停用：可重复调用；取消并等待任务、释放令牌、提交必要状态。
    func deactivate(reason: DeactivationReason) async
}

/// 注册器：每次激活专属；把声明与实现绑定到当前代次。
/// 提交后不可追加绑定；未在清单声明的 ID 被拒绝。
@MainActor
public protocol PluginRegistrar: AnyObject {
    /// 绑定类型化命令处理器；命令 ID 必须已在清单声明。
    func command<H: CommandHandler>(
        _ definition: CommandDefinition<H.Input, H.Output>,
        handler: H
    ) throws

    /// 绑定类型化服务 Provider；契约与方法必须与声明一致。
    func service<P: ServiceProvider>(
        _ definition: ServiceDefinition<P.Input, P.Output>,
        provider: P
    ) throws
}

// MARK: - 处理器

/// 命令处理器：校验输入，调用领域逻辑，返回类型化结果。
/// Handler 使用可发送值；取消靠主动检查 `OperationContext`。
public protocol CommandHandler: Sendable {
    /// 类型化输入（先经 inputSchema 校验）。
    associatedtype Input: Codable & Sendable
    /// 类型化输出（提交前经 outputSchema 校验）。
    associatedtype Output: Codable & Sendable
    /// 执行命令；取消、期限与进度通过操作上下文表达。
    func execute(_ input: Input, context: any OperationContext) async throws -> Output
}

/// 服务 Provider：按冻结契约实现服务方法。
/// Provider 结果也必须校验；不把视图对象、私有连接或凭据返回调用方。
public protocol ServiceProvider: Sendable {
    /// 类型化输入（先经 inputSchema 校验）。
    associatedtype Input: Codable & Sendable
    /// 类型化输出（提交前经 outputSchema 校验）。
    associatedtype Output: Codable & Sendable
    /// 调用服务；取消、期限与进度通过操作上下文表达。
    func invoke(_ input: Input, context: any OperationContext) async throws -> Output
}
