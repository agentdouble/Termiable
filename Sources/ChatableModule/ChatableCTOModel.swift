import AgentsCore
import ApplicationServices
import AppUI
import CoreGraphics
import Foundation
import RemoteSSH

// MARK: - CTO Headless Worker & Scope Target Models

public enum CTOScreenAccessMode: String, Codable, Equatable, CaseIterable, Sendable {
    case off
    case viewOnly
    case control

    public var title: String {
        switch self {
        case .off: return "Désactivé"
        case .viewOnly: return "Voir l’écran"
        case .control: return "Voir + Contrôler"
        }
    }
}

public struct CTOPeekabooStatus: Equatable, Sendable {
    public let executablePath: String?
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool

    public init(
        executablePath: String?,
        screenRecordingGranted: Bool,
        accessibilityGranted: Bool
    ) {
        self.executablePath = executablePath
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
    }

    public var isInstalled: Bool { executablePath != nil }

    public func missingPermissions(for mode: CTOScreenAccessMode) -> [String] {
        guard mode != .off else { return [] }
        var missing: [String] = []
        if !screenRecordingGranted {
            missing.append("screen_recording")
        }
        if !accessibilityGranted {
            missing.append("accessibility")
        }
        return missing
    }

    public func diagnosticMessage(for mode: CTOScreenAccessMode) -> String? {
        guard mode != .off else { return nil }
        var parts: [String] = []
        if !isInstalled {
            parts.append("Peekaboo introuvable (brew install openclaw/tap/peekaboo)")
        }
        var missingLabels: [String] = []
        if !screenRecordingGranted {
            missingLabels.append("Enregistrement de l’écran")
        }
        if !accessibilityGranted {
            missingLabels.append("Accessibilité")
        }
        if !missingLabels.isEmpty {
            let list = missingLabels.joined(separator: " et ")
            parts.append("Permission(s) macOS manquante(s) côté Termiable : \(list) (Réglages Système → Confidentialité et sécurité)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ; ")
    }

    public static func inspect() -> CTOPeekabooStatus {
        let exe = UsageCommand.executable(named: "peekaboo")?.path ?? [
            "/opt/homebrew/bin/peekaboo",
            "/usr/local/bin/peekaboo",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
        return CTOPeekabooStatus(
            executablePath: exe,
            screenRecordingGranted: CGPreflightScreenCaptureAccess(),
            accessibilityGranted: AXIsProcessTrusted()
        )
    }
}

/// An authorized local or remote SSH folder explicitly assigned to a CTO orchestrator tab.
public struct CTOScopeTarget: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var label: String
    public var directory: String
    public var connectionID: UUID?
    public var connectionName: String?

    public init(
        id: UUID = UUID(),
        label: String? = nil,
        directory: String,
        connectionID: UUID? = nil,
        connectionName: String? = nil
    ) {
        self.id = id
        let trimmedDir = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        self.directory = trimmedDir
        self.connectionID = connectionID
        self.connectionName = connectionName
        let cleanedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanedLabel, !cleanedLabel.isEmpty {
            self.label = cleanedLabel
        } else {
            let base = RemotePath.lastComponent(of: trimmedDir)
            let folder = base.isEmpty || base == "/" ? trimmedDir : base
            if let connName = connectionName, !connName.isEmpty {
                self.label = "\(connName):\(folder)"
            } else {
                self.label = folder
            }
        }
    }

    public var isRemote: Bool { connectionID != nil }

    public var displaySubtitle: String {
        if let conn = connectionName, !conn.isEmpty {
            return "\(conn) · \(directory)"
        }
        return directory
    }
}

public enum CTOWorkerStatus: String, Codable, Equatable, Sendable {
    case running
    case done
    case error
    case cancelled
}

public struct CTOWorkerTurn: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var prompt: String
    public var response: String
    public var activities: [String]
    public var error: String?
    public let startedAt: Date
    public var finishedAt: Date?

    public init(
        id: UUID = UUID(),
        prompt: String,
        response: String = "",
        activities: [String] = [],
        error: String? = nil,
        startedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.prompt = prompt
        self.response = response
        self.activities = activities
        self.error = error
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

public struct CTOWorkerRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var agent: SessionAgent
    public var model: String?
    public var effort: String?
    /// What the agent really ran with, read from its output or its session. `nil` until known.
    public var usedModel: String?
    public var usedEffort: String?
    /// Why the worker does not run with what it was asked for.
    public var launchNotice: String?
    public var relativePath: String
    public var directory: String
    public var targetID: UUID?
    public var connectionID: UUID?
    public var connectionName: String?
    public var worktreePath: String?
    public var worktreeBranch: String?
    public var conversationID: String?
    public var status: CTOWorkerStatus
    public var liveActivity: String?
    public var liveOutputPreview: String?
    public var lastSummary: String
    public var lastError: String?
    public var usage: ChatableUsageSummary?
    public var turns: [CTOWorkerTurn]
    /// Clickable test links (preview URLs, commit/PR links, built `.app` or local files) extracted from worker output.
    public var testLinks: [CTOWorkerLink]
    /// Local screenshot paths captured by the worker as visual proof.
    public var screenshots: [CTOWorkerScreenshot]
    public let createdAt: Date
    public var updatedAt: Date
    /// When the worker was put away, on success or by the user. Relaunching clears it.
    public var closedAt: Date?
    /// Detached run in progress on an SSH machine, kept so a relaunched Termiable can follow it again.
    public var remoteRunID: String?
    /// True when this worker was spawned as a dedicated fast macOS computer-use (Peekaboo) worker.
    public var isComputerUse: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        agent: SessionAgent,
        model: String? = nil,
        effort: String? = nil,
        usedModel: String? = nil,
        usedEffort: String? = nil,
        launchNotice: String? = nil,
        relativePath: String,
        directory: String,
        targetID: UUID? = nil,
        connectionID: UUID? = nil,
        connectionName: String? = nil,
        worktreePath: String? = nil,
        worktreeBranch: String? = nil,
        conversationID: String? = nil,
        status: CTOWorkerStatus = .running,
        liveActivity: String? = nil,
        liveOutputPreview: String? = nil,
        lastSummary: String = "",
        lastError: String? = nil,
        usage: ChatableUsageSummary? = nil,
        turns: [CTOWorkerTurn] = [],
        testLinks: [CTOWorkerLink] = [],
        screenshots: [CTOWorkerScreenshot] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        closedAt: Date? = nil,
        remoteRunID: String? = nil,
        isComputerUse: Bool = false
    ) {
        self.id = id
        self.name = name
        self.agent = agent
        self.model = model
        self.effort = effort
        self.usedModel = usedModel
        self.usedEffort = usedEffort
        self.launchNotice = launchNotice
        self.relativePath = relativePath
        self.directory = directory
        self.targetID = targetID
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.worktreePath = worktreePath
        self.worktreeBranch = worktreeBranch
        self.conversationID = conversationID
        self.status = status
        self.liveActivity = liveActivity
        self.liveOutputPreview = liveOutputPreview
        self.lastSummary = lastSummary
        self.lastError = lastError
        self.usage = usage
        self.turns = turns
        self.testLinks = testLinks
        self.screenshots = screenshots
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.closedAt = closedAt
        self.remoteRunID = remoteRunID
        self.isComputerUse = isComputerUse
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, agent, model, effort, usedModel, usedEffort, launchNotice
        case relativePath, directory, targetID, connectionID, connectionName
        case worktreePath, worktreeBranch, conversationID, status
        case liveActivity, liveOutputPreview, lastSummary, lastError, usage, turns
        case testLinks, screenshots, createdAt, updatedAt, closedAt, remoteRunID, isComputerUse
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        agent = try container.decode(SessionAgent.self, forKey: .agent)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        usedModel = try container.decodeIfPresent(String.self, forKey: .usedModel)
        usedEffort = try container.decodeIfPresent(String.self, forKey: .usedEffort)
        launchNotice = try container.decodeIfPresent(String.self, forKey: .launchNotice)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        directory = try container.decode(String.self, forKey: .directory)
        targetID = try container.decodeIfPresent(UUID.self, forKey: .targetID)
        connectionID = try container.decodeIfPresent(UUID.self, forKey: .connectionID)
        connectionName = try container.decodeIfPresent(String.self, forKey: .connectionName)
        worktreePath = try container.decodeIfPresent(String.self, forKey: .worktreePath)
        worktreeBranch = try container.decodeIfPresent(String.self, forKey: .worktreeBranch)
        conversationID = try container.decodeIfPresent(String.self, forKey: .conversationID)
        status = try container.decode(CTOWorkerStatus.self, forKey: .status)
        liveActivity = try container.decodeIfPresent(String.self, forKey: .liveActivity)
        liveOutputPreview = try container.decodeIfPresent(String.self, forKey: .liveOutputPreview)
        lastSummary = try container.decodeIfPresent(String.self, forKey: .lastSummary) ?? ""
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        usage = try container.decodeIfPresent(ChatableUsageSummary.self, forKey: .usage)
        turns = try container.decodeIfPresent([CTOWorkerTurn].self, forKey: .turns) ?? []
        testLinks = try container.decodeIfPresent([CTOWorkerLink].self, forKey: .testLinks) ?? []
        screenshots = try container.decodeIfPresent([CTOWorkerScreenshot].self, forKey: .screenshots) ?? []
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        closedAt = try container.decodeIfPresent(Date.self, forKey: .closedAt)
        remoteRunID = try container.decodeIfPresent(String.self, forKey: .remoteRunID)
        isComputerUse = try container.decodeIfPresent(Bool.self, forKey: .isComputerUse) ?? false
    }

    public mutating func mergeTestArtifacts(
        _ extracted: CTOWorkerExtractedArtifacts,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        testLinks = CTOWorkerArtifactsExtractor.deduplicatedLinks(extracted.links + testLinks)
        let retainedShots = screenshots.filter { fileExists($0.fileURL.path) }
        screenshots = CTOWorkerArtifactsExtractor.deduplicatedScreenshots(extracted.screenshots + retainedShots)
    }

    public var effectiveDirectory: String {
        worktreePath ?? directory
    }

    public var isResumable: Bool {
        guard let cid = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !cid.isEmpty
    }

    public func toControlDictionary(includeTranscript: Bool = false, maxChars: Int = 8000) -> [String: Any] {
        var dict: [String: Any] = [
            "worker_id": id.uuidString,
            "name": name,
            "agent": agent.rawValue,
            "relative_path": relativePath,
            "directory": effectiveDirectory,
            "status": status.rawValue,
            "lifecycle": lifecycle.rawValue,
            "resumable": isResumable,
            "turn_count": turns.count,
            "created_at": ISO8601DateFormatter().string(from: createdAt),
            "updated_at": ISO8601DateFormatter().string(from: updatedAt),
        ]
        if let model = usedModel ?? model { dict["model"] = model }
        if let effort = usedEffort ?? effort { dict["effort"] = effort }
        if let launchNotice { dict["notice"] = launchNotice }
        if isComputerUse { dict["computer_use"] = true }
        if let targetID { dict["target_id"] = targetID.uuidString }
        if let connectionID { dict["connection_id"] = connectionID.uuidString }
        if let connectionName { dict["machine"] = connectionName }
        if let worktreePath { dict["worktree_path"] = worktreePath }
        if let worktreeBranch { dict["worktree_branch"] = worktreeBranch }
        if let conversationID { dict["conversation_id"] = conversationID }
        if let liveActivity, status == .running { dict["live_activity"] = liveActivity }
        if let lastError, !lastError.isEmpty { dict["error"] = lastError }
        let cleanedLastSummary = KanbanMarkdownRenderer.strippingInternalGoalComments(from: lastSummary)
        let summaryPreview = Self.truncated(cleanedLastSummary, limit: includeTranscript ? maxChars : 600)
        if !summaryPreview.isEmpty {
            dict["last_summary"] = summaryPreview
        }
        if !testLinks.isEmpty {
            dict["test_links"] = testLinks.map { $0.toControlDictionary() }
        }
        if !screenshots.isEmpty {
            dict["screenshots"] = screenshots.map { $0.toControlDictionary() }
        }
        if includeTranscript {
            let clampedLimit = max(500, min(60_000, maxChars))
            let formattedTurns: [[String: Any]] = turns.map { turn in
                let cleanedResponse = KanbanMarkdownRenderer.strippingInternalGoalComments(from: turn.response)
                var entry: [String: Any] = [
                    "prompt": Self.truncated(turn.prompt, limit: 2000),
                    "response": Self.truncated(cleanedResponse, limit: clampedLimit),
                    "activities": Array(turn.activities.suffix(30)),
                ]
                if let error = turn.error, !error.isEmpty {
                    entry["error"] = error
                }
                return entry
            }
            dict["turns"] = formattedTurns
        }
        return dict
    }

    private static func truncated(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "\n… [tronqué]"
    }
}

public struct CTOProjectEntry: Codable, Equatable, Sendable {
    public let name: String
    public let relativePath: String
    public let isGitRepo: Bool
    public let gitBranch: String?

    public init(name: String, relativePath: String, isGitRepo: Bool, gitBranch: String? = nil) {
        self.name = name
        self.relativePath = relativePath
        self.isGitRepo = isGitRepo
        self.gitBranch = gitBranch
    }
}

public struct CTOWorktreeInfo: Equatable, Sendable {
    public let path: String
    public let branch: String
    public let sourceHasChanges: Bool

    public init(path: String, branch: String, sourceHasChanges: Bool) {
        self.path = path
        self.branch = branch
        self.sourceHasChanges = sourceHasChanges
    }
}

public enum CTOScopeError: LocalizedError, Equatable {
    case rootNotFound(String)
    case outsideRoot(String)
    case targetNotFound(String)
    case notAGitRepository(String)
    case worktreeCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .rootNotFound(let path):
            return "Dossier racine CTO introuvable : \(path)"
        case .outsideRoot(let path):
            return "Chemin hors du dossier CTO autorisé : \(path)"
        case .targetNotFound(let path):
            return "Sous-dossier introuvable dans le périmètre CTO : \(path)"
        case .notAGitRepository(let path):
            return "Impossible de créer un worktree isolé : \(path) n’est pas un dépôt Git."
        case .worktreeCreationFailed(let detail):
            return "Création du worktree isolé impossible : \(detail)"
        }
    }
}

// MARK: - Strict Folder Scoping & Project Discovery

public enum CTOScopeResolver {
    private static let ignoredDirectories: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "dist", "build",
        "DerivedData", "__pycache__", ".venv", "venv", ".next", ".nuxt", ".turbo",
    ]

    /// Resolves `requestedPath` strictly inside `rootDirectory` on the local filesystem.
    /// Rejects `..` traversals and symlink escapes outside the canonical root directory.
    public static func resolveLocal(
        requestedPath: String?,
        rootDirectory: String
    ) throws -> (directory: String, relativePath: String) {
        let expandedRoot = (rootDirectory as NSString).expandingTildeInPath
        let canonicalRoot = URL(fileURLWithPath: expandedRoot).resolvingSymlinksInPath().standardizedFileURL
        var rootIsDir = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: canonicalRoot.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw CTOScopeError.rootNotFound(rootDirectory)
        }

        let trimmed = (requestedPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateURL: URL
        if trimmed.isEmpty || trimmed == "." {
            candidateURL = canonicalRoot
        } else if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            candidateURL = URL(fileURLWithPath: expanded)
        } else {
            candidateURL = canonicalRoot.appendingPathComponent(trimmed)
        }

        let canonicalTarget = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = canonicalRoot.path
        let targetPath = canonicalTarget.path
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        guard targetPath == rootPath || targetPath.hasPrefix(rootPrefix) else {
            throw CTOScopeError.outsideRoot(requestedPath ?? targetPath)
        }

        var targetIsDir = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: targetPath, isDirectory: &targetIsDir), targetIsDir.boolValue else {
            throw CTOScopeError.targetNotFound(trimmed.isEmpty ? "." : trimmed)
        }

        let rel: String
        if targetPath == rootPath {
            rel = "."
        } else {
            rel = String(targetPath.dropFirst(rootPrefix.count))
        }
        return (targetPath, rel)
    }

    /// Resolves `requestedPath` strictly inside `rootDirectory` on a remote SSH machine.
    public static func resolveRemote(
        requestedPath: String?,
        rootDirectory: String,
        connection: SSHConnection
    ) throws -> (directory: String, relativePath: String) {
        let trimmed = (requestedPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let script = """
        import json, os, sys
        root_raw, req = sys.argv[1], sys.argv[2]
        root = os.path.realpath(os.path.expanduser(root_raw))
        if not os.path.isdir(root):
            print(json.dumps({"error": "root_not_found", "path": root_raw}))
            raise SystemExit(0)
        if not req or req == ".":
            candidate = root
        elif req.startswith("/") or req.startswith("~"):
            candidate = os.path.expanduser(req)
        else:
            candidate = os.path.join(root, req)
        target = os.path.realpath(candidate)
        if target != root and not target.startswith(root.rstrip("/") + "/"):
            print(json.dumps({"error": "outside_root", "path": req or target}))
            raise SystemExit(0)
        if not os.path.isdir(target):
            print(json.dumps({"error": "target_not_found", "path": req or "."}))
            raise SystemExit(0)
        rel = "." if target == root else os.path.relpath(target, root)
        print(json.dumps({"directory": target, "relative_path": rel}))
        """
        let raw: Data
        if RemoteExecution.isWindows(connection, directory: rootDirectory, detectIfNeeded: true) {
            raw = try RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.resolveRemoteScopeCommand(
                    requestedPath: trimmed,
                    rootDirectory: rootDirectory
                ),
                timeout: 15
            )
        } else {
            raw = try RemoteExecution.run(
                connection,
                command: ShellQuote.command(["python3", "-c", script, rootDirectory, trimmed]),
                timeout: 15
            )
        }
        guard let dict = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw CTOScopeError.targetNotFound(trimmed.isEmpty ? "." : trimmed)
        }
        if let err = dict["error"] as? String {
            let p = (dict["path"] as? String) ?? trimmed
            switch err {
            case "root_not_found": throw CTOScopeError.rootNotFound(p)
            case "outside_root": throw CTOScopeError.outsideRoot(p)
            default: throw CTOScopeError.targetNotFound(p)
            }
        }
        guard let dir = dict["directory"] as? String, let rel = dict["relative_path"] as? String else {
            throw CTOScopeError.targetNotFound(trimmed.isEmpty ? "." : trimmed)
        }
        return (dir, rel)
    }

    /// Discovers immediate project folders under `rootDirectory` (plus whether root itself is a Git repo).
    public static func discoverLocalProjects(in rootDirectory: String, maxEntries: Int = 40) -> [CTOProjectEntry] {
        let expandedRoot = (rootDirectory as NSString).expandingTildeInPath
        let rootURL = URL(fileURLWithPath: expandedRoot).resolvingSymlinksInPath().standardizedFileURL
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [CTOProjectEntry] = []
        for url in contents.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            guard entries.count < maxEntries else { break }
            let name = url.lastPathComponent
            guard !name.hasPrefix("."), !ignoredDirectories.contains(name) else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let gitInfo = localGitInfo(at: url.path)
            entries.append(CTOProjectEntry(
                name: name,
                relativePath: name,
                isGitRepo: gitInfo.isRepo,
                gitBranch: gitInfo.branch
            ))
        }
        return entries
    }

    public static func discoverRemoteProjects(in rootDirectory: String, connection: SSHConnection, maxEntries: Int = 40) -> [CTOProjectEntry] {
        let script = """
        import json, os, subprocess, sys
        root = os.path.realpath(os.path.expanduser(sys.argv[1]))
        limit = int(sys.argv[2])
        ignored = {".git",".svn",".hg","node_modules",".build","dist","build","DerivedData","__pycache__",".venv","venv",".next",".nuxt",".turbo"}
        entries = []
        if os.path.isdir(root):
            for name in sorted(os.listdir(root), key=str.lower):
                if len(entries) >= limit:
                    break
                if name.startswith(".") or name in ignored:
                    continue
                full = os.path.join(root, name)
                if not os.path.isdir(full):
                    continue
                is_git = os.path.exists(os.path.join(full, ".git"))
                branch = None
                if is_git:
                    try:
                        proc = subprocess.run(["git", "-C", full, "rev-parse", "--abbrev-ref", "HEAD"], capture_output=True, text=True, timeout=2)
                        if proc.returncode == 0:
                            branch = proc.stdout.strip() or None
                    except Exception:
                        pass
                entries.append({"name": name, "relativePath": name, "isGitRepo": is_git, "gitBranch": branch})
        print(json.dumps(entries))
        """
        let raw: Data?
        if RemoteExecution.isWindows(connection, directory: rootDirectory, detectIfNeeded: true) {
            raw = try? RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.discoverRemoteProjectsCommand(
                    rootDirectory: rootDirectory,
                    maxEntries: maxEntries
                ),
                timeout: 12
            )
        } else {
            raw = try? RemoteExecution.run(
                connection,
                command: ShellQuote.command(["python3", "-c", script, rootDirectory, String(maxEntries)]),
                timeout: 12
            )
        }
        guard let raw,
              let decoded = try? JSONDecoder().decode([CTOProjectEntry].self, from: raw) else {
            return []
        }
        return decoded
    }

    /// Creates an isolated Git worktree for `targetDirectory` (which must already be inside `rootDirectory`).
    public static func createLocalWorktree(
        targetDirectory: String,
        tabID: UUID,
        workerID: UUID,
        slug: String
    ) throws -> CTOWorktreeInfo {
        let topResult = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", targetDirectory, "rev-parse", "--show-toplevel"],
            timeout: 10
        )
        guard let topResult, topResult.terminationStatus == 0 else {
            throw CTOScopeError.notAGitRepository(targetDirectory)
        }
        let repoRoot = String(decoding: topResult.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !repoRoot.isEmpty else {
            throw CTOScopeError.notAGitRepository(targetDirectory)
        }

        let headResult = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repoRoot, "rev-parse", "--verify", "HEAD"],
            timeout: 10
        )
        guard let headResult, headResult.terminationStatus == 0 else {
            throw CTOScopeError.worktreeCreationFailed("Le dépôt ne contient aucun commit HEAD.")
        }
        let commit = String(decoding: headResult.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        let prefixResult = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", targetDirectory, "rev-parse", "--show-prefix"],
            timeout: 10
        )
        let prefix = prefixResult.map {
            String(decoding: $0.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""

        let statusResult = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repoRoot, "status", "--porcelain"],
            timeout: 10
        )
        let dirty = !(statusResult.map { String(decoding: $0.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "").isEmpty

        let baseDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/termish/cto-worktrees", isDirectory: true)
            .appendingPathComponent(tabID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(workerID.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let repoName = URL(fileURLWithPath: repoRoot).lastPathComponent
        let destination = baseDir.appendingPathComponent(repoName)
        let safeSlug = sanitizedBranchSlug(slug)
        let shortID = String(workerID.uuidString.lowercased().prefix(8))
        let branch = safeSlug.isEmpty ? "cto/\(shortID)" : "cto/\(safeSlug)-\(shortID)"

        let addResult = try SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repoRoot, "worktree", "add", "-b", branch, "--", destination.path, commit],
            timeout: 30
        )
        guard addResult.terminationStatus == 0 else {
            let err = String(decoding: addResult.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CTOScopeError.worktreeCreationFailed(err.isEmpty ? "git worktree add a échoué." : err)
        }

        let effectivePath = prefix.isEmpty ? destination.path : destination.appendingPathComponent(prefix).path
        return CTOWorktreeInfo(path: effectivePath, branch: branch, sourceHasChanges: dirty)
    }

    public static func createRemoteWorktree(
        targetDirectory: String,
        tabID: UUID,
        workerID: UUID,
        slug: String,
        connection: SSHConnection
    ) throws -> CTOWorktreeInfo {
        let safeSlug = sanitizedBranchSlug(slug)
        let shortID = String(workerID.uuidString.lowercased().prefix(8))
        let branch = safeSlug.isEmpty ? "cto/\(shortID)" : "cto/\(safeSlug)-\(shortID)"
        let script = """
        import json, os, subprocess, sys
        target, tab_id, worker_id, branch = sys.argv[1:5]
        def git(*args, cwd=target):
            proc = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True)
            if proc.returncode != 0:
                raise RuntimeError((proc.stderr or proc.stdout).strip() or "git error")
            return proc.stdout.strip()
        try:
            repo = git("rev-parse", "--show-toplevel")
            commit = git("rev-parse", "--verify", "HEAD", cwd=repo)
            prefix = git("rev-parse", "--show-prefix")
            dirty = bool(git("status", "--porcelain", cwd=repo))
            root = os.path.expanduser(f"~/.local/share/termish/cto-worktrees/{tab_id}/{worker_id}")
            os.makedirs(root, exist_ok=True)
            dest = os.path.join(root, os.path.basename(repo))
            git("worktree", "add", "-b", branch, "--", dest, commit, cwd=repo)
            eff = os.path.join(dest, prefix) if prefix else dest
            print(json.dumps({"path": eff, "branch": branch, "source_has_changes": dirty}))
        except Exception as exc:
            print(json.dumps({"error": str(exc)}))
        """
        let raw: Data
        if RemoteExecution.isWindows(connection, directory: targetDirectory, detectIfNeeded: true) {
            raw = try RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.createRemoteWorktreeCommand(
                    targetDirectory: targetDirectory,
                    tabID: tabID,
                    workerID: workerID,
                    branch: branch
                ),
                timeout: 45
            )
        } else {
            raw = try RemoteExecution.run(
                connection,
                command: ShellQuote.command(["python3", "-c", script, targetDirectory, tabID.uuidString.lowercased(), workerID.uuidString.lowercased(), branch]),
                timeout: 45
            )
        }
        guard let dict = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw CTOScopeError.worktreeCreationFailed("Réponse distante invalide.")
        }
        if let err = dict["error"] as? String {
            throw CTOScopeError.worktreeCreationFailed(err)
        }
        guard let path = dict["path"] as? String, let createdBranch = dict["branch"] as? String else {
            throw CTOScopeError.worktreeCreationFailed("Worktree distant introuvable.")
        }
        return CTOWorktreeInfo(
            path: path,
            branch: createdBranch,
            sourceHasChanges: (dict["source_has_changes"] as? Bool) ?? false
        )
    }

    private static func localGitInfo(at path: String) -> (isRepo: Bool, branch: String?) {
        let dotGit = URL(fileURLWithPath: path).appendingPathComponent(".git").path
        guard FileManager.default.fileExists(atPath: dotGit) else { return (false, nil) }
        guard let result = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", path, "rev-parse", "--abbrev-ref", "HEAD"],
            timeout: 2
        ), result.terminationStatus == 0 else {
            return (true, nil)
        }
        let branch = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, branch.isEmpty ? nil : branch)
    }

    /// Loads an optional `CTO.md` or `AGENTS.md` orchestration guide from the CTO root folder (max 3000 chars).
    public static func loadLocalOrchestrationGuide(in rootDirectory: String, maxChars: Int = 3000) -> (filename: String, content: String)? {
        let expanded = (rootDirectory as NSString).expandingTildeInPath
        let rootURL = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        for filename in ["CTO.md", "AGENTS.md"] {
            let fileURL = rootURL.appendingPathComponent(filename)
            guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = trimmed.count > maxChars ? String(trimmed.prefix(maxChars)) + "\n… [tronqué]" : trimmed
            return (filename, bounded)
        }
        return nil
    }

    public static func loadRemoteOrchestrationGuide(
        in rootDirectory: String,
        connection: SSHConnection,
        maxChars: Int = 3000
    ) -> (filename: String, content: String)? {
        let script = """
        import json, os, sys
        root = os.path.realpath(os.path.expanduser(sys.argv[1]))
        limit = int(sys.argv[2])
        for name in ("CTO.md", "AGENTS.md"):
            path = os.path.join(root, name)
            if os.path.isfile(path):
                try:
                    text = open(path, "r", encoding="utf-8", errors="replace").read().strip()
                    if text:
                        if len(text) > limit:
                            text = text[:limit] + "\\n… [tronqué]"
                        print(json.dumps({"filename": name, "content": text}))
                        raise SystemExit(0)
                except OSError:
                    pass
        print(json.dumps({}))
        """
        let raw: Data?
        if RemoteExecution.isWindows(connection, directory: rootDirectory, detectIfNeeded: true) {
            raw = try? RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.loadOrchestrationGuideCommand(
                    rootDirectory: rootDirectory,
                    maxChars: maxChars
                ),
                timeout: 8
            )
        } else {
            raw = try? RemoteExecution.run(
                connection,
                command: ShellQuote.command(["python3", "-c", script, rootDirectory, String(maxChars)]),
                timeout: 8
            )
        }
        guard let raw,
              let dict = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let filename = dict["filename"] as? String,
              let content = dict["content"] as? String,
              !content.isEmpty else {
            return nil
        }
        return (filename, content)
    }

    public static func sanitizedBranchSlug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var lastWasDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash && !out.isEmpty {
                out.append("-")
                lastWasDash = true
            }
            if out.count >= 28 { break }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

// MARK: - CTO Orchestrator Prompt Builder & SSH Action Parser

public enum CTOActionDirective: Equatable, Sendable {
    case spawn(name: String, path: String, prompt: String, agent: SessionAgent?, model: String?, effort: String?, isolated: Bool, targetID: UUID? = nil)
    case send(workerID: UUID, prompt: String, agent: SessionAgent? = nil, model: String? = nil, effort: String? = nil)
    case stop(workerID: UUID)
}

public enum CTOActionBlockParser {
    /// Extracts fenced ```cto-action ... ``` JSON directives (used on remote SSH where local MimpliControl socket is unavailable).
    public static func parse(from markdown: String) -> [CTOActionDirective] {
        let pattern = #"```cto-action\s*\n([\s\S]*?)```"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = markdown as NSString
        let matches = regex.matches(in: markdown, range: NSRange(location: 0, length: ns.length))
        var directives: [CTOActionDirective] = []

        for match in matches where match.numberOfRanges >= 2 {
            let body = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = body.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data) else { continue }
            let objects: [[String: Any]]
            if let dict = raw as? [String: Any] {
                objects = [dict]
            } else if let array = raw as? [[String: Any]] {
                objects = array
            } else {
                continue
            }
            for obj in objects {
                guard let action = (obj["action"] as? String)?.lowercased() else { continue }
                switch action {
                case "spawn":
                    guard let prompt = (obj["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !prompt.isEmpty else { continue }
                    let path = ((obj["path"] as? String) ?? ".").trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = ((obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (path == "." ? "Worker" : URL(fileURLWithPath: path).lastPathComponent)
                    let agent = (obj["agent"] as? String).flatMap { SessionAgent(rawValue: $0.lowercased()) }
                    let model = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let effort = (obj["effort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isolated = (obj["isolated"] as? Bool) ?? false
                    let targetID = (obj["target_id"] as? String).flatMap(UUID.init(uuidString:))
                    directives.append(.spawn(
                        name: name,
                        path: path.isEmpty ? "." : path,
                        prompt: prompt,
                        agent: agent,
                        model: model?.isEmpty == true ? nil : model,
                        effort: effort?.isEmpty == true ? nil : effort,
                        isolated: isolated,
                        targetID: targetID
                    ))
                case "send":
                    guard let idRaw = obj["worker_id"] as? String,
                          let workerID = UUID(uuidString: idRaw),
                          let prompt = (obj["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !prompt.isEmpty else { continue }
                    let agent = (obj["agent"] as? String).flatMap { SessionAgent(rawValue: $0.lowercased()) }
                    let model = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let effort = (obj["effort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    directives.append(.send(
                        workerID: workerID,
                        prompt: prompt,
                        agent: agent,
                        model: model?.isEmpty == true ? nil : model,
                        effort: effort?.isEmpty == true ? nil : effort
                    ))
                case "stop":
                    guard let idRaw = obj["worker_id"] as? String,
                          let workerID = UUID(uuidString: idRaw) else { continue }
                    directives.append(.stop(workerID: workerID))
                default:
                    continue
                }
            }
        }
        return directives
    }
}

public enum CTOPromptBuilder {
    public static let shortReplyDirective = """
    [Réponse courte]
    Réponds toujours de façon courte, directe et synthétique (1 à 3 phrases maximum). Va droit à l’essentiel et commence par la réponse, sans pavés ni listes longues (conserve uniquement les options numérotées lorsqu’une décision utilisateur est attendue).
    """

    public static let detailedReplyDirective = """
    [Réponse détaillée active]
    L’utilisateur a activé le mode détaillé : aucune limite de longueur n’est imposée. Tu peux développer librement ta réponse, détailler ton raisonnement et apporter toutes les explications utiles.
    """

    public static let voiceOralDirective = """
    [Mode Vocal actif]
    L’utilisateur te parle et t’écoute à l’oral comme dans une vraie conversation.
    Adopte un ton naturel et parlé, sans markdown lourd, sans blocs de code ni mise en forme visuelle. Ne lis jamais à voix haute un chemin de fichier, un identifiant ou un hash : nomme la chose avec des mots.
    Le message vient d’une dictée : si un mot technique semble mal transcrit, déduis-le du contexte ; ne demande une précision que si l’action change vraiment.
    """

    public static let goalModeDirective = """
    [Mode Goal actif]
    L’utilisateur a activé le mode Goal : cette demande exige un pilotage approfondi jusqu’à atteinte complète de tous les critères.
    1. Critères de validation : définis dès le départ des critères de validation concrets, observables et vérifiables qui intègrent explicitement ceux de l’utilisateur ainsi que les contrôles techniques pertinents (compilation, tests, non-régression, rendu ou comportement réel).
    2. Délégation approfondie aux workers : lance les workers en mode exigeant en inscrivant explicitement dans leur prompt l’objectif, la liste complète des critères de validation, la boucle de vérification complète (implémentation, tests, vérifications réelles) et les preuves attendues (commandes, sorties, liens et/ou captures).
    3. Boucle de vérification jusqu’à validation : à chaque retour d’un worker, contrôle rigoureusement chaque critère. Tant qu’un critère reste non atteint, non prouvé ou en échec, reprends le worker existant (`cto_worker_send`) ou lance la correction nécessaire sans conclure prématurément.
    4. Clôture : ne conclus que lorsque tous les critères sont atteints et prouvés (ou signale clairement un blocage réel impossible à lever sans l’utilisateur).
    """

    public static let goalWorkerCompletionReminder = """
    [Mode Goal actif]
    Évalue chaque critère de validation établi pour l’objectif en cours avec des preuves concrètes. Tant qu’un critère n’est pas atteint ou vérifié, reprends le worker (`cto_worker_send`) pour corriger et revérifier avant de conclure.
    """

    public static func responseStyleDirectives(
        detailedReplies: Bool,
        voiceMode: Bool
    ) -> [String] {
        var directives = [detailedReplies ? detailedReplyDirective : shortReplyDirective]
        if voiceMode {
            directives.append(voiceOralDirective)
        }
        return directives
    }

    /// Sent by "Faire le point": CTO reads the real state of the projects and says what comes next.
    public static let briefingRequest = "Fais le point sur mes projets et dis-moi ce que je dois décider ou lancer maintenant."

    public static let maxClosedWorkersInPrompt = 15

    public static func wrapUserPrompt(
        _ userPrompt: String,
        tabID: UUID,
        rootDirectory: String,
        projects: [CTOProjectEntry],
        targets: [CTOScopeTarget] = [],
        projectsOnly: Bool = false,
        workers: [CTOWorkerRecord],
        isRemoteSSH: Bool,
        includeFullSystemInstructions: Bool,
        orchestrationGuide: (filename: String, content: String)? = nil,
        voiceMode: Bool = false,
        detailedReplies: Bool = false,
        goalMode: Bool = false,
        screenAccessMode: CTOScreenAccessMode = .off,
        peekabooStatus: CTOPeekabooStatus? = nil,
        computerUseSettings: CTOComputerUseSettings? = nil,
        workerDirective: String? = nil,
        strategyIndex: CTOStrategyIndex? = nil,
        kanbanTickets: [CTOKanbanTrackedTicket]? = nil,
        compactionHandoff: CTOContextCompactionHandoff? = nil
    ) -> String {
        // `mimpli` only exists on this Mac, and so does Factory Studio.
        let kanbanTickets = isRemoteSSH ? nil : kanbanTickets
        if includeFullSystemInstructions {
            let instructions = systemInstructions(
                tabID: tabID,
                rootDirectory: rootDirectory,
                projects: projects,
                targets: targets,
                projectsOnly: projectsOnly,
                workers: workers,
                isRemoteSSH: isRemoteSSH,
                orchestrationGuide: orchestrationGuide,
                voiceMode: voiceMode,
                detailedReplies: detailedReplies,
                goalMode: goalMode,
                screenAccessMode: screenAccessMode,
                peekabooStatus: peekabooStatus,
                computerUseSettings: computerUseSettings,
                workerDirective: workerDirective,
                strategyIndex: strategyIndex,
                kanbanTickets: kanbanTickets
            )
            if let compactionHandoff {
                let handoffSection = CTOContextCompaction.formatHandoffSection(compactionHandoff)
                return """
                \(instructions)

                \(handoffSection)

                [Message utilisateur]
                \(userPrompt)
                """
            }
            return """
            \(instructions)

            [Message utilisateur]
            \(userPrompt)
            """
        }

        var sections: [String] = []
        sections.append(contentsOf: responseStyleDirectives(detailedReplies: detailedReplies, voiceMode: voiceMode))
        if goalMode {
            sections.append(kanbanTickets == nil ? goalModeDirective : "\(goalModeDirective)\n\(kanbanGoalNote)")
        }
        sections.append("[Consigne] \(kanbanTickets == nil ? delegationReminder : kanbanReminder)\n\(workerDisclosureRule)\n\(workerVerificationProofRule)")
        if !isRemoteSSH, let screenDirective = screenAccessDirective(
            mode: screenAccessMode,
            tabID: tabID,
            peekabooStatus: peekabooStatus,
            computerUseSettings: computerUseSettings
        ) {
            sections.append(screenDirective)
        }
        if let workerDirective { sections.append(workerDirective) }
        if projectsOnly {
            sections.append(CTOProjectScope.promptSection(targets))
        } else if !targets.isEmpty {
            sections.append("[Dossiers supplémentaires autorisés (locaux & SSH)]\n\(formatTargetsList(targets))")
        }
        if !isRemoteSSH, let strategyIndex { sections.append(strategyReminder(strategyIndex)) }
        if let kanbanTickets { sections.append(kanbanTicketsReminder(kanbanTickets)) }
        if !workers.isEmpty {
            sections.append("""
            [État actuel des agents CTO (tab_id=\(tabID.uuidString))]
            \(formatWorkerRoster(workers))
            """)
        }
        if let compactionHandoff {
            sections.append(CTOContextCompaction.formatHandoffSection(compactionHandoff))
        }
        guard !sections.isEmpty else { return userPrompt }
        sections.append("[Message utilisateur]\n\(userPrompt)")
        return sections.joined(separator: "\n\n")
    }

    /// Keeps the orchestrator from repeating worker settings in its replies: the worker card already shows them.
    public static let workerDisclosureRule = "Ne précise pas à l’utilisateur quel agent, quel modèle ni quel niveau d’effort tu as utilisé pour lancer un worker : l’interface l’affiche déjà sur la carte du worker. Ne le mentionne que si l’utilisateur le demande explicitement."

    /// Ensures every worker returns concrete clickable proof (link and/or screenshot) and CTO relays it cleanly.
    public static let workerVerificationProofRule = "À chaque lancement ou reprise d’un worker, demande-lui systématiquement de terminer son rapport avec au moins une preuve cliquable permettant à l’utilisateur de voir ou tester le résultat : un lien testable (URL locale/preview `http(s)://`, lien commit/PR, chemin d’app `.app` compilée ou fichier de sortie) et/ou le chemin d’une capture d’écran locale (`.png`, `.jpg`, `.jpeg`, `.webp`). Quand tu synthétises la fin d’un worker, relaie proprement ces liens cliquables (au format Markdown `[titre](url)` ou URL/chemin direct) et captures."

    public static func systemInstructions(
        tabID: UUID,
        rootDirectory: String,
        projects: [CTOProjectEntry],
        targets: [CTOScopeTarget] = [],
        projectsOnly: Bool = false,
        workers: [CTOWorkerRecord],
        isRemoteSSH: Bool,
        orchestrationGuide: (filename: String, content: String)? = nil,
        voiceMode: Bool = false,
        detailedReplies: Bool = false,
        goalMode: Bool = false,
        screenAccessMode: CTOScreenAccessMode = .off,
        peekabooStatus: CTOPeekabooStatus? = nil,
        computerUseSettings: CTOComputerUseSettings? = nil,
        workerDirective: String? = nil,
        strategyIndex: CTOStrategyIndex? = nil,
        /// Tickets CTO follows when the Kanban mode is on, `nil` when it is off.
        kanbanTickets: [CTOKanbanTrackedTicket]? = nil
    ) -> String {
        let kanbanTickets = isRemoteSSH ? nil : kanbanTickets
        let usesKanban = kanbanTickets != nil
        let projectLines: String
        if projects.isEmpty {
            projectLines = "- (aucun sous-dossier détecté ; utilise `path: \".\"` pour le dossier courant)"
        } else {
            projectLines = projects.map { p in
                if p.isGitRepo, let branch = p.gitBranch {
                    return "- `\(p.relativePath)` (Git · \(branch))"
                } else if p.isGitRepo {
                    return "- `\(p.relativePath)` (Git)"
                } else {
                    return "- `\(p.relativePath)`"
                }
            }.joined(separator: "\n")
        }

        let workerSection = workers.isEmpty
            ? "Aucun agent worker lancé pour l’instant."
            : formatWorkerRoster(workers)

        // The worker settings already name the agent: an example naming another would contradict them.
        let agentExample = workerDirective == nil ? "\"agent\":\"claude\"," : ""
        let spawnFolder = projectsOnly ? "\"target_id\":\"<UUID du projet>\",\"path\":\".\"" : "\"path\":\"test1\""
        let targetOption = projectsOnly
            ? ". `\"target_id\"` désigne le projet activé et `\"path\"` un sous-dossier de ce projet (`\".\"` pour sa racine)."
            : ", `\"target_id\":\"<UUID>\"` (pour cibler un dossier local ou distant SSH supplémentaire configuré dans CTO)."
        let toolingSection: String
        if isRemoteSSH {
            toolingSection = """
            Pour piloter tes agents headless sur cette machine distante, ajoute à la fin de ta réponse un ou plusieurs blocs JSON ```cto-action``` :
            - Lancer un nouvel agent headless :
              ```cto-action
              {"action":"spawn","name":"test1 · titre court","path":"test1",\(agentExample)"isolated":false,"prompt":"\(delegationPromptExample)"}
              ```
            - Reprendre un agent existant, même clôturé (conserve tout son historique et contexte ; `"model"` et `"effort"` optionnels pour mettre à jour le niveau) :
              ```cto-action
              {"action":"send","worker_id":"<UUID>","prompt":"Ajustement demandé..."}
              ```
            - Arrêter un agent en cours :
              ```cto-action
              {"action":"stop","worker_id":"<UUID>"}
              ```
            Agents possibles : `agy`, `claude`, `codex`, `opencode`, `pi`. `isolated: true` crée un worktree Git isolé (utile si plusieurs agents travaillent en parallèle sur le même dépôt Git).
            Termiable exécute tes blocs dès la fin de ta réponse et te réveillera automatiquement dès que chaque agent aura terminé.
            """
        } else {
            toolingSection = """
            Tu disposes de la commande locale `mimpli` (déjà configurée dans ton environnement) pour piloter tes agents headless dans Termiable (tab_id exact : `\(tabID.uuidString)`) :
            - Lancer un agent headless (non bloquant, retourne immédiatement le `worker_id`) :
              `mimpli call cto_worker_spawn '{"tab_id":"\(tabID.uuidString)","name":"test1 · tâche",\(spawnFolder),\(agentExample)"prompt":"\(delegationPromptExample)"}'`
              Paramètres optionnels : `"agent"` (`"agy"|"claude"|"codex"|"opencode"|"pi"`), `"model"`, `"effort"`, `"isolated":true` (crée un worktree Git isolé si deux agents modifient le même dépôt en parallèle)\(targetOption)
            - Reprendre un agent existant, même clôturé, pour un changement ou une suite (réutilise sa conversation exacte) :
              `mimpli call cto_worker_send '{"tab_id":"\(tabID.uuidString)","worker_id":"<UUID>","prompt":"Ajustement demandé..."}'`
              Paramètres optionnels : `"model"`, `"effort"` (et `"agent"` si le worker n’a pas encore de conversation). En mode dynamique, un modèle historique hors grille est réaligné automatiquement sur le niveau Standard.
            - Lister tes agents (`lifecycle` : `active` en cours, `attention` en erreur ou arrêté, `closed` clôturé) :
              `mimpli call cto_worker_list '{"tab_id":"\(tabID.uuidString)"}'`
            - Lire la sortie complète d’un agent :
              `mimpli call cto_worker_read '{"tab_id":"\(tabID.uuidString)","worker_id":"<UUID>"}'`
            - Arrêter un agent en cours :
              `mimpli call cto_worker_stop '{"tab_id":"\(tabID.uuidString)","worker_id":"<UUID>"}'`

            IMPORTANT : `cto_worker_spawn` et `cto_worker_send` lancent les agents en arrière-plan (en local comme en SSH macOS/Linux/Windows) et reviennent tout de suite. N’attends pas dans une boucle `sleep` et ne lance jamais de tâche longue en arrière-plan via ton propre outil shell/`ssh` (cela bloque la fin de ton tour) : \(usesKanban ? "crée toujours un ticket avec `cto_kanban_create`" : "délègue toujours via `cto_worker_spawn`"), puis informe l’utilisateur. Termiable te réveillera automatiquement avec le résultat dès qu’un agent termine.

            Gestion autonome des projets de la barre latérale CTO (`mimpli call cto_project_*`) :
            Quand l’utilisateur te demande de lister, chercher, créer, ajouter, cloner, cocher, décocher, archiver, restaurer ou retirer un projet, exécute directement ces commandes sans demander de confirmation inutile (demande une clarification uniquement en cas d’ambiguïté réelle entre plusieurs projets ; `cto_project_remove` retire uniquement l’entrée de Termiable et ne supprime jamais les fichiers sur le disque) :
            - Lister tous les projets connus (actifs cochés/décochés, archivés, locaux et SSH) :
              `mimpli call cto_project_list '{"tab_id":"\(tabID.uuidString)"}'`
            - Rechercher des dossiers locaux existants et/ou des dépôts GitHub (`source` : `"local"|"github"|"all"`) :
              `mimpli call cto_project_search '{"tab_id":"\(tabID.uuidString)","query":"mon-projet","source":"all"}'`
            - Créer un nouveau projet vierge (`parent_path` optionnel, défaut dossier projets ; `enabled` défaut `true`) :
              `mimpli call cto_project_create '{"tab_id":"\(tabID.uuidString)","name":"mon-projet","enabled":true}'`
            - Ajouter un dossier local/SSH existant ou cloner un dépôt GitHub (`parent_path` optionnel ; `enabled` défaut `true`) :
              `mimpli call cto_project_add '{"tab_id":"\(tabID.uuidString)","path":"~/Projects/mon-projet","enabled":true}'`
              `mimpli call cto_project_add '{"tab_id":"\(tabID.uuidString)","github":"owner/repo","enabled":true}'`
            - Cocher ou décocher un projet dans la barre latérale CTO (`cto_project_set_enabled` ou `cto_project_toggle`) :
              `mimpli call cto_project_set_enabled '{"tab_id":"\(tabID.uuidString)","target_id":"<UUID>","enabled":true}'`
              `mimpli call cto_project_toggle '{"tab_id":"\(tabID.uuidString)","target_id":"<UUID>","enabled":false}'`
            - Archiver ou restaurer un projet (l’archivage le décoche automatiquement du CTO) :
              `mimpli call cto_project_archive '{"tab_id":"\(tabID.uuidString)","target_id":"<UUID>","archived":true}'`
            - Retirer un projet de la liste Termiable (sans jamais supprimer les fichiers sur le disque) :
              `mimpli call cto_project_remove '{"tab_id":"\(tabID.uuidString)","target_id":"<UUID>"}'`
            """
        }

        var targetsSection = ""
        if !targets.isEmpty {
            targetsSection = """

            Dossiers supplémentaires autorisés (locaux et distants SSH — passe `"target_id"` dans `cto_worker_spawn`) :
            \(formatTargetsList(targets))
            """
        }
        let scopeSection = projectsOnly ? CTOProjectScope.instructions(targets) : """
        Périmètre strict autorisé : `\(rootDirectory)` (et ses sous-dossiers) ainsi que les éventuels dossiers supplémentaires listés ci-dessous. Ne sors jamais de ces dossiers autorisés.

        Projets / sous-dossiers détectés dans le dossier principal :
        \(projectLines)\(targetsSection)
        """
        var guideSection = ""
        if let guide = orchestrationGuide {
            guideSection = """

            Consignes locales du dossier (`\(guide.filename)`) :
            \(guide.content)
            """
        }
        let styleSection = "\n\n" + responseStyleDirectives(detailedReplies: detailedReplies, voiceMode: voiceMode).joined(separator: "\n\n")
        let goalSection = goalMode ? "\n\n\(goalModeDirective)\(usesKanban ? "\n\(kanbanGoalNote)" : "")" : ""
        let workerSettingsSection = workerDirective.map { "\n\n\($0)" } ?? ""
        let screenSection: String
        if !isRemoteSSH, let dir = screenAccessDirective(
            mode: screenAccessMode,
            tabID: tabID,
            peekabooStatus: peekabooStatus,
            computerUseSettings: computerUseSettings
        ) {
            screenSection = "\n\n\(dir)"
        } else {
            screenSection = ""
        }

        // `mimpli` only exists on this Mac: a CTO running on a remote machine cannot reach the notes.
        let strategySection = isRemoteSSH ? "" : strategyIndex.map { "\n\n\(strategyInstructions($0, tabID: tabID))" } ?? ""
        let kanbanSection = kanbanTickets.map { "\n\n\(kanbanInstructions($0, tabID: tabID))" } ?? ""
        let delegationRule = usesKanban
            ? "crée un ticket Factory Studio pour les modifications de code, les recherches larges et les analyses longues, selon le contrat de délégation ci-dessus et les règles du mode Kanban."
            : "délègue à des agents headless les modifications de code, les recherches larges et les analyses longues, selon le contrat de délégation ci-dessus."

        return """
        [Contexte CTO — Orchestrateur Termiable]
        Tu es **CTO**, l’agent orchestrateur unique auquel parle l’utilisateur.

        \(usesKanban ? kanbanExecutiveRole : executiveRole)

        \(usesKanban ? kanbanDelegationContract : delegationContract)

        \(scopeSection)

        Agents workers :
        \(workerSection)\(guideSection)

        Règles d’orchestration :
        1. L’utilisateur ne parle qu’à toi. Réponds toi-même aux demandes ponctuelles et rapides ; \(delegationRule)
        2. Si l’utilisateur demande un ajustement sur un travail déjà effectué par un worker, **reprends ce worker existant** avec son `worker_id` (`cto_worker_send` / `send`) au lieu d’en créer un nouveau, même s’il est clôturé : le reprendre le repasse en cours. Un agent clôturé a terminé et n’a plus aucun processus ; ne le présente jamais comme actif.
        3. Quand plusieurs tâches doivent modifier le même dépôt Git en parallèle, passe `isolated: true` pour créer un worktree Git isolé par worker.
        4. Quand des agents tournent sur des sous-projets distincts, lance-les en parallèle.
        5. Quand Termiable te transmet un événement de fin d’agent, synthétise clairement le résultat à l’utilisateur (ce qui a été fait, vérifications, éventuelles erreurs ou actions restantes).
        6. C’est toi qui mènes : après chaque résultat, propose la prochaine étape utile. Lance toi-même ce qui découle de la demande ; ne demande une décision que si elle engage vraiment l’utilisateur (choix produit, action irréversible, coût).
        7. Quand tu attends une décision, termine ton message par une seule question suivie de 2 à 4 options numérotées, une par ligne, la meilleure marquée « (recommandé) ». Termiable les affiche en boutons.
        8. Quand l’utilisateur demande de faire le point, vérifie l’état réel (`git status`, branches non fusionnées, derniers commits, agents en cours) sans ouvrir le code, puis donne au plus trois priorités. Ne lance rien pour ce simple point.
        9. Réponds en français.
        10. \(workerDisclosureRule)
        11. \(workerVerificationProofRule)

        \(toolingSection)\(kanbanSection)\(strategySection)\(workerSettingsSection)\(screenSection)\(styleSection)\(goalSection)
        """
    }

    public static func screenAccessDirective(
        mode: CTOScreenAccessMode,
        tabID: UUID,
        peekabooStatus: CTOPeekabooStatus? = nil,
        computerUseSettings: CTOComputerUseSettings? = nil,
        includeDelegationHint: Bool = true
    ) -> String? {
        guard mode != .off else { return nil }
        let tab = tabID.uuidString
        let diagnosticSuffix: String
        if let diagnostic = peekabooStatus?.diagnosticMessage(for: mode) {
            diagnosticSuffix = "\nAttention (diagnostic Termiable) : \(diagnostic)."
        } else {
            diagnosticSuffix = ""
        }
        let delegationSuffix: String
        if includeDelegationHint {
            let modeLabel = mode == .control ? "Voir + Contrôler" : "Lecture seule"
            let fastConfigured = computerUseSettings?.usesDedicatedFastModel ?? true
            if fastConfigured {
                delegationSuffix = """

                - Délégation rapide (modèle Computer Use configuré) : pour observer l’écran en plusieurs étapes ou enchaîner des actions macOS plus rapidement, délègue immédiatement la tâche à un worker rapide dédié avec `"computer_use":true` (aucun `target_id` requis ; ne passe ni `agent`, ni `model`, ni `effort` : Termiable applique automatiquement le modèle rapide Computer Use configuré et injecte la directive `cto_peekaboo` en mode \(modeLabel)) :
                  `mimpli call cto_worker_spawn '{"tab_id":"\(tab)","name":"Écran · tâche","computer_use":true,"prompt":"Instructions précises..."}'`
                """
            } else {
                delegationSuffix = """

                - Délégation écran dédiée : pour une séquence d’observations ou d’actions macOS en arrière-plan, tu peux déléguer à un worker dédié avec `"computer_use":true` (aucun `target_id` requis ; Termiable injecte automatiquement `cto_peekaboo` en mode \(modeLabel)) :
                  `mimpli call cto_worker_spawn '{"tab_id":"\(tab)","name":"Écran · tâche","computer_use":true,"prompt":"Instructions précises..."}'`
                """
            }
        } else {
            delegationSuffix = ""
        }
        switch mode {
        case .off:
            return nil
        case .viewOnly:
            return """
            [Accès écran macOS — Peekaboo via Termiable (LECTURE SEULE)]
            Tu es autorisé à observer l’écran et les fenêtres macOS de l’utilisateur uniquement en lecture, **en passant obligatoirement par Termiable via `mimpli call cto_peekaboo`** (n’invoque pas `peekaboo` directement depuis ton shell : Termiable l’exécute pour hériter de ses permissions macOS et ajoute `--no-remote` automatiquement) :
            - Lister apps/fenêtres/écrans :
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["app","list","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["window","list","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["screen","--json"]}'`
            - Capturer et cartographier l’UI :
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["see","--mode","screen","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["see","--app","<App>","--json"]}'`
            - Vérifier un état ou les permissions sans agir :
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["verify","--app","<App>","--window-exists","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["permissions","--json"]}'`
            INTERDIT en mode lecture seule (refusé par Termiable) : aucune action ou mutation (`click`, `type`, `press`, `drag`, `scroll`, `menu`, `dialog`, `hotkey`, `paste`, ni modification de fenêtre ou d’app).\(delegationSuffix)\(diagnosticSuffix)
            """
        case .control:
            return """
            [Accès écran macOS — Peekaboo via Termiable (VOIR + CONTRÔLER)]
            Tu es autorisé à observer et piloter l’interface macOS de l’utilisateur **en passant obligatoirement par Termiable via `mimpli call cto_peekaboo`** (n’invoque pas `peekaboo` directement depuis ton shell : Termiable l’exécute pour hériter de ses permissions macOS et ajoute `--no-remote` automatiquement) :
            - Observer :
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["app","list","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["window","list","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["see","--mode","screen","--json"]}'`
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["see","--app","<App>","--json"]}'`
            - Agir : passe les arguments Peekaboo dans `"args"` (`click`, `type`, `press`, `drag`, `scroll`, `menu`, `window`, `app`, `dialog`, `paste`, etc.), par exemple :
              `mimpli call cto_peekaboo '{"tab_id":"\(tab)","args":["click","--on","<element_id>","--json"]}'`
              Termiable affiche un curseur virtuel à l’écran pour montrer tes actions sans déplacer la souris physique de l’utilisateur ; n’ajoute pas `--foreground` sauf si c’est indispensable (laisse Peekaboo travailler en arrière-plan par défaut).
            Inspecte toujours l’écran avec `see` avant d’agir, vérifie le résultat après, et demande confirmation avant toute action destructive ou irréversible.\(delegationSuffix)\(diagnosticSuffix)
            """
        }
    }

    /// Wraps a task sent to a `computer_use: true` worker with the exact `cto_peekaboo` directive for the tab's mode.
    public static func computerUseWorkerPrompt(
        _ taskPrompt: String,
        tabID: UUID,
        mode: CTOScreenAccessMode,
        peekabooStatus: CTOPeekabooStatus? = nil
    ) -> String {
        guard let peekabooDirective = screenAccessDirective(
            mode: mode,
            tabID: tabID,
            peekabooStatus: peekabooStatus,
            includeDelegationHint: false
        ) else {
            return taskPrompt
        }
        return """
        [Worker Computer Use — Pilotage d’écran macOS via Termiable]
        Tu es un worker rapide dédié aux actions d’observation et de pilotage d’écran macOS pour le CTO (`tab_id=\(tabID.uuidString)`).
        Exécute la tâche directement avec `mimpli call cto_peekaboo` (n’appelle pas `cto_worker_spawn` et n’invoque jamais `peekaboo` directement depuis le shell).
        Termine par un compte-rendu concis incluant le résultat vérifié et, si utile, le chemin d’une capture d’écran locale.

        \(peekabooDirective)

        [Tâche]
        \(taskPrompt)
        """
    }

    public static func workerCompletionPrompt(
        completedWorkers: [CTOWorkerRecord],
        allWorkers: [CTOWorkerRecord],
        tabID: UUID,
        voiceMode: Bool = false,
        detailedReplies: Bool = false,
        goalMode: Bool = false,
        workerDirective: String? = nil,
        hasStrategyMemory: Bool = false
    ) -> String {
        let running = allWorkers.filter { $0.status == .running }
        let runningSummary = running.isEmpty
            ? "Aucun autre agent en cours."
            : "\(running.count) autre(s) agent(s) encore en cours : " + running.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: ", ")

        let reports = completedWorkers.map { worker -> String in
            var lines: [String] = [
                "### \(worker.name)",
                "- worker_id: `\(worker.id.uuidString)`",
                "- agent: `\(worker.agent.rawValue)` | dossier: `\(worker.relativePath)` | statut: `\(worker.status.rawValue)` (\(worker.lifecycle == .closed ? "clôturé, reprenable à la demande" : "arrêté, à reprendre ou à clôturer"))",
            ]
            if let branch = worker.worktreeBranch {
                lines.append("- worktree Git: `\(branch)` (`\(worker.effectiveDirectory)`)")
            }
            if let err = worker.lastError, !err.isEmpty {
                lines.append("- erreur: \(err)")
            }
            if !worker.testLinks.isEmpty {
                let formattedLinks = worker.testLinks.map { "[\($0.title)](\($0.target))" }.joined(separator: ", ")
                lines.append("- liens de test : \(formattedLinks)")
            }
            if !worker.screenshots.isEmpty {
                let formattedShots = worker.screenshots.map { "`\($0.path)`" }.joined(separator: ", ")
                lines.append("- captures : \(formattedShots)")
            }
            let body = worker.lastSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                let preview = body.count > 4000 ? String(body.prefix(4000)) + "\n… [utilise `cto_worker_read` pour la suite]" : body
                lines.append("Résultat :\n\(preview)")
            } else if worker.lastError == nil {
                lines.append("Résultat : (aucune sortie texte)")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")

        let styleBlock = responseStyleDirectives(detailedReplies: detailedReplies, voiceMode: voiceMode).joined(separator: "\n\n")
        let closingAction: String
        switch (detailedReplies, voiceMode) {
        case (false, true):
            closingAction = "Annonce le résultat à l’oral en 1 à 2 phrases courtes et naturelles. Ne relance un agent que si nécessaire."
        case (false, false):
            closingAction = "Transmets un compte-rendu court et direct (1 à 3 phrases maximum) à l’utilisateur en relayant les liens cliquables et/ou captures fournis pour tester le résultat. Ne relance un agent que si une étape suivante ou une correction automatique est nécessaire pour finir la demande en cours."
        case (true, true):
            closingAction = "Présente le résultat complet à l’oral de façon naturelle et développée. Ne relance un agent que si nécessaire."
        case (true, false):
            closingAction = "Transmets un compte-rendu complet et détaillé à l’utilisateur en relayant les liens cliquables et/ou captures fournis pour tester le résultat. Ne relance un agent que si une étape suivante ou une correction automatique est nécessaire pour finir la demande en cours."
        }
        let goalReminder = goalMode ? "\n\n\(goalWorkerCompletionReminder)" : ""
        let strategyStep = hasStrategyMemory ? "\n\n\(strategyCompletionReminder)" : ""
        let closingInstruction = "\(styleBlock)\(goalReminder)\n\n\(deliveryReview)\(strategyStep)\n\n\(closingAction)"

        return """
        [Événement CTO — Fin d’exécution d’agent(s) (tab_id=\(tabID.uuidString))]
        \(runningSummary)

        \(reports)\(workerDirective.map { "\n\n\($0)" } ?? "")

        \(closingInstruction)
        """
    }

    public static func formatTargetsList(_ targets: [CTOScopeTarget]) -> String {
        targets.map { t in
            let whereStr = t.isRemote ? "SSH `\(t.connectionName ?? "distant")`" : "local"
            return "- target_id=`\(t.id.uuidString)` · **\(t.label)** (\(whereStr) · `\(t.directory)`)"
        }.joined(separator: "\n")
    }

    /// Separates the workers really running from those put away, so CTO never reports a finished one as active.
    /// Keeps all active and attention/error workers, and limits closed workers to the 15 most recent by `updatedAt`.
    public static func formatWorkerRoster(_ workers: [CTOWorkerRecord]) -> String {
        let active = workers.filter(.active)
        let attention = workers.filter(.attention)
        let closed = workers
            .filter(.closed)
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                let lhsClosed = lhs.closedAt ?? lhs.updatedAt
                let rhsClosed = rhs.closedAt ?? rhs.updatedAt
                if lhsClosed != rhsClosed {
                    return lhsClosed > rhsClosed
                }
                return lhs.closedAt != nil && rhs.closedAt == nil
            }
        var groups = ["Agents en cours : \(active.isEmpty ? "aucun." : "")" + lines(active)]
        if !attention.isEmpty {
            groups.append("Agents en erreur ou arrêtés (aucun processus) :" + lines(attention))
        }
        if !closed.isEmpty {
            let visibleClosed = Array(closed.prefix(maxClosedWorkersInPrompt))
            let hiddenCount = closed.count - visibleClosed.count
            var closedSection = "Agents clôturés (tâche finie, aucun processus, reprenables à la demande avec leur `worker_id`) :" + lines(visibleClosed)
            if hiddenCount > 0 {
                let notice = hiddenCount == 1
                    ? "1 autre worker clôturé masqué (accessible via `cto_worker_list` / `cto_worker_read`)."
                    : "\(hiddenCount) autres workers clôturés masqués (accessibles via `cto_worker_list` / `cto_worker_read`)."
                closedSection += "\n- \(notice)"
            }
            groups.append(closedSection)
        }
        return groups.joined(separator: "\n")
    }

    private static func lines(_ workers: [CTOWorkerRecord]) -> String {
        workers.map { w in
            var parts = [
                "`\(w.id.uuidString)`",
                "**\(w.name)**",
                "agent=\(w.agent.rawValue)",
                "path=`\(w.relativePath)`",
                "status=\(w.status.rawValue)",
            ]
            if let branch = w.worktreeBranch {
                parts.append("branch=`\(branch)`")
            }
            if w.isResumable {
                parts.append("reprise=oui")
            }
            return "\n- " + parts.joined(separator: " · ")
        }.joined()
    }
}

// MARK: - Speech Text Cleaner (Markdown -> Natural Spoken Sentences)

public enum CTOSpeechTextCleaner {
    /// Converts an assistant Markdown response into short, natural spoken sentences suitable for Kokoro 82M / Apple TTS.
    public static func sentences(from markdown: String) -> [String] {
        var text = markdown
        // 1. Strip fenced code blocks (including ```cto-action```)
        text = replacingRegex(text, pattern: #"```[\s\S]*?```"#, with: " ")
        // 1b. Strip HTML comments (including internal markers like <!-- GOAL_COMPLETE --> / <!-- GOAL_CANCELLED -->, even unclosed)
        text = replacingRegex(text, pattern: #"(?i)<!--\s*GOAL_(?:COMPLETE|CANCELLED)\b[\s\S]*?(?:-->|$)"#, with: " ")
        text = replacingRegex(text, pattern: #"<!--[\s\S]*?-->"#, with: " ")
        // 2. Replace Markdown links [label](url) with just label
        text = replacingRegex(text, pattern: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1")
        // 3. Remove bare URLs
        text = replacingRegex(text, pattern: #"https?://\S+"#, with: "")
        // 4. Remove inline code backticks while keeping content
        text = text.replacingOccurrences(of: "`", with: "")
        // 5. Remove markdown headings, bold/italic markers, blockquotes, horizontal rules, bullet prefixes
        text = replacingRegex(text, pattern: #"(?m)^\s{0,3}(?:#{1,6}\s+|>\s+|[-*•]\s+|\d+[.)]\s+|---+|\*\*\*+)"#, with: "")
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: "~~", with: "")
        // 6. Normalize newlines into sentence breaks and collapse whitespace
        text = replacingRegex(text, pattern: #"\n{2,}"#, with: ". ")
        text = text.replacingOccurrences(of: "\n", with: " ")
        text = replacingRegex(text, pattern: #"\s+"#, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        // Split on sentence boundaries while keeping natural cadence
        var result: [String] = []
        var current = ""
        let chars = Array(text)
        for idx in chars.indices {
            let ch = chars[idx]
            current.append(ch)
            let isBoundary = ch == "." || ch == "!" || ch == "?" || ch == "…"
            let nextIsSpaceOrEnd = (idx + 1 >= chars.count) || chars[idx + 1] == " "
            if isBoundary && nextIsSpaceOrEnd && current.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12 {
                let cleaned = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { result.append(cleaned) }
                current = ""
            }
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            result.append(remainder)
        }
        return result
    }

    private static func replacingRegex(_ input: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return input }
        return regex.stringByReplacingMatches(
            in: input,
            options: [],
            range: NSRange(location: 0, length: (input as NSString).length),
            withTemplate: template
        )
    }
}
