//
// JSONSchema.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 受限 JSON Schema 2020-12 子集（docs/plugin-development.md 第 5.1 节，
// docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 支持：单类型或类型数组（如 ["string","null"]）、enum、const、
//   字符串 minLength/maxLength（按 Unicode 码点 unicodeScalars.count）、
//   pattern（有界匹配，过长字符串显式拒绝而不是静默跳过）、
//   数值 minimum/maximum/exclusiveMinimum/exclusiveMaximum/multipleOf
//   （全部限定安全数字）、数组 items/minItems/maxItems/uniqueItems、
//   对象 properties/required/additionalProperties（仅 bool）。
// - default 仅作为元数据保留与读取；校验器绝不自动注入默认值或改写
//   输入，缺失字段由配置层显式应用（文档第 5.1 节）；展示元数据
//   （title/description）与呈现提示（x-fieldOrder/x-enumTitles/x-widget/
//   x-group/x-density/x-icon/x-visibleWhen）同为仅元数据，校验不使用。
// - 明确拒绝 $ref（远程与本地引用均不支持）与一切未知关键字，
//   绝不让会改变校验语义的关键字被静默忽略。
// - 结构错误带 JSON Path（如 $.properties.text）；校验失败类型与
//   JSON 解析错误严格区分（见 JSONSchemaValidation.swift）。
//

import Foundation

/// 受限子集允许的字符串/字符串数组类型。
public enum JSONSchemaType: String, Sendable, Hashable, Codable, CaseIterable {
    case null
    case boolean
    case integer
    case number
    case string
    case array
    case object
}

/// Schema 子集实现上限：防止畸形 schema 导致无界解析或慢匹配。
public enum JSONSchemaLimits {
    /// schema 嵌套深度上限（items/properties 递归计层）。
    public static let maxDepth = 32
    /// pattern 文本的最大 UTF-8 字节数。
    public static let patternMaxBytes = 4096
    /// pattern 匹配的最大字符串码点数；更长输入显式拒绝（不静默跳过）。
    public static let patternMatchingMaxScalars = 10_000
}

/// Schema 结构解析失败：路径 + 原因，定位到具体键（如 `$.properties.text`）。
public struct JSONSchemaParseFailure: Error, Equatable, Sendable, CustomStringConvertible {
    /// 结构层面的失败原因。
    public enum Reason: Equatable, Sendable {
        /// schema 必须是 JSON 对象。
        case notAnObject
        /// 出现 `$ref`：本子集不支持任何引用，远程与本地一律拒绝。
        case refNotAllowed
        /// 不在受限子集内的未知关键字（绝不静默忽略）。
        case unknownKey(String)
        /// `type` 既不是合法字符串也不是非空字符串数组，或包含未知类型。
        case invalidTypeValue
        /// 该键的值类型或取值不符合子集（含负数、非布尔等）。
        case invalidValue(expected: String)
        /// 同键的约束互相冲突（如 minLength > maxLength）。
        case limitConflict(String)
        /// `enum` 必须是非空数组。
        case emptyEnum
        /// `pattern` 编译失败或超出长度上限。
        case invalidPattern(String)
        /// `required` 必须是非空、互不重复的字符串数组。
        case invalidRequired
        /// `multipleOf` 必须为正数。
        case multipleOfNotPositive
        /// schema 嵌套深度超过上限。
        case depthLimitExceeded(limit: Int)
    }

    /// 失败定位路径。
    public var path: JSONPath
    /// 失败原因。
    public var reason: Reason

    public init(path: JSONPath, reason: Reason) {
        self.path = path
        self.reason = reason
    }

    public var description: String {
        "\(path): \(reasonText)"
    }

    private var reasonText: String {
        switch reason {
        case .notAnObject:
            return "schema 必须是 JSON 对象"
        case .refNotAllowed:
            return "拒绝 $ref：受限子集不支持任何引用（含远程引用）"
        case .unknownKey(let key):
            return "受限子集不支持的关键字 \(key)"
        case .invalidTypeValue:
            return "type 必须是受限类型字符串或非空字符串数组"
        case .invalidValue(let expected):
            return "值不符合子集要求：\(expected)"
        case .limitConflict(let detail):
            return "约束冲突：\(detail)"
        case .emptyEnum:
            return "enum 必须是非空数组"
        case .invalidPattern(let detail):
            return "pattern 非法：\(detail)"
        case .invalidRequired:
            return "required 必须是非空、互不重复的字符串数组"
        case .multipleOfNotPositive:
            return "multipleOf 必须为正数"
        case .depthLimitExceeded(let limit):
            return "schema 嵌套深度超过上限 \(limit)"
        }
    }
}

/// `x-widget` 呈现提示：插件声明偏好的编辑控件形态（仅元数据，校验不使用；
/// 与字段实际种类不兼容时解析期拒绝，见 JSONSchemaParser）。
public enum JSONSchemaWidget: String, Sendable, Equatable, CaseIterable {
    /// 宿主按种类默认选择（缺省口径）。
    case `default`
    /// 分段选择器（仅枚举字段）。
    case segmented
    /// 滑杆（仅有上下界的数值字段）。
    case slider
    /// 多行文本（仅字符串字段）。
    case textarea
}

/// `x-density` 呈现提示：字段行密度（仅元数据，校验不使用）。
public enum JSONSchemaDensity: String, Sendable, Equatable, CaseIterable {
    /// 常规行距（缺省口径）。
    case regular
    /// 紧凑行距。
    case compact
}

/// `x-visibleWhen` 呈现提示：字段显隐条件——当另一字段的草稿值等于
/// `equals` 时本字段可见（仅元数据，校验不使用；条件由宿主对草稿求值）。
public struct JSONSchemaVisibleWhen: Sendable, Equatable, Hashable {
    /// 条件所指字段名（须为同级属性名，语义校验由表单层负责）。
    public let field: String
    /// 草稿值须等于的目标值（可为 null 之外的任意 JSON 值形态）。
    public let equals: JSONValue

    public init(field: String, equals: JSONValue) {
        self.field = field
        self.equals = equals
    }
}

/// 受限 JSON Schema 2020-12 子集。不可变引用类型（items 递归要求
/// 类的间接存储）；相等语义为结构相等（按 JSON 表示逐字段比较），
/// 全部属性为 let，构造后不可修改，可安全跨并发域传递。
public final class JSONSchema: Sendable, Codable, Hashable {
    /// 允许的类型集合；为空表示不限类型。
    public let types: [JSONSchemaType]
    /// `enum`：值必须等于其中一项。
    public let `enum`: [JSONValue]?
    /// `const`：值必须与之相等。
    public let const: JSONValue?
    /// 字符串最小码点数（按 unicodeScalars.count）。
    public let minLength: Int?
    /// 字符串最大码点数（按 unicodeScalars.count）。
    public let maxLength: Int?
    /// 字符串正则模式（ICU 语法，编译于解析期校验）。
    public let pattern: String?
    /// 数值下限（含边界）。
    public let minimum: JSONNumber?
    /// 数值上限（含边界）。
    public let maximum: JSONNumber?
    /// 数值严格下限（不含边界）。
    public let exclusiveMinimum: JSONNumber?
    /// 数值严格上限（不含边界）。
    public let exclusiveMaximum: JSONNumber?
    /// 数值必须为该正数的倍数。
    public let multipleOf: JSONNumber?
    /// 数组元素 schema（仅单 schema 形式；元组形式 prefixItems 不支持）。
    public let items: JSONSchema?
    /// 数组最小元素数。
    public let minItems: Int?
    /// 数组最大元素数。
    public let maxItems: Int?
    /// 数组元素是否必须互不相同。
    public let uniqueItems: Bool?
    /// 对象属性 schema。
    public let properties: [String: JSONSchema]?
    /// 必须存在的属性名。
    public let required: [String]?
    /// 未声明属性是否允许；nil 与 true 等价（默认允许），
    /// false 时未声明属性一律拒绝。
    public let additionalProperties: Bool?
    /// `default` 元数据：仅保留与读取；校验器绝不自动注入。
    public let defaultValue: JSONValue?
    /// `title` 元数据：表单展示标题（仅元数据，校验不使用）。
    public let title: String?
    /// `description` 元数据：表单展示说明（仅元数据，校验不使用）。
    public let description: String?
    /// `x-fieldOrder` 扩展：字段展示顺序（根 schema 元数据，校验不使用）。
    public let fieldOrder: [String]?
    /// `x-enumTitles` 扩展：枚举值字符串 → 展示标题（仅元数据，校验不使用）。
    public let enumTitles: [String: String]?
    /// `x-widget` 扩展：偏好编辑控件形态（仅元数据，校验不使用）。
    public let widget: JSONSchemaWidget?
    /// `x-group` 扩展：字段分组标题（仅元数据，校验不使用；同组字段宜连续）。
    public let group: String?
    /// `x-density` 扩展：字段行密度（仅元数据，校验不使用；根 schema 声明对全表生效）。
    public let density: JSONSchemaDensity?
    /// `x-icon` 扩展：字段行图标的 SF Symbol 名（仅元数据，校验不使用；
    /// 符号存在性由呈现层校验，不存在时图标省略）。
    public let icon: String?
    /// `x-visibleWhen` 扩展：字段显隐条件（仅元数据，校验不使用）。
    public let visibleWhen: JSONSchemaVisibleWhen?

    /// 以子集字段构造；全部可选，缺省即不施加对应约束。
    public init(
        types: [JSONSchemaType] = [],
        enum allowedValues: [JSONValue]? = nil,
        const: JSONValue? = nil,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        pattern: String? = nil,
        minimum: JSONNumber? = nil,
        maximum: JSONNumber? = nil,
        exclusiveMinimum: JSONNumber? = nil,
        exclusiveMaximum: JSONNumber? = nil,
        multipleOf: JSONNumber? = nil,
        items: JSONSchema? = nil,
        minItems: Int? = nil,
        maxItems: Int? = nil,
        uniqueItems: Bool? = nil,
        properties: [String: JSONSchema]? = nil,
        required: [String]? = nil,
        additionalProperties: Bool? = nil,
        defaultValue: JSONValue? = nil,
        title: String? = nil,
        description: String? = nil,
        fieldOrder: [String]? = nil,
        enumTitles: [String: String]? = nil,
        widget: JSONSchemaWidget? = nil,
        group: String? = nil,
        density: JSONSchemaDensity? = nil,
        icon: String? = nil,
        visibleWhen: JSONSchemaVisibleWhen? = nil
    ) {
        self.types = types
        self.enum = allowedValues
        self.const = const
        self.minLength = minLength
        self.maxLength = maxLength
        self.pattern = pattern
        self.minimum = minimum
        self.maximum = maximum
        self.exclusiveMinimum = exclusiveMinimum
        self.exclusiveMaximum = exclusiveMaximum
        self.multipleOf = multipleOf
        self.items = items
        self.minItems = minItems
        self.maxItems = maxItems
        self.uniqueItems = uniqueItems
        self.properties = properties
        self.required = required
        self.additionalProperties = additionalProperties
        self.defaultValue = defaultValue
        self.title = title
        self.description = description
        self.fieldOrder = fieldOrder
        self.enumTitles = enumTitles
        self.widget = widget
        self.group = group
        self.density = density
        self.icon = icon
        self.visibleWhen = visibleWhen
    }

    /// 结构相等：由 JSON 表示唯一决定（表示对所有子集字段单射），
    /// 哈希与相等共用同一表示，保证一致性。
    public static func == (lhs: JSONSchema, rhs: JSONSchema) -> Bool {
        lhs.jsonRepresentation == rhs.jsonRepresentation
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(jsonRepresentation)
    }

    /// 经 JSONValue 解码后走统一的子集校验；非法结构与未知关键字
    /// 在 Codable 路径同样被拒绝。
    public convenience init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        let parsed: JSONSchema
        do {
            parsed = try JSONSchema.parse(json)
        } catch let failure as JSONSchemaParseFailure {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "JSON Schema 被拒绝：\(failure)"
            ))
        }
        self.init(copying: parsed)
    }

    /// 内部复制构造：把已解析实例的全部字段搬入新实例。
    private convenience init(copying source: JSONSchema) {
        self.init(
            types: source.types,
            enum: source.enum,
            const: source.const,
            minLength: source.minLength,
            maxLength: source.maxLength,
            pattern: source.pattern,
            minimum: source.minimum,
            maximum: source.maximum,
            exclusiveMinimum: source.exclusiveMinimum,
            exclusiveMaximum: source.exclusiveMaximum,
            multipleOf: source.multipleOf,
            items: source.items,
            minItems: source.minItems,
            maxItems: source.maxItems,
            uniqueItems: source.uniqueItems,
            properties: source.properties,
            required: source.required,
            additionalProperties: source.additionalProperties,
            defaultValue: source.defaultValue,
            title: source.title,
            description: source.description,
            fieldOrder: source.fieldOrder,
            enumTitles: source.enumTitles,
            widget: source.widget,
            group: source.group,
            density: source.density,
            icon: source.icon,
            visibleWhen: source.visibleWhen
        )
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

// MARK: - JSON 表示

extension JSONSchema {
    /// schema 的 JSON 表示；`encode`/`Codable` 以此为唯一来源，
    /// 保证解析、编码与 Codable 往返共用同一套键与语义。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [:]
        switch types.count {
        case 0: break
        case 1: object["type"] = .string(types[0].rawValue)
        default: object["type"] = .array(types.map { .string($0.rawValue) })
        }
        if let enumValues = `enum` { object["enum"] = .array(enumValues) }
        if let constValue = const { object["const"] = constValue }
        if let minLength { object["minLength"] = .number(.int(Int64(minLength))) }
        if let maxLength { object["maxLength"] = .number(.int(Int64(maxLength))) }
        if let pattern { object["pattern"] = .string(pattern) }
        if let minimum { object["minimum"] = .number(minimum) }
        if let maximum { object["maximum"] = .number(maximum) }
        if let exclusiveMinimum { object["exclusiveMinimum"] = .number(exclusiveMinimum) }
        if let exclusiveMaximum { object["exclusiveMaximum"] = .number(exclusiveMaximum) }
        if let multipleOf { object["multipleOf"] = .number(multipleOf) }
        if let items { object["items"] = items.jsonRepresentation }
        if let minItems { object["minItems"] = .number(.int(Int64(minItems))) }
        if let maxItems { object["maxItems"] = .number(.int(Int64(maxItems))) }
        if let uniqueItems { object["uniqueItems"] = .bool(uniqueItems) }
        if let properties {
            object["properties"] = .object(
                properties.mapValues { $0.jsonRepresentation }
            )
        }
        if let required {
            object["required"] = .array(required.map { .string($0) })
        }
        if let additionalProperties { object["additionalProperties"] = .bool(additionalProperties) }
        if let defaultValue { object["default"] = defaultValue }
        if let title { object["title"] = .string(title) }
        if let description { object["description"] = .string(description) }
        if let fieldOrder { object["x-fieldOrder"] = .array(fieldOrder.map { .string($0) }) }
        if let enumTitles {
            object["x-enumTitles"] = .object(enumTitles.mapValues { .string($0) })
        }
        if let widget { object["x-widget"] = .string(widget.rawValue) }
        if let group { object["x-group"] = .string(group) }
        if let density { object["x-density"] = .string(density.rawValue) }
        if let icon { object["x-icon"] = .string(icon) }
        if let visibleWhen {
            object["x-visibleWhen"] = .object([
                "field": .string(visibleWhen.field),
                "equals": visibleWhen.equals,
            ])
        }
        return .object(object)
    }
}
