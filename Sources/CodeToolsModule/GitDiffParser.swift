import AppUI
import RemoteSSH
import Foundation

public enum GitDiffParser {
    public static let maxUntrackedFileBytes = 512 * 1024
    public static let maxLinesPerFile = 12_000

    /// Parses `git status --porcelain=v1 -z -uall` output, preserving literal unicode,
    /// spaces, and rename/copy origins without C-quoting.
    public static func parseStatusPorcelainZ(_ data: Data) -> [GitStatusEntry] {
        guard !data.isEmpty else { return [] }
        let parts = data.split(separator: 0, omittingEmptySubsequences: false)
        var entries: [GitStatusEntry] = []
        var index = 0
        while index < parts.count {
            let chunk = parts[index]
            index += 1
            if chunk.isEmpty { continue }
            let record = String(decoding: chunk, as: UTF8.self)
            guard record.count >= 4 else { continue }
            let chars = Array(record)
            let x = chars[0]
            let y = chars[1]
            // Format is "XY <path>". Index 2 is always space.
            let path = String(chars.dropFirst(3))
            guard !path.isEmpty else { continue }
            if x == "!" && y == "!" { continue }
            var oldPath: String?
            if x == "R" || x == "C" || y == "R" || y == "C" {
                if index < parts.count {
                    let origin = String(decoding: parts[index], as: UTF8.self)
                    index += 1
                    if !origin.isEmpty { oldPath = origin }
                }
            }
            entries.append(GitStatusEntry(path: path, oldPath: oldPath, indexStatus: x, worktreeStatus: y))
        }
        return entries
    }

    /// Parses unified `git diff --no-ext-diff --no-color -M` output into structured files and hunks.
    public static func parseUnifiedDiff(_ text: String, entries: [GitStatusEntry] = [], scope: GitDiffScope = .all) -> [GitDiffFile] {
        let entryByPath = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        guard !text.isEmpty else { return [] }

        let allLines = splitLinesPreservingOrder(text)
        var sections: [[String]] = []
        var current: [String] = []
        for line in allLines {
            if line.hasPrefix("diff --git ") || line.hasPrefix("diff --cc ") || line.hasPrefix("diff --combined ") {
                if !current.isEmpty { sections.append(current) }
                current = [line]
            } else if !current.isEmpty {
                current.append(line)
            }
        }
        if !current.isEmpty { sections.append(current) }

        return sections.compactMap { parseFileSection($0, entryByPath: entryByPath, scope: scope) }
    }

    private static func parseFileSection(_ lines: [String], entryByPath: [String: GitStatusEntry], scope: GitDiffScope) -> GitDiffFile? {
        guard let first = lines.first else { return nil }
        let isCombined: Bool
        var oldPath: String?
        var newPath: String?
        var inferredStatus: GitFileStatus = .modified

        if first.hasPrefix("diff --git ") {
            isCombined = false
            let (headerOld, headerNew) = parseDiffHeaderPaths(first)
            oldPath = headerOld
            newPath = headerNew
        } else if first.hasPrefix("diff --cc ") {
            isCombined = true
            let path = unquoteIfNeeded(String(first.dropFirst("diff --cc ".count)))
            oldPath = path
            newPath = path
            inferredStatus = .unmerged
        } else if first.hasPrefix("diff --combined ") {
            isCombined = true
            let path = unquoteIfNeeded(String(first.dropFirst("diff --combined ".count)))
            oldPath = path
            newPath = path
            inferredStatus = .unmerged
        } else {
            return nil
        }

        var isBinary = false
        var hunks: [GitDiffHunk] = []
        var additions = 0
        var deletions = 0
        var notice: String?

        var index = 1
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("@@ ") || line.hasPrefix("@@@ ") { break }
            if line.hasPrefix("new file mode ") { inferredStatus = .added }
            else if line.hasPrefix("deleted file mode ") { inferredStatus = .deleted }
            else if line.hasPrefix("rename from ") {
                oldPath = unquoteIfNeeded(String(line.dropFirst("rename from ".count)))
                inferredStatus = .renamed
            } else if line.hasPrefix("rename to ") {
                newPath = unquoteIfNeeded(String(line.dropFirst("rename to ".count)))
                inferredStatus = .renamed
            } else if line.hasPrefix("copy from ") {
                oldPath = unquoteIfNeeded(String(line.dropFirst("copy from ".count)))
                inferredStatus = .copied
            } else if line.hasPrefix("copy to ") {
                newPath = unquoteIfNeeded(String(line.dropFirst("copy to ".count)))
                inferredStatus = .copied
            } else if line.hasPrefix("--- ") {
                let raw = stripHeaderTrailingTab(String(line.dropFirst(4)))
                if raw != "/dev/null" { oldPath = stripDiffPrefix(unquoteIfNeeded(raw), prefix: "a/") }
            } else if line.hasPrefix("+++ ") {
                let raw = stripHeaderTrailingTab(String(line.dropFirst(4)))
                if raw != "/dev/null" { newPath = stripDiffPrefix(unquoteIfNeeded(raw), prefix: "b/") }
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                isBinary = true
            }
            index += 1
        }

        let resolvedPath = (inferredStatus == .deleted ? (oldPath ?? newPath) : (newPath ?? oldPath)) ?? ""
        guard !resolvedPath.isEmpty else { return nil }
        let resolvedOldPath = oldPath == resolvedPath ? nil : oldPath

        var parsedLineCount = 0
        var truncatedFile = false

        while index < lines.count {
            let line = lines[index]
            let isCombinedHunk = line.hasPrefix("@@@ ")
            guard line.hasPrefix("@@ ") || isCombinedHunk else {
                index += 1
                continue
            }
            let (oldStart, oldCount, newStart, newCount, prefixColumns) = parseHunkHeader(line, combined: isCombined || isCombinedHunk)
            var oldLine = oldStart
            var newLine = newStart
            var hunkLines: [GitDiffLine] = []
            index += 1

            while index < lines.count, !lines[index].hasPrefix("@@ "), !lines[index].hasPrefix("@@@ ") {
                let raw = lines[index]
                index += 1
                if isCombined || isCombinedHunk {
                    if raw.hasPrefix("\\ ") {
                        if parsedLineCount < maxLinesPerFile {
                            parsedLineCount += 1
                            hunkLines.append(GitDiffLine(kind: .noNewline, oldLineNumber: nil, newLineNumber: nil, text: raw))
                        } else {
                            truncatedFile = true
                        }
                        continue
                    }
                    let cols = max(2, prefixColumns)
                    let marker = String(raw.prefix(cols))
                    let content = raw.count > cols ? String(raw.dropFirst(cols)) : ""
                    let isAdd = marker.contains("+")
                    let isDel = !isAdd && marker.contains("-")
                    if parsedLineCount >= maxLinesPerFile {
                        truncatedFile = true
                        if isAdd { additions += 1 } else if isDel { deletions += 1 }
                        continue
                    }
                    if isAdd {
                        additions += 1
                        parsedLineCount += 1
                        hunkLines.append(GitDiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: newLine, text: content))
                        newLine += 1
                    } else if isDel {
                        deletions += 1
                        parsedLineCount += 1
                        hunkLines.append(GitDiffLine(kind: .deletion, oldLineNumber: oldLine, newLineNumber: nil, text: content))
                        oldLine += 1
                    } else {
                        parsedLineCount += 1
                        hunkLines.append(GitDiffLine(kind: .context, oldLineNumber: oldLine, newLineNumber: newLine, text: content))
                        oldLine += 1
                        newLine += 1
                    }
                    continue
                }
                if parsedLineCount >= maxLinesPerFile {
                    truncatedFile = true
                    if raw.hasPrefix("+") { additions += 1 }
                    else if raw.hasPrefix("-") { deletions += 1 }
                    continue
                }
                if raw.hasPrefix("+") {
                    additions += 1
                    parsedLineCount += 1
                    hunkLines.append(GitDiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: newLine, text: String(raw.dropFirst())))
                    newLine += 1
                } else if raw.hasPrefix("-") {
                    deletions += 1
                    parsedLineCount += 1
                    hunkLines.append(GitDiffLine(kind: .deletion, oldLineNumber: oldLine, newLineNumber: nil, text: String(raw.dropFirst())))
                    oldLine += 1
                } else if raw.hasPrefix(" ") {
                    parsedLineCount += 1
                    hunkLines.append(GitDiffLine(kind: .context, oldLineNumber: oldLine, newLineNumber: newLine, text: String(raw.dropFirst())))
                    oldLine += 1
                    newLine += 1
                } else if raw.hasPrefix("\\ ") {
                    parsedLineCount += 1
                    hunkLines.append(GitDiffLine(kind: .noNewline, oldLineNumber: nil, newLineNumber: nil, text: raw))
                } else if raw.isEmpty {
                    parsedLineCount += 1
                    hunkLines.append(GitDiffLine(kind: .context, oldLineNumber: oldLine, newLineNumber: newLine, text: ""))
                    oldLine += 1
                    newLine += 1
                }
            }
            hunks.append(GitDiffHunk(header: line, oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount, lines: hunkLines))
        }

        if truncatedFile {
            notice = "Le diff est limité à \(maxLinesPerFile) lignes pour rester fluide."
        } else if isBinary {
            notice = "Le fichier binaire a changé."
        } else if hunks.isEmpty {
            switch inferredStatus {
            case .renamed: notice = "Le fichier est renommé sans modification du contenu."
            case .copied: notice = "Le fichier est copié sans modification du contenu."
            case .added: notice = "Un fichier vide est ajouté."
            case .deleted: notice = "Un fichier vide est supprimé."
            default: notice = "Le mode ou les métadonnées du fichier ont changé."
            }
        }

        let entry = entryByPath[resolvedPath]
        let status = entry?.status(for: scope) ?? inferredStatus
        let hasStaged = entry?.hasStagedChanges ?? (scope == .staged)
        let hasUnstaged = entry?.hasUnstagedChanges ?? (scope != .staged)

        return GitDiffFile(
            path: resolvedPath,
            oldPath: resolvedOldPath ?? entry?.oldPath,
            status: status,
            hasStaged: hasStaged,
            hasUnstaged: hasUnstaged,
            isBinary: isBinary,
            additions: additions,
            deletions: deletions,
            hunks: hunks,
            rawDiff: lines.joined(separator: "\n"),
            notice: notice
        )
    }

    public static func makeUntrackedFileDiff(path: String, data: Data?, fileSize: Int64? = nil, maxBytes: Int = maxUntrackedFileBytes) -> GitDiffFile {
        if let fileSize, fileSize > Int64(maxBytes) {
            let formatted = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
            return GitDiffFile(
                path: path,
                oldPath: nil,
                status: .untracked,
                hasStaged: false,
                hasUnstaged: true,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: "Ce fichier non suivi pèse \(formatted), ce qui est trop pour l’afficher ici."
            )
        }
        guard let data else {
            return GitDiffFile(
                path: path,
                oldPath: nil,
                status: .untracked,
                hasStaged: false,
                hasUnstaged: true,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: "Ce fichier non suivi n’a pas pu être lu."
            )
        }
        if data.isEmpty {
            return GitDiffFile(
                path: path,
                oldPath: nil,
                status: .untracked,
                hasStaged: false,
                hasUnstaged: true,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "diff --git a/\(path) b/\(path)\nnew file mode 100644\n",
                notice: "Ce nouveau fichier non suivi est vide."
            )
        }
        let sample = data.prefix(8192)
        if sample.contains(0) || String(data: data, encoding: .utf8) == nil {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            return GitDiffFile(
                path: path,
                oldPath: nil,
                status: .untracked,
                hasStaged: false,
                hasUnstaged: true,
                isBinary: true,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: "Fichier binaire non suivi (\(formatted))."
            )
        }
        let text = String(decoding: data, as: UTF8.self)
        let rawLines = splitLinesPreservingOrder(text)
        let total = rawLines.count
        let visible = rawLines.prefix(maxLinesPerFile)
        var diffLines: [GitDiffLine] = []
        diffLines.reserveCapacity(visible.count + 1)
        for (idx, line) in visible.enumerated() {
            diffLines.append(GitDiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: idx + 1, text: line))
        }
        if !text.hasSuffix("\n") {
            diffLines.append(GitDiffLine(kind: .noNewline, oldLineNumber: nil, newLineNumber: nil, text: "\\ No newline at end of file"))
        }
        let header = "@@ -0,0 +1,\(total) @@"
        let hunk = GitDiffHunk(header: header, oldStart: 0, oldCount: 0, newStart: 1, newCount: total, lines: diffLines)
        let rawDiffLines = ["diff --git a/\(path) b/\(path)", "new file mode 100644", "--- /dev/null", "+++ b/\(path)", header]
            + visible.map { "+\($0)" }
        let notice = total > maxLinesPerFile ? "Le diff est limité à \(maxLinesPerFile) lignes pour rester fluide." : nil
        return GitDiffFile(
            path: path,
            oldPath: nil,
            status: .untracked,
            hasStaged: false,
            hasUnstaged: true,
            isBinary: false,
            additions: total,
            deletions: 0,
            hunks: [hunk],
            rawDiff: rawDiffLines.joined(separator: "\n"),
            notice: notice
        )
    }

    /// Converts files into side-by-side split rows where adjacent deletion/addition runs
    /// are paired line-by-line with intraline diff highlights.
    public static func splitRows(for files: [GitDiffFile], includeFileHeaders: Bool) -> [GitSplitDiffRow] {
        var rows: [GitSplitDiffRow] = []
        for file in files {
            if includeFileHeaders {
                rows.append(GitSplitDiffRow(kind: .fileHeader(file)))
            }
            if file.hunks.isEmpty, let notice = file.notice {
                rows.append(GitSplitDiffRow(kind: .notice(notice)))
                continue
            }
            for hunk in file.hunks {
                rows.append(GitSplitDiffRow(kind: .hunkHeader(hunk.header)))
                var index = 0
                let lines = hunk.lines
                while index < lines.count {
                    let line = lines[index]
                    switch line.kind {
                    case .context:
                        rows.append(GitSplitDiffRow(kind: .pair(left: line, right: line, leftSpans: [], rightSpans: [])))
                        index += 1
                    case .noNewline:
                        rows.append(GitSplitDiffRow(kind: .notice(line.text)))
                        index += 1
                    case .deletion, .addition:
                        var dels: [GitDiffLine] = []
                        var adds: [GitDiffLine] = []
                        while index < lines.count, lines[index].kind == .deletion {
                            dels.append(lines[index]); index += 1
                        }
                        while index < lines.count, lines[index].kind == .addition {
                            adds.append(lines[index]); index += 1
                        }
                        let count = max(dels.count, adds.count)
                        for offset in 0..<count {
                            let left = offset < dels.count ? dels[offset] : nil
                            let right = offset < adds.count ? adds[offset] : nil
                            if let left, let right {
                                let spans = intralineSpans(old: left.text, new: right.text)
                                rows.append(GitSplitDiffRow(kind: .pair(left: left, right: right, leftSpans: spans.old, rightSpans: spans.new)))
                            } else {
                                rows.append(GitSplitDiffRow(kind: .pair(left: left, right: right, leftSpans: [], rightSpans: [])))
                            }
                        }
                    }
                }
            }
            if !file.hunks.isEmpty, let notice = file.notice {
                rows.append(GitSplitDiffRow(kind: .notice(notice)))
            }
        }
        return rows
    }

    /// Computes UTF-16 ranges highlighting the changed middle region between a paired deletion
    /// and addition line, skipping highlights when lines are unrelated or huge.
    public static func intralineSpans(old: String, new: String) -> (old: [NSRange], new: [NSRange]) {
        guard old != new, !old.isEmpty, !new.isEmpty else { return ([], []) }
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)
        guard oldUnits.count <= 2000, newUnits.count <= 2000 else { return ([], []) }

        var prefix = 0
        let minCount = min(oldUnits.count, newUnits.count)
        while prefix < minCount, oldUnits[prefix] == newUnits[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minCount - prefix),
              oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] {
            suffix += 1
        }

        let oldChanged = oldUnits.count - prefix - suffix
        let newChanged = newUnits.count - prefix - suffix
        let unchanged = prefix + suffix
        // If nearly the whole line changed with almost no common context, full-row tint is clearer.
        guard unchanged >= 2 || (oldChanged < oldUnits.count && newChanged < newUnits.count && unchanged > 0) else {
            return ([], [])
        }
        let oldSpans = oldChanged > 0 ? [NSRange(location: prefix, length: oldChanged)] : []
        let newSpans = newChanged > 0 ? [NSRange(location: prefix, length: newChanged)] : []
        return (oldSpans, newSpans)
    }

    private static func splitLinesPreservingOrder(_ text: String) -> [String] {
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            if let newline = text[start...].firstIndex(of: "\n") {
                var end = newline
                if end > start, text[text.index(before: end)] == "\r" {
                    end = text.index(before: end)
                }
                result.append(String(text[start..<end]))
                start = text.index(after: newline)
            } else {
                var end = text.endIndex
                if end > start, text[text.index(before: end)] == "\r" {
                    end = text.index(before: end)
                }
                result.append(String(text[start..<end]))
                break
            }
        }
        return result
    }

    private static func stripHeaderTrailingTab(_ raw: String) -> String {
        if raw.hasPrefix("\"") {
            var escaped = false
            var idx = raw.index(after: raw.startIndex)
            while idx < raw.endIndex {
                let ch = raw[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    return String(raw[...idx])
                }
                idx = raw.index(after: idx)
            }
            return raw
        }
        if let tab = raw.firstIndex(of: "\t") {
            return String(raw[..<tab])
        }
        return raw
    }

    private static func parseDiffHeaderPaths(_ header: String) -> (String?, String?) {
        let rest = String(header.dropFirst("diff --git ".count))
        // Fast exact check for symmetric unquoted "a/<path> b/<path>" so paths containing " b/" parse unambiguously.
        if rest.hasPrefix("a/"), !rest.hasSuffix("\""), rest.count >= 5, (rest.count - 1) % 2 == 0 {
            let half = (rest.count - 1) / 2
            let sepIdx = rest.index(rest.startIndex, offsetBy: half)
            if rest[sepIdx] == " " {
                let left = String(rest[..<sepIdx])
                let right = String(rest[rest.index(after: sepIdx)...])
                if left.hasPrefix("a/"), right.hasPrefix("b/"), left.dropFirst(2) == right.dropFirst(2) {
                    let path = String(left.dropFirst(2))
                    return (path, path)
                }
            }
        }
        // Quoted left token (followed by quoted or unquoted right token).
        if rest.hasPrefix("\"") {
            if let closeEnd = closingQuoteEndIndex(in: rest), closeEnd < rest.endIndex, rest[closeEnd] == " " {
                let leftRaw = String(rest[..<closeEnd])
                let rightRaw = String(rest[rest.index(after: closeEnd)...])
                return (
                    stripDiffPrefix(unquoteIfNeeded(leftRaw), prefix: "a/"),
                    stripDiffPrefix(unquoteIfNeeded(rightRaw), prefix: "b/")
                )
            }
        }
        // Unquoted left token followed by quoted right token: `a/old path "b/new\tpath"`.
        if rest.hasSuffix("\""), let range = rest.range(of: " \"b/", options: .backwards) {
            let leftRaw = String(rest[..<range.lowerBound])
            let rightRaw = String(rest[rest.index(after: range.lowerBound)...])
            return (
                stripDiffPrefix(unquoteIfNeeded(leftRaw), prefix: "a/"),
                stripDiffPrefix(unquoteIfNeeded(rightRaw), prefix: "b/")
            )
        }
        // Scan for " b/" boundary; subsequent --- / +++ / rename headers override if ambiguous.
        if let range = rest.range(of: " b/", options: .backwards) {
            let left = String(rest[..<range.lowerBound])
            let right = String(rest[rest.index(after: range.lowerBound)...])
            return (stripDiffPrefix(unquoteIfNeeded(left), prefix: "a/"), stripDiffPrefix(unquoteIfNeeded(right), prefix: "b/"))
        }
        return (nil, nil)
    }

    private static func closingQuoteEndIndex(in text: String) -> String.Index? {
        guard text.hasPrefix("\"") else { return nil }
        var escaped = false
        var idx = text.index(after: text.startIndex)
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                return text.index(after: idx)
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func stripDiffPrefix(_ value: String, prefix: String) -> String {
        value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
    }

    private static func unquoteIfNeeded(_ value: String) -> String {
        guard value.count >= 2, value.first == "\"", value.last == "\"" else { return value }
        let inner = value.dropFirst().dropLast()
        var bytes: [UInt8] = []
        var index = inner.startIndex
        while index < inner.endIndex {
            let ch = inner[index]
            if ch == "\\", inner.index(after: index) < inner.endIndex {
                let next = inner.index(after: index)
                let escaped = inner[next]
                switch escaped {
                case "n": bytes.append(0x0a); index = inner.index(after: next)
                case "t": bytes.append(0x09); index = inner.index(after: next)
                case "r": bytes.append(0x0d); index = inner.index(after: next)
                case "\"": bytes.append(0x22); index = inner.index(after: next)
                case "\\": bytes.append(0x5c); index = inner.index(after: next)
                case "0"..."7":
                    var octEnd = next
                    var count = 0
                    while octEnd < inner.endIndex, count < 3, ("0"..."7").contains(inner[octEnd]) {
                        octEnd = inner.index(after: octEnd)
                        count += 1
                    }
                    if let byte = UInt8(String(inner[next..<octEnd]), radix: 8) {
                        bytes.append(byte)
                    }
                    index = octEnd
                default:
                    bytes.append(contentsOf: String(escaped).utf8)
                    index = inner.index(after: next)
                }
            } else {
                bytes.append(contentsOf: String(ch).utf8)
                index = inner.index(after: index)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func parseHunkHeader(_ header: String, combined: Bool = false) -> (Int, Int, Int, Int, Int) {
        if combined, header.hasPrefix("@@@ ") {
            let atCount = header.prefix { $0 == "@" }.count
            let startOffset = min(header.count, atCount + 1)
            let searchStart = header.index(header.startIndex, offsetBy: startOffset)
            let closing = " " + String(repeating: "@", count: atCount)
            guard let end = header.range(of: closing, range: searchStart..<header.endIndex) else {
                return (1, 0, 1, 0, max(2, atCount - 1))
            }
            let tokens = header[searchStart..<end.lowerBound].split(separator: " ")
            let old = tokens.first(where: { $0.hasPrefix("-") }).map { parseRangeToken($0.dropFirst()) } ?? (1, 0)
            let new = tokens.last(where: { $0.hasPrefix("+") }).map { parseRangeToken($0.dropFirst()) } ?? (1, 0)
            return (old.0, old.1, new.0, new.1, max(2, atCount - 1))
        }
        // Matches: @@ -oldStart[,oldCount] +newStart[,newCount] @@
        guard let end = header.range(of: " @@", range: header.index(header.startIndex, offsetBy: 3)..<header.endIndex) else {
            return (1, 0, 1, 0, 1)
        }
        let rangePart = header[header.index(header.startIndex, offsetBy: 3)..<end.lowerBound]
        let tokens = rangePart.split(separator: " ")
        guard tokens.count >= 2 else { return (1, 0, 1, 0, 1) }
        let old = parseRangeToken(tokens[0].dropFirst())
        let new = parseRangeToken(tokens[1].dropFirst())
        return (old.0, old.1, new.0, new.1, 1)
    }

    private static func parseRangeToken(_ token: Substring) -> (Int, Int) {
        if let comma = token.firstIndex(of: ",") {
            let start = Int(token[..<comma]) ?? 1
            let count = Int(token[token.index(after: comma)...]) ?? 1
            return (start, count)
        }
        return (Int(token) ?? 1, 1)
    }
}
