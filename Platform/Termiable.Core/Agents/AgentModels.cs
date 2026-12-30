using System.Text.Json;
using System.Text.Json.Serialization;

namespace Termiable.Core.Agents;

[JsonConverter(typeof(SessionAgentKindJsonConverter))]
public enum SessionAgentKind
{
    Codex,
    Claude,
    Agy,
    OpenCode,
    Pi
}

public sealed class SessionAgentKindJsonConverter : JsonConverter<SessionAgentKind>
{
    public override SessionAgentKind Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        var raw = reader.GetString();
        if (SessionAgentKindExtensions.TryParse(raw, out var kind))
            return kind;
        throw new JsonException($"Unknown session agent kind: '{raw}'.");
    }

    public override void Write(Utf8JsonWriter writer, SessionAgentKind value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.ToSlug());
}

public static class SessionAgentKindExtensions
{
    public static IReadOnlyList<SessionAgentKind> All { get; } =
    [
        SessionAgentKind.Codex,
        SessionAgentKind.Claude,
        SessionAgentKind.Agy,
        SessionAgentKind.OpenCode,
        SessionAgentKind.Pi
    ];

    /// <summary>The agents whose account reports a quota.</summary>
    public static IReadOnlyList<SessionAgentKind> UsageProviders { get; } =
    [
        SessionAgentKind.Codex,
        SessionAgentKind.Claude,
        SessionAgentKind.Agy
    ];

    public static bool TryParse(string? raw, out SessionAgentKind kind)
    {
        switch (raw?.Trim().ToLowerInvariant())
        {
            case "codex":
            case "codex-cli":
                kind = SessionAgentKind.Codex;
                return true;
            case "claude":
            case "claude-code":
                kind = SessionAgentKind.Claude;
                return true;
            case "agy":
            case "antigravity":
            case "antigravity-cli":
                kind = SessionAgentKind.Agy;
                return true;
            case "opencode":
                kind = SessionAgentKind.OpenCode;
                return true;
            case "pi":
            case "pi-coding-agent":
                kind = SessionAgentKind.Pi;
                return true;
            default:
                kind = default;
                return false;
        }
    }

    public static SessionAgentKind? ParseOrNull(string? raw) =>
        TryParse(raw, out var kind) ? kind : null;

    public static SessionAgentKind Parse(string? raw, SessionAgentKind fallback = SessionAgentKind.Codex) =>
        TryParse(raw, out var kind) ? kind : fallback;

    public static string ToSlug(this SessionAgentKind kind) => kind switch
    {
        SessionAgentKind.Codex => "codex",
        SessionAgentKind.Claude => "claude",
        SessionAgentKind.Agy => "agy",
        SessionAgentKind.OpenCode => "opencode",
        SessionAgentKind.Pi => "pi",
        _ => "codex"
    };

    public static string ToProgramApplication(this SessionAgentKind kind) => kind switch
    {
        SessionAgentKind.Codex => "codex",
        SessionAgentKind.Claude => "claude",
        SessionAgentKind.Agy => "antigravity",
        SessionAgentKind.OpenCode => "opencode",
        SessionAgentKind.Pi => "pi",
        _ => "codex"
    };

    public static string ToDisplayName(this SessionAgentKind kind) => kind switch
    {
        SessionAgentKind.Codex => "Codex",
        SessionAgentKind.Claude => "Claude",
        SessionAgentKind.Agy => "AGY",
        SessionAgentKind.OpenCode => "OpenCode",
        SessionAgentKind.Pi => "Pi",
        _ => "Codex"
    };
}

[JsonConverter(typeof(JsonStringEnumConverter<AgentProgramState>))]
public enum AgentProgramState
{
    Idle,
    Working,
    Blocked,
    Done,
    Error,
    Approval
}

public static class AgentProgramStateExtensions
{
    public static AgentProgramState Parse(string? raw, bool needsApproval = false)
    {
        if (needsApproval)
            return AgentProgramState.Approval;

        return raw?.Trim().ToLowerInvariant() switch
        {
            "approval" or "needs_approval" or "action_required" => AgentProgramState.Approval,
            "working" or "running" or "busy" or "active" or "thinking" => AgentProgramState.Working,
            "blocked" or "waiting" or "input" or "prompt" => AgentProgramState.Blocked,
            "done" or "finished" or "completed" or "complete" => AgentProgramState.Done,
            "error" or "failed" or "failure" => AgentProgramState.Error,
            _ => AgentProgramState.Idle
        };
    }

    public static string ToSlug(this AgentProgramState state) => state switch
    {
        AgentProgramState.Working => "working",
        AgentProgramState.Blocked => "blocked",
        AgentProgramState.Done => "done",
        AgentProgramState.Error => "error",
        AgentProgramState.Approval => "approval",
        _ => "idle"
    };

    public static string ToStatusLabel(this AgentProgramState state) => state switch
    {
        AgentProgramState.Approval => "Action à valider",
        AgentProgramState.Blocked => "En attente d’une réponse",
        AgentProgramState.Error => "Erreur",
        AgentProgramState.Done => "Terminé",
        AgentProgramState.Working => "En cours",
        _ => "Inactif"
    };

    public static int SortPriority(this AgentProgramState state) => state switch
    {
        AgentProgramState.Approval => 0,
        AgentProgramState.Blocked => 1,
        AgentProgramState.Error => 2,
        AgentProgramState.Done => 3,
        AgentProgramState.Working => 4,
        _ => 5
    };

    public static bool IsWaiting(this AgentProgramState state) => state is
        AgentProgramState.Approval or
        AgentProgramState.Blocked or
        AgentProgramState.Error or
        AgentProgramState.Done;
}

public sealed record AgentUsageWindow(
    string Label,
    int UsedPercent,
    int RemainingPercent,
    DateTimeOffset? ResetsAt)
{
    public bool IsCurrent(DateTimeOffset now) => !ResetsAt.HasValue || ResetsAt.Value > now;
}

public sealed record AgentUsageGroup(
    string Name,
    IReadOnlyList<AgentUsageWindow> Windows);

public sealed record AgentUsageSnapshot(
    SessionAgentKind Agent,
    int RemainingPercent,
    IReadOnlyList<AgentUsageGroup> Groups,
    DateTimeOffset UpdatedAt,
    string? ErrorMessage,
    bool NeedsSignIn)
{
    private static readonly TimeSpan FreshnessHorizon = TimeSpan.FromMinutes(15);

    [JsonIgnore]
    public bool IsSuccess => ErrorMessage is null && !NeedsSignIn && Groups.Count > 0;

    public bool IsFresh(DateTimeOffset now) => (now - UpdatedAt) < FreshnessHorizon;

    public IReadOnlyList<AgentUsageWindow> CurrentWindows(DateTimeOffset now)
    {
        if (!IsFresh(now))
            return [];
        return Groups.SelectMany(group => group.Windows).Where(window => window.IsCurrent(now)).ToArray();
    }

    public int? CurrentRemainingPercent(DateTimeOffset now)
    {
        var active = CurrentWindows(now);
        return active.Count == 0 ? null : active.Min(window => window.RemainingPercent);
    }
}

public sealed record LiveAgentEntry(
    string Key,
    SessionAgentKind Agent,
    AgentProgramState State,
    Guid SessionId,
    Guid? PaneId,
    Guid? ChatableTabId,
    Guid? ProjectId,
    string ProjectName,
    string ConversationTitle,
    Guid? ConnectionId,
    string? Distribution,
    DateTimeOffset ActivitySince,
    bool IsChatable,
    bool IsCtoWorker = false,
    Guid? CtoWorkerId = null,
    Guid? CtoTabId = null);
