//
// MCPProxyCLI.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// 统一 MCP 网关 stdio 代理（docs/unified-ts-plugin-platform-design.md 第 6 节）：
// - `mactool-plugin mcp [--socket <path>]`：逐行读取 stdin 的 JSON-RPC
//   请求转发至 Unix Socket，响应原样逐行写 stdout；stdout 严格纯净，
//   一切诊断只写 stderr；
// - runCLI 入口：SIGPIPE 忽略 + 父进程看门狗（5 秒轮询 getppid 变化
//   自动退出），转发结束后直接退出进程——绝不返回 PackageTool.run，
//   从而使 MacToolPluginToolMain 的 print(summary) 不可能污染 stdout；
// - runProxy(socketPath:input:output:) 为可单测的同步转发核心：客户端
//   方向在调用线程逐行上行，服务端方向在独立线程逐行下行，stdin EOF
//   后半关闭 socket 写端，待服务端关闭下行后整体返回。
//

import Darwin
import Foundation

/// MCP 代理错误：类别稳定，不回显 socket 路径与请求正文。
public enum MCPProxyError: Error, Sendable, Equatable, CustomStringConvertible {
    /// socket 路径超过 sun_path 上限。
    case socketPathTooLong
    /// 连接 Unix Socket 失败（载荷为 errno）。
    case connectFailed(errno: Int32)
    /// 写入失败（对端关闭或 fd 错误）。
    case writeFailed
    /// 读取失败（非 EOF 的 fd 错误，载荷为 errno）。
    case readFailed(errno: Int32)

    public var description: String {
        switch self {
        case .socketPathTooLong:
            return "socket 路径过长"
        case .connectFailed(let errno):
            return "连接 MCP 网关失败（errno \(errno)）"
        case .writeFailed:
            return "写入失败（对端已关闭）"
        case .readFailed(let errno):
            return "读取失败（errno \(errno)）"
        }
    }
}

/// 按行切分累积器：字节分块喂入，整行逐条产出；超限行整行丢弃
/// 直至下个换行（防无界内存增长，与网关服务端同上限口径）。
private struct MCPProxyLineSplitter {
    static let maxLineBytes = 4 * 1024 * 1024

    private var buffer: [UInt8] = []
    private var discarding = false

    mutating func append(_ bytes: [UInt8]) -> [[UInt8]] {
        buffer.append(contentsOf: bytes)
        var lines: [[UInt8]] = []
        while let newlineIndex = buffer.firstIndex(of: 10) {
            var line = buffer[..<newlineIndex]
            buffer.removeFirst(newlineIndex + 1)
            if line.last == 13 {
                line = line.dropLast()
            }
            if discarding {
                discarding = false
                continue
            }
            if line.count <= Self.maxLineBytes {
                lines.append([UInt8](line))
            }
        }
        if buffer.count > Self.maxLineBytes {
            buffer.removeAll(keepingCapacity: true)
            discarding = true
        }
        return lines
    }

    /// EOF 时 flush 残余无换行行（非空且未处于丢弃状态才产出）。
    mutating func finish() -> [UInt8]? {
        guard !discarding, !buffer.isEmpty else {
            buffer.removeAll()
            discarding = false
            return nil
        }
        var line = buffer[...]
        buffer.removeAll()
        if line.last == 13 {
            line = line.dropLast()
        }
        return [UInt8](line)
    }
}

extension PackageTool {
    /// 解析 `mcp` 子命令参数（实现置于 MCPProxyCLI，避免 PackageTool
    /// 主类型体继续膨胀；parseArguments 的 mcp 分支转发至此）。
    static func parseMCPArguments(_ rest: [String]) throws -> PackageToolCommand {
        if rest.count == 1, rest[0] == "--help" || rest[0] == "help" || rest[0] == "-h" {
            return .help
        }
        var socketPath: String?
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--socket" {
                guard socketPath == nil else {
                    throw PackageToolError.argumentError("--socket 参数重复")
                }
                guard index + 1 < rest.count, !rest[index + 1].isEmpty,
                    !rest[index + 1].hasPrefix("-") else {
                    throw PackageToolError.argumentError("--socket 缺少参数值")
                }
                socketPath = rest[index + 1]
                index += 2
            } else if argument.hasPrefix("--socket=") {
                guard socketPath == nil else {
                    throw PackageToolError.argumentError("--socket 参数重复")
                }
                let value = String(argument.dropFirst("--socket=".count))
                guard !value.isEmpty, !value.hasPrefix("-") else {
                    throw PackageToolError.argumentError("--socket 参数值非法")
                }
                socketPath = value
                index += 1
            } else {
                throw PackageToolError.argumentError("mcp 含未知参数")
            }
        }
        return .mcp(socketPath: socketPath)
    }
}

/// MCP stdio 代理：参数解析、双向逐行转发与 CLI 退出入口。
public enum MCPProxyCLI {
    /// 缺省 socket 路径：~/Library/Application Support/MacTool-Data/mcp.sock。
    public static func defaultSocketPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTool-Data/mcp.sock")
            .path
    }

    /// CLI 入口（永不返回）：忽略 SIGPIPE、装配父进程看门狗后同步转发
    /// 标准输入/输出，结束直接退出进程（0 成功 / 1 转发失败），诊断仅
    /// 写 stderr，保证 PackageTool.run 的摘要打印不会污染 stdout。
    public static func runCLI(socketPath: String?) -> Never {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        startParentWatchdog()
        let resolvedPath = socketPath ?? defaultSocketPath()
        do {
            try runProxy(
                socketPath: resolvedPath,
                input: .standardInput,
                output: .standardOutput
            )
            Darwin.exit(0)
        } catch {
            FileHandle.standardError.write(
                Data("mcp: \(error)\n".utf8)
            )
            Darwin.exit(1)
        }
    }

    /// 父进程看门狗：每 5 秒轮询 getppid，父进程被替换（回到回收进程）
    /// 时写诊断并退出自身，避免 MCP 客户端整体退出后代理成孤儿常驻。
    static func startParentWatchdog(intervalSeconds: UInt32 = 5) {
        let initialParent = Darwin.getppid()
        DispatchQueue.global(qos: .utility).async {
            while true {
                Thread.sleep(forTimeInterval: TimeInterval(max(1, intervalSeconds)))
                guard Darwin.getppid() == initialParent else {
                    FileHandle.standardError.write(
                        Data("mcp: parent process exited, terminating\n".utf8)
                    )
                    Darwin.exit(0)
                }
            }
        }
    }

    /// 同步双向逐行转发 stdin→socket→stdout，直到 stdin EOF 且服务端
    /// 关闭下行后返回。input/output 可注入管道句柄供单测（本函数不
    /// 关闭调用方句柄，socket fd 由本函数管理）。
    public static func runProxy(
        socketPath: String,
        input: FileHandle,
        output: FileHandle
    ) throws {
        let socketFD = try connectUnixSocket(path: socketPath)
        defer { Darwin.close(socketFD) }
        let outputFD = output.fileDescriptor

        let downstreamDone = DispatchSemaphore(value: 0)
        let downstreamErrorBox = ProxyErrorBox()
        // 下行线程：socket → output（逐行原样；写失败只标记不抛到主线程）。
        DispatchQueue.global(qos: .userInitiated).async {
            downstreamErrorBox.error = forwardSocketToOutput(socketFD: socketFD, outputFD: outputFD)
            downstreamDone.signal()
        }

        // 上行：stdin 逐行 → socket。EOF（或读错）后冲刷残余行并半关闭写端。
        var splitter = MCPProxyLineSplitter()
        var upstreamError: MCPProxyError?
        forwarding: while true {
            switch readChunk(input.fileDescriptor) {
            case .chunk(let bytes):
                for line in splitter.append(bytes) where upstreamError == nil {
                    if !writeLine(socketFD, line) {
                        upstreamError = .writeFailed
                        break forwarding
                    }
                }
            case .endOfFile:
                if let residual = splitter.finish(), upstreamError == nil,
                    !writeLine(socketFD, residual) {
                    upstreamError = .writeFailed
                }
                break forwarding
            case .failed(let errno):
                upstreamError = .readFailed(errno: errno)
                break forwarding
            }
        }
        _ = Darwin.shutdown(socketFD, SHUT_WR)
        _ = downstreamDone.wait()

        if let upstreamError {
            throw upstreamError
        }
        if let downstreamError = downstreamErrorBox.error {
            throw downstreamError
        }
    }

    /// 下行转发：socket 逐行 → output fd；EOF 冲刷残余行后正常结束。
    private static func forwardSocketToOutput(
        socketFD: Int32, outputFD: Int32
    ) -> MCPProxyError? {
        var splitter = MCPProxyLineSplitter()
        while true {
            switch readChunk(socketFD) {
            case .chunk(let bytes):
                for line in splitter.append(bytes) {
                    guard writeLineToFD(outputFD, line) else {
                        return .writeFailed
                    }
                }
            case .endOfFile:
                if let residual = splitter.finish(), !writeLineToFD(outputFD, residual) {
                    return .writeFailed
                }
                return nil
            case .failed(let errno):
                return .readFailed(errno: errno)
            }
        }
    }

    private enum ChunkRead {
        case chunk([UInt8])
        case endOfFile
        case failed(errno: Int32)
    }

    private static func readChunk(_ fd: Int32) -> ChunkRead {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buffer.withUnsafeMutableBufferPointer { pointer in
                Darwin.read(fd, pointer.baseAddress, pointer.count)
            }
            if count > 0 {
                return .chunk(Array(buffer[..<count]))
            }
            if count == 0 {
                return .endOfFile
            }
            let errorNumber = Darwin.errno
            if errorNumber == EINTR {
                continue
            }
            return .failed(errno: errorNumber)
        }
    }

    /// 写一行（自动补换行）到 socket；失败返回 false。
    private static func writeLine(_ fd: Int32, _ line: [UInt8]) -> Bool {
        writeLineToFD(fd, line)
    }

    private static func writeLineToFD(_ fd: Int32, _ line: [UInt8]) -> Bool {
        var bytes = line
        bytes.append(10)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBufferPointer { pointer in
                Darwin.write(fd, pointer.baseAddress?.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0, Darwin.errno == EINTR {
                continue
            }
            return false
        }
        return true
    }

    /// 连接 Unix Socket（path 长度受 sun_path 上限约束）。
    private static func connectUnixSocket(path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < pathCapacity else {
            throw MCPProxyError.socketPathTooLong
        }
        withUnsafeMutableBytes(of: &address) { raw in
            let pathOffset = raw.count - pathCapacity
            for (index, byte) in bytes.enumerated() {
                raw[pathOffset + index] = byte
            }
            raw[pathOffset + bytes.count] = 0
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCPProxyError.connectFailed(errno: Darwin.errno)
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.connect(fd, rebound, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let errorNumber = Darwin.errno
            Darwin.close(fd)
            throw MCPProxyError.connectFailed(errno: errorNumber)
        }
        return fd
    }
}

/// 下行线程错误暂存盒（信号量同步的 happens-before）。
private final class ProxyErrorBox: @unchecked Sendable {
    var error: MCPProxyError?
}
