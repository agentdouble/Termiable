using System.Text.Json.Serialization;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

[JsonConverter(typeof(JsonStringEnumConverter<CtoTaskComplexity>))]
public enum CtoTaskComplexity
{
    Simple,
    Standard,
    Complex
}

public static class CtoTaskComplexityExtensions
{
    public static IReadOnlyList<CtoTaskComplexity> All { get; } =
    [
        CtoTaskComplexity.Simple,
        CtoTaskComplexity.Standard,
        CtoTaskComplexity.Complex
    ];

    public static string ToTitle(this CtoTaskComplexity c) => c switch
    {
        CtoTaskComplexity.Simple => "Simple",
        CtoTaskComplexity.Standard => "Standard",
        _ => "Complexe"
    };

    public static string ToGuidance(this CtoTaskComplexity c) => c switch
    {
        CtoTaskComplexity.Simple => "recherche, lecture, renommage, petite correction localisée",
        CtoTaskComplexity.Standard => "fonctionnalité ou correction courante, tests, quelques fichiers",
        _ => "architecture, refonte, bug difficile, concurrence, sécurité, nombreux fichiers"
    };

    public static string ToKey(this CtoTaskComplexity c) => c switch
    {
        CtoTaskComplexity.Simple => "simple",
        CtoTaskComplexity.Standard => "standard",
        _ => "complex"
    };
}

public sealed class CtoWorkerProfileChoice
{
    public ChatableAgentKind Agent { get; set; } = ChatableAgentKind.Agy;
    public string Model { get; set; } = "";
    public string? Effort { get; set; }
}

public sealed record CtoWorkerProfile(
    CtoTaskComplexity Complexity,
    ChatableAgentKind Agent,
    string? Model,
    string? Effort);

public sealed record CtoWorkerLaunch(
    ChatableAgentKind Agent,
    string? Model,
    string? Effort,
    string? Notice = null);

public sealed class CtoWorkerSettings
{
    public ChatableAgentKind? Agent { get; set; }
    public bool IsDynamic { get; set; }
    public Dictionary<string, string> Models { get; set; } = [];
    public Dictionary<string, string> Efforts { get; set; } = [];
    public Dictionary<string, CtoWorkerProfileChoice> Grid { get; set; } = [];

    public string? GetModel(ChatableAgentKind agent) =>
        Models.TryGetValue(agent.ToWireName(), out var m) && !string.IsNullOrWhiteSpace(m) ? m.Trim() : null;

    public string? GetEffort(ChatableAgentKind agent) =>
        Efforts.TryGetValue(agent.ToWireName(), out var e) && !string.IsNullOrWhiteSpace(e) ? e.Trim() : null;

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
        _ => new(level, agent, "gpt-6.3-astra", "high")
    };

    public IReadOnlyList<CtoWorkerProfile> ResolveProfiles(ChatableAgentKind orchestrator)
    {
        var baseAgent = Agent ?? orchestrator;
        return CtoTaskComplexityExtensions.All.Select(level =>
        {
            if (Grid.TryGetValue(level.ToKey(), out var choice) && !string.IsNullOrWhiteSpace(choice.Model))
                return new CtoWorkerProfile(level, choice.Agent, choice.Model.Trim(), string.IsNullOrWhiteSpace(choice.Effort) ? null : choice.Effort.Trim());
            return Preferred(baseAgent, level);
        }).ToArray();
    }

    public CtoWorkerLaunch ResolveLaunch(
        ChatableAgentKind orchestrator,
        ChatableAgentKind? requestedAgent,
        string? requestedModel,
        string? requestedEffort)
    {
        if (IsDynamic)
        {
            var profiles = ResolveProfiles(orchestrator);
            var cleanModel = string.IsNullOrWhiteSpace(requestedModel) ? null : requestedModel.Trim();
            var cleanEffort = string.IsNullOrWhiteSpace(requestedEffort) ? null : requestedEffort.Trim();

            if (cleanModel is not null)
            {
                var matched = profiles.FirstOrDefault(p =>
                    string.Equals(p.Model, cleanModel, StringComparison.OrdinalIgnoreCase) &&
                    (!requestedAgent.HasValue || p.Agent == requestedAgent.Value));
                if (matched is not null)
                    return new CtoWorkerLaunch(matched.Agent, matched.Model, cleanEffort ?? matched.Effort);
            }

            var standard = profiles.First(p => p.Complexity == CtoTaskComplexity.Standard);
            return new CtoWorkerLaunch(
                requestedAgent ?? standard.Agent,
                cleanModel ?? standard.Model,
                cleanEffort ?? standard.Effort);
        }

        if (Agent is { } fixedAgent)
        {
            return new CtoWorkerLaunch(fixedAgent, GetModel(fixedAgent), GetEffort(fixedAgent));
        }

        var chosen = requestedAgent ?? orchestrator;
        return new CtoWorkerLaunch(
            chosen,
            string.IsNullOrWhiteSpace(requestedModel) ? GetModel(chosen) : requestedModel.Trim(),
            string.IsNullOrWhiteSpace(requestedEffort) ? GetEffort(chosen) : requestedEffort.Trim());
    }
}

[JsonConverter(typeof(JsonStringEnumConverter<CtoComputerUseStrategy>))]
public enum CtoComputerUseStrategy
{
    FastDefault,
    SameAsCto,
    Custom
}

public sealed class CtoComputerUseSettings
{
    public CtoComputerUseStrategy Strategy { get; set; } = CtoComputerUseStrategy.FastDefault;
    public ChatableAgentKind? Agent { get; set; }
    public Dictionary<string, string> Models { get; set; } = [];
    public Dictionary<string, string> Efforts { get; set; } = [];

    [JsonIgnore]
    public bool UsesDedicatedFastModel => Strategy != CtoComputerUseStrategy.SameAsCto;

    public CtoWorkerLaunch Resolve(
        ChatableAgentKind orchestrator,
        string? orchestratorModel = null,
        string? orchestratorEffort = null)
    {
        return Strategy switch
        {
            CtoComputerUseStrategy.SameAsCto =>
                new CtoWorkerLaunch(orchestrator, orchestratorModel, orchestratorEffort),

            CtoComputerUseStrategy.Custom => ResolveCustom(orchestrator),

            _ => ResolveFast(orchestrator)
        };
    }

    private CtoWorkerLaunch ResolveFast(ChatableAgentKind agent)
    {
        var pref = CtoWorkerSettings.Preferred(agent, CtoTaskComplexity.Simple);
        return new CtoWorkerLaunch(agent, pref.Model, pref.Effort);
    }

    private CtoWorkerLaunch ResolveCustom(ChatableAgentKind orchestrator)
    {
        var chosen = Agent ?? orchestrator;
        var pref = CtoWorkerSettings.Preferred(chosen, CtoTaskComplexity.Simple);
        var model = Models.TryGetValue(chosen.ToWireName(), out var m) && !string.IsNullOrWhiteSpace(m)
            ? m.Trim()
            : pref.Model;
        var effort = Efforts.TryGetValue(chosen.ToWireName(), out var e) && !string.IsNullOrWhiteSpace(e)
            ? e.Trim()
            : pref.Effort;
        return new CtoWorkerLaunch(chosen, model, effort);
    }
}
