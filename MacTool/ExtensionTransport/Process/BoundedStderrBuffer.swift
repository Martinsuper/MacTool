//
// BoundedStderrBuffer.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Process
//
// 有界 stderr 捕获缓冲（docs/plugin-sdk-protocol.md 第 7、13 节，T18）：
// - 上限环形窗口：超出字节上限时丢弃最旧字节、只保留最新窗口，
//   绝不无界增长，也绝不与 stdout RPC 帧流混流（stderr 独立管道）；
// - 记账完整：totalReceived（累计收到的字节数）与 dropped（被丢弃的
//   最旧字节数）不受截断影响，超时/崩溃诊断可据此判断是否截断；
// - 线程安全：可能被 FileHandle.readabilityHandler 回调并发调用。
//

import Foundation
import PluginSDK

/// 有界 stderr 捕获缓冲：只保留最新字节窗口，总数受上限控制。
public final class BoundedStderrBuffer: @unchecked Sendable, CustomStringConvertible {
    /// 字节上限（构造后不变）。
    public let byteLimit: Int

    private let lock = NSLock()
    private var window = Data()
    private var totalReceivedBytes = 0
    private var droppedBytes = 0

    /// 公开构造：byteLimit 必须为正数。
    public init(byteLimit: Int) throws {
        guard byteLimit >= 1 else {
            throw ExternalProcessSpecError.stderrLimitNonPositive(byteLimit)
        }
        self.byteLimit = byteLimit
    }

    /// 追加一段 stderr 输出；超出上限时丢弃最旧字节、保留最新窗口。
    public func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        totalReceivedBytes += chunk.count
        var combined = window
        combined.append(chunk)
        if combined.count > byteLimit {
            let overflow = combined.count - byteLimit
            droppedBytes += overflow
            combined.removeFirst(overflow)
        }
        window = combined
    }

    /// 当前保留的最新窗口字节（≤ byteLimit）。
    public var currentData: Data {
        lock.lock()
        defer { lock.unlock() }
        return window
    }

    /// 当前保留的窗口字节数。
    public var currentByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return window.count
    }

    /// 累计接收的字节总数（含已丢弃的最旧字节）。
    public var totalReceivedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalReceivedBytes
    }

    /// 已被截断丢弃的最旧字节数（0 表示未截断）。
    public var droppedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedBytes
    }

    /// 是否发生过截断。
    public var isTruncated: Bool {
        droppedByteCount > 0
    }

    public var description: String {
        lock.lock()
        defer { lock.unlock() }
        return "BoundedStderrBuffer(limit: \(byteLimit), window: \(window.count), "
            + "received: \(totalReceivedBytes), dropped: \(droppedBytes))"
    }
}
