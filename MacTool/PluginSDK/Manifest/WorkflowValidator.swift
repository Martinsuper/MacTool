//
// WorkflowValidator.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 声明式工作流校验入口（docs/plugin-implementation-tasks.md T04）：
// 校验管线为三段——
//   1. StrictJSON 严格解析：拒绝重复键、非法 UTF-8、非有限数、
//      尾随内容与越界负载；
//   2. 冻结工作流 Schema（workflowVersion: 1）校验：未知字段与结构
//      缺失在 Schema 层即被拒绝并带 JSONPath 定位；
//   3. 强类型解码与语义校验：未知/缺失必需字段、节点 ID 重复、
//      悬挂依赖引用、依赖环检测（拒绝环路）、无效参数引用与
//      未知节点类型；
// 全部问题以 ManifestValidationIssue 收集返回，绝不使用
// fatalError/precondition 处理插件输入。
//

import CoreTypes
import Foundation

/// 工作流校验器。
public enum WorkflowValidator {
    /// 校验工作流 JSON 字节，返回全部问题；空数组即通过。
    public static func validate(
        _ bytes: [UInt8], bounds: JSONDecodeBounds = .default
    ) -> [ManifestValidationIssue] {
        validateJSON(with: { try StrictJSON.parse(bytes, bounds: bounds) })
    }

    /// 校验工作流 JSON 文本，返回全部问题；空数组即通过。
    public static func validate(
        _ text: String, bounds: JSONDecodeBounds = .default
    ) -> [ManifestValidationIssue] {
        validateJSON(with: { try StrictJSON.parse(text, bounds: bounds) })
    }

    /// 校验已通过 StrictJSON 解析的工作流 JSONValue（如清单内联工作流）；
    /// path 为该工作流在宿主文档中的定位。
    public static func validate(
        json: JSONValue, path: JSONPath
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        issues.append(contentsOf: schemaIssues(json))
        guard issues.isEmpty else { return issues }
        let definition: WorkflowDefinition
        do {
            definition = try WorkflowDefinition(json: json, path: path)
        } catch let issue as ManifestValidationIssue {
            issues.append(issue)
            return issues
        } catch {
            issues.append(unknownFailure(error, path: path))
            return issues
        }
        issues.append(contentsOf: semanticIssues(definition))
        return issues
    }

    // MARK: - 通用管线

    private static func validateJSON(
        with parse: () throws -> JSONValue
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        let json: JSONValue
        do {
            json = try parse()
        } catch let error as StrictJSONError {
            return [strictJSONIssue(error)]
        } catch {
            return [unknownFailure(error, path: .root)]
        }
        issues.append(contentsOf: schemaIssues(json))
        guard issues.isEmpty else { return issues }
        let definition: WorkflowDefinition
        do {
            definition = try WorkflowDefinition(json: json, path: .root)
        } catch let issue as ManifestValidationIssue {
            issues.append(issue)
            return issues
        } catch {
            issues.append(unknownFailure(error, path: .root))
            return issues
        }
        issues.append(contentsOf: semanticIssues(definition))
        return issues
    }

    private static func strictJSONIssue(_ error: StrictJSONError) -> ManifestValidationIssue {
        let path: JSONPath
        switch error {
        case .duplicateKey(let keyPath), .unsafeInteger(let keyPath),
            .depthLimitExceeded(_, let keyPath), .stringLimitExceeded(_, let keyPath),
            .elementLimitExceeded(_, let keyPath):
            path = keyPath
        default:
            path = .root
        }
        return ManifestValidationIssue(
            path: path,
            code: .invalidJSON("\(error)"),
            message: "严格 JSON 解析失败：\(error)"
        )
    }

    private static func unknownFailure(_ error: Error, path: JSONPath) -> ManifestValidationIssue {
        ManifestValidationIssue(
            path: path,
            code: .decodeFailure("\(error)"),
            message: "未预期的解码失败：\(error)"
        )
    }

    /// 冻结 Schema 校验段。
    private static func schemaIssues(_ json: JSONValue) -> [ManifestValidationIssue] {
        let schema: JSONSchema
        do {
            schema = try ManifestSchemas.workflowSchema()
        } catch {
            return [ManifestValidationIssue(
                path: .root,
                code: .schemaFailure("\(error)"),
                message: "冻结工作流 Schema 构造失败：\(error)"
            )]
        }
        return schema.validate(json).map { failure in
            // additionalProperties 冲突在语义上就是"未知字段"，映射为专用类别。
            let code: ManifestValidationCode
            if case .additionalPropertyForbidden(let key) = failure.reason {
                code = .unknownField(key)
            } else {
                code = .schemaFailure("\(failure)")
            }
            return ManifestValidationIssue(
                path: failure.path,
                code: code,
                message: "冻结 Schema 校验失败：\(failure)"
            )
        }
    }

    // MARK: - 语义校验

    /// 工作流语义校验：节点唯一性、依赖完整性、无环、参数引用与命令引用。
    static func semanticIssues(_ definition: WorkflowDefinition) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var nodePaths: [JSONPath] = []
        nodePaths.reserveCapacity(definition.nodes.count)
        for index in definition.nodes.indices {
            nodePaths.append(
                JSONPath([.key("nodes"), .index(index)])
            )
        }
        let indexByID = Dictionary(
            definition.nodes.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        issues.append(contentsOf: duplicateNodeIssues(definition, nodePaths: nodePaths))
        issues.append(contentsOf: dependencyIssues(definition, nodePaths: nodePaths, indexByID: indexByID))
        issues.append(contentsOf: commandIssues(definition, nodePaths: nodePaths))
        issues.append(contentsOf: parameterIssues(definition, nodePaths: nodePaths, indexByID: indexByID))
        issues.append(contentsOf: cycleIssues(definition, nodePaths: nodePaths, indexByID: indexByID))
        return issues
    }

    private static func duplicateNodeIssues(
        _ definition: WorkflowDefinition, nodePaths: [JSONPath]
    ) -> [ManifestValidationIssue] {
        var seen: Set<String> = []
        var reported: Set<String> = []
        var issues: [ManifestValidationIssue] = []
        for (index, node) in definition.nodes.enumerated() {
            if !seen.insert(node.id).inserted, reported.insert(node.id).inserted {
                issues.append(ManifestValidationIssue(
                    path: nodePaths[index].appending(key: "id"),
                    code: .duplicateNode(node.id),
                    message: "节点 ID 重复：\(node.id)"
                ))
            }
        }
        return issues
    }

    private static func dependencyIssues(
        _ definition: WorkflowDefinition, nodePaths: [JSONPath],
        indexByID: [String: Int]
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        for (index, node) in definition.nodes.enumerated() {
            for (offset, dependency) in node.dependsOn.enumerated() {
                let dependencyPath = nodePaths[index]
                    .appending(key: "dependsOn").appending(index: offset)
                if dependency.isEmpty {
                    issues.append(ManifestValidationIssue(
                        path: dependencyPath,
                        code: .invalidIdentifier("依赖节点 ID 为空"),
                        message: "dependsOn 条目不能为空"
                    ))
                    continue
                }
                if indexByID[dependency] == nil {
                    issues.append(ManifestValidationIssue(
                        path: dependencyPath,
                        code: .danglingDependency(dependency),
                        message: "悬挂依赖引用：节点 \(node.id) 依赖不存在的节点 \(dependency)"
                    ))
                }
            }
        }
        return issues
    }

    private static func commandIssues(
        _ definition: WorkflowDefinition, nodePaths: [JSONPath]
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        for (index, node) in definition.nodes.enumerated() {
            if node.type == .command && node.command == nil {
                issues.append(ManifestValidationIssue(
                    path: nodePaths[index].appending(key: "command"),
                    code: .missingField("command"),
                    message: "command 类型节点必须引用命令 ID"
                ))
            }
        }
        return issues
    }

    private static func parameterIssues(
        _ definition: WorkflowDefinition, nodePaths: [JSONPath],
        indexByID: [String: Int]
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        for (index, node) in definition.nodes.enumerated() {
            for (key, value) in node.params.sorted(by: { $0.key < $1.key }) {
                var walker = ParameterReferenceWalker(
                    nodeID: node.id, indexByID: indexByID,
                    basePath: nodePaths[index].appending(key: "params").appending(key: key)
                )
                walker.walk(value)
                issues.append(contentsOf: walker.issues)
            }
        }
        return issues
    }

    private static func cycleIssues(
        _ definition: WorkflowDefinition, nodePaths: [JSONPath],
        indexByID: [String: Int]
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var state = [Int](repeating: 0, count: definition.nodes.count)
        var stack: [Int] = []
        var visitedCycle: Set<Set<String>> = []

        func depthFirstSearch(_ nodeIndex: Int) {
            state[nodeIndex] = 1
            stack.append(nodeIndex)
            defer {
                stack.removeLast()
                state[nodeIndex] = 2
            }
            for dependency in definition.nodes[nodeIndex].dependsOn {
                guard let target = indexByID[dependency] else { continue }
                switch state[target] {
                case 0:
                    depthFirstSearch(target)
                case 1:
                    guard let start = stack.firstIndex(of: target) else { continue }
                    let cycleIDs = stack[start...].map { definition.nodes[$0].id }
                    let signature = Set(cycleIDs)
                    guard visitedCycle.insert(signature).inserted else { continue }
                    issues.append(ManifestValidationIssue(
                        path: nodePaths[nodeIndex].appending(key: "dependsOn"),
                        code: .cyclicDependency(cycleIDs + [definition.nodes[target].id]),
                        message: "工作流依赖环："
                            + (cycleIDs + [definition.nodes[target].id]).joined(separator: " → ")
                    ))
                default:
                    continue
                }
            }
        }

        for index in definition.nodes.indices where state[index] == 0 {
            depthFirstSearch(index)
        }
        return issues
    }
}

/// 参数映射中的节点结果引用扫描：字符串值形如 "${node.<id>.output}"
/// 的引用必须指向存在的其他节点；其余 "${...}" 形式一律视为无效引用。
private struct ParameterReferenceWalker {
    let nodeID: String
    let indexByID: [String: Int]
    let basePath: JSONPath
    var issues: [ManifestValidationIssue] = []

    mutating func walk(_ value: JSONValue) {
        walk(value, path: basePath)
    }

    private mutating func walk(_ value: JSONValue, path: JSONPath) {
        switch value {
        case .string(let raw):
            inspect(raw, path: path)
        case .array(let entries):
            for (index, entry) in entries.enumerated() {
                walk(entry, path: path.appending(index: index))
            }
        case .object(let entries):
            for (key, entry) in entries.sorted(by: { $0.key < $1.key }) {
                walk(entry, path: path.appending(key: key))
            }
        case .null, .bool, .number:
            break
        }
    }

    private mutating func inspect(_ raw: String, path: JSONPath) {
        guard raw.hasPrefix("${"), raw.hasSuffix("}") else { return }
        let inner = raw.dropFirst(2).dropLast()
        guard inner.hasPrefix("node.") else {
            issues.append(ManifestValidationIssue(
                path: path,
                code: .invalidParameterReference(raw),
                message: "无效参数引用：只允许 \"${node.<节点ID>.output}\" 形式"
            ))
            return
        }
        let remainder = inner.dropFirst("node.".count)
        guard remainder.hasSuffix(".output") else {
            issues.append(ManifestValidationIssue(
                path: path,
                code: .invalidParameterReference(raw),
                message: "无效参数引用：节点引用必须以 .output 结尾"
            ))
            return
        }
        let referencedID = String(remainder.dropLast(".output".count))
        if referencedID.isEmpty {
            issues.append(ManifestValidationIssue(
                path: path,
                code: .invalidParameterReference(raw),
                message: "无效参数引用：节点 ID 为空"
            ))
        } else if referencedID == nodeID {
            issues.append(ManifestValidationIssue(
                path: path,
                code: .invalidParameterReference(raw),
                message: "无效参数引用：节点 \(nodeID) 不能引用自身输出"
            ))
        } else if indexByID[referencedID] == nil {
            issues.append(ManifestValidationIssue(
                path: path,
                code: .invalidParameterReference(raw),
                message: "无效参数引用：引用不存在的节点 \(referencedID)"
            ))
        }
    }
}
