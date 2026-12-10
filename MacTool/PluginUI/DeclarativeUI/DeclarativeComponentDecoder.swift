//
// DeclarativeComponentDecoder.swift
// MacTool 插件平台 · PluginUI 模块 · DeclarativeUI
//
// 声明式组件树严格解码器（T41）：信封校验（kind 白名单、id 非空
// 且同树唯一、未知字段拒绝）、子节点递归、深度/节点数/文本长度
// 上限与远程图像源显式拒绝；错误结构化且绝不回显输入原文。
// 只导入 PluginSDK（传递 CoreTypes）与 Foundation。
//

import Foundation
import PluginSDK

// MARK: - 解码错误

/// 组件树解码失败：路径 + 类别；绝不携带输入原文值。
public struct DeclarativeComponentDecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 失败类别（不含原文载荷；字段名仅结构键名）。
    public enum Code: Equatable, Sendable {
        /// 节点不是 JSON 对象。
        case notAnObject
        /// 缺少 kind 字段。
        case missingKind
        /// kind 不在白名单内。
        case unknownKind
        /// 缺少必需字段（载荷为字段名）。
        case missingField(String)
        /// 出现白名单外字段（载荷为字段名）。
        case unknownField(String)
        /// 字段值非法（载荷为字段名，不回显值）。
        case invalidValue(String)
        /// 图像源为远程 URL（http(s):// 等），显式拒绝。
        case remoteImageSourceForbidden
        /// 同树出现重复节点标识。
        case duplicateID
        /// 超过深度上限。
        case depthLimitExceeded(limit: Int)
        /// 超过总节点数上限。
        case nodeLimitExceeded(limit: Int)
    }

    /// 失败定位路径。
    public var path: JSONPath
    /// 失败类别。
    public var code: Code

    /// 公开构造。
    public init(path: JSONPath, code: Code) {
        self.path = path
        self.code = code
    }

    public var description: String {
        "\(path): \(Self.describe(code))"
    }

    private static func describe(_ code: Code) -> String {
        switch code {
        case .notAnObject: return "组件节点必须是 JSON 对象"
        case .missingKind: return "组件节点缺少 kind"
        case .unknownKind: return "未知组件种类"
        case .missingField(let field): return "缺少必需字段 \(field)"
        case .unknownField(let field): return "未知字段 \(field)"
        case .invalidValue(let field): return "字段值非法 \(field)"
        case .remoteImageSourceForbidden: return "拒绝远程图像源"
        case .duplicateID: return "组件标识重复"
        case .depthLimitExceeded(let limit): return "组件树深度超过上限 \(limit)"
        case .nodeLimitExceeded(let limit): return "组件树节点数超过上限 \(limit)"
        }
    }
}

// MARK: - 解码器

/// 组件树严格解码器（模块内部实现）：信封校验、递归与上限记账。
enum DeclarativeComponentDecoder {
    /// 解码过程状态：节点计数与已见标识集合。
    struct State {
        var nodeCount = 0
        var seenIDs: Set<String> = []
    }

    /// 解码单个节点（递归子节点）。
    static func decodeNode(
        _ json: JSONValue, path: JSONPath, depth: Int, state: inout State
    ) throws -> DeclarativeComponent {
        guard depth <= DeclarativeComponentLimits.maxDepth else {
            throw DeclarativeComponentDecodeError(
                path: path,
                code: .depthLimitExceeded(limit: DeclarativeComponentLimits.maxDepth)
            )
        }
        state.nodeCount += 1
        guard state.nodeCount <= DeclarativeComponentLimits.maxNodeCount else {
            throw DeclarativeComponentDecodeError(
                path: path,
                code: .nodeLimitExceeded(limit: DeclarativeComponentLimits.maxNodeCount)
            )
        }
        guard case .object(let object) = json else {
            throw DeclarativeComponentDecodeError(path: path, code: .notAnObject)
        }
        // kind：必填、字符串、白名单内。
        guard let kindValue = object["kind"] else {
            throw DeclarativeComponentDecodeError(path: path, code: .missingKind)
        }
        guard case .string(let kindRaw) = kindValue else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "kind"), code: .invalidValue("kind")
            )
        }
        let kind: DeclarativeComponentKind
        switch kindRaw {
        case "form": kind = .form
        case "list": kind = .list
        case "table": kind = .table
        case "text": kind = .text
        case "image": kind = .image
        case "button": kind = .button
        default:
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "kind"), code: .unknownKind
            )
        }
        // id：必填、非空、长度受限、同树唯一。
        let id = try requiredBoundedString(
            object, key: "id", path: path,
            maxScalars: DeclarativeComponentLimits.maxIDScalars
        )
        guard state.seenIDs.insert(id).inserted else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "id"), code: .duplicateID
            )
        }
        switch kind {
        case .form:
            try rejectUnknownFields(object, allowed: ["kind", "id", "title", "children"], path: path)
            let title = try optionalBoundedString(
                object, key: "title", path: path,
                maxScalars: DeclarativeComponentLimits.maxTitleScalars
            )
            let children = try decodeChildren(object, path: path, depth: depth, state: &state)
            return .form(id: id, title: title, children: children)
        case .list:
            try rejectUnknownFields(object, allowed: ["kind", "id", "children"], path: path)
            let children = try decodeChildren(object, path: path, depth: depth, state: &state)
            return .list(id: id, children: children)
        case .table:
            try rejectUnknownFields(object, allowed: ["kind", "id", "columns", "rows"], path: path)
            let columns = try decodeColumns(object, path: path)
            let rows = try decodeRows(object, path: path, columnCount: columns.count)
            return .table(id: id, columns: columns, rows: rows)
        case .text:
            try rejectUnknownFields(object, allowed: ["kind", "id", "text"], path: path)
            let text = try requiredStringAllowEmpty(
                object, key: "text", path: path,
                maxScalars: DeclarativeComponentLimits.maxTextScalars
            )
            return .text(id: id, text: text)
        case .image:
            try rejectUnknownFields(
                object, allowed: ["kind", "id", "source", "accessibilityLabel"], path: path
            )
            let source = try decodeImageSource(object, path: path)
            let label = try optionalBoundedString(
                object, key: "accessibilityLabel", path: path,
                maxScalars: DeclarativeComponentLimits.maxTitleScalars
            )
            return .image(id: id, source: source, accessibilityLabel: label)
        case .button:
            try rejectUnknownFields(object, allowed: ["kind", "id", "title", "command"], path: path)
            let title = try requiredBoundedString(
                object, key: "title", path: path,
                maxScalars: DeclarativeComponentLimits.maxTitleScalars
            )
            let commandRaw = try requiredStringAllowEmpty(
                object, key: "command", path: path,
                maxScalars: DeclarativeComponentLimits.maxImageSourceScalars
            )
            let commandID: CommandID
            do {
                commandID = try CommandID(commandRaw)
            } catch {
                throw DeclarativeComponentDecodeError(
                    path: path.appending(key: "command"), code: .invalidValue("command")
                )
            }
            return .button(id: id, title: title, commandID: commandID)
        }
    }

    /// 组件种类（解码内部分类）。
    enum DeclarativeComponentKind {
        case form, list, table, text, image, button
    }

    /// 解码子节点数组（form/list 的 children 必填）。
    private static func decodeChildren(
        _ object: [String: JSONValue], path: JSONPath, depth: Int, state: inout State
    ) throws -> [DeclarativeComponent] {
        guard let value = object["children"] else {
            throw DeclarativeComponentDecodeError(
                path: path, code: .missingField("children")
            )
        }
        guard case .array(let entries) = value else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "children"), code: .invalidValue("children")
            )
        }
        var children: [DeclarativeComponent] = []
        children.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            children.append(try decodeNode(
                entry,
                path: path.appending(key: "children").appending(index: index),
                depth: depth + 1,
                state: &state
            ))
        }
        return children
    }

    /// 解码表格列（至少一列，列标识不重复）。
    private static func decodeColumns(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> [DeclarativeTableColumn] {
        guard let value = object["columns"] else {
            throw DeclarativeComponentDecodeError(path: path, code: .missingField("columns"))
        }
        guard case .array(let entries) = value else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "columns"), code: .invalidValue("columns")
            )
        }
        guard !entries.isEmpty else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "columns"), code: .invalidValue("columns")
            )
        }
        var columns: [DeclarativeTableColumn] = []
        var seen: Set<String> = []
        for (index, entry) in entries.enumerated() {
            let columnPath = path.appending(key: "columns").appending(index: index)
            guard case .object(let columnObject) = entry else {
                throw DeclarativeComponentDecodeError(path: columnPath, code: .notAnObject)
            }
            try rejectUnknownFields(columnObject, allowed: ["id", "title"], path: columnPath)
            let columnID = try requiredBoundedString(
                columnObject, key: "id", path: columnPath,
                maxScalars: DeclarativeComponentLimits.maxIDScalars
            )
            let title = try requiredBoundedString(
                columnObject, key: "title", path: columnPath,
                maxScalars: DeclarativeComponentLimits.maxTitleScalars
            )
            guard seen.insert(columnID).inserted else {
                throw DeclarativeComponentDecodeError(
                    path: columnPath.appending(key: "id"), code: .invalidValue("columns")
                )
            }
            columns.append(DeclarativeTableColumn(id: columnID, title: title))
        }
        return columns
    }

    /// 解码表格行（单元格数须与列数一致，行标识不重复）。
    private static func decodeRows(
        _ object: [String: JSONValue], path: JSONPath, columnCount: Int
    ) throws -> [DeclarativeTableRow] {
        guard let value = object["rows"] else {
            throw DeclarativeComponentDecodeError(path: path, code: .missingField("rows"))
        }
        guard case .array(let entries) = value else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: "rows"), code: .invalidValue("rows")
            )
        }
        var rows: [DeclarativeTableRow] = []
        var seen: Set<String> = []
        for (index, entry) in entries.enumerated() {
            let rowPath = path.appending(key: "rows").appending(index: index)
            guard case .object(let rowObject) = entry else {
                throw DeclarativeComponentDecodeError(path: rowPath, code: .notAnObject)
            }
            try rejectUnknownFields(rowObject, allowed: ["id", "cells"], path: rowPath)
            let rowID = try requiredBoundedString(
                rowObject, key: "id", path: rowPath,
                maxScalars: DeclarativeComponentLimits.maxIDScalars
            )
            guard seen.insert(rowID).inserted else {
                throw DeclarativeComponentDecodeError(
                    path: rowPath.appending(key: "id"), code: .invalidValue("rows")
                )
            }
            guard let cellsValue = rowObject["cells"] else {
                throw DeclarativeComponentDecodeError(
                    path: rowPath, code: .missingField("cells")
                )
            }
            guard case .array(let cellValues) = cellsValue,
                cellValues.count == columnCount else {
                throw DeclarativeComponentDecodeError(
                    path: rowPath.appending(key: "cells"), code: .invalidValue("cells")
                )
            }
            var cells: [String] = []
            cells.reserveCapacity(cellValues.count)
            for cellValue in cellValues {
                guard case .string(let cell) = cellValue,
                    cell.unicodeScalars.count <= DeclarativeComponentLimits.maxTextScalars else {
                    throw DeclarativeComponentDecodeError(
                        path: rowPath.appending(key: "cells"), code: .invalidValue("cells")
                    )
                }
                cells.append(cell)
            }
            rows.append(DeclarativeTableRow(id: rowID, cells: cells))
        }
        return rows
    }

    /// 解码图像来源：种类白名单三类；远程 URL（http(s):// 等）显式拒绝。
    private static func decodeImageSource(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> DeclarativeImageSource {
        guard let value = object["source"] else {
            throw DeclarativeComponentDecodeError(path: path, code: .missingField("source"))
        }
        let sourcePath = path.appending(key: "source")
        guard case .object(let sourceObject) = value else {
            throw DeclarativeComponentDecodeError(path: sourcePath, code: .notAnObject)
        }
        try rejectUnknownFields(sourceObject, allowed: ["kind", "value"], path: sourcePath)
        let kindRaw = try requiredStringAllowEmpty(
            sourceObject, key: "kind", path: sourcePath, maxScalars: 32
        )
        let rawValue = try requiredStringAllowEmpty(
            sourceObject, key: "value", path: sourcePath,
            maxScalars: DeclarativeComponentLimits.maxImageSourceScalars
        )
        // 远程源显式拒绝：http/https 以及任何带 scheme 的 "://" 形式。
        let lowered = rawValue.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
            || lowered.contains("://") {
            throw DeclarativeComponentDecodeError(
                path: sourcePath.appending(key: "value"),
                code: .remoteImageSourceForbidden
            )
        }
        guard !rawValue.isEmpty,
            !rawValue.contains(" "),
            !rawValue.contains("<"), !rawValue.contains(">"),
            !rawValue.contains("\\"),
            !rawValue.hasPrefix("/"),
            rawValue.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F },
            !rawValue.split(separator: "/").contains("..") else {
            throw DeclarativeComponentDecodeError(
                path: sourcePath.appending(key: "value"), code: .invalidValue("source.value")
            )
        }
        switch kindRaw {
        case "resource":
            return .resourceReference(rawValue)
        case "symbol":
            guard let first = rawValue.first, first.isLetter,
                rawValue.allSatisfy({ character in
                    character.isASCII
                        && (character.isLowercase || character.isNumber
                            || character == "." || character == "-" || character == "_")
                }) else {
                throw DeclarativeComponentDecodeError(
                    path: sourcePath.appending(key: "value"),
                    code: .invalidValue("source.value")
                )
            }
            return .symbolName(rawValue)
        case "data":
            return .dataReference(rawValue)
        default:
            throw DeclarativeComponentDecodeError(
                path: sourcePath.appending(key: "kind"), code: .invalidValue("source.kind")
            )
        }
    }

    /// 未知字段拒绝（按字段名排序后首个确定性命中）。
    private static func rejectUnknownFields(
        _ object: [String: JSONValue], allowed: Set<String>, path: JSONPath
    ) throws {
        for key in object.keys.sorted() where !allowed.contains(key) {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: key), code: .unknownField(key)
            )
        }
    }

    /// 必需有界非空字符串。
    private static func requiredBoundedString(
        _ object: [String: JSONValue], key: String, path: JSONPath, maxScalars: Int
    ) throws -> String {
        let value = try requiredStringAllowEmpty(object, key: key, path: path, maxScalars: maxScalars)
        guard !value.isEmpty else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: key), code: .invalidValue(key)
            )
        }
        return value
    }

    /// 可选有界非空字符串：缺键或显式 null 视为无值。
    private static func optionalBoundedString(
        _ object: [String: JSONValue], key: String, path: JSONPath, maxScalars: Int
    ) throws -> String? {
        guard let value = object[key] else { return nil }
        if case .null = value { return nil }
        guard case .string(let raw) = value,
            raw.unicodeScalars.count <= maxScalars else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: key), code: .invalidValue(key)
            )
        }
        return raw
    }

    /// 必需字符串（允许空串）+ 码点上限。
    private static func requiredStringAllowEmpty(
        _ object: [String: JSONValue], key: String, path: JSONPath, maxScalars: Int
    ) throws -> String {
        guard let value = object[key] else {
            throw DeclarativeComponentDecodeError(path: path, code: .missingField(key))
        }
        guard case .string(let raw) = value else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: key), code: .invalidValue(key)
            )
        }
        guard raw.unicodeScalars.count <= maxScalars else {
            throw DeclarativeComponentDecodeError(
                path: path.appending(key: key), code: .invalidValue(key)
            )
        }
        return raw
    }
}
