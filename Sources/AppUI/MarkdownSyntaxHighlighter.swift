import AppKit

/// Lightweight, adaptive Night/Day syntax highlighter for fenced code blocks in Markdown views.
public enum MarkdownSyntaxHighlighter {
    private static func dynamicColor(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .aqua ? light : dark
        }
    }

    public static let keywordColor = dynamicColor(
        dark: NSColor(srgbRed: 0.78, green: 0.56, blue: 0.94, alpha: 1.0),
        light: NSColor(srgbRed: 0.58, green: 0.16, blue: 0.66, alpha: 1.0)
    )
    public static let stringColor = dynamicColor(
        dark: NSColor(srgbRed: 0.56, green: 0.84, blue: 0.58, alpha: 1.0),
        light: NSColor(srgbRed: 0.12, green: 0.50, blue: 0.22, alpha: 1.0)
    )
    public static let commentColor = dynamicColor(
        dark: NSColor(srgbRed: 0.52, green: 0.56, blue: 0.62, alpha: 1.0),
        light: NSColor(srgbRed: 0.44, green: 0.48, blue: 0.54, alpha: 1.0)
    )
    public static let numberColor = dynamicColor(
        dark: NSColor(srgbRed: 0.95, green: 0.72, blue: 0.44, alpha: 1.0),
        light: NSColor(srgbRed: 0.72, green: 0.36, blue: 0.06, alpha: 1.0)
    )
    public static let typeColor = dynamicColor(
        dark: NSColor(srgbRed: 0.48, green: 0.78, blue: 0.96, alpha: 1.0),
        light: NSColor(srgbRed: 0.08, green: 0.42, blue: 0.68, alpha: 1.0)
    )
    public static let propertyColor = dynamicColor(
        dark: NSColor(srgbRed: 0.96, green: 0.60, blue: 0.48, alpha: 1.0),
        light: NSColor(srgbRed: 0.72, green: 0.22, blue: 0.16, alpha: 1.0)
    )
    public static let diffAddColor = dynamicColor(
        dark: NSColor(srgbRed: 0.48, green: 0.86, blue: 0.56, alpha: 1.0),
        light: NSColor(srgbRed: 0.08, green: 0.50, blue: 0.22, alpha: 1.0)
    )
    public static let diffRemoveColor = dynamicColor(
        dark: NSColor(srgbRed: 0.95, green: 0.48, blue: 0.48, alpha: 1.0),
        light: NSColor(srgbRed: 0.74, green: 0.14, blue: 0.16, alpha: 1.0)
    )

    private enum Language {
        case swift
        case python
        case javascript
        case shell
        case json
        case yaml
        case sql
        case rust
        case go
        case cLike
        case markup
        case css
        case diff
        case generic

        init(hint raw: String?) {
            let token = (raw ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .components(separatedBy: .whitespaces)
                .first ?? ""
            switch token {
            case "swift": self = .swift
            case "py", "python", "python3": self = .python
            case "js", "jsx", "ts", "tsx", "javascript", "typescript": self = .javascript
            case "sh", "bash", "zsh", "shell", "console": self = .shell
            case "json", "jsonc", "jsonl": self = .json
            case "yaml", "yml", "toml", "ini": self = .yaml
            case "sql", "postgres", "postgresql", "sqlite": self = .sql
            case "rs", "rust": self = .rust
            case "go", "golang": self = .go
            case "c", "h", "cpp", "cc", "cxx", "hpp", "objc", "obj-c", "m", "mm", "java", "kt", "kotlin", "cs", "csharp":
                self = .cLike
            case "html", "xml", "svg": self = .markup
            case "css", "scss", "less": self = .css
            case "diff", "patch": self = .diff
            default: self = .generic
            }
        }

        var keywords: Set<String> {
            switch self {
            case .swift:
                return [
                    "import", "func", "let", "var", "struct", "class", "enum", "protocol", "extension",
                    "if", "else", "guard", "switch", "case", "default", "for", "while", "repeat", "in",
                    "return", "break", "continue", "throw", "throws", "rethrows", "try", "catch", "do",
                    "async", "await", "actor", "public", "private", "fileprivate", "internal", "open",
                    "static", "final", "override", "mutating", "init", "deinit", "self", "Self", "super",
                    "nil", "true", "false", "weak", "unowned", "defer", "where", "as", "is", "typealias",
                    "associatedtype", "some", "any", "inout", "lazy", "convenience", "required",
                ]
            case .python:
                return [
                    "def", "class", "import", "from", "as", "if", "elif", "else", "for", "while", "in",
                    "return", "yield", "break", "continue", "pass", "try", "except", "finally", "raise",
                    "with", "lambda", "async", "await", "and", "or", "not", "is", "None", "True", "False",
                    "global", "nonlocal", "assert", "del", "match", "case", "self",
                ]
            case .javascript:
                return [
                    "import", "export", "from", "default", "function", "const", "let", "var", "class",
                    "extends", "implements", "interface", "type", "enum", "namespace", "if", "else",
                    "switch", "case", "for", "while", "do", "of", "in", "return", "break", "continue",
                    "throw", "try", "catch", "finally", "new", "this", "super", "async", "await",
                    "typeof", "instanceof", "keyof", "readonly", "public", "private", "protected",
                    "static", "null", "undefined", "true", "false", "void", "as",
                ]
            case .shell:
                return [
                    "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
                    "case", "esac", "function", "return", "local", "export", "readonly", "set", "unset",
                    "exit", "trap", "shift", "source", "echo", "printf", "cd", "sudo", "true", "false",
                ]
            case .json:
                return ["true", "false", "null"]
            case .yaml:
                return ["true", "false", "null", "yes", "no"]
            case .sql:
                return [
                    "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE",
                    "CREATE", "ALTER", "DROP", "TABLE", "INDEX", "VIEW", "JOIN", "LEFT", "RIGHT", "INNER",
                    "OUTER", "ON", "GROUP", "BY", "ORDER", "ASC", "DESC", "LIMIT", "OFFSET", "AS", "AND",
                    "OR", "NOT", "NULL", "IS", "IN", "EXISTS", "DISTINCT", "CASE", "WHEN", "THEN", "ELSE",
                    "END", "HAVING", "UNION", "ALL", "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "DEFAULT",
                    "select", "from", "where", "insert", "into", "values", "update", "set", "delete",
                    "create", "alter", "drop", "table", "index", "join", "left", "right", "inner", "on",
                    "group", "by", "order", "limit", "as", "and", "or", "not", "null", "is", "in",
                ]
            case .rust:
                return [
                    "fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl", "type",
                    "mod", "use", "pub", "crate", "self", "Self", "super", "if", "else", "match", "for",
                    "while", "loop", "in", "return", "break", "continue", "async", "await", "move",
                    "unsafe", "where", "as", "ref", "true", "false", "dyn",
                ]
            case .go:
                return [
                    "package", "import", "func", "var", "const", "type", "struct", "interface", "map",
                    "chan", "if", "else", "switch", "case", "default", "for", "range", "return", "break",
                    "continue", "defer", "go", "select", "nil", "true", "false", "make", "new",
                ]
            case .cLike:
                return [
                    "include", "define", "if", "else", "switch", "case", "default", "for", "while", "do",
                    "return", "break", "continue", "struct", "class", "enum", "union", "typedef", "using",
                    "namespace", "public", "private", "protected", "static", "const", "constexpr", "virtual",
                    "override", "final", "void", "int", "long", "short", "char", "float", "double", "bool",
                    "auto", "new", "delete", "nullptr", "NULL", "true", "false", "this", "try", "catch", "throw",
                ]
            case .markup, .css, .diff:
                return []
            case .generic:
                return [
                    "if", "else", "for", "while", "return", "func", "function", "def", "class", "struct",
                    "enum", "import", "export", "from", "const", "let", "var", "async", "await", "try",
                    "catch", "true", "false", "null", "nil", "None",
                ]
            }
        }

        var supportsSlashComments: Bool {
            switch self {
            case .swift, .javascript, .rust, .go, .cLike, .css, .json, .generic: return true
            case .python, .shell, .yaml, .sql, .markup, .diff: return false
            }
        }

        var supportsHashComments: Bool {
            switch self {
            case .python, .shell, .yaml, .generic: return true
            default: return false
            }
        }

        var supportsDashComments: Bool {
            self == .sql
        }

        var highlightTypes: Bool {
            switch self {
            case .swift, .javascript, .python, .rust, .go, .cLike: return true
            default: return false
            }
        }
    }

    public static func highlight(
        _ code: String,
        language rawLanguage: String?,
        font: NSFont,
        baseColor: NSColor,
        paragraphStyle: NSParagraphStyle,
        extraAttributes: [NSAttributedString.Key: Any] = [:]
    ) -> NSAttributedString {
        var baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraphStyle,
        ]
        for (k, v) in extraAttributes {
            baseAttrs[k] = v
        }

        let output = NSMutableAttributedString(string: code, attributes: baseAttrs)
        guard !code.isEmpty else { return output }

        let lang = Language(hint: rawLanguage)

        if lang == .diff {
            highlightDiff(code, in: output)
            return output
        }

        if lang == .markup {
            highlightMarkup(code, in: output)
            return output
        }

        let ns = code as NSString
        let length = ns.length
        var i = 0
        let keywords = lang.keywords

        func char(at idx: Int) -> unichar { ns.character(at: idx) }
        func isIdentStart(_ c: unichar) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95
        }
        func isIdentPart(_ c: unichar) -> Bool {
            isIdentStart(c) || (c >= 48 && c <= 57)
        }
        func isDigit(_ c: unichar) -> Bool {
            c >= 48 && c <= 57
        }

        while i < length {
            let c = char(at: i)

            // Block comment /* ... */
            if lang.supportsSlashComments && c == 47 && i + 1 < length && char(at: i + 1) == 42 {
                let start = i
                i += 2
                while i + 1 < length && !(char(at: i) == 42 && char(at: i + 1) == 47) {
                    i += 1
                }
                i = min(length, i + 2)
                output.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Line comment // ...
            if lang.supportsSlashComments && c == 47 && i + 1 < length && char(at: i + 1) == 47 {
                let start = i
                while i < length && char(at: i) != 10 { i += 1 }
                output.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // SQL line comment -- ...
            if lang.supportsDashComments && c == 45 && i + 1 < length && char(at: i + 1) == 45 {
                let start = i
                while i < length && char(at: i) != 10 { i += 1 }
                output.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Hash comment # ...
            if lang.supportsHashComments && c == 35 {
                let start = i
                while i < length && char(at: i) != 10 { i += 1 }
                output.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Triple-quoted multi-line strings (Swift """...""", Python """...""" / '''...''')
            if (lang == .swift || lang == .python)
                && i + 2 < length
                && ((c == 34 && char(at: i + 1) == 34 && char(at: i + 2) == 34)
                    || (lang == .python && c == 39 && char(at: i + 1) == 39 && char(at: i + 2) == 39)) {
                let quote = c
                let start = i
                i += 3
                while i < length {
                    let cur = char(at: i)
                    if cur == 92 && i + 1 < length {
                        i += 2
                        continue
                    }
                    if cur == quote && i + 2 < length && char(at: i + 1) == quote && char(at: i + 2) == quote {
                        i += 3
                        break
                    }
                    i += 1
                }
                output.addAttribute(.foregroundColor, value: stringColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Rust lifetimes ('a, 'static, '_) vs char literals ('x', '\n', '\u{...}')
            if lang == .rust && c == 39 {
                // Check if this is a closed char literal on the same line.
                var probe = i + 1
                var isCharLiteral = false
                if probe < length && char(at: probe) == 92 {
                    probe += 2
                    while probe < length && char(at: probe) != 39 && char(at: probe) != 10 {
                        probe += 1
                    }
                    if probe < length && char(at: probe) == 39 && probe - i <= 12 {
                        isCharLiteral = true
                        probe += 1
                    }
                } else if probe + 1 < length && char(at: probe) != 10 && char(at: probe + 1) == 39 {
                    isCharLiteral = true
                    probe += 2
                }
                if isCharLiteral {
                    output.addAttribute(.foregroundColor, value: stringColor, range: NSRange(location: i, length: probe - i))
                    i = probe
                    continue
                }
                if i + 1 < length && isIdentStart(char(at: i + 1)) {
                    let start = i
                    i += 2
                    while i < length && isIdentPart(char(at: i)) { i += 1 }
                    output.addAttribute(.foregroundColor, value: typeColor, range: NSRange(location: start, length: i - start))
                    continue
                }
                i += 1
                continue
            }

            // Strings: ", ', `
            if c == 34 || c == 39 || (c == 96 && (lang == .javascript || lang == .go || lang == .shell)) {
                let quote = c
                let start = i
                i += 1
                while i < length {
                    let cur = char(at: i)
                    if cur == 92 && i + 1 < length {
                        i += 2
                        continue
                    }
                    if cur == quote {
                        i += 1
                        break
                    }
                    if cur == 10 && quote != 96 {
                        break
                    }
                    i += 1
                }
                let span = NSRange(location: start, length: i - start)
                if lang == .json && quote == 34 {
                    var look = i
                    while look < length && (char(at: look) == 32 || char(at: look) == 9) { look += 1 }
                    let isKey = look < length && char(at: look) == 58
                    output.addAttribute(.foregroundColor, value: isKey ? propertyColor : stringColor, range: span)
                } else {
                    output.addAttribute(.foregroundColor, value: stringColor, range: span)
                }
                continue
            }

            // Decorator / attribute (@MainActor, @objc, @dataclass)
            if c == 64 && i + 1 < length && isIdentStart(char(at: i + 1)) && (lang == .swift || lang == .python || lang == .javascript || lang == .cLike) {
                let start = i
                i += 1
                while i < length && isIdentPart(char(at: i)) { i += 1 }
                output.addAttribute(.foregroundColor, value: propertyColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Numbers
            if isDigit(c) && (i == 0 || !isIdentPart(char(at: i - 1))) {
                let start = i
                i += 1
                while i < length {
                    let cur = char(at: i)
                    if isDigit(cur) || cur == 46 || cur == 95 || cur == 120 || cur == 88
                        || (cur >= 97 && cur <= 102) || (cur >= 65 && cur <= 70) {
                        i += 1
                    } else {
                        break
                    }
                }
                output.addAttribute(.foregroundColor, value: numberColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Identifiers, keywords, YAML/TOML keys, types
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < length && (isIdentPart(char(at: i)) || (lang == .yaml && char(at: i) == 45)) {
                    i += 1
                }
                let span = NSRange(location: start, length: i - start)
                let word = ns.substring(with: span)

                if lang == .yaml || lang == .css {
                    var look = i
                    while look < length && (char(at: look) == 32 || char(at: look) == 9) { look += 1 }
                    if look < length && (char(at: look) == 58 || (lang == .yaml && char(at: look) == 61)) {
                        output.addAttribute(.foregroundColor, value: propertyColor, range: span)
                        continue
                    }
                }

                if keywords.contains(word) {
                    output.addAttribute(.foregroundColor, value: keywordColor, range: span)
                } else if lang.highlightTypes,
                          let firstScalar = word.unicodeScalars.first,
                          CharacterSet.uppercaseLetters.contains(firstScalar),
                          word.count >= 2,
                          word.unicodeScalars.contains(where: { CharacterSet.lowercaseLetters.contains($0) }) {
                    output.addAttribute(.foregroundColor, value: typeColor, range: span)
                }
                continue
            }

            i += 1
        }

        return output
    }

    private static func highlightDiff(_ code: String, in output: NSMutableAttributedString) {
        let ns = code as NSString
        var offset = 0
        while offset < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: offset, length: 0))
            let line = ns.substring(with: lineRange)
            if line.hasPrefix("@@") {
                output.addAttribute(.foregroundColor, value: typeColor, range: lineRange)
            } else if line.hasPrefix("+") && !line.hasPrefix("+++") {
                output.addAttribute(.foregroundColor, value: diffAddColor, range: lineRange)
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                output.addAttribute(.foregroundColor, value: diffRemoveColor, range: lineRange)
            } else if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") {
                output.addAttribute(.foregroundColor, value: commentColor, range: lineRange)
            }
            offset = NSMaxRange(lineRange)
        }
    }

    private static func highlightMarkup(_ code: String, in output: NSMutableAttributedString) {
        let ns = code as NSString
        let length = ns.length
        var i = 0
        while i < length {
            if ns.character(at: i) == 60 { // <
                let start = i
                // HTML comment <!-- ... -->
                if i + 3 < length && ns.substring(with: NSRange(location: i, length: 4)) == "<!--" {
                    let endRange = ns.range(of: "-->", range: NSRange(location: i + 4, length: length - (i + 4)))
                    let end = endRange.location != NSNotFound ? NSMaxRange(endRange) : length
                    output.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: end - start))
                    i = end
                    continue
                }
                // Tag name
                i += 1
                if i < length && ns.character(at: i) == 47 { i += 1 } // /
                let nameStart = i
                while i < length {
                    let ch = ns.character(at: i)
                    if (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57) || ch == 45 || ch == 58 {
                        i += 1
                    } else {
                        break
                    }
                }
                if i > nameStart {
                    output.addAttribute(.foregroundColor, value: keywordColor, range: NSRange(location: nameStart, length: i - nameStart))
                }
                // Attributes until >
                while i < length && ns.character(at: i) != 62 {
                    let ch = ns.character(at: i)
                    if ch == 34 || ch == 39 {
                        let q = ch
                        let sStart = i
                        i += 1
                        while i < length && ns.character(at: i) != q { i += 1 }
                        if i < length { i += 1 }
                        output.addAttribute(.foregroundColor, value: stringColor, range: NSRange(location: sStart, length: i - sStart))
                        continue
                    }
                    if (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) {
                        let aStart = i
                        while i < length {
                            let c = ns.character(at: i)
                            if (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 45 || c == 58 {
                                i += 1
                            } else {
                                break
                            }
                        }
                        output.addAttribute(.foregroundColor, value: propertyColor, range: NSRange(location: aStart, length: i - aStart))
                        continue
                    }
                    i += 1
                }
            }
            i += 1
        }
    }
}
