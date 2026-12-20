import XCTest
@testable import SpacesModule
import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel

final class WorktreeArchiveRemoteTests: XCTestCase {
    func testLiveSSHArchiveAndEmptyKeepFilesAndTheBranch() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TERMISH_TEST_SSH_HOST"] else {
            throw XCTSkip("Set TERMISH_TEST_SSH_HOST for the live SSH archive test.")
        }
        let connection = try SSHConnection(name: "Archive test", host: host, user: env["TERMISH_TEST_SSH_USER"] ?? "",
            identityFile: env["TERMISH_TEST_SSH_KEY"] ?? "").validated()
        let setup = """
        import os, subprocess, tempfile
        root = tempfile.mkdtemp(prefix='mimpli-archive-test-')
        subprocess.check_call(['git', '-C', root, 'init', '-q', '-b', 'dev'])
        with open(os.path.join(root, 'tracked'), 'w') as f: f.write('initial')
        subprocess.check_call(['git', '-C', root, 'add', '.'])
        subprocess.check_call(['git', '-C', root, '-c', 'commit.gpgsign=false', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'Fixture'])
        print(root)
        """
        let root = String(decoding: try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", setup])), as: UTF8.self).trimmingCharacters(in: .newlines)
        let creation = try RemoteExecution.createWorktree(connection, projectPath: root, projectID: UUID(), sessionID: UUID())
        let entry = ArchivedWorktree(id: UUID(), name: "SSH archive fixture", workspace: creation.workspace,
                                    connectionID: connection.id, archivedAt: Date())
        let archive = WorktreeArchive(root: FileManager.default.temporaryDirectory)
        let destination = entry.destination(under: archive.root).path
        defer {
            let cleanup = """
            import os, shutil, subprocess, sys
            root, original, archive = sys.argv[1:]
            if not os.path.basename(root).startswith('mimpli-archive-test-'): raise SystemExit('Invalid fixture root')
            for path in (original, archive):
                if os.path.isdir(path): subprocess.run(['git', '-C', root, 'worktree', 'remove', '--force', '--', path], check=True)
                try: os.rmdir(os.path.dirname(path))
                except OSError: pass
            shutil.rmtree(root)
            """
            _ = try? RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", cleanup, root, creation.workspace.rootPath, destination]))
        }
        let write = "import os,sys; open(os.path.join(sys.argv[1], 'tracked'), 'w').write('remote changes'); open(os.path.join(sys.argv[1], 'untracked'), 'w').write('retained')"
        _ = try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", write, entry.workspace.rootPath]))
        let info = archive.inspect(entry, references: [], connection: connection)
        XCTAssertNil(info.issue)
        guard info.canRemove else { throw RemoteFailure(info.issue ?? "The remote archive was not created.") }
        XCTAssertTrue(info.hasChanges)
        let read = "import os,sys; print(open(os.path.join(sys.argv[1], 'tracked')).read()); print(open(os.path.join(sys.argv[1], 'untracked')).read())"
        let output = try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", read, destination]))
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "remote changes\nretained\n")
        try archive.remove(entry, references: [], connection: connection)
        let branch = try RemoteExecution.run(connection, command: ShellQuote.command(["git", "-C", root, "rev-parse", "refs/heads/" + entry.workspace.branch]))
        XCTAssertEqual(String(decoding: branch, as: UTF8.self).trimmingCharacters(in: .newlines), entry.workspace.baseCommit)
        XCTAssertTrue(archive.inspect(entry, references: [], connection: connection).canRemove)
    }
}
