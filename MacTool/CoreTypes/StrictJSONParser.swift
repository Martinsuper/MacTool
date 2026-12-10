//
// StrictJSONParser.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 严格 JSON 的递归下降解析器：深度受 JSONDecodeBounds 硬上限约束，
// 绝不因配置过大而递归爆栈；多字节序列经前置 UTF-8 校验后按前导
// 字节长度合并为 Unicode 标量；字符串逐标量统计码点数。
//

// MARK: - 递归下降解析器

struct StrictJSONParser {
    let bytes: [UInt8]
    let bounds: JSONDecodeBounds
    var position = 0

    mutating func skipWhitespace() {
        // JSON 空白仅允许空格、制表、回车与换行。
        while position < bytes.count, isWhitespace(bytes[position]) {
            position += 1
        }
    }

    private func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        if position < bytes.count, bytes[position] == byte {
            position += 1
            return true
        }
        return false
    }

    private mutating func expect(_ byte: UInt8) throws {
        guard consume(byte) else {
            throw unexpectedTokenError(at: position)
        }
    }

    private func unexpectedTokenError(at offset: Int) -> StrictJSONError {
        guard offset < bytes.count else { return .unexpectedEndOfInput }
        switch bytes[offset] {
        case 0x27: return .singleQuoteNotAllowed(byteOffset: offset)
        case 0x2F: return .commentNotAllowed(byteOffset: offset)
        default: return .unexpectedToken(byteOffset: offset)
        }
    }

    private func checkDepth(path: JSONPath, nextDepth: Int) throws {
        if nextDepth > bounds.maxDepth {
            throw StrictJSONError.depthLimitExceeded(limit: bounds.maxDepth, path: path)
        }
    }

    mutating func parseValue(path: JSONPath, depth: Int) throws -> JSONValue {
        skipWhitespace()
        guard position < bytes.count else { throw StrictJSONError.unexpectedEndOfInput }
        switch bytes[position] {
        case 0x7B: return try parseObject(path: path, depth: depth)
        case 0x5B: return try parseArray(path: path, depth: depth)
        case 0x22: return .string(try parseString(path: path))
        case 0x74: return try parseLiteral([0x74, 0x72, 0x75, 0x65], value: .bool(true))
        case 0x66: return try parseLiteral([0x66, 0x61, 0x6C, 0x73, 0x65], value: .bool(false))
        case 0x6E: return try parseLiteral([0x6E, 0x75, 0x6C, 0x6C], value: .null)
        case 0x2B: throw StrictJSONError.invalidNumber(byteOffset: position)
        case 0x2D, 0x30...0x39: return try parseNumber(path: path)
        default: throw unexpectedTokenError(at: position)
        }
    }

    private mutating func parseLiteral(_ word: [UInt8], value: JSONValue) throws -> JSONValue {
        guard bytes.count - position >= word.count,
            Array(bytes[position..<(position + word.count)]) == word else {
            throw unexpectedTokenError(at: position)
        }
        position += word.count
        return value
    }

    private mutating func parseObject(path: JSONPath, depth: Int) throws -> JSONValue {
        try checkDepth(path: path, nextDepth: depth + 1)
        position += 1 // '{'
        var object: [String: JSONValue] = [:]
        var seenKeys = Set<String>()
        skipWhitespace()
        if consume(0x7D) { return .object(object) }
        while true {
            skipWhitespace()
            guard position < bytes.count else { throw StrictJSONError.unexpectedEndOfInput }
            if bytes[position] == 0x7D {
                throw StrictJSONError.trailingComma(path: path)
            }
            guard bytes[position] == 0x22 else {
                throw unexpectedTokenError(at: position)
            }
            let key = try parseString(path: path)
            if seenKeys.contains(key) {
                throw StrictJSONError.duplicateKey(path: path.appending(key: key))
            }
            seenKeys.insert(key)
            if seenKeys.count > bounds.maxContainerElements {
                throw StrictJSONError.elementLimitExceeded(
                    maxElements: bounds.maxContainerElements, path: path
                )
            }
            skipWhitespace()
            try expect(0x3A) // ':'
            object[key] = try parseValue(path: path.appending(key: key), depth: depth + 1)
            skipWhitespace()
            if consume(0x2C) { continue } // ','
            try expect(0x7D) // '}'
            return .object(object)
        }
    }

    private mutating func parseArray(path: JSONPath, depth: Int) throws -> JSONValue {
        try checkDepth(path: path, nextDepth: depth + 1)
        position += 1 // '['
        var elements: [JSONValue] = []
        skipWhitespace()
        if consume(0x5D) { return .array(elements) }
        while true {
            skipWhitespace()
            guard position < bytes.count else { throw StrictJSONError.unexpectedEndOfInput }
            if bytes[position] == 0x5D {
                throw StrictJSONError.trailingComma(path: path)
            }
            let element = try parseValue(path: path.appending(index: elements.count), depth: depth + 1)
            elements.append(element)
            if elements.count > bounds.maxContainerElements {
                throw StrictJSONError.elementLimitExceeded(
                    maxElements: bounds.maxContainerElements, path: path
                )
            }
            skipWhitespace()
            if consume(0x2C) { continue } // ','
            try expect(0x5D) // ']'
            return .array(elements)
        }
    }

    /// 解析字符串；进入时 position 指向起始引号。前置 UTF-8 校验已
    /// 保证多字节序列合法，此处只处理引号、转义与控制字符。
    private mutating func parseString(path: JSONPath) throws -> String {
        position += 1
        var result = ""
        var scalarCount = 0
        while true {
            guard position < bytes.count else { throw StrictJSONError.unexpectedEndOfInput }
            let byte = bytes[position]
            switch byte {
            case 0x22: // '"'
                position += 1
                if scalarCount > bounds.maxStringLength {
                    throw StrictJSONError.stringLimitExceeded(
                        maxLength: bounds.maxStringLength, path: path
                    )
                }
                return result
            case 0x5C: // 反斜杠：转义
                let scalar = try decodeEscape()
                result.unicodeScalars.append(scalar)
                scalarCount += 1
            default:
                if byte < 0x20 {
                    throw StrictJSONError.unescapedControlCharacter(byteOffset: position)
                }
                let scalar = try takeScalar()
                result.unicodeScalars.append(scalar)
                scalarCount += 1
            }
        }
    }

    /// 按前导字节长度合并一个已校验的多字节序列为标量。
    private mutating func takeScalar() throws -> Unicode.Scalar {
        let lead = bytes[position]
        if lead < 0x80 {
            position += 1
            guard let scalar = Unicode.Scalar(UInt32(lead)) else {
                throw StrictJSONError.invalidUTF8(byteOffset: position - 1)
            }
            return scalar
        }
        let length: Int
        var value: UInt32
        if lead < 0xE0 {
            length = 2
            value = UInt32(lead & 0x1F)
        } else if lead < 0xF0 {
            length = 3
            value = UInt32(lead & 0x0F)
        } else {
            length = 4
            value = UInt32(lead & 0x07)
        }
        for offset in 1..<length {
            value = (value << 6) | UInt32(bytes[position + offset] & 0x3F)
        }
        position += length
        guard let scalar = Unicode.Scalar(value) else {
            // 前置 UTF-8 校验已排除代理区与越界编码，此处不可达。
            throw StrictJSONError.invalidUTF8(byteOffset: position - length)
        }
        return scalar
    }

    /// 解析转义序列；进入时 position 指向反斜杠。
    private mutating func decodeEscape() throws -> Unicode.Scalar {
        let escapeOffset = position
        guard escapeOffset + 1 < bytes.count else { throw StrictJSONError.unexpectedEndOfInput }
        position += 2
        switch bytes[escapeOffset + 1] {
        case 0x22: return "\""
        case 0x5C: return "\\"
        case 0x2F: return "/"
        case 0x62: return "\u{08}" // b
        case 0x66: return "\u{0C}" // f
        case 0x6E: return "\u{0A}" // n
        case 0x72: return "\u{0D}" // r
        case 0x74: return "\u{09}" // t
        case 0x75: return try decodeUnicodeEscape(escapeOffset: escapeOffset)
        default: throw StrictJSONError.invalidEscape(byteOffset: escapeOffset)
        }
    }

    /// 解析 `\uXXXX`；进入时 position 指向四个十六进制数字的起点。
    private mutating func decodeUnicodeEscape(escapeOffset: Int) throws -> Unicode.Scalar {
        let high = try decodeHex4(sequenceOffset: escapeOffset)
        switch high {
        case 0xD800...0xDBFF:
            // 高代理必须紧随 `\uDC00-\uDFFF` 组成一个标量。
            guard position + 1 < bytes.count, bytes[position] == 0x5C, bytes[position + 1] == 0x75 else {
                throw StrictJSONError.unpairedSurrogate(byteOffset: escapeOffset)
            }
            position += 2
            let low = try decodeHex4(sequenceOffset: escapeOffset)
            guard 0xDC00...0xDFFF ~= low else {
                throw StrictJSONError.unpairedSurrogate(byteOffset: escapeOffset)
            }
            let combined = 0x10000 + (UInt32(high) - 0xD800) << 10 + (UInt32(low) - 0xDC00)
            guard let scalar = Unicode.Scalar(combined) else {
                // 组合结果必然落在 0x10000–0x10FFFF，此处不可达。
                throw StrictJSONError.unpairedSurrogate(byteOffset: escapeOffset)
            }
            return scalar
        case 0xDC00...0xDFFF:
            throw StrictJSONError.unpairedSurrogate(byteOffset: escapeOffset)
        default:
            guard let scalar = Unicode.Scalar(UInt32(high)) else {
                // 已排除代理区，此处不可达。
                throw StrictJSONError.invalidEscape(byteOffset: escapeOffset)
            }
            return scalar
        }
    }

    private mutating func decodeHex4(sequenceOffset: Int) throws -> UInt16 {
        guard bytes.count - position >= 4 else {
            throw StrictJSONError.invalidEscape(byteOffset: sequenceOffset)
        }
        var value: UInt16 = 0
        for offset in 0..<4 {
            let byte = bytes[position + offset]
            let digit: UInt16
            switch byte {
            case 0x30...0x39: digit = UInt16(byte - 0x30)
            case 0x61...0x66: digit = UInt16(byte - 0x61 + 10)
            case 0x41...0x46: digit = UInt16(byte - 0x41 + 10)
            default: throw StrictJSONError.invalidEscape(byteOffset: sequenceOffset)
            }
            value = value << 4 | digit
        }
        position += 4
        return value
    }

    /// 解析数字；进入时 position 指向 `-`、数字或 `+`。
    /// 词法完全按 RFC 8259：`-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`。
    private mutating func parseNumber(path: JSONPath) throws -> JSONValue {
        let start = position
        consume(0x2D) // '-'
        guard position < bytes.count else { throw StrictJSONError.unexpectedEndOfInput }
        if consume(0x30) { // '0'
            // 前导零拒绝：0 之后不允许再跟数字。
            if position < bytes.count, isDigit(bytes[position]) {
                throw StrictJSONError.invalidNumber(byteOffset: start)
            }
        } else if isDigit(bytes[position]) {
            while position < bytes.count, isDigit(bytes[position]) {
                position += 1
            }
        } else {
            throw StrictJSONError.invalidNumber(byteOffset: start)
        }
        var hasFractionOrExponent = false
        if consume(0x2E) { // '.'
            hasFractionOrExponent = true
            guard position < bytes.count, isDigit(bytes[position]) else {
                throw StrictJSONError.invalidNumber(byteOffset: start)
            }
            while position < bytes.count, isDigit(bytes[position]) {
                position += 1
            }
        }
        if position < bytes.count, bytes[position] == 0x65 || bytes[position] == 0x45 { // e/E
            hasFractionOrExponent = true
            position += 1
            if position < bytes.count, bytes[position] == 0x2B || bytes[position] == 0x2D {
                position += 1
            }
            guard position < bytes.count, isDigit(bytes[position]) else {
                throw StrictJSONError.invalidNumber(byteOffset: start)
            }
            while position < bytes.count, isDigit(bytes[position]) {
                position += 1
            }
        }
        guard let text = String(bytes: bytes[start..<position], encoding: .utf8) else {
            throw StrictJSONError.invalidNumber(byteOffset: start)
        }
        return try numberValue(text: text, hasFractionOrExponent: hasFractionOrExponent, start: start, path: path)
    }

    /// 数字词法到 JSONNumber 的转换（自 parseNumber 提取以控制函数复杂度）。
    private func numberValue(
        text: String, hasFractionOrExponent: Bool, start: Int, path: JSONPath
    ) throws -> JSONValue {
        if !hasFractionOrExponent {
            guard let raw = Int64(text) else {
                // 超出 Int64 必然也超出安全整数范围。
                throw StrictJSONError.unsafeInteger(path: path)
            }
            guard let number = try? JSONNumber(raw) else {
                throw StrictJSONError.unsafeInteger(path: path)
            }
            return .number(number)
        }
        guard let double = Double(text), double.isFinite else {
            // 词法已合法，Double 失败仅可能是溢出为 ±Infinity（如 1e400）。
            throw StrictJSONError.nonFiniteNumber(byteOffset: start)
        }
        do {
            return .number(try JSONNumber(double))
        } catch let error as JSONNumberError {
            switch error {
            case .notFinite:
                throw StrictJSONError.nonFiniteNumber(byteOffset: start)
            case .integerOutOfSafeRange:
                throw StrictJSONError.unsafeInteger(path: path)
            }
        } catch {
            throw StrictJSONError.invalidNumber(byteOffset: start)
        }
    }

    private func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }
}
