import SwiftUI

/// Markdown 备注渲染：块级样式贴合 macOS 原生排版，文字可选中、链接点击外部打开。
/// 图片语法只显示替代文本，不加载远程图片。
struct PassVaultMarkdownView: View {
    private let blocks: [PassVaultMarkdownBlock]

    init(_ source: String) {
        blocks = PassVaultMarkdown.parseBlocks(source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                PassVaultMarkdownBlockView(block: block, tone: .primary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 单个 Markdown 块的渲染。引用块递归包含子块，故独立成具名 View（避免 some View 自引用）。
private struct PassVaultMarkdownBlockView: View {
    enum Tone {
        case primary, secondary
    }

    let block: PassVaultMarkdownBlock
    let tone: Tone

    @ViewBuilder
    var body: some View {
        switch block {
        case .heading(let level, let text):
            inlineView(text, size: headingSize(level), weight: level <= 3 ? .bold : .semibold)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .paragraph(let text):
            inlineView(text, size: 13, weight: .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .list(let ordered, let start, let items):
            listView(ordered: ordered, start: start, items: items)
        case .blockquote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(inner.enumerated()), id: \.offset) { _, innerBlock in
                        PassVaultMarkdownBlockView(block: innerBlock, tone: .secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .codeBlock(_, let code):
            Text(code)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 8))
        case .thematicBreak:
            Divider()
        case .table(let headers, let alignments, let rows):
            tableView(headers: headers, alignments: alignments, rows: rows)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: 19
        case 2: 16
        case 3: 14
        default: 13
        }
    }

    private var markerColor: Color {
        tone == .secondary ? .secondary : .primary
    }

    private func listView(ordered: Bool, start: Int,
                          items: [PassVaultMarkdownListItem]) -> some View {
        var numbers: [Int?] = []
        var nextNumber = start
        for item in items {
            if ordered && item.level == 0 {
                numbers.append(nextNumber)
                nextNumber += 1
            } else {
                numbers.append(nil)
            }
        }
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let checked = item.checked {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 11))
                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                            .frame(width: 16, alignment: .leading)
                    } else if ordered, let number = numbers[index] {
                        Text("\(number).")
                            .font(.system(size: 13))
                            .foregroundStyle(markerColor)
                            .frame(width: 24, alignment: .trailing)
                    } else if ordered {
                        Text("•")
                            .font(.system(size: 13))
                            .foregroundStyle(markerColor)
                            .frame(width: 24, alignment: .center)
                    } else {
                        Text(item.level > 0 ? "–" : "•")
                            .font(.system(size: 13))
                            .foregroundStyle(markerColor)
                            .frame(width: 16, alignment: .center)
                    }
                    inlineView(item.text, size: 13, weight: .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.level) * 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func tableView(headers: [String], alignments: [PassVaultMarkdownTableAlignment],
                           rows: [[String]]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                    tableCell(header, size: 12, weight: .semibold, alignment: alignments[index],
                              header: true)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(headers.indices), id: \.self) { index in
                        tableCell(row[index], size: 12, weight: .regular, alignment: alignments[index],
                                  header: false)
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func tableCell(_ text: String, size: CGFloat, weight: Font.Weight,
                           alignment: PassVaultMarkdownTableAlignment, header: Bool) -> some View {
        inlineView(text, size: size, weight: weight)
            .frame(maxWidth: .infinity, alignment: horizontalAlignment(alignment))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(header ? Color.primary.opacity(0.05) : Color.clear)
            .overlay(
                Rectangle()
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
    }

    private func horizontalAlignment(_ alignment: PassVaultMarkdownTableAlignment) -> Alignment {
        switch alignment {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }

    /// 行内片段拼 AttributedString：行内代码走等宽 + 浅底，链接走系统链接色。
    private func inlineView(_ source: String, size: CGFloat, weight: Font.Weight) -> some View {
        let segments = PassVaultMarkdown.parseInline(source)
        var attributed = AttributedString()
        for segment in segments {
            attributed += attributedSegment(segment, size: size, weight: weight)
        }
        if segments.allSatisfy({ $0.text.isEmpty }) {
            attributed = AttributedString(" ")
        }
        return Text(attributed)
            .lineSpacing(3)
            .textSelection(.enabled)
    }

    private func attributedSegment(_ segment: PassVaultMarkdownSegment, size: CGFloat,
                                   weight: Font.Weight) -> AttributedString {
        var result = AttributedString(segment.text)
        if segment.code {
            result.font = .system(size: max(size - 1, 10), weight: segment.bold ? .bold : weight, design: .monospaced)
            result.foregroundColor = Color(red: 0.78, green: 0.16, blue: 0.30)
            result.backgroundColor = Color.primary.opacity(0.07)
        } else {
            var font = Font.system(size: size, weight: segment.bold ? .bold : weight)
            if segment.italic {
                font = font.italic()
            }
            result.font = font
            if tone == .secondary {
                result.foregroundColor = .secondary
            }
        }
        if segment.italic {
            result.inlinePresentationIntent = .emphasized
        }
        if segment.strikethrough {
            result.strikethroughStyle = .single
        }
        if segment.isImage {
            result.foregroundColor = .secondary
        }
        if let link = segment.link, let url = usableURL(link) {
            result.link = url
            if !segment.code {
                result.foregroundColor = Color(nsColor: .linkColor)
            }
        }
        return result
    }

    private func usableURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil {
            return url
        }
        // 非 ASCII 路径先做百分号编码再试；其余情况（相对链接等）不作可点链接。
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~:/?#[]@!$&'()*+,;=%")
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: encoded), url.scheme != nil else {
            return nil
        }
        return url
    }
}
