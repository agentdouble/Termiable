using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

using Snapshots = IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>;

/// <summary>
/// What goes together among agents, models and efforts, from what each agent offers on the machine.
/// Mirrors the rules of <c>CTOWorkerSettings.swift</c> and <c>CTOWorkerLaunch.swift</c>.
/// </summary>
public static class CtoAgentChoices
{
    /// <summary>Same agents and order in every selector.</summary>
    public static IReadOnlyList<ChatableAgentKind> Agents { get; } =
        [ChatableAgentKind.Agy, ChatableAgentKind.Claude, ChatableAgentKind.Codex, ChatableAgentKind.OpenCode, ChatableAgentKind.Pi];

    public static Snapshots Unknown { get; } = new Dictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>();

    internal static bool Same(string? left, string? right) => string.Equals(left, right, StringComparison.OrdinalIgnoreCase);

    internal static string? Clean(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();

    public static bool IsAvailable(ChatableAgentKind agent, Snapshots snapshots) =>
        snapshots.GetValueOrDefault(agent)?.IsAvailable != false;

    /// <summary>
    /// The agents a selector offers: those not known to be missing or signed out, and <paramref name="current"/>,
    /// which stays visible with its warning.
    /// </summary>
    public static IReadOnlyList<ChatableAgentKind> Selectable(Snapshots snapshots, ChatableAgentKind? current = null) =>
        Agents.Where(agent => agent == current || IsAvailable(agent, snapshots)).ToArray();

    /// <summary>The agent's name, with the WSL distribution that has it when Windows does not.</summary>
    public static string Title(ChatableAgentKind agent, Snapshots snapshots) =>
        snapshots.GetValueOrDefault(agent) is { IsAvailable: true, Distribution: { } distribution }
            ? $"{agent.DisplayTitle()} (WSL · {distribution})"
            : agent.DisplayTitle();

    /// <summary>The first usable agent, <paramref name="preferred"/> ones first; <paramref name="agent"/> itself when none is.</summary>
    internal static ChatableAgentKind Replacement(ChatableAgentKind agent, Snapshots snapshots, params ChatableAgentKind[] preferred) =>
        preferred.Concat(Agents).Where(candidate => IsAvailable(candidate, snapshots)).Cast<ChatableAgentKind?>().FirstOrDefault() ?? agent;

    /// <summary>
    /// Efforts that can go with <paramref name="model"/>, <c>null</c> being the agent's own default model.
    /// A model the agent does not list is only bound by the agent's own efforts.
    /// </summary>
    public static IReadOnlyList<string> Efforts(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot) =>
        snapshot?.OptionNamed(model ?? snapshot.ConfiguredModel)?.Efforts
        ?? snapshot?.AvailableEfforts
        ?? ChatableAgentConfig.DefaultEfforts(agent);

    /// <summary>The way the agent writes this effort, or <c>null</c> when the model does not accept it.</summary>
    public static string? AcceptedEffort(ChatableAgentKind agent, string? model, string? effort, ChatableAgentConfigSnapshot? snapshot) =>
        effort is null ? null : Efforts(agent, model, snapshot).FirstOrDefault(allowed => Same(allowed, effort));

    /// <summary>Keeps <paramref name="effort"/> when the model accepts it, otherwise the level's default one, otherwise the strongest offered.</summary>
    internal static string? CompatibleEffort(
        ChatableAgentKind agent, string? model, string? effort, CtoTaskComplexity level, ChatableAgentConfigSnapshot? snapshot) =>
        AcceptedEffort(agent, model, effort, snapshot)
        ?? AcceptedEffort(agent, model, CtoWorkerSettings.Preferred(agent, level).Effort, snapshot)
        ?? Efforts(agent, model, snapshot).LastOrDefault();

    /// <summary>Whether <paramref name="agent"/> is known not to offer <paramref name="model"/>.</summary>
    internal static bool IsMissing(string model, ChatableAgentKind agent, Snapshots snapshots)
    {
        var snapshot = snapshots.GetValueOrDefault(agent);
        if (snapshot?.OptionNamed(model) is not null) return false;
        // Claude also takes full identifiers, beyond the aliases it is listed with.
        if (agent != ChatableAgentKind.Claude && snapshot?.HasModelCatalog == true) return true;
        if (Knows(agent, model, snapshots)) return false;
        return Agents.Any(other => other != agent && Knows(other, model, snapshots))
               || Family(model) is { } family && family != agent;
    }

    internal static bool Knows(ChatableAgentKind agent, string model, Snapshots snapshots) =>
        snapshots.GetValueOrDefault(agent)?.OptionNamed(model) is not null
        || CtoTaskComplexityExtensions.All.Any(level => Same(CtoWorkerSettings.Preferred(agent, level).Model, model));

    /// <summary>Agent whose models are named this way, for one nobody lists.</summary>
    internal static ChatableAgentKind? Family(string model)
    {
        var name = model.Trim().ToLowerInvariant();
        if (name.StartsWith("gpt-", StringComparison.Ordinal)) return ChatableAgentKind.Codex;
        if (name.StartsWith("gemini", StringComparison.Ordinal)) return ChatableAgentKind.Agy;
        string[] claude = ["claude-", "opus", "sonnet", "haiku", "fable"];
        if (!claude.Any(prefix => name.StartsWith(prefix, StringComparison.Ordinal))) return null;
        // Only AGY puts the effort in the name.
        return ChatableAgentConfig.InferEffortFromAgyModelLabel(name) is null ? ChatableAgentKind.Claude : ChatableAgentKind.Agy;
    }

    /// <summary>
    /// What <paramref name="agent"/> can really run: a model it does not offer gives way to its default one,
    /// and an effort the model refuses is left out.
    /// </summary>
    public static CtoWorkerLaunch Validate(ChatableAgentKind agent, string? model, string? effort, Snapshots snapshots)
    {
        var snapshot = snapshots.GetValueOrDefault(agent);
        var notices = new List<string>();
        var usable = Clean(model);
        if (usable is not null)
        {
            if (snapshot?.OptionNamed(usable) is { } option)
            {
                usable = option.Id;
            }
            else if (IsMissing(usable, agent, snapshots))
            {
                notices.Add($"Le modèle {usable} n’est pas disponible chez {agent.DisplayTitle()} : modèle par défaut appliqué.");
                usable = snapshot?.FallbackModel;
            }
        }

        var wanted = Clean(effort);
        var applied = AcceptedEffort(agent, usable, wanted, snapshot);
        if (wanted is not null && applied is null)
        {
            // Before the agent's efforts are known, one picked in the settings is trusted.
            if (snapshot is null)
                applied = wanted;
            else if (Efforts(agent, usable, snapshot).Count > 1)
                notices.Add($"L’effort {wanted} n’est pas accepté{(usable is null ? "" : $" par {usable}")}.");
        }
        return new CtoWorkerLaunch(agent, usable, applied, notices.Count == 0 ? null : string.Join(' ', notices));
    }
}
