//
// DeclarativeComponent.swift
// MacTool 插件平台 · PluginUI 模块 · DeclarativeUI
//
// 声明式工具界面组件模型与严格解码器（T41，
// docs/plugin-implementation-tasks.md T41）：
// - 纯值类型组件树：表单（字段列表即子节点序列）、列表（行即子
//   节点序列）、表格（列 + 行）、文本、图像、按钮；每节点携带
//   稳定标识 id；按钮只携带命令 ID（CommandID）与标题，不携带
//   任意代码或 HTML/JS 内容；
// - 图像来源仅允许三类值：资源引用、符号名（SF Symbol 口径）、
//   数据引用（不透明句柄字符串，字节由宿主注入缝隙加载）；
//   解码层显式拒绝 http(s):// 等远程图像源与一切未知组件种类，
//   错误结构化且绝不回显输入原文（仅类别与字段名）；
// - 解码器严格校验节点信封：kind 必填且在白名单内、id 非空、
//   子节点递归、未知字段拒绝；深度、总节点数与文本长度均有
//   常量上限（见 DeclarativeComponentLimits）；同树 id 必须唯一。
// - 本文件只导入 PluginSDK（传递 CoreTypes）与 Foundation，不
//   导入 AppKit/SwiftUI，不依赖 PluginKernel/PlatformServices。
//

import Foundation
import PluginSDK

// MARK: - 上限常量

/// 组件树解码上限：防止畸形声明导致无界解析或渲染面积失控。
public enum DeclarativeComponentLimits {
    /// 组件树最大嵌套深度（根节点深度为 1）。
    public static let maxDepth = 16
    /// 组件树最大节点总数（仅计组件节点，不计表格列/行）。
    public static let maxNodeCount = 256
    /// 文本节点与表格单元格的最大码点数（Unicode 码点计）。
    public static let maxTextScalars = 10_000
    /// 节点标识的最大码点数。
    public static let maxIDScalars = 128
    /// 标题（按钮/表单/列）的最大码点数，与清单标题口径一致。
    public static let maxTitleScalars = 128
    /// 图像来源引用的最大码点数。
    public static let maxImageSourceScalars = 256
}

// MARK: - 表格列与行

/// 表格列定义。
public struct DeclarativeTableColumn: Sendable, Hashable, Identifiable {
    /// 列标识（列内唯一）。
    public let id: String
    /// 列标题。
    public let title: String

    /// 公开构造（纯组装；解码入口负责校验）。
    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// 表格行定义：单元格为纯文本，数量须与列数一致（解码时校验）。
public struct DeclarativeTableRow: Sendable, Hashable, Identifiable {
    /// 行标识（表内唯一）。
    public let id: String
    /// 单元格文本序列（与列一一对应）。
    public let cells: [String]

    /// 公开构造（纯组装；解码入口负责校验）。
    public init(id: String, cells: [String]) {
        self.id = id
        self.cells = cells
    }
}

// MARK: - 图像来源

/// 图像来源：仅三类值，拒绝远程 URL 与任意 HTML/JS 内容类型。
public enum DeclarativeImageSource: Sendable, Hashable {
    /// 资源引用：包内相对资源名（不含 scheme、不以 `/` 开头、无 `..` 段）。
    case resourceReference(String)
    /// 符号名：SF Symbol 风格名称（小写字母/数字与 `.`、`-`、`_`）。
    case symbolName(String)
    /// 数据引用：不透明数据句柄字符串，字节经宿主注入缝隙加载。
    case dataReference(String)

    /// 来源种类令牌（JSON `source.kind` 取值）。
    public var kindToken: String {
        switch self {
        case .resourceReference: return "resource"
        case .symbolName: return "symbol"
        case .dataReference: return "data"
        }
    }

    /// 来源值字符串。
    public var value: String {
        switch self {
        case .resourceReference(let value), .symbolName(let value),
             .dataReference(let value):
            return value
        }
    }

    /// JSON 表示：`{"kind": "...", "value": "..."}`。
    public var jsonRepresentation: JSONValue {
        .object([
            "kind": .string(kindToken),
            "value": .string(value)
        ])
    }
}

// MARK: - 组件节点

/// 声明式组件节点：纯值类型递归枚举，每节点携带稳定标识。
public indirect enum DeclarativeComponent: Sendable, Hashable, Identifiable {
    /// 表单：字段列表即子节点序列（按序呈现），title 可选。
    case form(id: String, title: String?, children: [DeclarativeComponent])
    /// 列表：行即子节点序列。
    case list(id: String, children: [DeclarativeComponent])
    /// 表格：列定义 + 行（每行单元格数为纯文本）。
    case table(id: String, columns: [DeclarativeTableColumn], rows: [DeclarativeTableRow])
    /// 纯文本。
    case text(id: String, text: String)
    /// 图像：来源仅三类值，accessibilityLabel 可选。
    case image(id: String, source: DeclarativeImageSource, accessibilityLabel: String?)
    /// 按钮：只携带命令 ID 与标题，点击经宿主命令回调转发。
    case button(id: String, title: String, commandID: CommandID)

    /// 节点稳定标识。
    public var id: String {
        switch self {
        case .form(let id, _, _), .list(let id, _), .table(let id, _, _),
             .text(let id, _), .image(let id, _, _), .button(let id, _, _):
            return id
        }
    }

    /// 节点种类令牌（JSON `kind` 取值）。
    public var kindToken: String {
        switch self {
        case .form: return "form"
        case .list: return "list"
        case .table: return "table"
        case .text: return "text"
        case .image: return "image"
        case .button: return "button"
        }
    }

    /// 子节点序列（叶子节点为空；表格行/列不计为子组件节点）。
    public var children: [DeclarativeComponent] {
        switch self {
        case .form(_, _, let children), .list(_, let children):
            return children
        case .table, .text, .image, .button:
            return []
        }
    }

    /// JSON 表示：编码与解码往返的唯一来源（可选字段缺省时省略）。
    public var jsonRepresentation: JSONValue {
        switch self {
        case .form(let id, let title, let children):
            var object: [String: JSONValue] = [
                "kind": .string("form"),
                "id": .string(id),
                "children": .array(children.map(\.jsonRepresentation))
            ]
            if let title { object["title"] = .string(title) }
            return .object(object)
        case .list(let id, let children):
            return .object([
                "kind": .string("list"),
                "id": .string(id),
                "children": .array(children.map(\.jsonRepresentation))
            ])
        case .table(let id, let columns, let rows):
            return .object([
                "kind": .string("table"),
                "id": .string(id),
                "columns": .array(columns.map { column in
                    .object([
                        "id": .string(column.id),
                        "title": .string(column.title)
                    ])
                }),
                "rows": .array(rows.map { row in
                    .object([
                        "id": .string(row.id),
                        "cells": .array(row.cells.map { .string($0) })
                    ])
                })
            ])
        case .text(let id, let text):
            return .object([
                "kind": .string("text"),
                "id": .string(id),
                "text": .string(text)
            ])
        case .image(let id, let source, let accessibilityLabel):
            var object: [String: JSONValue] = [
                "kind": .string("image"),
                "id": .string(id),
                "source": source.jsonRepresentation
            ]
            if let accessibilityLabel {
                object["accessibilityLabel"] = .string(accessibilityLabel)
            }
            return .object(object)
        case .button(let id, let title, let commandID):
            return .object([
                "kind": .string("button"),
                "id": .string(id),
                "title": .string(title),
                "command": .string(commandID.rawValue)
            ])
        }
    }

    /// 由 JSONValue 解码组件树；严格校验信封与上限，失败抛
    /// `DeclarativeComponentDecodeError`（仅类别与字段名，不回显原文）。
    public init(json: JSONValue, path: JSONPath = .root) throws {
        var state = DeclarativeComponentDecoder.State()
        self = try DeclarativeComponentDecoder.decodeNode(
            json, path: path, depth: 1, state: &state
        )
    }
}
