//
// HostInstallNamespace.swift
// MacTool 插件平台 · PlatformServices 模块 · DevProfile
//
// 应用数据命名空间派生（T35；docs/plugin-implementation-tasks.md T35、
// docs/plugin-development.md 第 9、10 节）：
// - 生产与开发两套命名空间分别由各自 bundle ID 派生偏好域、凭据
//   服务名与数据目录名；派生值互不相同且互不为前缀（后缀分隔符使
//   较短的 MacTool 不会成为 MacToolDevHost 派生值的前缀）；
// - 路径派生只接受注入的基目录 URL（偏好域与凭据服务名仅为标识符，
//   不落盘）；空路径或相对路径基目录以 PluginError 结构化拒绝；
// - 本类型只隔离应用数据命名空间，不表达系统权限层面的任何效果。
//

import Foundation
import PluginSDK

/// 宿主安装命名空间：由 bundle ID 确定性派生偏好域、凭据服务名
/// 与数据目录名。
public struct HostInstallNamespace: Sendable, Hashable {
    /// 命名空间所属 bundle ID（逐字保存派生源）。
    public let bundleIdentifier: String
    /// 偏好域标识符（仅标识符，不对应文件路径）。
    public let preferenceDomain: String
    /// 凭据服务名标识符（仅标识符，不对应文件路径）。
    public let credentialServiceName: String
    /// 数据目录名（单个路径分量，位于注入基目录之下）。
    public let dataDirectoryName: String

    /// 生产应用 bundle ID（与生产 MacTool target 逐字一致）。
    public static let productionBundleIdentifier = "com.mactool.MacTool"
    /// 开发宿主 bundle ID。
    public static let developmentBundleIdentifier = "com.mactool.MacToolDevHost"

    /// 生产命名空间。
    public static let production = HostInstallNamespace(
        unvalidatedBundleIdentifier: productionBundleIdentifier
    )
    /// 开发宿主命名空间。
    public static let developmentHost = HostInstallNamespace(
        unvalidatedBundleIdentifier: developmentBundleIdentifier
    )

    /// 公开构造：校验 bundle ID 非空、无路径分隔符/空白/控制字符，
    /// 无首尾或连续点号（空段）；派生字段由此确定性生成。
    /// - Throws: PluginError（kind: invalidState）—— bundle ID 非法。
    public init(bundleIdentifier: String) throws {
        guard Self.isValidBundleIdentifier(bundleIdentifier) else {
            throw PluginError.invalidState(
                "bundle ID 非法：须非空且不含路径分隔符、空白与空段"
            )
        }
        self.init(unvalidatedBundleIdentifier: bundleIdentifier)
    }

    /// 已校验 bundle ID 的内部构造（派生公式只在此处定义）。
    private init(unvalidatedBundleIdentifier bundleIdentifier: String) {
        self.bundleIdentifier = bundleIdentifier
        self.preferenceDomain = "\(bundleIdentifier).preferences"
        self.credentialServiceName = "\(bundleIdentifier).credentials"
        let lastComponent = bundleIdentifier
            .split(separator: ".", omittingEmptySubsequences: false)
            .last.map(String.init) ?? bundleIdentifier
        self.dataDirectoryName = "\(lastComponent)-Data"
    }

    /// 在注入基目录之下派生本命名空间的数据目录 URL（纯计算，
    /// 不创建目录、不读写文件）。
    /// - Throws: PluginError（kind: invalidState）—— 基目录为空、
    ///   非文件 URL 或相对路径。
    public func dataDirectoryURL(baseDirectory: URL) throws -> URL {
        let base = try Self.validatedBaseDirectory(baseDirectory)
        return base.appendingPathComponent(dataDirectoryName, isDirectory: true)
    }

    /// 校验并标准化注入基目录；拒绝空路径、非文件 URL 与相对路径。
    static func validatedBaseDirectory(_ baseDirectory: URL) throws -> URL {
        let path = baseDirectory.path
        guard !path.isEmpty else {
            throw PluginError.invalidState("数据基目录不能为空：路径为空")
        }
        guard baseDirectory.isFileURL else {
            throw PluginError.invalidState("数据基目录非法：须为文件 URL（拒绝相对路径）")
        }
        guard path.hasPrefix("/") else {
            throw PluginError.invalidState("数据基目录非法：须为绝对路径（拒绝相对路径）")
        }
        return baseDirectory.standardizedFileURL
    }

    /// bundle ID 形态校验：非空、可见 ASCII、无路径分隔符与空白，
    /// 点号分段非空。大小写允许（宿主 bundle ID 含大写字母段）。
    static func isValidBundleIdentifier(_ bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        for scalar in bundleIdentifier.unicodeScalars {
            let value = scalar.value
            guard value >= 0x21, value <= 0x7E else { return false }
            guard value != 0x2F, value != 0x5C else { return false }
        }
        let segments = bundleIdentifier.split(
            separator: ".", omittingEmptySubsequences: false
        )
        return !segments.contains(where: \.isEmpty)
    }
}
