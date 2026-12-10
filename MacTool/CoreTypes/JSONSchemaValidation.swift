//
// JSONSchemaValidation.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 受限 Schema 子集的校验器（docs/plugin-development.md 第 5.1 节）：
// - 校验输入 JSONValue 是否满足 schema，全部失败一次收集并带
//   JSON Path（如 `$.text[2]`）定位；
// - 字符串长度按 Unicode 码点（unicodeScalars.count）计算；
// - pattern 匹配有界：超过码点上限的输入显式报
//   patternNotChecked，绝不静默跳过；
// - `default` 只是元数据：校验器绝不改写输入、绝不注入默认值；
// - 校验失败类型与 JSON 解析错误严格区分。
//

import Foundation

/// Schema 校验失败：数据路径 + 原因；与 StrictJSONError、
/// JSONSchemaParseFailure 分属不同错误类型。
public struct JSONSchemaValidationFailure: Error, Equatable, Sendable, CustomStringConvertible {
    /// 数据层面的失败原因。
    public enum Reason: Equatable, Sendable {
        /// 值类型不在 schema 允许范围内（整数类型下非整数值同样归入此因）。
        case typeMismatch(expected: [JSONSchemaType], actual: String)
        /// 不在 enum 列表中。
        case notInEnum
        /// 与 const 不相等。
        case constMismatch
        /// 字符串码点数小于 minLength。
        case stringTooShort(minLength: Int, actual: Int)
        /// 字符串码点数大于 maxLength。
        case stringTooLong(maxLength: Int, actual: Int)
        /// 不匹配 pattern。
        case patternMismatch(pattern: String)
        /// 字符串超出 pattern 匹配的码点上限，显式拒绝而非静默跳过。
        case patternNotChecked(pattern: String, actualScalars: Int, limit: Int)
        /// 数值小于 minimum。
        case belowMinimum(minimum: JSONNumber, actual: JSONNumber)
        /// 数值大于 maximum。
        case aboveMaximum(maximum: JSONNumber, actual: JSONNumber)
        /// 数值不大于 exclusiveMinimum。
        case exclusiveBelow(bound: JSONNumber, actual: JSONNumber)
        /// 数值不小于 exclusiveMaximum。
        case exclusiveAbove(bound: JSONNumber, actual: JSONNumber)
        /// 数值不是 multipleOf 的倍数。
        case notMultipleOf(divisor: JSONNumber, actual: JSONNumber)
        /// 数组元素数小于 minItems。
        case tooFewItems(minItems: Int, actual: Int)
        /// 数组元素数大于 maxItems。
        case tooManyItems(maxItems: Int, actual: Int)
        /// uniqueItems 要求下存在相等的元素。
        case notUnique
        /// required 属性缺失。
        case missingProperty(String)
        /// additionalProperties 为 false 时出现未声明属性。
        case additionalPropertyForbidden(String)
    }

    /// 失败定位路径（指向被校验数据中的值）。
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
        case .typeMismatch(let expected, let actual):
            let names = expected.map(\.rawValue).joined(separator: "|")
            return "类型不匹配：期望 \(names.isEmpty ? "任意" : names)，实际 \(actual)"
        case .notInEnum:
            return "不在 enum 列表中"
        case .constMismatch:
            return "与 const 不相等"
        case .stringTooShort(let minLength, let actual):
            return "字符串码点数 \(actual) 小于 minLength \(minLength)"
        case .stringTooLong(let maxLength, let actual):
            return "字符串码点数 \(actual) 超过 maxLength \(maxLength)"
        case .patternMismatch(let pattern):
            return "不匹配 pattern \(pattern)"
        case .patternNotChecked(_, let actual, let limit):
            return "字符串 \(actual) 码点超过 pattern 匹配上限 \(limit)，已显式拒绝"
        case .belowMinimum(let minimum, _):
            return "数值小于 minimum \(minimum.doubleValue)"
        case .aboveMaximum(let maximum, _):
            return "数值大于 maximum \(maximum.doubleValue)"
        case .exclusiveBelow(let bound, _):
            return "数值不大于 exclusiveMinimum \(bound.doubleValue)"
        case .exclusiveAbove(let bound, _):
            return "数值不小于 exclusiveMaximum \(bound.doubleValue)"
        case .notMultipleOf(let divisor, _):
            return "数值不是 multipleOf \(divisor.doubleValue) 的倍数"
        case .tooFewItems(let minItems, let actual):
            return "数组元素数 \(actual) 小于 minItems \(minItems)"
        case .tooManyItems(let maxItems, let actual):
            return "数组元素数 \(actual) 超过 maxItems \(maxItems)"
        case .notUnique:
            return "数组存在重复元素"
        case .missingProperty(let key):
            return "缺少必需属性 \(key)"
        case .additionalPropertyForbidden(let key):
            return "additionalProperties 为 false，禁止额外属性 \(key)"
        }
    }
}

extension JSONSchema {
    /// 校验数据是否满足 schema；返回全部失败（路径定位到数据），
    /// 空数组即通过。绝不改写输入或注入 `default`。
    public func validate(_ value: JSONValue, path: JSONPath = .root) -> [JSONSchemaValidationFailure] {
        var failures: [JSONSchemaValidationFailure] = []
        collectFailures(of: value, path: path, into: &failures)
        return failures
    }

    /// 数据是否完全满足 schema。
    public func accepts(_ value: JSONValue) -> Bool {
        validate(value).isEmpty
    }

    /// 校验并在首个失败处抛出 `JSONSchemaValidationFailure`。
    public func validateOrThrow(_ value: JSONValue, path: JSONPath = .root) throws {
        let failures = validate(value, path: path)
        if let first = failures.first {
            throw first
        }
    }

    private func collectFailures(
        of value: JSONValue, path: JSONPath, into failures: inout [JSONSchemaValidationFailure]
    ) {
        if !types.isEmpty, !types.contains(where: { Self.matchesType(value, $0) }) {
            failures.append(JSONSchemaValidationFailure(
                path: path,
                reason: .typeMismatch(expected: types, actual: Self.kindName(of: value))
            ))
            return
        }
        if let enumValues = `enum`, !enumValues.contains(value) {
            failures.append(JSONSchemaValidationFailure(path: path, reason: .notInEnum))
        }
        if let constValue = const, constValue != value {
            failures.append(JSONSchemaValidationFailure(path: path, reason: .constMismatch))
        }
        switch value {
        case .string(let string):
            collectStringFailures(of: string, path: path, into: &failures)
        case .number(let number):
            collectNumberFailures(of: number, path: path, into: &failures)
        case .array(let elements):
            collectArrayFailures(of: elements, path: path, into: &failures)
        case .object(let object):
            collectObjectFailures(of: object, path: path, into: &failures)
        case .null, .bool:
            break
        }
    }

    private func collectStringFailures(
        of string: String, path: JSONPath, into failures: inout [JSONSchemaValidationFailure]
    ) {
        let length = string.unicodeScalars.count
        if let minLength, length < minLength {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .stringTooShort(minLength: minLength, actual: length)
            ))
        }
        if let maxLength, length > maxLength {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .stringTooLong(maxLength: maxLength, actual: length)
            ))
        }
        if let pattern {
            if length > JSONSchemaLimits.patternMatchingMaxScalars {
                failures.append(JSONSchemaValidationFailure(
                    path: path,
                    reason: .patternNotChecked(
                        pattern: pattern,
                        actualScalars: length,
                        limit: JSONSchemaLimits.patternMatchingMaxScalars
                    )
                ))
            } else if !matchesPattern(pattern, string: string) {
                failures.append(JSONSchemaValidationFailure(
                    path: path, reason: .patternMismatch(pattern: pattern)
                ))
            }
        }
    }

    private func collectNumberFailures(
        of number: JSONNumber, path: JSONPath, into failures: inout [JSONSchemaValidationFailure]
    ) {
        let value = number.doubleValue
        if let minimum, value < minimum.doubleValue {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .belowMinimum(minimum: minimum, actual: number)
            ))
        }
        if let maximum, value > maximum.doubleValue {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .aboveMaximum(maximum: maximum, actual: number)
            ))
        }
        if let exclusiveMinimum, value <= exclusiveMinimum.doubleValue {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .exclusiveBelow(bound: exclusiveMinimum, actual: number)
            ))
        }
        if let exclusiveMaximum, value >= exclusiveMaximum.doubleValue {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .exclusiveAbove(bound: exclusiveMaximum, actual: number)
            ))
        }
        if let multipleOf, !Self.isMultiple(of: multipleOf, value: number) {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .notMultipleOf(divisor: multipleOf, actual: number)
            ))
        }
    }

    private func collectArrayFailures(
        of elements: [JSONValue], path: JSONPath, into failures: inout [JSONSchemaValidationFailure]
    ) {
        if let minItems, elements.count < minItems {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .tooFewItems(minItems: minItems, actual: elements.count)
            ))
        }
        if let maxItems, elements.count > maxItems {
            failures.append(JSONSchemaValidationFailure(
                path: path, reason: .tooManyItems(maxItems: maxItems, actual: elements.count)
            ))
        }
        if uniqueItems == true, !Self.elementsAreUnique(elements) {
            failures.append(JSONSchemaValidationFailure(path: path, reason: .notUnique))
        }
        if let items {
            for (index, element) in elements.enumerated() {
                items.collectFailures(
                    of: element, path: path.appending(index: index), into: &failures
                )
            }
        }
    }

    private func collectObjectFailures(
        of object: [String: JSONValue], path: JSONPath,
        into failures: inout [JSONSchemaValidationFailure]
    ) {
        if let required {
            for key in required where object[key] == nil {
                failures.append(JSONSchemaValidationFailure(
                    path: path.appending(key: key), reason: .missingProperty(key)
                ))
            }
        }
        if let properties {
            for (key, subSchema) in properties {
                guard let propertyValue = object[key] else { continue }
                subSchema.collectFailures(
                    of: propertyValue, path: path.appending(key: key), into: &failures
                )
            }
        }
        if additionalProperties == false {
            // properties 未声明时视为空声明集：additionalProperties: false
            // 仍生效，任何属性都被拒绝（{} 可通过，非空对象一律拒绝）。
            let declared = properties ?? [:]
            for key in object.keys where declared[key] == nil {
                failures.append(JSONSchemaValidationFailure(
                    path: path.appending(key: key),
                    reason: .additionalPropertyForbidden(key)
                ))
            }
        }
    }

    // MARK: 判定辅助

    private static func matchesType(_ value: JSONValue, _ type: JSONSchemaType) -> Bool {
        switch (type, value) {
        case (.null, .null), (.boolean, .bool), (.string, .string),
            (.array, .array), (.object, .object):
            return true
        case (.number, .number):
            return true
        case (.integer, .number(let number)):
            return number.isInteger
        default:
            return false
        }
    }

    /// 值的种类名，用于诊断；整数表示报告 integer，非整数报告 number。
    private static func kindName(of value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool: return "boolean"
        case .string: return "string"
        case .number(let number): return number.isInteger ? "integer" : "number"
        case .array: return "array"
        case .object: return "object"
        }
    }

    private static func isMultiple(of divisor: JSONNumber, value: JSONNumber) -> Bool {
        if case .int(let dividend) = value, case .int(let base) = divisor {
            return dividend % base == 0
        }
        let quotient = value.doubleValue / divisor.doubleValue
        let rounded = quotient.rounded(.toNearestOrAwayFromZero)
        return rounded == quotient
    }

    private static func elementsAreUnique(_ elements: [JSONValue]) -> Bool {
        var seen = Set<JSONValue>(minimumCapacity: elements.count)
        for element in elements where !seen.insert(element).inserted {
            return false
        }
        return true
    }

    private func matchesPattern(_ pattern: String, string: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            // 解析期已校验编译；此处失败按不匹配处理，属防御分支。
            return false
        }
        let whole = string.startIndex..<string.endIndex
        return regex.firstMatch(in: string, options: [], range: NSRange(whole, in: string)) != nil
    }
}
