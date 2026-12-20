import Foundation
import XCTest
@testable import CodeToolsModule

final class CodeToolsModuleTests: XCTestCase {
    func testGitDiffParserParsesUnifiedHunksAndSplitRows() {
        let patch = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 1111111..2222222 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,3 +1,3 @@
         import Foundation
        -let mode = "monolith"
        +let mode = "modular"
         print(mode)
        """
        let parsed = GitDiffParser.parseUnifiedDiff(patch)
        XCTAssertEqual(parsed.count, 1)
        let hunks = parsed[0].hunks
        XCTAssertEqual(hunks.count, 1)
        XCTAssertTrue(hunks[0].lines.contains { $0.kind == .addition && $0.text.contains("modular") })
        XCTAssertTrue(hunks[0].lines.contains { $0.kind == .deletion && $0.text.contains("monolith") })
    }

    func testFileExplorerFileSystemLocalCRUD() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-codetools-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let fs = FileExplorerFileSystem(connection: nil)
        let createdPath = try fs.create(in: root.path, name: "hello.swift", directory: false)
        let initialFile = try fs.read(createdPath)
        XCTAssertTrue(initialFile.data.isEmpty)

        let entries = try fs.list(root.path)
        XCTAssertEqual(entries.map(\.name), ["hello.swift"])
    }
}
