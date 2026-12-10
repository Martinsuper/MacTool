//
// ChunkedResourceError.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Chunked
//
// 分块资源通信的统一错误构造（docs/plugin-implementation-tasks.md T24；
// docs/plugin-sdk-protocol.md 第 11、12 节）：
// - 全部失败以 `PluginError` 的平台保留类别表达，不引入独立 Error 类型：
//   单块超限与并发窗口超限 → quotaExceeded（1007）；
//   坏 Base64、块摘要不符、偏移不连续、异内容重写与请求形态非法 →
//   invalidState（1001）；
// - `details` 只携带方向、额度、偏移等结构化诊断字段，不携带正文、
//   Base64 数据、文件私有路径或密钥；诊断通过 operationID 关联；
// - 解码失败的 `ProtocolDecodeError` 在边界处映射为结构化
//   `PluginError`，避免协议解码错误直接穿透到 RPC 适配层。
//

import Foundation
import PluginSDK

// MARK: - 错误构造

/// 分块资源通信错误构造：全部返回结构化 `PluginError`。
public enum ChunkedResourceError {
    // MARK: 额度

    /// 单块正文（Base64 解码后字节数）超过协商上限：
    /// 1.0 默认上限为 `ProtocolQuotas.maxChunkBytes`（256 KiB）。
    public static func chunkTooLarge(
        byteCount: Int, limit: Int, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.quotaExceeded(
            "资源分块 \(byteCount) 字节超过单块上限 \(limit) 字节",
            operationID: operationID,
            details: .object([
                "limit": .number(.int(Int64(limit))),
                "actual": .number(.int(Int64(byteCount)))
            ])
        )
    }

    /// 读取请求长度超过协商单块上限。
    public static func readLengthTooLarge(
        length: Int64, limit: Int, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.quotaExceeded(
            "读取长度 \(length) 超过单块上限 \(limit) 字节",
            operationID: operationID,
            details: .object([
                "limit": .number(.int(Int64(limit))),
                "actual": .number(.int(length))
            ])
        )
    }

    /// 同一资源与方向的在途块数达到额度上限：显式拒绝模式下立即返回，
    /// 排队模式下由调用方等待（门闩负责背压）。
    public static func inFlightLimitExceeded(
        direction: ChunkedTransferDirection,
        limit: Int,
        resourceID: ResourceID,
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.quotaExceeded(
            "资源 \(resourceID.rawValue) 的\(direction.displayName)在途块数已达上限 \(limit)",
            operationID: operationID,
            details: .object([
                "direction": .string(direction.rawValue),
                "limit": .number(.int(Int64(limit)))
            ])
        )
    }

    // MARK: 摘要与顺序

    /// 写入块摘要与解码正文不一致：拒绝写入，不落盘、不覆盖。
    public static func chunkDigestMismatch(
        resourceID: ResourceID, offset: Int64, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(
            "写入块 SHA-256 摘要与解码正文不一致，拒绝写入",
            operationID: operationID,
            details: .object([
                "offset": .number(.int(offset))
            ])
        )
    }

    /// 下载到的块摘要与服务端声明不一致：拒绝重组，避免拼接被篡改数据。
    public static func downloadChunkDigestMismatch(
        offset: Int64, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(
            "读取块 SHA-256 摘要与正文不一致，拒绝重组",
            operationID: operationID,
            details: .object([
                "offset": .number(.int(offset))
            ])
        )
    }

    /// 下载块长度与请求长度不一致（服务端返回短块或超块）。
    public static func downloadChunkLengthMismatch(
        offset: Int64, expected: Int64, actual: Int64,
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(
            "读取块长度与请求不一致：预期 \(expected) 字节，实际 \(actual) 字节",
            operationID: operationID,
            details: .object([
                "offset": .number(.int(offset)),
                "expected": .number(.int(expected)),
                "actual": .number(.int(actual))
            ])
        )
    }

    /// 下载结束标志不符合分片计划（非末块提前结束 / 末块未结束）。
    public static func downloadFinalFlagMismatch(
        offset: Int64, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(
            "读取块结束标志与分片计划不一致",
            operationID: operationID,
            details: .object([
                "offset": .number(.int(offset))
            ])
        )
    }

    /// 上传写入确认偏移与预期偏移不一致（服务端未按序提交）。
    public static func unexpectedCommittedOffset(
        expected: Int64, actual: Int64, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(
            "写入确认偏移与预期不一致：预期 \(expected)，实际 \(actual)",
            operationID: operationID,
            details: .object([
                "expected": .number(.int(expected)),
                "actual": .number(.int(actual))
            ])
        )
    }

    /// 下载目标接收器乱序写入（客户端按序重组失败）。
    public static func sinkOutOfOrder(
        expected: Int64, actual: Int64, operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.invalidState(
            "下载重组写入偏移乱序：预期 \(expected)，实际 \(actual)",
            operationID: operationID,
            details: .object([
                "expected": .number(.int(expected)),
                "actual": .number(.int(actual))
            ])
        )
    }

    // MARK: 解码与形态

    /// 把协议解码失败映射为结构化 `PluginError`（invalidState）。
    public static func malformedRequest(_ error: ProtocolDecodeError) -> PluginError {
        PluginError.invalidState(
            "资源分块请求参数不合法：\(error.description)",
            details: .object([
                "path": .string(error.path.description)
            ])
        )
    }

    /// 解码便利：`ProtocolDecodeError` 转为 invalidState，`PluginError`
    /// 原样重抛，其余错误折叠为不含敏感信息的 invalidState。
    public static func decode<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as PluginError {
            throw error
        } catch let error as ProtocolDecodeError {
            throw malformedRequest(error)
        } catch {
            throw PluginError.invalidState("资源分块请求解码失败")
        }
    }
}
