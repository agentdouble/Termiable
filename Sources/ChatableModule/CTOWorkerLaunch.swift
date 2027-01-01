import AgentsCore
import Foundation

/// What a worker really runs with.
public struct CTOWorkerLaunch: Equatable, Sendable {
    public let agent: SessionAgent
    public let model: String?
    public let effort: String?
    /// Why this differs from what was asked for.
    public let notice: String?

    public init(agent: SessionAgent, model: String?, effort: String?, notice: String? = nil) {
        self.agent = agent
        self.model = model
        self.effort = effort
        self.notice = notice
    }
}

extension CTOWorkerSettings {
    /// Settles what a worker runs with, from these settings and what the orchestrator asked for.
    ///
    /// - Dynamic: the orchestrator's choices apply; without any, the Standard level does.
    /// - Fixed with a chosen agent: the settings always win.
    /// - Fixed without a chosen agent: the orchestrator's choices apply, as before these settings existed.
    ///
    /// An agent left out is the one offering the model. What the machine cannot run is replaced by a default, with a notice.
    public func resolve(
        requestedAgent: SessionAgent?,
        requestedModel: String?,
        requestedEffort: String?,
        orchestrator: SessionAgent,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    ) -> CTOWorkerLaunch {
        if !isDynamic, let agent {
            return validated(agent: agent, model: model(for: agent), effort: effort(for: agent), levels: [], orchestrator: orchestrator, snapshots: snapshots)
        }
        let levels = isDynamic ? profiles(orchestrator: orchestrator, snapshots: snapshots) : []
        let model = Self.cleaned(requestedModel)
        let effort = Self.cleaned(requestedEffort)
        let standard = levels.first { $0.complexity == .standard }

        let agent: SessionAgent
        if let requestedAgent {
            agent = requestedAgent
        } else if let model {
            guard let owner = owner(of: model, effort: effort, levels: levels, fallback: standard?.agent ?? orchestrator, snapshots: snapshots) else {
                let notice = "Le modèle \(model) existe chez plusieurs agents : précise `agent`. Réglage par défaut appliqué."
                return CTOWorkerLaunch(agent: standard?.agent ?? orchestrator, model: standard?.model, effort: standard?.effort, notice: notice)
            }
            agent = owner
        } else if let standard {
            return validated(agent: standard.agent, model: standard.model, effort: effort ?? standard.effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
        } else {
            agent = orchestrator
        }
        return validated(agent: agent, model: model, effort: effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
    }

    /// Settles what a resumed worker runs with, from these settings, its current configuration, and optional overrides.
    ///
    /// - Explicit `model`/`effort` (and `agent` when `!isResumable`) are applied if compatible with the worker's agent.
    /// - In dynamic mode, when `model`/`effort` are omitted and the worker's historical model is outside the active
    ///   dynamic grid, it is automatically realigned to the grid's Standard level (when the agent matches or when the
    ///   worker starts fresh without a saved conversation ID), with an explicit `notice`.
    public func resolveResume(
        currentAgent: SessionAgent,
        currentModel: String?,
        currentEffort: String?,
        isResumable: Bool,
        requestedAgent: SessionAgent?,
        requestedModel: String?,
        requestedEffort: String?,
        orchestrator: SessionAgent,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    ) -> CTOWorkerLaunch {
        let cleanedCurrentModel = Self.cleaned(currentModel)
        let cleanedCurrentEffort = Self.cleaned(currentEffort)
        let model = Self.cleaned(requestedModel)
        let effort = Self.cleaned(requestedEffort)
        let levels = isDynamic ? profiles(orchestrator: orchestrator, snapshots: snapshots) : []
        let standard = levels.first { $0.complexity == .standard }

        var agentNotice: String?
        let targetAgent: SessionAgent
        if let requestedAgent, requestedAgent != currentAgent {
            if isResumable {
                targetAgent = currentAgent
                agentNotice = "Impossible de changer d’agent (\(requestedAgent.title)) lors de la reprise d’une conversation \(currentAgent.title) : \(currentAgent.title) conservé."
            } else {
                targetAgent = requestedAgent
            }
        } else {
            targetAgent = currentAgent
        }

        func mergeNotice(_ launch: CTOWorkerLaunch, extra: String? = nil) -> CTOWorkerLaunch {
            let parts = [agentNotice, extra, launch.notice].compactMap { $0 }
            return CTOWorkerLaunch(
                agent: launch.agent,
                model: launch.model,
                effort: launch.effort,
                notice: parts.isEmpty ? nil : parts.joined(separator: " ")
            )
        }

        func realignNotice(oldModel: String?, aligned: CTOWorkerLaunch) -> String {
            let oldLabel = oldModel ?? "modèle par défaut"
            let newModelLabel = aligned.model ?? "modèle par défaut"
            let newTarget = aligned.effort.map { "\(newModelLabel) (\($0))" } ?? newModelLabel
            let agentPrefix = aligned.agent != currentAgent ? "\(aligned.agent.title) · " : ""
            return "Modèle hors grille dynamique (\(oldLabel)) réaligné automatiquement sur le niveau Standard (\(agentPrefix)\(newTarget))."
        }

        if let model {
            let resolved = validated(agent: targetAgent, model: model, effort: effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
            return mergeNotice(resolved)
        }

        if let effort {
            if isDynamic,
               !isModelInDynamicGrid(cleanedCurrentModel, for: targetAgent, levels: levels, snapshots: snapshots),
               let standard,
               standard.agent == targetAgent || !isResumable {
                let aligned = validated(agent: standard.agent, model: standard.model, effort: effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
                return mergeNotice(aligned, extra: realignNotice(oldModel: cleanedCurrentModel, aligned: aligned))
            }
            let resolved = validated(agent: targetAgent, model: cleanedCurrentModel, effort: effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
            return mergeNotice(resolved)
        }

        if targetAgent != currentAgent {
            if isDynamic, let standard, standard.agent == targetAgent {
                let resolved = validated(agent: targetAgent, model: standard.model, effort: standard.effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
                return mergeNotice(resolved)
            }
            let resolved = validated(agent: targetAgent, model: nil, effort: nil, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
            return mergeNotice(resolved)
        }

        guard isDynamic else {
            return CTOWorkerLaunch(agent: currentAgent, model: cleanedCurrentModel, effort: cleanedCurrentEffort, notice: agentNotice)
        }

        if isModelInDynamicGrid(cleanedCurrentModel, for: currentAgent, levels: levels, snapshots: snapshots) {
            return CTOWorkerLaunch(agent: currentAgent, model: cleanedCurrentModel, effort: cleanedCurrentEffort, notice: agentNotice)
        }

        if let standard, standard.agent == currentAgent || !isResumable {
            let aligned = validated(agent: standard.agent, model: standard.model, effort: standard.effort, levels: levels, orchestrator: orchestrator, snapshots: snapshots)
            let changed = aligned.agent != currentAgent
                || aligned.model?.caseInsensitiveCompare(cleanedCurrentModel ?? "") != .orderedSame
                || (aligned.model == nil) != (cleanedCurrentModel == nil)
                || aligned.effort?.caseInsensitiveCompare(cleanedCurrentEffort ?? "") != .orderedSame
                || (aligned.effort == nil) != (cleanedCurrentEffort == nil)
            guard changed else {
                return mergeNotice(aligned)
            }
            return mergeNotice(aligned, extra: realignNotice(oldModel: cleanedCurrentModel, aligned: aligned))
        }

        return CTOWorkerLaunch(agent: currentAgent, model: cleanedCurrentModel, effort: cleanedCurrentEffort, notice: agentNotice)
    }

    private func isModelInDynamicGrid(
        _ model: String?,
        for agent: SessionAgent,
        levels: [CTOWorkerProfile],
        snapshots: Snapshots
    ) -> Bool {
        let agentLevels = levels.filter { $0.agent == agent }
        guard !agentLevels.isEmpty else { return false }
        guard let model else {
            return agentLevels.contains { $0.model == nil }
        }
        let snapshot = snapshots[agent]
        return agentLevels.contains { profile in
            guard let profileModel = profile.model else { return false }
            if profileModel.caseInsensitiveCompare(model) == .orderedSame { return true }
            if let option = snapshot?.option(profileModel),
               option.id.caseInsensitiveCompare(model) == .orderedSame
               || option.label.caseInsensitiveCompare(model) == .orderedSame {
                return true
            }
            if let option = snapshot?.option(model),
               option.id.caseInsensitiveCompare(profileModel) == .orderedSame
               || option.label.caseInsensitiveCompare(profileModel) == .orderedSame {
                return true
            }
            return false
        }
    }

    private func validated(
        agent: SessionAgent, model: String?, effort: String?,
        levels: [CTOWorkerProfile], orchestrator: SessionAgent, snapshots: Snapshots
    ) -> CTOWorkerLaunch {
        let snapshot = snapshots[agent]
        guard Self.isAvailable(agent, snapshots) else {
            let standard = levels.first { $0.complexity == .standard }
            let other = standard?.agent ?? Self.replacement(for: agent, preferring: [orchestrator], snapshots)
            guard other != agent else { return CTOWorkerLaunch(agent: agent, model: model, effort: effort) }
            return CTOWorkerLaunch(
                agent: other, model: standard?.model, effort: standard?.effort,
                notice: "\(agent.title) n’est pas disponible : \(other.title) le remplace."
            )
        }

        var notices: [String] = []
        var usable = model
        if let model {
            let option = snapshot?.option(model) ?? snapshot?.availableModels.first { $0.label.caseInsensitiveCompare(model) == .orderedSame }
            if let option {
                usable = option.id
            } else if isMissing(model, from: agent, snapshots: snapshots) {
                usable = snapshot?.fallbackModel
                notices.append("Le modèle \(model) n’est pas disponible chez \(agent.title) : modèle par défaut appliqué.")
            }
        }

        let level = levels.first { $0.agent == agent && $0.model == usable && usable != nil }
        let allowed = CTOWorkerProfile.efforts(of: usable, agent: agent, snapshot: snapshot)
        var applied = effort.flatMap { wanted in allowed.first { $0.caseInsensitiveCompare(wanted) == .orderedSame } }
        if let effort, applied == nil {
            // Before the agent's efforts are known, one picked in the settings is trusted.
            if levels.isEmpty, snapshot == nil {
                applied = effort
            } else if allowed.count > 1 {
                notices.append("L’effort \(effort) n’est pas accepté\(usable.map { " par \($0)" } ?? "").")
            }
        }
        return CTOWorkerLaunch(
            agent: agent, model: usable, effort: applied ?? level?.effort,
            notice: notices.isEmpty ? nil : notices.joined(separator: " ")
        )
    }

    /// The agent a model belongs to, `fallback` when nobody knows it, `nil` when several others offer it.
    private func owner(
        of model: String, effort: String?, levels: [CTOWorkerProfile], fallback: SessionAgent, snapshots: Snapshots
    ) -> SessionAgent? {
        let matching = levels.filter { $0.model?.caseInsensitiveCompare(model) == .orderedSame }
        let exact = matching.filter { $0.effort?.caseInsensitiveCompare(effort ?? "") == .orderedSame }
        for candidates in [exact, matching] where Set(candidates.map(\.agent)).count == 1 { return candidates[0].agent }

        let owners = Self.selectableAgents.filter { knows(model, $0, snapshots) }
        if owners.count == 1 { return owners[0] }
        if owners.isEmpty { return Self.family(of: model) ?? fallback }
        return owners.contains(fallback) ? fallback : nil
    }

    private func knows(_ model: String, _ agent: SessionAgent, _ snapshots: Snapshots) -> Bool {
        let recorded = CTOWorkerProfile.preferred(for: agent).compactMap(\.model)
            + (profiles[agent.rawValue]?.values.map(\.model) ?? [])
            + (grid?.values.filter { $0.agent == agent }.map(\.model) ?? [])
        return snapshots[agent]?.option(model) != nil
            || recorded.contains { $0.caseInsensitiveCompare(model) == .orderedSame }
    }

    private func isMissing(_ model: String, from agent: SessionAgent, snapshots: Snapshots) -> Bool {
        // Claude also takes full identifiers, beyond the aliases it is listed with.
        let listsEverything = agent != .claude && snapshots[agent]?.hasModelCatalog == true
        if listsEverything { return true }
        if knows(model, agent, snapshots) { return false }
        if Self.selectableAgents.contains(where: { $0 != agent && knows(model, $0, snapshots) }) { return true }
        return agent == .claude && [.codex, .agy].contains(Self.family(of: model))
    }

    /// Agent whose models are named this way, for one nobody lists.
    private static func family(of model: String) -> SessionAgent? {
        let name = model.lowercased()
        if name.hasPrefix("gpt-") { return .codex }
        if name.hasPrefix("gemini") { return .agy }
        if name.hasPrefix("claude-") || ["opus", "sonnet", "haiku", "fable"].contains(where: name.hasPrefix) {
            // Only AGY puts the effort in the name.
            return ChatableAgentConfigResolver.inferredEffort(fromAgyModelLabel: name) == nil ? .claude : .agy
        }
        return nil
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
            let levels = settings.profiles(orchestrator: orchestrator, snapshots: snapshots).map { profile in
                let model = profile.model.map { "`\"model\":\"\($0)\"`" } ?? "modèle par défaut (ne passe pas `model`)"
                let effort = profile.effort.map { "`\"effort\":\"\($0)\"`" } ?? "sans `effort`"
                return "- \(profile.complexity.title) (\(profile.complexity.guidance)) : `\"agent\":\"\(profile.agent.rawValue)\"`, \(model), \(effort)"
            }
            return """
            [Workers — mode dynamique actif]
            À chaque lancement de worker (`cto_worker_spawn` / `spawn`), évalue la complexité de la tâche et passe ensemble l’`agent`, le `model` et l’`effort` du niveau correspondant. En cas de doute, prends le niveau Standard.
            \(levels.joined(separator: "\n"))
            Si l’utilisateur demande explicitement un agent, un modèle ou un effort, sa demande passe avant cette grille.
            En mode dynamique, les reprises (`cto_worker_send` / `send`) suivent aussi la grille active (sauf si l’utilisateur demande explicitement un modèle précis) : `cto_worker_send` accepte `model` et `effort` (et `agent` si le worker repart sans conversation) pour adapter le niveau, et réaligne automatiquement tout modèle hors grille sur le niveau Standard de la grille active.
            Si le résultat d’un lancement ou d’une reprise contient `notice`, transmets cette information à l’utilisateur.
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
