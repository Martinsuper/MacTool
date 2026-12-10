//
// TextToolsDomain.swift
// MacTool 插件平台 · MacToolPlatformTests · SamplePlugins/TextTools
//
// T15 文本整理共享纯业务逻辑（docs/plugin-implementation-tasks.md T15；
// docs/plugin-development.md 第 5、5.2 节的原生示例领域逻辑）：
// - 零 AppKit / 系统剪贴板 / UI / 宿主依赖，只做纯 String 计算；
//   宿主复制动作由用户点击触发，本模块不读写系统剪贴板；
// - 标量级处理：按 Unicode 标量扫描换行（CRLF / 单独 CR / LF），
//   不把 "\r\n" 二次转换为 "\r\r\n"，不拆分字素簇（组合字符、
//   Emoji ZWJ 序列、CJK 多字节字符均按原始标量序列保留）；
// - `changed` 以标量序列比较判定，避免 Swift String 字素/规范等价
//   把 CR、LF 换行差异误判为未变化（或漏判变化）；
// - 供 T21 外部进程示例复用同一领域逻辑（纯 Swift 接口）。//

import Foundation

/// 目标换行样式：`lf` 输出 "\n"；`crlf` 输出 "\r\n"。
public enum TextToolsNewlineStyle: String, Codable, Sendable, Equatable, CaseIterable {
    case lf
    case crlf

    /// 换行序列文本。
    public var sequence: String {
        switch self {
        case .lf: return "\n"
        case .crlf: return "\r\n"
        }
    }
}

/// 文本整理生效选项（领域层）。
public struct TextToolsNormalizeOptions: Sendable, Equatable {
    /// 是否裁剪每行两端 ASCII 空格与制表符（仅 U+0020 / U+0009；
    /// 其他 Unicode 空白如 U+00A0、U+3000 不在裁剪范围内）。
    public let trimLines: Bool
    /// 是否折叠连续空行：裁剪后（启用裁剪时）的空行连续出现时，
    /// 只保留一个空行；单个空行保持不变；尾部换行是否存在保持不变。
    public let collapseBlankLines: Bool
    /// 目标换行样式。
    public let newline: TextToolsNewlineStyle

    public init(
        trimLines: Bool = TextToolsDomain.defaultTrimLines,
        collapseBlankLines: Bool = TextToolsDomain.defaultCollapseBlankLines,
        newline: TextToolsNewlineStyle = TextToolsDomain.defaultNewline
    ) {
        self.trimLines = trimLines
        self.collapseBlankLines = collapseBlankLines
        self.newline = newline
    }

    /// 设置 Schema 默认值对应的领域选项。
    public static let defaults = TextToolsNormalizeOptions()
}

/// 文本整理领域结果。
public struct TextToolsNormalizeResult: Sendable, Equatable {
    public let text: String
    /// 输出文本标量序列是否与原始输入不同（标量级精确比较）。
    public let changed: Bool

    public init(text: String, changed: Bool) {
        self.text = text
        self.changed = changed
    }
}

/// 文本整理命令输入：`text` 必填；三个可选字段显式传入时覆盖配置默认值。
public struct TextToolsNormalizeInput: Codable, Sendable, Equatable {
    public let text: String
    public let trimLines: Bool?
    public let collapseBlankLines: Bool?
    public let newline: TextToolsNewlineStyle?

    public init(
        text: String,
        trimLines: Bool? = nil,
        collapseBlankLines: Bool? = nil,
        newline: TextToolsNewlineStyle? = nil
    ) {
        self.text = text
        self.trimLines = trimLines
        self.collapseBlankLines = collapseBlankLines
        self.newline = newline
    }
}

/// 文本整理命令输出：整理结果与是否发生变化。
public struct TextToolsNormalizeOutput: Codable, Sendable, Equatable {
    public let text: String
    public let changed: Bool

    public init(text: String, changed: Bool) {
        self.text = text
        self.changed = changed
    }
}

// MARK: - 领域逻辑

/// 纯文本整理领域逻辑：换行统一、按行裁剪、连续空行折叠。
public enum TextToolsDomain {
    /// 输入文本码点上限（docs/plugin-development.md 第 5 节；Handler 校验）。
    public static let maxInputCodePoints = 100_000

    /// 设置键名与设置 Schema 默认值（docs/plugin-development.md 第 5.1 节适配）。
    public static let trimLinesSettingKey = "trimLines"
    public static let collapseBlankLinesSettingKey = "collapseBlankLines"
    public static let newlineSettingKey = "newline"
    public static let defaultTrimLines = true
    public static let defaultCollapseBlankLines = false
    public static let defaultNewline: TextToolsNewlineStyle = .lf

    /// 以生效选项整理文本。
    public static func normalize(
        _ source: String, options: TextToolsNormalizeOptions
    ) -> TextToolsNormalizeResult {
        normalize(
            source,
            trimLines: options.trimLines,
            collapseBlankLines: options.collapseBlankLines,
            newline: options.newline
        )
    }

    /// 以默认选项整理文本。
    public static func normalize(_ source: String) -> TextToolsNormalizeResult {
        normalize(source, options: .defaults)
    }

    /// 整理文本：
    /// 1. 标量扫描统一换行：CRLF 作为一次换行、单独 CR 作为一次换行、
    ///    LF 作为一次换行；保留换行数量与“是否以换行收尾”；
    /// 2. `trimLines` 时只裁剪每行两端 ASCII 空格/制表符；
    /// 3. `collapseBlankLines` 时把连续空行折叠为一个空行；
    /// 4. 按目标样式输出换行；`changed` 用标量序列与原文本比较。
    public static func normalize(
        _ source: String,
        trimLines: Bool,
        collapseBlankLines: Bool,
        newline: TextToolsNewlineStyle
    ) -> TextToolsNormalizeResult {
        let scalars = Array(source.unicodeScalars)
        let carriageReturn: UInt32 = 0x0D
        let lineFeed: UInt32 = 0x0A

        // 按标量拆行：CR、LF 标量不可能是组合字符或 ZWJ 序列的一部分，
        // 其余标量原样进入当前行，字素簇因此不被破坏。
        var contentLines: [[UnicodeScalar]] = []
        var currentLine: [UnicodeScalar] = []
        var endsWithNewline = false
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == carriageReturn {
                contentLines.append(currentLine)
                currentLine = []
                endsWithNewline = true
                // CRLF 消费第二个标量，避免二次转换产生 CR CR LF。
                if index + 1 < scalars.count, scalars[index + 1].value == lineFeed {
                    index += 1
                }
            } else if scalar.value == lineFeed {
                contentLines.append(currentLine)
                currentLine = []
                endsWithNewline = true
            } else {
                currentLine.append(scalar)
                endsWithNewline = false
            }
            index += 1
        }
        // 最后一个换行之后的片段：以换行收尾时是“尾随片段”（不计为内容行），
        // 否则是最后一行内容。空字符串得到一个空内容行。
        if !endsWithNewline {
            contentLines.append(currentLine)
        }

        if trimLines {
            contentLines = contentLines.map(trimmedLine)
        }

        if collapseBlankLines {
            var collapsed: [[UnicodeScalar]] = []
            var previousWasBlank = false
            for line in contentLines {
                let isBlank = line.isEmpty
                // 连续空行只保留第一个；单个空行与非空行原样保留。
                if isBlank, previousWasBlank { continue }
                collapsed.append(line)
                previousWasBlank = isBlank
            }
            contentLines = collapsed
        }

        // 重组：内容行之间用目标换行连接；以换行收尾时补回尾随换行。
        var outputSegments = contentLines
        if endsWithNewline {
            outputSegments.append([])
        }
        let newlineScalars = Array(newline.sequence.unicodeScalars)
        var outputScalars: [UnicodeScalar] = []
        for (position, line) in outputSegments.enumerated() {
            if position > 0 {
                outputScalars.append(contentsOf: newlineScalars)
            }
            outputScalars.append(contentsOf: line)
        }

        return TextToolsNormalizeResult(
            text: String(String.UnicodeScalarView(outputScalars)),
            // 标量序列比较：例如 "\r\n" -> "\n"、"\n" -> "\r\n" 均判为变化，
            // 不受字素等价影响。
            changed: outputScalars != scalars
        )
    }

    /// 只裁剪行首/行尾 ASCII 空格（U+0020）与制表符（U+0009）。
    private static func trimmedLine(_ line: [UnicodeScalar]) -> [UnicodeScalar] {
        var start = line.startIndex
        var end = line.endIndex
        while start < end, line[start].value == 0x20 || line[start].value == 0x09 {
            start += 1
        }
        while end > start, line[end - 1].value == 0x20 || line[end - 1].value == 0x09 {
            end -= 1
        }
        return Array(line[start..<end])
    }
}
