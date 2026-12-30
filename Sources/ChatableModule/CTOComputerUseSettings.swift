import AgentsCore
import Foundation

/// Agent, model and effort used for fast computer-use (Peekaboo) workers in a local CTO tab.
public struct CTOComputerUseSettings: Codable, Equatable, Sendable {
    public enum Strategy: String, Codable, Equatable, Sendable {
        /// Smart fast default derived from the orchestrator's agent (or first available agent).
        case fastDefault
        /// Reuse the CTO orchestrator's own agent, model and effort.
        case sameAsCTO
        /// Explicit agent chosen by the user, with optional per-agent model and effort overrides.
        case custom
    }

    public var strategy: Strategy
    /// Explicit agent used when `strategy == .custom`.
    public var agent: SessionAgent?
    /// Per-agent explicit model overrides (`nil` = fast default model for that agent).
    public var models: [String: String]
    /// Per-agent explicit effort overrides (`nil` = fast default effort for that model/agent).
    public var efforts: [String: String]

    public init(
        strategy: Strategy = .fastDefault,
        agent: SessionAgent? = nil,
        models: [String: String] = [:],
        efforts: [String: String] = [:]
    ) {
        self.strategy = (strategy == .custom && agent == nil) ? .fastDefault : strategy
        self.agent = agent
        self.models = models
        self.efforts = efforts
    }

    private enum CodingKeys: String, CodingKey {
        case strategy, agent, models, efforts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedAgent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent)
        let decodedStrategy = try container.decodeIfPresent(Strategy.self, forKey: .strategy) ?? .fastDefault
        self.strategy = (decodedStrategy == .custom && decodedAgent == nil) ? .fastDefault : decodedStrategy
        self.agent = decodedAgent
        self.models = try container.decodeIfPresent([String: String].self, forKey: .models) ?? [:]
        self.efforts = try container.decodeIfPresent([String: String].self, forKey: .efforts) ?? [:]
    }

    public func model(for agent: SessionAgent) -> String? {
        CTOWorkerSettings.cleaned(models[agent.rawValue])
    }

    public func effort(for agent: SessionAgent) -> String? {
        CTOWorkerSettings.cleaned(efforts[agent.rawValue])
    }

    public mutating func setModel(_ value: String?, for agent: SessionAgent) {
        if let cleaned = CTOWorkerSettings.cleaned(value) {
            models[agent.rawValue] = cleaned
        } else {
            models.removeValue(forKey: agent.rawValue)
        }
    }

    public mutating func setEffort(_ value: String?, for agent: SessionAgent) {
        if let cleaned = CTOWorkerSettings.cleaned(value) {
            efforts[agent.rawValue] = cleaned
        } else {
            efforts.removeValue(forKey: agent.rawValue)
        }
    }

    /// True when a dedicated fast or custom computer-use model is configured (i.e. not mirroring the orchestrator).
    public var usesDedicatedFastModel: Bool {
        strategy != .sameAsCTO
    }

    /// Resolves the best fast/light model identifier available for `agent` from the current catalog.
    public static func fastModel(
        for agent: SessionAgent,
        snapshot: ChatableAgentConfigSnapshot?
    ) -> String? {
        let preferred = CTOWorkerProfile.preferred(for: agent, .simple).model
        if let snapshot, snapshot.hasModelCatalog {
            if agent == .codex, let terra = snapshot.option("gpt-6.1-terra") {
                return terra.id
            }
            if let preferred, let match = snapshot.option(preferred) {
                return match.id
            }
            let fastHints = ["terra", "flash-lite", "flash_lite", "haiku", "flash", "nano", "mini", "luna", "-low"]
            for hint in fastHints {
                if let match = snapshot.availableModels.first(where: {
                    $0.id.lowercased().contains(hint) || $0.label.lowercased().contains(hint)
                }) {
                    return match.id
                }
            }
            return snapshot.fallbackModel
        }
        // Claude's "haiku" alias is always built-in; other agents wait for their discovered catalog.
        return agent == .claude ? preferred : nil
    }

    /// Display label for the fast default model of `agent` when known.
    public static func fastModelLabel(
        for agent: SessionAgent,
        snapshot: ChatableAgentConfigSnapshot?
    ) -> String? {
        guard let modelID = fastModel(for: agent, snapshot: snapshot) else { return nil }
        return snapshot?.option(modelID)?.label ?? modelID
    }

    /// Compatible fast effort for `model` on `agent`, or `nil` when the model accepts no effort.
    public static func fastEffort(
        for model: String?,
        agent: SessionAgent,
        snapshot: ChatableAgentConfigSnapshot?
    ) -> String? {
        let allowed = CTOWorkerProfile.efforts(of: model, agent: agent, snapshot: snapshot)
        guard !allowed.isEmpty else { return nil }
        return CTOWorkerProfile.compatibleEffort(
            nil,
            model: model,
            complexity: .simple,
            agent: agent,
            snapshot: snapshot
        )
    }

    /// Resolves the actual agent, model and effort used when spawning a `computer_use: true` worker.
    public func resolve(
        orchestrator: SessionAgent,
        orchestratorModel: String? = nil,
        orchestratorEffort: String? = nil,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    ) -> CTOWorkerLaunch {
        switch strategy {
        case .sameAsCTO:
            return resolveSameAsCTO(
                orchestrator: orchestrator,
                orchestratorModel: CTOWorkerSettings.cleaned(orchestratorModel),
                orchestratorEffort: CTOWorkerSettings.cleaned(orchestratorEffort),
                snapshots: snapshots
            )

        case .fastDefault:
            return resolveFastDefault(
                preferredAgent: orchestrator,
                orchestrator: orchestrator,
                snapshots: snapshots
            )

        case .custom:
            let wantedAgent = agent ?? orchestrator
            guard CTOWorkerSettings.isAvailable(wantedAgent, snapshots) else {
                let replacement = CTOWorkerSettings.replacement(for: wantedAgent, preferring: [orchestrator], snapshots)
                guard replacement != wantedAgent else {
                    return fastLaunch(for: wantedAgent, snapshot: snapshots[wantedAgent], notice: nil)
                }
                return fastLaunch(
                    for: replacement,
                    snapshot: snapshots[replacement],
                    notice: "\(wantedAgent.title) n’est pas disponible : \(replacement.title) le remplace."
                )
            }

            let snapshot = snapshots[wantedAgent]
            let requestedModel = model(for: wantedAgent)
            let requestedEffort = effort(for: wantedAgent)
            var notices: [String] = []
            let resolvedModel: String?

            if let requestedModel {
                if let option = snapshot?.option(requestedModel)
                    ?? snapshot?.availableModels.first(where: { $0.label.caseInsensitiveCompare(requestedModel) == .orderedSame }) {
                    resolvedModel = option.id
                } else if Self.isMissing(requestedModel, from: wantedAgent, snapshot: snapshot) {
                    resolvedModel = Self.fastModel(for: wantedAgent, snapshot: snapshot)
                    notices.append("Le modèle \(requestedModel) n’est pas disponible chez \(wantedAgent.title) : modèle rapide appliqué.")
                } else {
                    resolvedModel = requestedModel
                }
            } else {
                resolvedModel = Self.fastModel(for: wantedAgent, snapshot: snapshot)
            }

            let allowed = CTOWorkerProfile.efforts(of: resolvedModel, agent: wantedAgent, snapshot: snapshot)
            let resolvedEffort: String?
            if allowed.isEmpty {
                resolvedEffort = nil
            } else if let requestedEffort {
                if let matched = allowed.first(where: { $0.caseInsensitiveCompare(requestedEffort) == .orderedSame }) {
                    resolvedEffort = matched
                } else if snapshot == nil {
                    resolvedEffort = requestedEffort
                } else {
                    resolvedEffort = Self.fastEffort(for: resolvedModel, agent: wantedAgent, snapshot: snapshot)
                    if allowed.count > 1 {
                        notices.append("L’effort \(requestedEffort) n’est pas accepté\(resolvedModel.map { " par \($0)" } ?? "").")
                    }
                }
            } else {
                resolvedEffort = Self.fastEffort(for: resolvedModel, agent: wantedAgent, snapshot: snapshot)
            }

            return CTOWorkerLaunch(
                agent: wantedAgent,
                model: resolvedModel,
                effort: resolvedEffort,
                notice: notices.isEmpty ? nil : notices.joined(separator: " ")
            )
        }
    }

    private func resolveFastDefault(
        preferredAgent: SessionAgent,
        orchestrator: SessionAgent,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot]
    ) -> CTOWorkerLaunch {
        guard CTOWorkerSettings.isAvailable(preferredAgent, snapshots) else {
            let replacement = CTOWorkerSettings.replacement(for: preferredAgent, preferring: [orchestrator], snapshots)
            let notice = replacement == preferredAgent
                ? nil
                : "\(preferredAgent.title) n’est pas disponible : \(replacement.title) le remplace."
            return fastLaunch(for: replacement, snapshot: snapshots[replacement], notice: notice)
        }
        return fastLaunch(for: preferredAgent, snapshot: snapshots[preferredAgent], notice: nil)
    }

    private func resolveSameAsCTO(
        orchestrator: SessionAgent,
        orchestratorModel: String?,
        orchestratorEffort: String?,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot]
    ) -> CTOWorkerLaunch {
        guard CTOWorkerSettings.isAvailable(orchestrator, snapshots) else {
            let replacement = CTOWorkerSettings.replacement(for: orchestrator, preferring: [orchestrator], snapshots)
            guard replacement != orchestrator else {
                return CTOWorkerLaunch(agent: orchestrator, model: orchestratorModel, effort: orchestratorEffort)
            }
            return CTOWorkerLaunch(
                agent: replacement,
                model: nil,
                effort: nil,
                notice: "\(orchestrator.title) n’est pas disponible : \(replacement.title) le remplace."
            )
        }
        let snapshot = snapshots[orchestrator]
        var notices: [String] = []
        var usableModel = orchestratorModel
        if let orchestratorModel {
            if let option = snapshot?.option(orchestratorModel)
                ?? snapshot?.availableModels.first(where: { $0.label.caseInsensitiveCompare(orchestratorModel) == .orderedSame }) {
                usableModel = option.id
            } else if Self.isMissing(orchestratorModel, from: orchestrator, snapshot: snapshot) {
                usableModel = snapshot?.fallbackModel
                notices.append("Le modèle \(orchestratorModel) n’est pas disponible chez \(orchestrator.title) : modèle par défaut appliqué.")
            }
        }
        let allowed = CTOWorkerProfile.efforts(of: usableModel, agent: orchestrator, snapshot: snapshot)
        var usableEffort: String?
        if let orchestratorEffort {
            if let matched = allowed.first(where: { $0.caseInsensitiveCompare(orchestratorEffort) == .orderedSame }) {
                usableEffort = matched
            } else if snapshot == nil {
                usableEffort = orchestratorEffort
            } else if allowed.count > 1 {
                notices.append("L’effort \(orchestratorEffort) n’est pas accepté\(usableModel.map { " par \($0)" } ?? "").")
            }
        }
        return CTOWorkerLaunch(
            agent: orchestrator,
            model: usableModel,
            effort: usableEffort,
            notice: notices.isEmpty ? nil : notices.joined(separator: " ")
        )
    }

    private func fastLaunch(
        for agent: SessionAgent,
        snapshot: ChatableAgentConfigSnapshot?,
        notice: String?
    ) -> CTOWorkerLaunch {
        let model = Self.fastModel(for: agent, snapshot: snapshot)
        let effort = Self.fastEffort(for: model, agent: agent, snapshot: snapshot)
        return CTOWorkerLaunch(agent: agent, model: model, effort: effort, notice: notice)
    }

    private static func isMissing(
        _ model: String,
        from agent: SessionAgent,
        snapshot: ChatableAgentConfigSnapshot?
    ) -> Bool {
        if agent != .claude, snapshot?.hasModelCatalog == true {
            return true
        }
        if agent == .claude {
            let lower = model.lowercased()
            if lower.hasPrefix("gpt-") || lower.hasPrefix("gemini") {
                return true
            }
        }
        return false
    }

    /// Short description of what will run for tooltips.
    public func resolvedDisplaySummary(
        orchestrator: SessionAgent,
        orchestratorModel: String? = nil,
        orchestratorEffort: String? = nil,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    ) -> String {
        let launch = resolve(
            orchestrator: orchestrator,
            orchestratorModel: orchestratorModel,
            orchestratorEffort: orchestratorEffort,
            snapshots: snapshots
        )
        let snapshot = snapshots[launch.agent]
        let modelLabel = launch.model.map { snapshot?.option($0)?.label ?? $0 }
        let efforts = CTOWorkerProfile.efforts(of: launch.model, agent: launch.agent, snapshot: snapshot)
        let showEffort = efforts.count >= 2 ? launch.effort : nil
        var parts = [launch.agent.title]
        if let modelLabel {
            if let showEffort {
                parts.append("\(modelLabel) (\(ChatableAgentSelectors.displayEffort(showEffort)))")
            } else {
                parts.append(modelLabel)
            }
        } else if let showEffort {
            parts.append(ChatableAgentSelectors.displayEffort(showEffort))
        }
        return parts.joined(separator: " · ")
    }
}
