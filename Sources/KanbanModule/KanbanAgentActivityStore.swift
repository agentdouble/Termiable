import AppUI
import RemoteSSH
import CryptoKit
import Darwin
import Foundation
import SQLite3

public struct KanbanActivitySource: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case timeline
        case agent
        case unblocker
        case merger
        case check
    }

    public let id: String
    public let title: String
    public let subtitle: String
    public let kind: Kind
    public let fileURL: URL?
    public let messageURL: URL?
    public let modifiedAt: Date
    public let isLive: Bool
}

public struct KanbanTimelineEntry: Equatable, Sendable {
    public let seq: Int
    public let time: String
    public let kind: String
    public let summary: String
}

public struct KanbanUnblockSummary: Equatable, Sendable {
    public let id: String
    public let state: String
    public let action: String
    public let summary: String
    public let sfCommit: String
    public let sfBranch: String
    public let error: String
    public let createdAt: String
}

public struct KanbanTaskActivitySnapshot: Equatable, Sendable {
    public let jobID: String
    public let state: String
    public let attempt: Int
    public let isControllerLive: Bool
    public let feedback: String?
    public let planTasks: [(id: String, instructions: String)]
    public let planCriteria: [String]
    public let timeline: [KanbanTimelineEntry]
    public let unblockRuns: [KanbanUnblockSummary]
    public let sources: [KanbanActivitySource]
    public let fingerprint: String

    public static func == (lhs: KanbanTaskActivitySnapshot, rhs: KanbanTaskActivitySnapshot) -> Bool {
        lhs.fingerprint == rhs.fingerprint
    }

    public var hasLiveAgent: Bool {
        sources.contains { $0.isLive }
    }
}

public struct KanbanParsedLog: Equatable, Sendable {
    public let model: String?
    public let statusBadge: String?
    public let isFinished: Bool
    public let markdown: String
    public let rawText: String
}

public final class KanbanAgentActivityStore {
    public let sfHomeURL: URL
    public let target: KanbanMachineTarget
    public let remoteBridge: RemoteKanbanBridge

    public init(
        sfHomeURL: URL? = nil,
        target: KanbanMachineTarget = .local,
        remoteBridge: RemoteKanbanBridge = .shared
    ) {
        self.target = target
        self.remoteBridge = remoteBridge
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
    }

    public func loadSnapshot(jobID: String, prURLs: [String] = []) -> KanbanTaskActivitySnapshot {
        if case .remote(let connection) = target {
            do {
                return try remoteBridge.loadActivitySnapshot(connection, jobID: jobID, prURLs: prURLs)
            } catch {
                let errMsg = "Connexion SSH (\(connection.name)) impossible : \(error.localizedDescription)"
                let timeline = KanbanActivitySource(
                    id: "timeline",
                    title: "Journal",
                    subtitle: "Hors ligne",
                    kind: .timeline,
                    fileURL: nil,
                    messageURL: nil,
                    modifiedAt: Date.distantPast,
                    isLive: false
                )
                return KanbanTaskActivitySnapshot(
                    jobID: jobID,
                    state: "offline",
                    attempt: 0,
                    isControllerLive: false,
                    feedback: errMsg,
                    planTasks: [],
                    planCriteria: [],
                    timeline: [],
                    unblockRuns: [],
                    sources: [timeline],
                    fingerprint: "ssh-error|\(connection.id.uuidString)|\(errMsg)"
                )
            }
        }
        let dbURL = sfHomeURL.appendingPathComponent("factory.sqlite3")
        let runDir = sfHomeURL.appendingPathComponent("runs/\(jobID)", isDirectory: true)
        let isControllerLive = Self.isLockHeld(at: runDir.appendingPathComponent("lock"))

        var state = "unknown"
        var attempt = 0
        var feedback: String?
        var repoSlug: String?
        var planTasks: [(id: String, instructions: String)] = []
        var planCriteria: [String] = []
        var timeline: [KanbanTimelineEntry] = []
        var unblockRuns: [KanbanUnblockSummary] = []
        var taskPRNumbers: Set<Int> = Set(prURLs.compactMap(Self.extractPRNumber))

        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        if FileManager.default.fileExists(atPath: dbURL.path),
           sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
           let db {
            sqlite3_busy_timeout(db, 150)

            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

            // Job row
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT state, attempt, plan, feedback, profile FROM jobs WHERE id=? LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, (jobID as NSString).utf8String, -1, transient)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    state = Self.columnText(stmt, 0)
                    attempt = Int(sqlite3_column_int(stmt, 1))
                    let planRaw = Self.columnText(stmt, 2)
                    let fbRaw = Self.columnText(stmt, 3).trimmingCharacters(in: .whitespacesAndNewlines)
                    feedback = fbRaw.isEmpty ? nil : fbRaw
                    let profileRaw = Self.columnText(stmt, 4)
                    if let profileObj = Self.parseJSONDict(profileRaw) {
                        if let slug = profileObj["github_origin"] as? String, !slug.isEmpty {
                            repoSlug = slug
                        }
                    }
                    if let planObj = Self.parseJSONDict(planRaw) {
                        if let criteria = planObj["criteria"] as? [String] {
                            planCriteria = criteria
                        }
                        if let tasks = planObj["tasks"] as? [[String: Any]] {
                            planTasks = tasks.compactMap { row in
                                guard let tid = row["id"] as? String, !tid.isEmpty else { return nil }
                                let instr = (row["instructions"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                return (id: tid, instructions: instr)
                            }
                        }
                    }
                }
            }

            // Events
            var evStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT seq, time, kind, detail FROM events WHERE job=? ORDER BY seq DESC LIMIT 120",
                -1,
                &evStmt,
                nil
            ) == SQLITE_OK {
                defer { sqlite3_finalize(evStmt) }
                sqlite3_bind_text(evStmt, 1, (jobID as NSString).utf8String, -1, transient)
                while sqlite3_step(evStmt) == SQLITE_ROW {
                    let seq = Int(sqlite3_column_int(evStmt, 0))
                    let time = Self.columnText(evStmt, 1)
                    let kind = Self.columnText(evStmt, 2)
                    let detail = Self.columnText(evStmt, 3)
                    if let summary = Self.formatEventSummary(kind: kind, detail: detail) {
                        timeline.append(KanbanTimelineEntry(seq: seq, time: time, kind: kind, summary: summary))
                    }
                }
            }

            // Task PRs & slug
            var prStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT url, slug FROM task_outputs WHERE job=?", -1, &prStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(prStmt) }
                sqlite3_bind_text(prStmt, 1, (jobID as NSString).utf8String, -1, transient)
                while sqlite3_step(prStmt) == SQLITE_ROW {
                    let url = Self.columnText(prStmt, 0)
                    let slug = Self.columnText(prStmt, 1)
                    if let num = Self.extractPRNumber(url) { taskPRNumbers.insert(num) }
                    if repoSlug == nil && !slug.isEmpty { repoSlug = slug }
                }
            }

            // Unblock runs
            var ubStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                """
                SELECT id, state, action, summary, sf_commit, sf_branch, error, created_at
                FROM unblock_runs WHERE job_id=? ORDER BY rowid DESC LIMIT 20
                """,
                -1,
                &ubStmt,
                nil
            ) == SQLITE_OK {
                defer { sqlite3_finalize(ubStmt) }
                sqlite3_bind_text(ubStmt, 1, (jobID as NSString).utf8String, -1, transient)
                while sqlite3_step(ubStmt) == SQLITE_ROW {
                    unblockRuns.append(KanbanUnblockSummary(
                        id: Self.columnText(ubStmt, 0),
                        state: Self.columnText(ubStmt, 1),
                        action: Self.columnText(ubStmt, 2),
                        summary: Self.columnText(ubStmt, 3),
                        sfCommit: Self.columnText(ubStmt, 4),
                        sfBranch: Self.columnText(ubStmt, 5),
                        error: Self.columnText(ubStmt, 6),
                        createdAt: Self.columnText(ubStmt, 7)
                    ))
                }
            }
        }

        // Discover inspectable log sources
        var discovered: [KanbanActivitySource] = []
        var seenPaths = Set<String>()

        func addSource(_ source: KanbanActivitySource) {
            let key = source.fileURL?.standardizedFileURL.path ?? source.id
            guard seenPaths.insert(key).inserted else { return }
            discovered.append(source)
        }

        // 1. Active & historical Unblocker logs for this job
        let activeUnblock = activeUnblockState(for: jobID)
        var unblockRunIDs: [String] = []
        if let activeRunID = activeUnblock?.runID, !activeRunID.isEmpty {
            unblockRunIDs.append(activeRunID)
        }
        for run in unblockRuns where !unblockRunIDs.contains(run.id) {
            unblockRunIDs.append(run.id)
        }
        let unblockRoot = sfHomeURL.appendingPathComponent("unblock", isDirectory: true)
        for runID in unblockRunIDs {
            let dir = unblockRoot.appendingPathComponent(runID, isDirectory: true)
            let isThisRunActive = activeUnblock?.runID == runID
            let activeStage = activeUnblock?.stage ?? ""
            for (folder, title, liveStages) in [
                ("fixer-agent", "Débloqueur · Fix SF", Set(["fixing_sf", "testing_sf"])),
                ("diagnosis-agent", "Débloqueur · Diagnostic", Set(["diagnosing"])),
            ] {
                let logURL = dir.appendingPathComponent(folder).appendingPathComponent("agent.log")
                if FileManager.default.fileExists(atPath: logURL.path) {
                    let mtime = Self.fileMTime(logURL)
                    let live = isThisRunActive && liveStages.contains(activeStage)
                    let msgURL = logURL.deletingLastPathComponent().appendingPathComponent("message.txt")
                    addSource(KanbanActivitySource(
                        id: logURL.standardizedFileURL.path,
                        title: title,
                        subtitle: live ? "En cours" : Self.shortTime(mtime),
                        kind: .unblocker,
                        fileURL: logURL,
                        messageURL: FileManager.default.fileExists(atPath: msgURL.path) ? msgURL : nil,
                        modifiedAt: mtime,
                        isLive: live
                    ))
                }
            }
        }

        // 2. Run agent logs + checks + proofs under runs/<jobID>/
        let latestAttemptDirName = Self.latestAttemptDirectoryName(in: runDir)
        let resolvedRunPath = runDir.resolvingSymlinksInPath().standardizedFileURL.path
        let runPrefix = resolvedRunPath.hasSuffix("/") ? resolvedRunPath : resolvedRunPath + "/"
        for url in Self.discoverRunLogs(in: runDir) {
            let mtime = Self.fileMTime(url)
            let resolvedURLPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            let rel = resolvedURLPath.hasPrefix(runPrefix) ? String(resolvedURLPath.dropFirst(runPrefix.count)) : url.lastPathComponent
            let parts = rel.split(separator: "/").map(String.init)
            let attemptPrefix = parts.first(where: { $0.hasPrefix("attempt-") })
            let attemptNumber = attemptPrefix.flatMap { $0.split(separator: "-").dropFirst().first.map(String.init) }

            let isAgentLog = url.lastPathComponent == "agent.log"
            let title: String
            let kind: KanbanActivitySource.Kind
            if isAgentLog {
                kind = .agent
                title = Self.agentTitle(forRelativeParts: parts)
            } else if parts.contains("checks") {
                kind = .check
                title = "Test · \(url.deletingPathExtension().lastPathComponent)"
            } else {
                kind = .check
                let proofName = url.deletingLastPathComponent().lastPathComponent
                let stem = url.deletingPathExtension().lastPathComponent
                title = proofName == "proofs" ? "Preuve · \(stem)" : "Preuve · \(proofName)"
            }

            let inLatestAttempt = (attemptPrefix != nil && attemptPrefix == latestAttemptDirName)
            let isLive = isControllerLive && inLatestAttempt && isAgentLog && !Self.logLooksFinished(url)
            let attemptTag = attemptNumber.map { "T\($0)" }
            let subtitle: String
            if isLive {
                subtitle = attemptTag.map { "\($0) · En cours" } ?? "En cours"
            } else if let attemptTag {
                subtitle = "\(attemptTag) · \(Self.shortTime(mtime))"
            } else {
                subtitle = Self.shortTime(mtime)
            }
            let msgURL = url.deletingLastPathComponent().appendingPathComponent("message.txt")
            addSource(KanbanActivitySource(
                id: url.standardizedFileURL.path,
                title: title,
                subtitle: subtitle,
                kind: kind,
                fileURL: url,
                messageURL: isAgentLog && FileManager.default.fileExists(atPath: msgURL.path) ? msgURL : nil,
                modifiedAt: mtime,
                isLive: isLive
            ))
        }

        // 3. Merge agent logs under merge-runs/<sha256(slug)>/pr-<N>/*/agent.log
        if let repoSlug, !repoSlug.isEmpty, !taskPRNumbers.isEmpty {
            let slugHash = Self.sha256Hex(repoSlug.lowercased())
            let mergeDir = sfHomeURL.appendingPathComponent("merge-runs/\(slugHash)", isDirectory: true)
            let mergeLive = Self.isLockHeld(at: mergeDir.appendingPathComponent("lock"))
            for prNum in taskPRNumbers.sorted(by: >) {
                let prDir = mergeDir.appendingPathComponent("pr-\(prNum)", isDirectory: true)
                guard let children = try? FileManager.default.contentsOfDirectory(
                    at: prDir,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for child in children {
                    let logURL = child.appendingPathComponent("agent.log")
                    guard FileManager.default.fileExists(atPath: logURL.path) else { continue }
                    let mtime = Self.fileMTime(logURL)
                    let live = mergeLive && !Self.logLooksFinished(logURL)
                    let isConflict = child.lastPathComponent.hasPrefix("conflict-")
                    let title = isConflict ? "Conflit · PR #\(prNum)" : "Fusion · PR #\(prNum)"
                    let msgURL = child.appendingPathComponent("message.txt")
                    addSource(KanbanActivitySource(
                        id: logURL.standardizedFileURL.path,
                        title: title,
                        subtitle: live ? "En cours" : Self.shortTime(mtime),
                        kind: .merger,
                        fileURL: logURL,
                        messageURL: FileManager.default.fileExists(atPath: msgURL.path) ? msgURL : nil,
                        modifiedAt: mtime,
                        isLive: live
                    ))
                }
            }
        }

        discovered.sort { lhs, rhs in
            if lhs.isLive != rhs.isLive { return lhs.isLive && !rhs.isLive }
            return lhs.modifiedAt > rhs.modifiedAt
        }

        let timelineSubtitle: String
        if isControllerLive || activeUnblock != nil {
            timelineSubtitle = "En cours"
        } else if timeline.isEmpty {
            timelineSubtitle = Self.frenchState(state)
        } else {
            timelineSubtitle = "\(timeline.count) événements"
        }
        let timelineSource = KanbanActivitySource(
            id: "timeline",
            title: "Journal",
            subtitle: timelineSubtitle,
            kind: .timeline,
            fileURL: nil,
            messageURL: nil,
            modifiedAt: discovered.first?.modifiedAt ?? Date.distantPast,
            isLive: false
        )
        let allSources = [timelineSource] + discovered

        var fpParts: [String] = [
            jobID,
            state,
            String(attempt),
            isControllerLive ? "1" : "0",
            String(timeline.first?.seq ?? 0),
            String(unblockRuns.count),
            activeUnblock?.runID ?? "",
            activeUnblock?.stage ?? "",
        ]
        for src in discovered {
            let size = src.fileURL.map(Self.fileSize) ?? 0
            fpParts.append("\(src.id):\(Int(src.modifiedAt.timeIntervalSince1970)):\(size):\(src.isLive ? 1 : 0)")
        }

        return KanbanTaskActivitySnapshot(
            jobID: jobID,
            state: state,
            attempt: attempt,
            isControllerLive: isControllerLive,
            feedback: feedback,
            planTasks: planTasks,
            planCriteria: planCriteria,
            timeline: timeline,
            unblockRuns: unblockRuns,
            sources: allSources,
            fingerprint: fpParts.joined(separator: "|")
        )
    }

    public func loadSourceContent(_ source: KanbanActivitySource, snapshot: KanbanTaskActivitySnapshot) -> KanbanParsedLog {
        if source.kind == .timeline {
            let md = Self.formatTimelineMarkdown(snapshot: snapshot)
            return KanbanParsedLog(
                model: nil,
                statusBadge: Self.frenchState(snapshot.state),
                isFinished: !snapshot.isControllerLive && !snapshot.hasLiveAgent,
                markdown: md,
                rawText: md
            )
        }
        guard let url = source.fileURL else {
            return KanbanParsedLog(model: nil, statusBadge: nil, isFinished: true, markdown: "_Aucune sortie disponible._", rawText: "")
        }
        let raw: String
        if case .remote(let connection) = target {
            do {
                raw = try remoteBridge.readActivityLogTail(connection, remotePath: url.path, maxBytes: 262_144)
            } catch {
                let msg = "_Impossible de lire le journal sur \(connection.name) : \(error.localizedDescription)_"
                return KanbanParsedLog(model: nil, statusBadge: "Erreur SSH", isFinished: true, markdown: msg, rawText: "")
            }
        } else {
            raw = Self.readTailUTF8(url, maxBytes: 262_144)
        }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let emptyMsg = source.isLive ? "_Démarrage de l’agent…_" : "_Journal vide._"
            return KanbanParsedLog(model: nil, statusBadge: source.isLive ? "En cours" : nil, isFinished: !source.isLive, markdown: emptyMsg, rawText: "")
        }
        return KanbanAgentLogParser.parse(raw: raw, isLiveHint: source.isLive)
    }

    // MARK: - Helpers

    private func activeUnblockState(for jobID: String) -> (runID: String, stage: String)? {
        let jobsDir = sfHomeURL.appendingPathComponent("unblock/jobs", isDirectory: true)
        let jobLock = jobsDir.appendingPathComponent("\(jobID).lock")
        if Self.isLockHeld(at: jobLock) {
            let jsonURL = jobsDir.appendingPathComponent("\(jobID).json")
            if let data = try? Data(contentsOf: jsonURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let runID = obj["run_id"] as? String {
                return (runID: runID, stage: obj["stage"] as? String ?? "diagnosing")
            }
        }
        let legacyLock = sfHomeURL.appendingPathComponent("unblock/unblocker.lock")
        if Self.isLockHeld(at: legacyLock) {
            let activeURL = sfHomeURL.appendingPathComponent("unblock/active.json")
            if let data = try? Data(contentsOf: activeURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["job_id"] as? String) == jobID,
               let runID = obj["run_id"] as? String {
                return (runID: runID, stage: obj["stage"] as? String ?? "diagnosing")
            }
        }
        return nil
    }

    public static func isLockHeld(
        at url: URL,
        flockHandler: (Int32, Int32) -> Int32 = { flock($0, $1) }
    ) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        while flockHandler(fd, LOCK_SH | LOCK_NB) != 0 {
            let err = errno
            if err == EINTR { continue }
            return err == EWOULDBLOCK
        }
        _ = flockHandler(fd, LOCK_UN)
        return false
    }

    private static func latestAttemptDirectoryName(in runDir: URL) -> String? {
        guard let items = try? FileManager.default.contentsOfDirectory(at: runDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        return items
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix("attempt-") }
            .max { lhs, rhs in
                let lParts = lhs.split(separator: "-")
                let rParts = rhs.split(separator: "-")
                let lAtt = Int(lParts.dropFirst().first ?? "0") ?? 0
                let rAtt = Int(rParts.dropFirst().first ?? "0") ?? 0
                if lAtt != rAtt { return lAtt < rAtt }
                return lhs < rhs
            }
    }

    private static func discoverRunLogs(in runDir: URL) -> [URL] {
        guard FileManager.default.fileExists(atPath: runDir.path) else { return [] }
        let fm = FileManager.default
        var results: [URL] = []

        func scanAttempt(_ attemptDir: URL) {
            guard let children = try? fm.contentsOfDirectory(at: attemptDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
                return
            }
            for child in children {
                let name = child.lastPathComponent
                if name == "integration" || name == "checkout" || name == "worktrees" || name == "objects.git" {
                    continue
                }
                let directAgentLog = child.appendingPathComponent("agent.log")
                if fm.fileExists(atPath: directAgentLog.path) {
                    results.append(directAgentLog)
                }
                if name == "bug-hunt" {
                    let bhLog = child.appendingPathComponent("agent/agent.log")
                    if fm.fileExists(atPath: bhLog.path) { results.append(bhLog) }
                } else if name == "design" {
                    if let reviews = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for rev in reviews where rev.lastPathComponent.hasPrefix("review-") {
                            let log = rev.appendingPathComponent("agent.log")
                            if fm.fileExists(atPath: log.path) { results.append(log) }
                        }
                    }
                } else if name == "checks" {
                    if let logs = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        results.append(contentsOf: logs.filter { $0.pathExtension == "log" })
                    }
                } else if name == "proofs" {
                    if let enumr = fm.enumerator(at: child, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                        while let item = enumr.nextObject() as? URL {
                            if item.lastPathComponent == "checkout" || item.lastPathComponent == "node_modules" {
                                enumr.skipDescendants()
                                continue
                            }
                            if item.pathExtension == "log" {
                                results.append(item)
                            }
                        }
                    }
                }
            }
        }

        if let topLevel = try? fm.contentsOfDirectory(at: runDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for entry in topLevel {
                let name = entry.lastPathComponent
                if name.hasPrefix("attempt-") {
                    scanAttempt(entry)
                } else if name.hasPrefix("chat-") {
                    let log = entry.appendingPathComponent("agent.log")
                    if fm.fileExists(atPath: log.path) { results.append(log) }
                } else if name.hasPrefix("pr-") {
                    let designDir = entry.appendingPathComponent("design", isDirectory: true)
                    if let reviews = try? fm.contentsOfDirectory(at: designDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for rev in reviews where rev.lastPathComponent.hasPrefix("review-") {
                            let log = rev.appendingPathComponent("agent.log")
                            if fm.fileExists(atPath: log.path) { results.append(log) }
                        }
                    }
                }
            }
        }
        return results
    }

    private static func agentTitle(forRelativeParts parts: [String]) -> String {
        guard parts.count >= 2 else { return "Agent" }
        let dir = parts[parts.count - 2]
        let grand = parts.count >= 3 ? parts[parts.count - 3] : ""
        if grand == "bug-hunt" { return "Chasseur de bugs" }
        if dir.hasPrefix("review-") { return "Revue design" }
        if dir.hasPrefix("chat-") { return "Conversation" }
        if dir == "coordinator" { return "Coordinateur" }
        if dir == "coordinator-repair" { return "Coordinateur · réparation" }
        if dir == "reviewer" { return "Vérificateur" }
        if dir == "diagnostician" { return "Diagnostic" }
        if dir == "revision-router" { return "Révision" }
        if dir.hasPrefix("worker-") {
            return "Worker · \(dir.dropFirst("worker-".count))"
        }
        return dir
    }

    private static func logLooksFinished(_ url: URL) -> Bool {
        let tail = readTailUTF8(url, maxBytes: 4096)
        for line in tail.split(separator: "\n").reversed().prefix(6) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("\"event\":\"result\"") || trimmed.contains("\"event\": \"result\"")
                || trimmed.contains("\"type\":\"result\"") || trimmed.contains("\"type\": \"result\"")
                || trimmed.contains("\"type\":\"turn.completed\"") {
                return true
            }
        }
        return false
    }

    public static func readTailUTF8(_ url: URL, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let endOffset = (try? handle.seekToEnd()) ?? 0
        let startOffset = endOffset > UInt64(maxBytes) ? endOffset - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: startOffset)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if startOffset > 0, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        return text
    }

    private static func fileMTime(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    public static func shortTime(_ date: Date) -> String {
        guard date > Date.distantPast else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: ptr)
    }

    private static func parseJSONDict(_ raw: String) -> [String: Any]? {
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func extractPRNumber(_ url: String) -> Int? {
        guard let range = url.range(of: #"/pull/(\d+)"#, options: .regularExpression) else { return nil }
        let matched = url[range]
        return Int(matched.split(separator: "/").last ?? "")
    }

    public static func frenchState(_ state: String) -> String {
        switch state {
        case "queued": return "En file"
        case "running": return "En cours"
        case "retry": return "Nouvel essai"
        case "verified": return "Vérifié"
        case "approved": return "Approuvé"
        case "pr_opened": return "PR ouverte"
        case "merged": return "Fusionnée"
        case "failed": return "Échec"
        case "clarify": return "Question en attente"
        case "design_resume": return "Reprise design"
        case "verify_resume": return "Reprise vérification"
        default: return state
        }
    }

    public static func formatEventSummary(kind: String, detail: String) -> String? {
        switch kind {
        case "duration", "agent_spawned", "agent_exited":
            return nil
        case "queued": return "Demande en file"
        case "running": return "Tentative \(detail) démarrée"
        case "coordinator_started": return "Coordinateur · analyse la demande et le dépôt"
        case "planned": return "Plan prêt · \(detail)"
        case "worker_started": return "Worker démarré · `\(detail)`"
        case "worker_finished":
            if let data = detail.data(using: .utf8),
               let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
               let task = arr.first as? String {
                let files = (arr.count > 2 ? arr[2] as? [String] : nil) ?? []
                return "Worker terminé · `\(task)` (\(files.count) fichier\(files.count > 1 ? "s" : ""))"
            }
            return "Worker terminé"
        case "integrated": return "Candidat intégré · `\(String(detail.prefix(10)))`"
        case "check_started":
            if let data = detail.data(using: .utf8),
               let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
               arr.count > 1,
               let cmd = arr[1] as? [String] {
                return "Test en cours · `\(cmd.joined(separator: " "))`"
            }
            return "Test en cours"
        case "check_passed": return "Tests réussis"
        case "review_started": return "Vérificateur · relit le candidat"
        case "verified": return "Candidat vérifié · `\(String(detail.prefix(10)))`"
        case "web_health":
            if let obj = parseJSONDict(detail) {
                let st = obj["state"] as? String ?? ""
                let errs = (obj["errors"] as? [String]) ?? []
                return errs.isEmpty ? "Santé web · \(st)" : "Santé web · \(st) (\(errs.count) erreur(s))"
            }
            return "Santé web"
        case "bug_hunt":
            if let obj = parseJSONDict(detail) {
                let st = obj["state"] as? String ?? ""
                let blocking = (obj["blocking"] as? [Any]) ?? []
                return blocking.isEmpty ? "Chasse aux bugs · \(st)" : "Chasse aux bugs · \(blocking.count) bloquant(s)"
            }
            return "Chasse aux bugs"
        case "review_findings":
            if let obj = parseJSONDict(detail), let findings = obj["findings"] as? [Any] {
                return "Revue · \(findings.count) point(s) signalé(s)"
            }
            return "Revue"
        case "repair":
            if let obj = parseJSONDict(detail), let tasks = obj["tasks"] as? [String] {
                return "Réparation ciblée · \(tasks.map { "`\($0)`" }.joined(separator: ", "))"
            }
            return "Réparation demandée"
        case "retry": return "Nouvel essai · \(compactLine(detail, limit: 180))"
        case "failed": return "Échec · \(compactLine(detail, limit: 220))"
        case "paused": return "Mis en pause · \(compactLine(detail, limit: 180))"
        case "resumed": return "Reprise · \(compactLine(detail, limit: 180))"
        case "question": return "Question · \(compactLine(detail, limit: 200))"
        case "answer": return "Réponse utilisateur · \(compactLine(detail, limit: 180))"
        case "user_note": return "Précision utilisateur · \(compactLine(detail, limit: 180))"
        case "revision_requested": return "Révision demandée · \(compactLine(detail, limit: 180))"
        case "task_pr":
            if let obj = parseJSONDict(detail) {
                let task = obj["task"] as? String ?? ""
                let url = obj["url"] as? String ?? ""
                let err = obj["error"] as? String ?? ""
                if !url.isEmpty { return "PR ouverte (`\(task)`) · \(url)" }
                if !err.isEmpty { return "PR (`\(task)`) · \(compactLine(err, limit: 160))" }
            }
            return "Publication PR"
        case "pr_opened": return "PR ouverte · \(detail)"
        case "merged", "task_pr_merged": return "PR fusionnée · \(detail)"
        case "interrupted": return "Interrompu · \(compactLine(detail, limit: 160))"
        default:
            return detail.isEmpty ? kind : "\(kind) · \(compactLine(detail, limit: 160))"
        }
    }

    private static func compactLine(_ raw: String, limit: Int) -> String {
        let single = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if single.count <= limit { return single }
        return String(single.prefix(max(1, limit - 1))) + "…"
    }

    public static func formatTimelineMarkdown(snapshot: KanbanTaskActivitySnapshot) -> String {
        var lines: [String] = []
        let liveText = snapshot.isControllerLive ? " · contrôleur actif" : ""
        lines.append("### État · \(frenchState(snapshot.state)) (tentative \(snapshot.attempt))\(liveText)")

        if let feedback = snapshot.feedback, !feedback.isEmpty {
            lines.append("")
            lines.append("> \(feedback.replacingOccurrences(of: "\n", with: "\n> "))")
        }

        if !snapshot.unblockRuns.isEmpty {
            lines.append("")
            lines.append("### Débloqueur")
            for run in snapshot.unblockRuns.prefix(5) {
                var detail = "**\(run.state)**"
                if !run.action.isEmpty { detail += " (`\(run.action)`)" }
                if !run.sfCommit.isEmpty { detail += " · commit `\(String(run.sfCommit.prefix(7)))`" }
                if !run.summary.isEmpty { detail += " — \(run.summary)" }
                else if !run.error.isEmpty { detail += " — \(run.error)" }
                lines.append("- \(detail)")
            }
        }

        if !snapshot.planTasks.isEmpty {
            lines.append("")
            lines.append("### Plan (\(snapshot.planTasks.count) tâche\(snapshot.planTasks.count > 1 ? "s" : ""))")
            for task in snapshot.planTasks {
                let shortInstr = compactLine(task.instructions, limit: 180)
                lines.append("- `\(task.id)` — \(shortInstr)")
            }
        }

        if !snapshot.timeline.isEmpty {
            lines.append("")
            lines.append("### Journal")
            for entry in snapshot.timeline.prefix(60) {
                let hhmmss = Self.extractClockTime(entry.time)
                let prefix = hhmmss.isEmpty ? "" : "`\(hhmmss)` "
                lines.append("- \(prefix)\(entry.summary)")
            }
        } else {
            lines.append("")
            lines.append("_Aucun événement enregistré pour cette demande._")
        }
        return lines.joined(separator: "\n")
    }

    private static func extractClockTime(_ iso: String) -> String {
        guard let tIdx = iso.firstIndex(of: "T") else { return "" }
        let afterT = iso[iso.index(after: tIdx)...]
        let clock = afterT.prefix(8)
        return clock.count == 8 ? String(clock) : ""
    }
}

public enum KanbanAgentLogParser {
    public static func parse(raw: String, isLiveHint: Bool) -> KanbanParsedLog {
        let lines = raw.components(separatedBy: .newlines)
        var jsonObjects: [[String: Any]] = []
        var nonJSONLines: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("{"),
               let data = trimmed.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                jsonObjects.append(obj)
            } else {
                nonJSONLines.append(stripANSI(line))
            }
        }

        if jsonObjects.contains(where: { $0["event"] is String }) {
            return parseAgyStream(objects: jsonObjects, extraLines: nonJSONLines, raw: raw, isLiveHint: isLiveHint)
        }
        if jsonObjects.contains(where: {
            guard let t = $0["type"] as? String else { return false }
            return t == "assistant" || t == "user" || t == "system" || t == "result"
        }) {
            return parseClaudeStream(objects: jsonObjects, raw: raw, isLiveHint: isLiveHint)
        }
        if jsonObjects.contains(where: {
            guard let t = $0["type"] as? String else { return false }
            return t.hasPrefix("item.") || t.hasPrefix("turn.") || t == "thread.started"
        }) {
            return parseCodexStream(objects: jsonObjects, raw: raw, isLiveHint: isLiveHint)
        }

        let cleaned = stripANSI(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let md = "```\n\(cleaned)\n```"
        return KanbanParsedLog(
            model: nil,
            statusBadge: isLiveHint ? "En cours" : nil,
            isFinished: !isLiveHint,
            markdown: md,
            rawText: cleaned
        )
    }

    // MARK: - AGY stream-json

    private struct AgyStep {
        let index: Int
        var type: String
        var state: String
        var toolName: String?
        var parameters: [String: Any]?
        var output: String?
        var text: String?
        var duration: Double?
        var outputTokens: Int?
    }

    private static func parseAgyStream(
        objects: [[String: Any]],
        extraLines: [String],
        raw: String,
        isLiveHint: Bool
    ) -> KanbanParsedLog {
        var model: String?
        var cwdPrefix = ""
        var stepOrder: [Int] = []
        var stepsByIndex: [Int: AgyStep] = [:]
        var resultStatus: String?
        var resultResponse: String?
        var resultError: String?

        for obj in objects {
            guard let event = obj["event"] as? String else { continue }
            switch event {
            case "init":
                if let info = obj["init"] as? [String: Any] {
                    model = info["model"] as? String
                    if let cwd = info["cwd"] as? String, !cwd.isEmpty {
                        cwdPrefix = cwd.hasSuffix("/") ? cwd : cwd + "/"
                    }
                }
            case "step_update":
                guard let su = obj["step_update"] as? [String: Any],
                      let idx = su["step_index"] as? Int else { continue }
                let stType = su["step_type"] as? String ?? ""
                if stType == "user_input" || stType == "finish" { continue }
                let stState = su["state"] as? String ?? ""
                let toolName = su["tool_name"] as? String
                let toolInfo = su["tool_info"] as? [String: Any]
                let params = toolInfo?["parameters"] as? [String: Any]
                let output = toolInfo?["output"] as? String
                let duration = su["duration_seconds"] as? Double
                let usage = su["usage"] as? [String: Any]
                let outTok = usage?["output_tokens"] as? Int
                let text = (su["text"] as? String) ?? (su["response"] as? String)

                if var existing = stepsByIndex[idx] {
                    existing.state = stState
                    if let toolName { existing.toolName = toolName }
                    if let params { existing.parameters = params }
                    if let output { existing.output = output }
                    if let text, !text.isEmpty { existing.text = text }
                    if let duration { existing.duration = duration }
                    if let outTok { existing.outputTokens = outTok }
                    stepsByIndex[idx] = existing
                } else {
                    stepOrder.append(idx)
                    stepsByIndex[idx] = AgyStep(
                        index: idx,
                        type: stType,
                        state: stState,
                        toolName: toolName,
                        parameters: params,
                        output: output,
                        text: text,
                        duration: duration,
                        outputTokens: outTok
                    )
                }
            case "result":
                if let res = obj["result"] as? [String: Any] {
                    resultStatus = res["status"] as? String
                    resultResponse = res["response"] as? String
                    resultError = res["error"] as? String
                }
            default:
                break
            }
        }

        var md: [String] = []
        if !extraLines.isEmpty {
            let excerpt = extraLines.prefix(6).joined(separator: "\n")
            md.append("```\n\(excerpt)\n```")
        }

        for idx in stepOrder {
            guard let step = stepsByIndex[idx] else { continue }
            let active = step.state.uppercased() == "ACTIVE"
            let dur = formatDuration(step.duration)
            if step.type == "tool" {
                let tool = step.toolName ?? "tool"
                let formatted = formatToolStep(tool: tool, params: step.parameters, cwdPrefix: cwdPrefix)
                let tail = active ? " · **En cours…**" : (dur.isEmpty ? "" : " · \(dur)")
                md.append("- \(formatted)\(tail)")
                if let output = step.output, shouldShowToolOutput(tool: tool, output: output) {
                    let snippet = compactCommandOutput(output, maxLines: 10)
                    if !snippet.isEmpty {
                        md.append("```\n\(snippet)\n```")
                    }
                }
            } else if step.type == "agent_response" {
                if let text = step.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    md.append("> \(text.replacingOccurrences(of: "\n", with: "\n> "))")
                } else if !active {
                    var parts: [String] = ["Réflexion"]
                    if !dur.isEmpty { parts.append(dur) }
                    if let tok = step.outputTokens, tok > 0 { parts.append("\(tok) tok") }
                    md.append("- _\(parts.joined(separator: " · "))_")
                }
            }
        }

        let isFinished = resultStatus != nil
        if let resultError, !resultError.isEmpty {
            md.append("")
            md.append("### Erreur")
            md.append("```\n\(resultError)\n```")
        }
        if let resultResponse, !resultResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            md.append("")
            md.append("### Résultat")
            md.append(formatStructuredResponse(resultResponse))
        }

        if md.isEmpty {
            md.append(isLiveHint ? "_Agent démarré, en attente de la première action…_" : "_Aucune étape enregistrée._")
        }

        let badge: String?
        if let resultStatus {
            badge = resultStatus.uppercased() == "SUCCESS" ? "Terminé" : "Erreur"
        } else if isLiveHint {
            badge = "En cours"
        } else {
            badge = nil
        }

        return KanbanParsedLog(
            model: model,
            statusBadge: badge,
            isFinished: isFinished,
            markdown: md.joined(separator: "\n"),
            rawText: stripANSI(raw)
        )
    }

    // MARK: - Claude stream-json

    private static func parseClaudeStream(objects: [[String: Any]], raw: String, isLiveHint: Bool) -> KanbanParsedLog {
        var model: String?
        var md: [String] = []
        var finished = false
        var isError = false

        for obj in objects {
            let type = obj["type"] as? String ?? ""
            if type == "system", let m = obj["model"] as? String {
                model = m
            } else if type == "assistant",
                      let message = obj["message"] as? [String: Any],
                      let content = message["content"] as? [[String: Any]] {
                if model == nil, let m = message["model"] as? String { model = m }
                for block in content {
                    let bType = block["type"] as? String ?? ""
                    if bType == "text", let text = block["text"] as? String {
                        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { md.append(cleaned) }
                    } else if bType == "tool_use" {
                        let name = block["name"] as? String ?? "tool"
                        let input = block["input"] as? [String: Any]
                        md.append("- \(formatToolStep(tool: name, params: input, cwdPrefix: ""))")
                    }
                }
            } else if type == "result" {
                finished = true
                isError = (obj["is_error"] as? Bool) ?? false
                if let res = obj["result"] as? String, !res.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    md.append("")
                    md.append("### Résultat")
                    md.append(formatStructuredResponse(res))
                }
            }
        }
        if md.isEmpty {
            md.append(isLiveHint ? "_Agent Claude en cours…_" : "_Aucune sortie._")
        }
        let badge = finished ? (isError ? "Erreur" : "Terminé") : (isLiveHint ? "En cours" : nil)
        return KanbanParsedLog(model: model, statusBadge: badge, isFinished: finished, markdown: md.joined(separator: "\n"), rawText: stripANSI(raw))
    }

    // MARK: - Codex JSONL

    private static func parseCodexStream(objects: [[String: Any]], raw: String, isLiveHint: Bool) -> KanbanParsedLog {
        var md: [String] = []
        var finished = false

        for obj in objects {
            let type = obj["type"] as? String ?? ""
            if type == "turn.completed" {
                finished = true
            } else if type == "item.completed" || type == "item.started",
                      let item = obj["item"] as? [String: Any] {
                let iType = item["type"] as? String ?? ""
                let live = type == "item.started"
                if iType == "command_execution" {
                    let cmd = (item["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let suffix = live ? " · **En cours…**" : ""
                    if !live || md.last?.contains(cmd) != true {
                        md.append("- **Commande** `\(truncate(cmd, limit: 120))`\(suffix)")
                    }
                    if !live, let out = item["aggregated_output"] as? String {
                        let snippet = compactCommandOutput(out, maxLines: 10)
                        if !snippet.isEmpty { md.append("```\n\(snippet)\n```") }
                    }
                } else if iType == "agent_message" && !live {
                    let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        md.append(formatStructuredResponse(text))
                    }
                } else if iType == "reasoning" && !live {
                    let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        md.append("> \(truncate(text, limit: 300))")
                    }
                } else if iType == "file_change" && !live {
                    if let changes = item["changes"] as? [[String: Any]] {
                        for change in changes {
                            let path = change["path"] as? String ?? ""
                            let kind = change["kind"] as? String ?? "edit"
                            md.append("- **\(kind)** `\(path)`")
                        }
                    }
                }
            } else if type == "error", let msg = obj["message"] as? String {
                md.append("### Erreur\n```\n\(msg)\n```")
            }
        }
        if md.isEmpty {
            md.append(isLiveHint ? "_Agent Codex en cours…_" : "_Aucune sortie._")
        }
        let badge = finished ? "Terminé" : (isLiveHint ? "En cours" : nil)
        return KanbanParsedLog(model: nil, statusBadge: badge, isFinished: finished, markdown: md.joined(separator: "\n"), rawText: stripANSI(raw))
    }

    // MARK: - Formatting helpers

    private static func formatToolStep(tool: String, params: [String: Any]?, cwdPrefix: String) -> String {
        let lower = tool.lowercased()
        let p = params ?? [:]
        func shortenPath(_ raw: String) -> String {
            var s = raw
            if !cwdPrefix.isEmpty && s.hasPrefix(cwdPrefix) {
                s = String(s.dropFirst(cwdPrefix.count))
            }
            return s
        }
        if lower == "read_file" || lower == "read" {
            let path = shortenPath((p["Path"] as? String) ?? (p["file_path"] as? String) ?? (p["path"] as? String) ?? "")
            let start = p["StartLine"] as? Int
            let end = p["EndLine"] as? Int
            let range = (start != nil && end != nil) ? " (L\(start!)–L\(end!))" : ""
            return "**Lecture** `\(path)`\(range)"
        }
        if lower == "edit_file" || lower == "edit" {
            let path = shortenPath((p["Path"] as? String) ?? (p["file_path"] as? String) ?? (p["path"] as? String) ?? "")
            return "**Édition** `\(path)`"
        }
        if lower == "write_file" || lower == "write" {
            let path = shortenPath((p["Path"] as? String) ?? (p["file_path"] as? String) ?? (p["path"] as? String) ?? "")
            return "**Écriture** `\(path)`"
        }
        if lower == "run_command" || lower == "bash" {
            let cmd = ((p["CommandLine"] as? String) ?? (p["command"] as? String) ?? "")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return "**Commande** `\(truncate(cmd, limit: 120))`"
        }
        if lower == "grep" || lower == "glob" {
            let pattern = (p["pattern"] as? String) ?? (p["query"] as? String) ?? ""
            return "**Recherche** `\(truncate(pattern, limit: 100))`"
        }
        let firstVal = p.values.compactMap { $0 as? String }.first.map { " `\(truncate($0, limit: 90))`" } ?? ""
        return "**\(tool)**\(firstVal)"
    }

    private static func shouldShowToolOutput(tool: String, output: String) -> Bool {
        let lower = tool.lowercased()
        if lower == "run_command" || lower == "bash" { return true }
        if output.contains("Error") || output.contains("Traceback") || output.contains("FAIL") || output.contains("exited with code") {
            return lower != "read_file"
        }
        return false
    }

    private static func compactCommandOutput(_ output: String, maxLines: Int) -> String {
        let cleaned = stripANSI(output)
        var bodyLines = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .filter { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                return !t.hasPrefix("Created At:") && !t.hasPrefix("Completed At:") && t != "Command output:"
            }
        while bodyLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { bodyLines.removeFirst() }
        while bodyLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { bodyLines.removeLast() }
        guard !bodyLines.isEmpty else { return "" }
        if bodyLines.count > maxLines {
            let kept = ["… (\(bodyLines.count - maxLines) lignes masquées)"] + bodyLines.suffix(maxLines)
            return kept.joined(separator: "\n")
        }
        return bodyLines.joined(separator: "\n")
    }

    private static func formatStructuredResponse(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return trimmed
        }
        var lines: [String] = []
        if let action = obj["action"] as? String, !action.isEmpty {
            let cat = (obj["category"] as? String).flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            lines.append("- **Action** : `\(action)`\(cat)")
        }
        if let verdict = obj["verdict"] as? String, !verdict.isEmpty {
            lines.append("- **Verdict** : `\(verdict)`")
        }
        if let summary = obj["summary"] as? String, !summary.isEmpty {
            lines.append("- **Résumé** : \(summary)")
        }
        if let question = obj["question"] as? String, !question.isEmpty {
            lines.append("- **Question** : \(question)")
        }
        if let human = obj["human_message"] as? String, !human.isEmpty {
            lines.append("- **Message** : \(human)")
        }
        if let feedback = obj["resume_feedback"] as? String, !feedback.isEmpty {
            lines.append("- **Consigne reprise** : \(feedback)")
        }
        if let tasks = obj["tasks"] as? [[String: Any]], !tasks.isEmpty {
            lines.append("- **Tâches planifiées** : \(tasks.map { "`\($0["id"] as? String ?? "?")`" }.joined(separator: ", "))")
        }
        if let criteria = obj["criteria"] as? [String], !criteria.isEmpty {
            for c in criteria.prefix(6) {
                lines.append("  - \(c)")
            }
        }
        if !lines.isEmpty {
            return lines.joined(separator: "\n")
        }
        if let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: pretty, encoding: .utf8) {
            return "```json\n\(truncate(str, limit: 2400))\n```"
        }
        return trimmed
    }

    private static func formatDuration(_ seconds: Double?) -> String {
        guard let seconds, seconds >= 0.05 else { return "" }
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return "\(mins)m\(String(format: "%02d", secs))s"
    }

    private static func truncate(_ value: String, limit: Int) -> String {
        if value.count <= limit { return value }
        return String(value.prefix(max(1, limit - 1))) + "…"
    }

    private static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
    }
}
