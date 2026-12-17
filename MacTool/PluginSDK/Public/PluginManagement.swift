//
// PluginManagement.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 宿主管理协议（第三层：操作/状态/录制器/列表 CRUD 进宿主统一设置页）：
// - 每个接入插件在清单声明 `<插件ID>.manage` 命令（不进菜单），
//   输入/输出均为 JSON 对象；
// - 请求以 operation 区分 describe/action/upsert/remove/move/setHotkey；
// - describe 返回结构化描述（状态行、动作、热键、列表与条目），宿主按
//   描述通用渲染，不内置任何插件业务知识；
// - 非 describe 操作返回刷新后的完整描述；业务失败返回
//   {"ok": false, "message": "..."}，不抛结构化错误，便于宿主呈现原文。
// 凭据值可经本协议在宿主表单与插件之间传递：宿主只暂存于内存、不写入设置存储，
// 已存凭据由插件描述为空串占位（留空表示保持），落盘仍只在插件自己的钥匙串。
//

import CoreTypes
import Foundation

// MARK: - 请求

/// 管理请求操作。
public enum PluginManagementOperation: String, Sendable, Equatable {
    case describe
    case action
    case upsert
    case remove
    case move
    case setHotkey
}

/// 宿主管理请求（manage 命令输入的解析形态）。
public struct PluginManagementRequest: Sendable, Equatable {
    public let operation: PluginManagementOperation
    /// 目标列表标识（upsert/remove/move）。
    public let listID: String?
    /// 目标条目标识（remove/move；upsert 时为已有条目 id，新增为 nil）。
    public let itemID: String?
    /// upsert 的条目字段值。
    public let itemValues: [String: JSONValue]
    /// 动作标识（action）。
    public let actionID: String?
    /// 移动方向（move：-1 上移 / 1 下移）。
    public let direction: Int
    /// 热键新值（setHotkey）：nil 表示未提供，.null 表示清除。
    public let hotkeyValue: JSONValue?

    public init(
        operation: PluginManagementOperation,
        listID: String? = nil,
        itemID: String? = nil,
        itemValues: [String: JSONValue] = [:],
        actionID: String? = nil,
        direction: Int = 0,
        hotkeyValue: JSONValue? = nil
    ) {
        self.operation = operation
        self.listID = listID
        self.itemID = itemID
        self.itemValues = itemValues
        self.actionID = actionID
        self.direction = direction
        self.hotkeyValue = hotkeyValue
    }

    /// 由 manage 命令输入解析；缺 operation 或未知操作返回 nil。
    public init?(json: JSONValue) {
        guard let raw = json["operation"]?.managementString,
              let operation = PluginManagementOperation(rawValue: raw) else { return nil }
        self.operation = operation
        listID = json["list"]?.managementString
        itemID = json["id"]?.managementString
        if case .object(let object)? = json["item"] {
            itemValues = object
        } else {
            itemValues = [:]
        }
        actionID = json["action"]?.managementString
        direction = json["direction"]?.managementInt ?? 0
        hotkeyValue = json["value"]
    }

    /// JSON 表示（宿主发送侧唯一来源）。
    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = ["operation": .string(operation.rawValue)]
        if let listID { object["list"] = .string(listID) }
        if let itemID { object["id"] = .string(itemID) }
        if !itemValues.isEmpty { object["item"] = .object(itemValues) }
        if let actionID { object["action"] = .string(actionID) }
        if direction != 0 { object["direction"] = .number(.int(Int64(direction))) }
        if let hotkeyValue { object["value"] = hotkeyValue }
        return .object(object)
    }

    public static func describe() -> PluginManagementRequest {
        PluginManagementRequest(operation: .describe)
    }

    public static func action(_ id: String) -> PluginManagementRequest {
        PluginManagementRequest(operation: .action, actionID: id)
    }

    public static func upsert(list: String, itemID: String?, values: [String: JSONValue]) -> PluginManagementRequest {
        PluginManagementRequest(operation: .upsert, listID: list, itemID: itemID, itemValues: values)
    }

    public static func remove(list: String, itemID: String) -> PluginManagementRequest {
        PluginManagementRequest(operation: .remove, listID: list, itemID: itemID)
    }

    public static func move(list: String, itemID: String, direction: Int) -> PluginManagementRequest {
        PluginManagementRequest(operation: .move, listID: list, itemID: itemID, direction: direction)
    }

    /// 设置热键：value 为 nil 时传 .null 表示清除（与请求 absent 区分）。
    public static func setHotkey(id: String, value: JSONValue?) -> PluginManagementRequest {
        PluginManagementRequest(operation: .setHotkey, itemID: id, hotkeyValue: value ?? .null)
    }
}

extension JSONValue {
    /// 管理协议内的宽松标量读取（非目标类型返回 nil）。
    var managementString: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    var managementInt: Int? {
        if case .number(let number) = self, let value = number.intValue {
            return Int(value)
        }
        return nil
    }

    var managementBool: Bool? {
        if case .bool(let bool) = self { return bool }
        return nil
    }
}

// MARK: - 描述（describe 响应）

/// 状态行：插件格式化好的单行键值（值恒为展示字符串）。
public struct PluginManagementStatusItem: Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let label: String
    public let value: String
    /// 可选数值分数（0...1，构造时钳制）：供宿主在菜单栏标题槽以圆环等图形呈现，
    /// 无此字段的行在图形样式下回退默认图标。旧宿主忽略该字段（仅文本呈现）。
    public let fraction: Double?
    /// 可选分层数值（外→内各层比例，元素 -1 表示该层不存在）：供多层圆环呈现
    /// （如一家供应商内 5 小时/7 天/30 天三层额度）。与 fraction 可并存：
    /// 单层圆环用 fraction，多层圆环用 fractions 的现存层。旧宿主忽略该字段。
    public let fractions: [Double]?
    /// 分层标签（与 fractions 同序平行数组，如 ["5 小时", "7 天", "30 天"]）：
    /// 供宿主下拉明细逐层标注；缺省时宿主以「第 N 层」兜底。
    public let fractionLabels: [String]?
    /// 分层到期文案（与 fractions 同序平行数组，空串表示该层无到期时间）：
    /// 插件已格式化好的展示字符串，供宿主下拉明细逐层显示；缺省时宿主不显示。
    public let fractionResetTexts: [String]?
    /// 图标短标签（如供应商名）：宿主在菜单栏多圆环合成图中画在该行圆环前方；
    /// 缺省不绘制任何文字（仅圆环）。与 fractions 并行出现时按行对齐。
    public let iconLabel: String?
    /// 可选：该状态项的配置在插件自有窗口中（宿主仅当插件声明了
    /// settings 命令时在行尾呈现「去配置」入口；缺省 false 时旧宿主/旧插件互不影响）。
    public let opensSettings: Bool

    public init(
        key: String, label: String, value: String,
        fraction: Double? = nil, fractions: [Double]? = nil, fractionLabels: [String]? = nil,
        fractionResetTexts: [String]? = nil, iconLabel: String? = nil,
        opensSettings: Bool = false
    ) {
        self.key = key
        self.label = label
        self.value = value
        self.fraction = fraction.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        self.fractions = fractions?.map { layer in
            layer.isFinite ? (layer < 0 ? -1.0 : min(layer, 1.0)) : -1.0
        }
        self.fractionLabels = fractionLabels
        self.fractionResetTexts = fractionResetTexts
        self.iconLabel = iconLabel
        self.opensSettings = opensSettings
    }

    public init?(json: JSONValue) {
        guard let key = json["key"]?.managementString,
              let label = json["label"]?.managementString,
              let value = json["value"]?.managementString else { return nil }
        var fraction: Double?
        if case .number(let number)? = json["fraction"] {
            fraction = number.doubleValue
        }
        var fractions: [Double]?
        if case .array(let numbers)? = json["fractions"] {
            fractions = numbers.map { item in
                if case .number(let number) = item { return number.doubleValue }
                return -1
            }
        }
        var fractionLabels: [String]?
        if case .array(let strings)? = json["fractionLabels"] {
            // 保序对齐：非字符串元素占位空串（宿主按下标兜底「第 N 层」）。
            fractionLabels = strings.map { item in
                if case .string(let string) = item { return string }
                return ""
            }
        }
        var fractionResetTexts: [String]?
        if case .array(let strings)? = json["fractionResetTexts"] {
            // 保序对齐：非字符串元素占位空串（宿主按下标视为该层无到期时间）。
            fractionResetTexts = strings.map { item in
                if case .string(let string) = item { return string }
                return ""
            }
        }
        self.init(
            key: key, label: label, value: value,
            fraction: fraction, fractions: fractions, fractionLabels: fractionLabels,
            fractionResetTexts: fractionResetTexts,
            iconLabel: json["iconLabel"]?.managementString,
            opensSettings: json["opensSettings"]?.managementBool ?? false
        )
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "key": .string(key), "label": .string(label), "value": .string(value)
        ]
        if opensSettings { object["opensSettings"] = .bool(true) }
        if let fraction, let number = try? JSONNumber(fraction) {
            object["fraction"] = .number(number)
        }
        if let fractions {
            object["fractions"] = .array(fractions.map { layer in
                (try? JSONNumber(layer)).map(JSONValue.number) ?? .null
            })
        }
        if let fractionLabels {
            object["fractionLabels"] = .array(fractionLabels.map(JSONValue.string))
        }
        if let fractionResetTexts {
            object["fractionResetTexts"] = .array(fractionResetTexts.map(JSONValue.string))
        }
        if let iconLabel {
            object["iconLabel"] = .string(iconLabel)
        }
        return .object(object)
    }
}

/// 动作：宿主按钮行的一项；破坏性/需确认动作由插件在执行侧或宿主确认。
public struct PluginManagementAction: Sendable, Equatable, Identifiable {
    public var id: String { key }
    /// 动作标识（插件内稳定名）。
    public let key: String
    public let title: String
    /// 破坏性动作（宿主以删除色呈现并弹确认）。
    public let destructive: Bool
    /// 执行前需用户确认（宿主弹确认框，插件侧可再确认敏感操作）。
    public let needsConfirmation: Bool
    /// 可选可用性（nil = 可用）：插件按自身状态（如保险库开闭）给出；
    /// false 时宿主禁用按钮并呈现 disabledReason。缺省不写出，旧端互不影响。
    public let isEnabled: Bool?
    /// 不可用原因（仅 isEnabled == false 时呈现）。
    public let disabledReason: String?
    /// 可选确认文案（设置时替代宿主默认确认语，说明具体后果）。
    public let confirmationMessage: String?

    public init(
        key: String, title: String, destructive: Bool = false, needsConfirmation: Bool = false,
        isEnabled: Bool? = nil, disabledReason: String? = nil, confirmationMessage: String? = nil
    ) {
        self.key = key
        self.title = title
        self.destructive = destructive
        self.needsConfirmation = needsConfirmation
        self.isEnabled = isEnabled
        self.disabledReason = disabledReason
        self.confirmationMessage = confirmationMessage
    }

    public init?(json: JSONValue) {
        guard let key = json["id"]?.managementString,
              let title = json["title"]?.managementString else { return nil }
        self.init(
            key: key, title: title,
            destructive: json["destructive"]?.managementBool ?? false,
            needsConfirmation: json["needsConfirmation"]?.managementBool ?? false,
            isEnabled: json["isEnabled"]?.managementBool,
            disabledReason: json["disabledReason"]?.managementString,
            confirmationMessage: json["confirmationMessage"]?.managementString
        )
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(key), "title": .string(title),
            "destructive": .bool(destructive), "needsConfirmation": .bool(needsConfirmation)
        ]
        if let isEnabled { object["isEnabled"] = .bool(isEnabled) }
        if let disabledReason { object["disabledReason"] = .string(disabledReason) }
        if let confirmationMessage { object["confirmationMessage"] = .string(confirmationMessage) }
        return .object(object)
    }
}

/// 热键项：独立于列表的录制器字段（唤出键、捕获键等单值热键）。
public struct PluginManagementHotkey: Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let title: String
    /// 编码种类：hotkey（{key,modifiers} 碳键码）/ inputChord / keySpec（字符串）。
    public let kind: String
    /// 当前值展示标签（插件计算，宿主不复刻键名表）。
    public let label: String
    /// 当前值（未设置时为 .null）。
    public let value: JSONValue

    public init(key: String, title: String, kind: String, label: String, value: JSONValue) {
        self.key = key
        self.title = title
        self.kind = kind
        self.label = label
        self.value = value
    }

    public init?(json: JSONValue) {
        guard let key = json["id"]?.managementString,
              let title = json["title"]?.managementString else { return nil }
        self.init(
            key: key, title: title,
            kind: json["kind"]?.managementString ?? "hotkey",
            label: json["label"]?.managementString ?? "",
            value: json["value"] ?? .null
        )
    }

    public var jsonValue: JSONValue {
        .object([
            "id": .string(key), "title": .string(title), "kind": .string(kind),
            "label": .string(label), "value": value
        ])
    }
}

/// 列表字段种类（宿主编辑器据此选择控件）。
public enum PluginManagementFieldKind: String, Sendable, Equatable, CaseIterable {
    case string
    case bool
    case integer
    case number
    case enumeration
    /// 碳键码热键对象 {key, modifiers}（可空）。
    case hotkey
    /// 输入绑定组合 {key:{type,code}, modifiers}（可空）。
    case inputChord
    /// 语音键名串（如 cmd+shift+d / f9）（可空）。
    case keySpec
    case stringArray
    /// 应用包路径（宿主编辑器提供应用选择器）。
    case applicationPath
}

/// 管理字段显隐条件：编辑器草稿中条件字段的值 ∈ equalsValues 时本字段可见，
/// 否则隐藏（隐藏字段的值仍随表单原样提交，不清空）。JSON 形态：
/// 单值 {"field": F, "equals": V}，多值 {"field": F, "oneOf": [V...]}。
public struct PluginManagementVisibleWhen: Sendable, Equatable {
    /// 条件所指字段名（同列表字段 key）。
    public let field: String
    /// 草稿值须命中其一的目标值集（非空）。
    public let equalsValues: [JSONValue]

    public init(field: String, equals: JSONValue) {
        self.field = field
        self.equalsValues = [equals]
    }

    public init(field: String, equalsValues: [JSONValue]) {
        self.field = field
        self.equalsValues = equalsValues
    }

    /// 对编辑器草稿求值：条件字段缺失视为不满足（不可见）。
    public func isSatisfied(by values: [String: JSONValue]) -> Bool {
        guard let current = values[field] else { return false }
        return equalsValues.contains(current)
    }

    public init?(json: JSONValue) {
        guard case .object(let object) = json,
              case .string(let field)? = object["field"], !field.isEmpty else { return nil }
        if let equals = object["equals"] {
            self.init(field: field, equals: equals)
        } else if case .array(let candidates)? = object["oneOf"], !candidates.isEmpty {
            self.init(field: field, equalsValues: candidates)
        } else {
            return nil
        }
    }

    public var jsonValue: JSONValue {
        if equalsValues.count == 1 {
            return .object(["field": .string(field), "equals": equalsValues[0]])
        }
        return .object(["field": .string(field), "oneOf": .array(equalsValues)])
    }
}

/// 列表字段：条目编辑表单的一项。
public struct PluginManagementField: Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let title: String
    public let kind: PluginManagementFieldKind
    public let required: Bool
    /// 只读字段：编辑表单仅展示，不回写。
    public let readonly: Bool
    /// 枚举可选值（enumeration 专用）。
    public let enumValues: [JSONValue]
    /// 枚举展示标题（值字符串形态 → 标题）。
    public let enumTitles: [String: String]
    /// 显隐条件（nil 表示恒可见；见 PluginManagementVisibleWhen）。
    public let visibleWhen: PluginManagementVisibleWhen?
    /// 秘密字段：宿主以安全输入呈现；描述中的值恒为空串，
    /// upsert 时留空表示保持已存秘密不变。
    public let isSecret: Bool
    /// 输入占位提示（可选）。
    public let placeholder: String?

    public init(
        key: String, title: String, kind: PluginManagementFieldKind,
        required: Bool = false, readonly: Bool = false,
        enumValues: [JSONValue] = [], enumTitles: [String: String] = [:],
        visibleWhen: PluginManagementVisibleWhen? = nil,
        isSecret: Bool = false, placeholder: String? = nil
    ) {
        self.key = key
        self.title = title
        self.kind = kind
        self.required = required
        self.readonly = readonly
        self.enumValues = enumValues
        self.enumTitles = enumTitles
        self.visibleWhen = visibleWhen
        self.isSecret = isSecret
        self.placeholder = placeholder
    }

    public init?(json: JSONValue) {
        guard let key = json["key"]?.managementString,
              let title = json["title"]?.managementString,
              let rawKind = json["kind"]?.managementString,
              let kind = PluginManagementFieldKind(rawValue: rawKind) else { return nil }
        var values: [JSONValue] = []
        if case .array(let array)? = json["enum"] { values = array }
        var titles: [String: String] = [:]
        if case .object(let object)? = json["enumTitles"] {
            for (k, v) in object { if let s = v.managementString { titles[k] = s } }
        }
        self.init(
            key: key, title: title, kind: kind,
            required: json["required"]?.managementBool ?? false,
            readonly: json["readonly"]?.managementBool ?? false,
            enumValues: values, enumTitles: titles,
            visibleWhen: json["visibleWhen"].flatMap(PluginManagementVisibleWhen.init(json:)),
            isSecret: json["secret"]?.managementBool ?? false,
            placeholder: json["placeholder"]?.managementString
        )
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "key": .string(key), "title": .string(title), "kind": .string(kind.rawValue),
            "required": .bool(required), "readonly": .bool(readonly)
        ]
        if !enumValues.isEmpty { object["enum"] = .array(enumValues) }
        if !enumTitles.isEmpty {
            object["enumTitles"] = .object(enumTitles.mapValues { .string($0) })
        }
        if let visibleWhen { object["visibleWhen"] = visibleWhen.jsonValue }
        if isSecret { object["secret"] = .bool(true) }
        if let placeholder { object["placeholder"] = .string(placeholder) }
        return .object(object)
    }
}

/// 列表条目：标识 + 字段值（值形态与字段 kind 对应）。
public struct PluginManagementItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let values: [String: JSONValue]

    public init(id: String, values: [String: JSONValue]) {
        self.id = id
        self.values = values
    }

    public init?(json: JSONValue) {
        guard let id = json["id"]?.managementString else { return nil }
        var values: [String: JSONValue] = [:]
        if case .object(let object)? = json["values"] { values = object }
        self.init(id: id, values: values)
    }

    public var jsonValue: JSONValue {
        .object(["id": .string(id), "values": .object(values)])
    }
}

/// 管理列表：宿主通用列表编辑器的数据源（单值设置也可建模为单条目列表）。
public struct PluginManagementList: Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let title: String
    public let fields: [PluginManagementField]
    public let items: [PluginManagementItem]
    public let canCreate: Bool
    public let canUpdate: Bool
    public let canDelete: Bool
    public let canMove: Bool
    /// 删除按钮标题（缺省「删除」；如「取消固定」）。
    public let deleteTitle: String
    /// 新增按钮标题（缺省「添加」）。
    public let createTitle: String
    /// 行摘要字段序（首项为主标题，其余拼副标题；缺省按字段序前两项）。
    public let summaryKeys: [String]
    /// 空列表提示。
    public let emptyText: String
    /// 链接字段键（nil 表示无）：该字段为字符串值时宿主行尾提供一键复制按钮。
    public let urlKey: String?
    /// 保存前确认文案（nil 表示不确认）：外发数据等服务在写入前由宿主提示。
    public let confirmMessage: String?

    public init(
        key: String, title: String,
        fields: [PluginManagementField], items: [PluginManagementItem],
        canCreate: Bool = false, canUpdate: Bool = false,
        canDelete: Bool = false, canMove: Bool = false,
        deleteTitle: String = "删除", createTitle: String = "添加",
        summaryKeys: [String] = [], emptyText: String = "暂无条目",
        urlKey: String? = nil, confirmMessage: String? = nil
    ) {
        self.key = key
        self.title = title
        self.fields = fields
        self.items = items
        self.canCreate = canCreate
        self.canUpdate = canUpdate
        self.canDelete = canDelete
        self.canMove = canMove
        self.deleteTitle = deleteTitle
        self.createTitle = createTitle
        self.summaryKeys = summaryKeys
        self.emptyText = emptyText
        self.urlKey = urlKey
        self.confirmMessage = confirmMessage
    }

    public init?(json: JSONValue) {
        guard let key = json["id"]?.managementString,
              let title = json["title"]?.managementString else { return nil }
        func fieldsFrom(_ name: String) -> [PluginManagementField] {
            guard case .array(let array)? = json[name] else { return [] }
            return array.compactMap(PluginManagementField.init(json:))
        }
        func itemsFrom(_ name: String) -> [PluginManagementItem] {
            guard case .array(let array)? = json[name] else { return [] }
            return array.compactMap(PluginManagementItem.init(json:))
        }
        var summary: [String] = []
        if case .array(let array)? = json["summaryKeys"] {
            summary = array.compactMap(\.managementString)
        }
        self.init(
            key: key, title: title,
            fields: fieldsFrom("fields"), items: itemsFrom("items"),
            canCreate: json["canCreate"]?.managementBool ?? false,
            canUpdate: json["canUpdate"]?.managementBool ?? false,
            canDelete: json["canDelete"]?.managementBool ?? false,
            canMove: json["canMove"]?.managementBool ?? false,
            deleteTitle: json["deleteTitle"]?.managementString ?? "删除",
            createTitle: json["createTitle"]?.managementString ?? "添加",
            summaryKeys: summary,
            emptyText: json["emptyText"]?.managementString ?? "暂无条目",
            urlKey: json["urlKey"]?.managementString,
            confirmMessage: json["confirmMessage"]?.managementString
        )
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(key), "title": .string(title),
            "fields": .array(fields.map(\.jsonValue)),
            "items": .array(items.map(\.jsonValue)),
            "canCreate": .bool(canCreate), "canUpdate": .bool(canUpdate),
            "canDelete": .bool(canDelete), "canMove": .bool(canMove),
            "deleteTitle": .string(deleteTitle), "createTitle": .string(createTitle),
            "summaryKeys": .array(summaryKeys.map { .string($0) }),
            "emptyText": .string(emptyText)
        ]
        if let urlKey { object["urlKey"] = .string(urlKey) }
        if let confirmMessage { object["confirmMessage"] = .string(confirmMessage) }
        return .object(object)
    }
}

/// 管理描述：describe 与各变更操作的返回（另可带 ok/message 业务结果字段）。
public struct PluginManagementDescriptor: Sendable, Equatable {
    public let status: [PluginManagementStatusItem]
    public let actions: [PluginManagementAction]
    public let hotkeys: [PluginManagementHotkey]
    public let lists: [PluginManagementList]

    public init(
        status: [PluginManagementStatusItem] = [],
        actions: [PluginManagementAction] = [],
        hotkeys: [PluginManagementHotkey] = [],
        lists: [PluginManagementList] = []
    ) {
        self.status = status
        self.actions = actions
        self.hotkeys = hotkeys
        self.lists = lists
    }

    /// 由 describe 返回解析；任一区段缺失按空处理（旧插件返回非描述对象时为空描述）。
    public init(json: JSONValue) {
        func parse<T>(_ name: String, _ make: (JSONValue) -> T?) -> [T] {
            guard case .array(let array)? = json[name] else { return [] }
            return array.compactMap(make)
        }
        status = parse("status", PluginManagementStatusItem.init(json:))
        actions = parse("actions", PluginManagementAction.init(json:))
        hotkeys = parse("hotkeys", PluginManagementHotkey.init(json:))
        lists = parse("lists", PluginManagementList.init(json:))
    }

    public var jsonValue: JSONValue {
        jsonValue(message: nil)
    }

    /// 附提示信息的管理返回（宿主呈现为信息行，不替换失败语义）。
    public func jsonValue(message: String?) -> JSONValue {
        var object: [String: JSONValue] = [
            "ok": .bool(true),
            "status": .array(status.map(\.jsonValue)),
            "actions": .array(actions.map(\.jsonValue)),
            "hotkeys": .array(hotkeys.map(\.jsonValue)),
            "lists": .array(lists.map(\.jsonValue))
        ]
        if let message { object["message"] = .string(message) }
        return .object(object)
    }

    /// 业务失败返回（宿主呈现 message，不替换当前描述）。
    public static func failure(_ message: String) -> JSONValue {
        .object(["ok": .bool(false), "message": .string(message)])
    }

    /// 是否为业务失败返回。
    public static func failureMessage(in json: JSONValue) -> String? {
        guard json["ok"]?.managementBool == false else { return nil }
        return json["message"]?.managementString ?? "操作失败"
    }
}
