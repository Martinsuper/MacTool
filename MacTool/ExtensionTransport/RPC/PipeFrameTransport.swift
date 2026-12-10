//
// PipeFrameTransport.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 基于Foundation.Pipe / FileHandle 的真实字节流传输（T18 进程管理、
// T19 外部插件入口接入；docs/plugin-sdk-protocol.md 第 6 节）：
// - 一个端点 = 读句柄 + 写句柄；全双工连接需要两条交叉的管道
//   （A 读 ← B 写，B 读 ← A 写），见 `makeCrossedPair`；
// - read 由专用串行队列上的阻塞错误返回式读取泵供数：挂起的 read
//   在字节到达或 EOF 时被确定性唤醒，任务取消时立即抛
//   CancellationError（不依赖真实睡眠）；
// - write 经同一队列串行执行（try write(contentsOf:)），失败抛结构化
//   写端故障，通道据此统一断开；
// - close() 幂等关闭两个句柄、唤醒全部挂起 read 为 EOF，并使后续
//   write 失败。
//

import Darwin
import Foundation

/// Pipe/FileHandle 字节流传输端点。
public final class PipeFrameTransport: RPCFrameTransport, @unchecked Sendable {
    private let readHandle: FileHandle
    private let writeHandle: FileHandle
    private let queue = DispatchQueue(label: "com.mactool.extension-transport.pipe.read")
    private let writeQueue = DispatchQueue(label: "com.mactool.extension-transport.pipe.write")

    private let lock = NSLock()
    private var buffer: [Data] = []
    private var waiters: [ReadWaiter] = []
    private var eof = false
    private var pumpScheduled = false
    private var closed = false

    private struct ReadWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Data?, Error>
    }

    /// 以现成句柄构造（读/写可指向不同管道，形成全双工交叉）。
    public init(readHandle: FileHandle, writeHandle: FileHandle) {
        self.readHandle = readHandle
        self.writeHandle = writeHandle
    }

    /// 以单条管道构造（单向：读与写同管道；全双工请用 makeCrossedPair）。
    public convenience init(pipe: Pipe) {
        self.init(readHandle: pipe.fileHandleForReading, writeHandle: pipe.fileHandleForWriting)
    }

    /// 两条交叉管道组成的一条全双工传输对：(端点 A, 端点 B)。
    /// A.read ← pipeForBToA（B 写）；B.read ← pipeForAToB（A 写）。
    public static func makeCrossedPair() throws -> (PipeFrameTransport, PipeFrameTransport) {
        let pipeForAToB = Pipe()
        let pipeForBToA = Pipe()
        let endpointA = PipeFrameTransport(
            readHandle: pipeForBToA.fileHandleForReading,
            writeHandle: pipeForAToB.fileHandleForWriting
        )
        let endpointB = PipeFrameTransport(
            readHandle: pipeForAToB.fileHandleForReading,
            writeHandle: pipeForBToA.fileHandleForWriting
        )
        return (endpointA, endpointB)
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
                    if eof || closed {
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
                    schedulePumpLocked()
                    lock.unlock()
                }
            } onCancel: { [weak self] in
                self?.cancelReadWaiter(id: waiterID)
            }
            if let chunk = resumed { return chunk }
            let hasBuffered = lock.withLock { !buffer.isEmpty && !closed }
            if !hasBuffered { return nil }
        }
    }

    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: RPCChannelError.closed(.writeFailure))
                    return
                }
                if self.isClosed() {
                    continuation.resume(throwing: RPCChannelError.closed(.writeFailure))
                    return
                }
                do {
                    try self.writeHandle.write(contentsOf: data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: RPCChannelError.closed(.writeFailure))
                }
            }
        }
    }

    public func close() async {
        let pending: [ReadWaiter] = lock.withLock {
            guard !closed else { return [] }
            closed = true
            eof = true
            pumpScheduled = false
            let drained = waiters
            waiters.removeAll()
            return drained
        }
        readHandle.closeFile()
        writeHandle.closeFile()
        for waiter in pending { waiter.continuation.resume(returning: nil) }
    }

    // MARK: 内部

    private func isClosed() -> Bool {
        lock.withLock { closed }
    }

    /// 有挂起 read 且泵未在途时，调度一次阻塞读取（专用串行队列）。
    private func schedulePumpLocked() {
        guard !pumpScheduled, !eof, !closed else { return }
        pumpScheduled = true
        queue.async { [weak self] in
            self?.pumpOnce()
        }
    }

    private func pumpOnce() {
        guard !isClosed() else {
            clearPumpFlag()
            return
        }
        // 以 POSIX read 替代 availableData：close() 并发关闭读端句柄时，
        // availableData 会在已关闭句柄上抛 NSFileHandleOperationException
        // 导致进程崩溃（Swift 无法捕获 ObjC 异常）；readData(ofLength:)
        // 又会等待填满缓冲区而延迟小帧交付。read 与 availableData 同为
        // 「返回当前可用字节」语义且错误以 -1 返回，统一按 EOF 收敛裁决。
        let fd = readHandle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count: Int = buffer.withUnsafeMutableBufferPointer { pointer in
            var result = Darwin.read(fd, pointer.baseAddress, pointer.count)
            while result == -1 && errno == EINTR {
                result = Darwin.read(fd, pointer.baseAddress, pointer.count)
            }
            return result
        }
        let data = count > 0 ? Data(buffer.prefix(count)) : Data()
        deliverPumpData(data)
    }

    private func deliverPumpData(_ data: Data) {
        lock.lock()
        pumpScheduled = false
        if closed {
            lock.unlock()
            return
        }
        if data.isEmpty {
            // EOF（对端关闭写端）
            eof = true
            let drained = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in drained { waiter.continuation.resume(returning: nil) }
            return
        }
        let waiter = waiters.isEmpty ? nil : waiters.removeFirst()
        if waiter == nil { buffer.append(data) }
        let hasMoreWaiters = !waiters.isEmpty
        if hasMoreWaiters { schedulePumpLocked() }
        lock.unlock()
        waiter?.continuation.resume(returning: data)
    }

    private func clearPumpFlag() {
        lock.lock()
        pumpScheduled = false
        lock.unlock()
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
