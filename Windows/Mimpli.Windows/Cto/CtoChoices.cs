using System.Globalization;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Choice = Mimpli.Windows.ChoiceBox.Choice;

namespace Mimpli.Windows.Cto;

/// <summary>What the agent, model and effort menus of the CTO settings offer.</summary>
internal static class CtoChoices
{
    internal static Choice Agent(ChatableAgentKind agent) => new(agent.DisplayTitle(), agent.ToWireName());

    /// <summary>The agents found on this PC, each with the place it runs in when that is not Windows.</summary>
    internal static IEnumerable<Choice> Agents(
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot> snapshots, ChatableAgentKind? current) =>
        CtoAgentChoices.Selectable(snapshots, current)
            .Select(agent => new Choice(CtoAgentChoices.Title(agent, snapshots), agent.ToWireName()));

    /// <summary>Where an agent runs: by itself, it is on Windows when it is installed there, and in WSL otherwise.</summary>
    internal static List<Choice> Runtimes(IReadOnlyList<string> distributions, string? selected) =>
    [
        new Choice("Automatique", null),
        .. distributions.Select(static name => new Choice($"WSL · {name}", name)),
        .. selected is null || distributions.Contains(selected, StringComparer.OrdinalIgnoreCase) ? [] : new[] { new Choice($"WSL · {selected}", selected) }
    ];

    /// <summary>The agent's own default first, then what it offers, then a saved model it does not list.</summary>
    internal static List<Choice> Models(ChatableAgentConfigSnapshot? snapshot, string? selected)
    {
        var configured = snapshot?.ConfiguredModel;
        var standard = snapshot?.OptionNamed(configured);
        return
        [
            new Choice(standard?.Label ?? configured ?? "Modèle par défaut", null),
            .. Offered(snapshot).Where(choice => standard is null || choice.Value != standard.Id),
            .. Unlisted(snapshot, selected)
        ];
    }

    internal static List<Choice> Efforts(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot)
    {
        var allowed = CtoAgentChoices.Efforts(agent, model, snapshot);
        var configured = CtoAgentChoices.AcceptedEffort(agent, model, snapshot?.ConfiguredEffort, snapshot);
        return
        [
            new Choice(configured is null ? "Effort par défaut" : ChatableAgentConfig.FormatEffortLabel(configured), null),
            .. allowed.Where(effort => effort != configured).Select(Effort)
        ];
    }

    /// <summary>A level of the grid names its model, except for the agents that keep their own default one.</summary>
    internal static List<Choice> LevelModels(ChatableAgentKind agent, ChatableAgentConfigSnapshot? snapshot, string? selected) =>
    [
        .. selected is null || CtoWorkerSettings.Preferred(agent, CtoTaskComplexity.Standard).Model is null
            ? [new Choice("Modèle par défaut", null)]
            : Array.Empty<Choice>(),
        .. Unlisted(snapshot, selected),
        .. Offered(snapshot)
    ];

    internal static List<Choice> LevelEfforts(CtoWorkerProfile profile, ChatableAgentConfigSnapshot? snapshot) =>
        [.. CtoAgentChoices.Efforts(profile.Agent, profile.Model, snapshot).Select(Effort)];

    internal static List<Choice> AutoCompactThresholds(int current)
    {
        var normalized = CtoContextCompaction.NormalizedThreshold(current);
        var values = CtoContextCompaction.PresetThresholds.ToList();
        if (!values.Contains(normalized))
        {
            values.Add(normalized);
            values.Sort();
        }
        return [.. values.Select(static v => new Choice(
            CtoContextCompaction.ThresholdLabel(v),
            v.ToString(CultureInfo.InvariantCulture)))];
    }

    internal static List<Choice> ScreenModels(ChatableAgentKind agent, ChatableAgentConfigSnapshot? snapshot, string? selected)
    {
        var fast = CtoComputerUseSettings.FastModel(agent, snapshot);
        return
        [
            new Choice(fast is null ? "Rapide par défaut" : $"Rapide ({snapshot?.Option(fast)?.Label ?? fast})", null),
            .. Offered(snapshot),
            .. Unlisted(snapshot, selected)
        ];
    }

    internal static List<Choice> ScreenEfforts(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot)
    {
        var fast = CtoComputerUseSettings.FastEffort(agent, model, snapshot);
        return
        [
            new Choice(fast is null ? "Effort par défaut" : $"Rapide ({ChatableAgentConfig.FormatEffortLabel(fast)})", null),
            .. CtoAgentChoices.Efforts(agent, model, snapshot).Select(Effort)
        ];
    }

    private static Choice Effort(string effort) => new(ChatableAgentConfig.FormatEffortLabel(effort), effort);

    private static IEnumerable<Choice> Offered(ChatableAgentConfigSnapshot? snapshot) =>
        (snapshot?.AvailableModels ?? [])
        .DistinctBy(static option => option.Id, StringComparer.OrdinalIgnoreCase)
        .Select(static option => new Choice(option.Label, option.Id));

    private static Choice[] Unlisted(ChatableAgentConfigSnapshot? snapshot, string? selected) =>
        selected is null || snapshot?.Option(selected) is not null ? [] : [new Choice(selected, selected)];
}
