using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Choice = Mimpli.Windows.ChoiceBox.Choice;

namespace Mimpli.Windows.Cto;

/// <summary>What the agent, model and effort menus of the CTO settings offer.</summary>
internal static class CtoChoices
{
    internal static Choice Agent(ChatableAgentKind agent) => new(agent.DisplayTitle(), agent.ToWireName());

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

    /// <summary>A level of the grid always names its model; the default one only shows while nothing better is known.</summary>
    internal static List<Choice> LevelModels(ChatableAgentConfigSnapshot? snapshot, string? selected) =>
    [
        .. selected is null ? [new Choice("Modèle par défaut", null)] : Unlisted(snapshot, selected),
        .. Offered(snapshot)
    ];

    internal static List<Choice> LevelEfforts(CtoWorkerProfile profile, ChatableAgentConfigSnapshot? snapshot) =>
        [.. CtoAgentChoices.Efforts(profile.Agent, profile.Model, snapshot).Select(Effort)];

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
