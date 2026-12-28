import AppUI
import RemoteSSH
import KanbanModule
import Foundation
import SQLite3

// MARK: - Typed SoftwareFactory RPC v1 Models

public struct SFRPCEnvelope<T: Decodable>: Decodable {
    public let ok: Bool
    public let schemaVersion: Int?
    public let method: String?
    public let data: T?
    public let error: String?

    private enum CodingKeys: String, CodingKey {
        case ok, method, data, error
        case schemaVersion = "schema_version"
    }
}

public struct SFVersionInfo: Decodable, Equatable, Sendable {
    public let commit: String
    public let branch: String
    public let repo: String

    public init(commit: String = "", branch: String = "", repo: String = "") {
        self.commit = commit
        self.branch = branch
        self.repo = repo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        commit = (try? c.decode(String.self, forKey: .commit)) ?? ""
        branch = (try? c.decode(String.self, forKey: .branch)) ?? ""
        repo = (try? c.decode(String.self, forKey: .repo)) ?? ""
    }

    private enum CodingKeys: String, CodingKey { case commit, branch, repo }
}

public struct SFServiceStatus: Decodable, Equatable, Sendable {
    public let enabled: Bool
    public let loaded: Bool
    public let plistInstalled: Bool
    public let plist: String
    public let kanbanFile: String
    public let linkedJobs: Int
    public let tickets: Int
    public let pausedAll: Bool
    public let pausedProjects: [String]
    public let autoMergeAll: Bool
    public let autoMergeProjects: [String]
    public let errorLogTail: String

    public init(
        enabled: Bool = false,
        loaded: Bool = false,
        plistInstalled: Bool = false,
        plist: String = "",
        kanbanFile: String = "",
        linkedJobs: Int = 0,
        tickets: Int = 0,
        pausedAll: Bool = false,
        pausedProjects: [String] = [],
        autoMergeAll: Bool = false,
        autoMergeProjects: [String] = [],
        errorLogTail: String = ""
    ) {
        self.enabled = enabled
        self.loaded = loaded
        self.plistInstalled = plistInstalled
        self.plist = plist
        self.kanbanFile = kanbanFile
        self.linkedJobs = linkedJobs
        self.tickets = tickets
        self.pausedAll = pausedAll
        self.pausedProjects = pausedProjects
        self.autoMergeAll = autoMergeAll
        self.autoMergeProjects = autoMergeProjects
        self.errorLogTail = errorLogTail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        loaded = (try? c.decode(Bool.self, forKey: .loaded)) ?? false
        plistInstalled = (try? c.decode(Bool.self, forKey: .plistInstalled)) ?? false
        plist = (try? c.decode(String.self, forKey: .plist)) ?? ""
        kanbanFile = (try? c.decode(String.self, forKey: .kanbanFile)) ?? ""
        linkedJobs = (try? c.decode(Int.self, forKey: .linkedJobs)) ?? 0
        tickets = (try? c.decode(Int.self, forKey: .tickets)) ?? 0
        pausedAll = (try? c.decode(Bool.self, forKey: .pausedAll)) ?? false
        pausedProjects = (try? c.decode([String].self, forKey: .pausedProjects)) ?? []
        autoMergeAll = (try? c.decode(Bool.self, forKey: .autoMergeAll)) ?? false
        autoMergeProjects = (try? c.decode([String].self, forKey: .autoMergeProjects)) ?? []
        errorLogTail = (try? c.decode(String.self, forKey: .errorLogTail)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, loaded, plist, tickets
        case plistInstalled = "plist_installed"
        case kanbanFile = "kanban_file"
        case linkedJobs = "linked_jobs"
        case pausedAll = "paused_all"
        case pausedProjects = "paused_projects"
        case autoMergeAll = "auto_merge_all"
        case autoMergeProjects = "auto_merge_projects"
        case errorLogTail = "error_log_tail"
    }
}

public struct SFUnblockPolicy: Decodable, Equatable, Sendable {
    public var enabled: Bool
    public var autoFixSF: Bool
    public var maxAttemptsPerJob: Int
    public var cooldownSeconds: Int
    public var maxParallel: Int
    public var sfRepo: String

    public init(
        enabled: Bool = false,
        autoFixSF: Bool = true,
        maxAttemptsPerJob: Int = 2,
        cooldownSeconds: Int = 120,
        maxParallel: Int = 1,
        sfRepo: String = ""
    ) {
        self.enabled = enabled
        self.autoFixSF = autoFixSF
        self.maxAttemptsPerJob = maxAttemptsPerJob
        self.cooldownSeconds = cooldownSeconds
        self.maxParallel = maxParallel
        self.sfRepo = sfRepo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        autoFixSF = (try? c.decode(Bool.self, forKey: .autoFixSF)) ?? true
        maxAttemptsPerJob = (try? c.decode(Int.self, forKey: .maxAttemptsPerJob)) ?? 2
        cooldownSeconds = (try? c.decode(Int.self, forKey: .cooldownSeconds)) ?? 120
        maxParallel = (try? c.decode(Int.self, forKey: .maxParallel)) ?? 1
        sfRepo = (try? c.decode(String.self, forKey: .sfRepo)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case autoFixSF = "auto_fix_sf"
        case maxAttemptsPerJob = "max_attempts_per_job"
        case cooldownSeconds = "cooldown_seconds"
        case maxParallel = "max_parallel"
        case sfRepo = "sf_repo"
    }
}

public struct SFProjectIdeasState: Decodable, Equatable, Sendable {
    public let enabled: Bool
    public let maxIdeas: Int
    public let guidance: String

    public init(enabled: Bool = false, maxIdeas: Int = 4, guidance: String = "") {
        self.enabled = enabled
        self.maxIdeas = maxIdeas
        self.guidance = guidance
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        maxIdeas = (try? c.decode(Int.self, forKey: .maxIdeas)) ?? 4
        guidance = (try? c.decode(String.self, forKey: .guidance)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, guidance
        case maxIdeas = "max_ideas"
    }
}

public struct SFProjectSummary: Decodable, Equatable, Sendable {
    public let name: String
    public let repo: String
    public let branch: String
    public let availableBranches: [String]
    public let ideas: SFProjectIdeasState
    public let bugHunt: Bool
    public let webHealth: Bool
    public let autoMerge: Bool
    public let autoMergeExplicit: Bool
    public let fullAuto: Bool
    public let paused: Bool
    public let pausedExplicit: Bool
    public let designConfigured: Bool
    public let jobsTotal: Int
    public let jobsActive: Int
    public let bugsOpen: Int
    public let memoryJourneys: Int

    public init(
        name: String,
        repo: String = "",
        branch: String = "dev",
        availableBranches: [String] = ["dev"],
        ideas: SFProjectIdeasState = .init(),
        bugHunt: Bool = false,
        webHealth: Bool = true,
        autoMerge: Bool = false,
        autoMergeExplicit: Bool = false,
        fullAuto: Bool = false,
        paused: Bool = false,
        pausedExplicit: Bool = false,
        designConfigured: Bool = false,
        jobsTotal: Int = 0,
        jobsActive: Int = 0,
        bugsOpen: Int = 0,
        memoryJourneys: Int = 0
    ) {
        self.name = name
        self.repo = repo
        self.branch = branch
        self.availableBranches = availableBranches
        self.ideas = ideas
        self.bugHunt = bugHunt
        self.webHealth = webHealth
        self.autoMerge = autoMerge
        self.autoMergeExplicit = autoMergeExplicit
        self.fullAuto = fullAuto
        self.paused = paused
        self.pausedExplicit = pausedExplicit
        self.designConfigured = designConfigured
        self.jobsTotal = jobsTotal
        self.jobsActive = jobsActive
        self.bugsOpen = bugsOpen
        self.memoryJourneys = memoryJourneys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        repo = (try? c.decode(String.self, forKey: .repo)) ?? ""
        let decodedBranch = ((try? c.decode(String.self, forKey: .branch)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        branch = decodedBranch.isEmpty ? "dev" : decodedBranch
        let decodedBranches = (try? c.decode([String].self, forKey: .availableBranches)) ?? []
        availableBranches = decodedBranches.isEmpty ? [branch] : decodedBranches
        ideas = (try? c.decode(SFProjectIdeasState.self, forKey: .ideas)) ?? .init()
        bugHunt = (try? c.decode(Bool.self, forKey: .bugHunt)) ?? false
        webHealth = (try? c.decode(Bool.self, forKey: .webHealth)) ?? true
        autoMerge = (try? c.decode(Bool.self, forKey: .autoMerge)) ?? false
        autoMergeExplicit = (try? c.decode(Bool.self, forKey: .autoMergeExplicit)) ?? false
        fullAuto = (try? c.decode(Bool.self, forKey: .fullAuto)) ?? false
        paused = (try? c.decode(Bool.self, forKey: .paused)) ?? false
        pausedExplicit = (try? c.decode(Bool.self, forKey: .pausedExplicit)) ?? false
        designConfigured = (try? c.decode(Bool.self, forKey: .designConfigured)) ?? false
        jobsTotal = (try? c.decode(Int.self, forKey: .jobsTotal)) ?? 0
        jobsActive = (try? c.decode(Int.self, forKey: .jobsActive)) ?? 0
        bugsOpen = (try? c.decode(Int.self, forKey: .bugsOpen)) ?? 0
        memoryJourneys = (try? c.decode(Int.self, forKey: .memoryJourneys)) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case name, repo, branch, ideas, paused
        case availableBranches = "available_branches"
        case bugHunt = "bug_hunt"
        case webHealth = "web_health"
        case autoMerge = "auto_merge"
        case autoMergeExplicit = "auto_merge_explicit"
        case fullAuto = "full_auto"
        case pausedExplicit = "paused_explicit"
        case designConfigured = "design_configured"
        case jobsTotal = "jobs_total"
        case jobsActive = "jobs_active"
        case bugsOpen = "bugs_open"
        case memoryJourneys = "memory_journeys"
    }
}

public struct SFJobSummary: Decodable, Equatable, Sendable {
    public let id: String
    public let project: String
    public let source: String
    public let state: String
    public let attempt: Int
    public let title: String
    public let requestPreview: String
    public let candidate: String
    public let feedback: String
    public let isLive: Bool
    public let paused: Bool
    public let prURLs: [String]
    public let lastEventKind: String
    public let lastEventTime: String
    public let costUSD: Double
    public let totalTokens: Int

    public init(
        id: String,
        project: String,
        source: String = "",
        state: String,
        attempt: Int = 1,
        title: String,
        requestPreview: String = "",
        candidate: String = "",
        feedback: String = "",
        isLive: Bool = false,
        paused: Bool = false,
        prURLs: [String] = [],
        lastEventKind: String = "",
        lastEventTime: String = "",
        costUSD: Double = 0,
        totalTokens: Int = 0
    ) {
        self.id = id
        self.project = project
        self.source = source
        self.state = state
        self.attempt = attempt
        self.title = title
        self.requestPreview = requestPreview
        self.candidate = candidate
        self.feedback = feedback
        self.isLive = isLive
        self.paused = paused
        self.prURLs = prURLs
        self.lastEventKind = lastEventKind
        self.lastEventTime = lastEventTime
        self.costUSD = costUSD
        self.totalTokens = totalTokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        project = (try? c.decode(String.self, forKey: .project)) ?? ""
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
        state = (try? c.decode(String.self, forKey: .state)) ?? "unknown"
        attempt = (try? c.decode(Int.self, forKey: .attempt)) ?? 0
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        requestPreview = (try? c.decode(String.self, forKey: .requestPreview)) ?? ""
        candidate = (try? c.decode(String.self, forKey: .candidate)) ?? ""
        feedback = (try? c.decode(String.self, forKey: .feedback)) ?? ""
        isLive = (try? c.decode(Bool.self, forKey: .isLive)) ?? false
        paused = (try? c.decode(Bool.self, forKey: .paused)) ?? false
        prURLs = (try? c.decode([String].self, forKey: .prURLs)) ?? []
        lastEventKind = (try? c.decode(String.self, forKey: .lastEventKind)) ?? ""
        lastEventTime = (try? c.decode(String.self, forKey: .lastEventTime)) ?? ""
        costUSD = (try? c.decode(Double.self, forKey: .costUSD)) ?? 0
        totalTokens = (try? c.decode(Int.self, forKey: .totalTokens)) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, source, state, attempt, title, candidate, feedback, paused
        case requestPreview = "request_preview"
        case isLive = "is_live"
        case prURLs = "pr_urls"
        case lastEventKind = "last_event_kind"
        case lastEventTime = "last_event_time"
        case costUSD = "cost_usd"
        case totalTokens = "total_tokens"
    }
}

public struct SFMergeQueueEntry: Decodable, Equatable, Sendable {
    public let seq: Int
    public let slug: String
    public let number: Int
    public let title: String
    public let head: String
    public let mode: String
    public let provider: String
    public let project: String
    public let state: String
    public let detail: String

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = (try? c.decode(Int.self, forKey: .seq)) ?? 0
        slug = (try? c.decode(String.self, forKey: .slug)) ?? ""
        number = (try? c.decode(Int.self, forKey: .number)) ?? 0
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        head = (try? c.decode(String.self, forKey: .head)) ?? ""
        mode = (try? c.decode(String.self, forKey: .mode)) ?? ""
        provider = (try? c.decode(String.self, forKey: .provider)) ?? ""
        project = (try? c.decode(String.self, forKey: .project)) ?? ""
        state = (try? c.decode(String.self, forKey: .state)) ?? ""
        detail = (try? c.decode(String.self, forKey: .detail)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case seq, slug, number, title, head, mode, provider, project, state, detail
    }
}

public struct SFUnblockRunItem: Decodable, Equatable, Sendable {
    public let id: String
    public let jobID: String
    public let project: String
    public let state: String
    public let category: String
    public let action: String
    public let summary: String
    public let sfCommit: String
    public let sfBranch: String
    public let error: String
    public let createdAt: String

    public init(
        id: String,
        jobID: String,
        project: String = "",
        state: String,
        category: String = "",
        action: String = "",
        summary: String = "",
        sfCommit: String = "",
        sfBranch: String = "",
        error: String = "",
        createdAt: String = ""
    ) {
        self.id = id
        self.jobID = jobID
        self.project = project
        self.state = state
        self.category = category
        self.action = action
        self.summary = summary
        self.sfCommit = sfCommit
        self.sfBranch = sfBranch
        self.error = error
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        jobID = (try? c.decode(String.self, forKey: .jobID)) ?? ""
        project = (try? c.decode(String.self, forKey: .project)) ?? ""
        state = (try? c.decode(String.self, forKey: .state)) ?? ""
        category = (try? c.decode(String.self, forKey: .category)) ?? ""
        action = (try? c.decode(String.self, forKey: .action)) ?? ""
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        sfCommit = (try? c.decode(String.self, forKey: .sfCommit)) ?? ""
        sfBranch = (try? c.decode(String.self, forKey: .sfBranch)) ?? ""
        error = (try? c.decode(String.self, forKey: .error)) ?? ""
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, state, category, action, summary, error
        case jobID = "job_id"
        case sfCommit = "sf_commit"
        case sfBranch = "sf_branch"
        case createdAt = "created_at"
    }
}

public struct SFQARunItem: Decodable, Equatable, Sendable {
    public let id: String
    public let project: String
    public let rev: String
    public let sha: String
    public let state: String
    public let summary: String
    public let createdAt: String
    public let reportPath: String

    public init(
        id: String,
        project: String,
        rev: String = "dev",
        sha: String = "",
        state: String,
        summary: String = "",
        createdAt: String = "",
        reportPath: String = ""
    ) {
        self.id = id
        self.project = project
        self.rev = rev
        self.sha = sha
        self.state = state
        self.summary = summary
        self.createdAt = createdAt
        self.reportPath = reportPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        project = (try? c.decode(String.self, forKey: .project)) ?? ""
        rev = (try? c.decode(String.self, forKey: .rev)) ?? ""
        sha = (try? c.decode(String.self, forKey: .sha)) ?? ""
        state = (try? c.decode(String.self, forKey: .state)) ?? ""
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? ""
        reportPath = (try? c.decode(String.self, forKey: .reportPath)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, rev, sha, state, summary
        case createdAt = "created_at"
        case reportPath = "report_path"
    }
}

public struct SFBugItem: Decodable, Equatable, Sendable {
    public let id: String
    public let project: String
    public let source: String
    public let severity: String
    public let category: String
    public let title: String
    public let observed: String
    public let expected: String
    public let file: String
    public let escaped: Bool
    public let status: String
    public let jobID: String
    public let guardrail: String
    public let createdAt: String

    public init(
        id: String,
        project: String,
        source: String = "human",
        severity: String = "high",
        category: String = "logic",
        title: String,
        observed: String = "",
        expected: String = "",
        file: String = "",
        escaped: Bool = true,
        status: String = "open",
        jobID: String = "",
        guardrail: String = "",
        createdAt: String = ""
    ) {
        self.id = id
        self.project = project
        self.source = source
        self.severity = severity
        self.category = category
        self.title = title
        self.observed = observed
        self.expected = expected
        self.file = file
        self.escaped = escaped
        self.status = status
        self.jobID = jobID
        self.guardrail = guardrail
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        project = (try? c.decode(String.self, forKey: .project)) ?? ""
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
        severity = (try? c.decode(String.self, forKey: .severity)) ?? "high"
        category = (try? c.decode(String.self, forKey: .category)) ?? "logic"
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        observed = (try? c.decode(String.self, forKey: .observed)) ?? ""
        expected = (try? c.decode(String.self, forKey: .expected)) ?? ""
        file = (try? c.decode(String.self, forKey: .file)) ?? ""
        if let boolVal = try? c.decode(Bool.self, forKey: .escaped) {
            escaped = boolVal
        } else if let intVal = try? c.decode(Int.self, forKey: .escaped) {
            escaped = intVal != 0
        } else {
            escaped = true
        }
        status = (try? c.decode(String.self, forKey: .status)) ?? "open"
        jobID = (try? c.decode(String.self, forKey: .jobID)) ?? ""
        guardrail = (try? c.decode(String.self, forKey: .guardrail)) ?? ""
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, source, severity, category, title, observed, expected, file, escaped, status, guardrail
        case jobID = "job_id"
        case createdAt = "created_at"
    }
}

public struct SFUsageBucket: Decodable, Equatable, Sendable {
    public let calls: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheCreationTokens: Int
    public let totalTokens: Int
    public let costUSD: Double
    public let durationSeconds: Double

    public init(
        calls: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        totalTokens: Int = 0,
        costUSD: Double = 0,
        durationSeconds: Double = 0
    ) {
        self.calls = calls
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.totalTokens = totalTokens
        self.costUSD = costUSD
        self.durationSeconds = durationSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        calls = (try? c.decode(Int.self, forKey: .calls)) ?? 0
        inputTokens = (try? c.decode(Int.self, forKey: .inputTokens)) ?? 0
        outputTokens = (try? c.decode(Int.self, forKey: .outputTokens)) ?? 0
        cacheReadTokens = (try? c.decode(Int.self, forKey: .cacheReadTokens)) ?? 0
        cacheCreationTokens = (try? c.decode(Int.self, forKey: .cacheCreationTokens)) ?? 0
        totalTokens = (try? c.decode(Int.self, forKey: .totalTokens))
            ?? (inputTokens + outputTokens + cacheReadTokens + cacheCreationTokens)
        costUSD = (try? c.decode(Double.self, forKey: .costUSD)) ?? 0
        durationSeconds = (try? c.decode(Double.self, forKey: .durationSeconds)) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case calls
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case cacheCreationTokens = "cache_creation_tokens"
        case totalTokens = "total_tokens"
        case costUSD = "cost_usd"
        case durationSeconds = "duration_seconds"
    }
}

public struct SFUsagePoint: Equatable, Sendable {
    public let timestamp: Date
    public let project: String
    public let role: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let thinkingTokens: Int
    public let cacheReadTokens: Int
    public let cacheCreationTokens: Int
    public let costUSD: Double

    public var totalTokens: Int {
        inputTokens + outputTokens + cacheReadTokens + cacheCreationTokens
    }

    public var uncachedTokens: Int {
        inputTokens + outputTokens
    }
}

public struct SFMetricsSnapshot: Decodable, Equatable, Sendable {
    public struct JobsStats: Decodable, Equatable, Sendable {
        public let total: Int
        public let verified: Int
        public let verifiedFirstTry: Int
        public let repairedThenVerified: Int
        public let failed: Int
        public let clarify: Int
        public let active: Int

        public init(total: Int = 0, verified: Int = 0, verifiedFirstTry: Int = 0, repairedThenVerified: Int = 0, failed: Int = 0, clarify: Int = 0, active: Int = 0) {
            self.total = total; self.verified = verified; self.verifiedFirstTry = verifiedFirstTry
            self.repairedThenVerified = repairedThenVerified; self.failed = failed; self.clarify = clarify; self.active = active
        }

        private enum CodingKeys: String, CodingKey {
            case total, verified, failed, clarify, active
            case verifiedFirstTry = "verified_first_try"
            case repairedThenVerified = "repaired_then_verified"
        }
    }

    public struct ProofsStats: Decodable, Equatable, Sendable {
        public let total: Int
        public let passed: Int
        public let failed: Int
        public let inconclusive: Int
        public let inconclusiveRate: Double
        public let regressionRuns: Int
        public let regressionsCaught: Int

        public init(total: Int = 0, passed: Int = 0, failed: Int = 0, inconclusive: Int = 0, inconclusiveRate: Double = 0, regressionRuns: Int = 0, regressionsCaught: Int = 0) {
            self.total = total; self.passed = passed; self.failed = failed; self.inconclusive = inconclusive
            self.inconclusiveRate = inconclusiveRate; self.regressionRuns = regressionRuns; self.regressionsCaught = regressionsCaught
        }

        private enum CodingKeys: String, CodingKey {
            case total, passed, failed, inconclusive
            case inconclusiveRate = "inconclusive_rate"
            case regressionRuns = "regression_runs"
            case regressionsCaught = "regressions_caught"
        }
    }

    public struct BugsStats: Decodable, Equatable, Sendable {
        public let total: Int
        public let caughtBySF: Int
        public let escapedToHuman: Int
        public let detectionRate: Double?
        public let open: Int
        public let fixed: Int
        public let guardrailsCount: Int

        public init(total: Int = 0, caughtBySF: Int = 0, escapedToHuman: Int = 0, detectionRate: Double? = nil, open: Int = 0, fixed: Int = 0, guardrailsCount: Int = 0) {
            self.total = total; self.caughtBySF = caughtBySF; self.escapedToHuman = escapedToHuman
            self.detectionRate = detectionRate; self.open = open; self.fixed = fixed; self.guardrailsCount = guardrailsCount
        }

        private enum CodingKeys: String, CodingKey {
            case total, open, fixed
            case caughtBySF = "caught_by_sf"
            case escapedToHuman = "escaped_to_human"
            case detectionRate = "detection_rate"
            case guardrailsCount = "guardrails_count"
        }
    }

    public struct UsageSummary: Decodable, Equatable, Sendable {
        public let totals: SFUsageBucket
        public let byProvider: [String: SFUsageBucket]
        public let byRole: [String: SFUsageBucket]

        public init(totals: SFUsageBucket = .init(), byProvider: [String: SFUsageBucket] = [:], byRole: [String: SFUsageBucket] = [:]) {
            self.totals = totals; self.byProvider = byProvider; self.byRole = byRole
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let nested = try? c.decode(SFUsageBucket.self, forKey: .totals) {
                totals = nested
            } else {
                totals = (try? SFUsageBucket(from: decoder)) ?? .init()
            }
            byProvider = (try? c.decode([String: SFUsageBucket].self, forKey: .byProvider)) ?? [:]
            byRole = (try? c.decode([String: SFUsageBucket].self, forKey: .byRole)) ?? [:]
        }

        private enum CodingKeys: String, CodingKey {
            case totals
            case byProvider = "by_provider"
            case byRole = "by_role"
        }
    }

    public let project: String
    public let jobs: JobsStats
    public let proofs: ProofsStats
    public let bugs: BugsStats
    public let projectMemoryJourneys: Int
    public let usage: UsageSummary

    public init(
        project: String = "all",
        jobs: JobsStats = .init(),
        proofs: ProofsStats = .init(),
        bugs: BugsStats = .init(),
        projectMemoryJourneys: Int = 0,
        usage: UsageSummary = .init()
    ) {
        self.project = project
        self.jobs = jobs
        self.proofs = proofs
        self.bugs = bugs
        self.projectMemoryJourneys = projectMemoryJourneys
        self.usage = usage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        project = (try? c.decode(String.self, forKey: .project)) ?? "all"
        jobs = (try? c.decode(JobsStats.self, forKey: .jobs)) ?? .init()
        proofs = (try? c.decode(ProofsStats.self, forKey: .proofs)) ?? .init()
        bugs = (try? c.decode(BugsStats.self, forKey: .bugs)) ?? .init()
        projectMemoryJourneys = (try? c.decode(Int.self, forKey: .projectMemoryJourneys)) ?? 0
        usage = (try? c.decode(UsageSummary.self, forKey: .usage)) ?? .init()
    }

    private enum CodingKeys: String, CodingKey {
        case project, jobs, proofs, bugs, usage
        case projectMemoryJourneys = "project_memory_journeys"
    }
}

public struct SFMemoryJourney: Decodable, Equatable, Sendable {
    public let id: String
    public let criterion: String
    public let expected: String
    public let steps: [String]
    public let command: [String]
    public let firstVerifiedJob: String
    public let lastVerifiedJob: String

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        criterion = (try? c.decode(String.self, forKey: .criterion)) ?? ""
        expected = (try? c.decode(String.self, forKey: .expected)) ?? ""
        steps = (try? c.decode([String].self, forKey: .steps)) ?? []
        command = (try? c.decode([String].self, forKey: .command)) ?? []
        firstVerifiedJob = (try? c.decode(String.self, forKey: .firstVerifiedJob)) ?? ""
        lastVerifiedJob = (try? c.decode(String.self, forKey: .lastVerifiedJob)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case id, criterion, expected, steps, command
        case firstVerifiedJob = "first_verified_job"
        case lastVerifiedJob = "last_verified_job"
    }
}

public struct SFMemoryResponse: Decodable, Equatable, Sendable {
    public let project: String
    public let journeys: [SFMemoryJourney]
}

public struct SFDesignResponse: Decodable, Equatable, Sendable {
    public struct Policy: Decodable, Equatable, Sendable {
        public struct ViewSpec: Decodable, Equatable, Sendable {
            public let id: String
            public let path: String
        }
        public let font: String?
        public let views: [ViewSpec]?
    }
    public let project: String
    public let configured: Bool
    public let policy: Policy?
}

public struct SFAllocationRPC: Decodable, Equatable, Sendable {
    public let tasks: Int
    public let tasksPerProject: Int
    public let workers: Int
    public let unblockers: Int
    public let tasksRunning: Int
    public let unblockersRunning: Int

    public init(
        tasks: Int = 2,
        tasksPerProject: Int = 0,
        workers: Int = 2,
        unblockers: Int = 1,
        tasksRunning: Int = 0,
        unblockersRunning: Int = 0
    ) {
        self.tasks = tasks
        self.tasksPerProject = tasksPerProject
        self.workers = workers
        self.unblockers = unblockers
        self.tasksRunning = tasksRunning
        self.unblockersRunning = unblockersRunning
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tasks = (try? c.decode(Int.self, forKey: .tasks)) ?? 2
        tasksPerProject = (try? c.decode(Int.self, forKey: .tasksPerProject)) ?? 0
        workers = (try? c.decode(Int.self, forKey: .workers)) ?? 2
        unblockers = (try? c.decode(Int.self, forKey: .unblockers)) ?? 1
        tasksRunning = (try? c.decode(Int.self, forKey: .tasksRunning)) ?? 0
        unblockersRunning = (try? c.decode(Int.self, forKey: .unblockersRunning)) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case tasks, workers, unblockers
        case tasksPerProject = "tasks_per_project"
        case tasksRunning = "tasks_running"
        case unblockersRunning = "unblockers_running"
    }
}

public struct SFOverviewSnapshot: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let version: SFVersionInfo
    public let sfHome: String
    public let bugSeverities: [String]
    public let bugCategories: [String]
    public let service: SFServiceStatus
    public let allocation: SFAllocationRPC
    public let unblockPolicy: SFUnblockPolicy
    public let projects: [SFProjectSummary]
    public let jobs: [SFJobSummary]
    public let mergeQueue: [SFMergeQueueEntry]
    public let unblockRuns: [SFUnblockRunItem]
    public let qaRuns: [SFQARunItem]
    public let bugs: [SFBugItem]
    public let metrics: SFMetricsSnapshot

    public init(
        schemaVersion: Int = 1,
        version: SFVersionInfo = .init(),
        sfHome: String = "",
        bugSeverities: [String] = ["critical", "high", "medium", "low"],
        bugCategories: [String] = ["logic", "edge-case", "regression", "error-handling", "concurrency", "security", "ui-runtime", "missing-test", "contract"],
        service: SFServiceStatus = .init(),
        allocation: SFAllocationRPC = .init(),
        unblockPolicy: SFUnblockPolicy = .init(),
        projects: [SFProjectSummary] = [],
        jobs: [SFJobSummary] = [],
        mergeQueue: [SFMergeQueueEntry] = [],
        unblockRuns: [SFUnblockRunItem] = [],
        qaRuns: [SFQARunItem] = [],
        bugs: [SFBugItem] = [],
        metrics: SFMetricsSnapshot = .init()
    ) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.sfHome = sfHome
        self.bugSeverities = bugSeverities
        self.bugCategories = bugCategories
        self.service = service
        self.allocation = allocation
        self.unblockPolicy = unblockPolicy
        self.projects = projects
        self.jobs = jobs
        self.mergeQueue = mergeQueue
        self.unblockRuns = unblockRuns
        self.qaRuns = qaRuns
        self.bugs = bugs
        self.metrics = metrics
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        version = (try? c.decode(SFVersionInfo.self, forKey: .version)) ?? .init()
        sfHome = (try? c.decode(String.self, forKey: .sfHome)) ?? ""
        bugSeverities = (try? c.decode([String].self, forKey: .bugSeverities)) ?? ["critical", "high", "medium", "low"]
        bugCategories = (try? c.decode([String].self, forKey: .bugCategories))
            ?? ["logic", "edge-case", "regression", "error-handling", "concurrency", "security", "ui-runtime", "missing-test", "contract"]
        service = (try? c.decode(SFServiceStatus.self, forKey: .service)) ?? .init()
        allocation = (try? c.decode(SFAllocationRPC.self, forKey: .allocation)) ?? .init()
        unblockPolicy = (try? c.decode(SFUnblockPolicy.self, forKey: .unblockPolicy)) ?? .init()
        projects = (try? c.decode([SFProjectSummary].self, forKey: .projects)) ?? []
        jobs = (try? c.decode([SFJobSummary].self, forKey: .jobs)) ?? []
        mergeQueue = (try? c.decode([SFMergeQueueEntry].self, forKey: .mergeQueue)) ?? []
        unblockRuns = (try? c.decode([SFUnblockRunItem].self, forKey: .unblockRuns)) ?? []
        qaRuns = (try? c.decode([SFQARunItem].self, forKey: .qaRuns)) ?? []
        bugs = (try? c.decode([SFBugItem].self, forKey: .bugs)) ?? []
        metrics = (try? c.decode(SFMetricsSnapshot.self, forKey: .metrics)) ?? .init()
    }

    private enum CodingKeys: String, CodingKey {
        case version, service, allocation, projects, jobs, bugs, metrics
        case schemaVersion = "schema_version"
        case sfHome = "sf_home"
        case bugSeverities = "bug_severities"
        case bugCategories = "bug_categories"
        case unblockPolicy = "unblock_policy"
        case mergeQueue = "merge_queue"
        case unblockRuns = "unblock_runs"
        case qaRuns = "qa_runs"
    }
}

public struct SFActionAck: Decodable, Equatable, Sendable {
    public let id: String?
    public let state: String?
    public let launched: Bool?
    public let project: String?
}

public struct SFBugReportDraft: Sendable {
    public var project: String
    public var title: String
    public var observed: String
    public var expected: String
    public var severity: String
    public var category: String
    public var file: String
    public var guardrail: String
    public var submitJob: Bool
}

public enum SoftwareFactoryClientError: LocalizedError, Equatable {
    case binaryNotFound
    case rpcFailed(String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Commande `sf` introuvable. Installe SoftwareFactory dans ~/.local/bin/sf."
        case .rpcFailed(let message):
            return message
        case .decodingFailed(let message):
            return "Réponse SoftwareFactory invalide : \(message)"
        }
    }
}

// MARK: - Unified Local + SSH RPC Client

public final class SoftwareFactoryClient: @unchecked Sendable {
    public typealias Transport = @Sendable (_ target: KanbanMachineTarget, _ method: String, _ payload: Data, _ timeout: TimeInterval) throws -> Data
    public typealias UsageHistoryLoader = @Sendable (_ target: KanbanMachineTarget, _ sfHome: String) throws -> [SFUsagePoint]

    private let sfHomeURL: URL
    private let explicitBinaryPath: String?
    private let transport: Transport
    private let usageHistoryLoader: UsageHistoryLoader
    private let queue = DispatchQueue(label: "com.agentdouble.termia.sf-client", qos: .userInitiated)

    public init(
        sfHomeURL: URL? = nil,
        binaryPath: String? = nil,
        transport: Transport? = nil,
        usageHistoryLoader: UsageHistoryLoader? = nil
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
        let resolvedHome = self.sfHomeURL
        let resolvedBinary = binaryPath
        self.transport = transport ?? { target, method, payload, timeout in
            try Self.defaultTransport(
                target: target,
                method: method,
                payload: payload,
                timeout: timeout,
                sfHomeURL: resolvedHome,
                explicitBinaryPath: resolvedBinary
            )
        }
        self.usageHistoryLoader = usageHistoryLoader ?? { target, sfHome in
            try Self.defaultLoadUsageHistory(target: target, sfHome: sfHome, defaultLocalHome: resolvedHome)
        }
    }

    public static func resolveLocalBinary(explicitPath: String? = nil) -> String? {
        if let explicitPath {
            return explicitPath.isEmpty ? nil : explicitPath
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

    private static func defaultTransport(
        target: KanbanMachineTarget,
        method: String,
        payload: Data,
        timeout: TimeInterval,
        sfHomeURL: URL,
        explicitBinaryPath: String?
    ) throws -> Data {
        switch target {
        case .local:
            guard let binary = resolveLocalBinary(explicitPath: explicitBinaryPath) else {
                throw SoftwareFactoryClientError.binaryNotFound
            }
            return try RemoteExecution.runProcess(
                executableURL: URL(fileURLWithPath: binary),
                arguments: ["--home", sfHomeURL.path, "rpc", method, "--stdin"],
                timeout: timeout,
                input: payload,
                maxStdoutBytes: 8 * 1024 * 1024
            )
        case .remote(let connection):
            if RemoteExecution.isWindows(connection) {
                throw RemoteFailure(WindowsRemoteShell.unsupportedFeatureMessage(for: "SoftwareFactory distant"))
            }
            let cmd = ShellQuote.command(["sf", "rpc", method, "--stdin"])
            return try RemoteExecution.run(connection, command: cmd, timeout: timeout, input: payload)
        }
    }

    public func callSync<T: Decodable>(
        target: KanbanMachineTarget,
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 30,
        as type: T.Type = T.self
    ) throws -> T {
        let payload = try JSONSerialization.data(withJSONObject: params, options: [])
        let raw: Data
        do {
            raw = try transport(target, method, payload, timeout)
        } catch let error as SoftwareFactoryClientError {
            throw error
        } catch {
            let msg = error.localizedDescription
            if msg.contains("invalid choice: 'rpc'") {
                throw SoftwareFactoryClientError.rpcFailed(
                    "Version ancienne de `sf` détectée sur \(target.displayName). Mets à jour SoftwareFactory pour activer l’API centralisée."
                )
            }
            throw SoftwareFactoryClientError.rpcFailed(msg)
        }
        do {
            let envelope = try JSONDecoder().decode(SFRPCEnvelope<T>.self, from: raw)
            if !envelope.ok {
                throw SoftwareFactoryClientError.rpcFailed(envelope.error ?? "Erreur RPC SoftwareFactory.")
            }
            guard let value = envelope.data else {
                throw SoftwareFactoryClientError.decodingFailed("champ data absent pour \(method)")
            }
            return value
        } catch let error as SoftwareFactoryClientError {
            throw error
        } catch {
            throw SoftwareFactoryClientError.decodingFailed(error.localizedDescription)
        }
    }

    public func call<T: Decodable & Sendable>(
        target: KanbanMachineTarget,
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 30,
        as type: T.Type = T.self,
        completion: @escaping @MainActor (Result<T, Error>) -> Void
    ) {
        let payloadData: Data
        do {
            payloadData = try JSONSerialization.data(withJSONObject: params, options: [])
        } catch {
            Task { @MainActor in completion(.failure(error)) }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            let result: Result<T, Error>
            do {
                let raw = try self.transport(target, method, payloadData, timeout)
                let envelope = try JSONDecoder().decode(SFRPCEnvelope<T>.self, from: raw)
                if !envelope.ok {
                    throw SoftwareFactoryClientError.rpcFailed(envelope.error ?? "Erreur RPC SoftwareFactory.")
                }
                guard let value = envelope.data else {
                    throw SoftwareFactoryClientError.decodingFailed("champ data absent pour \(method)")
                }
                result = .success(value)
            } catch let error as SoftwareFactoryClientError {
                result = .failure(error)
            } catch {
                let msg = error.localizedDescription
                if msg.contains("invalid choice: 'rpc'") {
                    result = .failure(SoftwareFactoryClientError.rpcFailed(
                        "Version ancienne de `sf` sur \(target.displayName). Mets à jour SoftwareFactory."
                    ))
                } else {
                    result = .failure(SoftwareFactoryClientError.rpcFailed(msg))
                }
            }
            Task { @MainActor in completion(result) }
        }
    }

    public func callRawJSON(
        target: KanbanMachineTarget,
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 30,
        completion: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        let payloadData: Data
        do {
            payloadData = try JSONSerialization.data(withJSONObject: params, options: [])
        } catch {
            Task { @MainActor in completion(.failure(error)) }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            let result: Result<String, Error>
            do {
                let raw = try self.transport(target, method, payloadData, timeout)
                if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
                    if let ok = obj["ok"] as? Bool, !ok {
                        let msg = (obj["error"] as? String) ?? "Erreur RPC SoftwareFactory."
                        result = .failure(SoftwareFactoryClientError.rpcFailed(msg))
                    } else if let dataObj = obj["data"], !(dataObj is NSNull) {
                        if JSONSerialization.isValidJSONObject(dataObj),
                           let pretty = try? JSONSerialization.data(withJSONObject: dataObj, options: [.prettyPrinted, .sortedKeys]),
                           let text = String(data: pretty, encoding: .utf8) {
                            result = .success(text)
                        } else {
                            result = .success(String(describing: dataObj))
                        }
                    } else {
                        result = .success("null")
                    }
                } else {
                    result = .success(String(decoding: raw, as: UTF8.self))
                }
            } catch {
                result = .failure(error)
            }
            Task { @MainActor in completion(result) }
        }
    }

    // MARK: - High-Level Operations

    public func fetchOverview(
        target: KanbanMachineTarget,
        project: String? = nil,
        completion: @escaping @MainActor (Result<SFOverviewSnapshot, Error>) -> Void
    ) {
        var params: [String: Any] = [:]
        if let project, !project.isEmpty { params["project"] = project }
        call(target: target, method: "overview", params: params, as: SFOverviewSnapshot.self, completion: completion)
    }

    public func serviceAction(
        target: KanbanMachineTarget,
        action: String,
        params: [String: Any] = [:],
        completion: @escaping @MainActor (Result<SFServiceStatus, Error>) -> Void
    ) {
        call(target: target, method: "service.\(action)", params: params, as: SFServiceStatus.self, completion: completion)
    }

    public func syncKanban(
        target: KanbanMachineTarget,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(target: target, method: "service.sync", params: [:], as: SFActionAck.self, completion: completion)
    }

    public func submitJob(
        target: KanbanMachineTarget,
        project: String,
        request: String,
        runNow: Bool = true,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "job.submit",
            params: ["project": project, "request": request, "run": runNow],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func resumeJob(
        target: KanbanMachineTarget,
        jobID: String,
        feedback: String = "",
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "job.resume",
            params: ["job_id": jobID, "feedback": feedback, "run": true],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func reviseJob(
        target: KanbanMachineTarget,
        jobID: String,
        feedback: String,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "job.revise",
            params: ["job_id": jobID, "feedback": feedback, "run": true],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func answerJob(
        target: KanbanMachineTarget,
        jobID: String,
        text: String,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "job.answer",
            params: ["job_id": jobID, "text": text, "run": true],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func setPause(
        target: KanbanMachineTarget,
        all: Bool = false,
        project: String? = nil,
        jobID: String? = nil,
        paused: Bool,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        var params: [String: Any] = ["paused": paused]
        if all { params["all"] = true }
        if let project, !project.isEmpty { params["project"] = project }
        if let jobID, !jobID.isEmpty { params["job_id"] = jobID }
        call(target: target, method: "policy.pause.set", params: params, as: SFActionAck.self, completion: completion)
    }

    public func setAutoMerge(
        target: KanbanMachineTarget,
        all: Bool = false,
        project: String? = nil,
        enabled: Bool,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        var params: [String: Any] = ["enabled": enabled]
        if all { params["all"] = true }
        if let project, !project.isEmpty { params["project"] = project }
        call(target: target, method: "policy.auto_merge.set", params: params, as: SFActionAck.self, completion: completion)
    }

    public func setFullAuto(
        target: KanbanMachineTarget,
        project: String,
        enabled: Bool,
        branch: String? = nil,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        var params: [String: Any] = ["project": project, "enabled": enabled]
        if let branch, !branch.isEmpty { params["branch"] = branch }
        call(target: target, method: "policy.full_auto.set", params: params, as: SFActionAck.self, completion: completion)
    }

    public func setProjectBranch(
        target: KanbanMachineTarget,
        project: String,
        branch: String,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "policy.branch.set",
            params: ["project": project, "branch": branch],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func saveQAPolicy(
        target: KanbanMachineTarget,
        project: String,
        bugHunt: Bool,
        webHealth: Bool,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "policy.qa.set",
            params: ["project": project, "bug_hunt": bugHunt, "web_health": webHealth],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func runQA(
        target: KanbanMachineTarget,
        project: String,
        staticOnly: Bool,
        createKanban: Bool,
        createJobs: Bool,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "qa.run",
            params: [
                "project": project,
                "static_only": staticOnly,
                "create_kanban": createKanban,
                "create_jobs": createJobs,
                "async": true,
            ],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func reportBug(
        target: KanbanMachineTarget,
        draft: SFBugReportDraft,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "bugs.report",
            params: [
                "project": draft.project,
                "title": draft.title,
                "observed": draft.observed,
                "expected": draft.expected,
                "severity": draft.severity,
                "category": draft.category,
                "file": draft.file,
                "guardrail": draft.guardrail,
                "submit_job": draft.submitJob,
                "run": draft.submitJob,
            ],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func resolveBug(
        target: KanbanMachineTarget,
        bugID: String,
        status: String = "fixed",
        guardrail: String?,
        completion: @escaping @MainActor (Result<SFBugItem, Error>) -> Void
    ) {
        var params: [String: Any] = ["bug_id": bugID, "status": status]
        if let guardrail { params["guardrail"] = guardrail }
        call(target: target, method: "bugs.resolve", params: params, as: SFBugItem.self, completion: completion)
    }

    public func saveUnblockPolicy(
        target: KanbanMachineTarget,
        policy: SFUnblockPolicy,
        completion: @escaping @MainActor (Result<SFUnblockPolicy, Error>) -> Void
    ) {
        call(
            target: target,
            method: "policy.unblock.set",
            params: [
                "enabled": policy.enabled,
                "auto_fix_sf": policy.autoFixSF,
                "max_attempts_per_job": policy.maxAttemptsPerJob,
                "cooldown_seconds": policy.cooldownSeconds,
                "max_parallel": policy.maxParallel,
            ],
            as: SFUnblockPolicy.self,
            completion: completion
        )
    }

    public func runUnblock(
        target: KanbanMachineTarget,
        jobID: String? = nil,
        force: Bool = false,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        var params: [String: Any] = ["force": force, "async": true]
        if let jobID, !jobID.isEmpty { params["job_id"] = jobID }
        call(target: target, method: "unblock.run", params: params, as: SFActionAck.self, completion: completion)
    }

    public func cancelMergeQueue(
        target: KanbanMachineTarget,
        slug: String,
        number: Int,
        completion: @escaping @MainActor (Result<SFActionAck, Error>) -> Void
    ) {
        call(
            target: target,
            method: "merge_queue.cancel",
            params: ["slug": slug, "numbers": [number]],
            as: SFActionAck.self,
            completion: completion
        )
    }

    public func fetchMemory(
        target: KanbanMachineTarget,
        project: String,
        completion: @escaping @MainActor (Result<SFMemoryResponse, Error>) -> Void
    ) {
        call(target: target, method: "memory.list", params: ["project": project], as: SFMemoryResponse.self, completion: completion)
    }

    public func fetchDesign(
        target: KanbanMachineTarget,
        project: String,
        completion: @escaping @MainActor (Result<SFDesignResponse, Error>) -> Void
    ) {
        call(target: target, method: "design.show", params: ["project": project], as: SFDesignResponse.self, completion: completion)
    }

    public func fetchUsageHistory(
        target: KanbanMachineTarget,
        sfHome: String = "",
        completion: @escaping @MainActor (Result<[SFUsagePoint], Error>) -> Void
    ) {
        let loader = usageHistoryLoader
        queue.async {
            let result: Result<[SFUsagePoint], Error>
            do {
                result = .success(try loader(target, sfHome))
            } catch {
                result = .failure(error)
            }
            Task { @MainActor in completion(result) }
        }
    }

    public static func defaultLoadUsageHistory(
        target: KanbanMachineTarget,
        sfHome: String,
        defaultLocalHome: URL
    ) throws -> [SFUsagePoint] {
        switch target {
        case .local:
            let base = sfHome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? defaultLocalHome
                : URL(fileURLWithPath: (sfHome as NSString).expandingTildeInPath, isDirectory: true)
            let dbURL = base.appendingPathComponent("factory.sqlite3")
            guard FileManager.default.fileExists(atPath: dbURL.path) else { return [] }
            return try readUsageHistorySQLite(at: dbURL)
        case .remote(let connection):
            let script = """
            import json, os, sqlite3, sys
            home = os.path.expanduser(sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else os.environ.get('SFACTORY_HOME') or '~/.local/state/softwarefactory')
            path = os.path.join(home, 'factory.sqlite3')
            if not os.path.exists(path):
                print('[]')
                raise SystemExit(0)
            try:
                con = sqlite3.connect(f'file:{path}?mode=ro', uri=True)
                cur = con.execute("SELECT created_at, project, role, input_tokens, output_tokens, thinking_tokens, cache_read_tokens, cache_creation_tokens, cost_usd FROM agent_usage ORDER BY seq ASC")
                print(json.dumps(cur.fetchall()))
                con.close()
            except sqlite3.OperationalError:
                print('[]')
            """
            if RemoteExecution.isWindows(connection) {
                return []
            }
            let cmd = ShellQuote.command(["python3", "-c", script, sfHome])
            let data = try RemoteExecution.run(connection, command: cmd, timeout: 20)
            return decodeRemoteUsageRows(data)
        }
    }

    public static func readUsageHistorySQLite(at url: URL) throws -> [SFUsagePoint] {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)

        let sql = """
        SELECT created_at, project, role, input_tokens, output_tokens, thinking_tokens,
               cache_read_tokens, cache_creation_tokens, cost_usd
        FROM agent_usage
        ORDER BY seq ASC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var points: [SFUsagePoint] = []
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let rawDate = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                  let date = fractional.date(from: rawDate) ?? standard.date(from: rawDate) else { continue }
            let project = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let role = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            guard !role.isEmpty else { continue }
            points.append(SFUsagePoint(
                timestamp: date,
                project: project,
                role: role,
                inputTokens: Int(sqlite3_column_int64(stmt, 3)),
                outputTokens: Int(sqlite3_column_int64(stmt, 4)),
                thinkingTokens: Int(sqlite3_column_int64(stmt, 5)),
                cacheReadTokens: Int(sqlite3_column_int64(stmt, 6)),
                cacheCreationTokens: Int(sqlite3_column_int64(stmt, 7)),
                costUSD: sqlite3_column_double(stmt, 8)
            ))
        }
        return points
    }

    private static func decodeRemoteUsageRows(_ data: Data) -> [SFUsagePoint] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return [] }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]

        var points: [SFUsagePoint] = []
        points.reserveCapacity(rows.count)
        for row in rows where row.count >= 9 {
            guard let rawDate = row[0] as? String,
                  let date = fractional.date(from: rawDate) ?? standard.date(from: rawDate),
                  let role = row[2] as? String, !role.isEmpty else { continue }
            let project = row[1] as? String ?? ""
            let intVal: (Any) -> Int = { ($0 as? NSNumber)?.intValue ?? 0 }
            let dblVal: (Any) -> Double = { ($0 as? NSNumber)?.doubleValue ?? 0 }
            points.append(SFUsagePoint(
                timestamp: date,
                project: project,
                role: role,
                inputTokens: intVal(row[3]),
                outputTokens: intVal(row[4]),
                thinkingTokens: intVal(row[5]),
                cacheReadTokens: intVal(row[6]),
                cacheCreationTokens: intVal(row[7]),
                costUSD: dblVal(row[8])
            ))
        }
        return points
    }
}
