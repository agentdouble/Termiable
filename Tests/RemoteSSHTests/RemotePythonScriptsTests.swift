import Foundation
import XCTest
@testable import RemoteSSH

final class RemotePythonScriptsTests: XCTestCase {
    func testAllBundledRPCPythonScriptsExistAndCompileWithPython3() throws {
        let expected = [
            "fs.py",
            "git_diff.py",
            "worktree_archive.py",
            "kanban_bridge.py",
            "sf_activity.py",
            "sf_settings.py",
        ]
        for filename in expected {
            let source = RemotePythonScripts.source(named: filename)
            XCTAssertFalse(source.isEmpty, "Expected non-empty source for \(filename)")

            _ = try RemoteExecution.runProcess(
                executableURL: URL(fileURLWithPath: "/usr/bin/env"),
                arguments: [
                    "python3",
                    "-c",
                    "import sys; compile(sys.stdin.read(), sys.argv[1], 'exec')",
                    filename,
                ],
                timeout: 10,
                input: Data(source.utf8)
            )
        }
    }
}
