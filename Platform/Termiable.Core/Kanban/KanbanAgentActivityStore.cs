using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.Kanban;

public enum KanbanActivitySourceKind
{
    Timeline,
    Agent,
    Unblocker,
    Merger,
    Check
}

public static class KanbanActivitySourceKindExtensions
{
    public static string ToWireValue(this KanbanActivitySourceKind kind) => kind switch
    {
        KanbanActivitySourceKind.Timeline => "timeline",
        KanbanActivitySourceKind.Agent => "agent",
        KanbanActivitySourceKind.Unblocker => "unblocker",
        KanbanActivitySourceKind.Merger => "merger",
        KanbanActivitySourceKind.Check => "check",
        _ => "agent"
    };

    public static KanbanActivitySourceKind Parse(string? raw) => raw?.Trim().ToLowerInvariant() switch
    {
        "timeline" => KanbanActivitySourceKind.Timeline,
        "unblocker" => KanbanActivitySourceKind.Unblocker,
        "merger" => KanbanActivitySourceKind.Merger,
        "check" => KanbanActivitySourceKind.Check,
        _ => KanbanActivitySourceKind.Agent
    };
}

public sealed record KanbanActivitySource(
    string Id,
    string Title,
    string Subtitle,
    KanbanActivitySourceKind Kind,
    string? FilePath,
    string? MessagePath,
    DateTimeOffset ModifiedAt,
    bool IsLive);

public sealed record KanbanPlanTask(string Id, string Instructions);

public sealed record KanbanTimelineEntry(int Seq, string Time, string Kind, string Summary);

public sealed record KanbanUnblockSummary(
    string Id,
    string State,
    string Action,
    string Summary,
    string SfCommit,
    string SfBranch,
    string Error,
    string CreatedAt);

public sealed class KanbanTaskActivitySnapshot : IEquatable<KanbanTaskActivitySnapshot>
{
    public string JobId { get; }
    public string State { get; }
    public int Attempt { get; }
    public bool IsControllerLive { get; }
    public string? Feedback { get; }
    public IReadOnlyList<KanbanPlanTask> PlanTasks { get; }
    public IReadOnlyList<string> PlanCriteria { get; }
    public IReadOnlyList<KanbanTimelineEntry> Timeline { get; }
    public IReadOnlyList<KanbanUnblockSummary> UnblockRuns { get; }
    public IReadOnlyList<KanbanActivitySource> Sources { get; }
    public string Fingerprint { get; }

    public KanbanTaskActivitySnapshot(
        string jobId,
        string state,
        int attempt,
        bool isControllerLive,
        string? feedback,
        IReadOnlyList<KanbanPlanTask> planTasks,
        IReadOnlyList<string> planCriteria,
        IReadOnlyList<KanbanTimelineEntry> timeline,
        IReadOnlyList<KanbanUnblockSummary> unblockRuns,
        IReadOnlyList<KanbanActivitySource> sources,
        string fingerprint)
    {
        JobId = jobId;
        State = state;
        Attempt = attempt;
        IsControllerLive = isControllerLive;
        Feedback = feedback;
        PlanTasks = planTasks;
        PlanCriteria = planCriteria;
        Timeline = timeline;
        UnblockRuns = unblockRuns;
        Sources = sources;
        Fingerprint = fingerprint;
    }

    public bool HasLiveAgent => Sources.Any(static s => s.IsLive);

    public bool Equals(KanbanTaskActivitySnapshot? other) =>
        other is not null && string.Equals(Fingerprint, other.Fingerprint, StringComparison.Ordinal);

    public override bool Equals(object? obj) => Equals(obj as KanbanTaskActivitySnapshot);

    public override int GetHashCode() => StringComparer.Ordinal.GetHashCode(Fingerprint);
}

public sealed record KanbanParsedLog(
    string? Model,
    string? StatusBadge,
    bool IsFinished,
    string Markdown,
    string RawText);

public sealed partial class KanbanAgentActivityStore
{
    public const int DefaultTailBytes = 262_144;
    public const int MaxTailBytes = 1_048_576;

    private static readonly HashSet<string> SkippedAttemptDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        "integration",
        "checkout",
        "worktrees",
        "objects.git"
    };

    private static readonly HashSet<string> FixerLiveStages = new(StringComparer.Ordinal)
    {
        "fixing_sf",
        "testing_sf"
    };

    private static readonly HashSet<string> DiagnosisLiveStages = new(StringComparer.Ordinal)
    {
        "diagnosing"
    };

    [GeneratedRegex(@"/pull/(\d+)", RegexOptions.CultureInvariant)]
    private static partial Regex PullNumberRegex();

    public string SfHomePath { get; }
    public KanbanMachineTarget Target { get; set; }
    public RemoteKanbanBridge RemoteBridge { get; set; }

    public KanbanAgentActivityStore(
        string? sfHomePath = null,
        KanbanMachineTarget? target = null,
        RemoteKanbanBridge? remoteBridge = null)
    {
        SfHomePath = !string.IsNullOrWhiteSpace(sfHomePath)
            ? Path.GetFullPath(AppChannel.ExpandHome(sfHomePath))
            : AppChannel.SoftwareFactoryHome();
        Target = target ?? KanbanMachineTarget.Local;
        RemoteBridge = remoteBridge ?? RemoteKanbanBridge.Shared;
    }

    public static bool IsLockHeld(string lockFilePath) =>
        PosixFlock.IsExclusiveLockHeld(lockFilePath);

    public async Task<KanbanTaskActivitySnapshot> LoadSnapshotAsync(
        string jobId,
        IReadOnlyList<string>? prUrls = null,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        var activeTarget = Target;
        if (!activeTarget.IsRemote)
            return LoadLocalSnapshot(jobId, prUrls);

        try
        {
            var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
            {
                ["op"] = "snapshot",
                ["job_id"] = jobId ?? "",
                ["pr_urls"] = prUrls ?? []
            };
            var stdout = await RemoteBridge.RunRpcScriptAsync(
                activeTarget,
                "sf_activity.py",
                payload,
                timeoutSeconds,
                cancellation).ConfigureAwait(false);

            return ParseRemoteActivitySnapshot(stdout, jobId ?? "");
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            var errMsg = $"Connexion ({activeTarget.DisplayName}) impossible : {ex.GetBaseException().Message}";
            var timeline = new KanbanActivitySource(
                Id: "timeline",
                Title: "Journal",
                Subtitle: "Hors ligne",
                Kind: KanbanActivitySourceKind.Timeline,
                FilePath: null,
                MessagePath: null,
                ModifiedAt: DateTimeOffset.MinValue,
                IsLive: false);
            return new KanbanTaskActivitySnapshot(
                jobId: jobId ?? "",
                state: "offline",
                attempt: 0,
                isControllerLive: false,
                feedback: errMsg,
                planTasks: [],
                planCriteria: [],
                timeline: [],
                unblockRuns: [],
                sources: [timeline],
                fingerprint: $"remote-error|{activeTarget.DisplayName}|{errMsg}");
        }
    }

    public async Task<KanbanParsedLog> LoadSourceContentAsync(
        KanbanActivitySource source,
        KanbanTaskActivitySnapshot snapshot,
        int maxBytes = DefaultTailBytes,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(source);
        ArgumentNullException.ThrowIfNull(snapshot);

        if (source.Kind == KanbanActivitySourceKind.Timeline)
        {
            var md = FormatTimelineMarkdown(snapshot);
            return new KanbanParsedLog(
                Model: null,
                StatusBadge: FrenchState(snapshot.State),
                IsFinished: !snapshot.IsControllerLive && !snapshot.HasLiveAgent,
                Markdown: md,
                RawText: md);
        }

        if (string.IsNullOrWhiteSpace(source.FilePath))
        {
            return new KanbanParsedLog(
                Model: null,
                StatusBadge: null,
                IsFinished: true,
                Markdown: "_Aucune sortie disponible._",
                RawText: "");
        }

        string raw;
        var activeTarget = Target;
        if (activeTarget.IsRemote)
        {
            try
            {
                raw = await ReadRemoteLogTailAsync(
                    activeTarget,
                    source.FilePath,
                    maxBytes,
                    timeoutSeconds,
                    cancellation).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                var msg = $"_Impossible de lire le journal sur {activeTarget.DisplayName} : {ex.GetBaseException().Message}_";
                return new KanbanParsedLog(null, "Erreur distante", true, msg, "");
            }
        }
        else
        {
            raw = ReadTailUtf8(source.FilePath, maxBytes);
        }

        if (string.IsNullOrWhiteSpace(raw))
        {
            var emptyMsg = source.IsLive ? "_Démarrage de l’agent…_" : "_Journal vide._";
            return new KanbanParsedLog(
                Model: null,
                StatusBadge: source.IsLive ? "En cours" : null,
                IsFinished: !source.IsLive,
                Markdown: emptyMsg,
                RawText: "");
        }

        return KanbanAgentLogParser.Parse(raw, isLiveHint: source.IsLive);
    }

    public async Task<string> ReadRemoteLogTailAsync(
        KanbanMachineTarget target,
        string remotePath,
        int maxBytes = DefaultTailBytes,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        var clamped = Math.Clamp(maxBytes, 1024, MaxTailBytes);
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "tail",
            ["path"] = remotePath,
            ["max_bytes"] = clamped
        };
        var stdout = await RemoteBridge.RunRpcScriptAsync(
            target,
            "sf_activity.py",
            payload,
            timeoutSeconds,
            cancellation).ConfigureAwait(false);

        using var doc = JsonDocument.Parse(stdout);
        return doc.RootElement.TryGetProperty("text", out var textEl) && textEl.ValueKind == JsonValueKind.String
            ? textEl.GetString() ?? ""
            : "";
    }

    public KanbanTaskActivitySnapshot LoadLocalSnapshot(string jobId, IEnumerable<string>? prUrls = null)
    {
        jobId ??= "";
        var dbPath = Path.Combine(SfHomePath, "factory.sqlite3");
        var runDir = Path.Combine(SfHomePath, "runs", jobId);
        var isControllerLive = IsLockHeld(Path.Combine(runDir, "lock"));

        var state = "unknown";
        var attempt = 0;
        string? feedback = null;
        string? repoSlug = null;
        var planTasks = new List<KanbanPlanTask>();
        var planCriteria = new List<string>();
        var timeline = new List<KanbanTimelineEntry>();
        var unblockRuns = new List<KanbanUnblockSummary>();
        var prNumbers = new HashSet<int>();

        if (prUrls is not null)
        {
            foreach (var url in prUrls)
            {
                if (ExtractPrNumber(url) is { } num)
                    prNumbers.Add(num);
            }
        }

        using (var db = SqliteReader.TryOpen(dbPath))
        {
            if (db is not null)
            {
                var jobRows = db.Query(
                    "SELECT state, attempt, plan, feedback, profile FROM jobs WHERE id=? LIMIT 1",
                    static row => (
                        State: row.GetString(0) ?? "unknown",
                        Attempt: (int)row.GetInt64(1),
                        PlanRaw: row.GetString(2) ?? "",
                        FeedbackRaw: row.GetString(3) ?? "",
                        ProfileRaw: row.GetString(4) ?? ""),
                    (1, jobId));

                if (jobRows.Count > 0)
                {
                    var j = jobRows[0];
                    state = string.IsNullOrWhiteSpace(j.State) ? "unknown" : j.State;
                    attempt = j.Attempt;
                    feedback = KanbanTicket.CleanedOptional(j.FeedbackRaw);

                    if (TryParseJsonObject(j.ProfileRaw, out var profileDoc))
                    {
                        using (profileDoc)
                        {
                            if (profileDoc.RootElement.TryGetProperty("github_origin", out var originEl) &&
                                originEl.ValueKind == JsonValueKind.String &&
                                !string.IsNullOrWhiteSpace(originEl.GetString()))
                            {
                                repoSlug = originEl.GetString()!.Trim();
                            }
                        }
                    }

                    if (TryParseJsonObject(j.PlanRaw, out var planDoc))
                    {
                        using (planDoc)
                        {
                            var planRoot = planDoc.RootElement;
                            if (planRoot.TryGetProperty("criteria", out var critEl) && critEl.ValueKind == JsonValueKind.Array)
                            {
                                foreach (var c in critEl.EnumerateArray())
                                {
                                    if (c.ValueKind == JsonValueKind.String && c.GetString() is { } cs)
                                        planCriteria.Add(cs);
                                }
                            }
                            if (planRoot.TryGetProperty("tasks", out var tasksEl) && tasksEl.ValueKind == JsonValueKind.Array)
                            {
                                foreach (var t in tasksEl.EnumerateArray())
                                {
                                    if (t.ValueKind != JsonValueKind.Object)
                                        continue;
                                    var tid = t.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String
                                        ? idEl.GetString() ?? ""
                                        : "";
                                    if (tid.Length == 0)
                                        continue;
                                    var instr = t.TryGetProperty("instructions", out var insEl) && insEl.ValueKind == JsonValueKind.String
                                        ? (insEl.GetString() ?? "").Trim()
                                        : "";
                                    planTasks.Add(new KanbanPlanTask(tid, instr));
                                }
                            }
                        }
                    }
                }

                var eventRows = db.Query(
                    "SELECT seq, time, kind, detail FROM events WHERE job=? ORDER BY seq DESC LIMIT 120",
                    static row => (
                        Seq: (int)row.GetInt64(0),
                        Time: row.GetString(1) ?? "",
                        Kind: row.GetString(2) ?? "",
                        Detail: row.GetString(3) ?? ""),
                    (1, jobId));

                foreach (var ev in eventRows)
                {
                    if (FormatEventSummary(ev.Kind, ev.Detail) is { } summary)
                        timeline.Add(new KanbanTimelineEntry(ev.Seq, ev.Time, ev.Kind, summary));
                }

                var prRows = db.Query(
                    "SELECT url, slug FROM task_outputs WHERE job=?",
                    static row => (Url: row.GetString(0) ?? "", Slug: row.GetString(1) ?? ""),
                    (1, jobId));

                foreach (var pr in prRows)
                {
                    if (ExtractPrNumber(pr.Url) is { } num)
                        prNumbers.Add(num);
                    if (string.IsNullOrEmpty(repoSlug) && !string.IsNullOrWhiteSpace(pr.Slug))
                        repoSlug = pr.Slug.Trim();
                }

                var ubRows = db.Query(
                    "SELECT id, state, action, summary, sf_commit, sf_branch, error, created_at " +
                    "FROM unblock_runs WHERE job_id=? ORDER BY rowid DESC LIMIT 20",
                    static row => new KanbanUnblockSummary(
                        Id: row.GetString(0) ?? "",
                        State: row.GetString(1) ?? "",
                        Action: row.GetString(2) ?? "",
                        Summary: row.GetString(3) ?? "",
                        SfCommit: row.GetString(4) ?? "",
                        SfBranch: row.GetString(5) ?? "",
                        Error: row.GetString(6) ?? "",
                        CreatedAt: row.GetString(7) ?? ""),
                    (1, jobId));

                unblockRuns.AddRange(ubRows);
            }
        }

        var discovered = new List<KanbanActivitySource>();
        var seenPaths = new HashSet<string>(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
        var sizeById = new Dictionary<string, long>(StringComparer.Ordinal);

        void AddSource(KanbanActivitySource source, long sizeBytes)
        {
            var key = source.FilePath is not null ? Path.GetFullPath(source.FilePath) : source.Id;
            if (!seenPaths.Add(key))
                return;
            discovered.Add(source);
            sizeById[source.Id] = sizeBytes;
        }

        // 1. Active & historical Unblocker logs
        var activeUnblock = GetActiveUnblockState(jobId);
        var unblockRunIds = new List<string>();
        if (activeUnblock is { RunId.Length: > 0 } activeUb)
            unblockRunIds.Add(activeUb.RunId);
        foreach (var run in unblockRuns)
        {
            if (!string.IsNullOrEmpty(run.Id) && !unblockRunIds.Contains(run.Id, StringComparer.Ordinal))
                unblockRunIds.Add(run.Id);
        }

        var unblockRoot = Path.Combine(SfHomePath, "unblock");
        foreach (var runId in unblockRunIds)
        {
            var runFolder = Path.Combine(unblockRoot, runId);
            var isThisRunActive = activeUnblock?.RunId == runId;
            var activeStage = activeUnblock?.Stage ?? "";

            foreach (var (folder, title, liveStages) in new (string, string, HashSet<string>)[]
                     {
                         ("fixer-agent", "Débloqueur · Fix SF", FixerLiveStages),
                         ("diagnosis-agent", "Débloqueur · Diagnostic", DiagnosisLiveStages)
                     })
            {
                var logPath = Path.Combine(runFolder, folder, "agent.log");
                if (!File.Exists(logPath))
                    continue;
                var fullLogPath = Path.GetFullPath(logPath);
                var (mtime, size) = GetFileStats(fullLogPath);
                var live = isThisRunActive && liveStages.Contains(activeStage);
                var msgPath = Path.Combine(Path.GetDirectoryName(fullLogPath)!, "message.txt");
                AddSource(
                    new KanbanActivitySource(
                        Id: fullLogPath,
                        Title: title,
                        Subtitle: live ? "En cours" : ShortTime(mtime),
                        Kind: KanbanActivitySourceKind.Unblocker,
                        FilePath: fullLogPath,
                        MessagePath: File.Exists(msgPath) ? msgPath : null,
                        ModifiedAt: mtime,
                        IsLive: live),
                    size);
            }
        }

        // 2. Run agent logs + checks + proofs under runs/<jobId>/
        var latestAttemptDir = GetLatestAttemptDirectoryName(runDir);
        var fullRunDir = Path.GetFullPath(runDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

        foreach (var logPath in DiscoverRunLogs(runDir))
        {
            var fullLogPath = Path.GetFullPath(logPath);
            var (mtime, size) = GetFileStats(fullLogPath);

            var rel = fullLogPath.StartsWith(fullRunDir + Path.DirectorySeparatorChar, StringComparison.Ordinal)
                ? fullLogPath[(fullRunDir.Length + 1)..]
                : Path.GetFileName(fullLogPath);
            var parts = rel.Split([Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar], StringSplitOptions.RemoveEmptyEntries);
            var attemptPrefix = parts.FirstOrDefault(static p => p.StartsWith("attempt-", StringComparison.Ordinal));
            string? attemptNumber = null;
            if (attemptPrefix is not null)
            {
                var dashIdx = attemptPrefix.IndexOf('-');
                if (dashIdx >= 0 && dashIdx + 1 < attemptPrefix.Length)
                    attemptNumber = attemptPrefix[(dashIdx + 1)..];
            }

            var fileName = Path.GetFileName(fullLogPath);
            var isAgentLog = string.Equals(fileName, "agent.log", StringComparison.OrdinalIgnoreCase);
            KanbanActivitySourceKind kind;
            string title;
            if (isAgentLog)
            {
                kind = KanbanActivitySourceKind.Agent;
                title = AgentTitle(parts);
            }
            else if (parts.Contains("checks", StringComparer.OrdinalIgnoreCase))
            {
                kind = KanbanActivitySourceKind.Check;
                title = $"Test · {Path.GetFileNameWithoutExtension(fullLogPath)}";
            }
            else
            {
                kind = KanbanActivitySourceKind.Check;
                var parentName = Path.GetFileName(Path.GetDirectoryName(fullLogPath) ?? "");
                var stem = Path.GetFileNameWithoutExtension(fullLogPath);
                title = string.Equals(parentName, "proofs", StringComparison.OrdinalIgnoreCase)
                    ? $"Preuve · {stem}"
                    : $"Preuve · {parentName}";
            }

            var inLatestAttempt = attemptPrefix is not null &&
                                  string.Equals(attemptPrefix, latestAttemptDir, StringComparison.Ordinal);
            var isLive = isControllerLive && inLatestAttempt && isAgentLog && !LogLooksFinished(fullLogPath);
            var attemptTag = !string.IsNullOrEmpty(attemptNumber) ? $"T{attemptNumber}" : null;

            string subtitle;
            if (isLive)
                subtitle = attemptTag is not null ? $"{attemptTag} · En cours" : "En cours";
            else if (attemptTag is not null)
                subtitle = $"{attemptTag} · {ShortTime(mtime)}";
            else
                subtitle = ShortTime(mtime);

            var msgPath = Path.Combine(Path.GetDirectoryName(fullLogPath)!, "message.txt");
            AddSource(
                new KanbanActivitySource(
                    Id: fullLogPath,
                    Title: title,
                    Subtitle: subtitle,
                    Kind: kind,
                    FilePath: fullLogPath,
                    MessagePath: isAgentLog && File.Exists(msgPath) ? msgPath : null,
                    ModifiedAt: mtime,
                    IsLive: isLive),
                size);
        }

        // 3. Merge agent logs under merge-runs/<sha256(slug)>/pr-<N>/*/agent.log
        if (!string.IsNullOrWhiteSpace(repoSlug) && prNumbers.Count > 0)
        {
            var slugHash = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(repoSlug.ToLowerInvariant())));
            var mergeDir = Path.Combine(SfHomePath, "merge-runs", slugHash);
            var mergeLive = IsLockHeld(Path.Combine(mergeDir, "lock"));

            foreach (var prNum in prNumbers.OrderByDescending(static n => n))
            {
                var prDir = Path.Combine(mergeDir, $"pr-{prNum}");
                if (!Directory.Exists(prDir))
                    continue;

                IEnumerable<string> childDirs;
                try { childDirs = Directory.EnumerateDirectories(prDir); }
                catch { continue; }

                foreach (var childDir in childDirs)
                {
                    var childName = Path.GetFileName(childDir);
                    if (childName.StartsWith('.'))
                        continue;
                    var logPath = Path.Combine(childDir, "agent.log");
                    if (!File.Exists(logPath))
                        continue;

                    var fullLogPath = Path.GetFullPath(logPath);
                    var (mtime, size) = GetFileStats(fullLogPath);
                    var live = mergeLive && !LogLooksFinished(fullLogPath);
                    var isConflict = childName.StartsWith("conflict-", StringComparison.OrdinalIgnoreCase);
                    var title = isConflict ? $"Conflit · PR #{prNum}" : $"Fusion · PR #{prNum}";
                    var msgPath = Path.Combine(childDir, "message.txt");

                    AddSource(
                        new KanbanActivitySource(
                            Id: fullLogPath,
                            Title: title,
                            Subtitle: live ? "En cours" : ShortTime(mtime),
                            Kind: KanbanActivitySourceKind.Merger,
                            FilePath: fullLogPath,
                            MessagePath: File.Exists(msgPath) ? msgPath : null,
                            ModifiedAt: mtime,
                            IsLive: live),
                        size);
                }
            }
        }

        discovered.Sort(static (lhs, rhs) =>
        {
            if (lhs.IsLive != rhs.IsLive)
                return lhs.IsLive ? -1 : 1;
            return rhs.ModifiedAt.CompareTo(lhs.ModifiedAt);
        });

        string timelineSubtitle;
        if (isControllerLive || activeUnblock is not null)
            timelineSubtitle = "En cours";
        else if (timeline.Count == 0)
            timelineSubtitle = FrenchState(state);
        else
            timelineSubtitle = $"{timeline.Count} événements";

        var timelineSource = new KanbanActivitySource(
            Id: "timeline",
            Title: "Journal",
            Subtitle: timelineSubtitle,
            Kind: KanbanActivitySourceKind.Timeline,
            FilePath: null,
            MessagePath: null,
            ModifiedAt: discovered.Count > 0 ? discovered[0].ModifiedAt : DateTimeOffset.MinValue,
            IsLive: false);

        List<KanbanActivitySource> allSources = [timelineSource, .. discovered];

        var fpBuilder = new StringBuilder();
        fpBuilder.Append(jobId).Append('|')
                 .Append(state).Append('|')
                 .Append(attempt).Append('|')
                 .Append(isControllerLive ? '1' : '0').Append('|')
                 .Append(timeline.Count > 0 ? timeline[0].Seq : 0).Append('|')
                 .Append(unblockRuns.Count).Append('|')
                 .Append(activeUnblock?.RunId ?? "").Append('|')
                 .Append(activeUnblock?.Stage ?? "");

        foreach (var src in discovered)
        {
            var size = sizeById.GetValueOrDefault(src.Id, 0);
            var mtimeSec = src.ModifiedAt > DateTimeOffset.MinValue ? src.ModifiedAt.ToUnixTimeSeconds() : 0;
            fpBuilder.Append('|')
                     .Append(src.Id).Append(':')
                     .Append(mtimeSec).Append(':')
                     .Append(size).Append(':')
                     .Append(src.IsLive ? '1' : '0');
        }

        return new KanbanTaskActivitySnapshot(
            jobId: jobId,
            state: state,
            attempt: attempt,
            isControllerLive: isControllerLive,
            feedback: feedback,
            planTasks: planTasks,
            planCriteria: planCriteria,
            timeline: timeline,
            unblockRuns: unblockRuns,
            sources: allSources,
            fingerprint: fpBuilder.ToString());
    }

    public KanbanParsedLog LoadLocalSourceContent(
        KanbanActivitySource source,
        KanbanTaskActivitySnapshot snapshot,
        int maxBytes = DefaultTailBytes)
    {
        ArgumentNullException.ThrowIfNull(source);
        ArgumentNullException.ThrowIfNull(snapshot);

        if (source.Kind == KanbanActivitySourceKind.Timeline)
        {
            var md = FormatTimelineMarkdown(snapshot);
            return new KanbanParsedLog(
                Model: null,
                StatusBadge: FrenchState(snapshot.State),
                IsFinished: !snapshot.IsControllerLive && !snapshot.HasLiveAgent,
                Markdown: md,
                RawText: md);
        }

        if (string.IsNullOrWhiteSpace(source.FilePath))
            return new KanbanParsedLog(null, null, true, "_Aucune sortie disponible._", "");

        var raw = ReadTailUtf8(source.FilePath, maxBytes);
        if (string.IsNullOrWhiteSpace(raw))
        {
            var emptyMsg = source.IsLive ? "_Démarrage de l’agent…_" : "_Journal vide._";
            return new KanbanParsedLog(null, source.IsLive ? "En cours" : null, !source.IsLive, emptyMsg, "");
        }
        return KanbanAgentLogParser.Parse(raw, isLiveHint: source.IsLive);
    }

    public static KanbanActivitySource? PickSelectedSource(
        KanbanTaskActivitySnapshot snapshot,
        string? currentSourceId = null,
        bool userSelected = false)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        if (!string.IsNullOrEmpty(currentSourceId))
        {
            var exact = snapshot.Sources.FirstOrDefault(s => string.Equals(s.Id, currentSourceId, StringComparison.Ordinal));
            if (exact is not null)
            {
                if (userSelected)
                    return exact;
                if (!exact.IsLive && snapshot.Sources.FirstOrDefault(static s => s.IsLive) is { } live)
                    return live;
                return exact;
            }
        }
        if (snapshot.Sources.FirstOrDefault(static s => s.IsLive) is { } liveSource)
            return liveSource;
        if (snapshot.Sources.FirstOrDefault(static s => s.Kind != KanbanActivitySourceKind.Timeline) is { } latestAgent)
            return latestAgent;
        return snapshot.Sources.FirstOrDefault();
    }

    // MARK: - Remote JSON Payload Decoder

    public static KanbanTaskActivitySnapshot ParseRemoteActivitySnapshot(ReadOnlySpan<byte> utf8Json, string fallbackJobId = "")
    {
        using var doc = JsonDocument.Parse(utf8Json.ToArray());
        var root = doc.RootElement;

        var jobId = GetStr(root, "job_id") is { Length: > 0 } j ? j : fallbackJobId;
        var state = GetStr(root, "state") is { Length: > 0 } s ? s : "unknown";
        var attempt = GetInt(root, "attempt");
        var isControllerLive = GetBool(root, "is_controller_live");
        var feedback = KanbanTicket.CleanedOptional(GetStr(root, "feedback"));
        var activeUbRunId = KanbanTicket.CleanedOptional(GetStr(root, "active_unblock_run_id"));
        var activeUbStage = KanbanTicket.CleanedOptional(GetStr(root, "active_unblock_stage"));

        var planTasks = new List<KanbanPlanTask>();
        if (root.TryGetProperty("plan_tasks", out var ptEl) && ptEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in ptEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                var id = GetStr(item, "id");
                if (id.Length > 0)
                    planTasks.Add(new KanbanPlanTask(id, GetStr(item, "instructions")));
            }
        }

        var planCriteria = new List<string>();
        if (root.TryGetProperty("plan_criteria", out var pcEl) && pcEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in pcEl.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { } c)
                    planCriteria.Add(c);
            }
        }

        var timeline = new List<KanbanTimelineEntry>();
        if (root.TryGetProperty("events", out var evEl) && evEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in evEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                var kind = GetStr(item, "kind");
                var detail = GetStr(item, "detail");
                if (FormatEventSummary(kind, detail) is { } summary)
                    timeline.Add(new KanbanTimelineEntry(GetInt(item, "seq"), GetStr(item, "time"), kind, summary));
            }
        }

        var unblockRuns = new List<KanbanUnblockSummary>();
        if (root.TryGetProperty("unblock_runs", out var ubEl) && ubEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in ubEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                unblockRuns.Add(new KanbanUnblockSummary(
                    Id: GetStr(item, "id"),
                    State: GetStr(item, "state"),
                    Action: GetStr(item, "action"),
                    Summary: GetStr(item, "summary"),
                    SfCommit: GetStr(item, "sf_commit"),
                    SfBranch: GetStr(item, "sf_branch"),
                    Error: GetStr(item, "error"),
                    CreatedAt: GetStr(item, "created_at")));
            }
        }

        var discovered = new List<KanbanActivitySource>();
        var sizeById = new Dictionary<string, long>(StringComparer.Ordinal);
        if (root.TryGetProperty("sources", out var srcEl) && srcEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in srcEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                var path = GetStr(item, "path");
                var title = GetStr(item, "title");
                var kind = KanbanActivitySourceKindExtensions.Parse(GetStr(item, "kind"));
                var mtimeEpoch = item.TryGetProperty("mtime", out var mEl) && mEl.ValueKind == JsonValueKind.Number && mEl.TryGetDouble(out var md)
                    ? md
                    : 0.0;
                var mtime = mtimeEpoch > 0
                    ? DateTimeOffset.UnixEpoch.AddSeconds(mtimeEpoch)
                    : DateTimeOffset.MinValue;
                var size = item.TryGetProperty("size", out var szEl) && szEl.ValueKind == JsonValueKind.Number && szEl.TryGetInt64(out var sz)
                    ? sz
                    : 0L;
                var isLive = GetBool(item, "is_live");
                var attemptTag = KanbanTicket.CleanedOptional(GetStr(item, "attempt_tag"));
                var messagePath = KanbanTicket.CleanedOptional(GetStr(item, "message_path"));

                string subtitle;
                if (isLive)
                    subtitle = attemptTag is not null ? $"{attemptTag} · En cours" : "En cours";
                else if (attemptTag is not null)
                    subtitle = $"{attemptTag} · {ShortTime(mtime)}";
                else
                    subtitle = ShortTime(mtime);

                var src = new KanbanActivitySource(
                    Id: path,
                    Title: title,
                    Subtitle: subtitle,
                    Kind: kind,
                    FilePath: path,
                    MessagePath: messagePath,
                    ModifiedAt: mtime,
                    IsLive: isLive);
                discovered.Add(src);
                sizeById[src.Id] = size;
            }
        }

        discovered.Sort(static (lhs, rhs) =>
        {
            if (lhs.IsLive != rhs.IsLive)
                return lhs.IsLive ? -1 : 1;
            return rhs.ModifiedAt.CompareTo(lhs.ModifiedAt);
        });

        string timelineSubtitle;
        if (isControllerLive || activeUbRunId is not null)
            timelineSubtitle = "En cours";
        else if (timeline.Count == 0)
            timelineSubtitle = FrenchState(state);
        else
            timelineSubtitle = $"{timeline.Count} événements";

        var timelineSource = new KanbanActivitySource(
            Id: "timeline",
            Title: "Journal",
            Subtitle: timelineSubtitle,
            Kind: KanbanActivitySourceKind.Timeline,
            FilePath: null,
            MessagePath: null,
            ModifiedAt: discovered.Count > 0 ? discovered[0].ModifiedAt : DateTimeOffset.MinValue,
            IsLive: false);

        List<KanbanActivitySource> allSources = [timelineSource, .. discovered];

        var fp = new StringBuilder();
        fp.Append(jobId).Append('|')
          .Append(state).Append('|')
          .Append(attempt).Append('|')
          .Append(isControllerLive ? '1' : '0').Append('|')
          .Append(timeline.Count > 0 ? timeline[0].Seq : 0).Append('|')
          .Append(unblockRuns.Count).Append('|')
          .Append(activeUbRunId ?? "").Append('|')
          .Append(activeUbStage ?? "");

        foreach (var src in discovered)
        {
            var size = sizeById.GetValueOrDefault(src.Id, 0);
            var mtimeSec = src.ModifiedAt > DateTimeOffset.MinValue ? src.ModifiedAt.ToUnixTimeSeconds() : 0;
            fp.Append('|')
              .Append(src.Id).Append(':')
              .Append(mtimeSec).Append(':')
              .Append(size).Append(':')
              .Append(src.IsLive ? '1' : '0');
        }

        return new KanbanTaskActivitySnapshot(
            jobId: jobId,
            state: state,
            attempt: attempt,
            isControllerLive: isControllerLive,
            feedback: feedback,
            planTasks: planTasks,
            planCriteria: planCriteria,
            timeline: timeline,
            unblockRuns: unblockRuns,
            sources: allSources,
            fingerprint: fp.ToString());
    }

    // MARK: - Log Discovery & Bounded UTF-8 Tail

    public static string ReadTailUtf8(string filePath, int maxBytes = DefaultTailBytes)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
            return "";

        var clamped = Math.Clamp(maxBytes, 1024, MaxTailBytes);
        try
        {
            using var stream = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            var endOffset = stream.Length;
            if (endOffset <= 0)
                return "";
            var startOffset = Math.Max(0L, endOffset - clamped);
            stream.Seek(startOffset, SeekOrigin.Begin);
            var count = (int)(endOffset - startOffset);
            var buffer = new byte[count];
            var totalRead = 0;
            while (totalRead < count)
            {
                var read = stream.Read(buffer, totalRead, count - totalRead);
                if (read <= 0)
                    break;
                totalRead += read;
            }
            var text = Encoding.UTF8.GetString(buffer, 0, totalRead);
            if (startOffset > 0)
            {
                var nl = text.IndexOf('\n');
                if (nl >= 0)
                    text = text[(nl + 1)..];
            }
            return text;
        }
        catch
        {
            return "";
        }
    }

    private (string RunId, string Stage)? GetActiveUnblockState(string jobId)
    {
        var jobsDir = Path.Combine(SfHomePath, "unblock", "jobs");
        var jobLock = Path.Combine(jobsDir, $"{jobId}.lock");
        if (IsLockHeld(jobLock))
        {
            var jsonPath = Path.Combine(jobsDir, $"{jobId}.json");
            if (File.Exists(jsonPath) && TryParseJsonObject(SafeReadAllText(jsonPath), out var doc))
            {
                using (doc)
                {
                    var runId = GetStr(doc.RootElement, "run_id");
                    if (runId.Length > 0)
                    {
                        var stage = GetStr(doc.RootElement, "stage");
                        return (runId, stage.Length > 0 ? stage : "diagnosing");
                    }
                }
            }
        }

        var legacyLock = Path.Combine(SfHomePath, "unblock", "unblocker.lock");
        if (IsLockHeld(legacyLock))
        {
            var activeJson = Path.Combine(SfHomePath, "unblock", "active.json");
            if (File.Exists(activeJson) && TryParseJsonObject(SafeReadAllText(activeJson), out var doc))
            {
                using (doc)
                {
                    if (string.Equals(GetStr(doc.RootElement, "job_id"), jobId, StringComparison.Ordinal))
                    {
                        var runId = GetStr(doc.RootElement, "run_id");
                        if (runId.Length > 0)
                        {
                            var stage = GetStr(doc.RootElement, "stage");
                            return (runId, stage.Length > 0 ? stage : "diagnosing");
                        }
                    }
                }
            }
        }
        return null;
    }

    private static string? GetLatestAttemptDirectoryName(string runDir)
    {
        if (!Directory.Exists(runDir))
            return null;

        string? best = null;
        var bestNum = -1;
        try
        {
            foreach (var dir in Directory.EnumerateDirectories(runDir))
            {
                var name = Path.GetFileName(dir);
                if (!name.StartsWith("attempt-", StringComparison.Ordinal))
                    continue;
                var parts = name.Split('-');
                var num = parts.Length > 1 && int.TryParse(parts[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed)
                    ? parsed
                    : 0;
                if (best is null || num > bestNum || (num == bestNum && string.CompareOrdinal(name, best) > 0))
                {
                    best = name;
                    bestNum = num;
                }
            }
        }
        catch
        {
            return best;
        }
        return best;
    }

    private static List<string> DiscoverRunLogs(string runDir)
    {
        var results = new List<string>();
        if (!Directory.Exists(runDir))
            return results;

        IEnumerable<string> topEntries;
        try { topEntries = Directory.EnumerateDirectories(runDir); }
        catch { return results; }

        foreach (var entry in topEntries)
        {
            var name = Path.GetFileName(entry);
            if (name.StartsWith('.'))
                continue;

            if (name.StartsWith("attempt-", StringComparison.Ordinal))
            {
                ScanAttemptDirectory(entry, results);
            }
            else if (name.StartsWith("chat-", StringComparison.Ordinal))
            {
                var chatLog = Path.Combine(entry, "agent.log");
                if (File.Exists(chatLog))
                    results.Add(chatLog);
            }
            else if (name.StartsWith("pr-", StringComparison.Ordinal))
            {
                var designDir = Path.Combine(entry, "design");
                if (Directory.Exists(designDir))
                {
                    try
                    {
                        foreach (var rev in Directory.EnumerateDirectories(designDir))
                        {
                            if (Path.GetFileName(rev).StartsWith("review-", StringComparison.Ordinal))
                            {
                                var revLog = Path.Combine(rev, "agent.log");
                                if (File.Exists(revLog))
                                    results.Add(revLog);
                            }
                        }
                    }
                    catch { /* ignore unreadable review folders */ }
                }
            }
        }
        return results;
    }

    private static void ScanAttemptDirectory(string attemptDir, List<string> results)
    {
        IEnumerable<string> children;
        try { children = Directory.EnumerateDirectories(attemptDir); }
        catch { return; }

        foreach (var child in children)
        {
            var cname = Path.GetFileName(child);
            if (cname.StartsWith('.') || SkippedAttemptDirectories.Contains(cname))
                continue;

            var directAgentLog = Path.Combine(child, "agent.log");
            if (File.Exists(directAgentLog))
                results.Add(directAgentLog);

            if (string.Equals(cname, "bug-hunt", StringComparison.OrdinalIgnoreCase))
            {
                var bhLog = Path.Combine(child, "agent", "agent.log");
                if (File.Exists(bhLog))
                    results.Add(bhLog);
            }
            else if (string.Equals(cname, "design", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    foreach (var rev in Directory.EnumerateDirectories(child))
                    {
                        if (Path.GetFileName(rev).StartsWith("review-", StringComparison.Ordinal))
                        {
                            var revLog = Path.Combine(rev, "agent.log");
                            if (File.Exists(revLog))
                                results.Add(revLog);
                        }
                    }
                }
                catch { }
            }
            else if (string.Equals(cname, "checks", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    foreach (var file in Directory.EnumerateFiles(child, "*.log"))
                    {
                        if (!Path.GetFileName(file).StartsWith('.'))
                            results.Add(file);
                    }
                }
                catch { }
            }
            else if (string.Equals(cname, "proofs", StringComparison.OrdinalIgnoreCase))
            {
                WalkProofLogs(child, results);
            }
        }
    }

    private static void WalkProofLogs(string directory, List<string> results)
    {
        try
        {
            foreach (var file in Directory.EnumerateFiles(directory, "*.log"))
            {
                if (!Path.GetFileName(file).StartsWith('.'))
                    results.Add(file);
            }
            foreach (var sub in Directory.EnumerateDirectories(directory))
            {
                var subName = Path.GetFileName(sub);
                if (subName.StartsWith('.') ||
                    string.Equals(subName, "checkout", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(subName, "node_modules", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                WalkProofLogs(sub, results);
            }
        }
        catch
        {
            // Skip inaccessible subdirectories.
        }
    }

    public static string AgentTitle(IReadOnlyList<string> relativeParts)
    {
        if (relativeParts.Count < 2)
            return "Agent";
        var dir = relativeParts[^2];
        var grand = relativeParts.Count >= 3 ? relativeParts[^3] : "";
        if (string.Equals(grand, "bug-hunt", StringComparison.OrdinalIgnoreCase))
            return "Chasseur de bugs";
        if (dir.StartsWith("review-", StringComparison.OrdinalIgnoreCase))
            return "Revue design";
        if (dir.StartsWith("chat-", StringComparison.OrdinalIgnoreCase))
            return "Conversation";
        return dir switch
        {
            "coordinator" => "Coordinateur",
            "coordinator-repair" => "Coordinateur · réparation",
            "reviewer" => "Vérificateur",
            "diagnostician" => "Diagnostic",
            "revision-router" => "Révision",
            _ when dir.StartsWith("worker-", StringComparison.Ordinal) => $"Worker · {dir["worker-".Length..]}",
            _ => dir
        };
    }

    private static bool LogLooksFinished(string filePath)
    {
        var tail = ReadTailUtf8(filePath, 4096);
        if (tail.Length == 0)
            return false;

        var lines = tail.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var checkedCount = 0;
        for (var i = lines.Length - 1; i >= 0 && checkedCount < 6; i--, checkedCount++)
        {
            var line = lines[i];
            if (line.Contains("\"event\":\"result\"", StringComparison.Ordinal) ||
                line.Contains("\"event\": \"result\"", StringComparison.Ordinal) ||
                line.Contains("\"type\":\"result\"", StringComparison.Ordinal) ||
                line.Contains("\"type\": \"result\"", StringComparison.Ordinal) ||
                line.Contains("\"type\":\"turn.completed\"", StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static (DateTimeOffset ModifiedAt, long Size) GetFileStats(string path)
    {
        try
        {
            var info = new FileInfo(path);
            if (!info.Exists)
                return (DateTimeOffset.MinValue, 0);
            return (new DateTimeOffset(info.LastWriteTimeUtc, TimeSpan.Zero), info.Length);
        }
        catch
        {
            return (DateTimeOffset.MinValue, 0);
        }
    }

    public static string ShortTime(DateTimeOffset timestamp)
    {
        if (timestamp <= DateTimeOffset.MinValue)
            return "";
        return timestamp.ToLocalTime().ToString("HH:mm", CultureInfo.InvariantCulture);
    }

    public static int? ExtractPrNumber(string? url)
    {
        if (string.IsNullOrWhiteSpace(url))
            return null;
        var match = PullNumberRegex().Match(url);
        return match.Success && int.TryParse(match.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var num)
            ? num
            : null;
    }

    // MARK: - French Labels & Timeline Formatting

    public static string FrenchState(string? state) => state switch
    {
        "queued" => "En file",
        "running" => "En cours",
        "retry" => "Nouvel essai",
        "verified" => "Vérifié",
        "approved" => "Approuvé",
        "pr_opened" => "PR ouverte",
        "merged" => "Fusionnée",
        "failed" => "Échec",
        "clarify" => "Question en attente",
        "design_resume" => "Reprise design",
        "verify_resume" => "Reprise vérification",
        "offline" => "Hors ligne",
        null or "" => "unknown",
        _ => state
    };

    public static string? FormatEventSummary(string kind, string detail)
    {
        detail ??= "";
        switch (kind)
        {
            case "duration":
            case "agent_spawned":
            case "agent_exited":
                return null;
            case "queued":
                return "Demande en file";
            case "running":
                return $"Tentative {detail} démarrée";
            case "coordinator_started":
                return "Coordinateur · analyse la demande et le dépôt";
            case "planned":
                return $"Plan prêt · {detail}";
            case "worker_started":
                return $"Worker démarré · `{detail}`";
            case "worker_finished":
            {
                if (TryParseJsonArray(detail, out var doc))
                {
                    using (doc)
                    {
                        var arr = doc.RootElement;
                        if (arr.GetArrayLength() >= 1 && arr[0].ValueKind == JsonValueKind.String)
                        {
                            var task = arr[0].GetString() ?? "";
                            var fileCount = arr.GetArrayLength() > 2 && arr[2].ValueKind == JsonValueKind.Array
                                ? arr[2].GetArrayLength()
                                : 0;
                            var plural = fileCount > 1 ? "s" : "";
                            return $"Worker terminé · `{task}` ({fileCount} fichier{plural})";
                        }
                    }
                }
                return "Worker terminé";
            }
            case "integrated":
                return $"Candidat intégré · `{TruncatePrefix(detail, 10)}`";
            case "check_started":
            {
                if (TryParseJsonArray(detail, out var doc))
                {
                    using (doc)
                    {
                        var arr = doc.RootElement;
                        if (arr.GetArrayLength() > 1 && arr[1].ValueKind == JsonValueKind.Array)
                        {
                            var cmdParts = arr[1].EnumerateArray()
                                .Where(static x => x.ValueKind == JsonValueKind.String)
                                .Select(static x => x.GetString() ?? "");
                            return $"Test en cours · `{string.Join(' ', cmdParts)}`";
                        }
                    }
                }
                return "Test en cours";
            }
            case "check_passed":
                return "Tests réussis";
            case "review_started":
                return "Vérificateur · relit le candidat";
            case "verified":
                return $"Candidat vérifié · `{TruncatePrefix(detail, 10)}`";
            case "web_health":
            {
                if (TryParseJsonObject(detail, out var doc))
                {
                    using (doc)
                    {
                        var st = GetStr(doc.RootElement, "state");
                        var errCount = doc.RootElement.TryGetProperty("errors", out var errs) && errs.ValueKind == JsonValueKind.Array
                            ? errs.GetArrayLength()
                            : 0;
                        return errCount == 0
                            ? $"Santé web · {st}"
                            : $"Santé web · {st} ({errCount} erreur(s))";
                    }
                }
                return "Santé web";
            }
            case "bug_hunt":
            {
                if (TryParseJsonObject(detail, out var doc))
                {
                    using (doc)
                    {
                        var st = GetStr(doc.RootElement, "state");
                        var blockingCount = doc.RootElement.TryGetProperty("blocking", out var blk) && blk.ValueKind == JsonValueKind.Array
                            ? blk.GetArrayLength()
                            : 0;
                        return blockingCount == 0
                            ? $"Chasse aux bugs · {st}"
                            : $"Chasse aux bugs · {blockingCount} bloquant(s)";
                    }
                }
                return "Chasse aux bugs";
            }
            case "review_findings":
            {
                if (TryParseJsonObject(detail, out var doc))
                {
                    using (doc)
                    {
                        if (doc.RootElement.TryGetProperty("findings", out var fnd) && fnd.ValueKind == JsonValueKind.Array)
                            return $"Revue · {fnd.GetArrayLength()} point(s) signalé(s)";
                    }
                }
                return "Revue";
            }
            case "repair":
            {
                if (TryParseJsonObject(detail, out var doc))
                {
                    using (doc)
                    {
                        if (doc.RootElement.TryGetProperty("tasks", out var tsk) && tsk.ValueKind == JsonValueKind.Array)
                        {
                            var names = tsk.EnumerateArray()
                                .Where(static x => x.ValueKind == JsonValueKind.String)
                                .Select(static x => $"`{x.GetString()}`")
                                .ToArray();
                            if (names.Length > 0)
                                return $"Réparation ciblée · {string.Join(", ", names)}";
                        }
                    }
                }
                return "Réparation demandée";
            }
            case "retry":
                return $"Nouvel essai · {CompactLine(detail, 180)}";
            case "failed":
                return $"Échec · {CompactLine(detail, 220)}";
            case "paused":
                return $"Mis en pause · {CompactLine(detail, 180)}";
            case "resumed":
                return $"Reprise · {CompactLine(detail, 180)}";
            case "question":
                return $"Question · {CompactLine(detail, 200)}";
            case "answer":
                return $"Réponse utilisateur · {CompactLine(detail, 180)}";
            case "user_note":
                return $"Précision utilisateur · {CompactLine(detail, 180)}";
            case "revision_requested":
                return $"Révision demandée · {CompactLine(detail, 180)}";
            case "task_pr":
            {
                if (TryParseJsonObject(detail, out var doc))
                {
                    using (doc)
                    {
                        var task = GetStr(doc.RootElement, "task");
                        var url = GetStr(doc.RootElement, "url");
                        var err = GetStr(doc.RootElement, "error");
                        if (url.Length > 0)
                            return $"PR ouverte (`{task}`) · {url}";
                        if (err.Length > 0)
                            return $"PR (`{task}`) · {CompactLine(err, 160)}";
                    }
                }
                return "Publication PR";
            }
            case "pr_opened":
                return $"PR ouverte · {detail}";
            case "merged":
            case "task_pr_merged":
                return $"PR fusionnée · {detail}";
            case "interrupted":
                return $"Interrompu · {CompactLine(detail, 160)}";
            default:
                return string.IsNullOrEmpty(detail) ? kind : $"{kind} · {CompactLine(detail, 160)}";
        }
    }

    public static string FormatTimelineMarkdown(KanbanTaskActivitySnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        var lines = new List<string>();
        var liveText = snapshot.IsControllerLive ? " · contrôleur actif" : "";
        lines.Add($"### État · {FrenchState(snapshot.State)} (tentative {snapshot.Attempt}){liveText}");

        if (!string.IsNullOrWhiteSpace(snapshot.Feedback))
        {
            lines.Add("");
            lines.Add("> " + snapshot.Feedback.Replace("\n", "\n> ", StringComparison.Ordinal));
        }

        if (snapshot.UnblockRuns.Count > 0)
        {
            lines.Add("");
            lines.Add("### Débloqueur");
            foreach (var run in snapshot.UnblockRuns.Take(5))
            {
                var detail = $"**{run.State}**";
                if (!string.IsNullOrEmpty(run.Action))
                    detail += $" (`{run.Action}`)";
                if (!string.IsNullOrEmpty(run.SfCommit))
                    detail += $" · commit `{TruncatePrefix(run.SfCommit, 7)}`";
                if (!string.IsNullOrEmpty(run.Summary))
                    detail += $" — {run.Summary}";
                else if (!string.IsNullOrEmpty(run.Error))
                    detail += $" — {run.Error}";
                lines.Add($"- {detail}");
            }
        }

        if (snapshot.PlanTasks.Count > 0)
        {
            var plural = snapshot.PlanTasks.Count > 1 ? "s" : "";
            lines.Add("");
            lines.Add($"### Plan ({snapshot.PlanTasks.Count} tâche{plural})");
            foreach (var task in snapshot.PlanTasks)
            {
                lines.Add($"- `{task.Id}` — {CompactLine(task.Instructions, 180)}");
            }
        }

        if (snapshot.Timeline.Count > 0)
        {
            lines.Add("");
            lines.Add("### Journal");
            foreach (var entry in snapshot.Timeline.Take(60))
            {
                var clock = ExtractClockTime(entry.Time);
                var prefix = clock.Length == 0 ? "" : $"`{clock}` ";
                lines.Add($"- {prefix}{entry.Summary}");
            }
        }
        else
        {
            lines.Add("");
            lines.Add("_Aucun événement enregistré pour cette demande._");
        }

        return string.Join('\n', lines);
    }

    private static string ExtractClockTime(string iso)
    {
        if (string.IsNullOrEmpty(iso))
            return "";
        var tIdx = iso.IndexOf('T');
        if (tIdx < 0 || tIdx + 9 > iso.Length)
            return "";
        return iso.Substring(tIdx + 1, 8);
    }

    private static string TruncatePrefix(string value, int maxChars) =>
        value.Length <= maxChars ? value : value[..maxChars];

    private static string CompactLine(string raw, int limit)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return "";
        var single = string.Join(' ', raw.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        if (single.Length <= limit)
            return single;
        return single[..Math.Max(1, limit - 1)] + "…";
    }

    private static string SafeReadAllText(string path)
    {
        try { return File.ReadAllText(path, Encoding.UTF8); }
        catch { return ""; }
    }

    private static bool TryParseJsonObject(string raw, out JsonDocument doc)
    {
        doc = null!;
        if (string.IsNullOrWhiteSpace(raw))
            return false;
        try
        {
            var parsed = JsonDocument.Parse(raw);
            if (parsed.RootElement.ValueKind == JsonValueKind.Object)
            {
                doc = parsed;
                return true;
            }
            parsed.Dispose();
            return false;
        }
        catch
        {
            return false;
        }
    }

    private static bool TryParseJsonArray(string raw, out JsonDocument doc)
    {
        doc = null!;
        if (string.IsNullOrWhiteSpace(raw))
            return false;
        try
        {
            var parsed = JsonDocument.Parse(raw);
            if (parsed.RootElement.ValueKind == JsonValueKind.Array)
            {
                doc = parsed;
                return true;
            }
            parsed.Dispose();
            return false;
        }
        catch
        {
            return false;
        }
    }

    private static string GetStr(JsonElement obj, string key) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString() ?? ""
            : "";

    private static int GetInt(JsonElement obj, string key) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.Number && prop.TryGetInt32(out var v)
            ? v
            : 0;

    private static bool GetBool(JsonElement obj, string key) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.True;
}
