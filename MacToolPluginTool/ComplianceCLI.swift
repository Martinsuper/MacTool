//
// ComplianceCLI.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T38 CLI 接入（PackageTool 扩展，仅分发面）：
// - `test [--mode native|external|all]`（缺省 all）：以生产装配
//   （系统单调时钟；外部走子进程拉起本工具隐藏入口）运行合规
//   运行器，输出文本摘要与结构化 JSON 报告；任一场景失败时在
//   报告输出后以结构化错误收敛为非零退出，全通过退出 0；
// - `compliance-fixture`（隐藏子命令，无帮助行）：仅供外部执行器
//   子进程装配，以 ExternalPluginProcessEntry.runStandardIO 承载
//   同一夹具插件，不接受用户参数，EOF 后干净退出；
// - 同步桥：工具入口为同步上下文，异步运行器/进程入口经
//   RunLoop 泵驱动 MainActor 工作（仅本 CLI 路径使用；测试直接
//   调用异步运行器，绝不经此桥）。

import CoreTypes
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

extension PackageTool {
    /// `test` 子命令运行体：装配生产执行器 → 运行 → 打印报告 →
    /// 失败抛结构化错误（非零退出），通过返回摘要（退出 0）。
    public func runComplianceTestCommand(mode: ComplianceTestMode) throws -> String {
        let report = try ComplianceBlocking.run {
            let runner = try await MainActor.run {
                try makeProductionComplianceRunner(mode: mode)
            }
            return await runner.run()
        }
        print(report.textSummary)
        print(StrictJSON.encodeString(report.jsonValue))
        if report.passed {
            return "test: ok mode=\(mode.rawValue) "
                + "passed=\(report.passedCount)/\(report.scenarioResults.count)"
        }
        let failedIDs = report.scenarioResults
            .filter { !$0.passed }
            .map(\.scenarioID)
            .joined(separator: ",")
        throw PackageToolError.verificationFailed(
            "test: failed scenarios=[\(failedIDs)]"
        )
    }

    /// 生产装配：系统单调时钟 + 系统协调器时钟；外部执行器以子
    /// 进程方式拉起本工具自身的 compliance-fixture 入口。
    @MainActor
    public func makeProductionComplianceRunner(
        mode: ComplianceTestMode
    ) throws -> ComplianceRunner {
        let clock = ComplianceSystemClock()
        let operationClock = SystemMonotonicOperationClock()
        var executors: [any ComplianceExecutor] = []
        if mode == .native || mode == .all {
            executors.append(try ComplianceNativeExecutor(
                operationClock: operationClock, clock: clock
            ))
        }
        if mode == .external || mode == .all {
            executors.append(try ComplianceExternalExecutor(
                operationClock: operationClock,
                clock: clock,
                mode: .subprocess(executableURL: ComplianceSelfExecutable.url())
            ))
        }
        return ComplianceRunner(mode: mode, executors: executors, clock: clock)
    }

    /// `compliance-fixture` 隐藏入口运行体（永不返回）：以标准
    /// 输入/输出承载同一合规夹具插件，EOF 后进程干净退出（0）。
    /// stdout 只写 RPC 帧，绝不经主入口打印摘要。
    public func runComplianceFixtureEntry() -> Never {
        let descriptor: ExternalPluginDescriptor
        do {
            descriptor = try ComplianceFixtureDescriptorFactory.makeDescriptor()
        } catch {
            FileHandle.standardError.write(
                Data([UInt8]("compliance-fixture: descriptor unavailable\n".utf8))
            )
            exit(1)
        }
        let task = Task {
            await ExternalPluginProcessEntry.runStandardIO(
                descriptor: descriptor,
                makeInstance: { try ComplianceFixtureDescriptorFactory.makeInstance() }
            )
            exit(0)
        }
        _ = task
        while true {
            _ = RunLoop.current.run(
                mode: .default,
                before: Date(timeIntervalSinceNow: 0.05)
            )
        }
    }
}

/// 本工具可执行文件定位（子进程自拉起用）。
public enum ComplianceSelfExecutable {
    /// 当前可执行文件 URL（argv[0] 解析；相对路径按当前目录解析）。
    public static func url() -> URL {
        let argument = CommandLine.arguments.first ?? ""
        return URL(fileURLWithPath: argument).standardizedFileURL
    }
}

/// 同步→异步桥：泵 RunLoop 驱动 MainActor 工作直至异步任务完成。
/// 仅供 CLI 同步入口使用（无界面工具进程，无忙轮询）。
public enum ComplianceBlocking {
    /// 在当前线程以 RunLoop 泵同步执行异步工作并返回结果/错误。
    public static func run<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = ComplianceResultBox<T>()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            // 不用 await Result { try await }：旧工具链（CI Xcode 26）
            // 拒绝把异步闭包传给同步 Result 初始化器，do/catch 等价便携。
            let result: Result<T, Error>
            do {
                result = .success(try await work())
            } catch {
                result = .failure(error)
            }
            box.store(result)
            semaphore.signal()
        }
        while semaphore.wait(timeout: .now()) == .timedOut {
            _ = RunLoop.current.run(
                mode: .default,
                before: Date(timeIntervalSinceNow: 0.005)
            )
        }
        guard let result = box.load() else {
            throw PackageToolError.ioFailed("test 运行器内部错误")
        }
        return try result.get()
    }
}

/// 同步桥结果存储（文件作用域泛型类型；泛型函数内不得声明嵌套类型）。
private final class ComplianceResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?

    func store(_ result: Result<T, Error>) {
        lock.lock()
        stored = result
        lock.unlock()
    }

    func load() -> Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
