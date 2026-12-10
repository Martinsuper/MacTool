//
// RoutedOperationCall.swift
// MacTool 插件平台 · PluginKernel 模块 · Execution
//
// 路由调用句柄（T12，docs/plugin-implementation-tasks.md T12；
// docs/plugin-sdk-protocol.md 第 5、9 节）：
// - OperationCall 的内核实现：`result()` 等待协调器提交的唯一终态
//   （成功输出已按 outputSchema 校验；失败类终态抛结构化 PluginError）；
// - `cancel()` 转发至 OperationCoordinator.requestCancellation 并把
//   取消确认映射为 PluginSDK.CancellationAck（确认不代表终态，绝不
//   伪造完成）；接受取消时同时取消执行任务，把协作取消传递到
//   Handler 的异步任务；
// - 内部操作以 JSONValue 承载输出；类型化调用由解码闭包把校验后的
//   JSONValue 解码为 Output（解码失败属实现缺陷，抛 invalidState）。
//

import Foundation
import PluginSDK

/// 路由调用句柄：一次命令调用的终态等待与取消入口。
/// 线程安全：内部状态全部为不可变引用；可从任意并发域调用。
public final class RoutedOperationCall<Output: Codable & Sendable>:
    OperationCall, Sendable, CustomStringConvertible {
    /// 内部受管操作（JSONValue 承载输出；类型化解码由 `decode` 完成）。
    let operation: ManagedOperation<JSONValue>
    /// 终态协调器（取消转发；供路由层类型化再包装使用）。
    let coordinator: OperationCoordinator
    /// 执行任务（接受取消时取消该任务，协作取消传递到 Handler；
    /// 供路由层类型化再包装使用）。
    let executionTask: Task<Void, Error>
    /// 输出解码闭包：JSONValue → Output。
    private let decode: @Sendable (JSONValue) throws -> Output

    init(
        operation: ManagedOperation<JSONValue>,
        coordinator: OperationCoordinator,
        executionTask: Task<Void, Error>,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) {
        self.operation = operation
        self.coordinator = coordinator
        self.executionTask = executionTask
        self.decode = decode
    }

    /// 操作标识（诊断关联）。
    public var operationID: OperationID { operation.operationID }

    /// 是否已提交终态。
    public var isTerminal: Bool { operation.isTerminal }

    public var description: String {
        "RoutedOperationCall(\(operation.operationID.rawValue), \(operation.isTerminal ? "终态" : "进行中"))"
    }

    // MARK: OperationCall

    /// 等待唯一终态并解码类型化输出；失败类终态抛结构化 `PluginError`
    /// （cancelled / deadlineExceeded / outcomeUnknown / staleGeneration 等）。
    public func result() async throws -> Output {
        let terminal = try await operation.waitForTerminal()
        guard case .succeeded(let json) = terminal else {
            throw terminal.error ?? PluginError.invalidState(
                "终态缺少错误信息", operationID: operation.operationID
            )
        }
        return try decode(json)
    }

    /// 请求取消：转发协调器并把确认映射为 `CancellationAck`
    /// （accepted 只代表收到取消信号，不代表终态，不伪造完成）。
    /// 接受取消时取消执行任务，Handler 的异步任务收到协作取消。
    public func cancel() async throws -> CancellationAck {
        let ack = coordinator.requestCancellation(
            operationID: operation.operationID, reason: "调用方请求取消"
        )
        switch ack {
        case .accepted:
            executionTask.cancel()
            return .accepted
        case .alreadyFinished:
            return .alreadyFinished
        case .notFound:
            return .notFound
        }
    }
}
