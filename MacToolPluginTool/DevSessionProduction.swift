//
// DevSessionProduction.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T37 生产缝隙实现（仅 Foundation/Dispatch）：
// - FoundationDevProcessController：以 Foundation Process 无 shell 直启
//   manifest 声明的入口可执行文件（参数逐条字面量传递、最小受控环境），
//   stderr 按行注入日志存储回调，stdout 仅排空防阻塞；按 PID 停止时
//   先 terminate、超时再 interrupt 并等待回收，不留僵尸进程；
// - DispatchSourceDirectoryWatcher：递归 DispatchSource 文件系统事件
//   监听（无忙轮询等待），事件到达时扫描比对快照后以相对路径集合回调；
// - UnconfiguredDevNativeRebuilder：CLI 默认原生重建器诚实拒绝（未配置），
//   绝不冒充重建成功；真实宿主重建由父终端在宿主侧装配后注入。

import Foundation

// MARK: - 生产进程控制器

/// 基于 Foundation Process 的进程控制器（无 shell、最小环境、stderr 行回调）。
public final class FoundationDevProcessController: DevProcessControlling, @unchecked Sendable {
    /// stderr 行切分缓冲：按字节累积、遇换行整行回调、EOF 冲刷余行。
    private final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [UInt8] = []

        func append(_ data: Data, emit: @escaping @Sendable (String) -> Void) {
            var lines: [String] = []
            lock.lock()
            pending.append(contentsOf: [UInt8](data))
            while let newlineIndex = pending.firstIndex(of: 10) {
                var lineBytes = pending[..<newlineIndex]
                pending.removeFirst(newlineIndex + 1)
                if lineBytes.last == 13 { lineBytes = lineBytes.dropLast() }
                if let line = String(bytes: lineBytes, encoding: .utf8) {
                    lines.append(line)
                } else {
                    // 非 UTF-8 行以空行占位：保持行序与行数，不臆测字节含义。
                    lines.append("")
                }
            }
            lock.unlock()
            for line in lines { emit(line) }
        }

        func flush(emit: @escaping @Sendable (String) -> Void) {
            lock.lock()
            let remaining = pending
            pending = []
            lock.unlock()
            guard !remaining.isEmpty else { return }
            if let text = String(bytes: remaining, encoding: .utf8) {
                emit(text)
            } else {
                // 非 UTF-8 残行以空串冲刷（与 append 行分支同一口径）。
                emit("")
            }
        }
    }

    private final class RunningProcess: @unchecked Sendable {
        let process: Process
        let lineBuffer: LineBuffer
        let exitedSemaphore = DispatchSemaphore(value: 0)

        init(process: Process, lineBuffer: LineBuffer) {
            self.process = process
            self.lineBuffer = lineBuffer
        }
    }

    private let lock = NSLock()
    private var running: [Int32: RunningProcess] = [:]

    public init() {}

    /// 无 shell 直启：executableURL 与参数逐条字面量传给 Foundation Process；
    /// 环境为最小受控集合（固定 PATH + HOME/TMPDIR 透传），不经任何 shell 拼接。
    public func launch(
        executableURL: URL,
        workingDirectory: URL,
        onLogLine: @escaping @Sendable (String) -> Void
    ) throws -> Int32 {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: executableURL.path, isDirectory: &isDirectory),
            !isDirectory.boolValue else {
            throw DevProcessLaunchError.entrypointMissing
        }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = []
        process.currentDirectoryURL = workingDirectory
        process.environment = Self.minimalEnvironment()

        let stderrPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = stdoutPipe
        stdoutPipe.fileHandleForReading.readabilityHandler = { _ in
            // stdout 为插件协议面，开发会话仅排空防子进程写阻塞，不入日志。
        }

        let lineBuffer = LineBuffer()
        let record = RunningProcess(process: process, lineBuffer: lineBuffer)
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                lineBuffer.flush(emit: onLogLine)
            } else {
                lineBuffer.append(data, emit: onLogLine)
            }
        }
        process.terminationHandler = { [weak self] finished in
            lineBuffer.flush(emit: onLogLine)
            if let self {
                self.lock.lock()
                self.running[finished.processIdentifier] = nil
                self.lock.unlock()
            }
            record.exitedSemaphore.signal()
        }
        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            throw DevProcessLaunchError.launchFailed("进程启动失败")
        }
        let pid = process.processIdentifier
        lock.lock()
        running[pid] = record
        lock.unlock()
        return pid
    }

    /// 按 PID 停止：terminate 后有界等待回收，未退出再 interrupt；不忙轮询。
    public func stop(processIdentifier pid: Int32) {
        lock.lock()
        let record = running[pid]
        lock.unlock()
        guard let record else { return }
        if record.process.isRunning {
            record.process.terminate()
            _ = record.exitedSemaphore.wait(timeout: .now() + 2)
            if record.process.isRunning {
                record.process.interrupt()
                _ = record.exitedSemaphore.wait(timeout: .now() + 2)
            }
        }
        lock.lock()
        running[pid] = nil
        lock.unlock()
    }

    public func isRunning(processIdentifier pid: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running[pid]?.process.isRunning ?? false
    }

    /// 最小受控环境：固定 PATH，仅 HOME/TMPDIR 从宿主透传。
    private static func minimalEnvironment() -> [String: String] {
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let hostEnvironment = ProcessInfo.processInfo.environment
        if let home = hostEnvironment["HOME"] { environment["HOME"] = home }
        if let temporary = hostEnvironment["TMPDIR"] { environment["TMPDIR"] = temporary }
        return environment
    }
}

// MARK: - DispatchSource 目录监听

/// 基于 DispatchSource 文件系统事件的目录监听（递归、事件驱动、无忙等）。
/// 每个目录一个文件系统对象源；任一源事件到达时全树扫描与上次快照比对，
/// 以相对路径集合回调，并同步增删子目录的监听源。
public final class DispatchSourceDirectoryWatcher: DevDirectoryWatching, @unchecked Sendable {
    private struct FileStamp: Equatable {
        let modificationTime: TimeInterval
        let size: Int64
        let isDirectory: Bool
    }

    private final class WatchEntry: @unchecked Sendable {
        let source: DispatchSourceFileSystemObject

        init(source: DispatchSourceFileSystemObject) {
            self.source = source
        }
    }

    /// 监听根目录。
    public let directory: URL

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var entries: [String: WatchEntry] = [:]
    private var snapshot: [String: FileStamp] = [:]
    private var changeHandler: (@Sendable (Set<String>) -> Void)?
    private var runningFlag = false

    public init(
        directory: URL,
        queue: DispatchQueue = DispatchQueue.global(qos: .utility)
    ) {
        self.directory = directory.standardizedFileURL
        self.queue = queue
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningFlag
    }

    public func start(onChange: @escaping @Sendable (Set<String>) -> Void) {
        lock.lock()
        if runningFlag {
            changeHandler = onChange
            lock.unlock()
            return
        }
        let scanned = scanTree()
        snapshot = scanned.stamps
        changeHandler = onChange
        runningFlag = true
        lock.unlock()
        syncWatchers(directories: scanned.directories)
    }

    /// 停止监听（幂等）：取消全部源（取消处理内关闭描述符），清快照。
    public func stop() {
        lock.lock()
        guard runningFlag || !entries.isEmpty else {
            lock.unlock()
            return
        }
        let current = entries
        entries = [:]
        snapshot = [:]
        changeHandler = nil
        runningFlag = false
        lock.unlock()
        for entry in current.values { entry.source.cancel() }
    }

    // MARK: 内部实现

    private func handleEvent() {
        lock.lock()
        guard runningFlag, let handler = changeHandler else {
            lock.unlock()
            return
        }
        let previous = snapshot
        lock.unlock()

        let scanned = scanTree()
        var changed = Set<String>()
        for (path, stamp) in scanned.stamps where previous[path] != stamp {
            changed.insert(path)
        }
        for path in previous.keys where scanned.stamps[path] == nil {
            changed.insert(path)
        }
        lock.lock()
        if runningFlag { snapshot = scanned.stamps }
        let stillRunning = runningFlag
        lock.unlock()
        syncWatchers(directories: scanned.directories)
        guard stillRunning, !changed.isEmpty else { return }
        handler(changed)
    }

    /// 全树扫描：相对路径 → 印记，并收集全部目录相对路径（含根 ""）。
    private func scanTree() -> (stamps: [String: FileStamp], directories: [String]) {
        var stamps: [String: FileStamp] = [:]
        var directories: [String] = [""]
        let rootPath = directory.path
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (stamps, directories)
        }
        while let url = enumerator.nextObject() as? URL {
            let absolutePath = url.path
            guard absolutePath.hasPrefix(rootPath + "/") else { continue }
            let relativePath = String(absolutePath.dropFirst(rootPath.count + 1))
            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
            )
            let isDirectory = values?.isDirectory ?? false
            let stamp = FileStamp(
                modificationTime: values?.contentModificationDate?.timeIntervalSince1970 ?? 0,
                size: Int64(values?.fileSize ?? 0),
                isDirectory: isDirectory
            )
            stamps[relativePath] = stamp
            if isDirectory { directories.append(relativePath) }
        }
        return (stamps, directories.sorted())
    }

    private func syncWatchers(directories: [String]) {
        lock.lock()
        guard runningFlag else {
            lock.unlock()
            return
        }
        let wanted = Set(directories)
        let stale = entries.filter { !wanted.contains($0.key) }
        for (relativePath, entry) in stale {
            entries[relativePath] = nil
            entry.source.cancel()
        }
        for relativePath in directories where entries[relativePath] == nil {
            let path = relativePath.isEmpty ? directory.path : directory.path + "/" + relativePath
            let descriptor = open(path, O_RDONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete, .attrib],
                queue: queue
            )
            let entry = WatchEntry(source: source)
            source.setEventHandler { [weak self] in
                self?.handleEvent()
            }
            source.setCancelHandler {
                close(descriptor)
            }
            entries[relativePath] = entry
            source.resume()
        }
        lock.unlock()
    }
}

// MARK: - 未配置原生重建器

/// CLI 默认原生重建器：诚实拒绝并明确类别，绝不冒充已重建宿主。
/// 真实重建需由宿主侧装配（构建并重启开发宿主）后经协议注入。
public final class UnconfiguredDevNativeRebuilder: DevNativeRebuilding, Sendable {
    public init() {}

    public func rebuild(packageDirectory: URL, pluginID: String) throws {
        throw DevNativeRebuildError.unconfigured
    }
}
