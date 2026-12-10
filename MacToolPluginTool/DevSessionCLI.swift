//
// DevSessionCLI.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T37 CLI 接入（PackageTool 扩展，仅分发面）：dev <dir> 以生产会话
// （Foundation Process 控制器 + DispatchSource 监听 + 未配置原生重建器）
// 启动并阻塞等待 SIGINT/SIGTERM，信号到达后停会话并以 0 退出。
// 信号等待用 DispatchSource 信号源 + 信号量阻塞，不忙轮询；
// 会话启动失败映射为既有 PackageToolError 类别（不改变既有子命令语义）。

import Foundation

extension PackageTool {
    /// 创建生产开发会话（inProcess 在 CLI 默认装配下诚实拒绝，见重建器注释）。
    public func makeProductionDevSession(directory: URL) -> DevSession {
        DevSession(
            packageDirectory: directory,
            tool: self,
            controller: FoundationDevProcessController(),
            watcher: DispatchSourceDirectoryWatcher(directory: directory),
            rebuilder: UnconfiguredDevNativeRebuilder(),
            logStore: DevLogStore()
        )
    }

    /// dev 子命令的运行体：启动会话 → 打印启动摘要 → 等待终止信号 →
    /// 停会话 → 返回停止摘要（主入口据此以 0 退出）。
    /// 启动/校验失败映射为 PackageToolError，由主入口收敛为非零退出。
    public func runDevSession(directory: URL) throws -> String {
        let session = makeProductionDevSession(directory: directory)
        let record: DevActiveRecord
        do {
            record = try session.start()
        } catch let error as DevSessionError {
            throw Self.packageToolError(forDevError: error)
        } catch {
            throw PackageToolError.ioFailed("dev 会话启动失败")
        }
        let pidText = record.processIdentifier.map(String.init) ?? "-"
        print(
            "dev: started \(record.pluginID)@\(record.version) mode=\(record.executionMode) "
                + "generation=\(record.generation) pid=\(pidText)"
        )
        _ = Self.waitForTerminationSignal()
        session.stop()
        return "dev: stopped \(record.pluginID)@\(record.version) "
            + "generation=\(record.generation) switches=\(session.generationSwitchCount)"
    }

    /// 映射开发会话错误为既有结构化错误类别（不回显绝对路径）。
    static func packageToolError(forDevError error: DevSessionError) -> PackageToolError {
        switch error {
        case .alreadyActive:
            return .ioFailed("dev: alreadyActive")
        case .validationFailed(let category, let detail):
            return .invalidManifest("[\(category)] \(detail)")
        case .processStartFailed(let category, let detail):
            return .ioFailed("dev processStartFailed [\(category)] \(detail)")
        case .nativeRebuildFailed(let category, let detail):
            return .ioFailed("dev nativeRebuildFailed [\(category)] \(detail)")
        }
    }

    /// 阻塞等待 SIGINT/SIGTERM：先忽略默认处置，再装配 DispatchSource
    /// 信号源，任一信号到达即解除阻塞（不忙轮询），返回信号编号。
    static func waitForTerminationSignal() -> Int32 {
        let semaphore = DispatchSemaphore(value: 0)
        let receivedLock = NSLock()
        var receivedSignal: Int32 = 0
        _ = signal(SIGINT, SIG_IGN)
        _ = signal(SIGTERM, SIG_IGN)
        let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interruptSource.setEventHandler {
            receivedLock.lock()
            receivedSignal = SIGINT
            receivedLock.unlock()
            semaphore.signal()
        }
        let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminateSource.setEventHandler {
            receivedLock.lock()
            receivedSignal = SIGTERM
            receivedLock.unlock()
            semaphore.signal()
        }
        interruptSource.resume()
        terminateSource.resume()
        _ = semaphore.wait()
        interruptSource.cancel()
        terminateSource.cancel()
        receivedLock.lock()
        defer { receivedLock.unlock() }
        return receivedSignal
    }
}
