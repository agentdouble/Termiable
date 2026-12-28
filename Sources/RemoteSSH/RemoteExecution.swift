import AppUI
import Foundation

public struct RemoteFolder: Decodable {
    public struct Entry: Decodable {
        public let name: String
        public let path: String
    }
    public let path: String
    public let directories: [Entry]
}

/// Blocking operations run on a worker queue; the interactive terminal uses its own PTY.
public enum RemoteExecution {
    public static let pathSetup = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "

    public static func run(_ connection: SSHConnection, command: String, timeout: TimeInterval = 25, input: Data? = nil) throws -> Data {
        let connection = try connection.validated()
        return try runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: connection.arguments(interactive: false) + [pathSetup + command],
            timeout: timeout,
            input: input
        )
    }

    public static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = 25,
        input: Data? = nil,
        killGracePeriod: TimeInterval = SubprocessRunner.defaultKillGracePeriod,
        maxStdoutBytes: Int = SubprocessRunner.defaultMaxStdoutBytes,
        maxStderrBytes: Int = SubprocessRunner.defaultMaxStderrBytes
    ) throws -> Data {
        // A file avoids pipe deadlocks and argv limits when an editor saves over SSH.
        var inputURL: URL?
        var inputHandle: FileHandle?
        defer {
            try? inputHandle?.close()
            if let inputURL { try? FileManager.default.removeItem(at: inputURL) }
        }
        if let input {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-ssh-" + UUID().uuidString)
            inputURL = url
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            try input.write(to: url)
            inputHandle = try FileHandle(forReadingFrom: url)
        }

        let result: SubprocessRunner.Result
        do {
            result = try SubprocessRunner.run(
                executableURL: executableURL,
                arguments: arguments,
                standardInput: inputHandle ?? FileHandle.nullDevice,
                timeout: timeout,
                killGracePeriod: killGracePeriod,
                maxStdoutBytes: maxStdoutBytes,
                maxStderrBytes: maxStderrBytes,
                stdoutOverflow: .fail,
                stderrOverflow: .fail
            )
        } catch let error as SubprocessRunner.Failure {
            switch error {
            case .timedOut:
                throw RemoteFailure("La requête SSH a dépassé le délai. Vérifiez que la machine est en ligne.")
            case .outputExceededLimit:
                throw RemoteFailure("La sortie de la commande distante dépasse la taille autorisée.")
            case let .launchFailed(message):
                throw RemoteFailure(message.isEmpty ? "La commande distante n’a pas pu démarrer." : message)
            }
        }

        guard result.terminationStatus == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RemoteFailure(message.isEmpty ? "La commande distante a échoué (\(result.terminationStatus))." : message)
        }
        return result.stdout
    }

    public static func folders(_ connection: SSHConnection, at path: String) throws -> RemoteFolder {
        let script = """
        import json, os, sys
        path = os.path.realpath(os.path.expanduser(sys.argv[1]))
        if not os.path.isdir(path): raise SystemExit('The remote folder does not exist.')
        def safe_is_dir(entry):
            try: return entry.is_dir()
            except OSError: return False
        entries = sorted(({'name': e.name, 'path': e.path} for e in os.scandir(path) if safe_is_dir(e)), key=lambda e: e['name'].casefold())
        print(json.dumps({'path': path, 'directories': entries}))
        """
        return try JSONDecoder().decode(RemoteFolder.self, from: run(connection, command:
            ShellQuote.command(["python3", "-c", script, try SSHConnection.folderPath(path)])))
    }

    public static func createFolder(_ connection: SSHConnection, name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw ProjectDirectories.Failure.invalidName
        }
        let script = """
        import os, sys
        root = os.path.realpath(os.path.expanduser(sys.argv[1]))
        os.makedirs(root, exist_ok=True)
        path = os.path.join(root, sys.argv[2])
        os.mkdir(path)
        print(path)
        """
        return String(decoding: try run(connection, command: ShellQuote.command([
            "python3", "-c", script, connection.projectsRoot, name])), as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    public static func probe(_ connection: SSHConnection) throws -> String {
        let data = try run(connection, command: "printf '%s\\n' \"$(hostname)\"; command -v tmux >/dev/null && command -v python3 >/dev/null || { printf '%s\\n' 'Les sessions distantes nécessitent tmux et Python 3 sur cette machine.' >&2; exit 1; }")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func prepare(_ connection: SSHConnection, timeout: TimeInterval = 25) throws {
        let files = try RemoteSessionResources.files()
        let payload = try JSONSerialization.data(withJSONObject: files).base64EncodedString()
        let script = """
        import base64, json, os, sys
        root = os.path.expanduser('~/.local/share/termish/ssh-v1')
        os.makedirs(root, mode=0o700, exist_ok=True)
        for name, encoded in json.loads(base64.b64decode(sys.argv[1])).items():
            path = os.path.join(root, name)
            os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
            data = base64.b64decode(encoded)
            if os.path.isfile(path) and open(path, 'rb').read() == data: continue
            temporary = path + '.tmp-' + str(os.getpid())
            with open(temporary, 'wb') as f: f.write(data)
            os.chmod(temporary, 0o700)
            os.replace(temporary, path)
        """
        _ = try run(connection, command: "command -v tmux >/dev/null || { echo 'Installez tmux sur cette machine pour utiliser les sessions persistantes.' >&2; exit 1; }; " + ShellQuote.command(["python3", "-c", script, payload]), timeout: timeout)
    }

    public static func terminalCommand(directory: String, paneID: UUID) -> String {
        pathSetup + "exec /bin/sh \"$HOME/.local/share/termish/ssh-v1/session.sh\" " +
            ShellQuote.command([paneID.uuidString.lowercased(), directory])
    }

    public static func terminalDirectory(_ connection: SSHConnection, paneID: UUID) throws -> String {
        let target = "=termish-" + paneID.uuidString.lowercased() + ":"
        let data = try run(connection, command: ShellQuote.command([
            "tmux", "-L", "termish", "display-message", "-p", "-t", target, "#{pane_current_path}",
        ]))
        let path = String(decoding: data.last == 10 ? data.dropLast() : data, as: UTF8.self)
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw ProjectDirectories.Failure.terminalDirectoryUnavailable
        }
        return path
    }

    public static func terminate(_ connection: SSHConnection, panes: [UUID]) throws {
        guard !panes.isEmpty else { return }
        let commands = panes.map { "tmux -L termish kill-session -t " + ShellQuote.quote("termish-" + $0.uuidString.lowercased()) + " 2>/dev/null || true; rm -f \"$HOME/.local/state/termish/" + $0.uuidString.lowercased() + ".osc\"" }
        _ = try run(connection, command: commands.joined(separator: "; "))
    }

    public static func createWorktree(_ connection: SSHConnection, projectPath: String, projectID: UUID, sessionID: UUID) throws -> GitWorktree.Creation {
        let script = """
        import json, os, subprocess, sys
        path, project, session = sys.argv[1:]
        def git(*args):
            return subprocess.check_output(['git', '-C', path, *args], text=True).rstrip('\\n')
        repository = git('rev-parse', '--show-toplevel')
        commit = git('rev-parse', '--verify', 'HEAD^{commit}')
        prefix = git('rev-parse', '--show-prefix')
        if prefix: git('cat-file', '-e', commit + ':' + prefix.rstrip('/'))
        dirty = bool(git('status', '--porcelain'))
        root = os.path.expanduser('~/.local/share/termish/worktrees/' + project + '/' + session)
        os.makedirs(root, exist_ok=True)
        destination = os.path.join(root, os.path.basename(repository))
        branch = 'termish/' + session
        subprocess.check_call(['git', '-C', repository, 'worktree', 'add', '-b', branch, '--', destination, commit], stdout=sys.stderr)
        print(json.dumps({'workspace': {'path': os.path.join(destination, prefix), 'rootPath': destination, 'branch': branch, 'baseCommit': commit}, 'sourceHasChanges': dirty}))
        """
        return try JSONDecoder().decode(GitWorktree.Creation.self, from: run(connection, command:
            ShellQuote.command(["python3", "-c", script, projectPath, projectID.uuidString.lowercased(), sessionID.uuidString.lowercased()]), timeout: 60))
    }
}

public enum RemoteSessionResources {
    public static func files() throws -> [String: String] {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = Bundle.main.resourceURL?.appendingPathComponent("RemoteSession")
        let bundled = root.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("session.sh").path) } == true
        let directory = bundled ? root! : source.appendingPathComponent("scripts/remote-session")
        var files: [String: String] = [:]
        for name in ["session.sh", "shell.sh", "agent.py", "bashrc", "shrc",
                     "zsh/.zshenv", "zsh/.zprofile", "zsh/.zshrc", "zsh/.zlogin"] {
            files[name] = try Data(contentsOf: directory.appendingPathComponent(name)).base64EncodedString()
        }
        for agent in ["codex", "claude", "agy"] {
            let wrapper = try Data(contentsOf: directory.appendingPathComponent("bin/\(agent)")).base64EncodedString()
            for name in [agent, "mimpli-\(agent)", "termish-\(agent)"] {
                files["bin/\(name)"] = wrapper
            }
        }
        files["bin/cta"] = try Data(contentsOf: directory.appendingPathComponent("bin/cta")).base64EncodedString()
        files["bin/cto"] = try Data(contentsOf: directory.appendingPathComponent("bin/cto")).base64EncodedString()
        let plugin = bundled ? directory.appendingPathComponent("ClaudeCode") : source.appendingPathComponent("scripts/claude-code")
        for name in ["hooks/hooks.json", "status.sh"] {
            files["ClaudeCode/" + name] = try Data(contentsOf: plugin.appendingPathComponent(name)).base64EncodedString()
        }
        return files
    }
}
