//
// ContentLengthFrameWriter.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Framing
//
// Content-Length 串行帧编码器（docs/plugin-sdk-protocol.md 第 6 节）：
// - encode 构造规范帧 `Content-Length: <body.count>\r\n\r\n` + 正文，
//   body.count 是 UTF-8 字节数；写入前校验正文非空且未超 maxBodyBytes；
// - ContentLengthFrameWriter 是 actor：write 方法体无挂起点、整帧在隔离域内
//   同步交给 sink，多任务并发提交时严格一帧接一帧完整输出、永不交错。
//   sink 必须是可发送的同步闭包（如 FileHandle.write 或线程安全缓冲追加），
//   不得在同步回调里回头调用本 writer 的隔离方法。
//

import Foundation
import PluginSDK

/// 串行 Content-Length 帧写入器（actor，天然串行化并发提交）。
public actor ContentLengthFrameWriter {
    /// 同步帧 sink：每次完整帧以单次 Data 调用交付，保证不交错的最小单位。
    public typealias Sink = @Sendable (Data) throws -> Void

    /// 帧正文字节上限，默认 ProtocolQuotas.maxFrameBytes。
    public let maxBodyBytes: Int

    private let sink: Sink
    private var writtenFrames = 0
    private var writtenBytes = 0

    /// 以同步 sink 与正文额度构造；额度在 encode/write 时校验（须为正数）。
    public init(
        maxBodyBytes: Int = ProtocolQuotas.maxFrameBytes,
        sink: @escaping Sink
    ) {
        self.maxBodyBytes = maxBodyBytes
        self.sink = sink
    }

    /// 已完整交付的帧数（诊断/测试）。
    public var writtenFrameCount: Int { writtenFrames }

    /// 已完整交付的帧总字节数（含帧头，诊断/测试）。
    public var writtenByteCount: Int { writtenBytes }

    /// 编码并串行写入一帧（正文为任意非空字节，上层负责保证是 UTF-8 JSON）。
    public func write(body: Data) throws {
        try writeEncoded(Self.encode(body: body, maxBodyBytes: maxBodyBytes))
    }

    /// 编码并串行写入一帧（字节数组）。
    public func write(body: [UInt8]) throws {
        try writeEncoded(Self.encode(body: body, maxBodyBytes: maxBodyBytes))
    }

    /// 编码并串行写入一帧（正文取字符串的 UTF-8 字节，长度为字节数非字符数）。
    public func write(body text: String) throws {
        try writeEncoded(Self.encode(body: text, maxBodyBytes: maxBodyBytes))
    }

    private func writeEncoded(_ frame: Data) throws {
        try sink(frame)
        writtenFrames += 1
        writtenBytes += frame.count
    }

    // MARK: 纯编码（同步上下文可用，无隔离状态）

    /// 把正文编码为规范帧；正文为空或超限时抛 FramingError，额度须为正数。
    public static func encode(
        body: Data,
        maxBodyBytes: Int = ProtocolQuotas.maxFrameBytes
    ) throws -> Data {
        try encode(body: Array(body), maxBodyBytes: maxBodyBytes)
    }

    /// 把正文编码为规范帧；正文为空或超限时抛 FramingError，额度须为正数。
    public static func encode(
        body: [UInt8],
        maxBodyBytes: Int = ProtocolQuotas.maxFrameBytes
    ) throws -> Data {
        try validateBody(bodyCount: body.count, maxBodyBytes: maxBodyBytes)
        var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        frame.append(contentsOf: body)
        return frame
    }

    /// 把字符串正文编码为规范帧（长度按 UTF-8 字节计）。
    public static func encode(
        body text: String,
        maxBodyBytes: Int = ProtocolQuotas.maxFrameBytes
    ) throws -> Data {
        try encode(body: Array(text.utf8), maxBodyBytes: maxBodyBytes)
    }

    private static func validateBody(bodyCount: Int, maxBodyBytes: Int) throws {
        if maxBodyBytes < 1 {
            throw FramingError.invalidLimits(field: "maxBodyBytes", value: maxBodyBytes)
        }
        if bodyCount == 0 { throw FramingError.emptyBody }
        if bodyCount > maxBodyBytes {
            throw FramingError.bodyTooLarge(byteCount: bodyCount, limit: maxBodyBytes)
        }
    }
}
