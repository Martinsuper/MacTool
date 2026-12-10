//
// TranslationStreamingAssembler.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Translation（T52）
//
// 流式组装核心（纯逻辑）：后端增量帧经契约既有组装口径装配——
// - 帧构造与连续性校验与 `TranslationDeltaChunk.assemble` 逐项同序：
//   先构造契约帧（序号 <1 / 非终帧空文本 / 超长按契约抛错），再按
//   "终帧后追加 → 序号回退/重复 → 跳号" 顺序判定（与契约 assemble 的循环
//   顺序完全一致）；任意拒绝不改变已组装状态，调用方不得继续追加；
// - 终点经契约 `TranslationDeltaChunk.assemble` 产出 `TranslationAssembly`，
//   组装文本/`lastSeq`/终帧可见性与契约口径完全一致（`lastSeq` 为最后一个
//   已交付序号，无帧为 0）；未见终帧即未完成，绝不冒充完整译文；
// - 非流式形态不走本组装器（无流式帧时以完整译文给出、`lastSeq = 0`，
//   不伪造增量序号——见 AppleTranslationProvider 的非流式路径注释）。
//

import Foundation
import PluginSDK

/// 流式组装器：逐帧接收后端帧，维护连续性状态并产出契约组装结果。
/// 单实例单次使用（引用语义便于 emit 闭包持有），无 IO、无时钟依赖；
/// 测试以假帧序列直接驱动。
public final class TranslationStreamAssembler: @unchecked Sendable {
    /// 已接受帧数。
    public private(set) var chunkCount: Int = 0
    /// 按序拼接的组装文本（终帧未到时只是部分译文）。
    public private(set) var text: String = ""
    /// 最后一个已接受帧的序号；无帧时为 0。
    public private(set) var lastSeq: Int = 0
    /// 是否已见到终帧。
    public private(set) var sawFinalChunk: Bool = false

    /// 已接受的契约增量帧（供终点复用契约 assemble 批量复核）。
    private var chunks: [TranslationDeltaChunk] = []
    /// 期望的下一个序号（契约口径从 1 起）。
    private var expectedSeq = 1

    /// 公开构造：空组装起点（无帧、`lastSeq == 0`、未见终帧）。
    public init() {}

    /// 是否尚未接受任何帧（零译文判定依据：无帧即无部分译文可保留）。
    public var isEmpty: Bool { chunkCount == 0 }

    /// 追加一帧后端帧：依次按契约口径判定帧本身合法性与连续性；
    /// 任一拒绝抛 `TranslationContractError` 且不改变已组装状态。
    public func append(_ frame: TranslationBackendFrame) throws {
        // 1) 帧本身合法性：与组装前构造契约帧的校验完全一致
        //    （序号 <1、非终帧空文本、单帧超长）。
        let chunk = try TranslationDeltaChunk(
            seq: frame.seq, deltaText: frame.deltaText, isFinal: frame.isFinal)
        // 2) 连续性：顺序与契约 `assemble` 循环体逐项对齐。
        if sawFinalChunk { throw TranslationContractError.chunkAfterFinal }
        if chunk.seq < expectedSeq {
            throw TranslationContractError.duplicateOrOutOfOrderSequence(chunk.seq)
        }
        if chunk.seq > expectedSeq {
            throw TranslationContractError.sequenceGap(
                expected: expectedSeq, actual: chunk.seq)
        }
        // 3) 接受：拼接文本并推进期望序号。
        text += chunk.deltaText
        chunks.append(chunk)
        chunkCount += 1
        lastSeq = chunk.seq
        sawFinalChunk = chunk.isFinal
        expectedSeq += 1
    }

    /// 终点：经契约组装口径复核并产出 `TranslationAssembly`
    /// （调用时机不限：断流后以当前已接受帧收尾同样成立，未见终帧时
    /// 调用方必须按 incomplete 处理，见 Provider 后处理）。
    public func assembly() throws -> TranslationAssembly {
        try TranslationDeltaChunk.assemble(chunks)
    }
}
