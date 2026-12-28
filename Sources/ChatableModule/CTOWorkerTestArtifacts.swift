import AppUI
import Foundation

// MARK: - CTO Worker Test Artifacts Models

/// A clickable link attached to a CTO worker so the user can test the feature in one click
/// (preview/local web URL, commit/PR URL, built `.app` bundle, or local deliverable file).
public struct CTOWorkerLink: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    /// Web URL (`https://...`, `http://...`), `file://...`, or local filesystem path.
    public var target: String

    public init(id: UUID = UUID(), title: String, target: String) {
        self.id = id
        self.title = title
        self.target = target
    }

    /// Resolves `target` into a concrete `URL` compatible with `NSWorkspace.shared.open`.
    public var resolvedURL: URL? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let web = TerminalLinks.webURL(trimmed) {
            return web
        }
        if let parsed = TerminalLinks.target(trimmed) {
            return parsed
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        return nil
    }

    public var isFileTarget: Bool {
        resolvedURL?.isFileURL == true
    }

    public var symbolName: String {
        guard let url = resolvedURL else { return "link" }
        if url.isFileURL {
            return url.pathExtension.lowercased() == "app" ? "app.badge.checkmark" : "doc"
        }
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        if host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0" || host.hasSuffix(".local") {
            return "play.circle"
        }
        if (host.contains("github.com") || host.contains("gitlab.com")),
           (path.contains("/pull/") || path.contains("/merge_requests/") || path.contains("/commit/")) {
            return "arrow.triangle.branch"
        }
        return "safari"
    }

    public func toControlDictionary() -> [String: Any] {
        [
            "title": title,
            "target": target,
            "is_file": isFileTarget,
        ]
    }
}

/// A local screenshot image produced by a CTO worker as visual verification proof.
public struct CTOWorkerScreenshot: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var path: String
    public var title: String?

    public init(id: UUID = UUID(), path: String, title: String? = nil) {
        self.id = id
        self.path = path
        self.title = title
    }

    public var fileURL: URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    }

    public var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return fileURL.lastPathComponent
    }

    public func toControlDictionary() -> [String: Any] {
        var dict: [String: Any] = ["path": path]
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            dict["title"] = title
        }
        return dict
    }
}

/// Result of automatically extracting testable links and screenshots from a worker turn output.
public struct CTOWorkerExtractedArtifacts: Equatable, Sendable {
    public var links: [CTOWorkerLink]
    public var screenshots: [CTOWorkerScreenshot]

    public init(links: [CTOWorkerLink] = [], screenshots: [CTOWorkerScreenshot] = []) {
        self.links = links
        self.screenshots = screenshots
    }

    public var isEmpty: Bool {
        links.isEmpty && screenshots.isEmpty
    }
}

// MARK: - Automatic Artifact Extraction

public enum CTOWorkerArtifactsExtractor {
    public static let screenshotExtensions: Set<String> = ["png", "jpg", "jpeg", "webp"]
    public static let relevantLocalLinkExtensions: Set<String> = [
        "app", "dmg", "pkg", "html", "htm", "pdf",
        "mp4", "mov", "webm", "svg", "zip", "ipa", "apk",
        "csv", "xlsx", "docx", "pptx",
    ]
    public static let maxLinks = 8
    public static let maxScreenshots = 6

    /// Extracts clickable links (web URLs, markdown links, `.app` bundles, relevant existing local files)
    /// and existing local screenshots (`.png`, `.jpg`, `.jpeg`, `.webp`) from a worker's final response.
    public static func extract(
        from text: String,
        workingDirectory: String? = nil,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> CTOWorkerExtractedArtifacts {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return CTOWorkerExtractedArtifacts() }

        var links: [CTOWorkerLink] = []
        var screenshots: [CTOWorkerScreenshot] = []

        // 1. Optional structured ```cto-artifacts``` JSON blocks (highest priority)
        let structured = parseStructuredBlocks(from: trimmed, workingDirectory: workingDirectory, fileExists: fileExists)
        links.append(contentsOf: structured.links)
        screenshots.append(contentsOf: structured.screenshots)

        // Strip fenced code blocks before scanning prose so code snippets and cto-action blocks do not pollute proof items.
        let prose = strippingFencedCodeBlocks(trimmed)

        // 2. Markdown images: ![alt](path)
        let (afterImages, imageScreenshots) = extractMarkdownImages(
            from: prose,
            workingDirectory: workingDirectory,
            fileExists: fileExists
        )
        screenshots.append(contentsOf: imageScreenshots)

        // 3. Markdown links: [label](destination)
        let (afterLinks, mdLinks, mdScreenshots) = extractMarkdownLinks(
            from: afterImages,
            workingDirectory: workingDirectory,
            fileExists: fileExists
        )
        links.append(contentsOf: mdLinks)
        screenshots.append(contentsOf: mdScreenshots)

        // 4. Bare web URLs (http:// and https://)
        links.append(contentsOf: extractBareWebURLs(from: afterLinks))

        // 5. Local file paths (backticked spans, file:// URLs, bare paths, and spaced .app/image paths)
        let local = extractLocalPaths(
            from: afterLinks,
            workingDirectory: workingDirectory,
            fileExists: fileExists
        )
        links.append(contentsOf: local.links)
        screenshots.append(contentsOf: local.screenshots)

        return CTOWorkerExtractedArtifacts(
            links: deduplicatedLinks(links),
            screenshots: deduplicatedScreenshots(screenshots)
        )
    }

    public static func deduplicatedLinks(_ input: [CTOWorkerLink]) -> [CTOWorkerLink] {
        var seen = Set<String>()
        var result: [CTOWorkerLink] = []
        for item in input {
            guard result.count < maxLinks else { break }
            guard let key = canonicalLinkKey(item.target) else { continue }
            guard seen.insert(key).inserted else { continue }
            result.append(item)
        }
        return result
    }

    public static func deduplicatedScreenshots(_ input: [CTOWorkerScreenshot]) -> [CTOWorkerScreenshot] {
        var seen = Set<String>()
        var result: [CTOWorkerScreenshot] = []
        for item in input {
            guard result.count < maxScreenshots else { break }
            let key = item.fileURL.path
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(item)
        }
        return result
    }

    // MARK: - Structured Blocks

    private static func parseStructuredBlocks(
        from markdown: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> CTOWorkerExtractedArtifacts {
        let pattern = #"```cto-(?:artifacts|proof)\s*\n([\s\S]*?)```"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return CTOWorkerExtractedArtifacts()
        }
        let ns = markdown as NSString
        let matches = regex.matches(in: markdown, range: NSRange(location: 0, length: ns.length))
        var links: [CTOWorkerLink] = []
        var screenshots: [CTOWorkerScreenshot] = []

        for match in matches where match.numberOfRanges >= 2 {
            let body = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = body.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            if let rawLinks = dict["links"] as? [Any] {
                for entry in rawLinks {
                    if let str = entry as? String {
                        appendStructuredLink(title: nil, rawTarget: str, workingDirectory: workingDirectory, fileExists: fileExists, links: &links, screenshots: &screenshots)
                    } else if let obj = entry as? [String: Any] {
                        let rawTarget = (obj["url"] as? String) ?? (obj["target"] as? String) ?? (obj["path"] as? String)
                        let title = (obj["title"] as? String) ?? (obj["label"] as? String)
                        if let rawTarget {
                            appendStructuredLink(title: title, rawTarget: rawTarget, workingDirectory: workingDirectory, fileExists: fileExists, links: &links, screenshots: &screenshots)
                        }
                    }
                }
            }

            if let rawShots = dict["screenshots"] as? [Any] {
                for entry in rawShots {
                    if let str = entry as? String {
                        if let resolved = resolveExistingLocalPath(str, workingDirectory: workingDirectory, fileExists: fileExists),
                           isScreenshotPath(resolved) {
                            screenshots.append(CTOWorkerScreenshot(path: resolved))
                        }
                    } else if let obj = entry as? [String: Any],
                              let rawPath = (obj["path"] as? String) ?? (obj["file"] as? String) {
                        if let resolved = resolveExistingLocalPath(rawPath, workingDirectory: workingDirectory, fileExists: fileExists),
                           isScreenshotPath(resolved) {
                            let title = ((obj["title"] as? String) ?? (obj["label"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                            screenshots.append(CTOWorkerScreenshot(path: resolved, title: title?.isEmpty == true ? nil : title))
                        }
                    }
                }
            }
        }

        return CTOWorkerExtractedArtifacts(links: links, screenshots: screenshots)
    }

    private static func appendStructuredLink(
        title: String?,
        rawTarget: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool,
        links: inout [CTOWorkerLink],
        screenshots: inout [CTOWorkerScreenshot]
    ) {
        let cleaned = cleanCandidateDestination(rawTarget)
        if let webURL = validWebURL(cleaned) {
            let resolvedTitle = cleanedTitle(title) ?? defaultTitle(for: webURL)
            links.append(CTOWorkerLink(title: resolvedTitle, target: webURL.absoluteString))
        } else if let localPath = resolveExistingLocalPath(cleaned, workingDirectory: workingDirectory, fileExists: fileExists) {
            if isScreenshotPath(localPath) {
                screenshots.append(CTOWorkerScreenshot(path: localPath, title: cleanedTitle(title)))
            } else {
                let resolvedTitle = cleanedTitle(title) ?? defaultTitle(forFilePath: localPath)
                links.append(CTOWorkerLink(title: resolvedTitle, target: localPath))
            }
        }
    }

    // MARK: - Markdown Images & Links

    private static func strippingFencedCodeBlocks(_ text: String) -> String {
        let pattern = #"```[^\n]*\n[\s\S]*?```|~~~[^\n]*\n[\s\S]*?~~~"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "\n")
    }

    private static func extractMarkdownImages(
        from text: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> (remaining: String, screenshots: [CTOWorkerScreenshot]) {
        let chars = Array(text)
        let count = chars.count
        var i = 0
        var remaining = ""
        var screenshots: [CTOWorkerScreenshot] = []

        while i < count {
            if chars[i] == "!", i + 1 < count, chars[i + 1] == "[",
               let parsed = parseMarkdownDestination(chars, bracketStart: i + 1) {
                let dest = cleanCandidateDestination(parsed.destination)
                if let localPath = resolveExistingLocalPath(dest, workingDirectory: workingDirectory, fileExists: fileExists),
                   isScreenshotPath(localPath) {
                    screenshots.append(CTOWorkerScreenshot(path: localPath, title: cleanedTitle(parsed.label)))
                }
                remaining.append(" ")
                i = parsed.nextIndex
                continue
            }
            remaining.append(chars[i])
            i += 1
        }
        return (remaining, screenshots)
    }

    private static func extractMarkdownLinks(
        from text: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> (remaining: String, links: [CTOWorkerLink], screenshots: [CTOWorkerScreenshot]) {
        let chars = Array(text)
        let count = chars.count
        var i = 0
        var remaining = ""
        var links: [CTOWorkerLink] = []
        var screenshots: [CTOWorkerScreenshot] = []

        while i < count {
            if chars[i] == "[", (i == 0 || chars[i - 1] != "!"),
               let parsed = parseMarkdownDestination(chars, bracketStart: i) {
                let dest = cleanCandidateDestination(parsed.destination)
                if let webURL = validWebURL(dest) {
                    let label = cleanedTitle(parsed.label, fallbackIfURL: webURL) ?? defaultTitle(for: webURL)
                    links.append(CTOWorkerLink(title: label, target: webURL.absoluteString))
                    remaining.append(" ")
                    i = parsed.nextIndex
                    continue
                }
                if let localPath = resolveExistingLocalPath(dest, workingDirectory: workingDirectory, fileExists: fileExists) {
                    if isScreenshotPath(localPath) {
                        screenshots.append(CTOWorkerScreenshot(path: localPath, title: cleanedTitle(parsed.label)))
                        remaining.append(" ")
                        i = parsed.nextIndex
                        continue
                    }
                    if isRelevantLocalLinkPath(localPath) {
                        let label = cleanedTitle(parsed.label) ?? defaultTitle(forFilePath: localPath)
                        links.append(CTOWorkerLink(title: label, target: localPath))
                        remaining.append(" ")
                        i = parsed.nextIndex
                        continue
                    }
                }
                // Non-testable link (e.g., source file reference `[Foo.swift](file:///.../Foo.swift#L10)`): consume destination so bare scanner doesn't re-match it.
                remaining.append(" ")
                i = parsed.nextIndex
                continue
            }
            remaining.append(chars[i])
            i += 1
        }
        return (remaining, links, screenshots)
    }

    /// Parses `[label](destination)` or `[label](<destination with spaces>)` starting at `[`.
    private static func parseMarkdownDestination(
        _ chars: [Character],
        bracketStart start: Int
    ) -> (label: String, destination: String, nextIndex: Int)? {
        let count = chars.count
        guard start < count, chars[start] == "[" else { return nil }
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
            } else if chars[j] == "\n" {
                return nil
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
                if chars[k] == "\n" { return nil }
                if chars[k] == ">" {
                    if k + 1 < count, chars[k + 1] == ")" {
                        let label = String(chars[(start + 1)..<closeBracket])
                        let dest = String(chars[(destStart + 1)..<k])
                        return (label, dest, k + 2)
                    }
                    return nil
                }
                k += 1
            }
            return nil
        }

        // Standard destination with balanced parentheses; allow spaces only if local path (starts with `/`, `~/`, `./`, `file://`).
        let prefix = String(chars[destStart..<min(count, destStart + 7)])
        let allowSpaces = prefix.hasPrefix("/") || prefix.hasPrefix("~/") || prefix.hasPrefix("./") || prefix.hasPrefix("file://")
        var parenDepth = 1
        var k = destStart
        while k < count {
            let ch = chars[k]
            if ch == "\n" { return nil }
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    let label = String(chars[(start + 1)..<closeBracket])
                    let dest = String(chars[destStart..<k]).trimmingCharacters(in: .whitespaces)
                    guard !dest.isEmpty else { return nil }
                    return (label, dest, k + 1)
                }
            } else if ch.isWhitespace && !allowSpaces && parenDepth == 1 {
                return nil
            }
            k += 1
        }
        return nil
    }

    // MARK: - Bare Web URLs

    private static func extractBareWebURLs(from text: String) -> [CTOWorkerLink] {
        let chars = Array(text)
        let count = chars.count
        var i = 0
        var links: [CTOWorkerLink] = []

        func matches(_ token: [Character], at pos: Int) -> Bool {
            guard pos + token.count <= count else { return false }
            for offset in 0..<token.count where chars[pos + offset] != token[offset] {
                return false
            }
            return true
        }

        let https = Array("https://")
        let http = Array("http://")

        while i < count {
            let isWeb = matches(https, at: i) || matches(http, at: i)
            if isWeb {
                let beforeOK = i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber)
                if beforeOK {
                    let end = scanBareURL(chars, from: i)
                    let raw = String(chars[i..<end])
                    if let url = validWebURL(raw) {
                        links.append(CTOWorkerLink(title: defaultTitle(for: url), target: url.absoluteString))
                    }
                    i = max(i + 1, end)
                    continue
                }
            }
            i += 1
        }
        return links
    }

    private static func scanBareURL(_ chars: [Character], from start: Int) -> Int {
        let count = chars.count
        var end = start
        var openParens = 0
        var openBrackets = 0
        while end < count {
            let ch = chars[end]
            if ch.isWhitespace || ch == "<" || ch == ">" || ch == "\"" || ch == "`" { break }
            if ch == "(" { openParens += 1 }
            else if ch == ")" {
                if openParens == 0 { break }
                openParens -= 1
            } else if ch == "[" { openBrackets += 1 }
            else if ch == "]" {
                if openBrackets == 0 { break }
                openBrackets -= 1
            }
            end += 1
        }
        let trailingPunct: Set<Character> = [".", ",", ";", ":", "!", "?", "'", "\"", "`", "}", "…"]
        while end > start && trailingPunct.contains(chars[end - 1]) {
            end -= 1
        }
        return end
    }

    // MARK: - Local Paths (Screenshots & .app / Deliverable Files)

    private static func extractLocalPaths(
        from text: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> CTOWorkerExtractedArtifacts {
        var links: [CTOWorkerLink] = []
        var screenshots: [CTOWorkerScreenshot] = []

        func consider(_ rawCandidate: String) {
            let cleaned = cleanCandidateLocalPath(rawCandidate)
            guard !cleaned.isEmpty else { return }
            guard let resolved = resolveExistingLocalPath(cleaned, workingDirectory: workingDirectory, fileExists: fileExists) else { return }
            if isScreenshotPath(resolved) {
                screenshots.append(CTOWorkerScreenshot(path: resolved))
            } else if isRelevantLocalLinkPath(resolved) {
                links.append(CTOWorkerLink(title: defaultTitle(forFilePath: resolved), target: resolved))
            }
        }

        var candidates: [(location: Int, raw: String)] = []

        // A. Backticked inline spans (supports spaces like `/Users/jeremy/dist/Termiable Dev.app`)
        if let tickRegex = try? NSRegularExpression(pattern: #"`([^`\n]+)`"#, options: []) {
            let ns = text as NSString
            for match in tickRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 2 {
                candidates.append((match.range.location, ns.substring(with: match.range(at: 1))))
            }
        }

        // B. file:// URLs
        if let fileURLRegex = try? NSRegularExpression(pattern: #"file://[^\s<>")'`]+"#, options: []) {
            let ns = text as NSString
            for match in fileURLRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                candidates.append((match.range.location, ns.substring(with: match.range)))
            }
        }

        // C. Bare local paths without spaces (absolute, ~/, ./, or relative with `/`)
        let tokenPattern = #"(?:(?:/|~/|\./)|[A-Za-z0-9._-]+/)[^\s<>()\[\]"`'\n]+"#
        if let tokenRegex = try? NSRegularExpression(pattern: tokenPattern, options: []) {
            let ns = text as NSString
            for match in tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                candidates.append((match.range.location, ns.substring(with: match.range)))
            }
        }

        // D. Unquoted absolute or ~/ paths containing spaces ending in .app or screenshot extensions (e.g., `/path/Termiable Dev.app`)
        let spacedPattern = #"(?:/|~/)(?:[^\n\r\t"'<>`()\[\]:;,])+?\.(?:app|png|jpg|jpeg|webp)(?=$|[\s.,;:!?)\]'"`])"#
        if let spacedRegex = try? NSRegularExpression(pattern: spacedPattern, options: [.caseInsensitive]) {
            let ns = text as NSString
            for match in spacedRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                candidates.append((match.range.location, ns.substring(with: match.range)))
            }
        }

        for item in candidates.sorted(by: { $0.location < $1.location }) {
            consider(item.raw)
        }

        return CTOWorkerExtractedArtifacts(links: links, screenshots: screenshots)
    }

    // MARK: - Helpers & Validation

    private static func cleanCandidateDestination(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("<") && value.hasSuffix(">") && value.count >= 2 {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    private static func cleanCandidateLocalPath(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadingTrim: Set<Character> = ["(", "[", "{", "<", "\"", "'", "`"]
        while let first = value.first, leadingTrim.contains(first) {
            value.removeFirst()
        }
        let trailingTrim: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", ">", "\"", "'", "`", "…"]
        while let last = value.last, trailingTrim.contains(last) {
            value.removeLast()
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validWebURL(_ raw: String) -> URL? {
        guard let url = TerminalLinks.webURL(raw) else { return nil }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        // Reject obvious placeholder hosts such as `http://...` or `https://<host>`
        if host.contains("...") || host.contains("<") || host.contains(">") { return nil }
        return url
    }

    private static func resolveExistingLocalPath(
        _ raw: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            return nil
        }

        var path: String
        if trimmed.lowercased().hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            path = url.path
        } else {
            // Strip optional `#L10` fragment if present in a markdown link
            if let hashIdx = trimmed.firstIndex(of: "#") {
                path = String(trimmed[..<hashIdx])
            } else {
                path = trimmed
            }
        }
        guard !path.isEmpty else { return nil }

        let resolved: String
        if path.hasPrefix("/") || path.hasPrefix("~") {
            let expanded = (path as NSString).expandingTildeInPath
            resolved = URL(fileURLWithPath: expanded).standardizedFileURL.path
        } else if let workingDirectory, !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let base = URL(fileURLWithPath: (workingDirectory as NSString).expandingTildeInPath)
            resolved = base.appendingPathComponent(path).standardizedFileURL.path
        } else {
            return nil
        }

        guard fileExists(resolved) else { return nil }
        return resolved
    }

    private static func isScreenshotPath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return screenshotExtensions.contains(ext)
    }

    private static func isRelevantLocalLinkPath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return relevantLocalLinkExtensions.contains(ext)
    }

    private static func canonicalLinkKey(_ target: String) -> String? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let web = TerminalLinks.webURL(trimmed) {
            guard var comps = URLComponents(url: web, resolvingAgainstBaseURL: false) else {
                return web.absoluteString.lowercased()
            }
            if let scheme = comps.scheme {
                comps.scheme = scheme.lowercased()
            }
            if let host = comps.host {
                comps.host = host.lowercased()
            }
            if comps.path.count > 1 && comps.path.hasSuffix("/") {
                comps.path = String(comps.path.dropLast())
            } else if comps.path == "/" {
                comps.path = ""
            }
            return comps.string ?? web.absoluteString.lowercased()
        }
        if trimmed.lowercased().hasPrefix("file://"), let fileURL = URL(string: trimmed), fileURL.isFileURL {
            return "file:" + fileURL.standardizedFileURL.path
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return "file:" + URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        return trimmed
    }

    private static func cleanedTitle(_ raw: String?, fallbackIfURL url: URL? = nil) -> String? {
        guard let raw else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        if let url, let labelURL = TerminalLinks.webURL(stripped),
           canonicalLinkKey(labelURL.absoluteString) == canonicalLinkKey(url.absoluteString) {
            return nil
        }
        return truncatedTitle(stripped)
    }

    private static func defaultTitle(for url: URL) -> String {
        let rawHost = url.host ?? url.absoluteString
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let pathSegments = url.pathComponents.filter { $0 != "/" }

        if host.contains("github.com") || host.contains("gitlab.com") {
            if let pullIdx = pathSegments.firstIndex(of: "pull"), pullIdx + 1 < pathSegments.count {
                return "PR #\(pathSegments[pullIdx + 1])"
            }
            if let mrIdx = pathSegments.firstIndex(of: "merge_requests"), mrIdx + 1 < pathSegments.count {
                return "MR !\(pathSegments[mrIdx + 1])"
            }
            if let commitIdx = pathSegments.firstIndex(of: "commit"), commitIdx + 1 < pathSegments.count {
                let sha = String(pathSegments[commitIdx + 1].prefix(7))
                return "Commit \(sha)"
            }
        }

        var display = host
        if let port = url.port {
            display += ":\(port)"
        }
        let path = url.path
        if !path.isEmpty && path != "/" {
            display += path
        }
        return truncatedTitle(display)
    }

    private static func defaultTitle(forFilePath path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return truncatedTitle(name.isEmpty ? path : name)
    }

    private static func truncatedTitle(_ title: String, limit: Int = 34) -> String {
        guard title.count > limit else { return title }
        return String(title.prefix(limit - 1)) + "…"
    }
}
