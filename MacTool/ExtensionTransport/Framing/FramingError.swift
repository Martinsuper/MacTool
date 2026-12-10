//
// FramingError.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Framing
//
// Content-Length 帧解析与编码的结构化错误（docs/plugin-sdk-protocol.md 第 6 节）：
// - 帧边界错误无法信任长度时必须失败关闭连接，绝不静默同步或丢弃字节；
// - 每一类拒绝都有独立的 case 以便宿主定位与测试断言：超长头、非 ASCII、
//   日志污染、非法/重复/缺失 Content-Length、非法长度、正文超限、半帧 EOF；
// - 长度校验采用 1.0 规范形式：头名大小写不敏感、冒号后恰好一个空格、
//   值是无符号纯十进制且无前导零（0 本身见 zeroContentLength）。
//

/// Content-Length 帧层错误。
public enum FramingError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 构造时给出的额度上限不合法（必须为正数）。
    case invalidLimits(field: String, value: Int)
    /// 头部块总字节数超过上限（含终止的 CRLFCRLF）。
    case headerTooLarge(limit: Int, observed: Int)
    /// 头部出现非 ASCII 字节（>= 0x80）。
    case nonASCIIHeader
    /// 头部出现控制字符或 DEL（TAB、CR、LF 除外）。
    case invalidHeaderByte(UInt8)
    /// 帧起始位置出现非头部日志污染行（例如插件误写到 stdout 的纯文本行）。
    case logPollution(String)
    /// 头部中出现不符合 `Header: Value` 规范的行（含裸 LF/孤立 CR）。
    case invalidHeaderLine(String)
    /// 出现 1.0 帧头不允许的未知头名（原样保留发送方大小写）。
    case unexpectedHeader(String)
    /// `Content-Length` 重复出现（大小写不敏感比对），拒绝以防长度走私。
    case duplicateContentLength
    /// 头部终止时没有 `Content-Length` 头。
    case missingContentLength
    /// `Content-Length` 值不是规范的无符号纯十进制：
    /// 空值、符号、非数字、内部/前导/尾随空白、前导零或溢出均归此类。
    case invalidContentLength(String)
    /// `Content-Length` 为 0（正文长度必须在 1 与额度上限之间）。
    case zeroContentLength
    /// 声明长度超过正文额度上限（收到完整头后提前拒绝，不分配超限缓冲）。
    case contentLengthExceedsLimit(declared: Int, limit: Int)
    /// 待写正文为空（写入前校验）。
    case emptyBody
    /// 待写正文超过正文额度上限（写入前校验，字节数为实际正文长）。
    case bodyTooLarge(byteCount: Int, limit: Int)
    /// EOF 时仍有未消费字节（半截头、或尚未 drain 的完整帧残留在缓冲中）。
    case unfinishedBytesAtEOF(bufferedBytes: Int)
    /// EOF 时正文未收齐：声明正文长与已缓冲字节数。
    case incompleteBodyAtEOF(expectedBytes: Int, bufferedBytes: Int)
    /// 干净 EOF 后继续 append/nextFrame。
    case readerAlreadyFinished

    public var description: String {
        switch self {
        case .invalidLimits(let field, let value):
            return "帧额度非法：\(field)=\(value)，必须为正数"
        case .headerTooLarge(let limit, let observed):
            return "帧头过长：观测 \(observed) 字节超过上限 \(limit) 字节"
        case .nonASCIIHeader:
            return "帧头包含非 ASCII 字节"
        case .invalidHeaderByte(let byte):
            return "帧头包含非法控制字节 0x\(String(byte, radix: 16))"
        case .logPollution(let line):
            return "帧起始位置出现日志污染行：\(line)"
        case .invalidHeaderLine(let line):
            return "非法帧头行：\(line)"
        case .unexpectedHeader(let name):
            return "不允许的帧头：\(name)（1.0 仅允许 Content-Length）"
        case .duplicateContentLength:
            return "Content-Length 头重复出现"
        case .missingContentLength:
            return "帧头缺少 Content-Length"
        case .invalidContentLength(let raw):
            return "Content-Length 值非法：\(raw)"
        case .zeroContentLength:
            return "Content-Length 为 0，正文不得为空"
        case .contentLengthExceedsLimit(let declared, let limit):
            return "Content-Length \(declared) 超过正文上限 \(limit) 字节"
        case .emptyBody:
            return "待写帧正文为空"
        case .bodyTooLarge(let byteCount, let limit):
            return "待写正文 \(byteCount) 字节超过上限 \(limit) 字节"
        case .unfinishedBytesAtEOF(let bufferedBytes):
            return "EOF 时仍有 \(bufferedBytes) 字节未消费（半帧或未 drain 的帧）"
        case .incompleteBodyAtEOF(let expected, let buffered):
            return "EOF 时正文未收齐：已缓冲 \(buffered)/\(expected) 字节"
        case .readerAlreadyFinished:
            return "读取器已在 EOF 干净结束，不能继续使用"
        }
    }
}
