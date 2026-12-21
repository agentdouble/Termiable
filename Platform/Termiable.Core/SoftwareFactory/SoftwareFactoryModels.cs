using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Termiable.Core.SoftwareFactory;

public enum SoftwareFactoryErrorKind
{
    BinaryNotFound,
    RpcFailed,
    DecodingFailed
}

public sealed class SoftwareFactoryException : Exception
{
    public SoftwareFactoryErrorKind Kind { get; }

    public SoftwareFactoryException(SoftwareFactoryErrorKind kind, string message, Exception? innerException = null)
        : base(message, innerException)
    {
        Kind = kind;
    }
}

public static class SoftwareFactoryFormat
{
    public static string FormatCompactTokens(long tokens)
    {
        var abs = Math.Abs(tokens);
        if (abs >= 1_000_000_000L)
            return string.Create(CultureInfo.InvariantCulture, $"{tokens / 1_000_000_000.0:F1}B");
        if (abs >= 1_000_000L)
            return string.Create(CultureInfo.InvariantCulture, $"{tokens / 1_000_000.0:F1}M");
        if (abs >= 10_000L)
            return string.Create(CultureInfo.InvariantCulture, $"{tokens / 1_000.0:F0}k");
        if (abs >= 1_000L)
            return string.Create(CultureInfo.InvariantCulture, $"{tokens / 1_000.0:F1}k");
        return tokens.ToString(CultureInfo.InvariantCulture);
    }

    public static string FormatUsd(double costUsd)
    {
        if (!double.IsFinite(costUsd) || Math.Abs(costUsd) < 0.00005)
            return "$0.00";
        if (Math.Abs(costUsd) < 0.01)
            return string.Create(CultureInfo.InvariantCulture, $"${costUsd:F4}");
        return string.Create(CultureInfo.InvariantCulture, $"${costUsd:F2}");
    }
}

public sealed record SFRpcEnvelope<T>(
    [property: JsonPropertyName("ok")] bool Ok,
    [property: JsonPropertyName("schema_version")] int? SchemaVersion,
    [property: JsonPropertyName("method")] string? Method,
    [property: JsonPropertyName("data")] T? Data,
    [property: JsonPropertyName("error")] string? Error);

public sealed record SFVersionInfo(string Commit = "", string Branch = "", string Repo = "")
{
    public static SFVersionInfo FromJson(JsonElement el) =>
        el.ValueKind != JsonValueKind.Object
            ? new SFVersionInfo()
            : new SFVersionInfo(
                Commit: SFJson.Str(el, "commit"),
                Branch: SFJson.Str(el, "branch"),
                Repo: SFJson.Str(el, "repo"));
}

public sealed record SFServiceStatus(
    bool Enabled = false,
    bool Loaded = false,
    bool PlistInstalled = false,
    string Plist = "",
    string KanbanFile = "",
    int LinkedJobs = 0,
    int Tickets = 0,
    bool PausedAll = false,
    IReadOnlyList<string>? PausedProjects = null,
    bool AutoMergeAll = false,
    IReadOnlyList<string>? AutoMergeProjects = null,
    string ErrorLogTail = "")
{
    public IReadOnlyList<string> EffectivePausedProjects => PausedProjects ?? [];
    public IReadOnlyList<string> EffectiveAutoMergeProjects => AutoMergeProjects ?? [];

    public static SFServiceStatus FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return new SFServiceStatus();
        return new SFServiceStatus(
            Enabled: SFJson.Bool(el, "enabled"),
            Loaded: SFJson.Bool(el, "loaded"),
            PlistInstalled: SFJson.Bool(el, "plist_installed"),
            Plist: SFJson.Str(el, "plist"),
            KanbanFile: SFJson.Str(el, "kanban_file"),
            LinkedJobs: SFJson.Int(el, "linked_jobs"),
            Tickets: SFJson.Int(el, "tickets"),
            PausedAll: SFJson.Bool(el, "paused_all"),
            PausedProjects: SFJson.StrList(el, "paused_projects"),
            AutoMergeAll: SFJson.Bool(el, "auto_merge_all"),
            AutoMergeProjects: SFJson.StrList(el, "auto_merge_projects"),
            ErrorLogTail: SFJson.Str(el, "error_log_tail"));
    }
}

public sealed record SFAllocation(
    int Tasks = 2,
    int TasksPerProject = 0,
    int Workers = 2,
    int Unblockers = 1,
    int TasksRunning = 0,
    int UnblockersRunning = 0)
{
    public static readonly SFAllocation Default = new();

    public static SFAllocation FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return Default;
        return new SFAllocation(
            Tasks: SFJson.Int(el, "tasks", 2),
            TasksPerProject: SFJson.Int(el, "tasks_per_project", 0),
            Workers: SFJson.Int(el, "workers", 2),
            Unblockers: SFJson.Int(el, "unblockers", 1),
            TasksRunning: SFJson.Int(el, "tasks_running", 0),
            UnblockersRunning: SFJson.Int(el, "unblockers_running", 0));
    }
}

public sealed record SFUnblockPolicy(
    bool Enabled = false,
    bool AutoFixSf = true,
    int MaxAttemptsPerJob = 2,
    int CooldownSeconds = 120,
    int MaxParallel = 1,
    string SfRepo = "")
{
    public static SFUnblockPolicy FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return new SFUnblockPolicy();
        return new SFUnblockPolicy(
            Enabled: SFJson.Bool(el, "enabled", false),
            AutoFixSf: SFJson.Bool(el, "auto_fix_sf", true),
            MaxAttemptsPerJob: SFJson.Int(el, "max_attempts_per_job", 2),
            CooldownSeconds: SFJson.Int(el, "cooldown_seconds", 120),
            MaxParallel: SFJson.Int(el, "max_parallel", 1),
            SfRepo: SFJson.Str(el, "sf_repo"));
    }
}

public sealed record SFProjectIdeasState(
    bool Enabled = false,
    int MaxIdeas = 4,
    string Guidance = "")
{
    public static SFProjectIdeasState FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return new SFProjectIdeasState();
        return new SFProjectIdeasState(
            Enabled: SFJson.Bool(el, "enabled", false),
            MaxIdeas: SFJson.Int(el, "max_ideas", 4),
            Guidance: SFJson.Str(el, "guidance"));
    }
}

public sealed record SFProjectSummary(
    string Name,
    string Repo = "",
    string Branch = "dev",
    IReadOnlyList<string>? AvailableBranches = null,
    SFProjectIdeasState? Ideas = null,
    bool BugHunt = false,
    bool WebHealth = true,
    bool AutoMerge = false,
    bool AutoMergeExplicit = false,
    bool FullAuto = false,
    bool Paused = false,
    bool PausedExplicit = false,
    bool DesignConfigured = false,
    int JobsTotal = 0,
    int JobsActive = 0,
    int BugsOpen = 0,
    int MemoryJourneys = 0)
{
    public IReadOnlyList<string> EffectiveAvailableBranches =>
        AvailableBranches is { Count: > 0 } list ? list : [Branch];

    public SFProjectIdeasState EffectiveIdeas => Ideas ?? new SFProjectIdeasState();

    public static SFProjectSummary FromJson(JsonElement el)
    {
        var branchRaw = SFJson.Str(el, "branch").Trim();
        var branch = branchRaw.Length == 0 ? "dev" : branchRaw;
        var branches = SFJson.StrList(el, "available_branches");
        if (branches.Count == 0)
            branches = [branch];

        var ideas = el.TryGetProperty("ideas", out var ideasEl)
            ? SFProjectIdeasState.FromJson(ideasEl)
            : new SFProjectIdeasState();

        return new SFProjectSummary(
            Name: SFJson.Str(el, "name"),
            Repo: SFJson.Str(el, "repo"),
            Branch: branch,
            AvailableBranches: branches,
            Ideas: ideas,
            BugHunt: SFJson.Bool(el, "bug_hunt", false),
            WebHealth: SFJson.Bool(el, "web_health", true),
            AutoMerge: SFJson.Bool(el, "auto_merge", false),
            AutoMergeExplicit: SFJson.Bool(el, "auto_merge_explicit", false),
            FullAuto: SFJson.Bool(el, "full_auto", false),
            Paused: SFJson.Bool(el, "paused", false),
            PausedExplicit: SFJson.Bool(el, "paused_explicit", false),
            DesignConfigured: SFJson.Bool(el, "design_configured", false),
            JobsTotal: SFJson.Int(el, "jobs_total"),
            JobsActive: SFJson.Int(el, "jobs_active"),
            BugsOpen: SFJson.Int(el, "bugs_open"),
            MemoryJourneys: SFJson.Int(el, "memory_journeys"));
    }
}

public sealed record SFJobSummary(
    string Id,
    string Project,
    string Source = "",
    string State = "unknown",
    int Attempt = 0,
    string Title = "",
    string RequestPreview = "",
    string Candidate = "",
    string Feedback = "",
    bool IsLive = false,
    bool Paused = false,
    IReadOnlyList<string>? PrUrls = null,
    string LastEventKind = "",
    string LastEventTime = "",
    double CostUsd = 0.0,
    long TotalTokens = 0)
{
    public IReadOnlyList<string> EffectivePrUrls => PrUrls ?? [];

    public static SFJobSummary FromJson(JsonElement el) => new(
        Id: SFJson.Str(el, "id"),
        Project: SFJson.Str(el, "project"),
        Source: SFJson.Str(el, "source"),
        State: SFJson.Str(el, "state", "unknown"),
        Attempt: SFJson.Int(el, "attempt"),
        Title: SFJson.Str(el, "title"),
        RequestPreview: SFJson.Str(el, "request_preview"),
        Candidate: SFJson.Str(el, "candidate"),
        Feedback: SFJson.Str(el, "feedback"),
        IsLive: SFJson.Bool(el, "is_live"),
        Paused: SFJson.Bool(el, "paused"),
        PrUrls: SFJson.StrList(el, "pr_urls"),
        LastEventKind: SFJson.Str(el, "last_event_kind"),
        LastEventTime: SFJson.Str(el, "last_event_time"),
        CostUsd: SFJson.Double(el, "cost_usd"),
        TotalTokens: SFJson.Long(el, "total_tokens"));
}

public sealed record SFMergeQueueEntry(
    int Seq,
    string Slug,
    int Number,
    string Title,
    string Head,
    string Mode,
    string Provider,
    string Project,
    string State,
    string Detail)
{
    public static SFMergeQueueEntry FromJson(JsonElement el) => new(
        Seq: SFJson.Int(el, "seq"),
        Slug: SFJson.Str(el, "slug"),
        Number: SFJson.Int(el, "number"),
        Title: SFJson.Str(el, "title"),
        Head: SFJson.Str(el, "head"),
        Mode: SFJson.Str(el, "mode"),
        Provider: SFJson.Str(el, "provider"),
        Project: SFJson.Str(el, "project"),
        State: SFJson.Str(el, "state"),
        Detail: SFJson.Str(el, "detail"));
}

public sealed record SFUnblockRunItem(
    string Id,
    string JobId,
    string Project = "",
    string State = "",
    string Category = "",
    string Action = "",
    string Summary = "",
    string SfCommit = "",
    string SfBranch = "",
    string Error = "",
    string CreatedAt = "")
{
    public static SFUnblockRunItem FromJson(JsonElement el) => new(
        Id: SFJson.Str(el, "id"),
        JobId: SFJson.Str(el, "job_id"),
        Project: SFJson.Str(el, "project"),
        State: SFJson.Str(el, "state"),
        Category: SFJson.Str(el, "category"),
        Action: SFJson.Str(el, "action"),
        Summary: SFJson.Str(el, "summary"),
        SfCommit: SFJson.Str(el, "sf_commit"),
        SfBranch: SFJson.Str(el, "sf_branch"),
        Error: SFJson.Str(el, "error"),
        CreatedAt: SFJson.Str(el, "created_at"));
}

public sealed record SFQARunItem(
    string Id,
    string Project,
    string Rev = "dev",
    string Sha = "",
    string State = "",
    string Summary = "",
    string CreatedAt = "",
    string ReportPath = "")
{
    public static SFQARunItem FromJson(JsonElement el) => new(
        Id: SFJson.Str(el, "id"),
        Project: SFJson.Str(el, "project"),
        Rev: SFJson.Str(el, "rev"),
        Sha: SFJson.Str(el, "sha"),
        State: SFJson.Str(el, "state"),
        Summary: SFJson.Str(el, "summary"),
        CreatedAt: SFJson.Str(el, "created_at"),
        ReportPath: SFJson.Str(el, "report_path"));
}

public sealed record SFBugItem(
    string Id,
    string Project,
    string Source = "human",
    string Severity = "high",
    string Category = "logic",
    string Title = "",
    string Observed = "",
    string Expected = "",
    string File = "",
    bool Escaped = true,
    string Status = "open",
    string JobId = "",
    string Guardrail = "",
    string CreatedAt = "")
{
    public static SFBugItem FromJson(JsonElement el) => new(
        Id: SFJson.Str(el, "id"),
        Project: SFJson.Str(el, "project"),
        Source: SFJson.Str(el, "source", "human"),
        Severity: SFJson.Str(el, "severity", "high"),
        Category: SFJson.Str(el, "category", "logic"),
        Title: SFJson.Str(el, "title"),
        Observed: SFJson.Str(el, "observed"),
        Expected: SFJson.Str(el, "expected"),
        File: SFJson.Str(el, "file"),
        Escaped: SFJson.Bool(el, "escaped", true),
        Status: SFJson.Str(el, "status", "open"),
        JobId: SFJson.Str(el, "job_id"),
        Guardrail: SFJson.Str(el, "guardrail"),
        CreatedAt: SFJson.Str(el, "created_at"));
}

public sealed class SFBugReportDraft
{
    public string Project { get; set; } = "";
    public string Title { get; set; } = "";
    public string Observed { get; set; } = "";
    public string Expected { get; set; } = "";
    public string Severity { get; set; } = "high";
    public string Category { get; set; } = "logic";
    public string File { get; set; } = "";
    public string Guardrail { get; set; } = "";
    public bool SubmitJob { get; set; } = true;
}

public sealed record SFUsageBucket(
    int Calls = 0,
    long InputTokens = 0,
    long OutputTokens = 0,
    long ThinkingTokens = 0,
    long CacheReadTokens = 0,
    long CacheCreationTokens = 0,
    long TotalTokens = 0,
    double CostUsd = 0.0,
    double DurationSeconds = 0.0)
{
    public static SFUsageBucket FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return new SFUsageBucket();

        var input = SFJson.Long(el, "input_tokens");
        var output = SFJson.Long(el, "output_tokens");
        var thinking = SFJson.Long(el, "thinking_tokens");
        var cacheRead = SFJson.Long(el, "cache_read_tokens");
        var cacheCreation = SFJson.Long(el, "cache_creation_tokens");
        var computedTotal = input + output + cacheRead + cacheCreation;
        var total = el.TryGetProperty("total_tokens", out var totEl) && totEl.ValueKind == JsonValueKind.Number && totEl.TryGetInt64(out var explicitTotal)
            ? explicitTotal
            : computedTotal;

        return new SFUsageBucket(
            Calls: SFJson.Int(el, "calls"),
            InputTokens: input,
            OutputTokens: output,
            ThinkingTokens: thinking,
            CacheReadTokens: cacheRead,
            CacheCreationTokens: cacheCreation,
            TotalTokens: total,
            CostUsd: SFJson.Double(el, "cost_usd"),
            DurationSeconds: SFJson.Double(el, "duration_seconds"));
    }
}

/// <summary>
/// Usage aggregate supporting BOTH nested <c>{"totals": {...}, "by_provider": {...}, "by_role": {...}}</c>
/// and flat <c>{"calls": ..., "input_tokens": ..., "by_provider": {...}, "by_role": {...}}</c> SoftwareFactory schemas.
/// </summary>
public sealed record SFUsageTotals(
    SFUsageBucket Totals,
    IReadOnlyDictionary<string, SFUsageBucket> ByProvider,
    IReadOnlyDictionary<string, SFUsageBucket> ByRole)
{
    public static readonly SFUsageTotals Empty = new(
        new SFUsageBucket(),
        new Dictionary<string, SFUsageBucket>(StringComparer.Ordinal),
        new Dictionary<string, SFUsageBucket>(StringComparer.Ordinal));

    public int Calls => Totals.Calls;
    public long InputTokens => Totals.InputTokens;
    public long OutputTokens => Totals.OutputTokens;
    public long ThinkingTokens => Totals.ThinkingTokens;
    public long CacheReadTokens => Totals.CacheReadTokens;
    public long CacheCreationTokens => Totals.CacheCreationTokens;
    public long TotalTokens => Totals.TotalTokens;
    public double CostUsd => Totals.CostUsd;
    public double DurationSeconds => Totals.DurationSeconds;

    public static SFUsageTotals FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return Empty;

        var totals = el.TryGetProperty("totals", out var nestedTotals) && nestedTotals.ValueKind == JsonValueKind.Object
            ? SFUsageBucket.FromJson(nestedTotals)
            : SFUsageBucket.FromJson(el);

        var byProvider = ParseBucketMap(el, "by_provider");
        var byRole = ParseBucketMap(el, "by_role");
        return new SFUsageTotals(totals, byProvider, byRole);
    }

    private static Dictionary<string, SFUsageBucket> ParseBucketMap(JsonElement parent, string propertyName)
    {
        var result = new Dictionary<string, SFUsageBucket>(StringComparer.Ordinal);
        if (parent.TryGetProperty(propertyName, out var mapEl) && mapEl.ValueKind == JsonValueKind.Object)
        {
            foreach (var prop in mapEl.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.Object)
                    result[prop.Name] = SFUsageBucket.FromJson(prop.Value);
            }
        }
        return result;
    }
}

public sealed record SFJobsStats(
    int Total = 0,
    int Verified = 0,
    int VerifiedFirstTry = 0,
    int RepairedThenVerified = 0,
    int Failed = 0,
    int Clarify = 0,
    int Active = 0)
{
    public static SFJobsStats FromJson(JsonElement el) =>
        el.ValueKind != JsonValueKind.Object
            ? new SFJobsStats()
            : new SFJobsStats(
                Total: SFJson.Int(el, "total"),
                Verified: SFJson.Int(el, "verified"),
                VerifiedFirstTry: SFJson.Int(el, "verified_first_try"),
                RepairedThenVerified: SFJson.Int(el, "repaired_then_verified"),
                Failed: SFJson.Int(el, "failed"),
                Clarify: SFJson.Int(el, "clarify"),
                Active: SFJson.Int(el, "active"));
}

public sealed record SFProofsStats(
    int Total = 0,
    int Passed = 0,
    int Failed = 0,
    int Inconclusive = 0,
    double InconclusiveRate = 0.0,
    int RegressionRuns = 0,
    int RegressionsCaught = 0)
{
    public static SFProofsStats FromJson(JsonElement el) =>
        el.ValueKind != JsonValueKind.Object
            ? new SFProofsStats()
            : new SFProofsStats(
                Total: SFJson.Int(el, "total"),
                Passed: SFJson.Int(el, "passed"),
                Failed: SFJson.Int(el, "failed"),
                Inconclusive: SFJson.Int(el, "inconclusive"),
                InconclusiveRate: SFJson.Double(el, "inconclusive_rate"),
                RegressionRuns: SFJson.Int(el, "regression_runs"),
                RegressionsCaught: SFJson.Int(el, "regressions_caught"));
}

public sealed record SFBugsStats(
    int Total = 0,
    int CaughtBySf = 0,
    int EscapedToHuman = 0,
    double? DetectionRate = null,
    int Open = 0,
    int Fixed = 0,
    int GuardrailsCount = 0)
{
    public static SFBugsStats FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return new SFBugsStats();

        double? detectionRate = el.TryGetProperty("detection_rate", out var drEl) &&
                                drEl.ValueKind == JsonValueKind.Number &&
                                drEl.TryGetDouble(out var dr)
            ? dr
            : null;

        return new SFBugsStats(
            Total: SFJson.Int(el, "total"),
            CaughtBySf: SFJson.Int(el, "caught_by_sf"),
            EscapedToHuman: SFJson.Int(el, "escaped_to_human"),
            DetectionRate: detectionRate,
            Open: SFJson.Int(el, "open"),
            Fixed: SFJson.Int(el, "fixed"),
            GuardrailsCount: SFJson.Int(el, "guardrails_count"));
    }
}

public sealed record SFMetricsSnapshot(
    string Project,
    SFJobsStats Jobs,
    SFProofsStats Proofs,
    SFBugsStats Bugs,
    int ProjectMemoryJourneys,
    SFUsageTotals Usage)
{
    public static readonly SFMetricsSnapshot Empty = new(
        "all",
        new SFJobsStats(),
        new SFProofsStats(),
        new SFBugsStats(),
        0,
        SFUsageTotals.Empty);

    public static SFMetricsSnapshot FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return Empty;

        return new SFMetricsSnapshot(
            Project: SFJson.Str(el, "project", "all"),
            Jobs: el.TryGetProperty("jobs", out var jEl) ? SFJobsStats.FromJson(jEl) : new SFJobsStats(),
            Proofs: el.TryGetProperty("proofs", out var pEl) ? SFProofsStats.FromJson(pEl) : new SFProofsStats(),
            Bugs: el.TryGetProperty("bugs", out var bEl) ? SFBugsStats.FromJson(bEl) : new SFBugsStats(),
            ProjectMemoryJourneys: SFJson.Int(el, "project_memory_journeys"),
            Usage: el.TryGetProperty("usage", out var uEl) ? SFUsageTotals.FromJson(uEl) : SFUsageTotals.Empty);
    }
}

public sealed record SFMemoryJourney(
    string Id,
    string Criterion,
    string Expected,
    IReadOnlyList<string> Steps,
    IReadOnlyList<string> Command,
    string FirstVerifiedJob,
    string LastVerifiedJob)
{
    public static SFMemoryJourney FromJson(JsonElement el) => new(
        Id: SFJson.Str(el, "id"),
        Criterion: SFJson.Str(el, "criterion"),
        Expected: SFJson.Str(el, "expected"),
        Steps: SFJson.StrList(el, "steps"),
        Command: SFJson.StrList(el, "command"),
        FirstVerifiedJob: SFJson.Str(el, "first_verified_job"),
        LastVerifiedJob: SFJson.Str(el, "last_verified_job"));
}

public sealed record SFMemoryResponse(
    string Project,
    IReadOnlyList<SFMemoryJourney> Journeys)
{
    public static SFMemoryResponse FromJson(JsonElement el) => new(
        Project: SFJson.Str(el, "project"),
        Journeys: SFJson.ObjList(el, "journeys", SFMemoryJourney.FromJson));
}

public sealed record SFDesignViewSpec(string Id, string Path)
{
    public static SFDesignViewSpec FromJson(JsonElement el) =>
        new(SFJson.Str(el, "id"), SFJson.Str(el, "path"));
}

public sealed record SFDesignPolicy(string? Font, IReadOnlyList<SFDesignViewSpec> Views)
{
    public static SFDesignPolicy FromJson(JsonElement el) => new(
        Font: el.TryGetProperty("font", out var fEl) && fEl.ValueKind == JsonValueKind.String ? fEl.GetString() : null,
        Views: SFJson.ObjList(el, "views", SFDesignViewSpec.FromJson));
}

public sealed record SFDesignResponse(
    string Project,
    bool Configured,
    SFDesignPolicy? Policy)
{
    public static SFDesignResponse FromJson(JsonElement el) => new(
        Project: SFJson.Str(el, "project"),
        Configured: SFJson.Bool(el, "configured"),
        Policy: el.TryGetProperty("policy", out var pEl) && pEl.ValueKind == JsonValueKind.Object
            ? SFDesignPolicy.FromJson(pEl)
            : null);
}

public sealed record SFActionAck(
    string? Id = null,
    string? State = null,
    bool? Launched = null,
    string? Project = null,
    IReadOnlyDictionary<string, JsonElement>? Extra = null)
{
    public static SFActionAck FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return new SFActionAck();

        var id = el.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String ? idEl.GetString() : null;
        var state = el.TryGetProperty("state", out var stEl) && stEl.ValueKind == JsonValueKind.String ? stEl.GetString() : null;
        bool? launched = el.TryGetProperty("launched", out var lEl) && lEl.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? lEl.GetBoolean()
            : null;
        var project = el.TryGetProperty("project", out var pEl) && pEl.ValueKind == JsonValueKind.String ? pEl.GetString() : null;

        var extra = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (var prop in el.EnumerateObject())
        {
            if (prop.Name is not ("id" or "state" or "launched" or "project"))
                extra[prop.Name] = prop.Value.Clone();
        }
        return new SFActionAck(id, state, launched, project, extra);
    }
}

public sealed record SFOverviewSnapshot(
    int SchemaVersion,
    SFVersionInfo Version,
    string SfHome,
    IReadOnlyList<string> BugSeverities,
    IReadOnlyList<string> BugCategories,
    SFServiceStatus Service,
    SFAllocation Allocation,
    SFUnblockPolicy UnblockPolicy,
    IReadOnlyList<SFProjectSummary> Projects,
    IReadOnlyList<SFJobSummary> Jobs,
    IReadOnlyList<SFMergeQueueEntry> MergeQueue,
    IReadOnlyList<SFUnblockRunItem> UnblockRuns,
    IReadOnlyList<SFQARunItem> QaRuns,
    IReadOnlyList<SFBugItem> Bugs,
    SFMetricsSnapshot Metrics)
{
    public static readonly IReadOnlyList<string> DefaultBugSeverities =
        ["critical", "high", "medium", "low"];

    public static readonly IReadOnlyList<string> DefaultBugCategories =
        ["logic", "edge-case", "regression", "error-handling", "concurrency", "security", "ui-runtime", "missing-test", "contract"];

    public static SFOverviewSnapshot Empty => new(
        SchemaVersion: 1,
        Version: new SFVersionInfo(),
        SfHome: "",
        BugSeverities: DefaultBugSeverities,
        BugCategories: DefaultBugCategories,
        Service: new SFServiceStatus(),
        Allocation: SFAllocation.Default,
        UnblockPolicy: new SFUnblockPolicy(),
        Projects: [],
        Jobs: [],
        MergeQueue: [],
        UnblockRuns: [],
        QaRuns: [],
        Bugs: [],
        Metrics: SFMetricsSnapshot.Empty);

    public static SFOverviewSnapshot FromJson(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object)
            return Empty;

        var severities = SFJson.StrList(el, "bug_severities");
        if (severities.Count == 0)
            severities = [.. DefaultBugSeverities];

        var categories = SFJson.StrList(el, "bug_categories");
        if (categories.Count == 0)
            categories = [.. DefaultBugCategories];

        return new SFOverviewSnapshot(
            SchemaVersion: SFJson.Int(el, "schema_version", 1),
            Version: el.TryGetProperty("version", out var vEl) ? SFVersionInfo.FromJson(vEl) : new SFVersionInfo(),
            SfHome: SFJson.Str(el, "sf_home"),
            BugSeverities: severities,
            BugCategories: categories,
            Service: el.TryGetProperty("service", out var sEl) ? SFServiceStatus.FromJson(sEl) : new SFServiceStatus(),
            Allocation: el.TryGetProperty("allocation", out var aEl) ? SFAllocation.FromJson(aEl) : SFAllocation.Default,
            UnblockPolicy: el.TryGetProperty("unblock_policy", out var uEl) ? SFUnblockPolicy.FromJson(uEl) : new SFUnblockPolicy(),
            Projects: SFJson.ObjList(el, "projects", SFProjectSummary.FromJson),
            Jobs: SFJson.ObjList(el, "jobs", SFJobSummary.FromJson),
            MergeQueue: SFJson.ObjList(el, "merge_queue", SFMergeQueueEntry.FromJson),
            UnblockRuns: SFJson.ObjList(el, "unblock_runs", SFUnblockRunItem.FromJson),
            QaRuns: SFJson.ObjList(el, "qa_runs", SFQARunItem.FromJson),
            Bugs: SFJson.ObjList(el, "bugs", SFBugItem.FromJson),
            Metrics: el.TryGetProperty("metrics", out var mEl) ? SFMetricsSnapshot.FromJson(mEl) : SFMetricsSnapshot.Empty);
    }
}

internal static class SFJson
{
    public static string Str(JsonElement obj, string key, string fallback = "")
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop))
        {
            if (prop.ValueKind == JsonValueKind.String)
                return prop.GetString() ?? fallback;
            if (prop.ValueKind == JsonValueKind.Number)
                return prop.GetRawText();
        }
        return fallback;
    }

    public static int Int(JsonElement obj, string key, int fallback = 0)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop))
        {
            if (prop.ValueKind == JsonValueKind.Number)
            {
                if (prop.TryGetInt32(out var v)) return v;
                if (prop.TryGetDouble(out var d) && double.IsFinite(d)) return (int)d;
            }
            if (prop.ValueKind == JsonValueKind.String &&
                int.TryParse(prop.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed))
            {
                return parsed;
            }
        }
        return fallback;
    }

    public static long Long(JsonElement obj, string key, long fallback = 0)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop))
        {
            if (prop.ValueKind == JsonValueKind.Number)
            {
                if (prop.TryGetInt64(out var v)) return v;
                if (prop.TryGetDouble(out var d) && double.IsFinite(d)) return (long)d;
            }
            if (prop.ValueKind == JsonValueKind.String &&
                long.TryParse(prop.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed))
            {
                return parsed;
            }
        }
        return fallback;
    }

    public static double Double(JsonElement obj, string key, double fallback = 0.0)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop))
        {
            if (prop.ValueKind == JsonValueKind.Number && prop.TryGetDouble(out var v) && double.IsFinite(v))
                return v;
            if (prop.ValueKind == JsonValueKind.String &&
                double.TryParse(prop.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed) &&
                double.IsFinite(parsed))
            {
                return parsed;
            }
        }
        return fallback;
    }

    public static bool Bool(JsonElement obj, string key, bool fallback = false)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop))
        {
            return prop.ValueKind switch
            {
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.Number when prop.TryGetInt32(out var n) => n != 0,
                JsonValueKind.String when bool.TryParse(prop.GetString(), out var b) => b,
                _ => fallback
            };
        }
        return fallback;
    }

    public static List<string> StrList(JsonElement obj, string key)
    {
        var list = new List<string>();
        if (obj.ValueKind == JsonValueKind.Object &&
            obj.TryGetProperty(key, out var prop) &&
            prop.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in prop.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { } s)
                    list.Add(s);
            }
        }
        return list;
    }

    public static List<T> ObjList<T>(JsonElement obj, string key, Func<JsonElement, T> mapper)
    {
        var list = new List<T>();
        if (obj.ValueKind == JsonValueKind.Object &&
            obj.TryGetProperty(key, out var prop) &&
            prop.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in prop.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object)
                    list.Add(mapper(item));
            }
        }
        return list;
    }
}
