import CoreGraphics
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

/// Resolved global top-left target coordinates for a Peekaboo pointer action (`move`, `click`, `drag`, `scroll`).
public struct CTOPeekabooPointerTarget: Equatable, Sendable {
    public let action: CTOVirtualCursorAction
    public let point: CGPoint
    public let endPoint: CGPoint?
    public let scrollDirection: String?

    public init(
        action: CTOVirtualCursorAction,
        point: CGPoint,
        endPoint: CGPoint? = nil,
        scrollDirection: String? = nil
    ) {
        self.action = action
        self.point = point
        self.endPoint = endPoint
        self.scrollDirection = scrollDirection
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
    public let virtualCursorPoint: CGPoint?

    public init(
        executablePath: String,
        arguments: [String],
        mode: CTOScreenAccessMode,
        exitCode: Int32,
        stdout: String,
        stderr: String,
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        status: CTOPeekabooStatus,
        virtualCursorPoint: CGPoint? = nil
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
        self.virtualCursorPoint = virtualCursorPoint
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
        if let virtualCursorPoint {
            payload["virtual_cursor"] = [
                "x": Double(virtualCursorPoint.x),
                "y": Double(virtualCursorPoint.y),
            ]
        }
        return payload
    }
}

/// Validates and runs Peekaboo directly inside Termiable so macOS TCC permissions belong to Termiable,
/// while displaying a non-intrusive virtual cursor overlay instead of moving the user's physical mouse.
public enum CTOPeekabooBridge {
    /// Kept strictly below ControlSocket's 60s timeout so timeouts return a structured RPC error.
    public static let defaultTimeout: TimeInterval = 45
    /// Kept well below ControlSocket's 2 MB message limit after JSON escaping.
    public static let maxStdoutBytes: Int = 1_000_000
    public static let maxStderrBytes: Int = 256_000

    public static var defaultSnapshotsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".peekaboo/snapshots", isDirectory: true)
    }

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
    /// Does NOT force `--foreground` or physical cursor movement: Peekaboo stays in background mode unless the caller asks otherwise.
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

    /// Resolves a pointer target (in macOS global top-left coordinates) from CLI arguments and Peekaboo's snapshot JSON.
    public static func resolveTarget(
        from args: [String],
        snapshotsDirectory: URL = defaultSnapshotsDirectory
    ) -> CTOPeekabooPointerTarget? {
        guard !hasHelpFlag(args),
              let action = pointerAction(for: args) else {
            return nil
        }

        let snapshotID = optionValue(for: "--snapshot", in: args)
        let snapshot = loadSnapshot(id: snapshotID, in: snapshotsDirectory)
        let scrollDirection = action == .scroll ? optionValue(for: "--direction", in: args) : nil

        switch action {
        case .drag:
            guard let fromRaw = optionValue(for: "--from", in: args) else { return nil }
            let startPoint = parseCoordinatePair(fromRaw)
                ?? resolveElementCenter(id: fromRaw, in: snapshot)
            guard let startPoint else { return nil }
            let endPoint: CGPoint?
            if let toRaw = optionValue(for: "--to", in: args) {
                endPoint = parseCoordinatePair(toRaw) ?? resolveElementCenter(id: toRaw, in: snapshot)
            } else {
                endPoint = nil
            }
            return CTOPeekabooPointerTarget(action: .drag, point: startPoint, endPoint: endPoint)

        case .move, .click, .scroll:
            if let elementID = optionValue(for: "--on", in: args),
               let center = resolveElementCenter(id: elementID, in: snapshot) {
                return CTOPeekabooPointerTarget(action: action, point: center, scrollDirection: scrollDirection)
            }
            if let atRaw = optionValue(for: "--at", in: args),
               let rawPoint = parseCoordinatePair(atRaw) {
                let globalPoint = resolveAtCoordinate(
                    rawPoint,
                    args: args,
                    snapshot: snapshot
                )
                return CTOPeekabooPointerTarget(action: action, point: globalPoint, scrollDirection: scrollDirection)
            }
            return nil
        }
    }

    /// Extracts confirmed target coordinates from Peekaboo's JSON stdout (`clickLocation`, `targetPoint.resolved`, `bounds`, etc.).
    public static func resolveTarget(
        fromJSONOutput stdout: String,
        action: CTOVirtualCursorAction,
        scrollDirection: String? = nil
    ) -> CTOPeekabooPointerTarget? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        let container = (root["data"] as? [String: Any]) ?? root

        if action == .drag {
            let start = firstPoint(
                in: container,
                keys: ["fromLocation", "from_location", "startLocation", "start_location", "startPoint", "start_point"]
            )
            let end = firstPoint(
                in: container,
                keys: ["endLocation", "end_location", "toLocation", "to_location", "endPoint", "end_point"]
            )
            if let start {
                return CTOPeekabooPointerTarget(action: .drag, point: start, endPoint: end)
            }
            if let end {
                return CTOPeekabooPointerTarget(action: .drag, point: end)
            }
        }

        if let point = extractPrimaryPoint(from: container) {
            return CTOPeekabooPointerTarget(action: action, point: point, scrollDirection: scrollDirection)
        }
        return nil
    }

    /// Validates, updates the virtual CTO cursor overlay, and executes Peekaboo directly via `Process` (`SubprocessRunner`).
    /// Never forces `--foreground` or moves the user's physical mouse cursor unless explicitly requested.
    public static func run(
        args: [String],
        mode: CTOScreenAccessMode,
        workingDirectory: String? = nil,
        timeout: TimeInterval = defaultTimeout,
        statusProvider: () -> CTOPeekabooStatus = CTOPeekabooStatus.inspect,
        snapshotsDirectory: URL = defaultSnapshotsDirectory,
        virtualCursor: CTOVirtualCursorPresenting = CTOVirtualCursorOverlay.shared,
        maxStdoutBytes: Int = maxStdoutBytes,
        maxStderrBytes: Int = maxStderrBytes
    ) throws -> CTOPeekabooExecution {
        try validate(args: args, mode: mode)

        let status = statusProvider()
        guard let executablePath = status.executablePath, !executablePath.isEmpty else {
            throw CTOPeekabooError.binaryNotFound
        }

        let normalized = normalizedArguments(args)
        let action = (mode == .control && !hasHelpFlag(args)) ? pointerAction(for: args) : nil
        let preResolved = action != nil ? resolveTarget(from: args, snapshotsDirectory: snapshotsDirectory) : nil

        // `peekaboo move` requires `--foreground` and always moves the real physical mouse.
        // Without an explicit `--foreground`, animate ONLY Termiable's virtual cursor instead.
        if action == .move && !hasOption("--foreground", in: args) {
            if let target = preResolved {
                virtualCursor.present(CTOVirtualCursorEvent(
                    action: .move,
                    point: target.point,
                    triggerEffect: false
                ))
                let payload: [String: Any] = [
                    "success": true,
                    "data": [
                        "virtual_cursor": true,
                        "x": Double(target.point.x),
                        "y": Double(target.point.y),
                    ],
                ]
                let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
                let stdout = String(decoding: jsonData, as: UTF8.self) + "\n"
                return CTOPeekabooExecution(
                    executablePath: executablePath,
                    arguments: normalized,
                    mode: mode,
                    exitCode: 0,
                    stdout: stdout,
                    stderr: "",
                    status: status,
                    virtualCursorPoint: target.point
                )
            }
            return CTOPeekabooExecution(
                executablePath: executablePath,
                arguments: normalized,
                mode: mode,
                exitCode: 1,
                stdout: "",
                stderr: "Impossible de résoudre la cible du curseur virtuel (fournis --at x,y ou --on <element_id> issu d’un snapshot récent, ou passe --foreground pour déplacer la souris physique).\n",
                status: status
            )
        }

        // Glide the virtual cursor smoothly toward the target before the background action runs.
        if let preResolved {
            virtualCursor.present(CTOVirtualCursorEvent(
                action: preResolved.action,
                point: preResolved.point,
                endPoint: preResolved.endPoint,
                scrollDirection: preResolved.scrollDirection,
                triggerEffect: false
            ))
        }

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

        let stdout = String(decoding: result.stdout, as: UTF8.self)
        let stderr = String(decoding: result.stderr, as: UTF8.self)

        var finalCursorPoint = preResolved?.point
        if let action, result.terminationStatus == 0 {
            let scrollDir = action == .scroll ? optionValue(for: "--direction", in: args) : nil
            let postResolved = resolveTarget(fromJSONOutput: stdout, action: action, scrollDirection: scrollDir)
            if let confirmed = postResolved ?? preResolved {
                finalCursorPoint = confirmed.endPoint ?? confirmed.point
                virtualCursor.present(CTOVirtualCursorEvent(
                    action: action,
                    point: confirmed.point,
                    endPoint: confirmed.endPoint,
                    scrollDirection: confirmed.scrollDirection,
                    triggerEffect: action != .move
                ))
            }
        }

        return CTOPeekabooExecution(
            executablePath: executablePath,
            arguments: normalized,
            mode: mode,
            exitCode: result.terminationStatus,
            stdout: stdout,
            stderr: stderr,
            stdoutTruncated: result.stdoutTruncated,
            stderrTruncated: result.stderrTruncated,
            status: status,
            virtualCursorPoint: finalCursorPoint
        )
    }

    // MARK: - Snapshot & JSON coordinate resolution

    private static func pointerAction(for args: [String]) -> CTOVirtualCursorAction? {
        guard let command = args.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        return CTOVirtualCursorAction(rawValue: command)
    }

    private static func loadSnapshot(id: String?, in directory: URL) -> [String: Any]? {
        let fm = FileManager.default
        let snapshotFile: URL?
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty,
           id.lowercased() != "latest" {
            let direct = directory.appendingPathComponent(id, isDirectory: true).appendingPathComponent("snapshot.json")
            snapshotFile = fm.fileExists(atPath: direct.path) ? direct : nil
        } else {
            snapshotFile = latestSnapshotFile(in: directory)
        }
        guard let snapshotFile,
              let data = try? Data(contentsOf: snapshotFile),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func latestSnapshotFile(in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var bestURL: URL?
        var bestDate = Date.distantPast
        for entry in entries {
            let candidate = entry.appendingPathComponent("snapshot.json")
            guard fm.fileExists(atPath: candidate.path) else { continue }
            let modDate = (try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? fm.attributesOfItem(atPath: candidate.path)[.modificationDate] as? Date)
                ?? Date.distantPast
            if modDate >= bestDate {
                bestDate = modDate
                bestURL = candidate
            }
        }
        return bestURL
    }

    private static func resolveElementCenter(id rawID: String, in snapshot: [String: Any]?) -> CGPoint? {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, let snapshot else { return nil }
        if let uiMap = snapshot["uiMap"] as? [String: Any] {
            if let entry = uiMap[id] as? [String: Any],
               let rect = parseRect(entry["frame"] ?? entry["bounds"]) {
                return CGPoint(x: rect.midX, y: rect.midY)
            }
            for value in uiMap.values {
                guard let entry = value as? [String: Any] else { continue }
                let matches = (entry["id"] as? String == id)
                    || (entry["elementId"] as? String == id)
                    || (entry["identifier"] as? String == id)
                if matches, let rect = parseRect(entry["frame"] ?? entry["bounds"]) {
                    return CGPoint(x: rect.midX, y: rect.midY)
                }
            }
        }
        return nil
    }

    private static func resolveAtCoordinate(
        _ rawPoint: CGPoint,
        args: [String],
        snapshot: [String: Any]?
    ) -> CGPoint {
        if hasOption("--global", in: args) {
            return rawPoint
        }
        // In Peekaboo background mode, `--at` with `--snapshot` (or window-relative capture) is offset by the snapshot's logical bounds origin.
        let hasSnapshotArg = hasOption("--snapshot", in: args)
        let hasWindowSelector = ["--app", "--pid", "--window-id", "--window-title", "--window-index"]
            .contains { hasOption($0, in: args) }
        if (hasSnapshotArg || hasWindowSelector),
           let context = snapshot?["captureCoordinateContext"] as? [String: Any],
           let bounds = parseRect(context["logical_bounds"]) {
            return CGPoint(x: bounds.origin.x + rawPoint.x, y: bounds.origin.y + rawPoint.y)
        }
        return rawPoint
    }

    private static func extractPrimaryPoint(from container: [String: Any]) -> CGPoint? {
        if let point = firstPoint(in: container, keys: ["clickLocation", "click_location", "location", "position", "point", "cursorLocation"]) {
            return point
        }
        if let targetPoint = (container["targetPoint"] ?? container["target_point"]) as? [String: Any] {
            if let resolved = parsePoint(targetPoint["resolved"] ?? targetPoint) {
                return resolved
            }
        }
        for rectKey in ["bounds", "elementBounds", "targetBounds", "frame"] {
            if let rect = parseRect(container[rectKey]) {
                return CGPoint(x: rect.midX, y: rect.midY)
            }
        }
        if let element = container["element"] as? [String: Any],
           let rect = parseRect(element["bounds"] ?? element["frame"]) {
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        return nil
    }

    private static func firstPoint(in container: [String: Any], keys: [String]) -> CGPoint? {
        for key in keys {
            if let value = container[key], let point = parsePoint(value) {
                return point
            }
        }
        return nil
    }

    private static func parsePoint(_ raw: Any?) -> CGPoint? {
        guard let raw else { return nil }
        if let dict = raw as? [String: Any] {
            if let x = doubleValue(dict["x"]), let y = doubleValue(dict["y"]) {
                if let w = doubleValue(dict["width"]), let h = doubleValue(dict["height"]) {
                    return CGPoint(x: x + w / 2, y: y + h / 2)
                }
                return CGPoint(x: x, y: y)
            }
            if let resolved = dict["resolved"], let point = parsePoint(resolved) {
                return point
            }
            if let rect = parseRect(dict) {
                return CGPoint(x: rect.midX, y: rect.midY)
            }
        }
        if let array = raw as? [Any] {
            if array.count == 2,
               let x = doubleValue(array[0]),
               let y = doubleValue(array[1]) {
                return CGPoint(x: x, y: y)
            }
            if let rect = parseRect(array) {
                return CGPoint(x: rect.midX, y: rect.midY)
            }
        }
        if let text = raw as? String {
            return parseCoordinatePair(text)
        }
        return nil
    }

    private static func parseRect(_ raw: Any?) -> CGRect? {
        guard let raw else { return nil }
        // Swift Codable CGRect format used by Peekaboo's `snapshot.json`: [[x, y], [width, height]]
        if let outer = raw as? [Any], outer.count == 2,
           let originArr = outer[0] as? [Any], originArr.count == 2,
           let sizeArr = outer[1] as? [Any], sizeArr.count == 2,
           let x = doubleValue(originArr[0]),
           let y = doubleValue(originArr[1]),
           let w = doubleValue(sizeArr[0]),
           let h = doubleValue(sizeArr[1]) {
            return CGRect(x: x, y: y, width: w, height: h)
        }
        if let dict = raw as? [String: Any] {
            if let x = doubleValue(dict["x"]),
               let y = doubleValue(dict["y"]),
               let w = doubleValue(dict["width"]),
               let h = doubleValue(dict["height"]) {
                return CGRect(x: x, y: y, width: w, height: h)
            }
            if let origin = dict["origin"] as? [String: Any],
               let size = dict["size"] as? [String: Any],
               let x = doubleValue(origin["x"]),
               let y = doubleValue(origin["y"]),
               let w = doubleValue(size["width"]),
               let h = doubleValue(size["height"]) {
                return CGRect(x: x, y: y, width: w, height: h)
            }
        }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            return n.doubleValue
        }
        return nil
    }

    private static func parseCoordinatePair(_ raw: String) -> CGPoint? {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let xText = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let yText = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let x = Double(xText), let y = Double(yText), x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }

    // MARK: - Option parsing helpers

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
