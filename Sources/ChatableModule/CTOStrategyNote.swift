import CryptoKit
import Foundation

/// The five sections of a project's strategy note, in the order they are written.
public enum CTOStrategySection: String, CaseIterable, Sendable {
    case roadmap, decisions, progress, debt, blockers

    public var title: String {
        switch self {
        case .roadmap: return "Roadmap"
        case .decisions: return "Décisions architecturales"
        case .progress: return "Avancement"
        case .debt: return "Dette technique"
        case .blockers: return "Blocages"
        }
    }

    /// Entries that only make sense with the day they were written.
    var isDated: Bool { self == .decisions || self == .progress }

    static func matching(heading: String) -> CTOStrategySection? {
        allCases.first { folded($0.title) == folded(heading) }
    }

    private static func folded(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

/// Markdown of a strategy note. Only the edited section and the `updated` date change: everything else,
/// including sections the user added in Obsidian, is kept as written.
struct CTOStrategyNote {
    private(set) var lines: [String]
    private let usesCRLF: Bool

    init(text: String) {
        usesCRLF = text.contains("\r\n")
        let normalized = usesCRLF ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        lines = normalized.components(separatedBy: "\n")
    }

    /// An empty note. Sections appear with their first entry, so the vault never holds empty headings.
    init(project: String, generalNote: String?, day: String) {
        let name = project.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var text = """
        ---
        title: "Stratégie CTO — \(name)"
        aliases: ["Stratégie CTO \(name)"]
        created: \(day)
        updated: \(day)
        tags: [projet, strategie, cto]
        ---

        # Stratégie CTO — \(project)

        """
        if let generalNote { text += "\nFiche générale : [[\(generalNote)|\(project)]]\n" }
        self.init(text: text)
    }

    var text: String { lines.joined(separator: usesCRLF ? "\r\n" : "\n") }

    // MARK: Reading

    /// Content of a section. A merge between two machines may have left it twice: both parts are returned.
    func body(_ section: CTOStrategySection) -> String {
        ranges(of: section).map { Self.trimmed(Array(lines[$0])).joined(separator: "\n") }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var updated: String? {
        frontmatterLine("updated").map {
            lines[$0].dropFirst("updated:".count).trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
        }
    }

    static func revision(of body: String) -> String {
        SHA256.hash(data: Data(body.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Editing

    mutating func append(_ entry: String, to section: CTOStrategySection) {
        let added = entry.components(separatedBy: "\n")
        guard let range = ranges(of: section).first else { return insert(added, as: section) }
        var end = range.upperBound
        while end > range.lowerBound, Self.isBlank(lines[end - 1]) { end -= 1 }
        // Bullets follow one another; anything else starts its own block.
        let continuesList = end > range.lowerBound && added[0].hasPrefix("- ") && Self.isListLine(lines[end - 1])
        let block = (continuesList ? [] : [""]) + added
        lines.insert(contentsOf: block, at: end)
        end += block.count
        if end == lines.count || !Self.isBlank(lines[end]) { lines.insert("", at: end) }
    }

    /// Replaces the whole section. An empty body removes it.
    mutating func replace(_ section: CTOStrategySection, with body: String) {
        let found = ranges(of: section)
        for range in found.dropFirst().reversed() { lines.removeSubrange((range.lowerBound - 1)..<range.upperBound) }
        guard let range = found.first else {
            if !body.isEmpty { insert(body.components(separatedBy: "\n"), as: section) }
            return
        }
        if body.isEmpty {
            lines.removeSubrange((range.lowerBound - 1)..<range.upperBound)
            if lines.last != "" { lines.append("") }
        } else {
            lines.replaceSubrange(range, with: [""] + body.components(separatedBy: "\n") + [""])
        }
    }

    mutating func setUpdated(_ day: String) {
        if let index = frontmatterLine("updated") {
            lines[index] = "updated: \(day)"
        } else if let end = frontmatterEnd {
            lines.insert("updated: \(day)", at: end)
        }
    }

    private mutating func insert(_ body: [String], as section: CTOStrategySection) {
        let block = ["## \(section.title)", ""] + body + [""]
        let following = CTOStrategySection.allCases.drop { $0 != section }.dropFirst()
        if let next = following.compactMap({ ranges(of: $0).first }).map({ $0.lowerBound - 1 }).min() {
            let needsBlank = next > 0 && !Self.isBlank(lines[next - 1])
            lines.insert(contentsOf: (needsBlank ? [""] : []) + block, at: next)
        } else {
            while let last = lines.last, Self.isBlank(last) { lines.removeLast() }
            lines += (lines.isEmpty ? [] : [""]) + block
        }
    }

    // MARK: Structure

    /// Lines under each heading of this section, heading excluded.
    private func ranges(of section: CTOStrategySection) -> [Range<Int>] {
        let headings = self.headings
        return headings.indices.compactMap { index in
            let heading = headings[index]
            guard heading.level == 2, CTOStrategySection.matching(heading: heading.title) == section else { return nil }
            return (heading.line + 1)..<(index + 1 < headings.count ? headings[index + 1].line : lines.count)
        }
    }

    /// Level 1 and 2 headings, ignoring the frontmatter and code blocks.
    private var headings: [(line: Int, level: Int, title: String)] {
        var result: [(line: Int, level: Int, title: String)] = []
        var fence = CTOStrategyFence()
        for index in lines.indices.dropFirst(frontmatterEnd.map { $0 + 1 } ?? 0) {
            guard !fence.consume(lines[index]), let (level, title) = Self.heading(lines[index]), level <= 2 else { continue }
            result.append((index, level, title))
        }
        return result
    }

    private var frontmatterEnd: Int? {
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        return lines.indices.dropFirst().first { lines[$0].trimmingCharacters(in: .whitespaces) == "---" }
    }

    private func frontmatterLine(_ key: String) -> Int? {
        guard let end = frontmatterEnd else { return nil }
        return (1..<end).first { lines[$0].hasPrefix(key + ":") }
    }

    static func heading(_ line: String) -> (level: Int, title: String)? {
        let indent = line.prefix { $0 == " " }.count
        let content = line.dropFirst(indent)
        let level = content.prefix { $0 == "#" }.count
        guard indent <= 3, (1...6).contains(level) else { return nil }
        let rest = content.dropFirst(level)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        return (level, rest.trimmingCharacters(in: CharacterSet(charactersIn: " \t#")))
    }

    static func isBlank(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).isEmpty }

    private static func isListLine(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") || line.hasPrefix(" ") || line.hasPrefix("\t")
    }

    private static func trimmed(_ lines: [String]) -> [String] {
        var slice = lines[...]
        while let first = slice.first, isBlank(first) { slice.removeFirst() }
        while let last = slice.last, isBlank(last) { slice.removeLast() }
        return Array(slice)
    }
}

/// Follows ``` and ~~~ blocks line by line, including those indented under a bullet.
struct CTOStrategyFence {
    private(set) var open: (mark: Character, length: Int)?

    /// True when the line belongs to a code block, its delimiters included.
    mutating func consume(_ line: String) -> Bool {
        let content = line.trimmingCharacters(in: .whitespaces)
        let mark = content.first
        let length = mark == "`" || mark == "~" ? content.prefix { $0 == mark }.count : 0
        if let current = open {
            if mark == current.mark, length >= current.length, content.count == length { open = nil }
            return true
        }
        guard length >= 3, let mark, mark == "~" || !content.dropFirst(length).contains("`") else { return false }
        open = (mark, length)
        return true
    }
}

/// Turns what CTO writes into Markdown that cannot break the note apart.
enum CTOStrategyEntry {
    static func cleaned(_ content: String) throws -> String {
        let text = content.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        var fence = CTOStrategyFence()
        let lines = text.components(separatedBy: "\n").map { line -> String in
            // A level 1 or 2 heading would start another section.
            guard !fence.consume(line), let (level, title) = CTOStrategyNote.heading(line), level <= 2 else { return line }
            return "### \(title)"
        }
        guard fence.open == nil else { throw CTOStrategyError.unclosedCodeBlock }
        return lines.joined(separator: "\n")
    }

    /// One bullet per entry, dated in the sections that tell a story.
    static func formatted(_ text: String, section: CTOStrategySection, day: String) -> String {
        var lines = text.components(separatedBy: "\n")
        func dated(_ text: String) -> String {
            let start = text.drop { $0 == "*" }.prefix(10)
            let hasDate = start.count == 10 && start.enumerated().allSatisfy { [4, 7].contains($0.offset) ? $0.element == "-" : $0.element.isASCII && $0.element.isNumber }
            return section.isDated && !hasDate ? "- \(day) — \(text)" : "- \(text)"
        }
        func bullet(_ line: String) -> String? {
            ["- ", "* ", "+ "].contains { line.hasPrefix($0) } ? String(line.dropFirst(2)) : nil
        }
        if bullet(lines[0]) != nil {
            var fence = CTOStrategyFence()
            return lines.map { line in
                if fence.consume(line) { return line }
                return bullet(line).map(dated) ?? line
            }.joined(separator: "\n")
        }
        let first = lines[0]
        let isBlock = ["#", "|", ">", "```", "~~~"].contains { first.hasPrefix($0) }
            || first.range(of: #"^\d+[.)] "#, options: .regularExpression) != nil
        if isBlock { return text }
        lines[0] = dated(first)
        for index in lines.indices.dropFirst() where !CTOStrategyNote.isBlank(lines[index]) { lines[index] = "  " + lines[index] }
        return lines.joined(separator: "\n")
    }
}
