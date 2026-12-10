//
// DevelopmentProfile.swift
// MacTool 插件平台 · PlatformServices 模块 · DevProfile
//
// 开发 profile（T35；docs/plugin-implementation-tasks.md T35、
// docs/plugin-development.md 第 9、11 节）：
// - profile 显式携带开发语义标志：isDevelopment、默认只用假系统
//   能力（usesFakeSystemCapabilities）；
// - 权限边界文案常量明确声明开发 profile 的系统权限边界，防止
//   把模拟能力通过误称为真实系统授权通过；
// - 本类型只描述应用数据命名空间与能力装配默认，不表达系统
//   权限层面的任何效果，命名不使用暗示系统权限隔离的措辞。
//

import Foundation
import PluginSDK

/// 开发 profile 标识（slug）：非空，仅小写字母、数字与连字符。
public struct DevelopmentProfileSlug: Sendable, Hashable, CustomStringConvertible {
    /// 原始 slug 字符串（已通过字符集校验）。
    public let rawValue: String

    /// 公开构造：执行 slug 校验；非法时结构化拒绝。
    /// - Throws: PluginError（kind: invalidState）—— 空字符串，
    ///   或含大写字母、下划线、空格、路径分隔符、点号等非法字符。
    public init(_ rawValue: String) throws {
        guard Self.isValid(rawValue) else {
            throw PluginError.invalidState(
                "DevProfile slug 非法：须非空且仅含小写字母、数字与连字符"
            )
        }
        self.rawValue = rawValue
    }

    /// slug 形态校验（纯函数，不抛错）：非空且每个字符均为
    /// 小写 ASCII 字母、ASCII 数字或连字符。
    public static func isValid(_ rawValue: String) -> Bool {
        guard !rawValue.isEmpty else { return false }
        for character in rawValue {
            guard let ascii = character.asciiValue else { return false }
            let isLowercaseLetter = ascii >= 0x61 && ascii <= 0x7A
            let isDigit = ascii >= 0x30 && ascii <= 0x39
            guard isLowercaseLetter || isDigit || character == "-" else {
                return false
            }
        }
        return true
    }

    public var description: String { rawValue }
}

/// 开发 profile：绑定开发宿主命名空间与显式开发语义标志。
public struct DevelopmentProfile: Sendable, Hashable {
    /// profile 标识（slug）。
    public let slug: DevelopmentProfileSlug
    /// 开发宿主应用数据命名空间（偏好域/凭据服务名/数据目录名）。
    public let namespace: HostInstallNamespace
    /// 是否为开发 profile（恒为 true）。
    public let isDevelopment: Bool
    /// 是否默认只使用假系统能力（恒为 true；真实能力面须显式装配，
    /// 开发宿主默认不装配真实系统能力后端）。
    public let usesFakeSystemCapabilities: Bool

    /// 防误称文案：明确开发 profile 的系统权限边界。
    public static let permissionBoundaryNotice =
        "开发 profile 不隔离 TCC 系统权限，真实权限须使用测试账户，"
        + "模拟权限通过不代表系统授权通过。"

    /// 公开构造：由已校验 slug 构造开发 profile（命名空间与
    /// 开发语义标志为固定值，不可由调用方改写）。
    public init(slug: DevelopmentProfileSlug) {
        self.slug = slug
        self.namespace = .developmentHost
        self.isDevelopment = true
        self.usesFakeSystemCapabilities = true
    }

    /// 便捷构造：对原始 slug 字符串执行校验后构造。
    /// - Throws: PluginError（kind: invalidState）—— slug 非法。
    public init(validatingSlug rawValue: String) throws {
        try self.init(slug: DevelopmentProfileSlug(rawValue))
    }

    /// 防误称文案（实例入口，与静态常量同值）。
    public var permissionBoundaryNoticeText: String {
        Self.permissionBoundaryNotice
    }

    /// 开发偏好域标识符（派生自开发宿主 bundle ID，不落盘）。
    public var preferenceDomain: String { namespace.preferenceDomain }

    /// 开发凭据服务名标识符（派生自开发宿主 bundle ID，不落盘）。
    public var credentialServiceName: String { namespace.credentialServiceName }

    /// 开发数据目录名（单个路径分量）。
    public var dataDirectoryName: String { namespace.dataDirectoryName }

    /// 在注入基目录之下派生开发数据目录 URL（纯计算，不读写文件）。
    /// - Throws: PluginError（kind: invalidState）—— 基目录为空、
    ///   非文件 URL 或相对路径。
    public func dataDirectoryURL(baseDirectory: URL) throws -> URL {
        try namespace.dataDirectoryURL(baseDirectory: baseDirectory)
    }
}
