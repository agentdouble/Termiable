import AgentsCore
import Foundation

/// Agent, model and effort a CTO tab gives to the workers it launches.
public struct CTOWorkerSettings: Codable, Equatable, Sendable {
    /// Fixed agent, used when `isDynamic` is off. `nil` lets CTO pick agent, model and effort for each task.
    public var agent: SessionAgent?
    /// CTO follows the grid: one agent, model and effort per level of complexity.
    public var isDynamic: Bool { didSet { pinGridAgent() } }
    /// Per-agent fixed models, used when `isDynamic` is off (missing = agent's own default).
    public var models: [String: String]
    /// Per-agent fixed efforts, used when `isDynamic` is off (missing = agent's own default).
    public var efforts: [String: String]

    /// Changed levels of the grid, by complexity (missing = `CTOWorkerProfile.preferred` for `gridAgent`).
    /// `nil` until the user changes one: the grid is then the former one of the same agent, in `profiles`.
    public private(set) var grid: [String: CTOWorkerProfileChoice]?
    /// Agent whose default models fill the levels left unchanged (`nil` = the orchestrator's).
    public private(set) var gridAgent: SessionAgent?
    /// Grids from when each agent had its own, by agent then complexity. Only read to start `grid`, never changed.
    public let profiles: [String: [String: CTOWorkerLegacyChoice]]

    public init(
        agent: SessionAgent? = nil,
        isDynamic: Bool = false,
        models: [String: String] = [:],
        efforts: [String: String] = [:],
        profiles: [String: [String: CTOWorkerLegacyChoice]] = [:]
    ) {
        self.agent = agent
        self.isDynamic = isDynamic
        self.models = models
        self.efforts = efforts
        self.profiles = profiles
        pinGridAgent()
    }

    private enum CodingKeys: String, CodingKey {
        case agent, isDynamic, models, efforts, grid, gridAgent, profiles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent)
        isDynamic = try container.decodeIfPresent(Bool.self, forKey: .isDynamic) ?? false
        models = try container.decodeIfPresent([String: String].self, forKey: .models) ?? [:]
        efforts = try container.decodeIfPresent([String: String].self, forKey: .efforts) ?? [:]
        profiles = try container.decodeIfPresent([String: [String: CTOWorkerLegacyChoice]].self, forKey: .profiles) ?? [:]
        grid = try container.decodeIfPresent([String: CTOWorkerProfileChoice].self, forKey: .grid)
        gridAgent = try container.decodeIfPresent(SessionAgent.self, forKey: .gridAgent)
        pinGridAgent()
    }

    /// Choosing another fixed agent later leaves a grid already in use as it is.
    private mutating func pinGridAgent() {
        if isDynamic, gridAgent == nil { gridAgent = agent }
    }

    public func model(for agent: SessionAgent) -> String? { Self.cleaned(models[agent.rawValue]) }
    public func effort(for agent: SessionAgent) -> String? { Self.cleaned(efforts[agent.rawValue]) }

    public mutating func setModel(_ value: String?, for agent: SessionAgent) {
        models[agent.rawValue] = Self.cleaned(value)
    }

    public mutating func setEffort(_ value: String?, for agent: SessionAgent) {
        efforts[agent.rawValue] = Self.cleaned(value)
    }

    static func cleaned(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

public enum CTOTaskComplexity: String, CaseIterable, Sendable {
    case simple, standard, complex, maximal

    public var title: String {
        switch self {
        case .simple: return "Simple"
        case .standard: return "Standard"
        case .complex: return "Complexe"
        case .maximal: return "Maximal"
        }
    }

    /// Tells the orchestrator which tasks belong to this level.
    var guidance: String {
        switch self {
        case .simple: return "recherche, lecture, renommage, petite correction localisée"
        case .standard: return "fonctionnalité ou correction courante, tests, quelques fichiers"
        case .complex: return "architecture, refonte, bug difficile, concurrence, sécurité, nombreux fichiers"
        case .maximal: return "réservé aux tâches critiques, très lourdes ou nécessitant la puissance maximale, comme un incident en production, une migration à risque ou un problème resté sans solution au niveau Complexe"
        }
    }
}

/// Agent, model and effort chosen by the user for one complexity level.
public struct CTOWorkerProfileChoice: Codable, Equatable, Sendable {
    public var agent: SessionAgent
    public var model: String
    /// `nil` when the model accepts no effort.
    public var effort: String?

    public init(agent: SessionAgent, model: String, effort: String?) {
        self.agent = agent
        self.model = model
        self.effort = effort
    }
}

/// A level of the former per-agent grids.
public struct CTOWorkerLegacyChoice: Codable, Equatable, Sendable {
    public let model: String
    public let effort: String?

    public init(model: String, effort: String?) {
        self.model = model
        self.effort = effort
    }
}

/// Agent, model and effort in use for one complexity level.
public struct CTOWorkerProfile: Equatable, Sendable {
    public let complexity: CTOTaskComplexity
    public let agent: SessionAgent
    /// `nil` = the agent's own default model.
    public let model: String?
    /// `nil` = the model accepts no effort.
    public let effort: String?
    /// The expected model the agent no longer offers, replaced here by `model`.
    public var unavailableModel: String?
    /// The expected agent, not installed or signed out, replaced here by `agent`.
    public var unavailableAgent: SessionAgent?

    /// What the user should know when the level does not run as it was set.
    var notice: String? {
        unavailableAgent.map { "\($0.title) n’est pas disponible." } ?? unavailableModel.map { "Le modèle \($0) n’est pas disponible." }
    }

    /// Default profiles, before checking what the machine offers.
    public static func preferred(for agent: SessionAgent) -> [CTOWorkerProfile] {
        switch agent {
        case .claude:
            return [
                .init(complexity: .simple, agent: agent, model: "haiku", effort: "low"),
                .init(complexity: .standard, agent: agent, model: "sonnet", effort: "medium"),
                .init(complexity: .complex, agent: agent, model: "opus", effort: "high"),
                .init(complexity: .maximal, agent: agent, model: "opus", effort: "max"),
            ]
        case .agy:
            return [
                .init(complexity: .simple, agent: agent, model: "gemini-4-neon-low", effort: "low"),
                .init(complexity: .standard, agent: agent, model: "gemini-4-neon-medium", effort: "medium"),
                .init(complexity: .complex, agent: agent, model: "gemini-4-neon-high", effort: "high"),
                .init(complexity: .maximal, agent: agent, model: "gemini-4-neon-xhigh", effort: "xhigh"),
            ]
        case .codex:
            return [
                .init(complexity: .simple, agent: agent, model: "gpt-6-luna", effort: "low"),
                .init(complexity: .standard, agent: agent, model: "gpt-6.2-sol", effort: "medium"),
                .init(complexity: .complex, agent: agent, model: "gpt-6.3-astra", effort: "high"),
                .init(complexity: .maximal, agent: agent, model: "gpt-6.3-astra", effort: "max"),
            ]
        case .opencode, .pi:
            return [
                .init(complexity: .simple, agent: agent, model: nil, effort: "low"),
                .init(complexity: .standard, agent: agent, model: nil, effort: "medium"),
                .init(complexity: .complex, agent: agent, model: nil, effort: "high"),
                .init(complexity: .maximal, agent: agent, model: nil, effort: "max"),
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

    /// `nil` = the agent's own default model. When that one is known to be gone, the first the agent offers.
    var fallbackModel: String? {
        guard hasModelCatalog, let configuredModel, option(configuredModel) == nil,
              !availableModels.contains(where: { $0.label.caseInsensitiveCompare(configuredModel) == .orderedSame }) else { return nil }
        return availableModels.first?.id
    }
}

// MARK: - Dynamic grid

extension CTOWorkerSettings {
    /// Same agents and order as the orchestrator's selector.
    public static let selectableAgents: [SessionAgent] = [.agy, .claude, .codex, .opencode, .pi]

    typealias Snapshots = [SessionAgent: ChatableAgentConfigSnapshot]

    private func baseAgent(_ orchestrator: SessionAgent) -> SessionAgent { gridAgent ?? agent ?? orchestrator }

    private func choices(_ orchestrator: SessionAgent) -> [String: CTOWorkerProfileChoice] {
        if let grid { return grid }
        let base = baseAgent(orchestrator)
        return (profiles[base.rawValue] ?? [:]).mapValues { .init(agent: base, model: $0.model, effort: $0.effort) }
    }

    /// The grid really in use: the user's choices, else the defaults, limited to what the machine offers.
    public func profiles(orchestrator: SessionAgent, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) -> [CTOWorkerProfile] {
        let base = baseAgent(orchestrator)
        let choices = choices(orchestrator)
        return CTOTaskComplexity.allCases.map { level in
            let choice = choices[level.rawValue] ?? Self.inheritedChoice(for: level, from: choices, snapshots: snapshots)
            let wanted = choice?.agent ?? base
            guard Self.isAvailable(wanted, snapshots) else {
                let agent = Self.replacement(for: wanted, preferring: [base, orchestrator], snapshots)
                var profile = Self.profile(level, agent: agent, choice: nil, snapshot: snapshots[agent])
                profile.unavailableAgent = wanted
                return profile
            }
            return Self.profile(level, agent: wanted, choice: choice, snapshot: snapshots[wanted])
        }
    }

    /// An unset Maximal level follows the Complex one the user set, so that it is never weaker: same agent and model,
    /// with the stronger of the chosen effort and the Maximal one. `nil` = the level keeps its own default.
    /// Grids saved with three levels get their Maximal level this way.
    private static func inheritedChoice(
        for level: CTOTaskComplexity, from choices: [String: CTOWorkerProfileChoice], snapshots: Snapshots
    ) -> CTOWorkerProfileChoice? {
        guard level == .maximal, let complex = choices[CTOTaskComplexity.complex.rawValue] else { return nil }
        // AGY puts the effort in the model name: another effort would be another model.
        if complex.agent == .agy, ChatableAgentConfigResolver.inferredEffort(fromAgyModelLabel: complex.model) != nil { return complex }
        let snapshot = snapshots[complex.agent]
        let allowed = CTOWorkerProfile.efforts(of: complex.model, agent: complex.agent, snapshot: snapshot)
        // The Maximal effort, or the strongest one a model without it offers.
        let top = CTOWorkerProfile.compatibleEffort(nil, model: complex.model, complexity: level, agent: complex.agent, snapshot: snapshot)
        let strongest = [complex.effort, top]
            .compactMap { wanted in allowed.firstIndex { $0.caseInsensitiveCompare(wanted ?? "") == .orderedSame } }
            .max()
        return .init(agent: complex.agent, model: complex.model, effort: strongest.map { allowed[$0] } ?? complex.effort)
    }

    private static func profile(
        _ level: CTOTaskComplexity, agent: SessionAgent, choice: CTOWorkerProfileChoice?, snapshot: ChatableAgentConfigSnapshot?
    ) -> CTOWorkerProfile {
        let standard = CTOWorkerProfile.preferred(for: agent, level)
        func profile(model: String?, effort: String?, unavailable: String? = nil) -> CTOWorkerProfile {
            .init(
                complexity: level, agent: agent, model: model,
                effort: CTOWorkerProfile.compatibleEffort(effort, model: model, complexity: level, agent: agent, snapshot: snapshot),
                unavailableModel: unavailable
            )
        }
        let knowsModels = snapshot?.hasModelCatalog == true
        if let choice {
            if let option = snapshot?.option(choice.model) { return profile(model: option.id, effort: choice.effort) }
            // Claude takes any full identifier: one typed by hand, or gone from the cached list, is kept.
            if agent == .claude, choice.model.lowercased().hasPrefix("claude-"),
               ChatableAgentConfigResolver.inferredEffort(fromAgyModelLabel: choice.model) == nil {
                return profile(model: choice.model, effort: choice.effort)
            }
            // Until the list is known, the model picked from it earlier is trusted.
            if !knowsModels { return .init(complexity: level, agent: agent, model: choice.model, effort: choice.effort) }
        }
        let fallback = standard.model.flatMap { snapshot?.option($0)?.id }
        let missing = choice?.model ?? (fallback == nil ? standard.model : nil)
        return profile(model: fallback ?? snapshot?.fallbackModel, effort: standard.effort, unavailable: knowsModels ? missing : nil)
    }

    /// Records a level; choosing its default values again leaves nothing recorded.
    public mutating func setProfile(
        agent: SessionAgent, model: String, effort: String?, for complexity: CTOTaskComplexity,
        orchestrator: SessionAgent, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]
    ) {
        var levels = choices(orchestrator)
        let base = baseAgent(orchestrator)
        let effort = CTOWorkerProfile.compatibleEffort(effort, model: model, complexity: complexity, agent: agent, snapshot: snapshots[agent])
        let standard = CTOWorkerProfile.preferred(for: base, complexity)
        let isStandard = Self.inheritedChoice(for: complexity, from: levels, snapshots: snapshots)
            .map { $0 == .init(agent: agent, model: model, effort: effort) }
            ?? (standard.agent == agent && standard.model == model && standard.effort == effort)
        levels[complexity.rawValue] = isStandard ? nil : .init(agent: agent, model: model, effort: effort)
        grid = levels
        gridAgent = base
    }

    public func hasCustomGrid(orchestrator: SessionAgent) -> Bool { !choices(orchestrator).isEmpty }

    public mutating func resetGrid(orchestrator: SessionAgent) {
        gridAgent = baseAgent(orchestrator)
        grid = [:]
    }

    static func isAvailable(_ agent: SessionAgent, _ snapshots: Snapshots) -> Bool { snapshots[agent]?.isAvailable != false }

    /// The first usable agent, `preferred` ones first; `agent` itself when none is.
    static func replacement(for agent: SessionAgent, preferring preferred: [SessionAgent], _ snapshots: Snapshots) -> SessionAgent {
        (preferred + selectableAgents).first { isAvailable($0, snapshots) } ?? agent
    }
}
