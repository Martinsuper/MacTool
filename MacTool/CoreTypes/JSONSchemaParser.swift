//
// JSONSchemaParser.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 受限 JSON Schema 子集的结构解析：由 JSONValue / 严格 JSON 构造
// JSONSchema；结构非法即抛错，$ref 与未知关键字显式拒绝并带
// JSON Path 定位（如 $.properties.text），绝不静默忽略。
//

import Foundation

// MARK: - 由 JSONValue / 严格 JSON 构造

extension JSONSchema {
    /// 受限子集允许的全部键。
    private static let allowedKeys: Set<String> = [
        "type", "enum", "const", "minLength", "maxLength", "pattern",
        "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
        "multipleOf", "items", "minItems", "maxItems", "uniqueItems",
        "properties", "required", "additionalProperties", "default",
        "title", "description", "x-fieldOrder", "x-enumTitles"
    ]

    /// 由 JSONValue 构造 schema；结构非法即抛错，`$ref` 与未知关键字
    /// 显式拒绝，绝不静默忽略。路径从根 `$` 开始逐键定位。
    public static func parse(_ json: JSONValue, path: JSONPath = .root) throws -> JSONSchema {
        try parse(json, path: path, depth: 0)
    }

    /// 由严格 JSON 字节构造 schema：先用严格解析器解码，再按子集校验。
    public static func parse(_ bytes: [UInt8], bounds: JSONDecodeBounds = .default) throws -> JSONSchema {
        try parse(try StrictJSON.parse(bytes, bounds: bounds))
    }

    /// 由严格 JSON 文本构造 schema。
    public static func parse(_ text: String, bounds: JSONDecodeBounds = .default) throws -> JSONSchema {
        try parse(try StrictJSON.parse(text, bounds: bounds))
    }

    private static func parse(
        _ json: JSONValue, path: JSONPath, depth: Int
    ) throws -> JSONSchema {
        guard depth <= JSONSchemaLimits.maxDepth else {
            throw JSONSchemaParseFailure(path: path, reason: .depthLimitExceeded(limit: JSONSchemaLimits.maxDepth))
        }
        guard case .object(let object) = json else {
            throw JSONSchemaParseFailure(path: path, reason: .notAnObject)
        }
        // $ref 最先显式拒绝：本子集不支持任何形式的引用。
        if object["$ref"] != nil {
            throw JSONSchemaParseFailure(path: path.appending(key: "$ref"), reason: .refNotAllowed)
        }
        for key in object.keys where !allowedKeys.contains(key) {
            throw JSONSchemaParseFailure(path: path.appending(key: key), reason: .unknownKey(key))
        }
        let schema = JSONSchema(
            types: try parseTypes(object, path: path),
            enum: try parseEnum(object, path: path),
            const: object["const"],
            minLength: try tryNonNegativeInt("minLength", in: object, path: path),
            maxLength: try tryNonNegativeInt("maxLength", in: object, path: path),
            pattern: try parsePattern(object, path: path),
            minimum: try tryNumber("minimum", in: object, path: path),
            maximum: try tryNumber("maximum", in: object, path: path),
            exclusiveMinimum: try tryNumber("exclusiveMinimum", in: object, path: path),
            exclusiveMaximum: try tryNumber("exclusiveMaximum", in: object, path: path),
            multipleOf: try parseMultipleOf(object, path: path),
            items: try parseChild(object["items"], path: path.appending(key: "items"), depth: depth),
            minItems: try tryNonNegativeInt("minItems", in: object, path: path),
            maxItems: try tryNonNegativeInt("maxItems", in: object, path: path),
            uniqueItems: try tryBool("uniqueItems", in: object, path: path),
            properties: try parseProperties(object, path: path, depth: depth),
            required: try parseRequired(object, path: path),
            additionalProperties: try tryBool("additionalProperties", in: object, path: path),
            defaultValue: object["default"],
            title: try tryString("title", in: object, path: path),
            description: try tryString("description", in: object, path: path),
            fieldOrder: try parseFieldOrder(object, path: path),
            enumTitles: try parseEnumTitles(object, path: path)
        )
        try checkCrossLimits(schema, path: path)
        return schema
    }

    private static func parseTypes(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> [JSONSchemaType] {
        guard let typeValue = object["type"] else { return [] }
        switch typeValue {
        case .string(let raw):
            guard let type = JSONSchemaType(rawValue: raw) else {
                throw JSONSchemaParseFailure(path: path.appending(key: "type"), reason: .invalidTypeValue)
            }
            return [type]
        case .array(let entries):
            guard !entries.isEmpty else {
                throw JSONSchemaParseFailure(path: path.appending(key: "type"), reason: .invalidTypeValue)
            }
            var types: [JSONSchemaType] = []
            for entry in entries {
                guard case .string(let raw) = entry,
                    let type = JSONSchemaType(rawValue: raw) else {
                    throw JSONSchemaParseFailure(path: path.appending(key: "type"), reason: .invalidTypeValue)
                }
                types.append(type)
            }
            return types
        default:
            throw JSONSchemaParseFailure(path: path.appending(key: "type"), reason: .invalidTypeValue)
        }
    }

    private static func parseEnum(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> [JSONValue]? {
        guard let value = object["enum"] else { return nil }
        guard case .array(let entries) = value, !entries.isEmpty else {
            throw JSONSchemaParseFailure(path: path.appending(key: "enum"), reason: .emptyEnum)
        }
        return entries
    }

    private static func parsePattern(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> String? {
        guard let value = object["pattern"] else { return nil }
        guard case .string(let raw) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "pattern"),
                reason: .invalidValue(expected: "pattern 必须是字符串")
            )
        }
        guard raw.utf8.count <= JSONSchemaLimits.patternMaxBytes else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "pattern"),
                reason: .invalidPattern("pattern 超过 \(JSONSchemaLimits.patternMaxBytes) 字节上限")
            )
        }
        // 编译校验：非法 pattern 在解析期拒绝，而不是校验期才发现。
        do {
            _ = try NSRegularExpression(pattern: raw, options: [])
        } catch {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "pattern"),
                reason: .invalidPattern(String(describing: error))
            )
        }
        return raw
    }

    private static func parseMultipleOf(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> JSONNumber? {
        guard let value = object["multipleOf"] else { return nil }
        guard case .number(let number) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "multipleOf"),
                reason: .invalidValue(expected: "multipleOf 必须是数字")
            )
        }
        guard number.doubleValue > 0 else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "multipleOf"), reason: .multipleOfNotPositive
            )
        }
        return number
    }

    private static func parseProperties(
        _ object: [String: JSONValue], path: JSONPath, depth: Int
    ) throws -> [String: JSONSchema]? {
        guard let value = object["properties"] else { return nil }
        guard case .object(let entries) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "properties"),
                reason: .invalidValue(expected: "properties 必须是对象")
            )
        }
        var properties: [String: JSONSchema] = [:]
        for (key, child) in entries {
            properties[key] = try parse(
                child, path: path.appending(key: "properties").appending(key: key), depth: depth + 1
            )
        }
        return properties
    }

    private static func parseRequired(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> [String]? {
        guard let value = object["required"] else { return nil }
        guard case .array(let entries) = value, !entries.isEmpty else {
            throw JSONSchemaParseFailure(path: path.appending(key: "required"), reason: .invalidRequired)
        }
        var keys: [String] = []
        for entry in entries {
            guard case .string(let key) = entry, !key.isEmpty else {
                throw JSONSchemaParseFailure(path: path.appending(key: "required"), reason: .invalidRequired)
            }
            if keys.contains(key) {
                throw JSONSchemaParseFailure(path: path.appending(key: "required"), reason: .invalidRequired)
            }
            keys.append(key)
        }
        return keys
    }

    private static func tryString(
        _ key: String, in object: [String: JSONValue], path: JSONPath
    ) throws -> String? {
        guard let value = object[key] else { return nil }
        guard case .string(let raw) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: key),
                reason: .invalidValue(expected: "\(key) 必须是字符串")
            )
        }
        return raw
    }

    /// `x-fieldOrder`：非空、互不重复的字符串数组（字段展示顺序元数据）。
    private static func parseFieldOrder(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> [String]? {
        guard let value = object["x-fieldOrder"] else { return nil }
        guard case .array(let entries) = value, !entries.isEmpty else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "x-fieldOrder"),
                reason: .invalidValue(expected: "x-fieldOrder 必须是非空字符串数组")
            )
        }
        var keys: [String] = []
        for entry in entries {
            guard case .string(let key) = entry, !key.isEmpty else {
                throw JSONSchemaParseFailure(
                    path: path.appending(key: "x-fieldOrder"),
                    reason: .invalidValue(expected: "x-fieldOrder 必须是非空字符串数组")
                )
            }
            if keys.contains(key) {
                throw JSONSchemaParseFailure(
                    path: path.appending(key: "x-fieldOrder"),
                    reason: .invalidValue(expected: "x-fieldOrder 不得重复")
                )
            }
            keys.append(key)
        }
        return keys
    }

    /// `x-enumTitles`：字符串到字符串的对象（枚举展示标题元数据）。
    private static func parseEnumTitles(
        _ object: [String: JSONValue], path: JSONPath
    ) throws -> [String: String]? {
        guard let value = object["x-enumTitles"] else { return nil }
        guard case .object(let entries) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: "x-enumTitles"),
                reason: .invalidValue(expected: "x-enumTitles 必须是字符串到字符串的对象")
            )
        }
        var titles: [String: String] = [:]
        for (key, entry) in entries {
            guard case .string(let title) = entry else {
                throw JSONSchemaParseFailure(
                    path: path.appending(key: "x-enumTitles").appending(key: key),
                    reason: .invalidValue(expected: "x-enumTitles 的值必须是字符串")
                )
            }
            titles[key] = title
        }
        return titles
    }

    private static func parseChild(
        _ child: JSONValue?, path: JSONPath, depth: Int
    ) throws -> JSONSchema? {
        guard let child else { return nil }
        return try parse(child, path: path, depth: depth + 1)
    }

    private static func tryNonNegativeInt(
        _ key: String, in object: [String: JSONValue], path: JSONPath
    ) throws -> Int? {
        guard let value = object[key] else { return nil }
        guard case .number(let number) = value, let raw = number.intValue, raw >= 0 else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: key),
                reason: .invalidValue(expected: "\(key) 必须是非负整数")
            )
        }
        return Int(raw)
    }

    private static func tryNumber(
        _ key: String, in object: [String: JSONValue], path: JSONPath
    ) throws -> JSONNumber? {
        guard let value = object[key] else { return nil }
        guard case .number(let number) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: key),
                reason: .invalidValue(expected: "\(key) 必须是数字")
            )
        }
        return number
    }

    private static func tryBool(
        _ key: String, in object: [String: JSONValue], path: JSONPath
    ) throws -> Bool? {
        guard let value = object[key] else { return nil }
        guard case .bool(let raw) = value else {
            throw JSONSchemaParseFailure(
                path: path.appending(key: key),
                reason: .invalidValue(expected: "\(key) 必须是布尔值")
            )
        }
        return raw
    }

    private static func checkCrossLimits(_ schema: JSONSchema, path: JSONPath) throws {
        if let minLength = schema.minLength, let maxLength = schema.maxLength,
            minLength > maxLength {
            throw JSONSchemaParseFailure(
                path: path, reason: .limitConflict("minLength 大于 maxLength")
            )
        }
        if let minItems = schema.minItems, let maxItems = schema.maxItems, minItems > maxItems {
            throw JSONSchemaParseFailure(
                path: path, reason: .limitConflict("minItems 大于 maxItems")
            )
        }
    }
}
