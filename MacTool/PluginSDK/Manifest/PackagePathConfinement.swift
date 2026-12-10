//
// PackagePathConfinement.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 包根路径约束（Path Confinement，docs/plugin-implementation-tasks.md T04、
// docs/plugin-architecture.md 第 10 节）：
// - 清单或工作流中声明的相对路径（执行入口、工作流文件、资源等）必须严格
//   位于插件包根目录之内；
// - 明确拒绝：绝对路径（"/" 开头）、".." 目录穿越段、"." 空/冗余风险段、
//   反斜杠 "\"、NUL 字节、空路径、空路径段与控制字符；
// - 校验是纯语法检查：不做符号链接或文件系统解析（符号链接逃逸由包
//   完整性任务 T30 处理），但语法上不可能逃逸出包根。
//

import CoreTypes
import Foundation

/// 包路径约束违反的具体原因。
public enum PackagePathViolation: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// 空路径。
    case emptyPath
    /// 绝对路径（以 "/" 开头）。
    case absolutePath
    /// 包含 ".." 目录穿越段。
    case parentDirectorySegment
    /// 包含 "." 冗余/风险段。
    case currentDirectorySegment
    /// 存在空段（如 "bin//x"、"bin/"、尾随斜杠）。
    case emptySegment
    /// 包含反斜杠 "\"。
    case backslash
    /// 包含 NUL 字节。
    case nullByte
    /// 包含控制字符。
    case controlCharacter

    public var description: String {
        switch self {
        case .emptyPath: return "路径为空"
        case .absolutePath: return "拒绝绝对路径（以 / 开头）"
        case .parentDirectorySegment: return "拒绝目录穿越段 .."
        case .currentDirectorySegment: return "拒绝冗余风险段 ."
        case .emptySegment: return "拒绝空路径段（如连续或尾随斜杠）"
        case .backslash: return "拒绝反斜杠 \\"
        case .nullByte: return "拒绝 NUL 字节"
        case .controlCharacter: return "拒绝控制字符"
        }
    }
}

/// 包根路径约束的语法校验。
public enum PackagePathConfinement {
    /// 返回给定相对路径的全部违反原因；合法路径返回空数组。
    public static func violations(in raw: String) -> [PackagePathViolation] {
        if raw.isEmpty { return [.emptyPath] }
        var found: [PackagePathViolation] = []
        var seen: Set<PackagePathViolation> = []
        func report(_ violation: PackagePathViolation) {
            if seen.insert(violation).inserted { found.append(violation) }
        }
        for scalar in raw.unicodeScalars {
            if scalar.value == 0 {
                report(.nullByte)
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                report(.controlCharacter)
            } else if scalar == "\\" {
                report(.backslash)
            }
        }
        if raw.hasPrefix("/") {
            report(.absolutePath)
        }
        // 按 "/" 分段；首段为空即绝对路径（已报），其余空段单独报。
        let segments = raw.split(separator: "/", omittingEmptySubsequences: false)
        for (index, segment) in segments.enumerated() {
            if segment.isEmpty {
                if index == 0 {
                    // 绝对路径已单独报告，不再重复计空段。
                    continue
                }
                report(.emptySegment)
                continue
            }
            if segment == ".." {
                report(.parentDirectorySegment)
            } else if segment == "." {
                report(.currentDirectorySegment)
            }
        }
        return found
    }

    /// 校验单个相对路径；非法时抛出带 JSONPath 定位的校验问题。
    public static func validate(_ raw: String, path: JSONPath) throws {
        let violations = violations(in: raw)
        guard let first = violations.first else { return }
        throw ManifestValidationIssue(
            path: path,
            code: .invalidPath(first.description),
            message: "包路径约束违反：\"\(sanitized(raw))\" — \(first)"
        )
    }

    private static func sanitized(_ raw: String) -> String {
        raw.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            ? "<包含控制字符>"
            : raw
    }
}
