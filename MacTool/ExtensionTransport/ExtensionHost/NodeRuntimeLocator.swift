//
// NodeRuntimeLocator.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ExtensionHost
//
// Node.js 运行时探测（W1 Track C）：
// - 选择顺序固定为：注入的 bundled 路径 → 环境变量 MACTOOL_NODE_BIN →
//   /opt/homebrew/bin/node → /usr/local/bin/node → /usr/bin/node；
// - 候选必须为“普通可执行文件”（普通文件且任一执行位为真），
//   目录与不可执行普通文件一律跳过；
// - 全部探测在宿主进程内完成，不经 shell、不执行候选文件（仅元数据核验），
//   是否可真正启动由后续 FoundationProcessLauncher 直接启动验证。
//

import Foundation

/// Node.js 可执行文件定位器：按固定优先级返回首个可用的普通可执行文件。
public enum NodeRuntimeLocator {
    /// 覆盖环境变量名（显式指定 Node 可执行文件路径）。
    public static let environmentVariableName = "MACTOOL_NODE_BIN"

    ///  well-known 安装路径（按顺序探测）。
    public static let wellKnownPaths: [String] = [
        "/opt/homebrew/bin/node",
        "/usr/local/bin/node",
        "/usr/bin/node"
    ]

    /// 定位可用 Node 可执行文件（无候选可用时返回 nil）。
    /// - Parameters:
    ///   - bundledPath: 注入的捆绑路径（最高优先级；空串视为未注入）。
    ///   - environment: 环境变量来源（缺省为宿主进程环境；测试可注入）。
    ///   - fileManager: 文件元数据来源（缺省为默认 FileManager）。
    public static func locate(
        bundledPath: String? = nil,
        environment: [String: String] = Foundation.ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        for candidate in candidatePaths(bundledPath: bundledPath, environment: environment) {
            let url = URL(fileURLWithPath: candidate)
            if isExecutableFile(url, fileManager: fileManager) {
                return url
            }
        }
        return nil
    }

    /// 按优先级展开候选路径（不做存在性校验，供诊断与测试断言顺序）。
    public static func candidatePaths(
        bundledPath: String? = nil,
        environment: [String: String] = Foundation.ProcessInfo.processInfo.environment
    ) -> [String] {
        var paths: [String] = []
        if let bundledPath, !bundledPath.isEmpty {
            paths.append(bundledPath)
        }
        if let fromEnvironment = environment[environmentVariableName], !fromEnvironment.isEmpty {
            paths.append(fromEnvironment)
        }
        paths.append(contentsOf: wellKnownPaths)
        return paths
    }

    /// 是否为普通可执行文件：解析符号链接后为普通文件类型，且 POSIX 权限
    /// 任一执行位为真（Homebrew 的 node 为符号链接，必须解析后核验目标）。
    public static func isExecutableFile(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let resolvedPath = url.resolvingSymlinksInPath().path
        guard let attributes = try? fileManager.attributesOfItem(atPath: resolvedPath),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let permissions = attributes[.posixPermissions] as? NSNumber
        else { return false }
        return permissions.intValue & 0o111 != 0
    }

    /// 是否为普通可执行文件（路径字符串便捷入口）。
    public static func isExecutableFile(
        path: String,
        fileManager: FileManager = .default
    ) -> Bool {
        isExecutableFile(URL(fileURLWithPath: path), fileManager: fileManager)
    }
}
