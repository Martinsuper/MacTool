//
// OperationEvents.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 进度与流式输出接口（docs/plugin-sdk-protocol.md 第 5、8.1、10 节）：
// - OperationEvents.progress：进度通知可合并或丢弃旧值；每操作最多
//   20 次每秒（额度由宿主执行）；
// - ProgressEvent：fraction 为 0...1 的有限数字（未知总量时省略），
//   message 最长 256 个 Unicode 码点，至少包含一个进度字段；
// - OperationEvents.append：流式正文必须确认、保序且不丢失；同流
//   序号从 1 连续递增，单块正文最多 32 KiB UTF-8（wire 层校验；
//   流由宿主分配，插件不能自行声明任意流）。
//

import CoreTypes
import Foundation

/// 进度事件：至少包含 fraction 与 message 之一。
public struct ProgressEvent: Sendable, Hashable, Codable {
    /// 完成比例 0...1（有限数字）；未知总量时为 nil。
    public let fraction: Double?
    /// 进度说明（≤ 256 码点，可缺省）。
    public let message: String?

    /// 公开构造：两条规则同时生效——
    /// - fraction 必须是 0...1 的有限数字（NaN/Infinity/越界一律拒绝）；
    /// - message 最长 256 个 Unicode 码点；
    /// - 两者全缺省时拒绝（至少包含一个进度字段）。
    /// 失败抛 `PluginError`（kind: invalidState）。
    public init(fraction: Double? = nil, message: String? = nil) throws {
        if fraction == nil, message == nil {
            throw PluginError.invalidState("进度事件至少包含 fraction 与 message 之一")
        }
        if let fraction {
            guard fraction.isFinite, fraction >= 0, fraction <= 1 else {
                throw PluginError.invalidState("fraction 必须为 0...1 的有限数字")
            }
        }
        if let message {
            guard message.unicodeScalars.count <= ProtocolQuotas.progressMessageMaxCodePoints else {
                throw PluginError.invalidState(
                    "进度 message 超过 \(ProtocolQuotas.progressMessageMaxCodePoints) 码点"
                )
            }
        }
        self.fraction = fraction
        self.message = message
    }
}

/// 操作事件出口：向宿主报告进度与流式正文。
/// 正文消费者未及时消费时施加背压（每流一个未确认块）；
/// `append` 返回代表该块已交付有界消费者，不是磁盘持久化。
public protocol OperationEvents: Sendable {
    /// 报告进度；宿主可合并或丢弃旧进度值。
    func progress(_ event: ProgressEvent) async
    /// 追加流式正文块；序号由 SDK 维护，宿主按序确认。
    /// 单块正文最多 32 KiB UTF-8；超限或未授权流抛 `PluginError`。
    func append(_ text: String, to stream: StreamID) async throws
}
