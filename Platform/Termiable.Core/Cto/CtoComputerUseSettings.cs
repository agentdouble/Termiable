using System.Text.Json.Serialization;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

using Snapshots = IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>;

[JsonConverter(typeof(JsonStringEnumConverter<CtoComputerUseStrategy>))]
public enum CtoComputerUseStrategy
{
    FastDefault,
    SameAsCto,
    Custom
}

/// <summary>
/// Agent, model and effort of the workers that drive the screen.
/// Mirrors <c>Sources/ChatableModule/CTOComputerUseSettings.swift</c>.
/// </summary>
public sealed class CtoComputerUseSettings
{
    private static readonly string[] FastHints = ["terra", "flash-lite", "flash_lite", "haiku", "flash", "nano", "mini", "luna", "-low"];

    public CtoComputerUseStrategy Strategy { get; set; } = CtoComputerUseStrategy.FastDefault;
    public ChatableAgentKind? Agent { get; set; }
    public Dictionary<string, string> Models { get; set; } = [];
    public Dictionary<string, string> Efforts { get; set; } = [];

    [JsonIgnore]
    public bool UsesDedicatedFastModel => Strategy != CtoComputerUseStrategy.SameAsCto;

    public string? GetModel(ChatableAgentKind agent) => CtoAgentChoices.Clean(Models.GetValueOrDefault(agent.ToWireName()));

    public string? GetEffort(ChatableAgentKind agent) => CtoAgentChoices.Clean(Efforts.GetValueOrDefault(agent.ToWireName()));

    /// <summary>Keeps the recorded effort only when the newly chosen model accepts it.</summary>
    public void SetModel(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot)
    {
        Record(Models, agent, model);
        SetEffort(agent, CtoAgentChoices.AcceptedEffort(agent, EffectiveModel(agent, snapshot), GetEffort(agent), snapshot));
    }

    public void SetEffort(ChatableAgentKind agent, string? effort) => Record(Efforts, agent, effort);

    public string? EffectiveModel(ChatableAgentKind agent, ChatableAgentConfigSnapshot? snapshot) =>
        GetModel(agent) ?? FastModel(agent, snapshot);

    /// <summary>The lightest model <paramref name="agent"/> offers.</summary>
    public static string? FastModel(ChatableAgentKind agent, ChatableAgentConfigSnapshot? snapshot)
    {
        var preferred = CtoWorkerSettings.Preferred(agent, CtoTaskComplexity.Simple).Model;
        // Claude's « haiku » alias is always built in; other agents wait for their discovered list.
        if (snapshot?.HasModelCatalog != true)
            return agent == ChatableAgentKind.Claude ? preferred : null;
        if (agent == ChatableAgentKind.Codex && snapshot.Option("gpt-6.1-terra") is { } terra)
            return terra.Id;
        return snapshot.Option(preferred)?.Id
               ?? FastHints
                   .Select(hint => snapshot.AvailableModels.FirstOrDefault(option =>
                       option.Id.Contains(hint, StringComparison.OrdinalIgnoreCase) ||
                       option.Label.Contains(hint, StringComparison.OrdinalIgnoreCase))?.Id)
                   .FirstOrDefault(static id => id is not null)
               ?? snapshot.FallbackModel;
    }

    public static string? FastEffort(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot) =>
        CtoAgentChoices.CompatibleEffort(agent, model, null, CtoTaskComplexity.Simple, snapshot);

    public CtoWorkerLaunch Resolve(
        ChatableAgentKind orchestrator,
        string? orchestratorModel = null,
        string? orchestratorEffort = null,
        Snapshots? snapshots = null)
    {
        var known = snapshots ?? CtoAgentChoices.Unknown;
        var custom = Strategy == CtoComputerUseStrategy.Custom && Agent is not null;
        var wanted = custom ? Agent!.Value : orchestrator;
        if (!CtoAgentChoices.IsAvailable(wanted, known))
        {
            var other = CtoAgentChoices.Replacement(wanted, known, orchestrator);
            if (other != wanted)
            {
                return Fast(other, known) with
                {
                    Notice = $"{wanted.DisplayTitle()} n’est pas disponible : {other.DisplayTitle()} le remplace."
                };
            }
        }
        if (Strategy == CtoComputerUseStrategy.SameAsCto)
            return CtoAgentChoices.Validate(orchestrator, orchestratorModel, orchestratorEffort, known);
        if (!custom || GetModel(wanted) is { } model && CtoAgentChoices.IsMissing(model, wanted, known))
            return Fast(wanted, known);

        var snapshot = known.GetValueOrDefault(wanted);
        var launch = CtoAgentChoices.Validate(wanted, EffectiveModel(wanted, snapshot), GetEffort(wanted), known);
        return launch.Effort is null ? launch with { Effort = FastEffort(wanted, launch.Model, snapshot) } : launch;
    }

    private static CtoWorkerLaunch Fast(ChatableAgentKind agent, Snapshots snapshots)
    {
        var snapshot = snapshots.GetValueOrDefault(agent);
        var model = FastModel(agent, snapshot);
        return new CtoWorkerLaunch(agent, model, FastEffort(agent, model, snapshot));
    }

    private static void Record(Dictionary<string, string> values, ChatableAgentKind agent, string? value)
    {
        if (CtoAgentChoices.Clean(value) is { } cleaned) values[agent.ToWireName()] = cleaned;
        else values.Remove(agent.ToWireName());
    }
}
