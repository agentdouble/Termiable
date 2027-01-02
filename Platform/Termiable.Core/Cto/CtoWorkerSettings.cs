using System.Text.Json.Serialization;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

using Snapshots = IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>;

[JsonConverter(typeof(JsonStringEnumConverter<CtoTaskComplexity>))]
public enum CtoTaskComplexity
{
    Simple,
    Standard,
    Complex,
    Maximal
}

public static class CtoTaskComplexityExtensions
{
    public static IReadOnlyList<CtoTaskComplexity> All { get; } =
    [
        CtoTaskComplexity.Simple,
        CtoTaskComplexity.Standard,
        CtoTaskComplexity.Complex,
        CtoTaskComplexity.Maximal
    ];

    public static string ToTitle(this CtoTaskComplexity c) => c switch
    {
        CtoTaskComplexity.Simple => "Simple",
        CtoTaskComplexity.Standard => "Standard",
        CtoTaskComplexity.Complex => "Complexe",
        _ => "Maximal"
    };

    public static string ToGuidance(this CtoTaskComplexity c) => c switch
    {
        CtoTaskComplexity.Simple => "recherche, lecture, renommage, petite correction localisée",
        CtoTaskComplexity.Standard => "fonctionnalité ou correction courante, tests, quelques fichiers",
        CtoTaskComplexity.Complex => "architecture, refonte, bug difficile, concurrence, sécurité, nombreux fichiers",
        _ => "réservé aux tâches critiques, très lourdes ou nécessitant la puissance maximale, comme un incident en production, une migration à risque ou un problème resté sans solution au niveau Complexe"
    };

    public static string ToKey(this CtoTaskComplexity c) => c switch
    {
        CtoTaskComplexity.Simple => "simple",
        CtoTaskComplexity.Standard => "standard",
        CtoTaskComplexity.Complex => "complex",
        _ => "maximal"
    };
}

public sealed class CtoWorkerProfileChoice
{
    public ChatableAgentKind Agent { get; set; } = ChatableAgentKind.Agy;
    public string Model { get; set; } = "";
    public string? Effort { get; set; }
}

/// <summary>Agent, model and effort in use for one complexity level.</summary>
/// <param name="Model"><c>null</c> = the agent's own default model.</param>
/// <param name="Effort"><c>null</c> = the model accepts no effort.</param>
/// <param name="UnavailableModel">The expected model the agent no longer offers, replaced here by <paramref name="Model"/>.</param>
/// <param name="UnavailableAgent">The expected agent, not installed or signed out, replaced here by <paramref name="Agent"/>.</param>
public sealed record CtoWorkerProfile(
    CtoTaskComplexity Complexity,
    ChatableAgentKind Agent,
    string? Model,
    string? Effort,
    string? UnavailableModel = null,
    ChatableAgentKind? UnavailableAgent = null)
{
    /// <summary>What the user should know when the level does not run as it was set.</summary>
    public string? Notice =>
        UnavailableAgent is { } agent ? $"{agent.DisplayTitle()} n’est pas disponible."
        : UnavailableModel is not null ? $"Le modèle {UnavailableModel} n’est pas disponible."
        : null;
}

public sealed record CtoWorkerLaunch(
    ChatableAgentKind Agent,
    string? Model,
    string? Effort,
    string? Notice = null);

/// <summary>
/// Agent, model and effort CTO gives to the workers it launches.
/// Mirrors <c>Sources/ChatableModule/CTOWorkerSettings.swift</c>.
/// </summary>
public sealed class CtoWorkerSettings
{
    /// <summary>Fixed agent, used when <see cref="IsDynamic"/> is off. <c>null</c> lets CTO pick for each task.</summary>
    public ChatableAgentKind? Agent { get; set; }
    /// <summary>CTO follows the grid: one agent, model and effort per level of complexity.</summary>
    public bool IsDynamic { get; set; }
    public Dictionary<string, string> Models { get; set; } = [];
    public Dictionary<string, string> Efforts { get; set; } = [];
    /// <summary>Changed levels of the grid (missing = <see cref="Preferred"/> for the grid's agent).</summary>
    public Dictionary<string, CtoWorkerProfileChoice> Grid { get; set; } = [];
    /// <summary>Agent whose default models fill the levels left unchanged (<c>null</c> = the orchestrator's).</summary>
    public ChatableAgentKind? GridAgent { get; set; }
    /// <summary>WSL distribution whose agents work on the Windows projects (<c>null</c> = Windows, else WSL when it alone has the agent).</summary>
    public string? Distribution { get; set; }

    public string? GetModel(ChatableAgentKind agent) =>
        Models.TryGetValue(agent.ToWireName(), out var m) && !string.IsNullOrWhiteSpace(m) ? m.Trim() : null;

    public string? GetEffort(ChatableAgentKind agent) =>
        Efforts.TryGetValue(agent.ToWireName(), out var e) && !string.IsNullOrWhiteSpace(e) ? e.Trim() : null;

    /// <summary>Gives the fixed agent a model, and drops the recorded effort when this model refuses it.</summary>
    public void ChooseModel(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot)
    {
        SetModel(agent, model);
        SetEffort(agent, CtoAgentChoices.AcceptedEffort(agent, model, GetEffort(agent), snapshot));
    }

    public void SetModel(ChatableAgentKind agent, string? model)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(model)) Models[key] = model.Trim();
        else Models.Remove(key);
    }

    public void SetEffort(ChatableAgentKind agent, string? effort)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(effort)) Efforts[key] = effort.Trim();
        else Efforts.Remove(key);
    }

    public static CtoWorkerProfile Preferred(ChatableAgentKind agent, CtoTaskComplexity level) => (agent, level) switch
    {
        (ChatableAgentKind.Claude, CtoTaskComplexity.Simple) => new(level, agent, "haiku", "low"),
        (ChatableAgentKind.Claude, CtoTaskComplexity.Standard) => new(level, agent, "sonnet", "medium"),
        (ChatableAgentKind.Claude, CtoTaskComplexity.Complex) => new(level, agent, "opus", "high"),
        (ChatableAgentKind.Agy, CtoTaskComplexity.Simple) => new(level, agent, "gemini-4-neon-low", "low"),
        (ChatableAgentKind.Agy, CtoTaskComplexity.Standard) => new(level, agent, "gemini-4-neon-medium", "medium"),
        (ChatableAgentKind.Agy, CtoTaskComplexity.Complex) => new(level, agent, "gemini-4-neon-high", "high"),
        (ChatableAgentKind.Codex, CtoTaskComplexity.Simple) => new(level, agent, "gpt-6-luna", "low"),
        (ChatableAgentKind.Codex, CtoTaskComplexity.Standard) => new(level, agent, "gpt-6.2-sol", "medium"),
        (ChatableAgentKind.Codex, CtoTaskComplexity.Complex) => new(level, agent, "gpt-6.3-astra", "high"),
        // Their models depend on the providers of the user: the agent's own default one is kept.
        (ChatableAgentKind.OpenCode or ChatableAgentKind.Pi, CtoTaskComplexity.Simple) => new(level, agent, null, "low"),
        (ChatableAgentKind.OpenCode or ChatableAgentKind.Pi, CtoTaskComplexity.Standard) => new(level, agent, null, "medium"),
        (ChatableAgentKind.OpenCode or ChatableAgentKind.Pi, CtoTaskComplexity.Complex) => new(level, agent, null, "high"),
        (ChatableAgentKind.Claude, CtoTaskComplexity.Maximal) => new(level, agent, "opus", "max"),
        (ChatableAgentKind.Agy, CtoTaskComplexity.Maximal) => new(level, agent, "gemini-4-neon-xhigh", "xhigh"),
        (ChatableAgentKind.Codex, CtoTaskComplexity.Maximal) => new(level, agent, "gpt-6.3-astra", "max"),
        (ChatableAgentKind.OpenCode or ChatableAgentKind.Pi, CtoTaskComplexity.Maximal) => new(level, agent, null, "max"),
        _ => throw new ArgumentOutOfRangeException(nameof(level), $"Aucun profil pour {agent} au niveau {level}.")
    };

    /// <summary>Choosing another fixed agent later leaves a grid already in use as it is.</summary>
    public void SetDynamic(bool dynamic)
    {
        IsDynamic = dynamic;
        if (dynamic) GridAgent ??= Agent;
    }

    private ChatableAgentKind BaseAgent(ChatableAgentKind orchestrator) => GridAgent ?? Agent ?? orchestrator;

    /// <summary>The grid really in use: the user's choices, else the defaults, limited to what the machine offers.</summary>
    public IReadOnlyList<CtoWorkerProfile> ResolveProfiles(ChatableAgentKind orchestrator, Snapshots? snapshots = null)
    {
        var known = snapshots ?? CtoAgentChoices.Unknown;
        var baseAgent = BaseAgent(orchestrator);
        return CtoTaskComplexityExtensions.All.Select(level =>
        {
            var choice = SavedChoice(level) ?? InheritedChoice(level, known);
            var wanted = choice?.Agent ?? baseAgent;
            if (CtoAgentChoices.IsAvailable(wanted, known))
                return Profile(level, wanted, choice, known);
            var other = CtoAgentChoices.Replacement(wanted, known, baseAgent, orchestrator);
            return Profile(level, other, null, known) with { UnavailableAgent = wanted };
        }).ToArray();
    }

    private CtoWorkerProfileChoice? SavedChoice(CtoTaskComplexity level) =>
        Grid.TryGetValue(level.ToKey(), out var saved) && IsUsable(saved, level) ? saved : null;

    /// <summary>
    /// An unset Maximal level follows the Complex one the user set, so that it is never weaker: same agent and model,
    /// with the stronger of the chosen effort and the Maximal one. <c>null</c> = the level keeps its own default.
    /// Grids saved with three levels get their Maximal level this way.
    /// </summary>
    private CtoWorkerProfileChoice? InheritedChoice(CtoTaskComplexity level, Snapshots snapshots)
    {
        if (level != CtoTaskComplexity.Maximal || SavedChoice(CtoTaskComplexity.Complex) is not { } complex) return null;
        // AGY puts the effort in the model name: another effort would be another model.
        if (complex.Agent == ChatableAgentKind.Agy && ChatableAgentConfig.InferEffortFromAgyModelLabel(complex.Model) is not null) return complex;
        var model = CtoAgentChoices.Clean(complex.Model);
        var snapshot = snapshots.GetValueOrDefault(complex.Agent);
        var allowed = CtoAgentChoices.Efforts(complex.Agent, model, snapshot).ToList();
        // The Maximal effort, or the strongest one a model without it offers.
        var top = CtoAgentChoices.CompatibleEffort(complex.Agent, model, null, level, snapshot);
        var strongest = new[] { complex.Effort, top }
            .Max(wanted => allowed.FindIndex(effort => CtoAgentChoices.Same(effort, wanted)));
        return new CtoWorkerProfileChoice
        {
            Agent = complex.Agent,
            Model = complex.Model,
            Effort = strongest >= 0 ? allowed[strongest] : complex.Effort
        };
    }

    /// <summary>A choice names its model, except for the agents that keep their own default one.</summary>
    private static bool IsUsable(CtoWorkerProfileChoice choice, CtoTaskComplexity level) =>
        !string.IsNullOrWhiteSpace(choice.Model) || Preferred(choice.Agent, level).Model is null;

    private static CtoWorkerProfile Profile(CtoTaskComplexity level, ChatableAgentKind agent, CtoWorkerProfileChoice? choice, Snapshots snapshots)
    {
        var snapshot = snapshots.GetValueOrDefault(agent);
        CtoWorkerProfile With(string? model, string? effort, string? unavailable = null) => new(
            level, agent, model, CtoAgentChoices.CompatibleEffort(agent, model, effort, level, snapshot), unavailable);

        var standard = Preferred(agent, level);
        var chosen = CtoAgentChoices.Clean(choice?.Model);
        if (chosen is not null)
        {
            if (snapshot?.OptionNamed(chosen) is { } option)
                return With(option.Id, choice!.Effort);
            // Until the list is known, the model picked from it earlier is trusted.
            if (!CtoAgentChoices.IsMissing(chosen, agent, snapshots))
                return new CtoWorkerProfile(level, agent, chosen, CtoAgentChoices.Clean(choice!.Effort));
        }

        var fallback = snapshot?.Option(standard.Model)?.Id;
        var missing = chosen ?? (fallback is null && snapshot?.HasModelCatalog == true ? standard.Model : null);
        var effort = chosen is null ? CtoAgentChoices.Clean(choice?.Effort) : null;
        return With(fallback ?? snapshot?.FallbackModel, effort ?? standard.Effort, missing);
    }

    /// <summary>What a level becomes when it is given to <paramref name="agent"/>: that agent's own model and effort for it.</summary>
    public static CtoWorkerProfile DefaultProfile(ChatableAgentKind agent, CtoTaskComplexity level, Snapshots snapshots) =>
        Profile(level, agent, null, snapshots);

    /// <summary>Records a level; choosing its default values again leaves nothing recorded.</summary>
    public void SetProfile(
        CtoTaskComplexity level, ChatableAgentKind agent, string? model, string? effort,
        ChatableAgentKind orchestrator, Snapshots snapshots)
    {
        model = CtoAgentChoices.Clean(model);
        var baseAgent = BaseAgent(orchestrator);
        var compatible = CtoAgentChoices.CompatibleEffort(agent, model, effort, level, snapshots.GetValueOrDefault(agent));
        var standard = Preferred(baseAgent, level);
        var isDefault = InheritedChoice(level, snapshots) is { } inherited
            ? inherited.Agent == agent && CtoAgentChoices.Clean(inherited.Model) == model && inherited.Effort == compatible
            : standard.Agent == agent && standard.Model == model && standard.Effort == compatible;
        if (isDefault)
            Grid.Remove(level.ToKey());
        else
            Grid[level.ToKey()] = new CtoWorkerProfileChoice { Agent = agent, Model = model ?? "", Effort = compatible };
        GridAgent = baseAgent;
    }

    [JsonIgnore]
    public bool HasCustomGrid => Grid.Count > 0;

    public void ResetGrid(ChatableAgentKind orchestrator)
    {
        GridAgent = BaseAgent(orchestrator);
        Grid.Clear();
    }

    /// <summary>
    /// Settles what a worker runs with, from these settings and what the orchestrator asked for.
    /// <list type="bullet">
    /// <item>Dynamic: the orchestrator's choices apply; without any, the Standard level does.</item>
    /// <item>Fixed with a chosen agent: the settings always win.</item>
    /// <item>Fixed without a chosen agent: the orchestrator's choices apply.</item>
    /// </list>
    /// An agent left out is the one offering the model. What the machine cannot run is replaced by a default, with a notice.
    /// </summary>
    public CtoWorkerLaunch ResolveLaunch(
        ChatableAgentKind orchestrator,
        ChatableAgentKind? requestedAgent,
        string? requestedModel,
        string? requestedEffort,
        Snapshots? snapshots = null)
    {
        var known = snapshots ?? CtoAgentChoices.Unknown;
        if (!IsDynamic && Agent is { } fixedAgent)
            return Launch(fixedAgent, GetModel(fixedAgent), GetEffort(fixedAgent), [], orchestrator, known);

        var levels = IsDynamic ? ResolveProfiles(orchestrator, known) : [];
        var standard = levels.FirstOrDefault(static level => level.Complexity == CtoTaskComplexity.Standard);
        var model = CtoAgentChoices.Clean(requestedModel);
        var effort = CtoAgentChoices.Clean(requestedEffort);

        ChatableAgentKind agent;
        if (requestedAgent is { } asked)
        {
            agent = asked;
        }
        else if (model is not null)
        {
            var fallback = standard?.Agent ?? orchestrator;
            if (Owner(model, effort, levels, fallback, known) is not { } owner)
            {
                return new CtoWorkerLaunch(fallback, standard?.Model, standard?.Effort,
                    $"Le modèle {model} existe chez plusieurs agents : précise `agent`. Réglage par défaut appliqué.");
            }
            agent = owner;
        }
        else if (standard is not null)
        {
            return Launch(standard.Agent, standard.Model, effort ?? standard.Effort, levels, orchestrator, known);
        }
        else
        {
            agent = orchestrator;
        }
        return Launch(agent, model, effort, levels, orchestrator, known);
    }

    public CtoWorkerLaunch ResolveResume(
        ChatableAgentKind orchestrator,
        ChatableAgentKind currentAgent,
        string? currentModel,
        string? currentEffort,
        bool isResumable,
        ChatableAgentKind? requestedAgent,
        string? requestedModel,
        string? requestedEffort,
        Snapshots? snapshots = null)
    {
        var known = snapshots ?? CtoAgentChoices.Unknown;
        var cleanedCurrentModel = CtoAgentChoices.Clean(currentModel);
        var cleanedCurrentEffort = CtoAgentChoices.Clean(currentEffort);
        var model = CtoAgentChoices.Clean(requestedModel);
        var effort = CtoAgentChoices.Clean(requestedEffort);
        var levels = IsDynamic ? ResolveProfiles(orchestrator, known) : [];
        var standard = levels.FirstOrDefault(static level => level.Complexity == CtoTaskComplexity.Standard);

        string? agentNotice = null;
        var targetAgent = currentAgent;
        if (requestedAgent is { } asked && asked != currentAgent)
        {
            if (isResumable)
            {
                agentNotice = $"Impossible de changer d’agent ({asked.DisplayTitle()}) lors de la reprise d’une conversation {currentAgent.DisplayTitle()} : {currentAgent.DisplayTitle()} conservé.";
            }
            else
            {
                targetAgent = asked;
            }
        }

        CtoWorkerLaunch MergeNotice(CtoWorkerLaunch launch, string? extra = null)
        {
            var parts = new[] { agentNotice, extra, launch.Notice }.Where(static s => !string.IsNullOrWhiteSpace(s)).ToArray();
            return launch with { Notice = parts.Length == 0 ? null : string.Join(' ', parts) };
        }

        string RealignNotice(string? oldModel, CtoWorkerLaunch aligned)
        {
            var oldLabel = oldModel ?? "modèle par défaut";
            var newModelLabel = aligned.Model ?? "modèle par défaut";
            var newTarget = aligned.Effort is { } e ? $"{newModelLabel} ({e})" : newModelLabel;
            var agentPrefix = aligned.Agent != currentAgent ? $"{aligned.Agent.DisplayTitle()} · " : "";
            return $"Modèle hors grille dynamique ({oldLabel}) réaligné automatiquement sur le niveau Standard ({agentPrefix}{newTarget}).";
        }

        if (model is not null)
            return MergeNotice(Launch(targetAgent, model, effort, levels, orchestrator, known));

        if (effort is not null)
        {
            if (IsDynamic
                && !IsModelInDynamicGrid(cleanedCurrentModel, targetAgent, levels, known)
                && standard is not null
                && (standard.Agent == targetAgent || !isResumable))
            {
                var aligned = Launch(standard.Agent, standard.Model, effort, levels, orchestrator, known);
                return MergeNotice(aligned, RealignNotice(cleanedCurrentModel, aligned));
            }
            return MergeNotice(Launch(targetAgent, cleanedCurrentModel, effort, levels, orchestrator, known));
        }

        if (targetAgent != currentAgent)
        {
            if (IsDynamic && standard is not null && standard.Agent == targetAgent)
                return MergeNotice(Launch(targetAgent, standard.Model, standard.Effort, levels, orchestrator, known));
            return MergeNotice(Launch(targetAgent, null, null, levels, orchestrator, known));
        }

        if (!IsDynamic)
            return new CtoWorkerLaunch(currentAgent, cleanedCurrentModel, cleanedCurrentEffort, agentNotice);

        if (IsModelInDynamicGrid(cleanedCurrentModel, currentAgent, levels, known))
            return new CtoWorkerLaunch(currentAgent, cleanedCurrentModel, cleanedCurrentEffort, agentNotice);

        if (standard is not null && (standard.Agent == currentAgent || !isResumable))
        {
            var aligned = Launch(standard.Agent, standard.Model, standard.Effort, levels, orchestrator, known);
            var changed = aligned.Agent != currentAgent
                || !CtoAgentChoices.Same(aligned.Model, cleanedCurrentModel)
                || !CtoAgentChoices.Same(aligned.Effort, cleanedCurrentEffort);
            return changed
                ? MergeNotice(aligned, RealignNotice(cleanedCurrentModel, aligned))
                : MergeNotice(aligned);
        }

        return new CtoWorkerLaunch(currentAgent, cleanedCurrentModel, cleanedCurrentEffort, agentNotice);
    }

    private static bool IsModelInDynamicGrid(
        string? model,
        ChatableAgentKind agent,
        IReadOnlyList<CtoWorkerProfile> levels,
        Snapshots snapshots)
    {
        var agentLevels = levels.Where(level => level.Agent == agent).ToArray();
        if (agentLevels.Length == 0) return false;
        if (model is null)
            return agentLevels.Any(static level => level.Model is null);
        snapshots.TryGetValue(agent, out var snapshot);
        return agentLevels.Any(level =>
        {
            if (level.Model is not { } profileModel) return false;
            if (CtoAgentChoices.Same(profileModel, model)) return true;
            if (snapshot is not null)
            {
                var profileOption = snapshot.OptionNamed(profileModel);
                if (profileOption is not null && (CtoAgentChoices.Same(profileOption.Id, model) || CtoAgentChoices.Same(profileOption.Label, model)))
                    return true;
                var modelOption = snapshot.OptionNamed(model);
                if (modelOption is not null && (CtoAgentChoices.Same(modelOption.Id, profileModel) || CtoAgentChoices.Same(modelOption.Label, profileModel)))
                    return true;
            }
            return false;
        });
    }

    private static CtoWorkerLaunch Launch(
        ChatableAgentKind agent, string? model, string? effort,
        IReadOnlyList<CtoWorkerProfile> levels, ChatableAgentKind orchestrator, Snapshots snapshots)
    {
        if (!CtoAgentChoices.IsAvailable(agent, snapshots))
        {
            var standard = levels.FirstOrDefault(static level => level.Complexity == CtoTaskComplexity.Standard);
            var other = standard?.Agent ?? CtoAgentChoices.Replacement(agent, snapshots, orchestrator);
            return other == agent
                ? new CtoWorkerLaunch(agent, model, effort)
                : new CtoWorkerLaunch(other, standard?.Model, standard?.Effort,
                    $"{agent.DisplayTitle()} n’est pas disponible : {other.DisplayTitle()} le remplace.");
        }

        var launch = CtoAgentChoices.Validate(agent, model, effort, snapshots);
        if (launch.Effort is not null || launch.Model is null) return launch;
        var level = levels.FirstOrDefault(level => level.Agent == agent && CtoAgentChoices.Same(level.Model, launch.Model));
        return launch with { Effort = level?.Effort };
    }

    /// <summary>The agent a model belongs to, <paramref name="fallback"/> when nobody knows it, <c>null</c> when several others offer it.</summary>
    private static ChatableAgentKind? Owner(
        string model, string? effort, IReadOnlyList<CtoWorkerProfile> levels, ChatableAgentKind fallback, Snapshots snapshots)
    {
        var matching = levels.Where(level => CtoAgentChoices.Same(level.Model, model)).ToArray();
        var exact = matching.Where(level => effort is not null && CtoAgentChoices.Same(level.Effort, effort)).ToArray();
        foreach (var candidates in new[] { exact, matching })
        {
            if (candidates.Select(static level => level.Agent).Distinct().Count() == 1)
                return candidates[0].Agent;
        }

        var owners = CtoAgentChoices.Agents.Where(agent => CtoAgentChoices.Knows(agent, model, snapshots)).ToArray();
        return owners.Length switch
        {
            1 => owners[0],
            0 => CtoAgentChoices.Family(model) ?? fallback,
            _ => owners.Contains(fallback) ? fallback : null
        };
    }
}
