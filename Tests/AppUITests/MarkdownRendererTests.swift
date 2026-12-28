import AppKit
import XCTest
@testable import AppUI

final class MarkdownRendererTests: XCTestCase {
    func testMarkdownRendererFormatsHeadingsCodeBlocksAndLinks() {
        let md = """
        # Architecture modulaire

        Un paragraphe avec `code inline` et un [lien web](https://example.com/docs).

        ```swift
        public struct ModuleConfig {
            let enabled = true
        }
        ```
        """
        let rendered = MarkdownRenderer.render(
            md,
            style: MarkdownRenderer.Style(baseFontSize: 13.5, treatFirstLineAsTitle: false, allowFileLinks: true)
        )
        XCTAssertTrue(rendered.string.contains("Architecture modulaire"))
        XCTAssertTrue(rendered.string.contains("code inline"))
        XCTAssertTrue(rendered.string.contains("ModuleConfig"))

        var foundLink: URL?
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let url = value as? URL { foundLink = url }
        }
        XCTAssertEqual(foundLink, URL(string: "https://example.com/docs"))
    }

    func testShellQuoteEscapesSingleQuotesAndMetacharacters() {
        let quoted = ShellQuote.command(["python3", "-c", "print('hello $USER')"])
        XCTAssertEqual(quoted, "'python3' '-c' 'print('\\''hello $USER'\\'')'")
    }

    func testTerminalLinksWebURLValidation() {
        XCTAssertEqual(TerminalLinks.webURL("https://github.com/agentdouble/termia"), URL(string: "https://github.com/agentdouble/termia"))
        XCTAssertNil(TerminalLinks.webURL("javascript:alert(1)"))
        XCTAssertNil(TerminalLinks.webURL("file:///etc/passwd"))
    }

    func testMarkdownRendererResolvesExistingLocalFileLinksIncludingSpaces() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-link-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let appBundle = dir.appendingPathComponent("Termiable Dev.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
        let missingPath = dir.appendingPathComponent("missing.png").path

        let md = "Ouvre [Termiable Dev](<\(appBundle.path)>) ou [Absent](\(missingPath))."
        let rendered = MarkdownRenderer.render(
            md,
            style: MarkdownRenderer.Style(baseFontSize: 13.5, treatFirstLineAsTitle: false, allowFileLinks: true)
        )
        var links: [URL] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let url = value as? URL { links.append(url) }
        }
        XCTAssertEqual(links, [appBundle.standardizedFileURL])
    }
}
