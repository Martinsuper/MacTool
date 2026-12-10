//
// TranslationCanonicalVectors.swift
// MacTool 插件平台 · ServiceContracts 模块
//
// 规范向量（T29-02）：完整请求、流式分片收敛与断流未完成。
// 向量字符串与同名工厂构造必须逐字节对应（测试以 JSONValue 相等断言）。
//

import CoreTypes
import Foundation

/// 翻译规范向量（T29-02）：完整请求、流式分片收敛到完成、
/// 断流未完成各一份。
public enum TranslationCanonicalVectors {
    /// 完整（非流式）请求：英文自动检测源语言（nil）→ 中文。
    public static func completeRequest() throws -> TranslationRequest {
        try TranslationRequest(
            sourceText: "Hello, world.",
            sourceLanguage: nil,
            targetLanguage: "zh",
            domainHint: nil,
            terminologyHints: [],
            isStreaming: false
        )
    }

    public static let completeRequestJSON = """
        {"isStreaming":false,"sourceText":"Hello, world.",\
        "targetLanguage":"zh","terminologyHints":[]}
        """

    /// 流式分片：两帧，第一帧非终、第二帧终帧带尾片。
    public static func streamingChunks() throws -> [TranslationDeltaChunk] {
        try [
            TranslationDeltaChunk(seq: 1, deltaText: "你好，", isFinal: false),
            TranslationDeltaChunk(seq: 2, deltaText: "世界。", isFinal: true)
        ]
    }

    public static let streamingChunksJSON = """
        [{"deltaText":"你好，","isFinal":false,"seq":1},\
        {"deltaText":"世界。","isFinal":true,"seq":2}]
        """

    /// 流式收敛后的完成响应：拼接文本与 `lastSeq = 2`。
    public static func completedResponse() throws -> TranslationResponse {
        let assembly = try TranslationDeltaChunk.assemble(streamingChunks())
        return try TranslationResponse(
            assembling: assembly,
            detectedSourceLanguage: "en"
        )
    }

    public static let completedResponseJSON = """
        {"completionStatus":"completed","detectedSourceLanguage":"en",\
        "lastSeq":2,"translatedText":"你好，世界。"}
        """

    /// 断流未完成响应：只收到一帧即断开，保留部分译文并明确未完成。
    public static func incompleteResponse() throws -> TranslationResponse {
        try TranslationResponse(
            translatedText: "你好，",
            detectedSourceLanguage: "en",
            completionStatus: .incomplete,
            incompleteReason: .disconnected,
            lastSeq: 1
        )
    }

    public static let incompleteResponseJSON = """
        {"completionStatus":"incomplete","detectedSourceLanguage":"en",\
        "incompleteReason":"disconnected","lastSeq":1,"translatedText":"你好，"}
        """
}
