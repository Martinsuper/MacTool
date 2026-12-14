//
// TSPluginCLI.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// TypeScript 插件开发闭环（docs/unified-ts-plugin-platform-design.md 第 2、6 节）：
// - install --dev 覆盖安装：--dev 等价 --trust-development，且同版本
//   目录已存在时在既有安装全量校验通过后先移除旧目录再重试安装
//   （校验失败绝不动旧安装）；实现置于本文件扩展，PackageToolSupport
//   的既有三参数 installPackage 保持原样向后兼容；
// - dev 对 extensionHost 插件：ESBuild 检测构建（本地
//   node_modules/.bin/esbuild 优先，其次 PATH 与常见安装位置，绝不
//   经 shell、绝不联网安装）+ 文件变更重载会话（构建→校验→代次递增
//   →回调通知宿主/测试替身；失败保留旧代次且不触发回调）；
// - PackageTool.run 的 dev 分支经 runDevCommand 分流：extensionHost
//   走本文件 TS 会话，其余执行方式仍走既有 DevSession 会话。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK

// MARK: - ESBuild 检测构建

/// TS 插件构建错误：类别稳定，不回显构建输出长文。
public enum TSPluginBuildError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 插件入口 src/index.ts 缺失（载荷为相对路径）。
    case entryMissing(String)
    /// 未检测到 esbuild 可执行文件。
    case esbuildNotFound
    /// webview 构建缺少本地 vite 可执行文件。
    case viteNotFound
    /// 构建命令非零退出（载荷为退出码）。
    case commandFailed(exitCode: Int32)

    public var description: String {
        switch self {
        case .entryMissing(let relativePath):
            return "构建入口不存在：\(relativePath)"
        case .esbuildNotFound:
            return "未检测到 esbuild（请先 npm install 或将其加入 PATH）"
        case .viteNotFound:
            return "未检测到本地 vite（请先 npm install）"
        case .commandFailed(let exitCode):
            return "构建命令失败（exit \(exitCode)）"
        }
    }
}

/// TS 插件构建器缝隙：构建给定包目录的 extensionHost 插件。
public protocol TSPluginBuilding: Sendable {
    /// 构建包目录（产物落 dist/），失败抛 TSPluginBuildError。
    func build(packageDirectory: URL) throws
}

/// 基于 esbuild 的生产构建器：进程直启（无 shell），cwd 为包目录，
/// 依次构建 extensionHost 入口（src/index.ts → dist/index.mjs），
/// 含 vite.config.ts 时再以本地 vite 构建 WebView 前端（→ dist/web）。
public struct ESBuildTSPluginBuilder: TSPluginBuilding {
    /// esbuild 定位闭包（入参为包目录）：测试可注入假定位避免依赖环境。
    public var findESBuild: @Sendable (URL) -> URL?

    public init(
        findESBuild: @escaping @Sendable (URL) -> URL? = ESBuildTSPluginBuilder.defaultFindESBuild
    ) {
        self.findESBuild = findESBuild
    }

    public func build(packageDirectory: URL) throws {
        let root = packageDirectory.standardizedFileURL
        guard FileManager.default.fileExists(atPath: Self.url(root, "src/index.ts").path) else {
            throw TSPluginBuildError.entryMissing("src/index.ts")
        }
        guard let esbuild = findESBuild(root) else {
            throw TSPluginBuildError.esbuildNotFound
        }
        try Self.run(
            executable: esbuild,
            arguments: [
                "src/index.ts", "--bundle", "--platform=node",
                "--format=esm", "--outfile=dist/index.mjs"
            ],
            workingDirectory: root
        )
        if FileManager.default.fileExists(atPath: Self.url(root, "vite.config.ts").path) {
            guard let vite = Self.defaultFindVite(packageDirectory: root) else {
                throw TSPluginBuildError.viteNotFound
            }
            try Self.run(executable: vite, arguments: ["build"], workingDirectory: root)
        }
    }

    /// 默认定位：本地 node_modules/.bin/esbuild → PATH 各条目 →
    /// Homebrew 与系统常见安装位置；均不可执行文件时返回 nil。
    public static func defaultFindESBuild(packageDirectory: URL) -> URL? {
        let local = packageDirectory.standardizedFileURL
            .appendingPathComponent("node_modules/.bin/esbuild")
        if isExecutable(local) {
            return local
        }
        if let pathValue = ProcessInfo.processInfo.environment["PATH"] {
            for entry in pathValue.split(separator: ":") where !entry.isEmpty {
                let candidate = URL(fileURLWithPath: String(entry))
                    .appendingPathComponent("esbuild")
                if isExecutable(candidate) {
                    return candidate
                }
            }
        }
        for known in ["/opt/homebrew/bin/esbuild", "/usr/local/bin/esbuild"] {
            let candidate = URL(fileURLWithPath: known)
            if isExecutable(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// 本地 vite 定位（node_modules/.bin/vite）。
    public static func defaultFindVite(packageDirectory: URL) -> URL? {
        let candidate = packageDirectory.standardizedFileURL
            .appendingPathComponent("node_modules/.bin/vite")
        return isExecutable(candidate) ? candidate : nil
    }

    private static func isExecutable(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func url(_ root: URL, _ relativePath: String) -> URL {
        var url = root
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        return url
    }

    /// 直启构建命令（无 shell）：等待退出，非零退出映射为结构化错误。
    private static func run(executable: URL, arguments: [String], workingDirectory: URL) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            throw TSPluginBuildError.commandFailed(exitCode: -1)
        }
        process.waitUntilExit()
        // 进程已退出：管道读端随写端关闭而 EOF，此处排空避免残留阻塞。
        _ = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            throw TSPluginBuildError.commandFailed(exitCode: process.terminationStatus)
        }
    }
}

// MARK: - TS 开发重载会话

/// TS 开发会话记录：插件标识、版本与当前代次。
public struct TSPluginDevRecord: Sendable, Equatable {
    public let pluginID: String
    public let version: String
    public let generation: Int
    public let updatedAtMilliseconds: Int64

    public init(pluginID: String, version: String, generation: Int, updatedAtMilliseconds: Int64) {
        self.pluginID = pluginID
        self.version = version
        self.generation = generation
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }
}

/// TS 开发重载结果：成功换代、或保留旧代次的三类原因、无活跃会话。
public enum TSPluginDevOutcome: Sendable, Equatable {
    case reloaded(TSPluginDevRecord)
    case keptPreviousBuildFailure(detail: String)
    case keptPreviousValidationFailure(category: String)
    case keptPreviousNotExtensionHost
    case noActiveSession
}

/// TS 开发会话错误（start 路径）。
public enum TSPluginDevError: Error, Sendable, Equatable, CustomStringConvertible {
    case alreadyActive
    case notExtensionHost
    case buildFailed(String)
    case validationFailed(category: String, detail: String)

    public var description: String {
        switch self {
        case .alreadyActive:
            return "[alreadyActive] TS 开发会话已有活跃实例"
        case .notExtensionHost:
            return "[notExtensionHost] 清单执行方式不是 extensionHost"
        case .buildFailed(let detail):
            return "[buildFailed] \(detail)"
        case .validationFailed(let category, let detail):
            return "[\(category)] 清单校验失败：\(detail)"
        }
    }
}

/// extensionHost 插件开发重载会话：构建→校验→换代→回调通知的单一
/// 路径（手动 reload、目录监听、测试替身触发共用）。构建或校验失败
/// 保留旧代次运行且不触发 onReload 回调（不向宿主发送半截状态）。
public final class TSPluginDevSession: @unchecked Sendable {
    /// 包目录。
    public let packageDirectory: URL

    private let tool: PackageTool
    private let builder: any TSPluginBuilding
    private let watcher: any DevDirectoryWatching
    private let onReload: @Sendable (TSPluginDevRecord) -> Void

    private let lock = NSLock()
    private var active: TSPluginDevRecord?
    private var switches = 0

    /// 公开构造：构建器、监听与重载回调全部注入（测试替身可直接驱动）。
    public init(
        packageDirectory: URL,
        tool: PackageTool = PackageTool(),
        builder: any TSPluginBuilding,
        watcher: any DevDirectoryWatching,
        onReload: @escaping @Sendable (TSPluginDevRecord) -> Void = { _ in }
    ) {
        self.packageDirectory = packageDirectory.standardizedFileURL
        self.tool = tool
        self.builder = builder
        self.watcher = watcher
        self.onReload = onReload
    }

    /// 当前活跃记录。
    public var activeRecord: TSPluginDevRecord? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// 是否有活跃实例。
    public var isActive: Bool {
        activeRecord != nil
    }

    /// 历史成功换代次数（首次启动不计数）。
    public var generationSwitchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return switches
    }

    /// 启动会话：先窥探清单确认为 extensionHost，再构建、按 validate
    /// 同口径校验、登记代次 1 并启动监听，最后以代次 1 通知回调（宿主
    /// 首次加载）。已有活跃实例或任一前置失败均结构化抛错、不启动监听。
    @discardableResult
    public func start() throws -> TSPluginDevRecord {
        lock.lock()
        if active != nil {
            lock.unlock()
            throw TSPluginDevError.alreadyActive
        }
        let manifest: PluginManifest
        do {
            manifest = try peekManifestLocked()
        } catch {
            lock.unlock()
            throw error
        }
        guard case .extensionHost = manifest.execution else {
            lock.unlock()
            throw TSPluginDevError.notExtensionHost
        }
        do {
            try buildLocked()
        } catch {
            lock.unlock()
            throw error
        }
        let validated: PackageToolValidateResult
        do {
            validated = try validateLocked()
        } catch {
            lock.unlock()
            throw error
        }
        let record = makeRecord(validated: validated, generation: 1)
        active = record
        lock.unlock()

        watcher.start { [weak self] changedPaths in
            _ = self?.handleChange(changedPaths)
        }
        onReload(record)
        return record
    }

    /// 停止会话（幂等）：停监听、清活跃记录；无活跃实例时无副作用。
    public func stop() {
        lock.lock()
        guard active != nil else {
            lock.unlock()
            return
        }
        active = nil
        lock.unlock()
        watcher.stop()
    }

    /// 手动触发一次重载（与监听事件共用同一路径）。
    @discardableResult
    public func reload() -> TSPluginDevOutcome {
        handleChange([])
    }

    /// 变更到达：构建失败或校验失败保留旧代次（不回调）；校验通过且仍
    /// 为 extensionHost 才递增代次并回调通知宿主/测试替身重载。
    @discardableResult
    public func handleChange(_ changedPaths: Set<String>) -> TSPluginDevOutcome {
        lock.lock()
        guard let current = active else {
            lock.unlock()
            return .noActiveSession
        }
        do {
            try buildLocked()
        } catch let error as TSPluginDevError {
            lock.unlock()
            return .keptPreviousBuildFailure(detail: error.description)
        } catch {
            lock.unlock()
            return .keptPreviousBuildFailure(detail: "[buildFailed] 构建失败")
        }
        let validated: PackageToolValidateResult
        do {
            validated = try validateLocked()
        } catch let error as TSPluginDevError {
            lock.unlock()
            if case .validationFailed(let category, _) = error {
                return .keptPreviousValidationFailure(category: category)
            }
            return .keptPreviousValidationFailure(category: "unknown")
        } catch {
            lock.unlock()
            return .keptPreviousValidationFailure(category: "unknown")
        }
        guard validated.executionMode == PluginExecutionMode.extensionHost.rawValue else {
            lock.unlock()
            return .keptPreviousNotExtensionHost
        }
        let record = makeRecord(validated: validated, generation: current.generation + 1)
        active = record
        switches += 1
        lock.unlock()
        onReload(record)
        return .reloaded(record)
    }

    // MARK: 内部实现（调用方持有锁）

    private func peekManifestLocked() throws -> PluginManifest {
        do {
            return try tool.loadManifest(at: packageDirectory, requireEntryFiles: false).manifest
        } catch let error as PackageToolError {
            throw TSPluginDevError.validationFailed(
                category: error.category, detail: error.description
            )
        } catch {
            throw TSPluginDevError.validationFailed(category: "unknown", detail: "清单加载失败")
        }
    }

    private func buildLocked() throws {
        do {
            try builder.build(packageDirectory: packageDirectory)
        } catch {
            throw TSPluginDevError.buildFailed("\(error)")
        }
    }

    private func validateLocked() throws -> PackageToolValidateResult {
        do {
            return try tool.validatePackage(at: packageDirectory)
        } catch let error as PackageToolError {
            throw TSPluginDevError.validationFailed(
                category: error.category, detail: error.description
            )
        } catch {
            throw TSPluginDevError.validationFailed(category: "unknown", detail: "清单校验失败")
        }
    }

    private func makeRecord(validated: PackageToolValidateResult, generation: Int) -> TSPluginDevRecord {
        TSPluginDevRecord(
            pluginID: validated.pluginID,
            version: validated.version,
            generation: generation,
            updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }
}

// MARK: - PackageTool 扩展（dev 分流与 install --dev）

extension PackageTool {
    /// dev 子命令分流：清单为 extensionHost 时走 TS 构建重载会话，
    /// 其余执行方式保持既有 DevSession 语义不变。
    public func runDevCommand(directory: URL) throws -> String {
        if isExtensionHostPackage(at: directory) {
            return try runTSDevSession(directory: directory)
        }
        return try runDevSession(directory: directory)
    }

    /// 窥探包清单执行方式是否为 extensionHost（不要求入口文件存在，
    /// 以便 TS 会话能在构建产物生成前接管）。
    public func isExtensionHostPackage(at directory: URL) -> Bool {
        guard let loaded = try? loadManifest(at: directory, requireEntryFiles: false) else {
            return false
        }
        if case .extensionHost = loaded.manifest.execution {
            return true
        }
        return false
    }

    /// 创建生产 TS 开发会话（esbuild 构建器 + DispatchSource 监听，
    /// 重载通知默认走 stderr 诊断）。
    public func makeTSDevSession(
        directory: URL,
        onReload: @escaping @Sendable (TSPluginDevRecord) -> Void = { record in
            FileHandle.standardError.write(
                Data("dev: reload \(record.pluginID)@\(record.version) generation=\(record.generation)\n".utf8)
            )
        }
    ) -> TSPluginDevSession {
        TSPluginDevSession(
            packageDirectory: directory,
            tool: self,
            builder: ESBuildTSPluginBuilder(),
            watcher: DispatchSourceDirectoryWatcher(directory: directory),
            onReload: onReload
        )
    }

    /// TS dev 会话运行体：启动（构建+校验+监听）→ 打印启动行 → 等待
    /// SIGINT/SIGTERM → 停会话 → 返回停止摘要（与既有 dev 同口径）。
    public func runTSDevSession(directory: URL) throws -> String {
        let session = makeTSDevSession(directory: directory)
        let record: TSPluginDevRecord
        do {
            record = try session.start()
        } catch let error as TSPluginDevError {
            throw Self.packageToolError(forTSDevError: error)
        } catch {
            throw PackageToolError.ioFailed("dev 会话启动失败")
        }
        print(
            "dev: started \(record.pluginID)@\(record.version) mode=extensionHost "
                + "generation=\(record.generation)"
        )
        _ = Self.waitForTerminationSignal()
        session.stop()
        return "dev: stopped \(record.pluginID)@\(record.version) "
            + "generation=\(record.generation) switches=\(session.generationSwitchCount)"
    }

    /// 映射 TS 开发会话错误为既有结构化错误类别（不回显绝对路径）。
    static func packageToolError(forTSDevError error: TSPluginDevError) -> PackageToolError {
        switch error {
        case .alreadyActive:
            return .ioFailed("dev: alreadyActive")
        case .notExtensionHost:
            return .ioFailed("dev: notExtensionHost")
        case .buildFailed(let detail):
            return .ioFailed("dev buildFailed \(detail)")
        case .validationFailed(let category, let detail):
            return .invalidManifest("[\(category)] \(detail)")
        }
    }

    // MARK: install --dev

    /// 带 dev 开关的安装：`--dev` 等价 `--trust-development` 且允许覆盖
    /// 同版本已存在目录。覆盖路径先走既有 installPackage 全量校验
    /// （暂存扫描→清单→完整性→信任门槛），仅当其以
    /// installDestinationExists 拒绝时才定位并移除旧目录后重试安装，
    /// 因此新包非法或未信任时旧安装原样保留。
    public func installPackage(
        at source: URL,
        dataDirectory: URL,
        trustDevelopment: Bool,
        dev: Bool
    ) throws -> PackageToolInstallResult {
        let effectiveTrust = trustDevelopment || dev
        guard dev else {
            return try installPackage(
                at: source, dataDirectory: dataDirectory, trustDevelopment: effectiveTrust
            )
        }
        do {
            return try installPackage(
                at: source, dataDirectory: dataDirectory, trustDevelopment: effectiveTrust
            )
        } catch let error as PackageToolError where error == .installDestinationExists {
            let identity = try devPackageIdentity(at: source)
            let destination = PluginPlatformPackageLayout.packageDirectory(
                platformDirectory: dataDirectory.standardizedFileURL,
                pluginID: identity.pluginID,
                version: identity.version
            )
            do {
                try FileManager.default.removeItem(at: destination)
            } catch {
                throw PackageToolError.ioFailed(
                    "packages/\(identity.pluginID.rawValue)/\(identity.version.description)"
                )
            }
            return try installPackage(
                at: source, dataDirectory: dataDirectory, trustDevelopment: effectiveTrust
            )
        }
    }

    /// 仅供覆盖定位读取包身份（ID + 版本）：目录包直读清单；ZIP 包
    /// 解压到临时区后按唯一包根读取。不做完整性校验（.retry 安装复核）。
    private func devPackageIdentity(
        at source: URL
    ) throws -> (pluginID: PluginID, version: SemanticVersion) {
        let root = source.standardizedFileURL
        if Self.isDirectory(root) {
            let manifest = try loadManifest(at: root, requireEntryFiles: false).manifest
            return (pluginID: manifest.id, version: manifest.version)
        }
        guard root.pathExtension.lowercased() == "zip" else {
            throw PackageToolError.notDirectory
        }
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-plugin-dev-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingRoot) }
        try Self.extractZipForDevIdentity(root, to: stagingRoot)
        let packageRoot = try Self.resolvedDevZipPackageRoot(stagingRoot)
        let manifest = try loadManifest(at: packageRoot, requireEntryFiles: false).manifest
        return (pluginID: manifest.id, version: manifest.version)
    }

    private static func extractZipForDevIdentity(_ archive: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            throw PackageToolError.ioFailed("staging")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw PackageToolError.installArchiveInvalid("无法启动解压进程")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw PackageToolError.installArchiveInvalid("ZIP 解压失败")
        }
    }

    private static func resolvedDevZipPackageRoot(_ stagingRoot: URL) throws -> URL {
        let fileManager = FileManager.default
        if Self.fileExists(stagingRoot.appendingPathComponent("manifest.json")) {
            return stagingRoot
        }
        let candidates = ((try? fileManager.contentsOfDirectory(
            at: stagingRoot, includingPropertiesForKeys: nil
        )) ?? []).filter {
            !$0.lastPathComponent.hasPrefix(".")
                && Self.fileExists($0.appendingPathComponent("manifest.json"))
        }
        guard candidates.count == 1, let root = candidates.first else {
            throw PackageToolError.installArchiveInvalid("压缩包中未找到唯一的完整插件目录")
        }
        return root
    }
}
