import AppKit

public extension NSAttributedString.Key {
    static let kanbanInlineCode = NSAttributedString.Key("com.agentdouble.termia.kanban.inlineCode")
    static let kanbanCodeBlock = NSAttributedString.Key("com.agentdouble.termia.kanban.codeBlock")
    static let kanbanBlockquote = NSAttributedString.Key("com.agentdouble.termia.kanban.blockquote")
    static let kanbanRule = NSAttributedString.Key("com.agentdouble.termia.kanban.rule")
}

public typealias MarkdownRenderer = KanbanMarkdownRenderer
public typealias MarkdownTextView = KanbanMarkdownTextView

/// Converts Markdown text into a themed `NSAttributedString` for native AppKit display.
public enum KanbanMarkdownRenderer {
    public struct Style {
        public var baseFontSize: CGFloat
        public var treatFirstLineAsTitle: Bool
        public var textColor: NSColor
        public var allowFileLinks: Bool

        public init(
            baseFontSize: CGFloat = 13.5,
            treatFirstLineAsTitle: Bool = true,
            textColor: NSColor = WorkspaceTheme.text,
            allowFileLinks: Bool = false
        ) {
            self.baseFontSize = baseFontSize
            self.treatFirstLineAsTitle = treatFirstLineAsTitle
            self.textColor = textColor
            self.allowFileLinks = allowFileLinks
        }
    }

    private static let internalGoalCommentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<!--\s*GOAL_(?:COMPLETE|CANCELLED)\b[\s\S]*?(?:-->|$)"#,
        options: [.caseInsensitive]
    )

    /// Removes internal Goal control HTML comments (such as `<!-- GOAL_COMPLETE -->` and `<!-- GOAL_CANCELLED -->`)
    /// outside fenced code blocks so they are never displayed to the user.
    public static func strippingInternalGoalComments(from raw: String) -> String {
        guard raw.contains("<!--"), raw.range(of: "GOAL_", options: .caseInsensitive) != nil else { return raw }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var segments: [(isCode: Bool, text: String)] = []
        var buffer: [String] = []
        var activeFence: String? = nil

        func flush(isCode: Bool) {
            guard !buffer.isEmpty else { return }
            segments.append((isCode: isCode, text: buffer.joined(separator: "\n")))
            buffer.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                buffer.append(line)
                if isClosingFence(trimmed, matching: fence) {
                    flush(isCode: true)
                    activeFence = nil
                }
            } else if let fence = fenceDelimiter(for: trimmed) {
                flush(isCode: false)
                activeFence = fence
                buffer.append(line)
            } else {
                buffer.append(line)
            }
        }
        flush(isCode: activeFence != nil)

        guard let regex = internalGoalCommentRegex else { return normalized }
        let cleanedSegments = segments.map { segment -> String in
            guard !segment.isCode, segment.text.contains("<!--") else { return segment.text }
            let range = NSRange(location: 0, length: (segment.text as NSString).length)
            let stripped = regex.stringByReplacingMatches(in: segment.text, options: [], range: range, withTemplate: "")
            let cleanedLines = stripped
                .components(separatedBy: "\n")
                .map { $0.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression) }
            let rejoined = cleanedLines.joined(separator: "\n")
            return rejoined.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        }
        return cleanedSegments.joined(separator: "\n")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func render(_ raw: String, style: Style = Style()) -> NSAttributedString {
        let normalized = strippingInternalGoalComments(from: raw)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return NSAttributedString() }

        let lines = normalized.components(separatedBy: "\n")
        let result = NSMutableAttributedString()
        var index = 0

        func appendNewlineIfNeeded() {
            guard result.length > 0, !result.string.hasSuffix("\n") else { return }
            result.append(NSAttributedString(string: "\n", attributes: [
                .font: WorkspaceTheme.ui(style.baseFontSize),
                .foregroundColor: style.textColor,
            ]))
        }

        // Render the first line as a prominent title when it is not already an explicit Markdown heading or fence.
        if style.treatFirstLineAsTitle, let firstLine = lines.first {
            let trimmedFirst = firstLine.trimmingCharacters(in: .whitespaces)
            if !trimmedFirst.isEmpty,
               parseHeading(trimmedFirst) == nil,
               !isFenceLine(trimmedFirst),
               !isHorizontalRule(trimmedFirst),
               parseListItem(firstLine) == nil,
               !trimmedFirst.hasPrefix(">") {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 3
                paragraph.paragraphSpacing = lines.count > 1 ? 10 : 0
                let titleText = parseInline(
                    trimmedFirst,
                    fontSize: style.baseFontSize + 3.5,
                    weight: .semibold,
                    italic: false,
                    color: style.textColor,
                    paragraphStyle: paragraph,
                    allowFileLinks: style.allowFileLinks
                )
                result.append(titleText)
                index = 1
                while index < lines.count && lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    index += 1
                }
            }
        }

        var previousListDepth: Int? = nil

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                previousListDepth = nil
                index += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~, 3+ chars) with syntax highlighting
            if let fence = fenceDelimiter(for: trimmed) {
                previousListDepth = nil
                let languageHint = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                index += 1
                var codeLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if isClosingFence(candidate, matching: fence) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                appendNewlineIfNeeded()
                let codeFont = WorkspaceTheme.mono(max(11, style.baseFontSize - 1.5))
                let normalizedCodeLines = codeLines.isEmpty ? [" "] : codeLines.map { $0.isEmpty ? " " : $0 }
                let joinedCode = normalizedCodeLines.joined(separator: "\n")
                let defaultParagraph = NSMutableParagraphStyle()
                defaultParagraph.firstLineHeadIndent = 14
                defaultParagraph.headIndent = 14
                defaultParagraph.tailIndent = -14
                defaultParagraph.lineSpacing = 2.5

                let highlighted = NSMutableAttributedString(attributedString: MarkdownSyntaxHighlighter.highlight(
                    joinedCode,
                    language: languageHint,
                    font: codeFont,
                    baseColor: style.textColor,
                    paragraphStyle: defaultParagraph,
                    extraAttributes: [.kanbanCodeBlock: true]
                ))

                let nsJoined = joinedCode as NSString
                var lineOffset = 0
                for (offset, codeLine) in normalizedCodeLines.enumerated() {
                    let lineLen = (codeLine as NSString).length
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.firstLineHeadIndent = 14
                    paragraph.headIndent = 14
                    paragraph.tailIndent = -14
                    paragraph.lineSpacing = 2.5
                    paragraph.paragraphSpacingBefore = offset == 0 ? 10 : 0
                    paragraph.paragraphSpacing = offset == normalizedCodeLines.count - 1 ? 12 : 0
                    let spanLength = min(lineLen + (offset < normalizedCodeLines.count - 1 ? 1 : 0), max(0, nsJoined.length - lineOffset))
                    if spanLength > 0 {
                        highlighted.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: lineOffset, length: spanLength))
                    }
                    lineOffset += lineLen + 1
                }

                result.append(highlighted)
                continue
            }

            // 2. Horizontal rule
            if isHorizontalRule(trimmed) {
                previousListDepth = nil
                appendNewlineIfNeeded()
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacingBefore = 6
                paragraph.paragraphSpacing = 8
                result.append(NSAttributedString(string: " ", attributes: [
                    .font: WorkspaceTheme.ui(6),
                    .foregroundColor: NSColor.clear,
                    .paragraphStyle: paragraph,
                    .kanbanRule: true,
                ]))
                index += 1
                continue
            }

            // 3. ATX Heading (# ... ######)
            if let heading = parseHeading(trimmed) {
                previousListDepth = nil
                appendNewlineIfNeeded()
                let headingSize: CGFloat
                let headingColor: NSColor
                let spaceBefore: CGFloat
                let spaceAfter: CGFloat
                switch heading.level {
                case 1:
                    headingSize = style.baseFontSize + 3.5
                    headingColor = style.textColor
                    spaceBefore = result.length > 0 ? 10 : 0
                    spaceAfter = 6
                case 2:
                    headingSize = style.baseFontSize + 1.5
                    headingColor = style.textColor
                    spaceBefore = result.length > 0 ? 10 : 0
                    spaceAfter = 5
                case 3:
                    headingSize = style.baseFontSize + 0.5
                    headingColor = style.textColor
                    spaceBefore = result.length > 0 ? 8 : 0
                    spaceAfter = 4
                default:
                    headingSize = style.baseFontSize - 0.5
                    headingColor = WorkspaceTheme.muted
                    spaceBefore = result.length > 0 ? 6 : 0
                    spaceAfter = 3
                }
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 2.5
                paragraph.paragraphSpacingBefore = spaceBefore
                paragraph.paragraphSpacing = spaceAfter
                result.append(parseInline(
                    heading.text,
                    fontSize: headingSize,
                    weight: .semibold,
                    italic: false,
                    color: headingColor,
                    paragraphStyle: paragraph,
                    allowFileLinks: style.allowFileLinks
                ))
                index += 1
                continue
            }

            // 4. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                previousListDepth = nil
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    var stripped = String(candidate.dropFirst())
                    if stripped.hasPrefix(" ") { stripped.removeFirst() }
                    quoteLines.append(stripped)
                    index += 1
                }
                appendNewlineIfNeeded()
                let quoteStart = result.length
                for (offset, quoteLine) in quoteLines.enumerated() {
                    if offset > 0 {
                        result.append(NSAttributedString(string: "\n", attributes: [
                            .font: WorkspaceTheme.ui(style.baseFontSize),
                            .kanbanBlockquote: true,
                        ]))
                    }
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.firstLineHeadIndent = 14
                    paragraph.headIndent = 14
                    paragraph.lineSpacing = 3
                    paragraph.paragraphSpacingBefore = offset == 0 ? 4 : 0
                    paragraph.paragraphSpacing = offset == quoteLines.count - 1 ? 8 : 2
                    let lineAttributed = parseInline(
                        quoteLine.isEmpty ? " " : quoteLine,
                        fontSize: style.baseFontSize,
                        weight: .regular,
                        italic: false,
                        color: WorkspaceTheme.muted,
                        paragraphStyle: paragraph,
                        allowFileLinks: style.allowFileLinks
                    )
                    result.append(lineAttributed)
                }
                if result.length > quoteStart {
                    result.addAttribute(.kanbanBlockquote, value: true, range: NSRange(location: quoteStart, length: result.length - quoteStart))
                }
                continue
            }

            // 5. Ordered / Unordered / Task list items (including nested lists)
            if let item = parseListItem(line) {
                appendNewlineIfNeeded()
                let baseIndent: CGFloat = 4
                let levelStep: CGFloat = 18
                let firstIndent = baseIndent + CGFloat(item.depth) * levelStep
                let markerGap: CGFloat
                switch item.kind {
                case .ordered(let number):
                    markerGap = number.count >= 2 ? 26 : 20
                case .unordered, .task:
                    markerGap = 16
                }
                let hangingIndent = firstIndent + markerGap

                let paragraph = NSMutableParagraphStyle()
                paragraph.firstLineHeadIndent = firstIndent
                paragraph.headIndent = hangingIndent
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: hangingIndent)]
                paragraph.lineSpacing = 3.5
                if item.depth == 0, let prev = previousListDepth, prev > 0 {
                    paragraph.paragraphSpacingBefore = 6
                } else if item.depth == 0, previousListDepth == nil, result.length > 0 {
                    paragraph.paragraphSpacingBefore = 2
                }
                let nextIsBlank = (index + 1 < lines.count) && lines[index + 1].trimmingCharacters(in: .whitespaces).isEmpty
                paragraph.paragraphSpacing = nextIsBlank ? 8 : 4.5

                let markerString: String
                let markerColor: NSColor
                let markerWeight: NSFont.Weight
                switch item.kind {
                case .ordered(let number):
                    markerString = "\(number).\t"
                    markerColor = WorkspaceTheme.accent
                    markerWeight = .semibold
                case .unordered:
                    let glyphs = ["•", "◦", "▪"]
                    markerString = "\(glyphs[min(item.depth, glyphs.count - 1)])\t"
                    markerColor = item.depth == 0 ? WorkspaceTheme.accent : WorkspaceTheme.muted
                    markerWeight = .semibold
                case .task(let checked):
                    markerString = checked ? "☑\t" : "☐\t"
                    markerColor = checked ? WorkspaceTheme.accent : WorkspaceTheme.muted
                    markerWeight = .medium
                }

                result.append(NSAttributedString(string: markerString, attributes: [
                    .font: WorkspaceTheme.ui(style.baseFontSize, weight: markerWeight),
                    .foregroundColor: markerColor,
                    .paragraphStyle: paragraph,
                ]))
                result.append(parseInline(
                    item.body,
                    fontSize: style.baseFontSize,
                    weight: .regular,
                    italic: false,
                    color: style.textColor,
                    paragraphStyle: paragraph,
                    allowFileLinks: style.allowFileLinks
                ))
                previousListDepth = item.depth
                index += 1
                continue
            }

            // 6. GFM Markdown table rendered via native NSTextTable / NSTextTableBlock
            if let tableBlock = parseMarkdownTable(lines: lines, startingAt: index) {
                previousListDepth = nil
                appendNewlineIfNeeded()
                result.append(renderMarkdownTable(tableBlock, style: style))
                index = tableBlock.nextIndex
                continue
            }

            // Fallback: isolated pipe line
            if isTableLine(trimmed) {
                previousListDepth = nil
                appendNewlineIfNeeded()
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 2
                paragraph.paragraphSpacing = 2
                result.append(NSAttributedString(string: trimmed, attributes: [
                    .font: WorkspaceTheme.mono(max(11, style.baseFontSize - 1.5)),
                    .foregroundColor: isTableDivider(trimmed) ? WorkspaceTheme.muted : style.textColor,
                    .paragraphStyle: paragraph,
                ]))
                index += 1
                continue
            }

            // 7. Regular paragraph line
            previousListDepth = nil
            appendNewlineIfNeeded()
            let nextLineExists = index + 1 < lines.count
            let nextLineBlank = nextLineExists && lines[index + 1].trimmingCharacters(in: .whitespaces).isEmpty
            let nextIsListOrHeading = nextLineExists && !nextLineBlank && (
                parseListItem(lines[index + 1]) != nil ||
                parseHeading(lines[index + 1].trimmingCharacters(in: .whitespaces)) != nil ||
                isFenceLine(lines[index + 1].trimmingCharacters(in: .whitespaces))
            )
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3.5
            paragraph.paragraphSpacing = (nextLineBlank || nextIsListOrHeading) ? 8 : 3.5
            result.append(parseInline(
                trimmed,
                fontSize: style.baseFontSize,
                weight: .regular,
                italic: false,
                color: style.textColor,
                paragraphStyle: paragraph,
                allowFileLinks: style.allowFileLinks
            ))
            index += 1
        }

        return result
    }

    public static func measuredHeight(for attributed: NSAttributedString, width: CGFloat, inset: NSSize = NSSize(width: 14, height: 12)) -> CGFloat {
        guard attributed.length > 0 else { return 0 }
        let usableWidth = max(120, width - inset.width * 2)
        let storage = NSTextStorage(attributedString: attributed)
        let container = NSTextContainer(containerSize: NSSize(width: usableWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return ceil(used.height) + inset.height * 2
    }

    // MARK: - Block helpers

    private static func fenceDelimiter(for trimmed: String) -> String? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        // CommonMark: backtick info strings cannot contain backticks.
        if first == "`", trimmed.dropFirst(count).contains("`") { return nil }
        return String(repeating: first, count: count)
    }

    private static func isClosingFence(_ candidate: String, matching opening: String) -> Bool {
        guard let marker = opening.first, candidate.first == marker else { return false }
        var count = 0
        for ch in candidate {
            if ch == marker { count += 1 } else { break }
        }
        guard count >= opening.count else { return false }
        return candidate.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isFenceLine(_ trimmed: String) -> Bool {
        fenceDelimiter(for: trimmed) != nil
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var hashes = 0
        var cursor = trimmed.startIndex
        while cursor < trimmed.endIndex, trimmed[cursor] == "#", hashes < 6 {
            hashes += 1
            cursor = trimmed.index(after: cursor)
        }
        guard hashes > 0, cursor < trimmed.endIndex, trimmed[cursor] == " " else { return nil }
        var body = String(trimmed[trimmed.index(after: cursor)...]).trimmingCharacters(in: .whitespaces)
        while body.hasSuffix("#") {
            let without = body.dropLast()
            if without.isEmpty || without.last == " " {
                body = String(without).trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        guard !body.isEmpty else { return nil }
        return (hashes, body)
    }

    private enum ListKind {
        case unordered
        case ordered(String)
        case task(checked: Bool)
    }

    private struct ListItem {
        let depth: Int
        let kind: ListKind
        let body: String
    }

    private static func parseListItem(_ rawLine: String) -> ListItem? {
        var spaces = 0
        var cursor = rawLine.startIndex
        while cursor < rawLine.endIndex {
            let ch = rawLine[cursor]
            if ch == " " {
                spaces += 1
            } else if ch == "\t" {
                spaces += 2
            } else {
                break
            }
            cursor = rawLine.index(after: cursor)
        }
        guard cursor < rawLine.endIndex else { return nil }
        let rest = rawLine[cursor...]
        let depth = min(spaces / 2, 4)

        // Task list: - [ ] or - [x]
        if let first = rest.first, first == "-" || first == "*" || first == "+" {
            let afterBullet = rest.dropFirst()
            if afterBullet.hasPrefix(" [ ] ") {
                return ListItem(depth: depth, kind: .task(checked: false), body: String(afterBullet.dropFirst(5)))
            }
            if afterBullet.hasPrefix(" [x] ") || afterBullet.hasPrefix(" [X] ") {
                return ListItem(depth: depth, kind: .task(checked: true), body: String(afterBullet.dropFirst(5)))
            }
            if afterBullet.hasPrefix(" ") {
                let body = String(afterBullet.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !body.isEmpty {
                    return ListItem(depth: depth, kind: .unordered, body: body)
                }
            }
        }
        if rest.hasPrefix("• ") {
            let body = String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty {
                return ListItem(depth: depth, kind: .unordered, body: body)
            }
        }

        // Ordered list: 1. or 1)
        var digitEnd = rest.startIndex
        while digitEnd < rest.endIndex, rest[digitEnd].isNumber {
            digitEnd = rest.index(after: digitEnd)
        }
        if digitEnd > rest.startIndex, digitEnd < rest.endIndex {
            let number = String(rest[rest.startIndex..<digitEnd])
            let punct = rest[digitEnd]
            let afterPunct = rest.index(after: digitEnd)
            if (punct == "." || punct == ")"), afterPunct < rest.endIndex, rest[afterPunct] == " " {
                let body = String(rest[rest.index(after: afterPunct)...]).trimmingCharacters(in: .whitespaces)
                if !body.isEmpty {
                    return ListItem(depth: depth, kind: .ordered(number), body: body)
                }
            }
        }
        return nil
    }

    private struct MarkdownTable {
        let headers: [String]
        let alignments: [NSTextAlignment]
        let rows: [[String]]
        let nextIndex: Int
    }

    private static func isTableLine(_ trimmed: String) -> Bool {
        trimmed.contains("|") && splitTableRow(trimmed).count >= 2
    }

    private static func isTableDivider(_ trimmed: String) -> Bool {
        guard trimmed.contains("-") && trimmed.contains("|") else { return false }
        let cells = splitTableRow(trimmed)
        guard cells.count >= 2 else { return false }
        return cells.allSatisfy { cell in
            let compact = cell.trimmingCharacters(in: .whitespaces)
            guard !compact.isEmpty else { return false }
            let stripped = compact.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return stripped.count >= 1 && stripped.allSatisfy { $0 == "-" }
        }
    }

    private static func splitTableRow(_ trimmed: String) -> [String] {
        let chars = Array(trimmed)
        var start = 0
        var end = chars.count
        if start < end && chars[start] == "|" {
            start += 1
        }
        // Only strip a trailing `|` when it is not escaped by an odd number of preceding backslashes.
        if end > start && chars[end - 1] == "|" {
            var backslashes = 0
            var probe = end - 2
            while probe >= start && chars[probe] == "\\" {
                backslashes += 1
                probe -= 1
            }
            if backslashes % 2 == 0 {
                end -= 1
            }
        }
        var cells: [String] = []
        var current = ""
        var inCodeSpan = false
        var codeTickCount = 0
        var i = start
        while i < end {
            let ch = chars[i]
            if ch == "`" {
                var run = 0
                while i + run < end && chars[i + run] == "`" { run += 1 }
                let ticks = String(repeating: "`", count: run)
                current.append(ticks)
                if !inCodeSpan {
                    inCodeSpan = true
                    codeTickCount = run
                } else if run == codeTickCount {
                    inCodeSpan = false
                    codeTickCount = 0
                }
                i += run
                continue
            }
            if ch == "\\" && i + 1 < end && chars[i + 1] == "|" {
                current.append("|")
                i += 2
                continue
            }
            if ch == "|" && !inCodeSpan {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseMarkdownTable(lines: [String], startingAt startIndex: Int) -> MarkdownTable? {
        guard startIndex + 1 < lines.count else { return nil }
        let headerLine = lines[startIndex].trimmingCharacters(in: .whitespaces)
        let dividerLine = lines[startIndex + 1].trimmingCharacters(in: .whitespaces)
        guard isTableLine(headerLine), isTableDivider(dividerLine) else { return nil }

        let headers = splitTableRow(headerLine)
        let dividerCells = splitTableRow(dividerLine)
        guard headers.count >= 2, headers.count == dividerCells.count else { return nil }

        let alignments: [NSTextAlignment] = dividerCells.map { raw in
            let cell = raw.trimmingCharacters(in: .whitespaces)
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":")
            if left && right { return .center }
            if right { return .right }
            return .left
        }

        var rows: [[String]] = []
        var cursor = startIndex + 2
        while cursor < lines.count {
            let trimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || !isTableLine(trimmed) || isTableDivider(trimmed) {
                break
            }
            var cells = splitTableRow(trimmed)
            if cells.count < headers.count {
                cells.append(contentsOf: Array(repeating: "", count: headers.count - cells.count))
            } else if cells.count > headers.count {
                cells = Array(cells.prefix(headers.count))
            }
            rows.append(cells)
            cursor += 1
        }

        return MarkdownTable(headers: headers, alignments: alignments, rows: rows, nextIndex: cursor)
    }

    private static func renderMarkdownTable(_ tableData: MarkdownTable, style: Style) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let columnCount = tableData.headers.count
        let table = NSTextTable()
        table.numberOfColumns = columnCount
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        table.setContentWidth(100, type: .percentageValueType)

        let cellFontSize = max(11.5, style.baseFontSize - 1.0)
        let allRows: [(cells: [String], isHeader: Bool)] = [(tableData.headers, true)] + tableData.rows.map { ($0, false) }

        for (rowIndex, rowEntry) in allRows.enumerated() {
            for colIndex in 0..<columnCount {
                let block = NSTextTableBlock(
                    table: table,
                    startingRow: rowIndex,
                    rowSpan: 1,
                    startingColumn: colIndex,
                    columnSpan: 1
                )
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setBorderColor(WorkspaceTheme.border)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)
                if rowEntry.isHeader {
                    block.backgroundColor = WorkspaceTheme.sidebar
                } else if rowIndex % 2 == 0 {
                    block.backgroundColor = WorkspaceTheme.sidebar.withAlphaComponent(0.35)
                }

                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [block]
                paragraph.alignment = tableData.alignments.indices.contains(colIndex) ? tableData.alignments[colIndex] : .left
                paragraph.lineSpacing = 2

                let rawCell = rowEntry.cells[colIndex]
                if rawCell.isEmpty {
                    output.append(NSAttributedString(string: " ", attributes: [
                        .font: WorkspaceTheme.ui(cellFontSize, weight: rowEntry.isHeader ? .semibold : .regular),
                        .foregroundColor: style.textColor,
                        .paragraphStyle: paragraph,
                    ]))
                } else {
                    output.append(parseInline(
                        rawCell,
                        fontSize: cellFontSize,
                        weight: rowEntry.isHeader ? .semibold : .regular,
                        italic: false,
                        color: style.textColor,
                        paragraphStyle: paragraph,
                        allowFileLinks: style.allowFileLinks
                    ))
                }
                output.append(NSAttributedString(string: "\n", attributes: [
                    .font: WorkspaceTheme.ui(cellFontSize),
                    .paragraphStyle: paragraph,
                ]))
            }
        }
        return output
    }

    // MARK: - Inline parser

    private static func resolvedFont(size: CGFloat, weight: NSFont.Weight, italic: Bool) -> NSFont {
        let base = WorkspaceTheme.ui(size, weight: weight)
        guard italic else { return base }
        return NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
    }

    public static func resolveLinkURL(_ raw: String, allowFileLinks: Bool) -> URL? {
        if let web = TerminalLinks.webURL(raw) {
            return web
        }
        guard allowFileLinks else { return nil }
        if let target = TerminalLinks.target(raw) {
            return target
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else {
            return nil
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else { return nil }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private static func parseInline(
        _ text: String,
        fontSize: CGFloat,
        weight: NSFont.Weight,
        italic: Bool,
        color: NSColor,
        paragraphStyle: NSParagraphStyle,
        strikethrough: Bool = false,
        linkURL: URL? = nil,
        allowFileLinks: Bool = false
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let chars = Array(text)
        let count = chars.count
        var i = 0
        var plainBuffer = ""

        func makeAttributes(overrideColor: NSColor? = nil) -> [NSAttributedString.Key: Any] {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: resolvedFont(size: fontSize, weight: weight, italic: italic),
                .foregroundColor: overrideColor ?? color,
                .paragraphStyle: paragraphStyle,
            ]
            if strikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let linkURL {
                attrs[.link] = linkURL
                attrs[.foregroundColor] = WorkspaceTheme.accent
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            return attrs
        }

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            output.append(NSAttributedString(string: plainBuffer, attributes: makeAttributes()))
            plainBuffer.removeAll(keepingCapacity: true)
        }

        func isWordChar(_ ch: Character) -> Bool {
            ch.isLetter || ch.isNumber
        }

        func matches(_ token: [Character], at pos: Int) -> Bool {
            guard pos + token.count <= count else { return false }
            for offset in 0..<token.count where chars[pos + offset] != token[offset] {
                return false
            }
            return true
        }

        func findClosing(_ token: [Character], from start: Int, requireBoundaryAfter: Bool) -> Int? {
            var j = start
            while j + token.count <= count {
                if chars[j] == "\\" && j + 1 < count {
                    j += 2
                    continue
                }
                if chars[j] == "`" {
                    // Skip inline code spans when searching for emphasis delimiters.
                    var tickCount = 0
                    while j + tickCount < count && chars[j + tickCount] == "`" { tickCount += 1 }
                    if let close = findBackticks(tickCount, from: j + tickCount) {
                        j = close + tickCount
                        continue
                    }
                }
                if matches(token, at: j) {
                    let prevNonSpace = j > start && !chars[j - 1].isWhitespace
                    let afterOK = !requireBoundaryAfter || (j + token.count == count) || !isWordChar(chars[j + token.count])
                    if prevNonSpace && afterOK {
                        return j
                    }
                }
                j += 1
            }
            return nil
        }

        func findBackticks(_ runLength: Int, from start: Int) -> Int? {
            var j = start
            while j < count {
                if chars[j] == "`" {
                    var found = 0
                    while j + found < count && chars[j + found] == "`" { found += 1 }
                    if found == runLength { return j }
                    j += found
                    continue
                }
                j += 1
            }
            return nil
        }

        while i < count {
            let ch = chars[i]

            // Backslash escape for punctuation
            if ch == "\\" && i + 1 < count {
                let next = chars[i + 1]
                if "\\`*_{}[]()#+-.!~".contains(next) {
                    plainBuffer.append(next)
                    i += 2
                    continue
                }
            }

            // Inline code: `...` or ``...``
            if ch == "`" {
                var ticks = 0
                while i + ticks < count && chars[i + ticks] == "`" { ticks += 1 }
                if let close = findBackticks(ticks, from: i + ticks), close > i + ticks {
                    flushPlain()
                    var codeText = String(chars[(i + ticks)..<close])
                    if codeText.count >= 2 && codeText.hasPrefix(" ") && codeText.hasSuffix(" ") && !codeText.trimmingCharacters(in: .whitespaces).isEmpty {
                        codeText = String(codeText.dropFirst().dropLast())
                    }
                    let codeWeight: NSFont.Weight = weight == .regular ? .regular : .medium
                    var codeAttrs: [NSAttributedString.Key: Any] = [
                        .font: WorkspaceTheme.mono(max(11, fontSize - 1.5), weight: codeWeight),
                        .foregroundColor: WorkspaceTheme.accent,
                        .paragraphStyle: paragraphStyle,
                        .kanbanInlineCode: true,
                    ]
                    if strikethrough {
                        codeAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    }
                    if let linkURL {
                        codeAttrs[.link] = linkURL
                        codeAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    }
                    output.append(NSAttributedString(string: codeText, attributes: codeAttrs))
                    i = close + ticks
                    continue
                }
            }

            // Markdown link: [label](url)
            if ch == "[", linkURL == nil {
                if let parsed = parseMarkdownLink(chars, from: i) {
                    flushPlain()
                    let validURL = resolveLinkURL(parsed.url, allowFileLinks: allowFileLinks)
                    output.append(parseInline(
                        parsed.label,
                        fontSize: fontSize,
                        weight: weight,
                        italic: italic,
                        color: validURL != nil ? WorkspaceTheme.accent : color,
                        paragraphStyle: paragraphStyle,
                        strikethrough: strikethrough,
                        linkURL: validURL,
                        allowFileLinks: allowFileLinks
                    ))
                    i = parsed.nextIndex
                    continue
                }
            }

            // Autolink: https://..., http://..., or file://... (when allowed)
            let isBareWeb = matches(Array("https://"), at: i) || matches(Array("http://"), at: i)
            let isBareFile = allowFileLinks && matches(Array("file://"), at: i)
            if linkURL == nil && (isBareWeb || isBareFile) {
                let beforeOK = i == 0 || !isWordChar(chars[i - 1])
                if beforeOK {
                    let end = scanBareURL(chars, from: i)
                    let rawURL = String(chars[i..<end])
                    if let validURL = resolveLinkURL(rawURL, allowFileLinks: allowFileLinks) {
                        flushPlain()
                        var linkAttrs = makeAttributes(overrideColor: WorkspaceTheme.accent)
                        linkAttrs[.link] = validURL
                        linkAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                        output.append(NSAttributedString(string: rawURL, attributes: linkAttrs))
                        i = end
                        continue
                    }
                }
            }

            // Bold + Italic: ***...***
            if matches(["*", "*", "*"], at: i), i + 3 < count, !chars[i + 3].isWhitespace,
               let close = findClosing(["*", "*", "*"], from: i + 3, requireBoundaryAfter: false) {
                flushPlain()
                let inner = String(chars[(i + 3)..<close])
                output.append(parseInline(
                    inner,
                    fontSize: fontSize,
                    weight: .semibold,
                    italic: true,
                    color: color,
                    paragraphStyle: paragraphStyle,
                    strikethrough: strikethrough,
                    linkURL: linkURL,
                    allowFileLinks: allowFileLinks
                ))
                i = close + 3
                continue
            }

            // Bold: **...**
            if matches(["*", "*"], at: i), i + 2 < count, !chars[i + 2].isWhitespace,
               let close = findClosing(["*", "*"], from: i + 2, requireBoundaryAfter: false) {
                flushPlain()
                let inner = String(chars[(i + 2)..<close])
                output.append(parseInline(
                    inner,
                    fontSize: fontSize,
                    weight: .semibold,
                    italic: italic,
                    color: color,
                    paragraphStyle: paragraphStyle,
                    strikethrough: strikethrough,
                    linkURL: linkURL,
                    allowFileLinks: allowFileLinks
                ))
                i = close + 2
                continue
            }

            // Bold: __...__ (word-boundary guarded to protect identifiers)
            if matches(["_", "_"], at: i), (i == 0 || !isWordChar(chars[i - 1])), i + 2 < count, !chars[i + 2].isWhitespace,
               let close = findClosing(["_", "_"], from: i + 2, requireBoundaryAfter: true) {
                flushPlain()
                let inner = String(chars[(i + 2)..<close])
                output.append(parseInline(
                    inner,
                    fontSize: fontSize,
                    weight: .semibold,
                    italic: italic,
                    color: color,
                    paragraphStyle: paragraphStyle,
                    strikethrough: strikethrough,
                    linkURL: linkURL,
                    allowFileLinks: allowFileLinks
                ))
                i = close + 2
                continue
            }

            // Strikethrough: ~~...~~
            if matches(["~", "~"], at: i), i + 2 < count, !chars[i + 2].isWhitespace,
               let close = findClosing(["~", "~"], from: i + 2, requireBoundaryAfter: false) {
                flushPlain()
                let inner = String(chars[(i + 2)..<close])
                output.append(parseInline(
                    inner,
                    fontSize: fontSize,
                    weight: weight,
                    italic: italic,
                    color: WorkspaceTheme.muted,
                    paragraphStyle: paragraphStyle,
                    strikethrough: true,
                    linkURL: linkURL,
                    allowFileLinks: allowFileLinks
                ))
                i = close + 2
                continue
            }

            // Italic: *...*
            if ch == "*", !matches(["*", "*"], at: i), i + 1 < count, !chars[i + 1].isWhitespace,
               let close = findClosing(["*"], from: i + 1, requireBoundaryAfter: false) {
                flushPlain()
                let inner = String(chars[(i + 1)..<close])
                output.append(parseInline(
                    inner,
                    fontSize: fontSize,
                    weight: weight,
                    italic: true,
                    color: color,
                    paragraphStyle: paragraphStyle,
                    strikethrough: strikethrough,
                    linkURL: linkURL,
                    allowFileLinks: allowFileLinks
                ))
                i = close + 1
                continue
            }

            // Italic: _..._ (strictly word-boundary guarded so snake_case is never mangled)
            if ch == "_", !matches(["_", "_"], at: i), (i == 0 || !isWordChar(chars[i - 1])), i + 1 < count, !chars[i + 1].isWhitespace,
               let close = findClosing(["_"], from: i + 1, requireBoundaryAfter: true) {
                flushPlain()
                let inner = String(chars[(i + 1)..<close])
                output.append(parseInline(
                    inner,
                    fontSize: fontSize,
                    weight: weight,
                    italic: true,
                    color: color,
                    paragraphStyle: paragraphStyle,
                    strikethrough: strikethrough,
                    linkURL: linkURL,
                    allowFileLinks: allowFileLinks
                ))
                i = close + 1
                continue
            }

            plainBuffer.append(ch)
            i += 1
        }

        flushPlain()
        return output
    }

    private static func parseMarkdownLink(_ chars: [Character], from start: Int) -> (label: String, url: String, nextIndex: Int)? {
        let count = chars.count
        var depth = 0
        var labelEnd: Int?
        var j = start
        while j < count {
            if chars[j] == "\\" && j + 1 < count {
                j += 2
                continue
            }
            if chars[j] == "[" {
                depth += 1
            } else if chars[j] == "]" {
                depth -= 1
                if depth == 0 {
                    labelEnd = j
                    break
                }
            }
            j += 1
        }
        guard let closeBracket = labelEnd, closeBracket + 1 < count, chars[closeBracket + 1] == "(" else {
            return nil
        }
        let destStart = closeBracket + 2
        guard destStart < count else { return nil }

        // Angle-bracketed destination: [label](<path with spaces>)
        if chars[destStart] == "<" {
            var k = destStart + 1
            while k < count {
                if chars[k] == ">" {
                    if k + 1 < count, chars[k + 1] == ")", closeBracket > start + 1, k > destStart + 1 {
                        let label = String(chars[(start + 1)..<closeBracket])
                        let url = String(chars[(destStart + 1)..<k])
                        return (label, url, k + 2)
                    }
                    return nil
                }
                k += 1
            }
            return nil
        }

        let destPrefix = String(chars[destStart..<min(count, destStart + 7)])
        let allowSpaces = destPrefix.hasPrefix("/") || destPrefix.hasPrefix("~/") || destPrefix.hasPrefix("file://")
        var parenDepth = 0
        var urlEnd: Int?
        var k = closeBracket + 1
        while k < count {
            if chars[k] == "(" {
                parenDepth += 1
            } else if chars[k] == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    urlEnd = k
                    break
                }
            } else if chars[k].isWhitespace && !allowSpaces && parenDepth == 1 {
                return nil
            }
            k += 1
        }
        guard let closeParen = urlEnd, closeBracket > start + 1, closeParen > closeBracket + 2 else {
            return nil
        }
        let label = String(chars[(start + 1)..<closeBracket])
        let url = String(chars[(closeBracket + 2)..<closeParen])
        return (label, url, closeParen + 1)
    }

    private static func scanBareURL(_ chars: [Character], from start: Int) -> Int {
        let count = chars.count
        var end = start
        var openParens = 0
        while end < count {
            let ch = chars[end]
            if ch.isWhitespace || ch == "<" || ch == ">" || ch == "\"" { break }
            if ch == "(" { openParens += 1 }
            if ch == ")" {
                if openParens == 0 { break }
                openParens -= 1
            }
            end += 1
        }
        let trailingPunct: Set<Character> = [".", ",", ";", ":", "!", "?", "'", "`"]
        while end > start && trailingPunct.contains(chars[end - 1]) {
            end -= 1
        }
        return end
    }
}

/// Read-only selectable Markdown text view that draws rounded inline code pills, code block cards,
/// blockquote bars, and horizontal rules using the active Night/Day `WorkspaceTheme`.
public final class KanbanMarkdownTextView: NSTextView {
    /// Code sits on a soft surface instead of an outlined card.
    public var softCodeBlocks = false
    private var isResizing = false

    /// Always initialize on TextKit 1 so `drawBackground(in:)` never triggers a mid-draw
    /// TextKit 2 → TextKit 1 fallback (which drops rendered glyphs on macOS 13+).
    public convenience init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 540, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        self.init(frame: .zero, textContainer: container)
    }

    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        if let container {
            super.init(frame: frameRect, textContainer: container)
        } else {
            let storage = NSTextStorage()
            let layoutManager = NSLayoutManager()
            let fallback = NSTextContainer(size: NSSize(width: max(frameRect.width, 540), height: CGFloat.greatestFiniteMagnitude))
            fallback.widthTracksTextView = true
            layoutManager.addTextContainer(fallback)
            storage.addLayoutManager(layoutManager)
            super.init(frame: frameRect, textContainer: fallback)
        }
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    public override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        let origin = textContainerOrigin
        let containerWidth = textContainer.containerSize.width

        // 1. Fenced code block cards
        storage.enumerateAttribute(.kanbanCodeBlock, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            var unionRect = NSRect.null
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
                unionRect = unionRect.union(lineRect)
            }
            guard !unionRect.isNull else { return }
            let firstPara = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let lastLoc = max(range.location, range.location + range.length - 1)
            let lastPara = storage.attribute(.paragraphStyle, at: lastLoc, effectiveRange: nil) as? NSParagraphStyle
            let topInset = firstPara?.paragraphSpacingBefore ?? 0
            let bottomInset = lastPara?.paragraphSpacing ?? 0
            let textTop = unionRect.minY + topInset
            let textBottom = max(textTop + 14, unionRect.maxY - bottomInset)
            let cardRect = NSRect(
                x: origin.x + 2,
                y: origin.y + textTop - 5,
                width: max(40, containerWidth - 4),
                height: (textBottom - textTop) + 10
            )
            guard cardRect.intersects(rect) else { return }
            let path = NSBezierPath(roundedRect: cardRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            (softCodeBlocks ? WorkspaceTheme.sidebar : WorkspaceTheme.canvas).setFill()
            path.fill()
            if !softCodeBlocks {
                WorkspaceTheme.border.setStroke()
                path.lineWidth = 1
                path.stroke()
            }
        }

        // 2. Blockquote left accent bars
        storage.enumerateAttribute(.kanbanBlockquote, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            var unionRect = NSRect.null
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
                unionRect = unionRect.union(lineRect)
            }
            guard !unionRect.isNull else { return }
            let firstPara = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let lastLoc = max(range.location, range.location + range.length - 1)
            let lastPara = storage.attribute(.paragraphStyle, at: lastLoc, effectiveRange: nil) as? NSParagraphStyle
            let topInset = firstPara?.paragraphSpacingBefore ?? 0
            let bottomInset = lastPara?.paragraphSpacing ?? 0
            let textTop = unionRect.minY + topInset
            let textBottom = max(textTop + 12, unionRect.maxY - bottomInset)
            let barRect = NSRect(
                x: origin.x + 3,
                y: origin.y + textTop + 1,
                width: 2.5,
                height: max(12, textBottom - textTop - 2)
            )
            guard barRect.intersects(rect) else { return }
            let path = NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25)
            WorkspaceTheme.accent.withAlphaComponent(0.55).setFill()
            path.fill()
        }

        // 3. Horizontal rules
        storage.enumerateAttribute(.kanbanRule, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let ruleRect = NSRect(
                x: origin.x,
                y: (origin.y + lineRect.midY).rounded(),
                width: max(20, containerWidth),
                height: 1
            )
            guard ruleRect.intersects(rect) else { return }
            WorkspaceTheme.border.setFill()
            NSBezierPath(rect: ruleRect).fill()
        }

        // 4. Inline code rounded pills (computed per line fragment so wrapped spans never spill into list indents)
        storage.enumerateAttribute(.kanbanInlineCode, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let font = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont) ?? WorkspaceTheme.mono(12)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, lineGlyphRange, _ in
                let segmentGlyphs = NSIntersectionRange(glyphRange, lineGlyphRange)
                guard segmentGlyphs.length > 0 else { return }
                let segmentRect = layoutManager.boundingRect(forGlyphRange: segmentGlyphs, in: textContainer)
                let glyphLoc = layoutManager.location(forGlyphAt: segmentGlyphs.location)
                let topY = lineRect.minY + glyphLoc.y - font.ascender
                let bottomY = lineRect.minY + glyphLoc.y - font.descender
                let pillRect = NSRect(
                    x: origin.x + segmentRect.minX - 2.5,
                    y: origin.y + topY - 1.5,
                    width: segmentRect.width + 5,
                    height: max(14, (bottomY - topY) + 3)
                )
                guard pillRect.intersects(rect) else { return }
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
                WorkspaceTheme.selected.setFill()
                path.fill()
            }
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let hit = linkHit(atWindowPoint: event.locationInWindow) {
            if delegate?.textView?(self, clickedOnLink: hit.link, at: hit.charIndex) == true {
                return
            }
            if let url = (hit.link as? URL) ?? (hit.link as? String).flatMap(TerminalLinks.target) {
                TerminalLinks.open(url)
                return
            }
        }
        super.mouseDown(with: event)
    }

    public func linkHit(atWindowPoint windowPoint: NSPoint) -> (link: Any, charIndex: Int)? {
        let local = convert(windowPoint, from: nil)
        return linkHit(atLocalPoint: local)
    }

    public func linkHit(atLocalPoint localPoint: NSPoint) -> (link: Any, charIndex: Int)? {
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return nil }
        let containerPoint = NSPoint(
            x: localPoint.x - textContainerOrigin.x,
            y: localPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        guard glyphRect.insetBy(dx: -4, dy: -4).contains(containerPoint) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length else { return nil }
        if let link = storage.attribute(.link, at: charIndex, effectiveRange: nil) {
            return (link, charIndex)
        }
        // Fallback: detect bare URLs (e.g. inside fenced code blocks) just like TerminalView Cmd+Click.
        let ns = storage.string as NSString
        let lineRange = ns.lineRange(for: NSRange(location: charIndex, length: 0))
        let lineText = ns.substring(with: lineRange)
        let offset = charIndex - lineRange.location
        if let detected = TerminalLinks.detected(in: lineText, at: offset) {
            return (detected, charIndex)
        }
        return nil
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.size.width) > 0.5
        // Called again by its own super implementation, hence the restored value.
        let wasResizing = isResizing
        isResizing = true
        super.setFrameSize(newSize)
        isResizing = wasResizing
        if widthChanged {
            needsDisplay = true
        }
    }

    /// AppKit scrolls to a text view whenever its size changes, which moved the whole conversation
    /// each time a reply grew. Only a selection or a search may scroll to the text.
    public override func scrollToVisible(_ rect: NSRect) -> Bool {
        isResizing ? false : super.scrollToVisible(rect)
    }
}
