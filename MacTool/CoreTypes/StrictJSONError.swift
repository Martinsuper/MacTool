//
// StrictJSONError.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 严格 JSON 解析失败原因：错误携带字节偏移或 JSON Path 定位；
// 与 Schema 校验失败分属不同错误类型，调用方可精确区分
// "JSON 解析 / UTF-8 / 重复键 / 越界" 各类失败。
//

/// 严格 JSON 解析失败原因；与 Schema 校验失败分属不同错误类型。
public enum StrictJSONError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 输入为空。
    case emptyInput
    /// 以 UTF-8 BOM 开头。
    case utf8BOM
    /// 非法 UTF-8 字节序列（含截断、过长编码、代理区编码与越界编码）。
    case invalidUTF8(byteOffset: Int)
    /// 对象存在重复键（路径指向重复出现的键）。
    case duplicateKey(path: JSONPath)
    /// 数组或对象出现尾随逗号。
    case trailingComma(path: JSONPath)
    /// 出现注释（`//` 或 `/* */`）。
    case commentNotAllowed(byteOffset: Int)
    /// 用单引号替代 JSON 双引号。
    case singleQuoteNotAllowed(byteOffset: Int)
    /// 数字词法非法（前导 `+`、前导零、缺指数数字等）。
    case invalidNumber(byteOffset: Int)
    /// 数值溢出为非有限数（如 `1e400`）。
    case nonFiniteNumber(byteOffset: Int)
    /// 整数超出安全整数范围 ±(2^53 − 1)。
    case unsafeInteger(path: JSONPath)
    /// 字符串内出现未转义控制字符。
    case unescapedControlCharacter(byteOffset: Int)
    /// 非法转义序列。
    case invalidEscape(byteOffset: Int)
    /// 不成对的 UTF-16 代理对（孤立高代理或低代理）。
    case unpairedSurrogate(byteOffset: Int)
    /// 非预期的词法记号。
    case unexpectedToken(byteOffset: Int)
    /// 输入在值中途结束。
    case unexpectedEndOfInput
    /// 顶层值之后仍有内容。
    case trailingContent(byteOffset: Int)
    /// 嵌套深度超过上限。
    case depthLimitExceeded(limit: Int, path: JSONPath)
    /// 输入字节数超过上限。
    case byteLimitExceeded(maxBytes: Int)
    /// 字符串码点数超过上限。
    case stringLimitExceeded(maxLength: Int, path: JSONPath)
    /// 容器元素数超过上限。
    case elementLimitExceeded(maxElements: Int, path: JSONPath)
    /// 解码上限配置非法（非正数或深度超过实现硬上限）。
    case boundsInvalid(String)

    public var description: String {
        switch self {
        case .emptyInput:
            return "输入为空"
        case .utf8BOM:
            return "拒绝 UTF-8 BOM"
        case .invalidUTF8(let offset):
            return "非法 UTF-8 字节序列（字节偏移 \(offset)）"
        case .duplicateKey(let path):
            return "对象重复键：\(path)"
        case .trailingComma(let path):
            return "尾随逗号：\(path)"
        case .commentNotAllowed(let offset):
            return "JSON 不允许注释（字节偏移 \(offset)）"
        case .singleQuoteNotAllowed(let offset):
            return "JSON 字符串必须用双引号（字节偏移 \(offset)）"
        case .invalidNumber(let offset):
            return "数字词法非法（字节偏移 \(offset)）"
        case .nonFiniteNumber(let offset):
            return "数字溢出为非有限数（字节偏移 \(offset)）"
        case .unsafeInteger(let path):
            return "整数超出安全范围 ±(2^53 − 1)：\(path)"
        case .unescapedControlCharacter(let offset):
            return "字符串内未转义控制字符（字节偏移 \(offset)）"
        case .invalidEscape(let offset):
            return "非法转义序列（字节偏移 \(offset)）"
        case .unpairedSurrogate(let offset):
            return "不成对的 UTF-16 代理对（字节偏移 \(offset)）"
        case .unexpectedToken(let offset):
            return "非预期的记号（字节偏移 \(offset)）"
        case .unexpectedEndOfInput:
            return "输入在值中途结束"
        case .trailingContent(let offset):
            return "顶层值之后仍有内容（字节偏移 \(offset)）"
        case .depthLimitExceeded(let limit, let path):
            return "嵌套深度超过上限 \(limit)：\(path)"
        case .byteLimitExceeded(let maxBytes):
            return "输入超过最大字节数 \(maxBytes)"
        case .stringLimitExceeded(let maxLength, let path):
            return "字符串超过最大码点数 \(maxLength)：\(path)"
        case .elementLimitExceeded(let maxElements, let path):
            return "容器元素数超过上限 \(maxElements)：\(path)"
        case .boundsInvalid(let reason):
            return "解码上限配置非法：\(reason)"
        }
    }
}

/// 严格 JSON 入口：解析为 `JSONValue`，并把 `JSONValue` 编码为严格
/// JSON 字节。解析入口做 UTF-8 前置校验，全部限制按 JSONDecodeBounds 执行。
