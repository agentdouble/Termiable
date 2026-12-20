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

    static var kanbanBridgeScript: String { RemotePythonScripts.source(named: "kanban_bridge.py") }

    static var activityBridgeScript: String { RemotePythonScripts.source(named: "sf_activity.py") }

    static var sfSettingsBridgeScript: String { RemotePythonScripts.source(named: "sf_settings.py") }
}
