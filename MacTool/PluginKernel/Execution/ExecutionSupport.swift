//
// ExecutionSupport.swift
// MacTool 插件平台 · PluginKernel 模块 · Execution
//
// 命令路由与原生执行器的支撑类型（T12，docs/plugin-implementation-tasks.md
// T12；docs/plugin-sdk-protocol.md 第 5、8、13 节）：
// - ExecutionSideEffectClass 映射：清单 `EffectKind`
//   （pure / localMutation / remoteMutation）→ 内核执行副作用分类
//   （readOnly / idempotentWrite / nonIdempotentWrite），供协调器在
//   断线/超时/级联时裁决终态；
// - CommandExecutionGate：会话并发键串行排队——同键调用按提交顺序
//   执行，排队计入操作已创建时的总预算（期限在操作创建时即为绝对
//   单调截止期限，排队绝不重置期限，第 8 节"排队、协商和重试不得
//   重置总预算"）；
// - 输入编码助手：类型化输入 → JSONValue（路由以 JSONValue 校验
//   与派发，类型化解码在绑定内完成）。
//

import Foundation
import PluginSDK

// MARK: - 副作用分类映射

enum CommandEffectMapping {
    /// 清单 `EffectKind` → 内核执行副作用分类（终态裁决依据）。
    /// pure → readOnly；localMutation → idempotentWrite；
    /// remoteMutation → nonIdempotentWrite（结果未知时按 unknown 裁决）。
    static func executionSideEffectClass(_ effect: EffectKind) -> ExecutionSideEffectClass {
        switch effect {
        case .pure: return .readOnly
        case .localMutation: return .idempotentWrite
        case .remoteMutation: return .nonIdempotentWrite
        }
    }
}

// MARK: - 会话并发键串行排队

/// 会话并发键串行排队门闩：同键调用按提交顺序执行（前序完成后才
/// 进入执行体），无键调用直接执行。
/// 排队期间操作期限持续走表（期限在操作创建时已按当时时钟注册为
/// 绝对单调截止期限），排队绝不重置总预算。
/// 线程安全（互斥锁保护）；尾部任务链由登记顺序唯一确定。
public final class CommandExecutionGate: @unchecked Sendable {
    private let lock = NSLock()
    /// 会话并发键 → 尾部执行任务（新任务等待前序完成后执行）。
    private var tails: [String: Task<Void, Error>] = [:]

    /// 公开构造。
    public init() {}

    /// 把执行体登记到并发键链尾并返回本次执行任务。
    /// 任务创建与尾部登记在同一临界区内完成，保证同键严格串行。
    /// `body` 自身不得抛错（内部错误以终态提交表达）。
    func enqueue(
        key: String?,
        body: @escaping @Sendable (Task<Void, Error>?) async -> Void
    ) -> Task<Void, Error> {
        lock.lock()
        let previous = key.flatMap { tails[$0] }
        let task = Task<Void, Error> { () async throws in
            await body(previous)
        }
        if let key { tails[key] = task }
        lock.unlock()
        return task
    }
}

// MARK: - 输入编码助手

enum CommandInputEncoding {
    /// 把类型化输入编码为 JSONValue（路由以 JSONValue 校验与派发）。
    /// 编码或解码失败抛 `PluginError`（kind: invalidState）。
    static func encode<T: Codable & Sendable>(
        _ value: T, commandID: CommandID
    ) throws -> JSONValue {
        let data: Data
        do {
            data = try JSONEncoder().encode(value)
        } catch {
            throw PluginError.invalidState(
                "命令 \(commandID.rawValue) 输入无法编码为 JSON：\(error)"
            )
        }
        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw PluginError.invalidState(
                "命令 \(commandID.rawValue) 输入 JSON 无法转换：\(error)"
            )
        }
    }
}
