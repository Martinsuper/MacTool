//
// RPCFrameTransport.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 双向 RPC 通道的字节流传输抽象（docs/plugin-sdk-protocol.md 第 6 节）：
// - 通道只依赖本协议，不关心底层是内存管道、Foundation.Pipe /
//   FileHandle 还是未来的 socket 适配器（T18 进程管理、T19 插件入口
//   直接复用）；
// - read 在 EOF 时返回 nil；write 交付任意切块字节（帧层由通道负责，
//   传输层不感知 Content-Length）；close 全双工关闭并幂等；
// - 实现方必须支持：并发安全的读写（各方向由调用方串行化：读只被
//   通道读循环调用、写只被出站泵任务调用）、关闭时唤醒挂起的 read。
//

import Foundation

/// 双向 RPC 字节流传输。
public protocol RPCFrameTransport: AnyObject, Sendable {
    /// 读取下一批到达字节；EOF 返回 nil；任务取消时抛 CancellationError。
    func read() async throws -> Data?
    /// 写出一段字节（写入失败抛错，通道据此以写端故障统一断开）。
    func write(_ data: Data) async throws
    /// 全双工关闭（幂等）：对端读侧收到 EOF，本端后续 write 抛错。
    func close() async
}
