using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace Termiable.Core.Cto;

/// <summary>Columns of the Factory Studio board, in their order.</summary>
public enum CtoKanbanColumn
{
    Ideas,
    Todo,
    InProgress,
    Review,
    Merge,
    Done,
    Rejected
}

public enum CtoKanbanPriority
{
    Low,
    Medium,
    High,
    Urgent
}

public static class CtoKanbanWire
{
    internal static readonly JsonSerializerOptions TicketJson = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower, allowIntegerValues: false) }
    };

    public static string ToWireName(this CtoKanbanColumn column) => JsonNamingPolicy.SnakeCaseLower.ConvertName(column.ToString());

    public static string ToWireName(this CtoKanbanPriority priority) => priority.ToString().ToLowerInvariant();

    public static bool IsClosed(this CtoKanbanColumn column) => column is CtoKanbanColumn.Done or CtoKanbanColumn.Rejected;

    /// <summary>Name of the level in Factory Studio, which routes a ticket to the station of the same level.</summary>
    public static string ToKanbanName(this CtoTaskComplexity level) => level == CtoTaskComplexity.Complex ? "complexe" : level.ToKey();

    public static CtoKanbanColumn? ParseColumn(string? name) => Find<CtoKanbanColumn>(name, ToWireName);

    public static CtoKanbanPriority? ParsePriority(string? name) => Find<CtoKanbanPriority>(name, ToWireName);

    public static CtoTaskComplexity? ParseLevel(string? name) => Find<CtoTaskComplexity>(name?.ToLowerInvariant(), ToKanbanName);

    private static T? Find<T>(string? name, Func<T, string> wireName) where T : struct, Enum
    {
        foreach (var value in Enum.GetValues<T>())
            if (wireName(value) == name) return value;
        return null;
    }
}

public sealed record CtoKanbanReply(string Author, string Text, string? CreatedAt = null);

/// <summary>
/// A ticket as Factory Studio returns it, without the fields holding their default value.
/// Mirrors <c>Sources/ChatableModule/CTOKanbanTicket.swift</c>.
/// </summary>
public sealed record CtoKanbanTicket
{
    public required Guid Id { get; init; }
    public required string Title { get; init; }
    public string Description { get; init => field = value ?? ""; } = "";
    [JsonPropertyName("status")]
    public required CtoKanbanColumn Column { get; init; }
    public CtoKanbanPriority Priority { get; init; } = CtoKanbanPriority.Medium;
    public IReadOnlyList<string> Tags { get; init => field = value ?? []; } = [];
    public string? ProjectName { get; init; }
    public string? ProjectPath { get; init; }
    public string? Progress { get; init; }
    public IReadOnlyList<string> PrUrls { get; init => field = value ?? []; } = [];
    public string? Branch { get; init; }
    public string? ActiveRunId { get; init; }
    public bool Paused { get; init; }
    public bool NeedsAttention { get; init; }
    public string? Error { get; init; }
    public IReadOnlyList<CtoKanbanReply> Replies { get; init => field = value ?? []; } = [];
    public string? UpdatedAt { get; init; }

    /// <summary>Stored by Factory Studio as a <c>niveau:&lt;level&gt;</c> tag.</summary>
    [JsonIgnore]
    public CtoTaskComplexity? Level => Tags
        .Where(static tag => tag.StartsWith("niveau:", StringComparison.OrdinalIgnoreCase))
        .Select(static tag => CtoKanbanWire.ParseLevel(tag[7..]))
        .FirstOrDefault(static level => level is not null);

    [JsonIgnore]
    public bool IsBlocked => !Column.IsClosed() && (NeedsAttention || !string.IsNullOrEmpty(Error));

    public JsonObject ToControlObject()
    {
        var result = new JsonObject
        {
            ["ticket_id"] = Id.ToString("D"),
            ["title"] = Title,
            ["column"] = Column.ToWireName(),
            ["priority"] = Priority.ToWireName(),
            ["needs_attention"] = IsBlocked
        };
        if (Level is { } level) result["level"] = level.ToKanbanName();
        if (ProjectName is not null) result["project"] = ProjectName;
        if (Progress is not null) result["progress"] = Progress;
        if (Error is not null) result["error"] = Error;
        if (Branch is not null) result["branch"] = Branch;
        if (PrUrls.Count > 0) result["pull_requests"] = JsonSerializer.SerializeToNode(PrUrls);
        if (Paused) result["paused"] = true;
        if (ActiveRunId is not null) result["run_id"] = ActiveRunId;
        if (UpdatedAt is not null) result["updated_at"] = UpdatedAt;
        return result;
    }
}

public sealed record CtoKanbanTrigger(string? KanbanEvent, string? KanbanColumn, string? KanbanLevel);

/// <summary>An agent of the canvas that starts by itself on a Kanban event.</summary>
public sealed record CtoKanbanListener(string AgentName, bool Enabled, IReadOnlyList<CtoKanbanTrigger> Triggers)
{
    public bool Takes(CtoKanbanColumn column, CtoTaskComplexity? level) => Enabled && Triggers.Any(trigger =>
        trigger.KanbanEvent == "column_entered" && trigger.KanbanColumn == column.ToWireName()
        && (trigger.KanbanLevel is null || trigger.KanbanLevel == level?.ToKanbanName()));
}

/// <summary>One process started by Factory Studio for a ticket.</summary>
public sealed record CtoKanbanExecution(
    string RunId, string AgentName, string Status, string? StartedAt, string? FinishedAt, int? ExitCode,
    string? WorktreePath, string? WorkingDirectory, string? Logs);

public sealed record CtoKanbanBoard(IReadOnlyList<CtoKanbanTicket> Tickets, bool IsPaused);
