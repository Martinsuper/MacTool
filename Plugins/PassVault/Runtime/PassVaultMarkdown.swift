import Foundation

// MARK: - 块级结构

/// Markdown 块级结构（轻量渲染器，仅覆盖备注展示所需子集）。
enum PassVaultMarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case list(ordered: Bool, start: Int, items: [PassVaultMarkdownListItem])
    case blockquote(blocks: [PassVaultMarkdownBlock])
    case codeBlock(language: String?, code: String)
    case thematicBreak
    case table(headers: [String], alignments: [PassVaultMarkdownTableAlignment], rows: [[String]])
}

enum PassVaultMarkdownTableAlignment: Equatable {
    case left, center, right
}

struct PassVaultMarkdownListItem: Equatable {
    var level: Int
    var text: String
    /// 任务列表勾选态；nil 表示普通列表项。
    var checked: Bool?
}

// MARK: - 行内片段

/// 行内样式片段（粗/斜/代码/删除线/链接由解析器拆分）。
struct PassVaultMarkdownSegment: Equatable {
    var text: String
    var bold = false
    var italic = false
    var code = false
    var strikethrough = false
    var link: String?
    /// 图片语法只保留替代文本（alt），不加载远程图片。
    var isImage = false
}

// MARK: - 解析器

/// 轻量 Markdown 解析器：块级手写扫描 + 行内递归拆分。
/// 识别不了的语法原样保留为文本，保证备注内容不丢失。
enum PassVaultMarkdown {
    static func parseBlocks(_ source: String) -> [PassVaultMarkdownBlock] {
        parseBlocks(source, depth: 0)
    }

    static func parseInline(_ source: String) -> [PassVaultMarkdownSegment] {
        parseInlineRun(Array(source), base: PassVaultMarkdownSegment(text: ""), allowLinks: true)
    }

    // MARK: 块级

    private static func parseBlocks(_ source: String, depth: Int) -> [PassVaultMarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [PassVaultMarkdownBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                index += 1
                continue
            }
            if let fence = fenceStart(line) {
                let parsed = consumeFence(lines, from: index, fence: fence)
                blocks.append(.codeBlock(language: parsed.language, code: parsed.code))
                index = parsed.nextIndex
                continue
            }
            if let heading = atxHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }
            if isThematicBreak(line) {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }
            if depth < 10, isQuoteLine(line) {
                let parsed = consumeBlockquote(lines, from: index, depth: depth)
                blocks.append(.blockquote(blocks: parsed.blocks))
                index = parsed.nextIndex
                continue
            }
            if let table = tableHeader(at: index, in: lines) {
                blocks.append(.table(headers: table.headers, alignments: table.alignments, rows: table.rows))
                index = table.nextIndex
                continue
            }
            if listItemLine(line) != nil {
                let parsed = consumeList(lines, from: index)
                blocks.append(parsed.block)
                index = parsed.nextIndex
                continue
            }
            if leadingSpaces(line) >= 4 {
                let parsed = consumeIndentedCode(lines, from: index)
                blocks.append(.codeBlock(language: nil, code: parsed.code))
                index = parsed.nextIndex
                continue
            }
            let parsed = consumeParagraph(lines, from: index)
            blocks.append(parsed.block)
            index = parsed.nextIndex
        }
        return blocks
    }

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " {
                count += 1
            } else if character == "\t" {
                count += 4 - (count % 4)
            } else {
                break
            }
        }
        return count
    }

    private static func droppingLeadingSpaces(_ line: String, max: Int = 3) -> String {
        var remaining = max
        var rest = Substring(line)
        while remaining > 0, let first = rest.first, first == " " || first == "\t" {
            rest = rest.dropFirst()
            remaining -= first == "\t" ? 4 : 1
        }
        return String(rest)
    }

    // MARK: 围栏代码块

    private struct FenceStart {
        var marker: Character
        var length: Int
        var language: String?
    }

    private static func fenceStart(_ line: String) -> FenceStart? {
        guard leadingSpaces(line) <= 3 else { return nil }
        let rest = droppingLeadingSpaces(line)
        guard let first = rest.first, first == "`" || first == "~" else { return nil }
        var length = 0
        for character in rest {
            if character == first {
                length += 1
            } else {
                break
            }
        }
        guard length >= 3 else { return nil }
        let info = String(rest.dropFirst(length)).trimmingCharacters(in: .whitespaces)
        // 反引号围栏的信息串不能再含反引号，否则不是围栏（按普通段落处理）。
        if first == "`", info.contains("`") {
            return nil
        }
        return FenceStart(marker: first, length: length, language: info.split(separator: " ").first.map(String.init))
    }

    private static func isFenceClose(_ line: String, fence: FenceStart) -> Bool {
        guard leadingSpaces(line) <= 3 else { return false }
        let rest = droppingLeadingSpaces(line)
        var length = 0
        for character in rest {
            if character == fence.marker {
                length += 1
            } else {
                break
            }
        }
        return length >= fence.length
            && rest.dropFirst(length).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func consumeFence(_ lines: [String], from start: Int, fence: FenceStart)
        -> (language: String?, code: String, nextIndex: Int) {
        var codeLines: [String] = []
        var index = start + 1
        while index < lines.count {
            if isFenceClose(lines[index], fence: fence) {
                return (fence.language, codeLines.joined(separator: "\n"), index + 1)
            }
            codeLines.append(lines[index])
            index += 1
        }
        return (fence.language, codeLines.joined(separator: "\n"), index)
    }

    private static func consumeIndentedCode(_ lines: [String], from start: Int)
        -> (code: String, nextIndex: Int) {
        var codeLines: [String] = []
        var index = start
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                codeLines.append("")
                index += 1
                continue
            }
            guard leadingSpaces(line) >= 4 else { break }
            codeLines.append(droppingLeadingSpaces(line, max: 4))
            index += 1
        }
        while codeLines.last == "" {
            codeLines.removeLast()
        }
        return (codeLines.joined(separator: "\n"), index)
    }

    // MARK: 标题 / 分隔线

    private static func atxHeading(_ line: String) -> (level: Int, text: String)? {
        guard leadingSpaces(line) <= 3 else { return nil }
        let rest = droppingLeadingSpaces(line)
        var level = 0
        for character in rest {
            if character == "#" {
                level += 1
            } else {
                break
            }
        }
        guard level >= 1, level <= 6 else { return nil }
        let after = rest.dropFirst(level)
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        var text = after.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") {
            text = String(text.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return (level, text)
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        guard leadingSpaces(line) <= 3 else { return false }
        let compact = droppingLeadingSpaces(line).filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first else { return false }
        return (first == "-" || first == "*" || first == "_") && compact.allSatisfy { $0 == first }
    }

    private static func setextLevel(_ line: String) -> Int? {
        guard leadingSpaces(line) <= 3 else { return nil }
        let trimmed = droppingLeadingSpaces(line).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) {
            return 1
        }
        if trimmed.allSatisfy({ $0 == "-" }) {
            return 2
        }
        return nil
    }

    // MARK: 引用

    private static func isQuoteLine(_ line: String) -> Bool {
        guard leadingSpaces(line) <= 3 else { return false }
        return droppingLeadingSpaces(line).hasPrefix(">")
    }

    private static func quoteContent(_ line: String) -> String {
        var rest = Substring(droppingLeadingSpaces(line))
        rest = rest.dropFirst() // '>'
        if rest.first == " " {
            rest = rest.dropFirst()
        }
        return String(rest)
    }

    private static func consumeBlockquote(_ lines: [String], from start: Int, depth: Int)
        -> (blocks: [PassVaultMarkdownBlock], nextIndex: Int) {
        var inner: [String] = []
        var index = start
        while index < lines.count {
            let line = lines[index]
            if isQuoteLine(line) {
                inner.append(quoteContent(line))
                index += 1
                continue
            }
            // 懒续行：引用段落未结束时，普通文本行并入引用。
            if !isBlank(line), !inner.isEmpty, !startsOtherBlock(at: index, in: lines) {
                inner.append(line)
                index += 1
                continue
            }
            break
        }
        return (parseBlocks(inner.joined(separator: "\n"), depth: depth + 1), index)
    }

    // MARK: 表格

    private struct TableParse {
        var headers: [String]
        var alignments: [PassVaultMarkdownTableAlignment]
        var rows: [[String]]
        var nextIndex: Int
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed = String(trimmed.dropFirst())
        }
        if trimmed.hasSuffix("|"), !trimmed.hasSuffix("\\|") {
            trimmed = String(trimmed.dropLast())
        }
        // 以未转义的 | 切分；\| 还原为 |
        var cells: [String] = []
        var current = ""
        var previous: Character?
        for character in trimmed {
            if character == "|", previous != "\\" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else if character == "|", previous == "\\" {
                current.removeLast()
                current.append("|")
            } else {
                current.append(character)
            }
            previous = character
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func tableSeparatorAlignments(_ line: String) -> [PassVaultMarkdownTableAlignment]? {
        guard line.contains("-") else { return nil }
        let cells = splitTableRow(line)
        guard !cells.isEmpty else { return nil }
        var alignments: [PassVaultMarkdownTableAlignment] = []
        for cell in cells {
            let compact = cell.replacingOccurrences(of: " ", with: "")
            guard !compact.isEmpty, compact.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            guard compact.contains("-") else { return nil }
            if compact.hasPrefix(":") && compact.hasSuffix(":") && compact.count >= 3 {
                alignments.append(.center)
            } else if compact.hasSuffix(":") {
                alignments.append(.right)
            } else {
                alignments.append(.left)
            }
        }
        return alignments
    }

    private static func tableHeader(at index: Int, in lines: [String]) -> TableParse? {
        guard index + 1 < lines.count, lines[index].contains("|") else { return nil }
        guard let alignments = tableSeparatorAlignments(lines[index + 1]) else { return nil }
        let headers = splitTableRow(lines[index])
        guard headers.count == alignments.count, headers.count > 0 else { return nil }
        var rows: [[String]] = []
        var next = index + 2
        while next < lines.count, !isBlank(lines[next]), lines[next].contains("|") {
            var row = splitTableRow(lines[next])
            if row.count > headers.count {
                row = Array(row.prefix(headers.count))
            }
            while row.count < headers.count {
                row.append("")
            }
            rows.append(row)
            next += 1
        }
        return TableParse(headers: headers, alignments: alignments, rows: rows, nextIndex: next)
    }

    // MARK: 列表

    private struct ListItemLine {
        var indent: Int
        var ordered: Bool
        var number: Int
        var content: String
        var contentColumn: Int
    }

    private struct ListParse {
        var block: PassVaultMarkdownBlock
        var nextIndex: Int
    }

    private static func listItemLine(_ line: String) -> ListItemLine? {
        let indent = leadingSpaces(line)
        let rest = droppingLeadingSpaces(line, max: .max)
        guard let first = rest.first else { return nil }
        if first == "-" || first == "*" || first == "+" {
            let after = rest.dropFirst()
            guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
            let spaces = after.prefix { $0 == " " || $0 == "\t" }.count
            let content = String(after.dropFirst(spaces))
            return ListItemLine(indent: indent, ordered: false, number: 0,
                                content: content, contentColumn: indent + 1 + spaces)
        }
        var digits = ""
        for character in rest {
            if character.isNumber {
                digits.append(character)
            } else {
                break
            }
        }
        guard !digits.isEmpty, digits.count <= 9, let number = Int(digits) else { return nil }
        let marker = rest.dropFirst(digits.count)
        guard let dot = marker.first, dot == "." || dot == ")" else { return nil }
        let after = marker.dropFirst()
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        let spaces = after.prefix { $0 == " " || $0 == "\t" }.count
        let content = String(after.dropFirst(spaces))
        return ListItemLine(indent: indent, ordered: true, number: number,
                            content: content, contentColumn: indent + digits.count + 1 + spaces)
    }

    private static func taskState(_ content: String) -> (checked: Bool?, text: String) {
        for (prefix, checked) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where content.hasPrefix(prefix) {
            return (checked, String(content.dropFirst(prefix.count)))
        }
        if content == "[ ]" {
            return (false, "")
        }
        if content == "[x]" || content == "[X]" {
            return (true, "")
        }
        return (nil, content)
    }

    private static func consumeList(_ lines: [String], from start: Int) -> ListParse {
        guard let first = listItemLine(lines[start]) else {
            return ListParse(block: .paragraph(text: lines[start]), nextIndex: start + 1)
        }
        let baseIndent = first.indent
        var items: [PassVaultMarkdownListItem] = []
        var lastContentColumn = first.contentColumn
        var index = start
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                // 空行后若仍是同级列表项则继续，否则列表结束（不吞空行）。
                var lookahead = index + 1
                while lookahead < lines.count, isBlank(lines[lookahead]) {
                    lookahead += 1
                }
                guard lookahead < lines.count,
                      let nextItem = listItemLine(lines[lookahead]),
                      nextItem.indent >= baseIndent,
                      nextItem.ordered == first.ordered else { break }
                index = lookahead
                continue
            }
            if let item = listItemLine(line) {
                guard item.indent >= baseIndent, item.ordered == first.ordered else { break }
                let level = min((item.indent - baseIndent) / 2, 2)
                let task = taskState(item.content)
                items.append(PassVaultMarkdownListItem(level: level, text: task.text, checked: task.checked))
                lastContentColumn = item.contentColumn
                index += 1
                continue
            }
            // 续行：缩进到内容列的普通行并入上一项。
            if leadingSpaces(line) >= lastContentColumn, !items.isEmpty {
                items[items.count - 1].text += " " + line.trimmingCharacters(in: .whitespaces)
                index += 1
                continue
            }
            break
        }
        let block = PassVaultMarkdownBlock.list(
            ordered: first.ordered, start: first.ordered ? first.number : 1, items: items)
        return ListParse(block: block, nextIndex: index)
    }

    // MARK: 段落

    private static func startsOtherBlock(at index: Int, in lines: [String]) -> Bool {
        let line = lines[index]
        if fenceStart(line) != nil || atxHeading(line) != nil || isThematicBreak(line) || isQuoteLine(line) {
            return true
        }
        if listItemLine(line) != nil {
            return true
        }
        return tableHeader(at: index, in: lines) != nil
    }

    private static func consumeParagraph(_ lines: [String], from start: Int)
        -> (block: PassVaultMarkdownBlock, nextIndex: Int) {
        var collected: [String] = [droppingLeadingSpaces(lines[start])]
        var index = start + 1
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                break
            }
            if collected.count == 1, let level = setextLevel(line) {
                let text = collected[0].trimmingCharacters(in: .whitespaces)
                return (.heading(level: level, text: text), index + 1)
            }
            if startsOtherBlock(at: index, in: lines) {
                break
            }
            // 段落续行不能是缩进代码块（4 空格在段落中只是行首空白）。
            collected.append(droppingLeadingSpaces(lines[index], max: 4))
            index += 1
        }
        var text = ""
        for (offset, piece) in collected.enumerated() {
            if offset > 0 {
                text += hardBreakSuffix(collected[offset - 1]) ? "\n" : " "
            }
            var trimmed = piece.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("\\") {
                trimmed = String(trimmed.dropLast())
            }
            if offset == 0 {
                text = trimmed
            } else {
                text += trimmed
            }
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (.paragraph(text: cleaned), index)
    }

    private static func hardBreakSuffix(_ line: String) -> Bool {
        if line.hasSuffix("  ") {
            return true
        }
        if line.hasSuffix("\\") {
            return true
        }
        return false
    }
}

// MARK: - 行内解析（拆扩展以满足类型体量门槛）

extension PassVaultMarkdown {
    private static let asciiPunctuation = Set<Character>("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")

    private static func appendSegment(_ segment: PassVaultMarkdownSegment,
                                      to segments: inout [PassVaultMarkdownSegment]) {
        guard !segment.text.isEmpty else { return }
        if var last = segments.last,
           last.bold == segment.bold, last.italic == segment.italic, last.code == segment.code,
           last.strikethrough == segment.strikethrough, last.link == segment.link,
           last.isImage == segment.isImage {
            last.text += segment.text
            segments[segments.count - 1] = last
            return
        }
        segments.append(segment)
    }

    private static func parseInlineRun(_ chars: [Character], base: PassVaultMarkdownSegment,
                                       allowLinks: Bool) -> [PassVaultMarkdownSegment] {
        var segments: [PassVaultMarkdownSegment] = []
        var plain = ""
        var index = 0

        func flushPlain() {
            guard !plain.isEmpty else { return }
            var segment = base
            segment.text = plain
            appendSegment(segment, to: &segments)
            plain = ""
        }

        while index < chars.count {
            let character = chars[index]

            if character == "\\", index + 1 < chars.count {
                let next = chars[index + 1]
                if asciiPunctuation.contains(next) {
                    plain.append(next)
                    index += 2
                    continue
                }
                if next == "\n" {
                    plain.append("\n")
                    index += 2
                    continue
                }
                plain.append(character)
                index += 1
                continue
            }

            if character == "`" {
                if let parsed = parseCodeSpan(chars, at: index) {
                    flushPlain()
                    var segment = base
                    segment.text = parsed.text
                    segment.code = true
                    appendSegment(segment, to: &segments)
                    index = parsed.nextIndex
                    continue
                }
                plain.append(character)
                index += 1
                continue
            }

            if allowLinks, character == "!", index + 1 < chars.count, chars[index + 1] == "[" {
                if let parsed = parseLink(chars, bracketAt: index + 1) {
                    flushPlain()
                    appendLinkSegments(label: parsed.label, url: parsed.url, isImage: true,
                                       base: base, to: &segments)
                    index = parsed.nextIndex
                    continue
                }
                plain.append(character)
                index += 1
                continue
            }

            if allowLinks, character == "[" {
                if let parsed = parseLink(chars, bracketAt: index) {
                    flushPlain()
                    appendLinkSegments(label: parsed.label, url: parsed.url, isImage: false,
                                       base: base, to: &segments)
                    index = parsed.nextIndex
                    continue
                }
                plain.append(character)
                index += 1
                continue
            }

            if allowLinks, character == "<", let parsed = parseAutolink(chars, at: index) {
                flushPlain()
                var segment = base
                segment.text = parsed.text
                segment.link = parsed.url
                appendSegment(segment, to: &segments)
                index = parsed.nextIndex
                continue
            }

            if allowLinks, index == 0 || boundaryBefore(chars, index), let url = bareURL(chars, at: index) {
                flushPlain()
                var segment = base
                segment.text = url.text
                segment.link = url.text
                appendSegment(segment, to: &segments)
                index = url.nextIndex
                continue
            }

            if let parsed = parseEmphasis(chars, at: index, base: base) {
                flushPlain()
                segments.append(contentsOf: parsed.segments)
                index = parsed.nextIndex
                continue
            }
            if let parsed = parseStrikethrough(chars, at: index, base: base) {
                flushPlain()
                segments.append(contentsOf: parsed.segments)
                index = parsed.nextIndex
                continue
            }

            plain.append(character)
            index += 1
        }
        flushPlain()
        return segments
    }

    private static func appendLinkSegments(label: [Character], url: String, isImage: Bool,
                                           base: PassVaultMarkdownSegment,
                                           to segments: inout [PassVaultMarkdownSegment]) {
        var innerBase = base
        innerBase.link = url
        innerBase.isImage = isImage
        let inner = parseInlineRun(label, base: innerBase, allowLinks: false)
        if inner.isEmpty {
            var segment = base
            segment.text = url
            segment.link = url
            segment.isImage = isImage
            appendSegment(segment, to: &segments)
            return
        }
        for segment in inner {
            appendSegment(segment, to: &segments)
        }
    }

    private static func boundaryBefore(_ chars: [Character], _ index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = chars[index - 1]
        return previous == " " || previous == "\n" || previous == "\t"
            || "([{\"'‘“".contains(previous)
    }

    private static func parseCodeSpan(_ chars: [Character], at start: Int)
        -> (text: String, nextIndex: Int)? {
        var run = 0
        while start + run < chars.count, chars[start + run] == "`" {
            run += 1
        }
        var index = start + run
        while index < chars.count {
            if chars[index] == "`" {
                var closing = 0
                while index + closing < chars.count, chars[index + closing] == "`" {
                    closing += 1
                }
                if closing == run {
                    var content = String(chars[(start + run)..<index])
                    if content.hasPrefix(" "), content.hasSuffix(" "),
                       !content.trimmingCharacters(in: .whitespaces).isEmpty {
                        content = String(content.dropFirst().dropLast())
                    }
                    return (content.replacingOccurrences(of: "\n", with: " "), index + closing)
                }
                index += closing
            } else {
                index += 1
            }
        }
        return nil
    }

    private static func parseLink(_ chars: [Character], bracketAt start: Int)
        -> (label: [Character], url: String, nextIndex: Int)? {
        var depth = 0
        var index = start
        var labelEnd: Int?
        while index < chars.count {
            let character = chars[index]
            if character == "\\" {
                index += 2
                continue
            }
            if character == "[" {
                depth += 1
            } else if character == "]" {
                depth -= 1
                if depth == 0 {
                    labelEnd = index
                    break
                }
            }
            index += 1
        }
        guard let labelClose = labelEnd else { return nil }
        guard labelClose + 1 < chars.count, chars[labelClose + 1] == "(" else { return nil }
        var parenDepth = 0
        var cursor = labelClose + 1
        var end: Int?
        while cursor < chars.count {
            let character = chars[cursor]
            if character == "\\" {
                cursor += 2
                continue
            }
            if character == "(" {
                parenDepth += 1
            } else if character == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    end = cursor
                    break
                }
            }
            cursor += 1
        }
        guard let close = end else { return nil }
        let inside = String(chars[(labelClose + 2)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        var url = inside
        if url.hasPrefix("<"), url.contains(">") {
            url = String(url.dropFirst().prefix { $0 != ">" })
        } else if let space = url.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
            url = String(url[..<space])
        }
        url = url.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !url.isEmpty else { return nil }
        return (Array(chars[(start + 1)..<labelClose]), url, close + 1)
    }

    private static func parseAutolink(_ chars: [Character], at start: Int)
        -> (text: String, url: String, nextIndex: Int)? {
        guard let close = chars[start...].firstIndex(of: ">") else { return nil }
        let inside = String(chars[(start + 1)..<close])
        let lowered = inside.lowercased()
        guard lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
            || lowered.hasPrefix("mailto:") || inside.contains("@") && !inside.contains(" ") else {
            return nil
        }
        let url = lowered.hasPrefix("mailto:") || inside.contains("://") || lowered.hasPrefix("http")
            ? inside : "mailto:\(inside)"
        return (inside, url, close + 1)
    }

    private static func bareURL(_ chars: [Character], at start: Int)
        -> (text: String, nextIndex: Int)? {
        let rest = String(chars[start...]).lowercased()
        guard rest.hasPrefix("http://") || rest.hasPrefix("https://") else { return nil }
        var end = start
        while end < chars.count {
            let character = chars[end]
            if character == " " || character == "\t" || character == "\n" || character == "<" {
                break
            }
            end += 1
        }
        var text = String(chars[start..<end])
        let trailing = Set<Character>(".,:;!?，。、；：！？")
        while let last = text.last, trailing.contains(last) {
            text = String(text.dropLast())
            end -= 1
        }
        while let last = text.last, last == ")" || last == "]" || last == "}" {
            let opener: Character = last == ")" ? "(" : (last == "]" ? "[" : "{")
            let opens = text.filter { $0 == opener }.count
            let closes = text.filter { $0 == last }.count
            guard closes > opens else { break }
            text = String(text.dropLast())
            end -= 1
        }
        guard text.count > 10 else { return nil }
        return (text, end)
    }

    private static func findToken(_ chars: [Character], token: [Character], from start: Int) -> Int? {
        guard !token.isEmpty, start + token.count <= chars.count else { return nil }
        var index = start
        while index + token.count <= chars.count {
            if Array(chars[index..<(index + token.count)]) == token {
                return index
            }
            index += 1
        }
        return nil
    }

    private static func validEmphasisContent(_ chars: [Character], range: Range<Int>) -> Bool {
        guard !chars[range].isEmpty else { return false }
        let first = chars[range.lowerBound]
        let last = chars[range.upperBound - 1]
        return first != " " && first != "\t" && first != "\n"
            && last != " " && last != "\t" && last != "\n"
    }

    private static func parseEmphasis(_ chars: [Character], at start: Int,
                                      base: PassVaultMarkdownSegment)
        -> (segments: [PassVaultMarkdownSegment], nextIndex: Int)? {
        let character = chars[start]
        guard character == "*" || character == "_" else { return nil }

        var run = 0
        while start + run < chars.count, chars[start + run] == character {
            run += 1
        }
        // 下划线在词内部（如 main_router）不作强调定界符。
        if character == "_", start > 0 {
            let previous = chars[start - 1]
            if previous.isLetter || previous.isNumber || previous == "_" {
                return nil
            }
        }

        let attempts: [(tokenLength: Int, bold: Bool, italic: Bool)] = [
            (3, true, true), (2, true, false), (1, false, true)
        ]
        for attempt in attempts where run >= attempt.tokenLength {
            let token = Array(repeating: character, count: attempt.tokenLength)
            let contentStart = start + attempt.tokenLength
            guard let close = findToken(chars, token: token, from: contentStart) else { continue }
            let content = contentStart..<close
            guard validEmphasisContent(chars, range: content) else { continue }
            if character == "_" {
                let after = close + attempt.tokenLength
                if after < chars.count {
                    let next = chars[after]
                    if next.isLetter || next.isNumber || next == "_" {
                        continue
                    }
                }
            }
            var innerBase = base
            if attempt.bold {
                innerBase.bold = true
            }
            if attempt.italic {
                innerBase.italic = true
            }
            let segments = parseInlineRun(Array(chars[content]), base: innerBase, allowLinks: base.link == nil)
            return (segments, close + attempt.tokenLength)
        }
        return nil
    }

    private static func parseStrikethrough(_ chars: [Character], at start: Int,
                                           base: PassVaultMarkdownSegment)
        -> (segments: [PassVaultMarkdownSegment], nextIndex: Int)? {
        guard chars[start] == "~", start + 1 < chars.count, chars[start + 1] == "~" else { return nil }
        guard let close = findToken(chars, token: ["~", "~"], from: start + 2) else { return nil }
        let content = (start + 2)..<close
        guard validEmphasisContent(chars, range: content) else { return nil }
        var innerBase = base
        innerBase.strikethrough = true
        let segments = parseInlineRun(Array(chars[content]), base: innerBase, allowLinks: base.link == nil)
        return (segments, close + 2)
    }
}

private extension CharacterSet {
    static var whitespacesTrailingOnly: CharacterSet {
        CharacterSet(charactersIn: " \t")
    }
}
