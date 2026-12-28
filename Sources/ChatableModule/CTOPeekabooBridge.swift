import Foundation
import RemoteSSH

/// Errors thrown when validating or executing Peekaboo through Termiable's CTO RPC bridge.
public enum CTOPeekabooError: LocalizedError, Equatable, Sendable {
    case accessDisabled
    case missingArguments
    case actionNotAllowedInViewOnly(String)
    case binaryNotFound
    case timedOut(TimeInterval)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessDisabled:
            return "L’accès à l’écran est désactivé pour cet onglet CTO. Active le mode « Voir » ou « Contrôler » dans les réglages du CTO."
        case .missingArguments:
            return "Arguments Peekaboo manquants. Exemple : [\"see\", \"--mode\", \"screen\", \"--json\"]."
        case let .actionNotAllowedInViewOnly(command):
            return "Commande Peekaboo refusée en mode lecture seule (\(command)). Passe l’onglet CTO en mode « Voir + Contrôler » pour autoriser les actions."
        case .binaryNotFound:
            return "Peekaboo introuvable sur ce Mac. Installe-le avec : brew install openclaw/tap/peekaboo"
        case let .timedOut(seconds):
            return "La commande Peekaboo a dépassé le délai de \(Int(seconds.rounded()))s."
        case let .executionFailed(message):
            return "Impossible d’exécuter Peekaboo : \(message)"
        }
    }
}

/// Outcome of a direct Peekaboo process invocation executed by Termiable.
public struct CTOPeekabooExecution: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let mode: CTOScreenAccessMode
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let stdoutTruncated: Bool
    public let stderrTruncated: Bool
    public let status: CTOPeekabooStatus

    public init(
        executablePath: String,
        arguments: [String],
        mode: CTOScreenAccessMode,
        exitCode: Int32,
        stdout: String,
        stderr: String,
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        status: CTOPeekabooStatus
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.mode = mode
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.status = status
    }

    public func toControlDictionary(tabID: UUID) -> [String: Any] {
        var permissions: [String: Any] = [
            "screen_recording": status.screenRecordingGranted,
            "accessibility": status.accessibilityGranted,
            "missing": status.missingPermissions(for: mode),
        ]
        if let diagnostic = status.diagnosticMessage(for: mode) {
            permissions["diagnostic"] = diagnostic
        }
        return [
            "tab_id": tabID.uuidString,
            "mode": mode.rawValue,
            "executable": executablePath,
            "args": arguments,
            "exit_code": Int(exitCode),
            "stdout": stdout,
            "stderr": stderr,
            "stdout_truncated": stdoutTruncated,
            "stderr_truncated": stderrTruncated,
            "permissions": permissions,
        ]
    }
}

/// Validates and runs Peekaboo directly inside Termiable so macOS TCC permissions belong to Termiable.
public enum CTOPeekabooBridge {
    /// Kept strictly below ControlSocket's 60s timeout so timeouts return a structured RPC error.
    public static let defaultTimeout: TimeInterval = 45
    /// Kept well below ControlSocket's 2 MB message limit after JSON escaping.
    public static let maxStdoutBytes: Int = 1_000_000
    public static let maxStderrBytes: Int = 256_000

    private static let viewOnlyStandaloneCommands: Set<String> = [
        "see",
        "verify",
        "list",
        "tools",
        "learn",
        "help",
        "--help",
        "-h",
        "--version",
        "-V",
    ]

    /// Commands whose default (flag-only) invocation is read-only, mapped to allowed explicit subcommands.
    private static let viewOnlyDefaultReadCommands: [String: Set<String>] = [
        "screen": ["list"],
        "permissions": ["status", "grant"],
    ]

    /// Commands that require an explicit read-only subcommand as the immediately following token.
    private static let viewOnlyExplicitSubcommands: [String: Set<String>] = [
        "app": ["list"],
        "window": ["list"],
        "space": ["list"],
        "dock": ["list"],
        "menubar": ["list"],
        "menu": ["list"],
        "dialog": ["list"],
        "capture": ["live"],
        "bridge": ["status"],
        "clipboard": ["status"],
    ]

    /// Global runtime options that take a following argument value.
    private static let optionsWithValues: Set<String> = [
        "--log-level",
        "--bridge-socket",
        "--input-strategy",
    ]

    /// Validates Peekaboo arguments against the CTO tab's screen access mode.
    public static func validate(args: [String], mode: CTOScreenAccessMode) throws {
        guard mode != .off else {
            throw CTOPeekabooError.accessDisabled
        }
        guard let rawFirst = args.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawFirst.isEmpty else {
            throw CTOPeekabooError.missingArguments
        }
        guard !args.contains(where: { $0.contains("\0") }) else {
            throw CTOPeekabooError.missingArguments
        }

        if mode == .control {
            return
        }

        // Strict positive allowlist in `.viewOnly` mode.
        let command = rawFirst.lowercased()

        if viewOnlyStandaloneCommands.contains(command) {
            if command == "see" {
                let hasMutatingFocusRetry = args.dropFirst().contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "--web-focus"
                }
                if hasMutatingFocusRetry {
                    throw CTOPeekabooError.actionNotAllowedInViewOnly("see --web-focus")
                }
            }
            return
        }

        if let allowedSubcommands = viewOnlyDefaultReadCommands[command] {
            let positionals = extractPositionalArguments(from: Array(args.dropFirst()))
            if let firstPositional = positionals.first {
                guard positionals.count == 1, allowedSubcommands.contains(firstPositional) else {
                    throw CTOPeekabooError.actionNotAllowedInViewOnly("\(command) \(firstPositional)")
                }
            }
            return
        }

        if let allowedSubcommands = viewOnlyExplicitSubcommands[command] {
            let second = args.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let second, !second.hasPrefix("-"), allowedSubcommands.contains(second) {
                return
            }
            let detail = second.map { "\($0.isEmpty ? command : "\(command) \($0)")" } ?? command
            throw CTOPeekabooError.actionNotAllowedInViewOnly(detail)
        }

        throw CTOPeekabooError.actionNotAllowedInViewOnly(rawFirst)
    }

    /// Ensures `--no-remote` is present exactly once so Peekaboo runs locally inside Termiable's TCC context.
    /// Peekaboo requires runtime flags after the leaf command, so `--no-remote` is appended (or placed before `--`).
    public static func normalizedArguments(_ args: [String]) -> [String] {
        var seenNoRemote = false
        var deduped: [String] = []
        deduped.reserveCapacity(args.count + 1)
        for arg in args {
            if arg == "--no-remote" {
                if !seenNoRemote {
                    seenNoRemote = true
                    deduped.append(arg)
                }
            } else {
                deduped.append(arg)
            }
        }
        if !seenNoRemote {
            if let separatorIndex = deduped.firstIndex(of: "--") {
                deduped.insert("--no-remote", at: separatorIndex)
            } else {
                deduped.append("--no-remote")
            }
        }
        return deduped
    }

    /// Validates, normalizes, and executes Peekaboo directly via `Process` (`SubprocessRunner`).
    public static func run(
        args: [String],
        mode: CTOScreenAccessMode,
        workingDirectory: String? = nil,
        timeout: TimeInterval = defaultTimeout,
        statusProvider: () -> CTOPeekabooStatus = CTOPeekabooStatus.inspect,
        maxStdoutBytes: Int = maxStdoutBytes,
        maxStderrBytes: Int = maxStderrBytes
    ) throws -> CTOPeekabooExecution {
        try validate(args: args, mode: mode)

        let status = statusProvider()
        guard let executablePath = status.executablePath, !executablePath.isEmpty else {
            throw CTOPeekabooError.binaryNotFound
        }

        let normalized = normalizedArguments(args)
        let environment = runtimeEnvironment()
        let cwd = resolveWorkingDirectory(workingDirectory)

        let result: SubprocessRunner.Result
        do {
            result = try SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: executablePath),
                arguments: normalized,
                environment: environment,
                currentDirectoryURL: cwd,
                timeout: timeout,
                maxStdoutBytes: maxStdoutBytes,
                maxStderrBytes: maxStderrBytes,
                stdoutOverflow: .truncate,
                stderrOverflow: .truncate
            )
        } catch let failure as SubprocessRunner.Failure {
            switch failure {
            case let .timedOut(seconds):
                throw CTOPeekabooError.timedOut(seconds)
            case .cancelled:
                throw CTOPeekabooError.executionFailed("Commande annulée.")
            case let .outputExceededLimit(stream, limit):
                throw CTOPeekabooError.executionFailed("La sortie \(stream.rawValue) dépasse \(limit) octets.")
            case let .launchFailed(message):
                throw CTOPeekabooError.executionFailed(message)
            }
        }

        return CTOPeekabooExecution(
            executablePath: executablePath,
            arguments: normalized,
            mode: mode,
            exitCode: result.terminationStatus,
            stdout: String(decoding: result.stdout, as: UTF8.self),
            stderr: String(decoding: result.stderr, as: UTF8.self),
            stdoutTruncated: result.stdoutTruncated,
            stderrTruncated: result.stderrTruncated,
            status: status
        )
    }

    private static func extractPositionalArguments(from tail: [String]) -> [String] {
        var positionals: [String] = []
        var skipNext = false
        var afterSeparator = false
        for raw in tail {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if afterSeparator {
                positionals.append(token.lowercased())
                continue
            }
            if skipNext {
                skipNext = false
                continue
            }
            if token == "--" {
                afterSeparator = true
                continue
            }
            if optionsWithValues.contains(token.lowercased()) {
                skipNext = true
                continue
            }
            if token.hasPrefix("-") {
                continue
            }
            positionals.append(token.lowercased())
        }
        return positionals
    }

    private static func runtimeEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var components = existing
        for required in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] where !components.contains(required) {
            components.append(required)
        }
        env["PATH"] = components.joined(separator: ":")
        return env
    }

    private static func resolveWorkingDirectory(_ path: String?) -> URL {
        if let path, !path.isEmpty {
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }
}
