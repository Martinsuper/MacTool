//
// InMemoryRPCTransportPair.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 内存双向管道传输（测试与进程内插件复用；docs/plugin-sdk-protocol.md
// 第 6 节）：两个端点互为对端，write 直接把字节块投递到对端读缓冲，
// read 按到达序取出；EOF/关闭语义与真实字节流一致：
// - close()：全双工断开（双方读侧 EOF、双方写侧失效），幂等；
// - deliverEOF()：仅令本端读侧结束（模拟对端突然消失/线路断裂），
//   供断线唤醒测试与诊断使用；
// - deliverRawBytes(_:)：绕过对端直接向本端读缓冲注入字节（帧层污染、
//   重复/未知响应等负例注入）；
// - writeGate：写出门闸钩子（如 TaskBarrier），用于把出站泵阻塞在
//   sink 内，验证控制优先排水与业务队列背压；
// - 挂起的 read 可被任务取消确定性唤醒（抛 CancellationError）。
//

import Foundation

/// 内存双向管道：local 与 remote 两个端点交叉相连。
public final class InMemoryRPCTransportPair: @unchecked Sendable {
    /// 本端（如宿主侧）。
    public let local: InMemoryRPCTransportEndpoint
    /// 对端（如插件侧）。
    public let remote: InMemoryRPCTransportEndpoint

    /// 公开构造：两端点已互连。
    public init() {
        let local = InMemoryRPCTransportEndpoint(label: "local")
        let remote = InMemoryRPCTransportEndpoint(label: "remote")
        local.attach(peer: remote)
        remote.attach(peer: local)
        self.local = local
        self.remote = remote
    }
}

/// 内存传输端点：RPCFrameTransport 的进程内实现。
public final class InMemoryRPCTransportEndpoint: RPCFrameTransport, @unchecked Sendable {
    private let label: String
    private let lock = NSLock()
    private var buffer: [Data] = []
    private var waiters: [ReadWaiter] = []
    private var eof = false
    private var writeClosed = false
    private var tornDown = false
    private var peer: InMemoryRPCTransportEndpoint?
    private var gate: (@Sendable () async throws -> Void)?

    private struct ReadWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Data?, Error>
    }

    /// 公开构造（一般经 InMemoryRPCTransportPair 获得）。
    public init(label: String = "endpoint") {
        self.label = label
    }

    // MARK: 测试/诊断钩子

    /// 写出门闸（async throws）；每次 write 先过门闸再投递对端。
    /// 用于测试把出站泵阻塞在 sink 内（nil 表示直通）。
    public var writeGate: (@Sendable () async throws -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return gate
        }
        set {
            lock.lock()
            gate = newValue
            lock.unlock()
        }
    }

    /// 本端读侧是否已结束（EOF 或已断开）。
    public var isEOF: Bool {
        lock.lock(); defer { lock.unlock() }
        return eof
    }

    /// 本端是否已全双工断开。
    public var isTornDown: Bool {
        lock.lock(); defer { lock.unlock() }
        return tornDown
    }

    // MARK: RPCFrameTransport

    public func read() async throws -> Data? {
        while true {
            let waiterID = UUID()
            let resumed: Data? = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                    lock.lock()
                    if let chunk = buffer.first {
                        buffer.removeFirst()
                        lock.unlock()
                        continuation.resume(returning: chunk)
                        return
                    }
                    if eof || tornDown {
                        lock.unlock()
                        continuation.resume(returning: nil)
                        return
                    }
                    if Task.isCancelled {
                        lock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    waiters.append(ReadWaiter(id: waiterID, continuation: continuation))
                    lock.unlock()
                }
            } onCancel: { [weak self] in
                self?.cancelReadWaiter(id: waiterID)
            }
            // 挂起期间被唤醒为 EOF 时若缓冲仍有残留字节（极端交错），先排空
            if let chunk = resumed { return chunk }
            let hasBuffered = lock.withLock { !buffer.isEmpty && !tornDown }
            if !hasBuffered { return nil }
        }
    }

    public func write(_ data: Data) async throws {
        let currentGate = lock.withLock { gate }
        if let currentGate {
            try await currentGate()
        }
        let peerEndpoint = lock.withLock { peer }
        let writeSideClosed = lock.withLock { writeClosed || tornDown }
        guard let peerEndpoint, !writeSideClosed else {
            throw RPCChannelError.closed(.writeFailure)
        }
        // 对端投递（对端读侧已结束时以断线错误失败，写方据此统一断开）
        try peerEndpoint.receiveFromPeer(data)
    }

    public func close() async {
        teardown()
    }

    // MARK: 诊断/测试入口

    /// 仅令本端读侧结束（模拟对端消失）；不影响对端与写侧。
    public func deliverEOF() {
        lock.lock()
        eof = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.continuation.resume(returning: nil) }
    }

    /// 绕过对端直接向本端读缓冲注入字节（负例注入：帧污染、重复响应等）。
    public func deliverRawBytes(_ data: Data) {
        lock.lock()
        if eof || tornDown {
            lock.unlock()
            return
        }
        let waiter = waiters.isEmpty ? nil : waiters.removeFirst()
        if waiter == nil { buffer.append(data) }
        lock.unlock()
        waiter?.continuation.resume(returning: data)
    }

    // MARK: 内部

    fileprivate func attach(peer: InMemoryRPCTransportEndpoint) {
        lock.lock()
        self.peer = peer
        lock.unlock()
    }

    fileprivate func receiveFromPeer(_ data: Data) throws {
        lock.lock()
        if eof || tornDown {
            lock.unlock()
            throw RPCChannelError.closed(.transportEOF)
        }
        let waiter = waiters.isEmpty ? nil : waiters.removeFirst()
        if waiter == nil { buffer.append(data) }
        lock.unlock()
        waiter?.continuation.resume(returning: data)
    }

    /// 全双工断开（幂等）：双方读侧 EOF、写侧失效并解除互连。
    private func teardown() {
        let peerEndpoint: InMemoryRPCTransportEndpoint? = lock.withLock {
            guard !tornDown else { return nil }
            tornDown = true
            eof = true
            writeClosed = true
            let connected = peer
            peer = nil
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.continuation.resume(returning: nil) }
            return connected
        }
        if let peerEndpoint {
            peerEndpoint.teardown()
        }
    }

    private func cancelReadWaiter(id: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let waiter = waiters.remove(at: index)
        lock.unlock()
        waiter.continuation.resume(throwing: CancellationError())
    }
}
