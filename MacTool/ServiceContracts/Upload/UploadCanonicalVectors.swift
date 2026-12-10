//
// UploadCanonicalVectors.swift
// MacTool 插件平台 · ServiceContracts 模块
//
// 规范向量（T29-03）：请求、成功与结果未知（假端点）。
// 向量字符串与同名工厂构造必须逐字节对应（测试以 JSONValue 相等断言）。
//

import CoreTypes
import Foundation

/// 上传规范向量（T29-03）：成功与结果未知各一份（假端点）。
public enum UploadCanonicalVectors {
    public static let canonicalSHA256 =
        "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

    /// 请求向量：资源句柄 + 对象键 + 账户引用（无明文密钥）。
    public static func request() throws -> UploadRequest {
        try UploadRequest(
            resourceID: ResourceID("res-upload-1"),
            objectKey: "screenshots/2026-12-10/hello.png",
            mimeType: "image/png",
            sha256: canonicalSHA256,
            byteLength: 1024,
            accountRef: "cfg-amazon-s3-main"
        )
    }

    public static let requestJSON = """
        {"accountRef":"cfg-amazon-s3-main","byteLength":1024,\
        "mimeType":"image/png","objectKey":"screenshots/2026-12-10/hello.png",\
        "resourceID":"res-upload-1",\
        "sha256":"9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"}
        """

    /// 成功向量：假端点 `.invalid`，远端已确认提交。
    public static func success() throws -> UploadSuccessResponse {
        try UploadSuccessResponse(
            objectKey: "screenshots/2026-12-10/hello.png",
            objectID: "bucket-mactool-test/screenshots/2026-12-10/hello.png",
            accessURL: "https://storage.example.invalid/bucket-mactool-test/screenshots/2026-12-10/hello.png",
            sha256: canonicalSHA256,
            historyHint: try UploadHistoryHint(dedupeKey: "upload-op-1")
        )
    }

    public static let successJSON = """
        {"accessURL":"https://storage.example.invalid/bucket-mactool-test/\
        screenshots/2026-12-10/hello.png",\
        "historyHint":{"dedupeKey":"upload-op-1"},\
        "objectID":"bucket-mactool-test/screenshots/2026-12-10/hello.png",\
        "objectKey":"screenshots/2026-12-10/hello.png",\
        "sha256":"9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",\
        "sideEffectOutcome":"committed"}
        """

    /// 结果未知向量：连接丢失，明确禁止自动重放。
    public static func unknown() throws -> UploadUnknownResponse {
        try UploadUnknownResponse(
            objectKey: "screenshots/2026-12-10/hello.png",
            remoteObjectIDIfKnown: nil,
            unknownReason: .connectionLost
        )
    }

    public static let unknownJSON = """
        {"allowsAutomaticReplay":false,"objectKey":"screenshots/2026-12-10/hello.png",\
        "retryAdvice":"never","sideEffectOutcome":"unknown","unknownReason":"connectionLost"}
        """
}
