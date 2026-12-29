import AppUI
import Foundation

public struct RemoteFolder: Decodable, Equatable {
    public struct Entry: Decodable, Equatable {
        public let name: String
        public let path: String

        public init(name: String, path: String) {
            self.name = name
            self.path = path
        }
    }
    public let path: String
    public let directories: [Entry]

    public init(path: String, directories: [Entry]) {
        self.path = path
        self.directories = directories
    }
}

/// Blocking operations run on a worker queue; the interactive terminal uses its own PTY.
public enum RemoteExecution {
    public static let pathSetup = "export PATH=\"$HOME/.local/bin:$HOME/.opencode/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "
    /// Polyglot shell command that exits 0 on sh/bash/zsh, cmd.exe, and PowerShell,
    /// expanding `%OS%` or `$env:OS` to `Windows_NT` only on Windows shells.
    public static let platformDetectionCommand = "echo %OS% $env:OS"

    private static let platformCacheLock = NSLock()
    private static var platformCache: [String: ResolvedRemotePlatform] = [:]

    public static func cachedPlatform(for connection: SSHConnection) -> ResolvedRemotePlatform? {
        platformCacheLock.lock()
        defer { platformCacheLock.unlock() }
        return platformCache[connection.endpointCacheKey]
    }

    public static func cachePlatform(_ platform: ResolvedRemotePlatform, for connection: SSHConnection) {
        platformCacheLock.lock()
        platformCache[connection.endpointCacheKey] = platform
        platformCacheLock.unlock()
    }

    public static func clearCachedPlatform(for connection: SSHConnection? = nil) {
        platformCacheLock.lock()
        if let connection {
            platformCache.removeValue(forKey: connection.endpointCacheKey)
        } else {
            platformCache.removeAll()
        }
        platformCacheLock.unlock()
    }

    /// Parses the output of `platformDetectionCommand` (`echo %OS% $env:OS`).
    public static func parseDetectedPlatform(from output: String) -> ResolvedRemotePlatform {
        let tokens = output
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        if tokens.contains(where: { $0.caseInsensitiveCompare("Windows_NT") == .orderedSame }) {
            return .windows
        }
        return .posix
    }

    /// Synchronous platform lookup using explicit config, detection cache, or Windows path hints.
    public static func effectivePlatform(
        for connection: SSHConnection,
        directory: String? = nil
    ) -> ResolvedRemotePlatform {
        switch connection.platform {
        case .windows:
            return .windows
        case .posix:
            return .posix
        case .auto:
            if let cached = cachedPlatform(for: connection) {
                return cached
            }
            if let directory, RemotePath.isWindowsPath(directory) {
                return .windows
            }
            if RemotePath.isWindowsPath(connection.projectsRoot) {
                return .windows
            }
            return .posix
        }
    }

    /// Resolves the remote platform, probing over SSH once if `connection.platform == .auto`
    /// and no cached result exists yet.
    public static func resolvePlatform(
        _ connection: SSHConnection,
        timeout: TimeInterval = 15,
        cancellation: SubprocessCancellation? = nil
    ) throws -> ResolvedRemotePlatform {
        let valid = try connection.validated()
        switch valid.platform {
        case .windows:
            return .windows
        case .posix:
            return .posix
        case .auto:
            if let cached = cachedPlatform(for: valid) {
                return cached
            }
            let data = try runRaw(
                valid,
                command: platformDetectionCommand,
                timeout: timeout,
                cancellation: cancellation
            )
            let output = String(decoding: data, as: UTF8.self)
            let detected = parseDetectedPlatform(from: output)
            cachePlatform(detected, for: valid)
            return detected
        }
    }

    /// Returns whether `connection` targets a Windows host.
    /// Pass `directory` when available so `C:\...` targets are recognized immediately even before a probe.
    /// Set `detectIfNeeded: true` only when a network probe is acceptable.
    public static func isWindows(
        _ connection: SSHConnection,
        directory: String? = nil,
        detectIfNeeded: Bool = false,
        cancellation: SubprocessCancellation? = nil
    ) -> Bool {
        if effectivePlatform(for: connection, directory: directory) == .windows {
            return true
        }
        guard detectIfNeeded else { return false }
        return (try? resolvePlatform(connection, cancellation: cancellation)) == .windows
    }

    /// Executes a command over SSH without prepending POSIX `export PATH=...`.
    public static func runRaw(
        _ connection: SSHConnection,
        command: String,
        timeout: TimeInterval = 25,
        input: Data? = nil,
        cancellation: SubprocessCancellation? = nil
    ) throws -> Data {
        let connection = try connection.validated()
        return try runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: connection.arguments(interactive: false) + [command],
            timeout: timeout,
            input: input,
            cancellation: cancellation,
            classifySSHErrors: true
        )
    }

    /// Executes a PowerShell script over SSH using `-EncodedCommand` and UTF-8 I/O.
    public static func runPowerShell(
        _ connection: SSHConnection,
        script: String,
        timeout: TimeInterval = 25,
        input: Data? = nil,
        cancellation: SubprocessCancellation? = nil
    ) throws -> Data {
        try runRaw(
            connection,
            command: WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false),
            timeout: timeout,
            input: input,
            cancellation: cancellation
        )
    }

    public static func run(
        _ connection: SSHConnection,
        command: String,
        timeout: TimeInterval = 25,
        input: Data? = nil,
        cancellation: SubprocessCancellation? = nil
    ) throws -> Data {
        let connection = try connection.validated()
        return try runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: connection.arguments(interactive: false) + [pathSetup + command],
            timeout: timeout,
            input: input,
            cancellation: cancellation,
            classifySSHErrors: true
        )
    }

    public static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = 25,
        input: Data? = nil,
        killGracePeriod: TimeInterval = SubprocessRunner.defaultKillGracePeriod,
        maxStdoutBytes: Int = SubprocessRunner.defaultMaxStdoutBytes,
        maxStderrBytes: Int = SubprocessRunner.defaultMaxStderrBytes,
        cancellation: SubprocessCancellation? = nil,
        classifySSHErrors: Bool = false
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
                stderrOverflow: .fail,
                cancellation: cancellation
            )
        } catch let error as SubprocessRunner.Failure {
            switch error {
            case .timedOut:
                throw RemoteFailure("La requête SSH a dépassé le délai. Vérifiez que la machine est en ligne.")
            case .cancelled:
                throw RemoteFailure("Connexion annulée.", isCancelled: true)
            case .outputExceededLimit:
                throw RemoteFailure("La sortie de la commande distante dépasse la taille autorisée.")
            case let .launchFailed(message):
                throw RemoteFailure(message.isEmpty ? "La commande distante n’a pas pu démarrer." : message)
            }
        }

        guard result.terminationStatus == 0 else {
            let rawMessage = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let message = WindowsRemoteShell.cleanStderr(rawMessage)
            if classifySSHErrors {
                throw RemoteFailure(describeSSHFailure(stderr: message, status: result.terminationStatus))
            }
            throw RemoteFailure(message.isEmpty ? "La commande distante a échoué (\(result.terminationStatus))." : message)
        }
        return result.stdout
    }

    public static func describeSSHFailure(stderr: String, status: Int32) -> String {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.contains("remote host identification has changed")
            || (lower.contains("host key for") && lower.contains("has changed"))
            || lower.contains("offending ") {
            return "La clé d’hôte de cette machine a changé. Par sécurité, la connexion est refusée : vérifiez l’empreinte du serveur et mettez à jour ~/.ssh/known_hosts."
        }
        if lower.contains("host key verification failed")
            || lower.contains("the authenticity of host")
            || (lower.contains("no ") && lower.contains("host key is known for")) {
            return "Clé d’hôte inconnue. Vérifiez l’empreinte de la machine et enregistrez-la dans ~/.ssh/known_hosts avant de vous connecter."
        }
        if status == 255 {
            if lower.contains("no such identity")
                || (lower.contains("load key")
                    && (lower.contains("no such file") || lower.contains("invalid format")
                        || lower.contains("permission denied") || lower.contains("bad permissions")))
                || lower.contains("unprotected private key file") {
                return "Clé SSH introuvable, illisible ou aux permissions trop larges. Vérifiez le chemin et les droits de la clé."
            }
            if lower.contains("permission denied")
                || lower.contains("too many authentication failures")
                || lower.contains("authentication failed") {
                return "Authentification SSH refusée. Vérifiez le nom d’utilisateur, la clé SSH ou votre agent SSH."
            }
            if lower.contains("could not resolve hostname")
                || lower.contains("nodename nor servname provided")
                || lower.contains("name or service not known") {
                return "Hôte SSH introuvable. Vérifiez le nom d’hôte, l’alias SSH ou votre connexion réseau."
            }
            if lower.contains("connection refused") {
                return "Connexion refusée par la machine distante. Vérifiez le port SSH et que le service SSH est actif."
            }
            if lower.contains("operation timed out")
                || lower.contains("connection timed out")
                || lower.contains("no route to host")
                || lower.contains("network is unreachable") {
                return "Machine distante injoignable. Vérifiez qu’elle est allumée et accessible sur le réseau."
            }
        }
        return trimmed.isEmpty ? "La commande distante a échoué (\(status))." : trimmed
    }

    /// Decodes UTF-8 JSON returned by either POSIX `python3` or Windows PowerShell folder listing,
    /// gracefully stripping any leading UTF-8 BOM or surrounding CRLF whitespace.
    public static func decodeRemoteFolder(from data: Data) throws -> RemoteFolder {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return try JSONDecoder().decode(RemoteFolder.self, from: Data(cleaned.utf8))
    }

    public static func foldersCommand(at path: String, platform: ResolvedRemotePlatform) throws -> String {
        let validated = try SSHConnection.folderPath(path)
        switch platform {
        case .windows:
            return WindowsRemoteShell.listFoldersCommand(at: validated)
        case .posix:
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
            return ShellQuote.command(["python3", "-c", script, validated])
        }
    }

    public static func folders(
        _ connection: SSHConnection,
        at path: String,
        cancellation: SubprocessCancellation? = nil
    ) throws -> RemoteFolder {
        let validatedPath = try SSHConnection.folderPath(path)
        let platform = try resolvePlatform(connection, cancellation: cancellation)
        let command = try foldersCommand(at: validatedPath, platform: platform)
        let data: Data
        switch platform {
        case .windows:
            data = try runRaw(connection, command: command, cancellation: cancellation)
        case .posix:
            data = try run(connection, command: command, cancellation: cancellation)
        }
        return try decodeRemoteFolder(from: data)
    }

    public static func createFolderCommand(
        root: String,
        name: String,
        platform: ResolvedRemotePlatform
    ) throws -> String {
        try RemotePath.validateFolderName(name, windows: platform == .windows)
        switch platform {
        case .windows:
            return WindowsRemoteShell.createFolderCommand(root: root, name: name)
        case .posix:
            let script = """
            import os, sys
            root = os.path.realpath(os.path.expanduser(sys.argv[1]))
            os.makedirs(root, exist_ok=True)
            path = os.path.join(root, sys.argv[2])
            os.mkdir(path)
            print(path)
            """
            return ShellQuote.command(["python3", "-c", script, root, name])
        }
    }

    public static func createFolder(_ connection: SSHConnection, name: String) throws -> String {
        try RemotePath.validateFolderName(name, windows: false)
        let platform = try resolvePlatform(connection)
        let command = try createFolderCommand(root: connection.projectsRoot, name: name, platform: platform)
        let data: Data
        switch platform {
        case .windows:
            data = try runRaw(connection, command: command)
        case .posix:
            data = try run(connection, command: command)
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func probeCommand(platform: ResolvedRemotePlatform) -> String {
        switch platform {
        case .windows:
            return WindowsRemoteShell.probeCommand()
        case .posix:
            return "printf '%s\\n' \"$(hostname)\"; command -v tmux >/dev/null && command -v python3 >/dev/null || { printf '%s\\n' 'Les sessions distantes nécessitent tmux et Python 3 sur cette machine.' >&2; exit 1; }"
        }
    }

    public static func probe(
        _ connection: SSHConnection,
        cancellation: SubprocessCancellation? = nil
    ) throws -> String {
        let platform = try resolvePlatform(connection, cancellation: cancellation)
        let command = probeCommand(platform: platform)
        let data: Data
        switch platform {
        case .windows:
            data = try runRaw(connection, command: command, cancellation: cancellation)
            let hostname = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return hostname.isEmpty ? "Windows" : "\(hostname) · Windows"
        case .posix:
            data = try run(connection, command: command, cancellation: cancellation)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public static func prepare(_ connection: SSHConnection, timeout: TimeInterval = 25) throws {
        let platform = try resolvePlatform(connection, timeout: timeout)
        if platform == .windows {
            _ = try runRaw(connection, command: WindowsRemoteShell.prepareCommand(), timeout: timeout)
            return
        }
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
        terminalCommand(directory: directory, paneID: paneID, platform: .posix)
    }

    public static func terminalCommand(
        directory: String,
        paneID: UUID,
        platform: ResolvedRemotePlatform
    ) -> String {
        switch platform {
        case .windows:
            return WindowsRemoteShell.interactiveTerminalCommand(directory: directory)
        case .posix:
            return pathSetup + "exec /bin/sh \"$HOME/.local/share/termish/ssh-v1/session.sh\" " +
                ShellQuote.command([paneID.uuidString.lowercased(), directory])
        }
    }

    public static func terminalCommand(
        for connection: SSHConnection,
        directory: String,
        paneID: UUID
    ) -> String {
        let platform = effectivePlatform(for: connection, directory: directory)
        return terminalCommand(directory: directory, paneID: paneID, platform: platform)
    }

    public static func terminalDirectory(_ connection: SSHConnection, paneID: UUID) throws -> String {
        if effectivePlatform(for: connection) == .windows {
            throw ProjectDirectories.Failure.terminalDirectoryUnavailable
        }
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
        if effectivePlatform(for: connection) == .windows {
            return
        }
        let commands = panes.map { "tmux -L termish kill-session -t " + ShellQuote.quote("termish-" + $0.uuidString.lowercased()) + " 2>/dev/null || true; rm -f \"$HOME/.local/state/termish/" + $0.uuidString.lowercased() + ".osc\"" }
        _ = try run(connection, command: commands.joined(separator: "; "))
    }

    public static func createWorktreeCommand(
        projectPath: String,
        projectID: UUID,
        sessionID: UUID,
        platform: ResolvedRemotePlatform
    ) -> String {
        switch platform {
        case .windows:
            return WindowsRemoteShell.createWorktreeCommand(
                projectPath: projectPath,
                projectID: projectID,
                sessionID: sessionID
            )
        case .posix:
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
            return ShellQuote.command(["python3", "-c", script, projectPath, projectID.uuidString.lowercased(), sessionID.uuidString.lowercased()])
        }
    }

    public static func createWorktree(_ connection: SSHConnection, projectPath: String, projectID: UUID, sessionID: UUID) throws -> GitWorktree.Creation {
        let platform = try resolvePlatform(connection)
        let command = createWorktreeCommand(
            projectPath: projectPath,
            projectID: projectID,
            sessionID: sessionID,
            platform: platform
        )
        let data: Data
        switch platform {
        case .windows:
            data = try runRaw(connection, command: command, timeout: 60)
        case .posix:
            data = try run(connection, command: command, timeout: 60)
        }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return try JSONDecoder().decode(GitWorktree.Creation.self, from: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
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
        for agent in ["codex", "claude", "agy", "opencode", "pi"] {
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
