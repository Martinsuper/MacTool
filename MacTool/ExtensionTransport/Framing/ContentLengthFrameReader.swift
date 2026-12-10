//
// ContentLengthFrameReader.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Framing
//
// Content-Length 增量帧解析器（docs/plugin-sdk-protocol.md 第 6 节）：
// 线上形式 `Content-Length: <n>\r\n\r\n<UTF-8 JSON body>`，n 为正文的
// UTF-8 字节数（不是字符数）。本解析器是逐字节安全的状态机：
// - Header 阶段：逐行消费 CRLF 行，行长/总长受 maxHeaderBytes 约束；
//   每行必须命中 1.0 规范形式（头名大小写不敏感且无空白、冒号后恰好一个
//   空格、值是无符号纯十进制且无前导零），未知头、重复头、裸 LF/孤立 CR、
//   非 ASCII、帧起始处的日志污染行都立即以 FramingError 失败，绝不静默
//   丢弃或自行同步；半截行（可能在 CR 处被切断）留待下批字节。
// - Body 阶段：仅按声明长度收齐字节后整帧吐出，UTF-8 多字节字符可被任意
//   切断在块边界；单次 append 含多帧时先行帧按序吐出，尾部残片保留。
// - 声明长度在头完整那一刻校验：0/负数/符号/非纯数字/溢出拒绝，超过正文
//   上限提前拒绝且不按声明长度分配缓冲（缓冲只随实际到达字节增长）。
// - 一旦失败，读取器被毒化：后续 append/nextFrame/finishAtEOF 重抛同一错误。
// - finishAtEOF：恰处帧边界干净结束；存在未消费字节或正文未收齐明确报错。
// 调用方须在 append 后循环 nextFrame() 直到 nil 再判定半帧；EOF 前须 drain 完。
//

import Foundation
import PluginSDK

/// 增量 Content-Length 帧读取器（值类型，由单一读取任务拥有，不可并发共享）。
public struct ContentLengthFrameReader {
    /// 帧头块字节上限（含终止 CRLFCRLF），默认 ProtocolQuotas.maxHeaderBytes。
    public let maxHeaderBytes: Int
    /// 帧正文字节上限，默认 ProtocolQuotas.maxFrameBytes。
    public let maxBodyBytes: Int

    private enum Phase: Equatable {
        case header
        case body(expected: Int)
    }

    private var buffer: [UInt8] = []
    private var phase: Phase = .header
    private var failure: FramingError?
    private var finished = false

    /// 以给定额度构造；额度非法时在首次使用（append/nextFrame/finishAtEOF）抛出，
    /// 默认值与 ProtocolQuotas 一致，初始化覆盖仅供边界测试与协商后的较小额度。
    public init(
        maxHeaderBytes: Int = ProtocolQuotas.maxHeaderBytes,
        maxBodyBytes: Int = ProtocolQuotas.maxFrameBytes
    ) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
    }

    /// 是否恰处帧边界（无缓冲字节且处于等帧头阶段）。
    public var isAtFrameBoundary: Bool {
        if case .header = phase { return buffer.isEmpty }
        return false
    }

    /// 尚未消费的字节数。
    public var bufferedByteCount: Int { buffer.count }

    /// 正待收取的正文声明字节数；等帧头阶段为 nil。
    public var pendingBodyLength: Int? {
        if case .body(let expected) = phase { return expected }
        return nil
    }

    /// 读取器是否已因帧错误失败（毒化后拒绝一切后续输入）。
    public var hasFailed: Bool { failure != nil }

    // MARK: 输入

    /// 追加一段任意切块的输入字节，随后循环 nextFrame() 取出完整帧。
    /// 头部阶段的早期违规（超长头、污染、重复/非法长度等）在本调用即抛出，
    /// 正文中的相邻下一帧错误要等其成为当前帧时才在后续调用抛出。
    public mutating func append(_ data: Data) throws {
        try appendBytes(Array(data))
    }

    /// append(_:) 的字节数组形式。
    public mutating func append(_ bytes: [UInt8]) throws {
        try appendBytes(bytes)
    }

    private mutating func appendBytes(_ bytes: [UInt8]) throws {
        try ensureUsableForMoreInput()
        buffer.append(contentsOf: bytes)
        try scanHeaderIfNeeded()
    }

    // MARK: 输出

    /// 取出当前已收齐的一帧正文；半帧返回 nil（完好保留状态等待下批字节）。
    public mutating func nextFrame() throws -> Data? {
        try ensureUsableForMoreInput()
        try scanHeaderIfNeeded()
        guard case .body(let expected) = phase else { return nil }
        guard buffer.count >= expected else { return nil }
        let body = Data(buffer.prefix(expected))
        buffer.removeFirst(expected)
        phase = .header
        return body
    }

    /// EOF 收尾：缓冲为空且处帧边界时干净结束并返回；阶段为正文收齐中、
    /// 头部半截、或仍有完整帧尚未 drain 时抛出对应的 unfinished 错误。
    /// 干净结束后再次调用幂等成功，继续 append/nextFrame 抛 readerAlreadyFinished。
    public mutating func finishAtEOF() throws {
        if let failure { throw failure }
        try validateLimitsOrFail()
        if finished { return }
        switch phase {
        case .body(let expected):
            if buffer.count >= expected {
                // 正文已收齐但调用方尚未 drain：EOF 前必须先取走完整帧。
                throw recordFailure(.unfinishedBytesAtEOF(bufferedBytes: buffer.count))
            }
            throw recordFailure(
                .incompleteBodyAtEOF(expectedBytes: expected, bufferedBytes: buffer.count)
            )
        case .header:
            guard buffer.isEmpty else {
                throw recordFailure(.unfinishedBytesAtEOF(bufferedBytes: buffer.count))
            }
            finished = true
        }
    }

    // MARK: 内部状态机

    private mutating func ensureUsableForMoreInput() throws {
        if let failure { throw failure }
        if finished { throw FramingError.readerAlreadyFinished }
        try validateLimitsOrFail()
    }

    private mutating func validateLimitsOrFail() throws {
        if maxHeaderBytes < 1 {
            throw recordFailure(.invalidLimits(field: "maxHeaderBytes", value: maxHeaderBytes))
        }
        if maxBodyBytes < 1 {
            throw recordFailure(.invalidLimits(field: "maxBodyBytes", value: maxBodyBytes))
        }
    }

    private mutating func recordFailure(_ error: FramingError) -> FramingError {
        failure = error
        return error
    }

    private mutating func scanHeaderIfNeeded() throws {
        guard case .header = phase else { return }
        do {
            try scanHeader()
        } catch let error as FramingError {
            throw recordFailure(error)
        }
    }

    /// 扫描当前缓冲（等帧头阶段）：逐行校验已收齐的头行；终止空行到达时
    /// 转入正文阶段并把已缓冲字节收归正文。未收齐时原样保留等待下批字节，
    /// 仅先做长度上限与已完结行/裸行终止符的确定性违规检查。
    private mutating func scanHeader() throws {
        if let terminatorEnd = findHeaderTerminatorEnd() {
            if terminatorEnd > maxHeaderBytes {
                throw FramingError.headerTooLarge(
                    limit: maxHeaderBytes, observed: terminatorEnd
                )
            }
        } else if buffer.count > maxHeaderBytes {
            throw FramingError.headerTooLarge(
                limit: maxHeaderBytes, observed: buffer.count
            )
        }

        var lineStart = 0
        var isFirstLine = true
        var seenContentLength = false
        var parsedLength: Int?
        var index = 0
        while index < buffer.count {
            let byte = buffer[index]
            if byte >= 0x80 { throw FramingError.nonASCIIHeader }
            if (byte < 0x20 && byte != 0x0D && byte != 0x0A && byte != 0x09) || byte == 0x7F {
                throw FramingError.invalidHeaderByte(byte)
            }
            if byte == 0x0A {
                if index == 0 || buffer[index - 1] != 0x0D {
                    let line = Array(buffer[lineStart..<index])
                    throw Self.malformedLineError(lineBytes: line, isFirstLine: isFirstLine)
                }
                let line = Array(buffer[lineStart..<(index - 1)])
                if line.isEmpty {
                    guard seenContentLength, let length = parsedLength else {
                        throw FramingError.missingContentLength
                    }
                    buffer.removeFirst(index + 1)
                    phase = .body(expected: length)
                    return
                }
                try Self.parseHeaderLine(
                    line, isFirstLine: isFirstLine,
                    seenContentLength: &seenContentLength,
                    parsedLength: &parsedLength,
                    maxBodyBytes: maxBodyBytes
                )
                lineStart = index + 1
                isFirstLine = false
            } else if byte == 0x0D {
                if index + 1 == buffer.count { break }
                if buffer[index + 1] != 0x0A {
                    let line = Array(buffer[lineStart..<index])
                    throw Self.malformedLineError(lineBytes: line, isFirstLine: isFirstLine)
                }
            }
            index += 1
        }
    }

    private func findHeaderTerminatorEnd() -> Int? {
        guard buffer.count >= 4 else { return nil }
        for start in 0...(buffer.count - 4) {
            if buffer[start] == 0x0D, buffer[start + 1] == 0x0A,
               buffer[start + 2] == 0x0D, buffer[start + 3] == 0x0A {
                return start + 4
            }
        }
        return nil
    }

    /// 裸 LF / 孤立 CR 的归类：行本身是规范 Content-Length 头时记为行终止符
    /// 畸形（invalidHeaderLine）；帧首行不是规范头形态时记为日志污染。
    private static func malformedLineError(
        lineBytes: [UInt8], isFirstLine: Bool
    ) -> FramingError {
        let line = Self.lossyUTF8String(lineBytes)
        if line.isEmpty { return .invalidHeaderLine(line) }
        if isFirstLine && !isCanonicalContentLengthLine(lineBytes) {
            return .logPollution(line)
        }
        return .invalidHeaderLine(line)
    }

    /// 有损 UTF-8 文本化：合法字节走可失败解码显式解包分支；非法字节
    /// 按 Unicode 最大子串替换规则逐段以 U+FFFD 替换（与标准有损
    /// 解码在全部字节组合上等价），仅供畸形行诊断载荷使用。
    private static func lossyUTF8String(_ bytes: [UInt8]) -> String {
        if let valid = String(bytes: bytes, encoding: .utf8) {
            return valid
        }
        var result = ""
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let first = bytes[index]
            if first < 0x80 {
                result.unicodeScalars.append(Unicode.Scalar(first))
                index += 1
                continue
            }
            let length: Int
            let secondRange: ClosedRange<UInt8>
            switch first {
            case 0xC2...0xDF:
                length = 2
                secondRange = 0x80...0xBF
            case 0xE0:
                length = 3
                secondRange = 0xA0...0xBF
            case 0xE1...0xEC, 0xEE...0xEF:
                length = 3
                secondRange = 0x80...0xBF
            case 0xED:
                length = 3
                secondRange = 0x80...0x9F
            case 0xF0:
                length = 4
                secondRange = 0x90...0xBF
            case 0xF1...0xF3:
                length = 4
                secondRange = 0x80...0xBF
            case 0xF4:
                length = 4
                secondRange = 0x80...0x8F
            default:
                result.unicodeScalars.append("\u{FFFD}")
                index += 1
                continue
            }
            var consumed = 1
            if index + 1 < bytes.endIndex, secondRange.contains(bytes[index + 1]) {
                consumed = 2
                while consumed < length, index + consumed < bytes.endIndex,
                    (0x80...0xBF).contains(bytes[index + consumed]) {
                    consumed += 1
                }
            }
            if consumed == length {
                var value: UInt32 = UInt32(first)
                    & (length == 2 ? 0x1F : length == 3 ? 0x0F : 0x07)
                for offset in 1..<length {
                    value = (value << 6) | UInt32(bytes[index + offset] & 0x3F)
                }
                if let scalar = Unicode.Scalar(value) {
                    result.unicodeScalars.append(scalar)
                } else {
                    result.unicodeScalars.append("\u{FFFD}")
                }
            } else {
                result.unicodeScalars.append("\u{FFFD}")
            }
            index += consumed
        }
        return result
    }

    private static func isCanonicalContentLengthLine(_ lineBytes: [UInt8]) -> Bool {
        var seen = false
        var parsed: Int?
        do {
            try parseHeaderLine(
                lineBytes, isFirstLine: false,
                seenContentLength: &seen, parsedLength: &parsed,
                maxBodyBytes: Int.max
            )
            return parsed != nil
        } catch {
            return false
        }
    }

    /// 规范头行：`<name>: <value>`，name 仅字母/数字/连字符且大小写不敏感比对；
    /// 冒号后须恰好一个空格；值须为无符号纯十进制、无前导零、非 0、不超上限。
    private static func parseHeaderLine(
        _ lineBytes: [UInt8],
        isFirstLine: Bool,
        seenContentLength: inout Bool,
        parsedLength: inout Int?,
        maxBodyBytes: Int
    ) throws {
        let line = Self.lossyUTF8String(lineBytes)
        guard let colonIndex = lineBytes.firstIndex(of: 0x3A) else {
            throw isFirstLine
                ? FramingError.logPollution(line) : FramingError.invalidHeaderLine(line)
        }
        let nameBytes = Array(lineBytes[..<colonIndex])
        let isValidName = !nameBytes.isEmpty && nameBytes.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D
        }
        guard isValidName else {
            throw isFirstLine
                ? FramingError.logPollution(line) : FramingError.invalidHeaderLine(line)
        }
        let name = Self.lossyUTF8String(nameBytes)
        guard name.lowercased() == "content-length" else {
            throw isFirstLine
                ? FramingError.logPollution(line) : FramingError.unexpectedHeader(name)
        }
        if seenContentLength { throw FramingError.duplicateContentLength }
        seenContentLength = true

        let valueStart = colonIndex + 1
        guard valueStart < lineBytes.count else {
            throw FramingError.invalidContentLength("")
        }
        guard lineBytes[valueStart] == 0x20 else {
            throw FramingError.invalidContentLength(
                Self.lossyUTF8String(Array(lineBytes[valueStart...]))
            )
        }
        let tokenStart = valueStart + 1
        guard tokenStart < lineBytes.count else {
            throw FramingError.invalidContentLength("")
        }
        let tokenBytes = Array(lineBytes[tokenStart...])
        let rawValue = Self.lossyUTF8String(tokenBytes)
        guard tokenBytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw FramingError.invalidContentLength(rawValue)
        }
        if tokenBytes.count > 1, tokenBytes[0] == 0x30 {
            throw FramingError.invalidContentLength(rawValue)
        }
        var value = 0
        for digitByte in tokenBytes {
            let digit = Int(digitByte - 0x30)
            if value > (Int.max - digit) / 10 {
                throw FramingError.invalidContentLength(rawValue)
            }
            value = value * 10 + digit
        }
        if value == 0 { throw FramingError.zeroContentLength }
        if value > maxBodyBytes {
            throw FramingError.contentLengthExceedsLimit(
                declared: value, limit: maxBodyBytes
            )
        }
        parsedLength = value
    }
}
