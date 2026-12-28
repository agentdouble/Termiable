import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

/// Remote session descriptors let another Mimpli installation discover the same running PTYs.
/// Agent histories and authentication files are never transferred.
public enum RemoteSessionCatalog {
    public struct Entry: Codable {
        public let projectPath: String
        public let paneIDs: [UUID]
        public let session: SessionRecord
    }

    public static func encode(_ record: SessionRecord, projectPath: String) throws -> Data {
        try JSONEncoder().encode(Entry(projectPath: projectPath,
            paneIDs: record.remoteTabs?.flatMap { $0.layout.paneIDs } ?? [record.id], session: record))
    }

    public static func publish(_ connection: SSHConnection, id: UUID, data: Data) throws {
        if RemoteExecution.isWindows(connection) { return }
        let script = """
        import base64, os, sys
        root = os.path.expanduser('~/.local/share/termish/catalog')
        os.makedirs(root, mode=0o700, exist_ok=True)
        path = os.path.join(root, sys.argv[1] + '.json')
        temporary = path + '.tmp-' + str(os.getpid())
        with open(temporary, 'wb') as f: f.write(base64.b64decode(sys.argv[2]))
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
        """
        _ = try RemoteExecution.run(connection, command: ShellQuote.command([
            "python3", "-c", script, id.uuidString.lowercased(), data.base64EncodedString()]))
    }

    public static func sessions(_ connection: SSHConnection, projectPath: String) throws -> [SessionRecord] {
        if try RemoteExecution.resolvePlatform(connection) == .windows { return [] }
        let script = """
        import glob, json, os, subprocess, sys, uuid
        found = []
        for path in glob.glob(os.path.expanduser('~/.local/share/termish/catalog/*.json')):
            try:
                row = json.load(open(path))
                if row.get('projectPath') != sys.argv[1]: continue
                panes = [str(uuid.UUID(p)) for p in row['paneIDs']]
                if any(subprocess.run(['tmux', '-L', 'termish', 'has-session', '-t', 'termish-' + p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0 for p in panes):
                    found.append(row)
            except (OSError, ValueError, KeyError, TypeError): continue
        print(json.dumps(found))
        """
        return try JSONDecoder().decode([Entry].self, from: RemoteExecution.run(connection,
            command: ShellQuote.command(["python3", "-c", script, projectPath]))).map(\.session)
    }

    public static func remove(_ connection: SSHConnection, id: UUID) throws {
        if RemoteExecution.isWindows(connection) { return }
        _ = try RemoteExecution.run(connection, command: "rm -f \"$HOME/.local/share/termish/catalog/" + id.uuidString.lowercased() + ".json\"")
    }
}
