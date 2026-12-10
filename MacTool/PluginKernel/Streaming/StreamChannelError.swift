//
// StreamChannelError.swift
// MacTool 插件平台 · PluginKernel 模块 · Streaming
//
// 流式通道结构化错误（T22，docs/plugin-implementation-tasks.md T22；
// docs/plugin-sdk-protocol.md 第 10、12 节）：
// - StreamChannelError：流式通道拒绝条件的结构化枚举——重复序号、跳号、
//   单块超配额、未分配流、已结束流、跨操作越权与 lastSeq 不匹配；
// - 统一经 `pluginError` 映射为公开 `PluginError`（kind 与第 12 节
//   保留错误类别一一对应），内核与 SDK 侧只抛 `PluginError`；
// - 诊断消息不携带正文与密钥，通过 operationID / streamID 关联。
//

import Foundation
import PluginSDK

/// 流式通道拒绝条件（结构化）；抛出前经 `pluginError` 映射为公开错误。
public enum StreamChannelError: Error, Sendable, Hashable, CustomStringConvertible {
    /// 重复序号：同序号重复片段一律拒绝（仅允许重试最近确认片段的
    /// 去重由 wire 层完成，内核通道一律按重复拒绝）。
    case duplicateSequence(operationID: OperationID, streamID: StreamID, seq: Int64)

    /// 跳号：`expectedSeq` 为当前期望序号，`actualSeq` 为实际声明序号。
    case skippedSequence(
        operationID: OperationID, streamID: StreamID,
        expectedSeq: Int64, actualSeq: Int64
    )

    /// 单块正文超过 32 KiB UTF-8 配额（`ProtocolQuotas.maxStreamChunkBytes`）。
    case chunkTooLarge(operationID: OperationID, streamID: StreamID, byteCount: Int)

    /// 流未由宿主分配（流由宿主分配并随调用授权，插件不能自行声明任意流）。
    case streamNotAllocated(operationID: OperationID, streamID: StreamID)

    /// 流已结束（已完成或正在收尾，拒绝继续追加正文）。
    case streamClosed(operationID: OperationID, streamID: StreamID)

    /// 跨操作越权：流归属于 `ownerOperationID`，调用方声称
    /// `claimedOperationID`。
    case crossOperationAccess(
        streamID: StreamID, claimedOperationID: OperationID, ownerOperationID: OperationID
    )

    /// 完成校验失败：声明的 `lastSeq` 与实际收到的最后一个序号不一致。
    case lastSeqMismatch(
        operationID: OperationID, streamID: StreamID,
        deliveredLastSeq: Int64, declaredLastSeq: Int64
    )

    /// 映射到公开 `PluginError`（第 12 节 kind；副作用事实 none，
    /// 重试建议 never——序号/配额/越权错误重放同请求没有意义）。
    public var pluginError: PluginError {
        switch self {
        case .duplicateSequence(let operationID, let streamID, let seq):
            return PluginError.invalidState(
                "流式正文序号重复（streamID: \(streamID.rawValue), seq: \(seq)），重复片段一律拒绝",
                operationID: operationID
            )
        case .skippedSequence(let operationID, let streamID, let expectedSeq, let actualSeq):
            return PluginError.invalidState(
                "流式正文跳号（streamID: \(streamID.rawValue), "
                    + "期望序号 \(expectedSeq), 实际序号 \(actualSeq)），跳号一律拒绝",
                operationID: operationID
            )
        case .chunkTooLarge(let operationID, let streamID, let byteCount):
            return PluginError.quotaExceeded(
                "流块 \(byteCount) 字节超过单块上限 "
                    + "\(ProtocolQuotas.maxStreamChunkBytes) UTF-8 字节（streamID: \(streamID.rawValue)）",
                operationID: operationID
            )
        case .streamNotAllocated(let operationID, let streamID):
            return PluginError.invalidState(
                "流未由宿主分配，拒绝追加正文：\(streamID.rawValue)",
                operationID: operationID
            )
        case .streamClosed(let operationID, let streamID):
            return PluginError.invalidState(
                "流已结束，拒绝继续追加：\(streamID.rawValue)",
                operationID: operationID
            )
        case .crossOperationAccess(let streamID, let claimedOperationID, let ownerOperationID):
            return PluginError.permissionDenied(
                "流 \(streamID.rawValue) 归属操作 \(ownerOperationID.rawValue)，"
                    + "拒绝跨操作越权访问",
                operationID: claimedOperationID
            )
        case .lastSeqMismatch(
            let operationID, let streamID, let deliveredLastSeq, let declaredLastSeq
        ):
            return PluginError.invalidState(
                "完成校验失败（streamID: \(streamID.rawValue)）：声明 lastSeq "
                    + "\(declaredLastSeq) 与实际收到的最后序号 \(deliveredLastSeq) 不一致，"
                    + "拒绝提交",
                operationID: operationID
            )
        }
    }

    public var description: String { pluginError.description }
}
