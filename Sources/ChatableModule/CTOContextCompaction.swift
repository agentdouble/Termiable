import AgentsCore
import AppUI
import Foundation

// MARK: - CTO Context Compaction Models

/// A single user/assistant conversational exchange preserved verbatim (bounded) across context rotation.
public struct CTOCompactionExchange: Codable, Equatable, Sendable {
    public var user: String?
    public var assistant: String?

    public init(user: String? = nil, assistant: String? = nil) {
        self.user = user
        self.assistant = assistant
    }
}

/// One-shot handoff payload generated during CTO context compaction and injected once into the first
/// prompt of the new CLI thread, then consumed so subsequent turns remain lightweight.
public struct CTOContextCompactionHandoff: Codable, Equatable, Sendable {
    public var summary: String
    public var recentExchanges: [CTOCompactionExchange]
    public var previousContextTokens: Int
    public var createdAt: Date

    public init(
        summary: String,
        recentExchanges: [CTOCompactionExchange] = [],
        previousContextTokens: Int = 0,
        createdAt: Date = Date()
    ) {
        self.summary = summary
        self.recentExchanges = recentExchanges
        self.previousContextTokens = max(0, previousContextTokens)
        self.createdAt = createdAt
    }
}

// MARK: - CTO Auto-Compaction Policy, Summary Builder & Helpers

public enum CTOContextCompaction {
    /// Default auto-compaction threshold (200k tokens). `0` disables automatic compaction.
    public static let defaultThresholdTokens = 200_000
    /// Safety factor applied to the active model's context window so rotation triggers before saturation.
    public static let contextWindowSafetyRatio: Double = 0.85
    /// Settings presets exposed in the Orchestrator settings section (`0` = Disabled).
    public static let presetThresholds: [Int] = [0, 100_000, 150_000, 200_000, 300_000, 500_000]
    /// Number of intact recent user/assistant exchanges carried into the fresh thread.
    public static let maxRecentExchanges = 4
    /// Maximum characters retained per message in the preserved recent exchanges.
    public static let maxExchangeMessageChars = 1_500
    /// Maximum characters retained for the structured session summary.
    public static let maxSummaryChars = 4_000
    /// Default timeout for the silent internal summarization turn before deterministic fallback.
    public static let defaultSummaryTimeout: TimeInterval = 45
    /// Prefix used for the discreet chat separator inserted after each rotation.
    public static let separatorPrefix = "Contexte compacté · nouveau thread"

    public struct Evaluation: Equatable, Sendable {
        public let shouldCompact: Bool
        public let contextTokens: Int
        public let effectiveThreshold: Int?
        public let contextWindow: Int?

        public init(
            shouldCompact: Bool,
            contextTokens: Int,
            effectiveThreshold: Int?,
            contextWindow: Int?
        ) {
            self.shouldCompact = shouldCompact
            self.contextTokens = contextTokens
            self.effectiveThreshold = effectiveThreshold
            self.contextWindow = contextWindow
        }
    }

    public static func normalizedThreshold(_ value: Int) -> Int {
        max(0, value)
    }

    public static func thresholdLabel(_ tokens: Int) -> String {
        guard tokens > 0 else { return "Désactivé" }
        if tokens >= 1_000_000 && tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000) M"
        }
        if tokens >= 1_000 && tokens % 1_000 == 0 {
            return "\(tokens / 1_000) k"
        }
        return ChatableUsageSummary.formatTokenCount(tokens)
    }

    /// Computes the effective auto-compaction trigger threshold in tokens.
    /// Returns `nil` when auto-compaction is disabled (`configuredThreshold <= 0`).
    /// When the active model's context window is known, clamps to `min(threshold, Int(Double(contextWindow) * 0.85))`
    /// so models with a 200k window (e.g. Claude) trigger cleanly at 170k before saturating.
    public static func effectiveThresholdTokens(
        configuredThreshold: Int,
        contextWindow: Int?
    ) -> Int? {
        guard configuredThreshold > 0 else { return nil }
        if let contextWindow, contextWindow > 0 {
            let clampedWindow = max(1, Int(Double(contextWindow) * contextWindowSafetyRatio))
            return min(configuredThreshold, clampedWindow)
        }
        return configuredThreshold
    }

    public static func contextLoadTokens(from usage: ChatableUsageSummary?) -> Int {
        guard let usage else { return 0 }
        return usage.totalContextTokens > 0 ? usage.totalContextTokens : usage.totalTokens
    }

    public static func evaluate(
        usage: ChatableUsageSummary?,
        agent: SessionAgent,
        modelHint: String?,
        configuredThreshold: Int
    ) -> Evaluation {
        let contextWindow = usage?.effectiveContextWindow(agent: agent, modelHint: modelHint)
            ?? ChatableUsageSummary().effectiveContextWindow(agent: agent, modelHint: modelHint)
        let effective = effectiveThresholdTokens(
            configuredThreshold: configuredThreshold,
            contextWindow: contextWindow
        )
        let load = contextLoadTokens(from: usage)
        guard let effective else {
            return Evaluation(
                shouldCompact: false,
                contextTokens: load,
                effectiveThreshold: nil,
                contextWindow: contextWindow
            )
        }
        return Evaluation(
            shouldCompact: load >= effective,
            contextTokens: load,
            effectiveThreshold: effective,
            contextWindow: contextWindow
        )
    }

    /// Parses a manual `/compact` command (optionally followed by a focus topic).
    /// Returns `nil` when `rawText` is not a `/compact` command; `.some(nil)` for bare `/compact`;
    /// `.some(focus)` for `/compact <focus>`.
    public static func parseManualCommand(_ rawText: String) -> String?? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("/compact") else { return nil }
        let suffix = trimmed.dropFirst("/compact".count)
        if suffix.isEmpty {
            return .some(nil)
        }
        guard let first = suffix.first, first.isWhitespace else { return nil }
        let focus = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(focus.isEmpty ? nil : focus)
    }

    public static func summarizationPrompt(focus: String? = nil) -> String {
        let cleanedFocus = focus?.trimmingCharacters(in: .whitespacesAndNewlines)
        let focusLine: String
        if let cleanedFocus, !cleanedFocus.isEmpty {
            focusLine = "\n- **Accent particulier demandé** : \(cleanedFocus)"
        } else {
            focusLine = ""
        }
        return """
        [Compaction interne — Ne rien modifier, n’exécute aucun outil, ne lance aucun worker]
        Produis uniquement un résumé structuré et concis en français de notre session en cours pour permettre une reprise transparente sur un nouveau thread CLI neuf :
        - **Objectif** : ce que l’utilisateur cherche à accomplir
        - **Décisions validées** : choix techniques ou produit déjà arrêtés
        - **Préférences utilisateur** : contraintes, règles ou style exprimés pendant la session
        - **Travaux et workers en cours** : état des chantiers et workers pertinents
        - **Prochaines étapes** : actions immédiates ou vérifications restantes\(focusLine)

        Reste bref et factuel (350 mots maximum), sans salutation ni commentaire méta.
        """
    }

    /// Extracts the last `limit` intact user/assistant exchanges from the transcript, truncating
    /// individually overlong messages so the new thread starts light.
    public static func extractRecentExchanges(
        from messages: [ChatableMessage],
        limit: Int = maxRecentExchanges,
        maxCharsPerMessage: Int = maxExchangeMessageChars
    ) -> [CTOCompactionExchange] {
        guard limit > 0 else { return [] }
        var exchanges: [CTOCompactionExchange] = []

        for message in messages {
            switch message.role {
            case .user:
                let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, parseManualCommand(cleaned) == nil else { continue }
                let bounded = truncated(cleaned, limit: maxCharsPerMessage)
                exchanges.append(CTOCompactionExchange(user: bounded, assistant: nil))

            case .assistant:
                let stripped = KanbanMarkdownRenderer.strippingInternalGoalComments(from: message.text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !stripped.isEmpty else { continue }
                let bounded = truncated(stripped, limit: maxCharsPerMessage)
                if let last = exchanges.last, last.assistant == nil {
                    exchanges[exchanges.count - 1].assistant = bounded
                } else {
                    exchanges.append(CTOCompactionExchange(user: nil, assistant: bounded))
                }

            case .system, .workerCard:
                continue
            }
        }

        if exchanges.count <= limit {
            return exchanges
        }
        return Array(exchanges.suffix(limit))
    }

    /// Deterministic fallback summary built directly from the local transcript and worker list
    /// whenever the silent agent summarization turn is unavailable, fails, or times out.
    public static func deterministicSummary(
        messages: [ChatableMessage],
        workers: [CTOWorkerRecord],
        focus: String? = nil
    ) -> String {
        let userMessages = messages.compactMap { message -> String? in
            guard message.role == .user else { return nil }
            let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, parseManualCommand(cleaned) == nil else { return nil }
            return cleaned
        }
        let assistantMessages = messages.compactMap { message -> String? in
            guard message.role == .assistant else { return nil }
            let cleaned = KanbanMarkdownRenderer.strippingInternalGoalComments(from: message.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }

        var lines: [String] = []
        if let cleanedFocus = focus?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanedFocus.isEmpty {
            lines.append("- **Accent demandé** : \(truncated(cleanedFocus, limit: 240))")
        }

        if let firstUser = userMessages.first {
            lines.append("- **Objectif initial** : \(truncated(singleLine(firstUser), limit: 320))")
        }
        if userMessages.count > 1 {
            let recentGoals = userMessages.dropFirst().suffix(3).map { truncated(singleLine($0), limit: 220) }
            lines.append("- **Demandes récentes** : \(recentGoals.joined(separator: " ; "))")
        }
        if let lastAssistant = assistantMessages.last {
            lines.append("- **Dernier point de synthèse** : \(truncated(singleLine(lastAssistant), limit: 420))")
        }

        let active = workers.filter(.active)
        let attention = workers.filter(.attention)
        let recentClosed = Array(workers.filter(.closed).sorted { $0.updatedAt > $1.updatedAt }.prefix(5))
        if !active.isEmpty {
            let names = active.map { "\($0.name) (`\($0.relativePath)`)" }.joined(separator: ", ")
            lines.append("- **Workers actifs** : \(names)")
        }
        if !attention.isEmpty {
            let names = attention.map { w -> String in
                let err = w.lastError.map { " — \(truncated(singleLine($0), limit: 80))" } ?? ""
                return "\(w.name)\(err)"
            }.joined(separator: ", ")
            lines.append("- **Workers en attention/erreur** : \(names)")
        }
        if !recentClosed.isEmpty {
            let names = recentClosed.map(\.name).joined(separator: ", ")
            lines.append("- **Derniers workers clôturés** : \(names)")
        }

        if lines.isEmpty {
            return "- Session CTO compactée pour reprendre sur un nouveau thread."
        }
        return truncated(lines.joined(separator: "\n"), limit: maxSummaryChars)
    }

    public static func makeHandoff(
        summary rawSummary: String?,
        messages: [ChatableMessage],
        workers: [CTOWorkerRecord],
        focus: String? = nil,
        previousContextTokens: Int,
        createdAt: Date = Date()
    ) -> CTOContextCompactionHandoff {
        let cleanedSummary = rawSummary.map {
            KanbanMarkdownRenderer.strippingInternalGoalComments(from: $0)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let finalSummary: String
        if let cleanedSummary, !cleanedSummary.isEmpty {
            finalSummary = truncated(cleanedSummary, limit: maxSummaryChars)
        } else {
            finalSummary = deterministicSummary(messages: messages, workers: workers, focus: focus)
        }
        let recent = extractRecentExchanges(from: messages)
        return CTOContextCompactionHandoff(
            summary: finalSummary,
            recentExchanges: recent,
            previousContextTokens: max(0, previousContextTokens),
            createdAt: createdAt
        )
    }

    public static func formatHandoffSection(_ handoff: CTOContextCompactionHandoff) -> String {
        var sections: [String] = [
            """
            [Reprise de contexte CTO — Session précédente compactée]
            Ce thread CLI est neuf ; la conversation visuelle avec l’utilisateur continue de manière transparente sans interruption. Ne mentionne pas cette compaction sauf si l’utilisateur t’interroge dessus.
            """,
            "### Résumé de la session\n\(handoff.summary)",
        ]
        if !handoff.recentExchanges.isEmpty {
            let formatted = handoff.recentExchanges.enumerated().map { idx, exchange -> String in
                var parts: [String] = []
                if let user = exchange.user, !user.isEmpty {
                    parts.append("Utilisateur : \(user)")
                }
                if let assistant = exchange.assistant, !assistant.isEmpty {
                    parts.append("Assistant : \(assistant)")
                }
                return "#### Échange \(idx + 1)\n" + parts.joined(separator: "\n")
            }.joined(separator: "\n\n")
            sections.append("### Derniers échanges récents\n\(formatted)")
        }
        return sections.joined(separator: "\n\n")
    }

    public static func separatorText(previousContextTokens: Int) -> String {
        guard previousContextTokens > 0 else { return separatorPrefix }
        return "\(separatorPrefix) (\(ChatableUsageSummary.formatTokenCount(previousContextTokens)) tok)"
    }

    public static func isCompactionSeparator(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(separatorPrefix)
    }

    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func truncated(_ text: String, limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit)) + "… [tronqué]"
    }
}

// MARK: - Codex Local Rollout Context Usage Reader

/// Reads exact single-call context token usage (`last_token_usage` + `model_context_window`) from
/// Codex's local session rollout JSONL, since `codex exec --json`'s `turn.completed.usage` reports
/// cumulative tokens summed across all turns of a thread.
public enum CodexSessionUsageReader {
    public static func latestContextUsage(
        threadID: String,
        codexHome: URL? = nil
    ) -> ChatableUsageSummary? {
        guard let id = UUID(uuidString: threadID.trimmingCharacters(in: .whitespacesAndNewlines))?
            .uuidString.lowercased() else {
            return nil
        }
        let home: URL
        if let codexHome {
            home = codexHome
        } else if let envHome = ProcessInfo.processInfo.environment["CODEX_HOME"], envHome.hasPrefix("/") {
            home = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        }
        let sessionsRoot = home.appendingPathComponent("sessions", isDirectory: true)
        guard let fileURL = findRolloutFile(for: id, under: sessionsRoot),
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        for length in [UInt64(256 * 1024), UInt64(1 << 20)] {
            guard (try? handle.seek(toOffset: size > length ? size - length : 0)) != nil,
                  let data = try? handle.readToEnd() else {
                return nil
            }
            if let usage = parseRolloutData(data) {
                return usage
            }
            if size <= length { break }
        }
        return nil
    }

    public static func parseRolloutData(_ data: Data) -> ChatableUsageSummary? {
        let tokenCountMarker = Data(#""token_count""#.utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard line.range(of: tokenCountMarker) != nil,
                  let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  (json["type"] as? String) == "event_msg",
                  let payload = json["payload"] as? [String: Any],
                  (payload["type"] as? String) == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let lastUsage = info["last_token_usage"] as? [String: Any] else {
                continue
            }
            let input = intValue(lastUsage["input_tokens"]) ?? 0
            let cached = intValue(lastUsage["cached_input_tokens"]) ?? 0
            let output = (intValue(lastUsage["output_tokens"]) ?? 0)
                + (intValue(lastUsage["reasoning_output_tokens"]) ?? 0)
            let window = intValue(info["model_context_window"])
            let summary = ChatableUsageSummary(
                inputTokens: input,
                outputTokens: output,
                cachedInputTokens: cached,
                costUSD: nil,
                contextWindow: (window ?? 0) > 0 ? window : nil,
                cachedIncludedInInput: true
            )
            if summary.hasData {
                return summary
            }
        }
        return nil
    }

    private static func findRolloutFile(for lowerUUID: String, under sessionsRoot: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsRoot.path) else { return nil }
        let suffix = "-\(lowerUUID).jsonl"
        let exact = "\(lowerUUID).jsonl"

        // Walk year/month/day folders newest-first so active sessions are found on the first directory.
        func search(_ dir: URL, depth: Int) -> URL? {
            guard depth <= 4,
                  let entries = try? fm.contentsOfDirectory(
                      at: dir,
                      includingPropertiesForKeys: [.isDirectoryKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                return nil
            }
            let sorted = entries.sorted { $0.lastPathComponent > $1.lastPathComponent }
            for entry in sorted {
                let name = entry.lastPathComponent.lowercased()
                if name.hasSuffix(suffix) || name == exact {
                    return entry
                }
            }
            for entry in sorted {
                if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                   let found = search(entry, depth: depth + 1) {
                    return found
                }
            }
            return nil
        }

        return search(sessionsRoot, depth: 0)
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let v = raw as? NSNumber { return v.intValue }
        return nil
    }
}
