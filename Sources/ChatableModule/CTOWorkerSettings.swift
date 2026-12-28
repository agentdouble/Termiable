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

    public init(
        agent: SessionAgent? = nil,
        isDynamic: Bool = false,
        models: [String: String] = [:],
        efforts: [String: String] = [:]
    ) {
        self.agent = agent
        self.isDynamic = isDynamic
        self.models = models
        self.efforts = efforts
    }

    private enum CodingKeys: String, CodingKey {
        case agent, isDynamic, models, efforts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent)
        isDynamic = try container.decodeIfPresent(Bool.self, forKey: .isDynamic) ?? false
        models = try container.decodeIfPresent([String: String].self, forKey: .models) ?? [:]
        efforts = try container.decodeIfPresent([String: String].self, forKey: .efforts) ?? [:]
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
        orchestrator: SessionAgent
    ) -> CTOWorkerLaunch {
        let model = Self.cleaned(requestedModel)
        let effort = Self.cleaned(requestedEffort)
        if isDynamic {
            let agent = requestedAgent ?? self.agent ?? orchestrator
            return CTOWorkerLaunch(
                agent: agent,
                model: model.flatMap { CTOWorkerProfile.belongsToAnotherAgent($0, than: agent) ? nil : $0 },
                effort: effort.flatMap { requested in
                    ChatableAgentConfigResolver.defaultEfforts(for: agent)
                        .first { $0.caseInsensitiveCompare(requested) == .orderedSame }
                }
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

/// Model and effort recommended for one complexity level.
public struct CTOWorkerProfile: Equatable, Sendable {
    public let complexity: CTOTaskComplexity
    /// `nil` = the agent's own default model.
    public let model: String?
    public let effort: String

    /// Preferred profiles, before checking what the machine offers.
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

    /// Profiles limited to the models the agent really offers; a missing one leaves the agent's default model.
    public static func available(for agent: SessionAgent, models: [ChatableModelOption]) -> [CTOWorkerProfile] {
        preferred(for: agent).map { profile in
            let match = models.first { $0.id.caseInsensitiveCompare(profile.model ?? "") == .orderedSame }
            return .init(complexity: profile.complexity, model: match?.id, effort: profile.effort)
        }
    }

    static func belongsToAnotherAgent(_ model: String, than agent: SessionAgent) -> Bool {
        func offers(_ candidate: SessionAgent) -> Bool {
            preferred(for: candidate).contains { $0.model?.caseInsensitiveCompare(model) == .orderedSame }
        }
        return !offers(agent) && SessionAgent.allCases.contains { $0 != agent && offers($0) }
    }
}

extension CTOPromptBuilder {
    /// Explains the worker settings to the orchestrator; `nil` when CTO is left free to choose.
    public static func workerSettingsDirective(
        _ settings: CTOWorkerSettings,
        orchestrator: SessionAgent,
        models: [SessionAgent: [ChatableModelOption]]
    ) -> String? {
        if settings.isDynamic {
            let agentLine = settings.agent.map {
                "Agent worker sélectionné : `\($0.rawValue)`. Il s’applique par défaut ; ne passe `agent` que si l’utilisateur en demande explicitement un autre."
            } ?? "Agent worker : à ton choix pour chaque tâche (`\(orchestrator.rawValue)` si tu ne passes pas `agent`)."
            let agents = settings.agent.map { [$0] } ?? CTOWorkerSettings.selectableAgents
            let grids = agents.map { agent in
                let lines = CTOWorkerProfile.available(for: agent, models: models[agent] ?? []).map { profile in
                    let model = profile.model.map { "`\"model\":\"\($0)\"`" } ?? "modèle par défaut (ne passe pas `model`)"
                    return "- \(profile.complexity.title) (\(profile.complexity.guidance)) : \(model), `\"effort\":\"\(profile.effort)\"`"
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
