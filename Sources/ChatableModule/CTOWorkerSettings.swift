import AgentsCore
import Foundation

/// Agent, model and effort a CTO tab gives to the workers it launches.
public struct CTOWorkerSettings: Codable, Equatable, Sendable {
    /// `nil` lets CTO pick the agent for each task.
    public var agent: SessionAgent?
    /// CTO matches model and effort to the complexity of each task.
    public var isDynamic: Bool
    /// Per-agent fixed models, used when `isDynamic` is off (missing = agent's own default).
    public var models: [String: String]
    /// Per-agent fixed efforts, used when `isDynamic` is off (missing = agent's own default).
    public var efforts: [String: String]

    /// Changed levels of the dynamic grid, by agent then complexity (missing = `CTOWorkerProfile.preferred`).
    public var profiles: [String: [String: CTOWorkerProfileChoice]]

    public init(
        agent: SessionAgent? = nil,
        isDynamic: Bool = false,
        models: [String: String] = [:],
        efforts: [String: String] = [:],
        profiles: [String: [String: CTOWorkerProfileChoice]] = [:]
    ) {
        self.agent = agent
        self.isDynamic = isDynamic
        self.models = models
        self.efforts = efforts
        self.profiles = profiles
    }

    private enum CodingKeys: String, CodingKey {
        case agent, isDynamic, models, efforts, profiles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent)
        isDynamic = try container.decodeIfPresent(Bool.self, forKey: .isDynamic) ?? false
        models = try container.decodeIfPresent([String: String].self, forKey: .models) ?? [:]
        efforts = try container.decodeIfPresent([String: String].self, forKey: .efforts) ?? [:]
        profiles = try container.decodeIfPresent([String: [String: CTOWorkerProfileChoice]].self, forKey: .profiles) ?? [:]
    }

    public func model(for agent: SessionAgent) -> String? { Self.cleaned(models[agent.rawValue]) }
    public func effort(for agent: SessionAgent) -> String? { Self.cleaned(efforts[agent.rawValue]) }

    public mutating func setModel(_ value: String?, for agent: SessionAgent) {
        models[agent.rawValue] = Self.cleaned(value)
    }

    public mutating func setEffort(_ value: String?, for agent: SessionAgent) {
        efforts[agent.rawValue] = Self.cleaned(value)
    }

    /// Settles what a worker runs with, from these settings and what the orchestrator asked for.
    ///
    /// - Dynamic: the orchestrator's choices apply; anything missing or unusable falls back to the agent's default.
    /// - Fixed with a chosen agent: the settings always win.
    /// - Fixed without a chosen agent: the orchestrator's choices apply, as before these settings existed.
    public func resolve(
        requestedAgent: SessionAgent?,
        requestedModel: String?,
        requestedEffort: String?,
        orchestrator: SessionAgent,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    ) -> CTOWorkerLaunch {
        let model = Self.cleaned(requestedModel)
        let effort = Self.cleaned(requestedEffort)
        if isDynamic {
            let agent = requestedAgent ?? self.agent ?? orchestrator
            let usable = model.flatMap { belongsToAnotherAgent($0, than: agent, snapshots: snapshots) ? nil : $0 }
            let allowed = CTOWorkerProfile.efforts(of: usable, agent: agent, snapshot: snapshots[agent])
            return CTOWorkerLaunch(
                agent: agent,
                model: usable,
                effort: effort.flatMap { requested in allowed.first { $0.caseInsensitiveCompare(requested) == .orderedSame } }
            )
        }
        if let agent {
            return CTOWorkerLaunch(agent: agent, model: self.model(for: agent), effort: self.effort(for: agent))
        }
        return CTOWorkerLaunch(agent: requestedAgent ?? orchestrator, model: model, effort: effort)
    }

    private static func cleaned(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

public struct CTOWorkerLaunch: Equatable, Sendable {
    public let agent: SessionAgent
    public let model: String?
    public let effort: String?
}

public enum CTOTaskComplexity: String, CaseIterable, Sendable {
    case simple, standard, complex

    public var title: String {
        switch self {
        case .simple: return "Simple"
        case .standard: return "Standard"
        case .complex: return "Complexe"
        }
    }

    /// Tells the orchestrator which tasks belong to this level.
    var guidance: String {
        switch self {
        case .simple: return "recherche, lecture, renommage, petite correction localisée"
        case .standard: return "fonctionnalité ou correction courante, tests, quelques fichiers"
        case .complex: return "architecture, refonte, bug difficile, concurrence, sécurité, nombreux fichiers"
        }
    }
}

/// Model and effort chosen by the user for one complexity level.
public struct CTOWorkerProfileChoice: Codable, Equatable, Sendable {
    public var model: String
    /// `nil` when the model accepts no effort.
    public var effort: String?

    public init(model: String, effort: String?) {
        self.model = model
        self.effort = effort
    }
}

/// Model and effort recommended for one complexity level.
public struct CTOWorkerProfile: Equatable, Sendable {
    public let complexity: CTOTaskComplexity
    /// `nil` = the agent's own default model.
    public let model: String?
    /// `nil` = the model accepts no effort.
    public let effort: String?
    /// The expected model the agent no longer offers, replaced here by `model`.
    public var unavailableModel: String?

    /// Default profiles, before checking what the machine offers.
    public static func preferred(for agent: SessionAgent) -> [CTOWorkerProfile] {
        switch agent {
        case .claude:
            return [
                .init(complexity: .simple, model: "haiku", effort: "low"),
                .init(complexity: .standard, model: "sonnet", effort: "medium"),
                .init(complexity: .complex, model: "opus", effort: "high"),
            ]
        case .agy:
            return [
                .init(complexity: .simple, model: "gemini-4-neon-low", effort: "low"),
                .init(complexity: .standard, model: "gemini-4-neon-medium", effort: "medium"),
                .init(complexity: .complex, model: "gemini-4-neon-high", effort: "high"),
            ]
        case .codex:
            return [
                .init(complexity: .simple, model: "gpt-6-luna", effort: "low"),
                .init(complexity: .standard, model: "gpt-6.2-sol", effort: "medium"),
                .init(complexity: .complex, model: "gpt-6.3-astra", effort: "high"),
            ]
        }
    }

    static func preferred(for agent: SessionAgent, _ complexity: CTOTaskComplexity) -> CTOWorkerProfile {
        preferred(for: agent).first { $0.complexity == complexity }!
    }

    /// Efforts that can go with `model`; a model the agent does not list is only bound by the agent's own efforts.
    static func efforts(of model: String?, agent: SessionAgent, snapshot: ChatableAgentConfigSnapshot?) -> [String] {
        model.flatMap { snapshot?.option($0)?.efforts }
            ?? snapshot?.availableEfforts
            ?? ChatableAgentConfigResolver.defaultEfforts(for: agent)
    }

    /// Keeps `effort` when `model` accepts it, otherwise the level's default one, otherwise the strongest offered.
    static func compatibleEffort(
        _ effort: String?, model: String?, complexity: CTOTaskComplexity,
        agent: SessionAgent, snapshot: ChatableAgentConfigSnapshot?
    ) -> String? {
        let allowed = efforts(of: model, agent: agent, snapshot: snapshot)
        let candidates = [effort, preferred(for: agent, complexity).effort].compactMap { $0 }
        return candidates.lazy
            .compactMap { wanted in allowed.first { $0.caseInsensitiveCompare(wanted) == .orderedSame } }
            .first ?? allowed.last
    }
}

extension ChatableAgentConfigSnapshot {
    func option(_ model: String) -> ChatableModelOption? {
        availableModels.first { $0.id.caseInsensitiveCompare(model) == .orderedSame }
    }
}

// MARK: - Dynamic grid

extension CTOWorkerSettings {
    /// The grid really in use: the user's choices, else the defaults, limited to what the agent offers.
    public func profiles(for agent: SessionAgent, snapshot: ChatableAgentConfigSnapshot?) -> [CTOWorkerProfile] {
        CTOWorkerProfile.preferred(for: agent).map { standard in
            let level = standard.complexity
            func profile(model: String?, effort: String?, unavailable: String? = nil) -> CTOWorkerProfile {
                .init(
                    complexity: level, model: model,
                    effort: CTOWorkerProfile.compatibleEffort(effort, model: model, complexity: level, agent: agent, snapshot: snapshot),
                    unavailableModel: unavailable
                )
            }
            let knowsModels = snapshot?.hasModelCatalog == true
            let choice = profiles[agent.rawValue]?[level.rawValue]
            if let choice {
                if let option = snapshot?.option(choice.model) { return profile(model: option.id, effort: choice.effort) }
                // Until the list is known, the model picked from it earlier is trusted.
                if !knowsModels {
                    return .init(complexity: level, model: choice.model, effort: choice.effort)
                }
            }
            let fallback = standard.model.flatMap { snapshot?.option($0)?.id }
            let missing = choice?.model ?? (fallback == nil ? standard.model : nil)
            return profile(model: fallback, effort: standard.effort, unavailable: knowsModels ? missing : nil)
        }
    }

    /// Records a level; choosing its default values again leaves nothing recorded.
    public mutating func setProfile(
        model: String, effort: String?, for complexity: CTOTaskComplexity,
        agent: SessionAgent, snapshot: ChatableAgentConfigSnapshot?
    ) {
        let effort = CTOWorkerProfile.compatibleEffort(effort, model: model, complexity: complexity, agent: agent, snapshot: snapshot)
        let standard = CTOWorkerProfile.preferred(for: agent, complexity)
        var levels = profiles[agent.rawValue] ?? [:]
        levels[complexity.rawValue] = standard.model == model && standard.effort == effort ? nil : .init(model: model, effort: effort)
        profiles[agent.rawValue] = levels.isEmpty ? nil : levels
    }

    public func hasCustomProfiles(for agent: SessionAgent) -> Bool { profiles[agent.rawValue]?.isEmpty == false }

    public mutating func resetProfiles(for agent: SessionAgent) { profiles[agent.rawValue] = nil }

    private func belongsToAnotherAgent(
        _ model: String, than agent: SessionAgent, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]
    ) -> Bool {
        func knows(_ candidate: SessionAgent) -> Bool {
            let grid = CTOWorkerProfile.preferred(for: candidate).compactMap(\.model)
                + (profiles[candidate.rawValue]?.values.map(\.model) ?? [])
            return snapshots[candidate]?.option(model) != nil
                || grid.contains { $0.caseInsensitiveCompare(model) == .orderedSame }
        }
        return !knows(agent) && SessionAgent.allCases.contains { $0 != agent && knows($0) }
    }
}

extension CTOPromptBuilder {
    /// Explains the worker settings to the orchestrator; `nil` when CTO is left free to choose.
    public static func workerSettingsDirective(
        _ settings: CTOWorkerSettings,
        orchestrator: SessionAgent,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot]
    ) -> String? {
        if settings.isDynamic {
            let agentLine = settings.agent.map {
                "Agent worker sélectionné : `\($0.rawValue)`. Il s’applique par défaut ; ne passe `agent` que si l’utilisateur en demande explicitement un autre."
            } ?? "Agent worker : à ton choix pour chaque tâche (`\(orchestrator.rawValue)` si tu ne passes pas `agent`)."
            let agents = settings.agent.map { [$0] } ?? CTOWorkerSettings.selectableAgents
            let grids = agents.map { agent in
                let lines = settings.profiles(for: agent, snapshot: snapshots[agent]).map { profile in
                    let model = profile.model.map { "`\"model\":\"\($0)\"`" } ?? "modèle par défaut (ne passe pas `model`)"
                    let effort = profile.effort.map { "`\"effort\":\"\($0)\"`" } ?? "sans `effort`"
                    return "- \(profile.complexity.title) (\(profile.complexity.guidance)) : \(model), \(effort)"
                }
                return "Grille `\(agent.rawValue)` :\n" + lines.joined(separator: "\n")
            }
            return """
            [Workers — mode dynamique actif]
            \(agentLine)
            À chaque lancement de worker (`cto_worker_spawn` / `spawn`), évalue la complexité de la tâche et passe le `model` et l’`effort` correspondants. En cas de doute, prends le niveau Standard.
            \(grids.joined(separator: "\n"))
            """
        }
        guard let agent = settings.agent else { return nil }
        return """
        [Workers — réglage fixe]
        Agent : `\(agent.rawValue)` · modèle : \(settings.model(for: agent).map { "`\($0)`" } ?? "défaut de l’agent") · effort : \(settings.effort(for: agent).map { "`\($0)`" } ?? "défaut de l’agent").
        Termiable applique ce réglage à chaque worker : ne passe ni `agent`, ni `model`, ni `effort`. Si l’utilisateur veut autre chose, indique-lui les réglages de l’onglet CTO (section « Agents workers »).
        """
    }
}

extension CTOWorkerSettings {
    /// Same agents and order as the orchestrator's selector.
    public static let selectableAgents: [SessionAgent] = [.agy, .claude, .codex]
}
