using System.IO;
using System.Text.Json.Serialization;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.Cto;

[JsonConverter(typeof(JsonStringEnumConverter<CtoScreenAccessMode>))]
public enum CtoScreenAccessMode
{
    Off,
    ViewOnly,
    Control
}

public static class CtoScreenAccessModeExtensions
{
    public static string ToDisplayTitle(this CtoScreenAccessMode mode) => mode switch
    {
        CtoScreenAccessMode.ViewOnly => "Voir l’écran",
        CtoScreenAccessMode.Control => "Voir + Contrôler",
        _ => "Désactivé"
    };

    public static string ToWireValue(this CtoScreenAccessMode mode) => mode switch
    {
        CtoScreenAccessMode.ViewOnly => "viewOnly",
        CtoScreenAccessMode.Control => "control",
        _ => "off"
    };
}

public sealed record CtoPeekabooStatus(
    string? ExecutablePath,
    bool IsWindowsBridge,
    bool ScreenAccessReady,
    string? Diagnostic = null)
{
    public bool IsInstalled => !string.IsNullOrWhiteSpace(ExecutablePath);

    public string? DiagnosticMessage(CtoScreenAccessMode mode)
    {
        if (mode == CtoScreenAccessMode.Off)
            return null;
        if (!IsInstalled)
        {
            return OperatingSystem.IsWindows()
                ? "peekaboo-win introuvable (attendu dans %USERPROFILE%\\.local\\bin\\peekaboo-win.cmd ou sur PATH)."
                : "peekaboo introuvable sur PATH.";
        }
        return Diagnostic;
    }
}

/// <summary>
/// An authorized project/folder target explicitly enabled for CTO (supports Local Windows, WSL 2, and SSH).
/// </summary>
public sealed class CtoScopeTarget
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Label { get; set; } = "";
    public HostKind HostKind { get; set; } = HostKind.Local;
    public string Directory { get; set; } = "";
    public string? Distribution { get; set; }
    public Guid? ConnectionId { get; set; }
    public string? MachineName { get; set; }
    public Guid? ProjectId { get; set; }

    [JsonIgnore]
    public bool IsRemote => HostKind == HostKind.Ssh;

    [JsonIgnore]
    public bool IsWsl => HostKind == HostKind.Wsl;

    [JsonIgnore]
    public ExecutionLocation Location => new(HostKind, Directory, Distribution, ConnectionId);

    [JsonIgnore]
    public string FolderName
    {
        get
        {
            var trimmed = Directory.Trim().TrimEnd('/', '\\');
            if (trimmed.Length == 0) return Directory;
            var idx = trimmed.LastIndexOfAny(['/', '\\']);
            return idx >= 0 ? trimmed[(idx + 1)..] : trimmed;
        }
    }

    [JsonIgnore]
    public string EffectiveLabel
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(Label))
                return Label.Trim();
            var baseName = FolderName;
            if (!string.IsNullOrWhiteSpace(MachineName))
                return $"{MachineName}:{baseName}";
            if (!string.IsNullOrWhiteSpace(Distribution))
                return $"{Distribution}:{baseName}";
            return baseName;
        }
    }

    [JsonIgnore]
    public string DisplaySubtitle
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(MachineName))
                return $"{MachineName} · {Directory}";
            if (!string.IsNullOrWhiteSpace(Distribution))
                return $"{Distribution} (WSL) · {Directory}";
            return Directory;
        }
    }

    public bool ContainsPath(string candidatePath)
    {
        if (string.IsNullOrWhiteSpace(candidatePath))
            return false;

        if (HostKind == HostKind.Local && OperatingSystem.IsWindows())
        {
            var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(Directory)));
            var cand = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(candidatePath)));
            return cand.Equals(root, StringComparison.OrdinalIgnoreCase) ||
                   cand.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
        }

        var normalizedRoot = HostKind == HostKind.Wsl ? WslPaths.ToWslPath(Directory) : Directory;
        var normalizedCand = HostKind == HostKind.Wsl ? WslPaths.ToWslPath(candidatePath) : candidatePath;
        var posixRoot = normalizedRoot.TrimEnd('/');
        var posixCand = normalizedCand.TrimEnd('/');
        if (posixCand.Split('/').Contains(".."))
            return false;
        return posixCand == posixRoot || posixCand.StartsWith((posixRoot.Length == 0 ? "/" : posixRoot + "/"), StringComparison.Ordinal);
    }
}

[JsonConverter(typeof(JsonStringEnumConverter<CtoWorkerStatus>))]
public enum CtoWorkerStatus
{
    Running,
    Done,
    Error,
    Cancelled
}

[JsonConverter(typeof(JsonStringEnumConverter<CtoWorkerLifecycle>))]
public enum CtoWorkerLifecycle
{
    Active,
    Attention,
    Closed
}

public sealed class CtoWorkerTurn
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Prompt { get; set; } = "";
    public string Response { get; set; } = "";
    /// <summary>Its last message, without the steps announced before; null for turns saved before this was kept.</summary>
    public string? Conclusion { get; set; }
    public List<string> Activities { get; set; } = [];
    public string? Error { get; set; }
    public DateTimeOffset StartedAt { get; set; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? FinishedAt { get; set; }
}

public sealed class CtoWorkerLink
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Title { get; set; } = "";
    public string Target { get; set; } = "";

    [JsonIgnore]
    public bool IsFileTarget =>
        Target.StartsWith("file://", StringComparison.OrdinalIgnoreCase) ||
        Target.StartsWith('/') ||
        Target.StartsWith("~/") ||
        WindowsRemoteShell.LooksLikeWindowsPath(Target);

    public object ToControlDictionary() => new
    {
        title = Title,
        target = Target,
        is_file = IsFileTarget
    };
}

public sealed class CtoWorkerScreenshot
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Path { get; set; } = "";
    public string? Title { get; set; }

    [JsonIgnore]
    public string DisplayTitle =>
        !string.IsNullOrWhiteSpace(Title) ? Title.Trim() : System.IO.Path.GetFileName(Path);

    public object ToControlDictionary() => new
    {
        path = Path,
        title = Title
    };
}

public sealed class CtoWorkerRecord
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Worker";
    public ChatableAgentKind Agent { get; set; } = ChatableAgentKind.Agy;
    public string? Model { get; set; }
    public string? Effort { get; set; }
    public string? UsedModel { get; set; }
    public string? UsedEffort { get; set; }
    public string? LaunchNotice { get; set; }
    public string RelativePath { get; set; } = ".";
    public HostKind HostKind { get; set; } = HostKind.Local;
    public string Directory { get; set; } = "";
    public string? Distribution { get; set; }
    public Guid? TargetId { get; set; }
    public Guid? ConnectionId { get; set; }
    public string? MachineName { get; set; }
    /// <summary>For a Windows folder, the WSL distribution whose agent works on it (<c>null</c> = Windows).</summary>
    public string? RuntimeDistribution { get; set; }
    public string? WorktreePath { get; set; }
    public string? WorktreeBranch { get; set; }
    public string? ConversationId { get; set; }
    public CtoWorkerStatus Status { get; set; } = CtoWorkerStatus.Running;
    public string? LiveActivity { get; set; }
    public string? LiveOutputPreview { get; set; }
    public string LastSummary { get; set; } = "";
    public string? LastError { get; set; }
    public ChatableUsageSummary? Usage { get; set; }
    public List<CtoWorkerTurn> Turns { get; set; } = [];
    public List<CtoWorkerLink> TestLinks { get; set; } = [];
    public List<CtoWorkerScreenshot> Screenshots { get; set; } = [];
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;
    public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? ClosedAt { get; set; }
    public string? RemoteRunId { get; set; }
    public bool IsComputerUse { get; set; }

    [JsonIgnore]
    public string EffectiveDirectory => !string.IsNullOrWhiteSpace(WorktreePath) ? WorktreePath! : Directory;

    [JsonIgnore]
    public ExecutionLocation EffectiveLocation => new(HostKind, EffectiveDirectory, Distribution, ConnectionId);

    /// <summary>Where the agent runs, and where its conversation can be taken back.</summary>
    [JsonIgnore]
    public ExecutionLocation AgentLocation => HostKind == HostKind.Local && !string.IsNullOrWhiteSpace(RuntimeDistribution)
        ? new(HostKind.Wsl, EffectiveDirectory, RuntimeDistribution)
        : EffectiveLocation;

    [JsonIgnore]
    public bool IsResumable => !string.IsNullOrWhiteSpace(ConversationId);

    [JsonIgnore]
    public CtoWorkerLifecycle Lifecycle
    {
        get
        {
            if (Status == CtoWorkerStatus.Running)
                return CtoWorkerLifecycle.Active;
            if (ClosedAt.HasValue || Status == CtoWorkerStatus.Done)
                return CtoWorkerLifecycle.Closed;
            return CtoWorkerLifecycle.Attention;
        }
    }

    [JsonIgnore]
    public string DisplayModelLabel
    {
        get
        {
            var m = UsedModel ?? Model;
            var e = UsedEffort ?? Effort;
            if (string.IsNullOrWhiteSpace(m))
                return Agent.DisplayTitle();
            return string.IsNullOrWhiteSpace(e)
                ? $"{Agent.DisplayTitle()} · {m}"
                : $"{Agent.DisplayTitle()} · {m} ({e})";
        }
    }

    [JsonIgnore]
    public DateTimeOffset ActiveTurnStartedAt => Turns.LastOrDefault()?.StartedAt ?? CreatedAt;

    /// <summary>Elapsed duration of the active turn: live while running, frozen once finished.</summary>
    public TimeSpan ElapsedDuration(DateTimeOffset? now = null)
    {
        var start = ActiveTurnStartedAt;
        var end = Status == CtoWorkerStatus.Running
            ? (now ?? DateTimeOffset.UtcNow)
            : (Turns.LastOrDefault()?.FinishedAt ?? ClosedAt ?? UpdatedAt);
        var diff = end - start;
        return diff > TimeSpan.Zero ? diff : TimeSpan.Zero;
    }

    /// <summary>Compact human-readable elapsed duration (<c>0s</c>, <c>42s</c>, <c>3m 45s</c>, <c>1h 04m</c>).</summary>
    public string ElapsedDisplay(DateTimeOffset? now = null) =>
        FormatElapsedDuration(ElapsedDuration(now));

    public static string FormatElapsedDuration(TimeSpan elapsed)
    {
        if (elapsed <= TimeSpan.Zero)
            return "0s";
        var totalSeconds = (long)elapsed.TotalSeconds;
        if (totalSeconds < 60)
            return $"{totalSeconds}s";
        if (totalSeconds < 3600)
        {
            var minutes = totalSeconds / 60;
            var seconds = totalSeconds % 60;
            return $"{minutes}m {seconds:D2}s";
        }
        var hours = totalSeconds / 3600;
        var remMinutes = (totalSeconds % 3600) / 60;
        return $"{hours}h {remMinutes:D2}m";
    }

    public AgentProgramState ToAgentProgramState() => Status switch
    {
        CtoWorkerStatus.Running => AgentProgramState.Working,
        CtoWorkerStatus.Error => AgentProgramState.Error,
        CtoWorkerStatus.Cancelled => AgentProgramState.Blocked,
        _ => AgentProgramState.Done
    };

    public void RestoreFromDisk()
    {
        if (Status == CtoWorkerStatus.Running && string.IsNullOrWhiteSpace(RemoteRunId))
        {
            Status = CtoWorkerStatus.Cancelled;
            LiveActivity = null;
            LiveOutputPreview = null;
            LastError ??= "Interrompu lors de la fermeture de Termiable.";
        }
        // Before turns kept their conclusion, the summary was all the worker had written, steps first.
        if (Turns.LastOrDefault() is { Conclusion: null, Activities.Count: > 0 } last && LastSummary == last.Response.Trim())
            LastSummary = CtoText.ConclusionIn(LastSummary);
    }

    public Dictionary<string, object?> ToControlDictionary(bool includeTranscript = false, int maxChars = 8000)
    {
        var dict = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["worker_id"] = Id.ToString("D"),
            ["name"] = Name,
            ["agent"] = Agent.ToWireName(),
            ["relative_path"] = RelativePath,
            ["directory"] = EffectiveDirectory,
            ["host_kind"] = HostKind.ToString().ToLowerInvariant(),
            ["status"] = Status.ToString().ToLowerInvariant(),
            ["lifecycle"] = Lifecycle.ToString().ToLowerInvariant(),
            ["resumable"] = IsResumable,
            ["turn_count"] = Turns.Count
        };

        var model = UsedModel ?? Model;
        if (!string.IsNullOrWhiteSpace(model)) dict["model"] = model;
        var effort = UsedEffort ?? Effort;
        if (!string.IsNullOrWhiteSpace(effort)) dict["effort"] = effort;
        if (!string.IsNullOrWhiteSpace(LaunchNotice)) dict["notice"] = LaunchNotice;
        if (IsComputerUse) dict["computer_use"] = true;
        if (TargetId.HasValue) dict["target_id"] = TargetId.Value.ToString("D");
        if (ConnectionId.HasValue) dict["connection_id"] = ConnectionId.Value.ToString("D");
        if (!string.IsNullOrWhiteSpace(Distribution)) dict["distribution"] = Distribution;
        if (!string.IsNullOrWhiteSpace(RuntimeDistribution)) dict["runtime_distribution"] = RuntimeDistribution;
        if (!string.IsNullOrWhiteSpace(MachineName)) dict["machine"] = MachineName;
        if (!string.IsNullOrWhiteSpace(WorktreePath)) dict["worktree_path"] = WorktreePath;
        if (!string.IsNullOrWhiteSpace(WorktreeBranch)) dict["worktree_branch"] = WorktreeBranch;
        if (!string.IsNullOrWhiteSpace(ConversationId)) dict["conversation_id"] = ConversationId;
        if (Status == CtoWorkerStatus.Running && !string.IsNullOrWhiteSpace(LiveActivity)) dict["live_activity"] = LiveActivity;
        if (!string.IsNullOrWhiteSpace(LastError)) dict["error"] = LastError;

        var summary = Truncate(LastSummary, includeTranscript ? maxChars : 600);
        if (!string.IsNullOrWhiteSpace(summary)) dict["last_summary"] = summary;
        if (TestLinks.Count > 0) dict["test_links"] = TestLinks.Select(static l => l.ToControlDictionary()).ToArray();
        if (Screenshots.Count > 0) dict["screenshots"] = Screenshots.Select(static s => s.ToControlDictionary()).ToArray();

        if (includeTranscript)
        {
            var clamped = Math.Clamp(maxChars, 500, 60_000);
            dict["turns"] = Turns.Select(t => new Dictionary<string, object?>
            {
                ["prompt"] = Truncate(t.Prompt, 2000),
                ["response"] = Truncate(t.Response, clamped),
                ["activities"] = t.Activities.TakeLast(30).ToArray(),
                ["error"] = string.IsNullOrWhiteSpace(t.Error) ? null : t.Error
            }).ToArray();
        }
        return dict;
    }

    private static string Truncate(string text, int limit) => CtoText.Shorten(text, limit, "\n… [tronqué]");
}

/// <summary>
/// Persisted singleton CTO state stored inside <c>workspace.json</c>.
/// </summary>
public sealed class CtoState
{
    public Guid TabId { get; set; } = Guid.NewGuid();
    public string Agent { get; set; } = "agy";
    /// <summary>
    /// Optional WSL distribution in which to run the CTO orchestrator CLI
    /// (<c>null</c> = Windows, else WSL when it alone has the agent).
    /// </summary>
    public string? OrchestratorDistribution { get; set; }
    public Dictionary<string, string> ConversationIds { get; set; } = [];
    /// <summary>WSL distribution holding each of <see cref="ConversationIds"/>, empty for Windows; missing in older files.</summary>
    public Dictionary<string, string> ConversationDistributions { get; set; } = [];
    public Dictionary<string, string> ModelOverrides { get; set; } = [];
    public Dictionary<string, string> EffortOverrides { get; set; } = [];
    public bool DetailedReplies { get; set; }
    /// <summary>Automatic CTO context compaction threshold in tokens (0 = disabled, default 200,000).</summary>
    public int AutoCompactThresholdTokens { get; set; } = CtoContextCompaction.DefaultThresholdTokens;
    public CtoScreenAccessMode ScreenAccessMode { get; set; } = CtoScreenAccessMode.Off;
    public CtoWorkerSettings WorkerSettings { get; set; } = new();
    public CtoComputerUseSettings ComputerUseSettings { get; set; } = new();
    public CtoNotificationPreferences Notifications { get; set; } = new();
    /// <summary>Development tasks become Factory Studio tickets instead of workers. Changed with <see cref="SetKanbanMode"/>.</summary>
    public bool KanbanMode { get; set; }
    /// <summary>Agents whose conversation still follows the instructions of the other mode.</summary>
    public List<string> OutdatedInstructions { get; set; } = [];
    public List<Guid> EnabledProjectIds { get; set; } = [];
    public List<CtoScopeTarget> ExtraTargets { get; set; } = [];
    public List<string> CollapsedMachineKeys { get; set; } = [];
    public List<CtoWorkerRecord> Workers { get; set; } = [];

    /// <summary>Where CTO itself runs.</summary>
    [JsonIgnore]
    public ExecutionLocation OrchestratorLocation => string.IsNullOrWhiteSpace(OrchestratorDistribution)
        ? ExecutionLocation.Home
        : new ExecutionLocation(HostKind.Wsl, "~", OrchestratorDistribution.Trim());

    [JsonIgnore]
    public ChatableAgentKind AgentKind
    {
        get => ChatableAgentExtensions.ParseAgent(Agent);
        set => Agent = value.ToWireName();
    }

    public void SetKanbanMode(bool enabled)
    {
        if (KanbanMode == enabled) return;
        KanbanMode = enabled;
        OutdatedInstructions = [.. ConversationIds.Keys];
    }

    /// <summary>Whether this agent needs the full instructions again. Asked once, when its turn starts.</summary>
    public bool TakeOutdatedInstructions(ChatableAgentKind agent) => OutdatedInstructions.Remove(agent.ToWireName());

    public string? GetConversationId(ChatableAgentKind agent) =>
        ConversationIds.TryGetValue(agent.ToWireName(), out var raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim()
            : null;

    public void SetConversationId(ChatableAgentKind agent, string? id)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(id))
            ConversationIds[key] = id.Trim();
        else
            ConversationIds.Remove(key);
    }

    /// <summary>Records where the conversation of an agent takes place.</summary>
    public void SetConversationDistribution(ChatableAgentKind agent, string? distribution) =>
        ConversationDistributions[agent.ToWireName()] = distribution ?? "";

    /// <summary>
    /// Where the next message goes, and the conversation it continues: an agent only finds the ones it held on the
    /// same side. <paramref name="snapshot"/> tells where the agent is; until it is known, the conversation stays where it was.
    /// </summary>
    public (string? Distribution, string? ConversationId) NextTurn(ChatableAgentKind agent, ChatableAgentConfigSnapshot? snapshot)
    {
        var conversation = GetConversationId(agent);
        var held = conversation is null ? null : ConversationDistributions.GetValueOrDefault(agent.ToWireName());
        var chosen = CtoAgentChoices.Clean(OrchestratorDistribution);
        var distribution = chosen ?? (snapshot is null ? CtoAgentChoices.Clean(held) : snapshot.Distribution);
        return held is null || CtoAgentChoices.Same(held, distribution ?? "")
            ? (distribution, conversation)
            : (distribution, null);
    }

    public string? GetModelOverride(ChatableAgentKind agent) =>
        ModelOverrides.TryGetValue(agent.ToWireName(), out var raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim()
            : null;

    /// <summary>Gives CTO's agent a model, and drops the recorded effort when this model refuses it.</summary>
    public void ChooseModel(ChatableAgentKind agent, string? model, ChatableAgentConfigSnapshot? snapshot)
    {
        SetModelOverride(agent, model);
        SetEffortOverride(agent, CtoAgentChoices.AcceptedEffort(agent, model, GetEffortOverride(agent), snapshot));
    }

    public void SetModelOverride(ChatableAgentKind agent, string? model)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(model))
            ModelOverrides[key] = model.Trim();
        else
            ModelOverrides.Remove(key);
    }

    public string? GetEffortOverride(ChatableAgentKind agent) =>
        EffortOverrides.TryGetValue(agent.ToWireName(), out var raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim()
            : null;

    public void SetEffortOverride(ChatableAgentKind agent, string? effort)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(effort))
            EffortOverrides[key] = effort.Trim();
        else
            EffortOverrides.Remove(key);
    }
}
