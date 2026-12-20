import AppUI
import RemoteSSH
import KanbanModule
import Darwin
import Foundation
import SQLite3

public enum SFRoleID: String, CaseIterable, Equatable, Hashable, Sendable {
    case coordinator = "coordinator"
    case worker = "worker"
    case reviewer = "reviewer"
    case bugHunter = "bug-hunter"
    case ideator = "ideator"
    case merger = "merger"
    case unblocker = "unblocker"

    public var label: String {
        switch self {
        case .coordinator: return "Coordinateur"
        case .worker: return "Builder"
        case .reviewer: return "Reviewer"
        case .bugHunter: return "Chasseur de bugs"
        case .ideator: return "Idées"
        case .merger: return "Mergeur"
        case .unblocker: return "Débloqueur"
        }
    }

    public var fallbackRole: SFRoleID? {
        switch self {
        case .bugHunter: return .reviewer
        case .ideator: return .coordinator
        case .merger: return .reviewer
        case .unblocker: return .coordinator
        default: return nil
        }
    }
}

public enum SFProviderID: String, CaseIterable, Equatable, Hashable, Sendable {
    case codex = "codex"
    case claude = "claude"
    case agy = "agy"
    case agy2 = "agy2"

    public var label: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .agy: return "Antigravity (agy)"
        case .agy2: return "Antigravity 2 (agy2)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .agy: return "Agy"
        case .agy2: return "Agy2"
        }
    }

    public var efforts: [String] {
        switch self {
        case .codex: return ["low", "medium", "high", "xhigh", "max", "ultra"]
        case .claude, .agy, .agy2: return ["low", "medium", "high", "xhigh", "max"]
        }
    }
}

public struct SFModelOption: Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
}

public struct SFRoleConfig: Equatable, Sendable {
    public var provider: SFProviderID
    public var effort: String
    public var model: String?
}

public struct SFAllocationConfig: Equatable, Sendable {
    public var tasks: Int
    public var tasksPerProject: Int
    public var workers: Int
    public var unblockers: Int
    public var tasksRunning: Int
    public var unblockersRunning: Int

    public static let `default` = SFAllocationConfig(
        tasks: 2,
        tasksPerProject: 0,
        workers: 2,
        unblockers: 1,
        tasksRunning: 0,
        unblockersRunning: 0
    )
}

public struct SFProjectIdeasPolicy: Equatable, Sendable {
    public var project: String
    public var repoPath: String
    public var enabled: Bool
    public var maxIdeas: Int
    public var guidance: String
}

public struct SFSettingsSnapshot: Equatable, Sendable {
    public let sfAvailable: Bool
    public let sfBinaryPath: String?
    public let sfHomePath: String
    public let databasePresent: Bool
    public let roles: [SFRoleID: SFRoleConfig]
    public let allocation: SFAllocationConfig
    public let projects: [SFProjectIdeasPolicy]

    public init(
        sfAvailable: Bool,
        sfBinaryPath: String?,
        sfHomePath: String = "~/.local/state/softwarefactory",
        databasePresent: Bool,
        roles: [SFRoleID: SFRoleConfig],
        allocation: SFAllocationConfig,
        projects: [SFProjectIdeasPolicy]
    ) {
        self.sfAvailable = sfAvailable
        self.sfBinaryPath = sfBinaryPath
        self.sfHomePath = sfHomePath
        self.databasePresent = databasePresent
        self.roles = roles
        self.allocation = allocation
        self.projects = projects
    }
}

public enum SFSettingsError: LocalizedError, Equatable {
    case binaryNotFound
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Commande `sf` introuvable. Installe SoftwareFactory dans ~/.local/bin/sf."
        case .commandFailed(let message):
            return message
        }
    }
}

public final class SoftwareFactorySettingsStore {
    public typealias CommandRunner = @Sendable (_ executablePath: String, _ arguments: [String]) -> SFCommandResult

    public let sfHomeURL: URL
    private let explicitBinaryPath: String?
    private let runner: CommandRunner
    private let stateLock = NSLock()
    private var _remoteBridge: RemoteKanbanBridge
    private var _target: KanbanMachineTarget = .local
    private let queue = DispatchQueue(label: "com.agentdouble.termia.sf-settings", qos: .userInitiated)

    public var remoteBridge: RemoteKanbanBridge {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _remoteBridge
        }
        set {
            stateLock.lock()
            _remoteBridge = newValue
            stateLock.unlock()
        }
    }

    public var target: KanbanMachineTarget {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _target
        }
        set {
            stateLock.lock()
            _target = newValue
            stateLock.unlock()
        }
    }

    public init(
        sfHomeURL: URL? = nil,
        binaryPath: String? = nil,
        target: KanbanMachineTarget = .local,
        remoteBridge: RemoteKanbanBridge = .shared,
        runner: CommandRunner? = nil
    ) {
        if let sfHomeURL {
            self.sfHomeURL = sfHomeURL.standardizedFileURL
        } else if let env = ProcessInfo.processInfo.environment["SFACTORY_HOME"],
                  !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.sfHomeURL = URL(fileURLWithPath: (env as NSString).expandingTildeInPath).standardizedFileURL
        } else {
            self.sfHomeURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/state/softwarefactory", isDirectory: true)
                .standardizedFileURL
        }
        self.explicitBinaryPath = binaryPath
        self._target = target
        self._remoteBridge = remoteBridge
        self.runner = runner ?? { executablePath, arguments in
            Self.defaultCommandRunner(executablePath: executablePath, arguments: arguments)
        }
    }

    public func resolveBinaryPath() -> String? {
        if let explicitBinaryPath {
            return explicitBinaryPath.isEmpty ? nil : explicitBinaryPath
        }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates = [
            "\(home)/.local/bin/sf",
            "/opt/homebrew/bin/sf",
            "/usr/local/bin/sf",
        ]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/sf"
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public func loadSnapshot() -> SFSettingsSnapshot {
        let binary = resolveBinaryPath()
        let dbURL = sfHomeURL.appendingPathComponent("factory.sqlite3")
        let fm = FileManager.default
        let dbPresent = fm.fileExists(atPath: dbURL.path)

        var settingsMap: [String: String] = [:]
        var projectRows: [(name: String, profileJSON: String)] = []

        if dbPresent {
            var db: OpaquePointer?
            defer { if let db { sqlite3_close(db) } }
            if sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db {
                sqlite3_busy_timeout(db, 200)

                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT key, value FROM settings", -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let k = sqlite3_column_text(stmt, 0), let v = sqlite3_column_text(stmt, 1) {
                            settingsMap[String(cString: k)] = String(cString: v)
                        }
                    }
                }

                var projStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT name, profile FROM projects ORDER BY name COLLATE NOCASE", -1, &projStmt, nil) == SQLITE_OK, let projStmt {
                    defer { sqlite3_finalize(projStmt) }
                    while sqlite3_step(projStmt) == SQLITE_ROW {
                        if let n = sqlite3_column_text(projStmt, 0), let p = sqlite3_column_text(projStmt, 1) {
                            projectRows.append((String(cString: n), String(cString: p)))
                        }
                    }
                }
            }
        }

        let roles = Self.parseRoles(from: settingsMap)
        let allocation = Self.parseAllocation(from: settingsMap, sfHomeURL: sfHomeURL)
        let projects = projectRows.map { Self.parseProjectIdeas(name: $0.name, profileJSON: $0.profileJSON) }

        return SFSettingsSnapshot(
            sfAvailable: binary != nil,
            sfBinaryPath: binary,
            sfHomePath: sfHomeURL.path,
            databasePresent: dbPresent,
            roles: roles,
            allocation: allocation,
            projects: projects
        )
    }

    public func loadSnapshotAsync(
        for explicitTarget: KanbanMachineTarget? = nil,
        completion: @escaping @MainActor (Result<SFSettingsSnapshot, Error>) -> Void
    ) {
        let activeTarget = explicitTarget ?? target
        switch activeTarget {
        case .local:
            let snapshot = loadSnapshot()
            Task { @MainActor in completion(.success(snapshot)) }
        case .remote(let connection):
            let bridge = self.remoteBridge
            queue.async {
                let mapped: Result<SFSettingsSnapshot, Error>
                do {
                    let payload = try bridge.loadSFSettings(connection)
                    let roles = Self.parseRoles(from: payload.settings)
                    let allocation = Self.parseAllocation(
                        from: payload.settings,
                        tasksRunning: payload.tasksRunning,
                        unblockersRunning: payload.unblockersRunning
                    )
                    let projects = payload.projects.map {
                        Self.parseProjectIdeas(name: $0.name, profileJSON: $0.profile)
                    }
                    let snapshot = SFSettingsSnapshot(
                        sfAvailable: payload.sfBinary != nil,
                        sfBinaryPath: payload.sfBinary,
                        sfHomePath: payload.sfHome,
                        databasePresent: payload.dbPresent,
                        roles: roles,
                        allocation: allocation,
                        projects: projects
                    )
                    mapped = .success(snapshot)
                } catch {
                    mapped = .failure(error)
                }
                Task { @MainActor in completion(mapped) }
            }
        }
    }

    public func fetchAvailableModels(completion: @escaping @MainActor (Result<[SFProviderID: [SFModelOption]], Error>) -> Void) {
        runSF(["settings", "--list-models", "all"]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let output):
                completion(.success(Self.parseModelsJSON(output)))
            }
        }
    }

    public func saveRole(
        _ role: SFRoleID,
        config: SFRoleConfig,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        var args = [
            "settings",
            "--role", role.rawValue,
            "--provider", config.provider.rawValue,
            "--effort", config.effort,
        ]
        let trimmedModel = config.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedModel.isEmpty {
            args.append("--default-model")
        } else {
            args.append(contentsOf: ["--model", trimmedModel])
        }
        runSF(args) { result in
            completion(result.map { _ in () })
        }
    }

    public func saveAllocation(
        _ allocation: SFAllocationConfig,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        let args = [
            "allocation",
            "--tasks", "\(allocation.tasks)",
            "--per-project", "\(allocation.tasksPerProject)",
            "--workers", "\(allocation.workers)",
            "--unblockers", "\(allocation.unblockers)",
        ]
        runSF(args) { result in
            completion(result.map { _ in () })
        }
    }

    public func saveIdeasPolicy(
        _ policy: SFProjectIdeasPolicy,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        var args = [
            "ideas", "policy", policy.project,
            policy.enabled ? "--on" : "--off",
            "--max", "\(policy.maxIdeas)",
        ]
        let trimmedGuidance = policy.guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedGuidance.isEmpty {
            args.append("--clear-guidance")
        } else {
            args.append(contentsOf: ["--guidance", trimmedGuidance])
        }
        runSF(args) { result in
            completion(result.map { _ in () })
        }
    }

    public func runIdeasNow(
        project: String,
        completion: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        runSF(["ideas", "run", project]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let stdout):
                let summary = Self.parseIdeasRunSummary(stdout)
                completion(.success(summary))
            }
        }
    }

    private func runSF(_ subArgs: [String], completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        let activeTarget = target
        switch activeTarget {
        case .local:
            guard let binary = resolveBinaryPath() else {
                Task { @MainActor in completion(.failure(SFSettingsError.binaryNotFound)) }
                return
            }
            let fullArgs = ["--home", sfHomeURL.path] + subArgs
            let runner = self.runner
            queue.async {
                let outcome = runner(binary, fullArgs)
                let mapped = Self.mapCommandOutcome(outcome)
                Task { @MainActor in
                    completion(mapped)
                }
            }
        case .remote(let connection):
            let bridge = self.remoteBridge
            let timeout: TimeInterval = (subArgs.first == "ideas" && subArgs.dropFirst().first == "run") ? 120 : 60
            queue.async {
                let outcome = bridge.runSFCommand(connection, arguments: subArgs, timeout: timeout)
                let mapped = Self.mapCommandOutcome(outcome)
                Task { @MainActor in
                    completion(mapped)
                }
            }
        }
    }

    private static func mapCommandOutcome(_ outcome: SFCommandResult) -> Result<String, Error> {
        if outcome.exitCode == 0 {
            return .success(outcome.stdout)
        }
        let errText = outcome.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let outText = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = !errText.isEmpty ? errText : (!outText.isEmpty ? outText : "Échec de `sf` (code \(outcome.exitCode)).")
        return .failure(SFSettingsError.commandFailed(message))
    }

    // MARK: - Parsing helpers

    public static func parseRoles(from settings: [String: String]) -> [SFRoleID: SFRoleConfig] {
        let legacyProvider = SFProviderID(rawValue: settings["provider"] ?? "") ?? .codex
        let legacyEffortRaw = settings["effort:\(legacyProvider.rawValue)"] ?? settings["effort"]
        let legacyEffort = normalizedEffort(legacyEffortRaw, for: legacyProvider)
        let legacyModel = cleanedOptional(settings["model:\(legacyProvider.rawValue)"] ?? settings["model"])
        let legacyConfig = SFRoleConfig(provider: legacyProvider, effort: legacyEffort, model: legacyModel)

        var parsed: [SFRoleID: SFRoleConfig] = [:]
        for role in SFRoleID.allCases {
            if let raw = settings["role:\(role.rawValue)"],
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let provider = SFProviderID(rawValue: (obj["provider"] as? String) ?? "") ?? legacyProvider
                let effortRaw = cleanedOptional(obj["effort"] as? String)
                    ?? settings["effort:\(provider.rawValue)"]
                    ?? settings["effort"]
                let effort = normalizedEffort(effortRaw, for: provider)
                let model = cleanedOptional(obj["model"] as? String)
                    ?? cleanedOptional(settings["model:\(provider.rawValue)"] ?? settings["model"])
                parsed[role] = SFRoleConfig(provider: provider, effort: effort, model: model)
            }
        }

        var result: [SFRoleID: SFRoleConfig] = [:]
        for role in SFRoleID.allCases {
            if let explicit = parsed[role] {
                result[role] = explicit
            } else if let fallback = role.fallbackRole, let fallbackCfg = parsed[fallback] {
                result[role] = fallbackCfg
            } else {
                result[role] = legacyConfig
            }
        }
        return result
    }

    public static func parseAllocation(from settings: [String: String], sfHomeURL: URL) -> SFAllocationConfig {
        let fm = FileManager.default
        var tasksRunning = 0
        let runsDir = sfHomeURL.appendingPathComponent("runs", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: nil) {
            for dir in items {
                let lock = dir.appendingPathComponent("lock")
                if fm.fileExists(atPath: lock.path) && KanbanAgentActivityStore.isLockHeld(at: lock) {
                    tasksRunning += 1
                }
            }
        }

        var unblockersRunning = 0
        let unblockJobsDir = sfHomeURL.appendingPathComponent("unblock/jobs", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: unblockJobsDir, includingPropertiesForKeys: nil) {
            for file in items where file.pathExtension == "lock" {
                if KanbanAgentActivityStore.isLockHeld(at: file) {
                    unblockersRunning += 1
                }
            }
        }
        if unblockersRunning == 0 {
            let legacyLock = sfHomeURL.appendingPathComponent("unblock/unblocker.lock")
            if fm.fileExists(atPath: legacyLock.path) && KanbanAgentActivityStore.isLockHeld(at: legacyLock) {
                unblockersRunning = 1
            }
        }

        return parseAllocation(from: settings, tasksRunning: tasksRunning, unblockersRunning: unblockersRunning)
    }

    public static func parseAllocation(
        from settings: [String: String],
        tasksRunning: Int,
        unblockersRunning: Int
    ) -> SFAllocationConfig {
        let tasks = clamp(Int(settings["kanban_max_parallel"] ?? "") ?? 2, min: 1, max: 20)
        let perProject = clamp(Int(settings["kanban_max_parallel_per_project"] ?? "") ?? 0, min: 0, max: 20)
        let workers = clamp(Int(settings["worker_parallel"] ?? "") ?? 2, min: 1, max: 12)
        let unblockers = clamp(Int(settings["unblock_max_parallel"] ?? "") ?? 1, min: 1, max: 6)

        return SFAllocationConfig(
            tasks: tasks,
            tasksPerProject: perProject,
            workers: workers,
            unblockers: unblockers,
            tasksRunning: tasksRunning,
            unblockersRunning: unblockersRunning
        )
    }

    public static func parseProjectIdeas(name: String, profileJSON: String) -> SFProjectIdeasPolicy {
        var repoPath = ""
        var enabled = false
        var maxIdeas = 4
        var guidance = ""
        if let data = profileJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            repoPath = (obj["repo"] as? String) ?? ""
            if let ideas = obj["ideas"] as? [String: Any] {
                enabled = (ideas["enabled"] as? Bool) ?? false
                if let maxVal = ideas["max_ideas"] as? Int {
                    maxIdeas = clamp(maxVal, min: 1, max: 20)
                }
                guidance = ((ideas["guidance"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return SFProjectIdeasPolicy(
            project: name,
            repoPath: repoPath,
            enabled: enabled,
            maxIdeas: maxIdeas,
            guidance: guidance
        )
    }

    public static func parseModelsJSON(_ stdout: String) -> [SFProviderID: [SFModelOption]] {
        guard let data = stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modelsDict = root["models"] as? [String: Any] else {
            return [:]
        }
        var result: [SFProviderID: [SFModelOption]] = [:]
        for provider in SFProviderID.allCases {
            guard let list = modelsDict[provider.rawValue] as? [[String: Any]] else { continue }
            var options: [SFModelOption] = []
            for entry in list {
                guard let id = cleanedOptional(entry["id"] as? String) else { continue }
                let label = cleanedOptional(entry["label"] as? String) ?? id
                options.append(SFModelOption(id: id, label: label))
            }
            result[provider] = options
        }
        return result
    }

    public static func parseIdeasRunSummary(_ stdout: String) -> String {
        if let data = stdout.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let created = root["created"] as? [Any] {
                let count = created.count
                if count > 0 {
                    return "\(count) idée(s) ajoutée(s) dans le Kanban."
                }
            }
            if let summary = cleanedOptional(root["summary"] as? String) {
                return summary
            }
        }
        return "Génération d’idées terminée."
    }

    private static func normalizedEffort(_ raw: String?, for provider: SFProviderID) -> String {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if provider.efforts.contains(cleaned) {
            return cleaned
        }
        return "high"
    }

    private static func cleanedOptional(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func clamp(_ value: Int, min low: Int, max high: Int) -> Int {
        Swift.max(low, Swift.min(high, value))
    }

    private static func defaultCommandRunner(executablePath: String, arguments: [String]) -> SFCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = env["HOME"] ?? home
        let extraPaths = [
            "\(home)/.local/bin",
            "\(home)/.gemini/antigravity-cli/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        let existingPath = env["PATH"] ?? ""
        let mergedPath = (extraPaths + existingPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) { acc.append(item) }
            }
            .joined(separator: ":")
        env["PATH"] = mergedPath
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return SFCommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        // Read stdout & stderr concurrently to prevent pipe deadlocks on large outputs (e.g. --list-models)
        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        group.wait()

        return SFCommandResult(
            exitCode: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
