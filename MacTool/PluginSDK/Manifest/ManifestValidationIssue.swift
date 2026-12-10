//
// ManifestValidationIssue.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 插件清单/工作流校验的结构化问题（docs/plugin-implementation-tasks.md T04）：
// - 每个问题都带 JSONPath 定位（如 $.contributions.menus[0].command、
//   $.execution.entrypoints.macos-arm64），绝不抛出无定位的错误；
// - code 是机器可判定的失败类别，message 是人类可读的解释；
// - 全部失败以收集或抛错返回，不使用 fatalError/precondition 处理插件输入。
//

import CoreTypes
import Foundation

/// 校验失败类别：机器可判定，携带必要的关联数据。
public enum ManifestValidationCode: Equatable, Sendable {
    /// 严格 JSON 解析失败（重复键、非法 UTF-8、非有限数等）。
    case invalidJSON(String)
    /// 冻结 JSON Schema 校验失败（结构与子集约束）。
    case schemaFailure(String)
    /// 强类型模型解码失败（非法 ID、版本、取值等）。
    case decodeFailure(String)
    /// 未知或不支持的 manifestVersion。
    case unsupportedManifestVersion(Int)
    /// 未知或不支持的 workflowVersion。
    case unsupportedWorkflowVersion(Int)
    /// 出现未知字段（额外键）。
    case unknownField(String)
    /// 缺少必需字段或必需入口。
    case missingField(String)
    /// 缺少必需的执行入口（如 process 空入口映射）。
    case missingEntrypoint(String)
    /// 插件内 ID 冲突（重复 commandID / providerID / 设置路由 / 菜单项）。
    case idConflict(String)
    /// 无效跨字段引用（激活/菜单引用未声明命令、能力未声明等）。
    case invalidReference(String)
    /// 包根路径约束违反（绝对路径、目录穿越、反斜杠、NUL 等）。
    case invalidPath(String)
    /// 非法标识符（ID、入口符号、平台键等格式错误）。
    case invalidIdentifier(String)
    /// 取值非法（类型或内容不符合该字段契约）。
    case invalidValue(String)
    /// 该字段不属于当前执行方式。
    case fieldNotAllowedForMode(String)
    /// 工作流节点 ID 重复。
    case duplicateNode(String)
    /// 工作流悬挂依赖：dependsOn 引用不存在的节点。
    case danglingDependency(String)
    /// 工作流依赖环。
    case cyclicDependency([String])
    /// 工作流参数引用无效（引用未知节点或引用自身）。
    case invalidParameterReference(String)
    /// 未知工作流节点类型。
    case unknownNodeType(String)
}

/// 单条校验问题：路径 + 类别 + 解释。
public struct ManifestValidationIssue:
    Error, Equatable, Sendable, CustomStringConvertible {
    /// 问题在清单或工作流 JSON 中的定位路径。
    public var path: JSONPath
    /// 失败类别。
    public var code: ManifestValidationCode
    /// 人类可读解释。
    public var message: String

    public init(path: JSONPath, code: ManifestValidationCode, message: String) {
        self.path = path
        self.code = code
        self.message = message
    }

    public var description: String {
        "\(path): \(message) [\(codeSummary)]"
    }

    private var codeSummary: String {
        switch code {
        case .invalidJSON: return "invalidJSON"
        case .schemaFailure: return "schemaFailure"
        case .decodeFailure: return "decodeFailure"
        case .unsupportedManifestVersion: return "unsupportedManifestVersion"
        case .unsupportedWorkflowVersion: return "unsupportedWorkflowVersion"
        case .unknownField: return "unknownField"
        case .missingField: return "missingField"
        case .missingEntrypoint: return "missingEntrypoint"
        case .idConflict: return "idConflict"
        case .invalidReference: return "invalidReference"
        case .invalidPath: return "invalidPath"
        case .invalidIdentifier: return "invalidIdentifier"
        case .invalidValue: return "invalidValue"
        case .fieldNotAllowedForMode: return "fieldNotAllowedForMode"
        case .duplicateNode: return "duplicateNode"
        case .danglingDependency: return "danglingDependency"
        case .cyclicDependency: return "cyclicDependency"
        case .invalidParameterReference: return "invalidParameterReference"
        case .unknownNodeType: return "unknownNodeType"
        }
    }

    /// 把问题转换为 Codable 解码错误（保留原有定位信息）。
    func asDecodingError(with context: [CodingKey]) -> DecodingError {
        DecodingError.dataCorrupted(.init(
            codingPath: context,
            debugDescription: description
        ))
    }
}

/// 定位辅助：把数组下标合并进路径。
extension JSONPath {
    /// 由 Codable 解码器的 codingPath 构造 JSONPath（数组下标优先）。
    init(_ codingPath: [CodingKey]) {
        self.init(codingPath.map { key in
            if let index = key.intValue { return Segment.index(index) }
            return Segment.key(key.stringValue)
        })
    }
}
