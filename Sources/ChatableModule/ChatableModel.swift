import AppUI
import RemoteSSH
import AgentsCore
import CryptoKit
import Foundation

/// Operating mode of a Chatable tab.
public enum ChatableMode: String, Codable, Equatable, Sendable {
    case direct
    case cto
}

/// Persisted metadata for a Chatable tab inside a workspace session.
public struct ChatableTabState: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var directory: String
    public var agent: SessionAgent
    public var mode: ChatableMode
    public var title: String?
    /// Per-agent CLI conversation/session/thread IDs so each agent can resume cleanly.
    public var conversationIDs: [String: String]
    /// Per-agent explicit model overrides (`nil` = agent's own configured default).
    public var modelOverrides: [String: String]
    /// Per-agent explicit reasoning effort overrides (`nil` = agent's own configured default).
    public var effortOverrides: [String: String]
    /// Additional authorized local or remote SSH folders that a CTO tab can dispatch workers to.
    public var ctoTargets: [CTOScopeTarget]?
    /// The CTO of the dedicated view has no folder of its own: only `ctoTargets` are in scope,
    /// and `directory` is the neutral place its agent runs in.
    public var ctoProjectsOnly: Bool
    /// Screen perception/control level granted to CTO via Peekaboo on macOS.
    public var screenAccessMode: CTOScreenAccessMode
    /// Fast agent, model and effort used when delegating macOS computer-use (Peekaboo) tasks.
    public var ctoComputerUseSettings: CTOComputerUseSettings
    /// Agent, model and effort given to the workers a CTO tab launches.
    public var ctoWorkerSettings: CTOWorkerSettings
    /// When false (default), CTO replies stay short (1-3 sentences); when true, CTO can develop freely.
    public var ctoDetailedReplies: Bool
    /// Kanban mode: development tasks become Factory Studio tickets instead of workers.
    public var ctoKanban: CTOKanbanSettings
    /// Automatic CTO context compaction threshold in tokens (`0` = disabled, default `200_000`).
    public var autoCompactThresholdTokens: Int

    public init(
        id: UUID = UUID(),
        directory: String,
        agent: SessionAgent = .agy,
        mode: ChatableMode = .direct,
        title: String? = nil,
        conversationIDs: [String: String] = [:],
        modelOverrides: [String: String] = [:],
        effortOverrides: [String: String] = [:],
        ctoTargets: [CTOScopeTarget]? = nil,
        ctoProjectsOnly: Bool = false,
        screenAccessMode: CTOScreenAccessMode = .off,
        ctoComputerUseSettings: CTOComputerUseSettings = CTOComputerUseSettings(),
        ctoWorkerSettings: CTOWorkerSettings = CTOWorkerSettings(),
        ctoDetailedReplies: Bool = false,
        ctoKanban: CTOKanbanSettings = CTOKanbanSettings(),
        autoCompactThresholdTokens: Int = CTOContextCompaction.defaultThresholdTokens
    ) {
        self.id = id
        self.directory = directory
        self.agent = agent
        self.mode = mode
        self.title = title
        self.conversationIDs = conversationIDs
        self.modelOverrides = modelOverrides
        self.effortOverrides = effortOverrides
        self.ctoTargets = ctoTargets
        self.ctoProjectsOnly = ctoProjectsOnly
        self.screenAccessMode = screenAccessMode
        self.ctoComputerUseSettings = ctoComputerUseSettings
        self.ctoWorkerSettings = ctoWorkerSettings
        self.ctoDetailedReplies = ctoDetailedReplies
        self.ctoKanban = ctoKanban
        self.autoCompactThresholdTokens = CTOContextCompaction.normalizedThreshold(autoCompactThresholdTokens)
    }

    private enum CodingKeys: String, CodingKey {
        case id, directory, agent, mode, title, conversationIDs, modelOverrides, effortOverrides, ctoTargets, ctoProjectsOnly, screenAccessMode, ctoComputerUseSettings, ctoWorkerSettings, ctoDetailedReplies, ctoKanban, autoCompactThresholdTokens
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        directory = try container.decode(String.self, forKey: .directory)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent) ?? .agy
        mode = try container.decodeIfPresent(ChatableMode.self, forKey: .mode) ?? .direct
        title = try container.decodeIfPresent(String.self, forKey: .title)
        conversationIDs = try container.decodeIfPresent([String: String].self, forKey: .conversationIDs) ?? [:]
        modelOverrides = try container.decodeIfPresent([String: String].self, forKey: .modelOverrides) ?? [:]
        effortOverrides = try container.decodeIfPresent([String: String].self, forKey: .effortOverrides) ?? [:]
        ctoTargets = try container.decodeIfPresent([CTOScopeTarget].self, forKey: .ctoTargets)
        ctoProjectsOnly = try container.decodeIfPresent(Bool.self, forKey: .ctoProjectsOnly) ?? false
        screenAccessMode = try container.decodeIfPresent(CTOScreenAccessMode.self, forKey: .screenAccessMode) ?? .off
        ctoComputerUseSettings = try container.decodeIfPresent(CTOComputerUseSettings.self, forKey: .ctoComputerUseSettings) ?? CTOComputerUseSettings()
        ctoWorkerSettings = try container.decodeIfPresent(CTOWorkerSettings.self, forKey: .ctoWorkerSettings) ?? CTOWorkerSettings()
        ctoDetailedReplies = try container.decodeIfPresent(Bool.self, forKey: .ctoDetailedReplies) ?? false
        ctoKanban = try container.decodeIfPresent(CTOKanbanSettings.self, forKey: .ctoKanban) ?? CTOKanbanSettings()
        let decodedThreshold = try container.decodeIfPresent(Int.self, forKey: .autoCompactThresholdTokens)
            ?? CTOContextCompaction.defaultThresholdTokens
        autoCompactThresholdTokens = CTOContextCompaction.normalizedThreshold(decodedThreshold)
    }

    public func modelOverride(for agent: SessionAgent) -> String? {
        guard let raw = modelOverrides[agent.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    public mutating func setModelOverride(_ value: String?, for agent: SessionAgent) {
        if let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            modelOverrides[agent.rawValue] = cleaned
        } else {
            modelOverrides.removeValue(forKey: agent.rawValue)
        }
    }

    public func effortOverride(for agent: SessionAgent) -> String? {
        guard let raw = effortOverrides[agent.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    public mutating func setEffortOverride(_ value: String?, for agent: SessionAgent) {
        if let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            effortOverrides[agent.rawValue] = cleaned
        } else {
            effortOverrides.removeValue(forKey: agent.rawValue)
        }
    }

    public var folderName: String {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Chatable" }
        let name = RemotePath.lastComponent(of: trimmed)
        return name.isEmpty || name == "/" ? trimmed : name
    }

    public var tabTitle: String {
        if let custom = title?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if mode == .cto {
            return ctoProjectsOnly ? "CTO" : "CTO · \(folderName)"
        }
        return "\(agent.title) · \(folderName)"
    }

    public func conversationID(for agent: SessionAgent) -> String? {
        guard let raw = conversationIDs[agent.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    public mutating func setConversationID(_ id: String?, for agent: SessionAgent) {
        if let cleaned = id?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            conversationIDs[agent.rawValue] = cleaned
        } else {
            conversationIDs.removeValue(forKey: agent.rawValue)
        }
    }
}

/// Image attached to a user message in Chatable, persisted locally under App Support.
public struct ChatableImageAttachment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var filename: String
    public var localPath: String
    public var mimeType: String

    public init(
        id: UUID = UUID(),
        filename: String,
        localPath: String,
        mimeType: String = "image/png"
    ) {
        self.id = id
        self.filename = filename
        self.localPath = localPath
        self.mimeType = mimeType
    }

    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "tif", "bmp",
    ]

    public static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "tif", "tiff": return "image/tiff"
        case "bmp": return "image/bmp"
        default: return "image/png"
        }
    }
}

/// Token usage & context window summary reported by an agent turn or session.
public struct ChatableUsageSummary: Codable, Equatable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var costUSD: Double?
    public var contextWindow: Int?
    /// True for providers (such as OpenAI / Codex) whose `input_tokens` already includes `cached_input_tokens`.
    public var cachedIncludedInInput: Bool?

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        costUSD: Double? = nil,
        contextWindow: Int? = nil,
        cachedIncludedInInput: Bool? = nil
    ) {
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cachedInputTokens = max(0, cachedInputTokens)
        self.costUSD = costUSD
        self.contextWindow = contextWindow
        self.cachedIncludedInInput = cachedIncludedInInput
    }

    public var totalContextTokens: Int {
        cachedIncludedInInput == true ? inputTokens : (inputTokens + cachedInputTokens)
    }

    public var totalTokens: Int {
        totalContextTokens + outputTokens
    }

    public var hasData: Bool {
        totalTokens > 0 || (costUSD ?? 0) > 0
    }

    public func merged(with newer: ChatableUsageSummary) -> ChatableUsageSummary {
        let hasNewInput = newer.inputTokens > 0 || newer.cachedInputTokens > 0
        return ChatableUsageSummary(
            inputTokens: hasNewInput ? newer.inputTokens : inputTokens,
            outputTokens: newer.outputTokens > 0 ? newer.outputTokens : outputTokens,
            cachedInputTokens: hasNewInput ? newer.cachedInputTokens : cachedInputTokens,
            costUSD: newer.costUSD ?? costUSD,
            contextWindow: newer.contextWindow ?? contextWindow,
            cachedIncludedInInput: newer.cachedIncludedInInput ?? cachedIncludedInInput
        )
    }

    /// Merges only metadata (`costUSD`, `contextWindow`, and missing `outputTokens`) without replacing
    /// the per-call context token counts (`inputTokens` / `cachedInputTokens`).
    public func mergingMetadata(from metadata: ChatableUsageSummary) -> ChatableUsageSummary {
        ChatableUsageSummary(
            inputTokens: inputTokens,
            outputTokens: outputTokens > 0 ? outputTokens : metadata.outputTokens,
            cachedInputTokens: cachedInputTokens,
            costUSD: metadata.costUSD ?? costUSD,
            contextWindow: metadata.contextWindow ?? contextWindow,
            cachedIncludedInInput: cachedIncludedInInput
        )
    }

    public func effectiveContextWindow(agent: SessionAgent, modelHint: String?) -> Int? {
        if let contextWindow, contextWindow > 0 { return contextWindow }
        let lower = (modelHint ?? "").lowercased()
        if lower.contains("1m") || lower.contains("gemini") { return 1_000_000 }
        if lower.contains("claude") || lower.contains("sonnet") || lower.contains("opus") || lower.contains("haiku") {
            return 200_000
        }
        if lower.contains("gpt-6.1-terra") {
            return 500_000
        }
        if lower.contains("gpt-6") || lower.contains("gpt-5") || lower.contains("codex") || lower.contains("o3") || lower.contains("o4") {
            return 200_000
        }
        switch agent {
        case .agy: return 1_000_000
        case .claude: return 200_000
        case .codex: return 200_000
        case .opencode: return 200_000
        case .pi: return 200_000
        }
    }

    public func compactDisplay(agent: SessionAgent, modelHint: String?) -> String? {
        guard hasData else { return nil }
        var parts: [String] = []
        let contextLoad = totalContextTokens > 0 ? totalContextTokens : totalTokens
        if let window = effectiveContextWindow(agent: agent, modelHint: modelHint), window > 0, contextLoad > 0 {
            let pct = min(100, max(1, Int((Double(contextLoad) / Double(window) * 100.0).rounded())))
            parts.append("\(pct)% ctx")
        }
        if totalTokens > 0 {
            parts.append("\(Self.formatTokenCount(totalTokens)) tok")
        }
        if let costUSD, costUSD >= 0.001 {
            parts.append(String(format: "$%.2f", costUSD))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public func detailedTooltip(agent: SessionAgent, modelHint: String?) -> String {
        var lines: [String] = []
        if inputTokens > 0 { lines.append("Entrée : \(inputTokens) tokens") }
        if cachedInputTokens > 0 { lines.append("Cache : \(cachedInputTokens) tokens") }
        if outputTokens > 0 { lines.append("Sortie : \(outputTokens) tokens") }
        if let window = effectiveContextWindow(agent: agent, modelHint: modelHint), window > 0 {
            lines.append("Fenêtre estimée : \(Self.formatTokenCount(window)) tokens")
        }
        if let costUSD, costUSD > 0 {
            lines.append(String(format: "Coût : $%.4f", costUSD))
        }
        return lines.joined(separator: "\n")
    }

    public static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}

/// Clickable choice presented under an assistant message when the agent asks for a decision or approval.
public struct ChatablePromptOption: Codable, Equatable, Sendable {
    public var label: String
    public var value: String
    public var isRecommended: Bool

    public init(label: String, value: String? = nil, isRecommended: Bool = false) {
        self.label = label
        self.value = value ?? label
        self.isRecommended = isRecommended
    }
}

public struct ChatableQuestionPrompt: Codable, Equatable, Sendable {
    public var question: String?
    public var options: [ChatablePromptOption]

    public init(question: String? = nil, options: [ChatablePromptOption]) {
        self.question = question
        self.options = options
    }
}

/// Extracts interactive choices from structured tool payloads (`ask_question` / `AskUserQuestion`)
/// or from finished assistant Markdown messages ending with clear choices or a confirmation prompt.
public enum ChatableQuestionDetector {
    public static func parseStructuredQuestions(from parameters: [String: Any]?) -> [ChatableQuestionPrompt] {
        guard let questions = parameters?["questions"] as? [[String: Any]] else { return [] }
        var prompts: [ChatableQuestionPrompt] = []
        for entry in questions {
            let questionText = (entry["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var parsedOptions: [ChatablePromptOption] = []
            if let rawStrings = entry["options"] as? [String] {
                for raw in rawStrings {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let recommended = trimmed.lowercased().contains("(recommended)") || trimmed.lowercased().contains("(recommandé)")
                    let cleanLabel = trimmed
                        .replacingOccurrences(of: "(Recommended)", with: "", options: .caseInsensitive)
                        .replacingOccurrences(of: "(Recommandé)", with: "", options: .caseInsensitive)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    parsedOptions.append(ChatablePromptOption(
                        label: cleanLabel.isEmpty ? trimmed : cleanLabel,
                        value: cleanLabel.isEmpty ? trimmed : cleanLabel,
                        isRecommended: recommended
                    ))
                }
            } else if let rawDicts = entry["options"] as? [[String: Any]] {
                for item in rawDicts {
                    guard let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !label.isEmpty else { continue }
                    let value = (item["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let recommended = label.lowercased().contains("recommended") || label.lowercased().contains("recommandé")
                    parsedOptions.append(ChatablePromptOption(label: label, value: value ?? label, isRecommended: recommended))
                }
            }
            if !parsedOptions.isEmpty {
                prompts.append(ChatableQuestionPrompt(question: questionText, options: parsedOptions))
            }
        }
        return prompts
    }

    public static func detectFallbackChoices(in markdown: String) -> [ChatableQuestionPrompt] {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }

        // Only offer quick buttons when the message actually ends with or asks a question / decision.
        let tailText = lines.suffix(8).joined(separator: "\n")
        let lowerTail = tailText.lowercased()
        let asksQuestion = tailText.contains("?")
            || lowerTail.contains("choisis")
            || lowerTail.contains("préfères")
            || lowerTail.contains("dis-moi")
            || lowerTail.contains("which option")
            || lowerTail.contains("would you like")
        guard asksQuestion else { return [] }

        // 1. Detect trailing numbered or lettered option list (2..5 concise options)
        var collected: [(label: String, value: String)] = []
        var scanIndex = lines.count - 1
        // Allow a single trailing closing question line after the options
        if scanIndex >= 2 && lines[scanIndex].hasSuffix("?") && parseChoiceLine(lines[scanIndex]) == nil {
            scanIndex -= 1
        }
        while scanIndex >= 0 && collected.count < 6 {
            guard let choice = parseChoiceLine(lines[scanIndex]) else { break }
            collected.insert(choice, at: 0)
            scanIndex -= 1
        }
        if collected.count >= 2 && collected.count <= 5 {
            let options = collected.map { item -> ChatablePromptOption in
                let isRec = item.label.lowercased().contains("recommand") || item.label.lowercased().contains("recommend")
                return ChatablePromptOption(label: item.label, value: item.value, isRecommended: isRec)
            }
            return [ChatableQuestionPrompt(question: nil, options: options)]
        }

        // 2. Detect explicit confirmation / approval question at the very end
        if let last = lines.last, last.hasSuffix("?") {
            let lowerLast = last.lowercased()
            let approvalPhrases = [
                "tu veux que je", "veux-tu que je", "souhaites-tu", "je continue",
                "je lance", "je procède", "on passe", "on valide", "valides-tu",
                "tu valides", "confirme", "d'accord", "ok pour",
                "should i", "would you like me to", "do you want me to", "shall i", "proceed?",
            ]
            if approvalPhrases.contains(where: { lowerLast.contains($0) }) {
                return [ChatableQuestionPrompt(
                    question: nil,
                    options: [
                        ChatablePromptOption(label: "Oui, vas-y", value: "Oui, vas-y.", isRecommended: true),
                        ChatablePromptOption(label: "Non", value: "Non, annule.", isRecommended: false),
                    ]
                )]
            }
        }

        return []
    }

    private static func parseChoiceLine(_ line: String) -> (label: String, value: String)? {
        // Match: "1. Label", "1) Label", "A) Label", "A. Label", "- **Option A**: ..."
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 4 else { return nil }

        let patterns = [
            #"^([1-6])[\.\)]\s+(.+)$"#,
            #"^([A-E])[\.\)]\s+(.+)$"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
               match.numberOfRanges >= 3 {
                let ns = trimmed as NSString
                let marker = ns.substring(with: match.range(at: 1))
                let rawBody = ns.substring(with: match.range(at: 2))
                let cleaned = stripMarkdownEmphasis(rawBody)
                guard !cleaned.isEmpty, cleaned.count <= 90 else { return nil }
                let shortLabel = cleaned.count > 48 ? String(cleaned.prefix(46)) + "…" : cleaned
                return ("\(marker). \(shortLabel)", cleaned)
            }
        }
        return nil
    }

    private static func stripMarkdownEmphasis(_ text: String) -> String {
        text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Queued user prompt waiting for the active agent turn to finish.
public struct ChatableQueuedPrompt: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var text: String
    public var attachments: [ChatableImageAttachment]

    public init(id: UUID = UUID(), text: String, attachments: [ChatableImageAttachment] = []) {
        self.id = id
        self.text = text
        self.attachments = attachments
    }

    /// Clean single-line human preview shown above the composer while this prompt waits in the queue.
    public var previewText: String {
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !normalized.isEmpty {
            return normalized
        }
        switch attachments.count {
        case 0:
            return ""
        case 1:
            let filename = attachments[0].filename.trimmingCharacters(in: .whitespacesAndNewlines)
            return filename.isEmpty ? "Image jointe" : filename
        default:
            return "\(attachments.count) images jointes"
        }
    }
}

/// One user or assistant message inside a Chatable tab transcript.
public struct ChatableMessage: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Equatable, Sendable {
        case user
        case assistant
        case system
        case workerCard
    }

    public let id: UUID
    public let role: Role
    public var agent: SessionAgent?
    public var text: String
    public var activities: [String]
    public var attachments: [ChatableImageAttachment]
    public var promptChoices: [ChatableQuestionPrompt]
    public var error: String?
    public var workerID: UUID?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        role: Role,
        agent: SessionAgent? = nil,
        text: String,
        activities: [String] = [],
        attachments: [ChatableImageAttachment] = [],
        promptChoices: [ChatableQuestionPrompt] = [],
        error: String? = nil,
        workerID: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.agent = agent
        self.text = text
        self.activities = activities
        self.attachments = attachments
        self.promptChoices = promptChoices
        self.error = error
        self.workerID = workerID
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, agent, text, activities, attachments, promptChoices, error, workerID, createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(Role.self, forKey: .role)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        activities = try container.decodeIfPresent([String].self, forKey: .activities) ?? []
        attachments = try container.decodeIfPresent([ChatableImageAttachment].self, forKey: .attachments) ?? []
        promptChoices = try container.decodeIfPresent([ChatableQuestionPrompt].self, forKey: .promptChoices) ?? []
        error = try container.decodeIfPresent(String.self, forKey: .error)
        workerID = try container.decodeIfPresent(UUID.self, forKey: .workerID)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

/// Tracks an in-flight detached Chatable turn on a remote SSH host so disconnects,
/// sleep/wake, or app restarts seamlessly resume streaming without losing the agent turn.
public struct ChatableRemoteRunRef: Codable, Equatable, Sendable {
    public let runID: String
    public let agent: SessionAgent
    public let messageID: UUID
    public var stdoutOffset: Int64

    public init(runID: String, agent: SessionAgent, messageID: UUID, stdoutOffset: Int64 = 0) {
        self.runID = runID
        self.agent = agent
        self.messageID = messageID
        self.stdoutOffset = max(0, stdoutOffset)
    }
}

public struct ChatableTranscriptDocument: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var threadID: UUID = UUID()
    public var messages: [ChatableMessage] = []
    public var usage: ChatableUsageSummary? = nil
    public var usageByAgent: [String: ChatableUsageSummary]? = nil
    public var activeRemoteRun: ChatableRemoteRunRef? = nil
    public var ctoWorkers: [CTOWorkerRecord]? = nil
    /// One-shot compacted context handoff injected once on the next fresh CTO CLI thread.
    public var pendingCompactionHandoff: CTOContextCompactionHandoff? = nil

    public init(
        version: Int = 1,
        threadID: UUID = UUID(),
        messages: [ChatableMessage] = [],
        usage: ChatableUsageSummary? = nil,
        usageByAgent: [String: ChatableUsageSummary]? = nil,
        activeRemoteRun: ChatableRemoteRunRef? = nil,
        ctoWorkers: [CTOWorkerRecord]? = nil,
        pendingCompactionHandoff: CTOContextCompactionHandoff? = nil
    ) {
        self.version = version
        self.threadID = threadID
        self.messages = messages
        self.usage = usage
        self.usageByAgent = usageByAgent
        self.activeRemoteRun = activeRemoteRun
        self.ctoWorkers = ctoWorkers
        self.pendingCompactionHandoff = pendingCompactionHandoff
    }

    public func usage(for agent: SessionAgent) -> ChatableUsageSummary? {
        if let mapped = usageByAgent?[agent.rawValue] {
            return mapped
        }
        if usageByAgent == nil {
            return usage
        }
        return nil
    }

    public mutating func mergeUsage(_ next: ChatableUsageSummary, for agent: SessionAgent) {
        var map = usageByAgent ?? [:]
        let merged = map[agent.rawValue]?.merged(with: next) ?? next
        map[agent.rawValue] = merged
        usageByAgent = map
        usage = merged
    }

    /// Resets the active context load for `agent` (e.g. after rotating to a fresh CLI thread)
    /// while leaving other agents' stored usage intact.
    public mutating func clearUsage(for agent: SessionAgent) {
        if var map = usageByAgent {
            map.removeValue(forKey: agent.rawValue)
            usageByAgent = map
        } else {
            usageByAgent = [:]
        }
        usage = nil
    }

    private enum CodingKeys: String, CodingKey {
        case version, threadID, messages, usage, usageByAgent, activeRemoteRun, ctoWorkers, pendingCompactionHandoff
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        threadID = try container.decodeIfPresent(UUID.self, forKey: .threadID) ?? UUID()
        messages = try container.decodeIfPresent([ChatableMessage].self, forKey: .messages) ?? []
        usage = try container.decodeIfPresent(ChatableUsageSummary.self, forKey: .usage)
        usageByAgent = try container.decodeIfPresent([String: ChatableUsageSummary].self, forKey: .usageByAgent)
        activeRemoteRun = try container.decodeIfPresent(ChatableRemoteRunRef.self, forKey: .activeRemoteRun)
        ctoWorkers = try container.decodeIfPresent([CTOWorkerRecord].self, forKey: .ctoWorkers)
        pendingCompactionHandoff = try container.decodeIfPresent(CTOContextCompactionHandoff.self, forKey: .pendingCompactionHandoff)
    }
}

/// Archived Chatable conversation scoped to a working directory so users can resume previous threads.
public struct ChatableArchivedConversation: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var directory: String
    public var title: String
    public var agent: SessionAgent
    public var conversationIDs: [String: String]
    public var messages: [ChatableMessage]
    public var usage: ChatableUsageSummary?
    public var updatedAt: Date

    public init(
        id: UUID,
        directory: String,
        title: String,
        agent: SessionAgent,
        conversationIDs: [String: String],
        messages: [ChatableMessage],
        usage: ChatableUsageSummary? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.directory = directory
        self.title = title
        self.agent = agent
        self.conversationIDs = conversationIDs
        self.messages = messages
        self.usage = usage
        self.updatedAt = updatedAt
    }

    /// Clean title for lists: strips any redundant `CTO · ` prefix and prefers the first user line
    /// when the stored title is generic or a short auto-truncated prefix of that line.
    public var displayTitle: String {
        let raw = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = raw.hasPrefix("CTO · ") ? String(raw.dropFirst("CTO · ".count)).trimmingCharacters(in: .whitespacesAndNewlines) : raw
        if let firstLine = firstUserMessageLine {
            if stripped.isEmpty || stripped == "CTO" || Self.isTruncatedPrefix(stripped, of: firstLine) {
                return firstLine
            }
        }
        return stripped.isEmpty ? "Conversation" : stripped
    }

    private var firstUserMessageLine: String? {
        for message in messages where message.role == .user {
            let line = message.text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
            if let line { return line }
            if let attachment = message.attachments.first?.filename.trimmingCharacters(in: .whitespacesAndNewlines),
               !attachment.isEmpty {
                return attachment
            }
        }
        return nil
    }

    private static func isTruncatedPrefix(_ candidate: String, of full: String) -> Bool {
        guard candidate.hasSuffix("…") else { return false }
        let stem = String(candidate.dropLast())
        return !stem.isEmpty && full.hasPrefix(stem)
    }
}

/// Per-directory conversation archive persisted under `<ChatableDir>/History/<hash>.json`.
public struct ChatableConversationArchive: Sendable {
    public let url: URL
    private let maxEntries = 30

    public init(directory: String, connectionID: UUID? = nil, rootDirectory: URL) {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath: String
        if connectionID == nil {
            let expanded = (trimmed as NSString).expandingTildeInPath
            normalizedPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
        } else {
            var cleaned = trimmed
            while cleaned.count > 1 && cleaned.hasSuffix("/") {
                cleaned.removeLast()
            }
            normalizedPath = cleaned
        }
        let key: String
        if let connectionID {
            key = "ssh:\(connectionID.uuidString.lowercased()):\(normalizedPath)"
        } else {
            key = normalizedPath
        }
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        self.url = rootDirectory
            .appendingPathComponent("History", isDirectory: true)
            .appendingPathComponent("\(hex).json")
    }

    public func load() -> [ChatableArchivedConversation] {
        StateFileWriter.shared.flush(url)
        return read()
    }

    private func read() -> [ChatableArchivedConversation] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let list = try? decoder.decode([ChatableArchivedConversation].self, from: data) {
            return list.sorted { $0.updatedAt > $1.updatedAt }
        }
        return []
    }

    public func upsert(_ conversation: ChatableArchivedConversation) {
        StateFileWriter.shared.flush(url)
        insert(conversation)
    }

    /// Same as `upsert`, without making the main thread wait for the disk.
    public func upsertLater(_ conversation: ChatableArchivedConversation) {
        StateFileWriter.shared.schedule(url, entry: conversation.id.uuidString) { insert(conversation) }
    }

    private func insert(_ conversation: ChatableArchivedConversation) {
        guard !conversation.messages.isEmpty else { return }
        var entries = read()
        entries.removeAll { $0.id == conversation.id }
        entries.insert(conversation, at: 0)
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        save(entries)
    }

    public func remove(id: UUID) {
        var entries = load()
        entries.removeAll { $0.id == id }
        save(entries)
    }

    public func clear() {
        StateFileWriter.shared.perform(replacing: url) { try? FileManager.default.removeItem(at: url) }
    }

    private func save(_ entries: [ChatableArchivedConversation]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// JSON payload emitted by `cta` / `cto` via OSC 7503 (for SSH and fallback local terminals).
public struct ChatableCommandPayload: Codable, Equatable, Sendable {
    public let cwd: String?
    public let directory: String?
    public let agent: String?
    public let mode: String?
    public let prompt: String?
    public let split: Bool?

    public var resolvedDirectory: String? {
        for candidate in [cwd, directory] {
            if let cleaned = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }

    public var resolvedAgent: SessionAgent? {
        guard let raw = agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        return SessionAgent(rawValue: raw) ?? SessionAgent(application: raw)
    }

    public var resolvedMode: ChatableMode {
        guard let raw = mode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return .direct
        }
        return ChatableMode(rawValue: raw) ?? .direct
    }

    public var resolvedPrompt: String? {
        guard let cleaned = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty else {
            return nil
        }
        return cleaned
    }

    public static func decode(from rawJSON: String) -> ChatableCommandPayload? {
        guard let data = rawJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ChatableCommandPayload.self, from: data)
    }
}

/// Atomic per-tab transcript persistence under `<appSupport>/<bundleID>/Chatable/<tab-id>.json`.
public struct ChatableTranscriptStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public static func directoryURL(workspaceFileURL: URL) -> URL {
        workspaceFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("Chatable", isDirectory: true)
    }

    public static func url(for tabID: UUID, workspaceFileURL: URL) -> URL {
        directoryURL(workspaceFileURL: workspaceFileURL)
            .appendingPathComponent("\(tabID.uuidString.lowercased()).json")
    }

    public var exists: Bool {
        StateFileWriter.shared.flush(url)
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func load() -> ChatableTranscriptDocument {
        StateFileWriter.shared.flush(url)
        guard let data = try? Data(contentsOf: url) else {
            return ChatableTranscriptDocument()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(ChatableTranscriptDocument.self, from: data) {
            return decoded
        }
        if let fallback = try? JSONDecoder().decode(ChatableTranscriptDocument.self, from: data) {
            return fallback
        }
        return ChatableTranscriptDocument()
    }

    public func save(_ document: ChatableTranscriptDocument) throws {
        try StateFileWriter.shared.perform(replacing: url) { try write(document) }
    }

    /// Same as `save`, without making the main thread wait for the encoding or the disk.
    public func saveLater(_ document: ChatableTranscriptDocument) {
        StateFileWriter.shared.schedule(url) { try write(document) }
    }

    private func write(_ document: ChatableTranscriptDocument) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try data.write(to: url, options: .atomic)
    }

    public var attachmentsDirectoryURL: URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("Attachments", isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    public func saveAttachmentData(_ data: Data, filename: String, fileExtension: String = "png") throws -> ChatableImageAttachment {
        let dir = attachmentsDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID()
        let ext = fileExtension.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let safeExt = ext.isEmpty ? "png" : ext
        let destination = dir.appendingPathComponent("\(id.uuidString.lowercased()).\(safeExt)")
        try data.write(to: destination, options: .atomic)
        let cleanName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatableImageAttachment(
            id: id,
            filename: cleanName.isEmpty ? "image.\(safeExt)" : cleanName,
            localPath: destination.path,
            mimeType: ChatableImageAttachment.mimeType(forExtension: safeExt)
        )
    }

    public func copyAttachmentFile(from sourceURL: URL) throws -> ChatableImageAttachment {
        let data = try Data(contentsOf: sourceURL)
        let ext = sourceURL.pathExtension.isEmpty ? "png" : sourceURL.pathExtension.lowercased()
        return try saveAttachmentData(data, filename: sourceURL.lastPathComponent, fileExtension: ext)
    }

    public var rootDirectoryURL: URL {
        url.deletingLastPathComponent()
    }

    public func conversationArchive(for directory: String, connectionID: UUID? = nil) -> ChatableConversationArchive {
        ChatableConversationArchive(directory: directory, connectionID: connectionID, rootDirectory: rootDirectoryURL)
    }

    public func remove(preservingAttachmentsIn archive: ChatableConversationArchive? = nil) {
        StateFileWriter.shared.perform(replacing: url) { try? FileManager.default.removeItem(at: url) }
        guard FileManager.default.fileExists(atPath: attachmentsDirectoryURL.path) else { return }
        if let archive {
            let referenced = Set(
                archive.load()
                    .flatMap(\.messages)
                    .flatMap(\.attachments)
                    .map(\.localPath)
            )
            let dirPrefix = attachmentsDirectoryURL.path.hasSuffix("/")
                ? attachmentsDirectoryURL.path
                : attachmentsDirectoryURL.path + "/"
            let hasReferencedInside = referenced.contains { $0.hasPrefix(dirPrefix) }
            if hasReferencedInside {
                if let files = try? FileManager.default.contentsOfDirectory(
                    at: attachmentsDirectoryURL,
                    includingPropertiesForKeys: nil
                ) {
                    for file in files where !referenced.contains(file.path) {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
                return
            }
        }
        try? FileManager.default.removeItem(at: attachmentsDirectoryURL)
    }
}
