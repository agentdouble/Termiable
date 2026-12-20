import CryptoKit
import Foundation

/// Identifies which machine owns the active Kanban board and SoftwareFactory state.
enum KanbanMachineTarget: Equatable, Hashable, Sendable {
    case local
    case remote(SSHConnection)

    var connectionID: UUID? {
        switch self {
        case .local: return nil
        case .remote(let connection): return connection.id
        }
    }

    var connection: SSHConnection? {
        switch self {
        case .local: return nil
        case .remote(let connection): return connection
        }
    }

    var displayName: String {
        switch self {
        case .local: return "Ce Mac"
        case .remote(let connection): return connection.name
        }
    }

    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }
}

struct RemoteKanbanProject: Codable, Equatable, Sendable {
    let id: String?
    let name: String
    let path: String
}

struct RemoteKanbanLoadResult: Equatable, Sendable {
    let kanbanPath: String
    let fingerprint: String
    let unchanged: Bool
    let document: KanbanBoardDocument?
    let rawData: Data?
    let projects: [RemoteKanbanProject]
}

struct RemoteKanbanMutateResult: Equatable, Sendable {
    let kanbanPath: String
    let fingerprint: String
    let document: KanbanBoardDocument
    let rawData: Data
}

struct RemoteSFSettingsPayload: Decodable, Equatable, Sendable {
    struct ProjectRow: Decodable, Equatable, Sendable {
        let name: String
        let profile: String
    }

    let sfBinary: String?
    let sfHome: String
    let dbPresent: Bool
    let settings: [String: String]
    let projects: [ProjectRow]
    let tasksRunning: Int
    let unblockersRunning: Int

    private enum CodingKeys: String, CodingKey {
        case sfBinary = "sf_binary"
        case sfHome = "sf_home"
        case dbPresent = "db_present"
        case settings
        case projects
        case tasksRunning = "tasks_running"
        case unblockersRunning = "unblockers_running"
    }
}

struct RemoteActivitySnapshotPayload: Decodable, Equatable, Sendable {
    struct PlanTask: Decodable, Equatable, Sendable {
        let id: String
        let instructions: String
    }

    struct EventRow: Decodable, Equatable, Sendable {
        let seq: Int
        let time: String
        let kind: String
        let detail: String
    }

    struct UnblockRow: Decodable, Equatable, Sendable {
        let id: String
        let state: String
        let action: String
        let summary: String
        let sfCommit: String
        let sfBranch: String
        let error: String
        let createdAt: String

        private enum CodingKeys: String, CodingKey {
            case id, state, action, summary, error
            case sfCommit = "sf_commit"
            case sfBranch = "sf_branch"
            case createdAt = "created_at"
        }
    }

    struct SourceRow: Decodable, Equatable, Sendable {
        let path: String
        let title: String
        let kind: String
        let mtime: Double
        let size: Int
        let isLive: Bool
        let attemptTag: String?
        let messagePath: String?

        private enum CodingKeys: String, CodingKey {
            case path, title, kind, mtime, size
            case isLive = "is_live"
            case attemptTag = "attempt_tag"
            case messagePath = "message_path"
        }
    }

    let jobID: String
    let state: String
    let attempt: Int
    let isControllerLive: Bool
    let feedback: String?
    let activeUnblockRunID: String?
    let activeUnblockStage: String?
    let planTasks: [PlanTask]
    let planCriteria: [String]
    let events: [EventRow]
    let unblockRuns: [UnblockRow]
    let sources: [SourceRow]

    private enum CodingKeys: String, CodingKey {
        case state, attempt, feedback, events, sources
        case jobID = "job_id"
        case isControllerLive = "is_controller_live"
        case activeUnblockRunID = "active_unblock_run_id"
        case activeUnblockStage = "active_unblock_stage"
        case planTasks = "plan_tasks"
        case planCriteria = "plan_criteria"
        case unblockRuns = "unblock_runs"
    }
}

/// Stateless SSH bridge for remote Kanban boards, live SoftwareFactory activity logs,
/// and SoftwareFactory settings. Uses stdlib-only Python 3 on the remote host with
/// atomic sibling `.kanban.json.lock` flock coordination and stdin JSON payloads.
struct RemoteKanbanBridge: Sendable {
    typealias CommandExecutor = @Sendable (
        _ connection: SSHConnection,
        _ command: String,
        _ timeout: TimeInterval,
        _ input: Data?
    ) throws -> Data

    private let executor: CommandExecutor

    static let shared = RemoteKanbanBridge()

    init(executor: @escaping CommandExecutor = { connection, command, timeout, input in
        try RemoteExecution.run(connection, command: command, timeout: timeout, input: input)
    }) {
        self.executor = executor
    }

    // MARK: - Stable project IDs

    /// Deterministic UUID for a remote project path so UI filter selection stays stable across polls.
    static func stableProjectUUID(connectionID: UUID, path: String) -> UUID {
        let normalized = KanbanTicket.standardizedPath(path)
        let seed = "mimpli-remote-project:\(connectionID.uuidString.lowercased()):\(normalized)"
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    // MARK: - Board Load & Mutations

    func loadBoard(
        _ connection: SSHConnection,
        previousFingerprint: String? = nil,
        timeout: TimeInterval = 20
    ) throws -> RemoteKanbanLoadResult {
        var payload: [String: Any] = [
            "op": "load",
            "projects_root": connection.projectsRoot,
        ]
        if let previousFingerprint {
            payload["previous_fingerprint"] = previousFingerprint
        }
        let data = try runPython(connection, script: Self.kanbanBridgeScript, payload: payload, timeout: timeout)
        let decoded = try JSONDecoder().decode(RawBoardLoadResponse.self, from: data)
        if decoded.unchanged {
            return RemoteKanbanLoadResult(
                kanbanPath: decoded.kanbanPath,
                fingerprint: decoded.fingerprint,
                unchanged: true,
                document: nil,
                rawData: nil,
                projects: decoded.projects
            )
        }
        let rawData: Data?
        let document: KanbanBoardDocument
        if let b64 = decoded.rawBase64, let bytes = Data(base64Encoded: b64) {
            rawData = bytes
            if bytes.isEmpty {
                document = KanbanBoardDocument()
            } else {
                document = try JSONDecoder().decode(KanbanBoardDocument.self, from: bytes)
            }
        } else {
            rawData = nil
            document = KanbanBoardDocument()
        }
        return RemoteKanbanLoadResult(
            kanbanPath: decoded.kanbanPath,
            fingerprint: decoded.fingerprint,
            unchanged: false,
            document: document,
            rawData: rawData,
            projects: decoded.projects
        )
    }

    func mutateBoard(
        _ connection: SSHConnection,
        payload: [String: Any],
        timeout: TimeInterval = 25
    ) throws -> RemoteKanbanMutateResult {
        let data = try runPython(connection, script: Self.kanbanBridgeScript, payload: payload, timeout: timeout)
        let decoded = try JSONDecoder().decode(RawBoardMutateResponse.self, from: data)
        let bytes = decoded.rawBase64.flatMap { Data(base64Encoded: $0) } ?? Data()
        let document = bytes.isEmpty
            ? KanbanBoardDocument()
            : try JSONDecoder().decode(KanbanBoardDocument.self, from: bytes)
        return RemoteKanbanMutateResult(
            kanbanPath: decoded.kanbanPath,
            fingerprint: decoded.fingerprint,
            document: document,
            rawData: bytes
        )
    }

    func createTicket(_ connection: SSHConnection, ticket: KanbanTicket) throws -> RemoteKanbanMutateResult {
        let encoder = JSONEncoder()
        let ticketData = try encoder.encode(ticket)
        guard let ticketObject = try JSONSerialization.jsonObject(with: ticketData) as? [String: Any] else {
            throw RemoteFailure("Couldn’t encode Kanban ticket.")
        }
        return try mutateBoard(connection, payload: [
            "op": "create",
            "ticket": ticketObject,
        ])
    }

    func updateTicket(
        _ connection: SSHConnection,
        id: UUID,
        title: String,
        description: String,
        draft: KanbanTicketDraft,
        updatedAt: Date = Date()
    ) throws -> RemoteKanbanMutateResult {
        var patch: [String: Any] = [
            "title": title,
            "description": description,
            "status": draft.status.rawValue,
            "paused": draft.paused,
            "needs_attention": draft.needsAttention,
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ]
        patch["project_id"] = draft.projectID?.uuidString ?? NSNull()
        patch["project_name"] = KanbanTicket.cleanedOptional(draft.projectName) ?? NSNull()
        patch["project_path"] = KanbanTicket.cleanedOptional(draft.projectPath) ?? NSNull()
        patch["progress"] = KanbanTicket.cleanedOptional(draft.progress) ?? NSNull()
        patch["pr_url"] = KanbanTicket.cleanedOptional(draft.prURL) ?? NSNull()
        patch["branch"] = KanbanTicket.cleanedOptional(draft.branch) ?? NSNull()
        if let jobID = KanbanTicket.cleanedOptional(draft.jobID) {
            patch["job_id"] = jobID
        }
        patch["error"] = KanbanTicket.cleanedOptional(draft.error) ?? NSNull()
        if let changed = draft.changedFields {
            patch["changed_fields"] = Array(changed).sorted()
        }
        if let reply = draft.addedReply {
            patch["added_reply"] = reply.controlDictionary()
        } else if let feedback = KanbanTicket.cleanedOptional(draft.reviewFeedback) {
            patch["review_feedback"] = feedback
        }
        return try mutateBoard(connection, payload: [
            "op": "update",
            "id": id.uuidString,
            "patch": patch,
        ])
    }

    func moveTicket(
        _ connection: SSHConnection,
        id: UUID,
        to status: KanbanStatus,
        targetIndex: Int?,
        visibleIDs: [UUID],
        updatedAt: Date = Date()
    ) throws -> RemoteKanbanMutateResult {
        var payload: [String: Any] = [
            "op": "move",
            "id": id.uuidString,
            "status": status.rawValue,
            "visible_ids": visibleIDs.map(\.uuidString),
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ]
        if let targetIndex {
            payload["target_index"] = targetIndex
        }
        return try mutateBoard(connection, payload: payload)
    }

    func deleteTicket(_ connection: SSHConnection, id: UUID) throws -> RemoteKanbanMutateResult {
        try mutateBoard(connection, payload: [
            "op": "delete",
            "id": id.uuidString,
        ])
    }

    func deleteTickets(_ connection: SSHConnection, ids: [UUID]) throws -> RemoteKanbanMutateResult {
        try mutateBoard(connection, payload: [
            "op": "delete_many",
            "ids": ids.map(\.uuidString),
        ])
    }

    func setProjectPaused(
        _ connection: SSHConnection,
        paused: Bool,
        name: String,
        path: String?,
        updatedAt: Date = Date()
    ) throws -> RemoteKanbanMutateResult {
        var payload: [String: Any] = [
            "op": "set_project_pause",
            "paused": paused,
            "name": name,
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ]
        if let path { payload["path"] = path }
        return try mutateBoard(connection, payload: payload)
    }

    func setAllPaused(
        _ connection: SSHConnection,
        paused: Bool,
        clearProjects: Bool,
        updatedAt: Date = Date()
    ) throws -> RemoteKanbanMutateResult {
        try mutateBoard(connection, payload: [
            "op": "set_all_pause",
            "paused": paused,
            "clear_projects": clearProjects,
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ])
    }

    func setTicketPaused(
        _ connection: SSHConnection,
        id: UUID,
        paused: Bool,
        updatedAt: Date = Date()
    ) throws -> RemoteKanbanMutateResult {
        try mutateBoard(connection, payload: [
            "op": "set_ticket_pause",
            "id": id.uuidString,
            "paused": paused,
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ])
    }

    func resumeTicket(
        _ connection: SSHConnection,
        id: UUID,
        updatedAt: Date = Date()
    ) throws -> RemoteKanbanMutateResult {
        try mutateBoard(connection, payload: [
            "op": "resume_ticket",
            "id": id.uuidString,
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ])
    }

    func setProjectColor(
        _ connection: SSHConnection,
        color: KanbanProjectColor?,
        projectKey: String,
        removeKeys: [String] = []
    ) throws -> RemoteKanbanMutateResult {
        var payload: [String: Any] = [
            "op": "set_project_color",
            "key": projectKey,
            "remove_keys": removeKeys,
        ]
        if let color {
            payload["color"] = color.rawValue
        }
        return try mutateBoard(connection, payload: payload)
    }

    // MARK: - Live Activity

    func loadActivitySnapshot(
        _ connection: SSHConnection,
        jobID: String,
        prURLs: [String] = [],
        timeout: TimeInterval = 20
    ) throws -> KanbanTaskActivitySnapshot {
        let data = try runPython(
            connection,
            script: Self.activityBridgeScript,
            payload: [
                "op": "snapshot",
                "job_id": jobID,
                "pr_urls": prURLs,
            ],
            timeout: timeout
        )
        let payload = try JSONDecoder().decode(RemoteActivitySnapshotPayload.self, from: data)
        return Self.buildActivitySnapshot(from: payload)
    }

    func readActivityLogTail(
        _ connection: SSHConnection,
        remotePath: String,
        maxBytes: Int = 262_144,
        timeout: TimeInterval = 20
    ) throws -> String {
        let data = try runPython(
            connection,
            script: Self.activityBridgeScript,
            payload: [
                "op": "tail",
                "path": remotePath,
                "max_bytes": maxBytes,
            ],
            timeout: timeout
        )
        struct TailResponse: Decodable { let text: String }
        return try JSONDecoder().decode(TailResponse.self, from: data).text
    }

    // MARK: - SoftwareFactory Settings

    func loadSFSettings(
        _ connection: SSHConnection,
        timeout: TimeInterval = 20
    ) throws -> RemoteSFSettingsPayload {
        let data = try runPython(
            connection,
            script: Self.sfSettingsBridgeScript,
            payload: [:],
            timeout: timeout
        )
        return try JSONDecoder().decode(RemoteSFSettingsPayload.self, from: data)
    }

    func runSFCommand(
        _ connection: SSHConnection,
        arguments: [String],
        timeout: TimeInterval = 60
    ) -> SFCommandResult {
        let extraPath = "export PATH=\"$HOME/.local/bin:$HOME/.gemini/antigravity-cli/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "
        let cmd = extraPath + ShellQuote.command(["sf"] + arguments)
        do {
            let output = try executor(connection, cmd, timeout, nil)
            return SFCommandResult(
                exitCode: 0,
                stdout: String(decoding: output, as: UTF8.self),
                stderr: ""
            )
        } catch {
            return SFCommandResult(
                exitCode: 1,
                stdout: "",
                stderr: error.localizedDescription
            )
        }
    }

    // MARK: - Internal helpers

    private func runPython(
        _ connection: SSHConnection,
        script: String,
        payload: [String: Any],
        timeout: TimeInterval
    ) throws -> Data {
        let input = try JSONSerialization.data(withJSONObject: payload, options: [])
        return try executor(
            connection,
            ShellQuote.command(["python3", "-c", script]),
            timeout,
            input
        )
    }

    static func buildActivitySnapshot(from payload: RemoteActivitySnapshotPayload) -> KanbanTaskActivitySnapshot {
        let timeline = payload.events.compactMap { row -> KanbanTimelineEntry? in
            guard let summary = KanbanAgentActivityStore.formatEventSummary(kind: row.kind, detail: row.detail) else {
                return nil
            }
            return KanbanTimelineEntry(seq: row.seq, time: row.time, kind: row.kind, summary: summary)
        }
        let unblockRuns = payload.unblockRuns.map { row in
            KanbanUnblockSummary(
                id: row.id,
                state: row.state,
                action: row.action,
                summary: row.summary,
                sfCommit: row.sfCommit,
                sfBranch: row.sfBranch,
                error: row.error,
                createdAt: row.createdAt
            )
        }
        let planTasks = payload.planTasks.map { (id: $0.id, instructions: $0.instructions) }

        var discovered: [KanbanActivitySource] = []
        var sizeByID: [String: Int] = [:]
        for row in payload.sources {
            let kind = KanbanActivitySource.Kind(rawValue: row.kind) ?? .agent
            let mtime = row.mtime > 0 ? Date(timeIntervalSince1970: row.mtime) : Date.distantPast
            let subtitle: String
            if row.isLive {
                subtitle = row.attemptTag.map { "\($0) · En cours" } ?? "En cours"
            } else if let tag = row.attemptTag, !tag.isEmpty {
                subtitle = "\(tag) · \(KanbanAgentActivityStore.shortTime(mtime))"
            } else {
                subtitle = KanbanAgentActivityStore.shortTime(mtime)
            }
            let src = KanbanActivitySource(
                id: row.path,
                title: row.title,
                subtitle: subtitle,
                kind: kind,
                fileURL: URL(fileURLWithPath: row.path),
                messageURL: row.messagePath.map { URL(fileURLWithPath: $0) },
                modifiedAt: mtime,
                isLive: row.isLive
            )
            discovered.append(src)
            sizeByID[src.id] = row.size
        }

        discovered.sort { lhs, rhs in
            if lhs.isLive != rhs.isLive { return lhs.isLive && !rhs.isLive }
            return lhs.modifiedAt > rhs.modifiedAt
        }

        let hasActiveUnblock = payload.activeUnblockRunID != nil
        let timelineSubtitle: String
        if payload.isControllerLive || hasActiveUnblock {
            timelineSubtitle = "En cours"
        } else if timeline.isEmpty {
            timelineSubtitle = KanbanAgentActivityStore.frenchState(payload.state)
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
            payload.jobID,
            payload.state,
            String(payload.attempt),
            payload.isControllerLive ? "1" : "0",
            String(timeline.first?.seq ?? 0),
            String(unblockRuns.count),
            payload.activeUnblockRunID ?? "",
            payload.activeUnblockStage ?? "",
        ]
        for src in discovered {
            let size = sizeByID[src.id] ?? 0
            fpParts.append("\(src.id):\(Int(src.modifiedAt.timeIntervalSince1970)):\(size):\(src.isLive ? 1 : 0)")
        }

        return KanbanTaskActivitySnapshot(
            jobID: payload.jobID,
            state: payload.state,
            attempt: payload.attempt,
            isControllerLive: payload.isControllerLive,
            feedback: payload.feedback,
            planTasks: planTasks,
            planCriteria: payload.planCriteria,
            timeline: timeline,
            unblockRuns: unblockRuns,
            sources: allSources,
            fingerprint: fpParts.joined(separator: "|")
        )
    }

    private struct RawBoardLoadResponse: Decodable {
        let kanbanPath: String
        let fingerprint: String
        let unchanged: Bool
        let rawBase64: String?
        let projects: [RemoteKanbanProject]

        private enum CodingKeys: String, CodingKey {
            case fingerprint, unchanged, projects
            case kanbanPath = "kanban_path"
            case rawBase64 = "raw_b64"
        }
    }

    private struct RawBoardMutateResponse: Decodable {
        let kanbanPath: String
        let fingerprint: String
        let rawBase64: String?

        private enum CodingKeys: String, CodingKey {
            case fingerprint
            case kanbanPath = "kanban_path"
            case rawBase64 = "raw_b64"
        }
    }

    // MARK: - Embedded Python 3 bridge scripts (stdlib only)

    static let kanbanBridgeScript = #"""
import base64
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import time


def sf_home():
    env = os.environ.get("SFACTORY_HOME", "").strip()
    if env:
        return Path(os.path.realpath(os.path.expanduser(env)))
    return Path(os.path.realpath(os.path.expanduser("~/.local/state/softwarefactory")))


def resolve_kanban_path():
    for key in ("SFACTORY_KANBAN_FILE", "MIMPLI_KANBAN_FILE"):
        val = os.environ.get(key, "").strip()
        if val:
            return Path(os.path.expanduser(val))
    db_path = sf_home() / "factory.sqlite3"
    if db_path.is_file():
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                row = conn.execute("SELECT value FROM settings WHERE key='kanban_file' LIMIT 1").fetchone()
                if row and isinstance(row[0], str) and row[0].strip():
                    return Path(os.path.expanduser(row[0].strip()))
            finally:
                conn.close()
        except Exception:
            pass
    return Path.home() / ".local/state/mimpli/kanban.json"


@contextmanager
def sibling_lock(path):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_path = path.parent / ("." + path.name + ".lock")
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def read_raw_bytes(path):
    path = Path(path)
    if not path.is_file():
        return None
    for attempt in range(3):
        try:
            return path.read_bytes()
        except FileNotFoundError:
            return None
        except OSError:
            if attempt < 2:
                time.sleep(0.05)
                continue
            raise
    return None


def fingerprint_bytes(raw):
    if raw is None:
        return "missing"
    return f"{len(raw)}:{hashlib.sha256(raw).hexdigest()[:24]}"


def parse_board(raw):
    if raw is None or not raw.strip():
        return {"version": 1, "tickets": []}
    data = json.loads(raw.decode("utf-8"))
    if isinstance(data, list):
        return {"version": 1, "tickets": [t for t in data if isinstance(t, dict)]}
    if not isinstance(data, dict):
        raise ValueError("Unexpected kanban.json format")
    tickets = data.get("tickets")
    data["tickets"] = [t for t in tickets if isinstance(t, dict)] if isinstance(tickets, list) else []
    data.setdefault("version", 1)
    return data


def atomic_write_board(path, doc):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    payload = (json.dumps(doc, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
    fd, tmp_name = tempfile.mkstemp(prefix=".kanban-", suffix=".tmp", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink()
        except OSError:
            pass
        raise
    return payload


def normalize_remote_path(raw):
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    if not cleaned:
        return None
    return os.path.realpath(os.path.expanduser(cleaned))


def discover_projects(projects_root):
    found = []
    seen = set()

    def add(name, path, pid=None):
        norm = normalize_remote_path(path)
        if not norm or norm in seen:
            return
        seen.add(norm)
        label = (name or "").strip() or os.path.basename(norm.rstrip("/")) or norm
        found.append({"id": pid, "name": label, "path": norm})

    # 1. Projects registered in SoftwareFactory SQLite
    db_path = sf_home() / "factory.sqlite3"
    if db_path.is_file():
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                rows = conn.execute("SELECT name, profile FROM projects ORDER BY name COLLATE NOCASE").fetchall()
                for name, profile_raw in rows:
                    repo = None
                    try:
                        profile = json.loads(profile_raw)
                        if isinstance(profile, dict):
                            repo = profile.get("repo")
                    except Exception:
                        pass
                    if repo:
                        add(name, repo)
            finally:
                conn.close()
        except Exception:
            pass

    # 2. Projects in remote Mimpli workspace.json if present
    ws_path = Path.home() / "Library/Application Support/com.agentdouble.termia/workspace.json"
    if ws_path.is_file():
        try:
            ws = json.loads(ws_path.read_text(encoding="utf-8"))
            items = ws if isinstance(ws, list) else ws.get("projects", [])
            if isinstance(items, list):
                for item in items:
                    if not isinstance(item, dict) or item.get("archivedAt") is not None:
                        continue
                    path = item.get("path")
                    if path:
                        add(item.get("displayName"), path, pid=item.get("id"))
        except Exception:
            pass

    # 3. Git repositories directly under configured projects_root and common roots
    roots = []
    for candidate in (projects_root, "~/Projets", "~/Projects"):
        norm = normalize_remote_path(candidate)
        if norm and norm not in roots and os.path.isdir(norm):
            roots.append(norm)
    for root in roots:
        try:
            entries = sorted(os.scandir(root), key=lambda e: e.name.casefold())
        except OSError:
            continue
        for entry in entries:
            if entry.name.startswith("."):
                continue
            try:
                if entry.is_dir() and os.path.exists(os.path.join(entry.path, ".git")):
                    add(entry.name, entry.path)
            except OSError:
                continue

    found.sort(key=lambda p: p["name"].casefold())
    return found


def clean_optional(val):
    if val is None or not isinstance(val, str):
        return None
    s = val.strip()
    return s if s else None


def normalize_urls(urls, primary=None):
    result = []
    seen = set()
    for candidate in ([primary] if primary else []) + list(urls or []):
        if not isinstance(candidate, str):
            continue
        c = candidate.strip()
        if c and c not in seen:
            seen.add(c)
            result.append(c)
    return result


def set_optional(target, key, val):
    if val is None or val == "" or val == [] or val is False:
        target.pop(key, None)
    else:
        target[key] = val


def merged_feedback(existing, next_text):
    cleaned_next = next_text.strip()
    cleaned_existing = clean_optional(existing)
    if not cleaned_existing or cleaned_existing == cleaned_next:
        return cleaned_next
    return cleaned_existing + "\n\n" + cleaned_next


def pause_matches(entry, name, path):
    ep = normalize_remote_path(entry.get("path")) if isinstance(entry, dict) else None
    cp = normalize_remote_path(path)
    if ep and cp and ep == cp:
        return True
    en = (entry.get("name") if isinstance(entry, dict) else str(entry or "")).strip()
    cn = (name or "").strip()
    return bool(en and cn and en.casefold() == cn.casefold())


def normalize_pause_projects(items):
    result = []
    for item in items:
        if isinstance(item, str):
            n = item.strip()
            if not n:
                continue
            entry = {"name": n}
        elif isinstance(item, dict):
            p = normalize_remote_path(item.get("path"))
            n = (item.get("name") or "").strip() or (os.path.basename(p.rstrip("/")) if p else "")
            if not n and not p:
                continue
            entry = {"name": n}
            if p:
                entry["path"] = p
        else:
            continue
        if not any(pause_matches(existing, entry.get("name"), entry.get("path")) for existing in result):
            result.append(entry)
    result.sort(key=lambda e: (e.get("name", "").casefold(), e.get("path", "").casefold()))
    return result


def ensure_pause(doc):
    pause = doc.get("pause")
    if not isinstance(pause, dict):
        pause = {"all": False, "projects": []}
    pause["all"] = bool(pause.get("all", False))
    pause["projects"] = normalize_pause_projects(pause.get("projects") or [])
    doc["pause"] = pause
    return pause


def apply_mutation(doc, req):
    op = req.get("op")
    tickets = doc["tickets"]

    if op == "create":
        ticket = req["ticket"]
        tickets.append(ticket)
        return

    if op == "update":
        tid = str(req["id"]).lower()
        patch = req["patch"]
        target = next((t for t in tickets if str(t.get("id", "")).lower() == tid), None)
        if target is None:
            return
        changed = patch.get("changed_fields")
        changed_set = set(changed) if isinstance(changed, list) else None
        def should_apply(field):
            return changed_set is None or field in changed_set
        target["title"] = patch["title"]
        target["description"] = patch["description"]
        if should_apply("status"):
            target["status"] = patch["status"]
        set_optional(target, "project_id", clean_optional(patch.get("project_id")))
        set_optional(target, "project_name", clean_optional(patch.get("project_name")))
        set_optional(target, "project_path", clean_optional(patch.get("project_path")))
        if should_apply("progress"):
            set_optional(target, "progress", clean_optional(patch.get("progress")))
        if should_apply("pr_url"):
            existing_urls = [u for u in (target.get("pr_urls") or []) if isinstance(u, str) and u.strip()]
            prev_primary = clean_optional(target.get("pr_url")) or (existing_urls[0] if existing_urls else None)
            cleaned_pr = clean_optional(patch.get("pr_url"))
            remaining = [u for u in existing_urls if u != prev_primary]
            if cleaned_pr:
                remaining = normalize_urls(remaining, primary=cleaned_pr)
            else:
                remaining = normalize_urls(remaining, primary=None)
            set_optional(target, "pr_url", cleaned_pr or (remaining[0] if remaining else None))
            set_optional(target, "pr_urls", remaining)
        if should_apply("branch"):
            set_optional(target, "branch", clean_optional(patch.get("branch")))
        if "job_id" in patch and clean_optional(patch.get("job_id")):
            target["job_id"] = clean_optional(patch.get("job_id"))
        if should_apply("paused"):
            set_optional(target, "paused", True if patch.get("paused") else None)
        if should_apply("needs_attention"):
            set_optional(target, "needs_attention", True if patch.get("needs_attention") else None)
        if should_apply("error"):
            set_optional(target, "error", clean_optional(patch.get("error")))
        if "added_reply" in patch and isinstance(patch["added_reply"], dict):
            replies = target.get("replies")
            if not isinstance(replies, list):
                replies = []
            replies.append(patch["added_reply"])
            target["replies"] = replies
            if target.get("job_id") and target.get("status") not in ("done", "rejected"):
                reply_text = str(patch["added_reply"].get("text") or "").strip()
                if reply_text:
                    target["review_feedback"] = merged_feedback(target.get("review_feedback"), reply_text)
        elif "review_feedback" in patch:
            set_optional(target, "review_feedback", clean_optional(patch.get("review_feedback")))
        target["updated_at"] = patch["updated_at"]
        return

    if op == "move":
        tid = str(req["id"]).lower()
        idx = next((i for i, t in enumerate(tickets) if str(t.get("id", "")).lower() == tid), None)
        if idx is None:
            return
        ticket = tickets.pop(idx)
        status = req["status"]
        ticket["status"] = status
        ticket["updated_at"] = req["updated_at"]
        target_index = req.get("target_index")
        if target_index is not None:
            visible_ids = {str(v).lower() for v in (req.get("visible_ids") or [])}
            col_indices = [
                i for i, item in enumerate(tickets)
                if item.get("status") == status and (not visible_ids or str(item.get("id", "")).lower() in visible_ids)
            ]
            if 0 <= target_index < len(col_indices):
                tickets.insert(col_indices[target_index], ticket)
            elif col_indices:
                tickets.insert(col_indices[-1] + 1, ticket)
            else:
                tickets.append(ticket)
        else:
            tickets.append(ticket)
        return

    if op == "delete":
        tid = str(req["id"]).lower()
        doc["tickets"] = [t for t in tickets if str(t.get("id", "")).lower() != tid]
        return

    if op == "delete_many":
        tids = {str(raw).lower() for raw in (req.get("ids") or [])}
        doc["tickets"] = [t for t in tickets if str(t.get("id", "")).lower() not in tids]
        return

    if op == "set_project_pause":
        pause = ensure_pause(doc)
        name = req.get("name", "")
        path = req.get("path")
        paused = bool(req.get("paused"))
        projects = [p for p in pause["projects"] if not pause_matches(p, name, path)]
        if paused:
            entry = {"name": name}
            norm = normalize_remote_path(path)
            if norm:
                entry["path"] = norm
            projects.append(entry)
        pause["projects"] = normalize_pause_projects(projects)
        pause["updated_at"] = req["updated_at"]
        return

    if op == "set_all_pause":
        pause = ensure_pause(doc)
        pause["all"] = bool(req.get("paused"))
        if req.get("clear_projects"):
            pause["projects"] = []
        pause["updated_at"] = req["updated_at"]
        return

    if op == "set_ticket_pause":
        tid = str(req["id"]).lower()
        target = next((t for t in tickets if str(t.get("id", "")).lower() == tid), None)
        if target is None:
            return
        paused = bool(req.get("paused"))
        if bool(target.get("paused", False)) == paused:
            return
        if paused:
            target["paused"] = True
            target["progress"] = "En pause · Fusion" if target.get("status") == "merge" else "En pause"
        else:
            target.pop("paused", None)
            if target.get("progress") in ("En pause", "En pause · Fusion", "En pause · Échec"):
                target.pop("progress", None)
        target["updated_at"] = req["updated_at"]
        return

    if op == "resume_ticket":
        tid = str(req["id"]).lower()
        target = next((t for t in tickets if str(t.get("id", "")).lower() == tid), None)
        if target is None:
            return
        target["resume_requested"] = True
        target.pop("paused", None)
        target.pop("needs_attention", None)
        target.pop("error", None)
        target["progress"] = "Reprise fusion…" if target.get("status") == "merge" else "Reprise…"
        target["updated_at"] = req["updated_at"]
        return

    if op == "set_project_color":
        colors = doc.get("project_colors")
        if not isinstance(colors, dict):
            colors = {}
        for rk in req.get("remove_keys") or []:
            colors.pop(rk, None)
        key = req["key"]
        color = req.get("color")
        if color:
            colors[key] = color
        else:
            colors.pop(key, None)
        if colors:
            doc["project_colors"] = colors
        else:
            doc.pop("project_colors", None)
        return

    raise ValueError(f"Unknown kanban op: {op}")


def main():
    req = json.loads(sys.stdin.read() or "{}")
    path = resolve_kanban_path()
    op = req.get("op", "load")
    if op == "load":
        raw = read_raw_bytes(path)
        fp = fingerprint_bytes(raw)
        projects = discover_projects(req.get("projects_root") or "~/Projects")
        if req.get("previous_fingerprint") and req["previous_fingerprint"] == fp:
            out = {
                "kanban_path": str(path),
                "fingerprint": fp,
                "unchanged": True,
                "raw_b64": None,
                "projects": projects,
            }
        else:
            out = {
                "kanban_path": str(path),
                "fingerprint": fp,
                "unchanged": False,
                "raw_b64": base64.b64encode(raw).decode("ascii") if raw is not None else None,
                "projects": projects,
            }
        sys.stdout.write(json.dumps(out, ensure_ascii=False))
        return

    with sibling_lock(path):
        raw = read_raw_bytes(path)
        doc = parse_board(raw)
        apply_mutation(doc, req)
        written = atomic_write_board(path, doc)
    out = {
        "kanban_path": str(path),
        "fingerprint": fingerprint_bytes(written),
        "raw_b64": base64.b64encode(written).decode("ascii"),
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False))


main()
"""#

    static let activityBridgeScript = #"""
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import sys


def sf_home():
    env = os.environ.get("SFACTORY_HOME", "").strip()
    if env:
        return Path(os.path.realpath(os.path.expanduser(env)))
    return Path(os.path.realpath(os.path.expanduser("~/.local/state/softwarefactory")))


def is_lock_held(path):
    try:
        fd = os.open(str(path), os.O_RDONLY)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError as exc:
            return exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


def read_tail_utf8(path, max_bytes):
    try:
        with open(path, "rb") as handle:
            handle.seek(0, os.SEEK_END)
            end = handle.tell()
            start = max(0, end - max_bytes)
            handle.seek(start)
            data = handle.read()
    except OSError:
        return ""
    text = data.decode("utf-8", errors="replace")
    if start > 0:
        nl = text.find("\n")
        if nl >= 0:
            text = text[nl + 1:]
    return text


def log_looks_finished(path):
    tail = read_tail_utf8(path, 4096)
    lines = [line.strip() for line in tail.splitlines() if line.strip()]
    for line in reversed(lines[-6:]):
        if (
            '"event":"result"' in line
            or '"event": "result"' in line
            or '"type":"result"' in line
            or '"type": "result"' in line
            or '"type":"turn.completed"' in line
        ):
            return True
    return False


def agent_title(parts):
    if len(parts) < 2:
        return "Agent"
    d = parts[-2]
    g = parts[-3] if len(parts) >= 3 else ""
    if g == "bug-hunt":
        return "Chasseur de bugs"
    if d.startswith("review-"):
        return "Revue design"
    if d.startswith("chat-"):
        return "Conversation"
    mapping = {
        "coordinator": "Coordinateur",
        "coordinator-repair": "Coordinateur · réparation",
        "reviewer": "Vérificateur",
        "diagnostician": "Diagnostic",
        "revision-router": "Révision",
    }
    if d in mapping:
        return mapping[d]
    if d.startswith("worker-"):
        return "Worker · " + d[len("worker-"):]
    return d


def extract_pr_number(url):
    m = re.search(r"/pull/(\d+)", str(url or ""))
    return int(m.group(1)) if m else None


def active_unblock_state(home, job_id):
    jobs_dir = home / "unblock/jobs"
    job_lock = jobs_dir / f"{job_id}.lock"
    if is_lock_held(job_lock):
        try:
            obj = json.loads((jobs_dir / f"{job_id}.json").read_text(encoding="utf-8"))
            if isinstance(obj, dict) and isinstance(obj.get("run_id"), str):
                return obj["run_id"], str(obj.get("stage") or "diagnosing")
        except Exception:
            pass
    legacy_lock = home / "unblock/unblocker.lock"
    if is_lock_held(legacy_lock):
        try:
            obj = json.loads((home / "unblock/active.json").read_text(encoding="utf-8"))
            if isinstance(obj, dict) and obj.get("job_id") == job_id and isinstance(obj.get("run_id"), str):
                return obj["run_id"], str(obj.get("stage") or "diagnosing")
        except Exception:
            pass
    return None, None


def latest_attempt_dir(run_dir):
    if not run_dir.is_dir():
        return None
    attempts = [p.name for p in run_dir.iterdir() if p.name.startswith("attempt-")]
    if not attempts:
        return None
    def key(name):
        parts = name.split("-")
        try:
            num = int(parts[1]) if len(parts) > 1 else 0
        except ValueError:
            num = 0
        return (num, name)
    return max(attempts, key=key)


def discover_run_logs(run_dir):
    if not run_dir.is_dir():
        return []
    results = []
    skip_dirs = {"integration", "checkout", "worktrees", "objects.git"}
    for entry in run_dir.iterdir():
        name = entry.name
        if name.startswith("."):
            continue
        if name.startswith("attempt-") and entry.is_dir():
            for child in entry.iterdir():
                cname = child.name
                if cname.startswith(".") or cname in skip_dirs or not child.is_dir():
                    continue
                direct = child / "agent.log"
                if direct.is_file():
                    results.append(direct)
                if cname == "bug-hunt":
                    bh = child / "agent/agent.log"
                    if bh.is_file():
                        results.append(bh)
                elif cname == "design":
                    for rev in child.iterdir():
                        if rev.name.startswith("review-"):
                            log = rev / "agent.log"
                            if log.is_file():
                                results.append(log)
                elif cname == "checks":
                    for item in child.iterdir():
                        if item.is_file() and item.suffix == ".log":
                            results.append(item)
                elif cname == "proofs":
                    for root, dirs, files in os.walk(child):
                        dirs[:] = [d for d in dirs if d not in ("checkout", "node_modules") and not d.startswith(".")]
                        for fn in files:
                            if fn.endswith(".log"):
                                results.append(Path(root) / fn)
        elif name.startswith("chat-") and entry.is_dir():
            log = entry / "agent.log"
            if log.is_file():
                results.append(log)
        elif name.startswith("pr-") and entry.is_dir():
            design = entry / "design"
            if design.is_dir():
                for rev in design.iterdir():
                    if rev.name.startswith("review-"):
                        log = rev / "agent.log"
                        if log.is_file():
                            results.append(log)
    return results


def snapshot(req):
    home = sf_home()
    job_id = str(req.get("job_id") or "")
    pr_urls = req.get("pr_urls") or []
    db_path = home / "factory.sqlite3"
    run_dir = home / "runs" / job_id
    controller_live = is_lock_held(run_dir / "lock")

    state = "unknown"
    attempt = 0
    feedback = None
    repo_slug = None
    plan_tasks = []
    plan_criteria = []
    events = []
    unblock_runs = []
    pr_numbers = {n for n in (extract_pr_number(u) for u in pr_urls) if n is not None}

    if db_path.is_file():
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                row = conn.execute(
                    "SELECT state, attempt, plan, feedback, profile FROM jobs WHERE id=? LIMIT 1",
                    (job_id,),
                ).fetchone()
                if row:
                    state = str(row[0] or "unknown")
                    attempt = int(row[1] or 0)
                    plan_raw = str(row[2] or "")
                    fb_raw = str(row[3] or "").strip()
                    feedback = fb_raw if fb_raw else None
                    profile_raw = str(row[4] or "")
                    try:
                        prof = json.loads(profile_raw)
                        if isinstance(prof, dict) and isinstance(prof.get("github_origin"), str) and prof["github_origin"]:
                            repo_slug = prof["github_origin"]
                    except Exception:
                        pass
                    try:
                        plan = json.loads(plan_raw)
                        if isinstance(plan, dict):
                            if isinstance(plan.get("criteria"), list):
                                plan_criteria = [str(c) for c in plan["criteria"] if isinstance(c, str)]
                            if isinstance(plan.get("tasks"), list):
                                for t in plan["tasks"]:
                                    if isinstance(t, dict) and isinstance(t.get("id"), str) and t["id"]:
                                        plan_tasks.append({
                                            "id": t["id"],
                                            "instructions": str(t.get("instructions") or "").strip(),
                                        })
                    except Exception:
                        pass

                for seq, t_str, kind, detail in conn.execute(
                    "SELECT seq, time, kind, detail FROM events WHERE job=? ORDER BY seq DESC LIMIT 120",
                    (job_id,),
                ).fetchall():
                    events.append({
                        "seq": int(seq or 0),
                        "time": str(t_str or ""),
                        "kind": str(kind or ""),
                        "detail": str(detail or ""),
                    })

                for url, slug in conn.execute(
                    "SELECT url, slug FROM task_outputs WHERE job=?",
                    (job_id,),
                ).fetchall():
                    num = extract_pr_number(url)
                    if num is not None:
                        pr_numbers.add(num)
                    if not repo_slug and isinstance(slug, str) and slug:
                        repo_slug = slug

                try:
                    for r in conn.execute(
                        "SELECT id, state, action, summary, sf_commit, sf_branch, error, created_at "
                        "FROM unblock_runs WHERE job_id=? ORDER BY rowid DESC LIMIT 20",
                        (job_id,),
                    ).fetchall():
                        unblock_runs.append({
                            "id": str(r[0] or ""),
                            "state": str(r[1] or ""),
                            "action": str(r[2] or ""),
                            "summary": str(r[3] or ""),
                            "sf_commit": str(r[4] or ""),
                            "sf_branch": str(r[5] or ""),
                            "error": str(r[6] or ""),
                            "created_at": str(r[7] or ""),
                        })
                except sqlite3.OperationalError:
                    pass
            finally:
                conn.close()
        except Exception:
            pass

    sources = []
    seen = set()

    def add_source(path, title, kind, is_live, attempt_tag=None, message_path=None):
        resolved = os.path.realpath(str(path))
        if resolved in seen:
            return
        seen.add(resolved)
        try:
            st = os.stat(resolved)
            mtime = float(st.st_mtime)
            size = int(st.st_size)
        except OSError:
            mtime = 0.0
            size = 0
        sources.append({
            "path": resolved,
            "title": title,
            "kind": kind,
            "mtime": mtime,
            "size": size,
            "is_live": bool(is_live),
            "attempt_tag": attempt_tag,
            "message_path": str(message_path) if (message_path and Path(message_path).is_file()) else None,
        })

    active_ub_run, active_ub_stage = active_unblock_state(home, job_id)
    ub_ids = []
    if active_ub_run:
        ub_ids.append(active_ub_run)
    for r in unblock_runs:
        if r["id"] and r["id"] not in ub_ids:
            ub_ids.append(r["id"])
    for rid in ub_ids:
        ub_dir = home / "unblock" / rid
        this_active = (active_ub_run == rid)
        for folder, title, live_stages in (
            ("fixer-agent", "Débloqueur · Fix SF", {"fixing_sf", "testing_sf"}),
            ("diagnosis-agent", "Débloqueur · Diagnostic", {"diagnosing"}),
        ):
            log_path = ub_dir / folder / "agent.log"
            if log_path.is_file():
                live = this_active and (active_ub_stage in live_stages)
                add_source(log_path, title, "unblocker", live, message_path=log_path.parent / "message.txt")

    latest_attempt = latest_attempt_dir(run_dir)
    run_prefix = os.path.realpath(str(run_dir)).rstrip("/") + "/"
    for log_path in discover_run_logs(run_dir):
        resolved = os.path.realpath(str(log_path))
        rel = resolved[len(run_prefix):] if resolved.startswith(run_prefix) else log_path.name
        parts = [p for p in rel.split("/") if p]
        att_prefix = next((p for p in parts if p.startswith("attempt-")), None)
        att_num = att_prefix.split("-")[1] if (att_prefix and len(att_prefix.split("-")) > 1) else None
        is_agent = log_path.name == "agent.log"
        if is_agent:
            kind = "agent"
            title = agent_title(parts)
        elif "checks" in parts:
            kind = "check"
            title = f"Test · {log_path.stem}"
        else:
            kind = "check"
            proof_name = log_path.parent.name
            title = f"Preuve · {log_path.stem}" if proof_name == "proofs" else f"Preuve · {proof_name}"
        in_latest = att_prefix is not None and att_prefix == latest_attempt
        live = controller_live and in_latest and is_agent and (not log_looks_finished(log_path))
        att_tag = f"T{att_num}" if att_num else None
        add_source(
            log_path,
            title,
            kind,
            live,
            attempt_tag=att_tag,
            message_path=(log_path.parent / "message.txt") if is_agent else None,
        )

    if repo_slug and pr_numbers:
        slug_hash = hashlib.sha256(repo_slug.lower().encode("utf-8")).hexdigest()
        merge_dir = home / "merge-runs" / slug_hash
        merge_live = is_lock_held(merge_dir / "lock")
        for pr_num in sorted(pr_numbers, reverse=True):
            pr_dir = merge_dir / f"pr-{pr_num}"
            if not pr_dir.is_dir():
                continue
            for child in pr_dir.iterdir():
                if child.name.startswith(".") or not child.is_dir():
                    continue
                log_path = child / "agent.log"
                if not log_path.is_file():
                    continue
                live = merge_live and (not log_looks_finished(log_path))
                title = f"Conflit · PR #{pr_num}" if child.name.startswith("conflict-") else f"Fusion · PR #{pr_num}"
                add_source(log_path, title, "merger", live, message_path=child / "message.txt")

    sys.stdout.write(json.dumps({
        "job_id": job_id,
        "state": state,
        "attempt": attempt,
        "is_controller_live": controller_live,
        "feedback": feedback,
        "active_unblock_run_id": active_ub_run,
        "active_unblock_stage": active_ub_stage,
        "plan_tasks": plan_tasks,
        "plan_criteria": plan_criteria,
        "events": events,
        "unblock_runs": unblock_runs,
        "sources": sources,
    }, ensure_ascii=False))


def tail(req):
    home = os.path.realpath(str(sf_home()))
    raw_path = str(req.get("path") or "")
    target = os.path.realpath(os.path.expanduser(raw_path))
    if not (target == home or target.startswith(home.rstrip("/") + "/")):
        raise ValueError("Log path outside SoftwareFactory home.")
    max_bytes = max(1024, min(int(req.get("max_bytes") or 262144), 1_048_576))
    text = read_tail_utf8(target, max_bytes)
    sys.stdout.write(json.dumps({"text": text}, ensure_ascii=False))


def main():
    req = json.loads(sys.stdin.read() or "{}")
    op = req.get("op", "snapshot")
    if op == "snapshot":
        snapshot(req)
    elif op == "tail":
        tail(req)
    else:
        raise ValueError(f"Unknown activity op: {op}")


main()
"""#

    static let sfSettingsBridgeScript = #"""
import errno
import fcntl
import json
import os
from pathlib import Path
import shutil
import sqlite3
import sys


def sf_home():
    env = os.environ.get("SFACTORY_HOME", "").strip()
    if env:
        return Path(os.path.realpath(os.path.expanduser(env)))
    return Path(os.path.realpath(os.path.expanduser("~/.local/state/softwarefactory")))


def resolve_sf_binary():
    home = str(Path.home())
    candidates = [
        os.path.join(home, ".local/bin/sf"),
        "/opt/homebrew/bin/sf",
        "/usr/local/bin/sf",
    ]
    for candidate in candidates:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("sf")


def is_lock_held(path):
    try:
        fd = os.open(str(path), os.O_RDONLY)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError as exc:
            return exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


def main():
    _ = sys.stdin.read()
    home = sf_home()
    binary = resolve_sf_binary()
    db_path = home / "factory.sqlite3"
    db_present = db_path.is_file()
    settings = {}
    projects = []

    if db_present:
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                for k, v in conn.execute("SELECT key, value FROM settings").fetchall():
                    if k is not None and v is not None:
                        settings[str(k)] = str(v)
                for n, p in conn.execute("SELECT name, profile FROM projects ORDER BY name COLLATE NOCASE").fetchall():
                    if n is not None and p is not None:
                        projects.append({"name": str(n), "profile": str(p)})
            finally:
                conn.close()
        except Exception:
            pass

    tasks_running = 0
    runs_dir = home / "runs"
    if runs_dir.is_dir():
        for item in runs_dir.iterdir():
            lock = item / "lock"
            if lock.is_file() and is_lock_held(lock):
                tasks_running += 1

    unblockers_running = 0
    ub_jobs = home / "unblock/jobs"
    if ub_jobs.is_dir():
        for item in ub_jobs.iterdir():
            if item.suffix == ".lock" and is_lock_held(item):
                unblockers_running += 1
    if unblockers_running == 0:
        legacy = home / "unblock/unblocker.lock"
        if legacy.is_file() and is_lock_held(legacy):
            unblockers_running = 1

    sys.stdout.write(json.dumps({
        "sf_binary": binary,
        "sf_home": str(home),
        "db_present": db_present,
        "settings": settings,
        "projects": projects,
        "tasks_running": tasks_running,
        "unblockers_running": unblockers_running,
    }, ensure_ascii=False))


main()
"""#
}
