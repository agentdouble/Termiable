import Foundation
import XCTest
@testable import Termia
@testable import CodeToolsModule

final class FileExplorerSSHTests: XCTestCase {
    func testLiveRemoteFilesAndTerminalDirectories() throws {
        guard let host = ProcessInfo.processInfo.environment["TERMISH_TEST_SSH_HOST"] else {
            throw XCTSkip("Set TERMISH_TEST_SSH_HOST to test Explorer on its SSH machine.")
        }
        let connection = try SSHConnection(name: "Explorer test", host: host,
            user: ProcessInfo.processInfo.environment["TERMISH_TEST_SSH_USER"] ?? "",
            identityFile: ProcessInfo.processInfo.environment["TERMISH_TEST_SSH_KEY"] ?? "").validated()
        let fs = FileExplorerFileSystem(connection: connection)
        let setup = "import tempfile,os; print(os.path.realpath(tempfile.mkdtemp(prefix='mimpli-explorer-test-')))"
        let root = String(decoding: try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", setup])), as: UTF8.self).trimmingCharacters(in: .newlines)
        let pane = UUID()
        let session = "termish-" + pane.uuidString.lowercased()
        defer {
            let cleanup = "import os,shutil,sys; p=sys.argv[1]; assert os.path.basename(p).startswith('mimpli-explorer-test-'); shutil.rmtree(p)"
            _ = try? RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", cleanup, root]))
            _ = try? RemoteExecution.run(connection, command: ShellQuote.command(["tmux", "-L", "termish", "kill-session", "-t", session]))
        }
        let folder = try fs.create(in: root, name: "folder ' $ `literal`", directory: true)
        let path = try fs.create(in: root, name: ".test ' $literal.txt", directory: false)
        XCTAssertEqual(try fs.list(root).map(\.path), [folder, path])
        let original = try fs.read(path)
        let bytes = Data(String(repeating: "é remote text\n", count: 25_000).utf8)
        try fs.write(path, data: bytes, expected: original.fingerprint)
        XCTAssertEqual(try fs.read(path).data, bytes, "SSH saves stream data through stdin, beyond argv limits")
        XCTAssertThrowsError(try fs.write(path, data: Data("stale".utf8), expected: original.fingerprint))
        let destination = URL(fileURLWithPath: folder).appendingPathComponent("renamed.txt").path
        try fs.move(path, to: destination)
        XCTAssertEqual(try fs.list(folder).map(\.path), [destination])
        let missing = root + "/missing"
        let listings = try fs.listDirectories([root, missing, folder])
        XCTAssertEqual(try listings[0].get().map(\.path), [folder])
        XCTAssertThrowsError(try listings[1].get())
        XCTAssertEqual(try listings[2].get().map(\.path), [destination])
        XCTAssertThrowsError(try fs.create(in: folder, name: "renamed.txt", directory: false))
        _ = try RemoteExecution.run(connection, command: ShellQuote.command(["tmux", "-L", "termish", "new-session", "-d", "-s", session, "-c", folder]))
        XCTAssertEqual(try fs.remoteDirectories(panes: [pane], fallback: root), [folder])
    }
}
