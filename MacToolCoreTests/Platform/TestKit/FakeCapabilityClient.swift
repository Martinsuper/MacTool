//
// FakeCapabilityClient.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 假系统能力客户端（docs/plugin-sdk-protocol.md 第 4 节）：
// - 离线替身：绝不调用真实系统能力，也不产生真实副作用；
// - 按 CapabilityID 配置桩：成功输出 / 失败错误 / 权限拒绝；
// - 记录每次调用（序号、能力 ID、用途、输入、操作 ID）；
// - 竞态原语：可挂起在 TaskBarrier 阶段（模拟“等待能力回调”，
//   可被任务取消确定性唤醒）；可在 VirtualClock 上延迟成功或注入
//   超时（时间流逝只由 advance 驱动，零真实睡眠）。
//

import CoreTypes
import Foundation
import PluginSDK

/// 假系统能力客户端：按能力 ID 桩配置、调用记录与确定性竞态注入。
public actor FakeCapabilityClient: CapabilityClient {
    /// 单次能力调用记录。
    public struct CallRecord: Sendable, Hashable {
        /// 调用序号（从 1 递增）。
        public let sequence: Int
        /// 能力 ID。
        public let capabilityID: CapabilityID
        /// 调用用途。
        public let purpose: String
        /// 请求输入。
        public let input: JSONValue
        /// 所属操作 ID。
        public let operationID: OperationID

        /// 公开构造。
        public init(
            sequence: Int, capabilityID: CapabilityID,
            purpose: String, input: JSONValue, operationID: OperationID
        ) {
            self.sequence = sequence
            self.capabilityID = capabilityID
            self.purpose = purpose
            self.input = input
            self.operationID = operationID
        }
    }

    /// 能力桩结果。
    public enum StubOutcome: Sendable {
        /// 成功返回预置输出。
        case success(JSONValue)
        /// 抛出注入的错误。
        case failure(PluginError)
        /// 权限拒绝（kind: permissionDenied）。
        case permissionDenied(String)
        /// 挂起在 TaskBarrier 阶段等待放行（模拟“等待能力回调”）。
        /// 放行后返回 `.null`；任务取消时确定性抛 `CancellationError`。
        case suspended(barrier: TaskBarrier, phase: String)
        /// 在虚拟时钟上延迟 delayMilliseconds 后成功（确定性迟到回调）。
        case delayedSuccess(value: JSONValue, clock: VirtualClock, delayMilliseconds: Int64)
        /// 在虚拟时钟上等待 afterMilliseconds 后抛 deadlineExceeded。
        case timeout(clock: VirtualClock, afterMilliseconds: Int64)
    }

    private var stubs: [CapabilityID: StubOutcome] = [:]
    private var fallbackOutcome: StubOutcome?
    private var callSequence = 0
    /// 全部调用记录（按序）。
    public private(set) var calls: [CallRecord] = []

    /// 公开构造。
    public init() {}

    // MARK: 桩配置

    /// 配置指定能力的桩结果。
    public func setStub(_ capabilityID: CapabilityID, outcome: StubOutcome) {
        stubs[capabilityID] = outcome
    }

    /// 移除指定能力的桩配置。
    public func removeStub(_ capabilityID: CapabilityID) {
        stubs.removeValue(forKey: capabilityID)
    }

    /// 配置未单独设桩能力的缺省结果；nil 时未配置能力的调用抛
    /// `PluginError`（kind: dependencyUnavailable）。
    public func setDefaultOutcome(_ outcome: StubOutcome?) {
        fallbackOutcome = outcome
    }

    /// 清空全部桩配置。
    public func clearStubs() {
        stubs.removeAll()
        fallbackOutcome = nil
    }

    // MARK: 记录

    /// 清空调用记录。
    public func clearCalls() {
        calls.removeAll()
        callSequence = 0
    }

    /// 指定能力的调用次数。
    public func callCount(for capabilityID: CapabilityID) -> Int {
        calls.filter { $0.capabilityID == capabilityID }.count
    }

    // MARK: CapabilityClient

    public func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        callSequence += 1
        calls.append(
            CallRecord(
                sequence: callSequence,
                capabilityID: definition.capabilityID,
                purpose: definition.purpose,
                input: input,
                operationID: operation.identity.operationID
            )
        )
        let outcome = stubs[definition.capabilityID] ?? fallbackOutcome
        switch outcome {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case .permissionDenied(let message):
            throw PluginError.permissionDenied(message)
        case .suspended(let barrier, let phase):
            // 挂起在屏障阶段：任务取消时确定性唤醒（零真实睡眠）。
            try await barrier.arriveAndWait(at: phase)
            return .null
        case .delayedSuccess(let value, let clock, let delayMilliseconds):
            await clock.sleep(milliseconds: delayMilliseconds)
            return value
        case .timeout(let clock, let afterMilliseconds):
            await clock.sleep(milliseconds: afterMilliseconds)
            throw PluginError.deadlineExceeded(
                "能力回调在虚拟时钟 +\(afterMilliseconds)ms 内未到达",
                operationID: operation.identity.operationID
            )
        case nil:
            throw PluginError.dependencyUnavailable(
                "未配置能力桩：\(definition.capabilityID.rawValue)"
            )
        }
    }
}
