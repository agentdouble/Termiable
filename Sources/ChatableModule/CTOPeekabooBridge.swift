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

/// Planned Peekaboo process invocations for a single `cto_peekaboo` RPC call.
public struct CTOPeekabooExecutionPlan: Equatable, Sendable {
    /// Optional smooth foreground cursor glide executed before pointer actions (`click`, `drag`, `scroll`).
    public let preMoveArguments: [String]?
    /// Normalized arguments for the primary Peekaboo invocation.
    public let primaryArguments: [String]

    public init(preMoveArguments: [String]? = nil, primaryArguments: [String]) {
        self.preMoveArguments = preMoveArguments
        self.primaryArguments = primaryArguments
    }
}

/// Outcome of a direct Peekaboo process invocation executed by Termiable.
public struct CTOPeekabooExecution: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let preMoveArguments: [String]?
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
        preMoveArguments: [String]? = nil,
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
        self.preMoveArguments = preMoveArguments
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
        var payload: [String: Any] = [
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
        if let preMoveArguments {
            payload["pre_move_args"] = preMoveArguments
        }
        return payload
    }
}

/// Validates and runs Peekaboo directly inside Termiable so macOS TCC permissions belong to Termiable.
public enum CTOPeekabooBridge {
    /// Kept strictly below ControlSocket's 60s timeout so timeouts return a structured RPC error.
    public static let defaultTimeout: TimeInterval = 45
    /// Bounded timeout for the best-effort smooth cursor glide before `click`/`drag`/`scroll`.
    public static let defaultPreMoveTimeout: TimeInterval = 10
    /// Smooth cursor glide duration for visible pointer feedback.
    public static let visibleCursorMoveDuration = "280ms"
    /// Default visible drag duration when the caller does not specify `--duration`.
    public static let visibleDragDuration = "450ms"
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

    /// Target options shared by `move`, `click`, `drag`, and `scroll`.
    private static let pointerTargetValueOptions: [String] = [
        "--on",
        "--at",
        "--snapshot",
        "--app",
        "--pid",
        "--window-id",
        "--window-title",
        "--window-index",
        "--focus-timeout",
        "--focus-retry-count",
    ]

    private static let pointerTargetBooleanFlags: [String] = [
        "--global",
        "--space-switch",
        "--bring-to-current-space",
        "--no-auto-focus",
    ]

    private static let windowTargetSelectors: [String] = [
        "--app",
        "--pid",
        "--window-id",
        "--window-title",
        "--window-index",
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
            insertBeforeSeparator(["--no-remote"], into: &deduped)
        }
        return deduped
    }

    /// Plans the Peekaboo process invocations so mouse actions (`move`, `click`, `drag`, `scroll`) in `.control`
    /// mode visibly glide the real macOS cursor to the target instead of running silently in background mode.
    public static func executionPlan(for args: [String], mode: CTOScreenAccessMode) -> CTOPeekabooExecutionPlan {
        guard mode == .control,
              let command = args.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !hasHelpFlag(args) else {
            return CTOPeekabooExecutionPlan(primaryArguments: normalizedArguments(args))
        }

        switch command {
        case "move":
            var primary = args
            appendFlagIfMissing("--foreground", to: &primary)
            let profile = optionValue(for: "--profile", in: primary)?.lowercased()
            if profile != "linear" {
                appendFlagIfMissing("--smooth", to: &primary)
            }
            appendOptionIfMissing("--duration", value: visibleCursorMoveDuration, to: &primary)
            return CTOPeekabooExecutionPlan(primaryArguments: normalizedArguments(primary))

        case "click":
            if isBackgroundSnapshotOnlyCoordinates(args) {
                return CTOPeekabooExecutionPlan(primaryArguments: normalizedArguments(args))
            }
            var primary = args
            appendFlagIfMissing("--foreground", to: &primary)
            let preMove = buildPointerPreMove(from: args)
            return CTOPeekabooExecutionPlan(
                preMoveArguments: preMove,
                primaryArguments: normalizedArguments(primary)
            )

        case "drag":
            var primary = args
            appendFlagIfMissing("--foreground", to: &primary)
            appendOptionIfMissing("--profile", value: "human", to: &primary)
            appendOptionIfMissing("--duration", value: visibleDragDuration, to: &primary)
            let preMove = buildDragPreMove(from: args)
            return CTOPeekabooExecutionPlan(
                preMoveArguments: preMove,
                primaryArguments: normalizedArguments(primary)
            )

        case "scroll":
            if isBackgroundSnapshotOnlyCoordinates(args) {
                return CTOPeekabooExecutionPlan(primaryArguments: normalizedArguments(args))
            }
            var primary = args
            appendFlagIfMissing("--foreground", to: &primary)
            appendFlagIfMissing("--smooth", to: &primary)
            let preMove = buildPointerPreMove(from: args)
            return CTOPeekabooExecutionPlan(
                preMoveArguments: preMove,
                primaryArguments: normalizedArguments(primary)
            )

        default:
            return CTOPeekabooExecutionPlan(primaryArguments: normalizedArguments(args))
        }
    }

    /// Validates, plans, and executes Peekaboo directly via `Process` (`SubprocessRunner`).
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

        let plan = executionPlan(for: args, mode: mode)
        let executableURL = URL(fileURLWithPath: executablePath)
        let environment = runtimeEnvironment()
        let cwd = resolveWorkingDirectory(workingDirectory)

        var remainingTimeout = timeout
        if let preMoveArgs = plan.preMoveArguments {
            let startedAt = Date()
            let preMoveTimeout = min(timeout, defaultPreMoveTimeout)
            // Best-effort visible glide: never abort the primary action if the pre-move cannot resolve early.
            _ = try? SubprocessRunner.run(
                executableURL: executableURL,
                arguments: preMoveArgs,
                environment: environment,
                currentDirectoryURL: cwd,
                timeout: preMoveTimeout,
                maxStdoutBytes: 65_536,
                maxStderrBytes: 65_536,
                stdoutOverflow: .truncate,
                stderrOverflow: .truncate
            )
            if timeout > 1 {
                let elapsed = Date().timeIntervalSince(startedAt)
                remainingTimeout = max(1, timeout - elapsed)
            }
        }

        let result: SubprocessRunner.Result
        do {
            result = try SubprocessRunner.run(
                executableURL: executableURL,
                arguments: plan.primaryArguments,
                environment: environment,
                currentDirectoryURL: cwd,
                timeout: remainingTimeout,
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
            arguments: plan.primaryArguments,
            preMoveArguments: plan.preMoveArguments,
            mode: mode,
            exitCode: result.terminationStatus,
            stdout: String(decoding: result.stdout, as: UTF8.self),
            stderr: String(decoding: result.stderr, as: UTF8.self),
            stdoutTruncated: result.stdoutTruncated,
            stderrTruncated: result.stderrTruncated,
            status: status
        )
    }

    // MARK: - Pointer planning helpers

    /// Background `--at` + `--snapshot` without `--global` or app/window selectors is relative to the snapshot window.
    /// Forcing `--foreground` there would reinterpret `--at` as global coordinates, so leave those coordinates untouched.
    private static func isBackgroundSnapshotOnlyCoordinates(_ args: [String]) -> Bool {
        let hasAt = hasOption("--at", in: args)
        let hasSnapshot = hasOption("--snapshot", in: args)
        let hasForeground = hasOption("--foreground", in: args)
        let hasGlobal = hasOption("--global", in: args)
        let hasTargetSelector = windowTargetSelectors.contains { hasOption($0, in: args) }
        return hasAt && hasSnapshot && !hasForeground && !hasGlobal && !hasTargetSelector
    }

    private static func buildPointerPreMove(from args: [String]) -> [String]? {
        guard hasOption("--on", in: args) || hasOption("--at", in: args) else {
            return nil
        }
        var moveArgs = ["move"]
        for option in pointerTargetValueOptions {
            if let value = optionValue(for: option, in: args) {
                moveArgs.append(option)
                moveArgs.append(value)
            }
        }
        for flag in pointerTargetBooleanFlags where hasOption(flag, in: args) {
            moveArgs.append(flag)
        }
        moveArgs.append(contentsOf: ["--smooth", "--duration", visibleCursorMoveDuration, "--foreground"])
        return normalizedArguments(moveArgs)
    }

    private static func buildDragPreMove(from args: [String]) -> [String]? {
        guard let rawFrom = optionValue(for: "--from", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawFrom.isEmpty else {
            return nil
        }
        var moveArgs = ["move"]
        if isCoordinatePair(rawFrom) {
            // `peekaboo drag --from x,y` always uses global logical points.
            moveArgs.append(contentsOf: ["--at", rawFrom, "--global"])
            for option in ["--app", "--pid", "--window-id", "--window-title", "--window-index", "--focus-timeout", "--focus-retry-count"] {
                if let value = optionValue(for: option, in: args) {
                    moveArgs.append(option)
                    moveArgs.append(value)
                }
            }
        } else {
            moveArgs.append(contentsOf: ["--on", rawFrom])
            for option in ["--snapshot", "--app", "--pid", "--window-id", "--window-title", "--window-index", "--focus-timeout", "--focus-retry-count"] {
                if let value = optionValue(for: option, in: args) {
                    moveArgs.append(option)
                    moveArgs.append(value)
                }
            }
        }
        for flag in ["--space-switch", "--bring-to-current-space", "--no-auto-focus"] where hasOption(flag, in: args) {
            moveArgs.append(flag)
        }
        moveArgs.append(contentsOf: ["--smooth", "--duration", visibleCursorMoveDuration, "--foreground"])
        return normalizedArguments(moveArgs)
    }

    private static func isCoordinatePair(_ raw: String) -> Bool {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let xText = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let yText = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let x = Double(xText), let y = Double(yText) else { return false }
        return x.isFinite && y.isFinite
    }

    private static func hasHelpFlag(_ args: [String]) -> Bool {
        for arg in args {
            if arg == "--" { break }
            if arg == "--help" || arg == "-h" { return true }
        }
        return false
    }

    private static func hasOption(_ name: String, in args: [String]) -> Bool {
        let prefix = name + "="
        for arg in args {
            if arg == "--" { break }
            if arg == name || arg.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func optionValue(for name: String, in args: [String]) -> String? {
        let prefix = name + "="
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" { break }
            if arg == name {
                guard index + 1 < args.count else { return nil }
                return args[index + 1]
            }
            if arg.hasPrefix(prefix) {
                return String(arg.dropFirst(prefix.count))
            }
            index += 1
        }
        return nil
    }

    private static func appendFlagIfMissing(_ flag: String, to args: inout [String]) {
        guard !hasOption(flag, in: args) else { return }
        insertBeforeSeparator([flag], into: &args)
    }

    private static func appendOptionIfMissing(_ option: String, value: String, to args: inout [String]) {
        guard !hasOption(option, in: args) else { return }
        insertBeforeSeparator([option, value], into: &args)
    }

    private static func insertBeforeSeparator(_ tokens: [String], into args: inout [String]) {
        if let separatorIndex = args.firstIndex(of: "--") {
            args.insert(contentsOf: tokens, at: separatorIndex)
        } else {
            args.append(contentsOf: tokens)
        }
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
