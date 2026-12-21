using System.Globalization;
using System.IO;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;

namespace Termiable.Core.SoftwareFactory;

public enum SFRoleChartMode
{
    Periodic = 0,
    Cumulative = 1
}

public static class SFRoleChartModeExtensions
{
    public static string DisplayLabel(this SFRoleChartMode mode) => mode switch
    {
        SFRoleChartMode.Cumulative => "Cumulé",
        _ => "Par période"
    };
}

public enum SFRoleBucketKind
{
    PerCall,
    ThirtyMinutes,
    OneHour,
    SixHours,
    OneDay
}

public static class SFRoleBucketKindExtensions
{
    public static string Label(this SFRoleBucketKind kind) => kind switch
    {
        SFRoleBucketKind.ThirtyMinutes => "30m",
        SFRoleBucketKind.OneHour => "1h",
        SFRoleBucketKind.SixHours => "6h",
        SFRoleBucketKind.OneDay => "1d",
        _ => "per-call"
    };

    public static int Seconds(this SFRoleBucketKind kind) => kind switch
    {
        SFRoleBucketKind.ThirtyMinutes => 1_800,
        SFRoleBucketKind.OneHour => 3_600,
        SFRoleBucketKind.SixHours => 21_600,
        SFRoleBucketKind.OneDay => 86_400,
        _ => 0
    };
}

public sealed record SFUsagePoint(
    DateTimeOffset Timestamp,
    string Project,
    string Role,
    long InputTokens,
    long OutputTokens,
    long ThinkingTokens,
    long CacheReadTokens,
    long CacheCreationTokens,
    double CostUsd)
{
    public long TotalTokens => InputTokens + OutputTokens + CacheReadTokens + CacheCreationTokens;
    public long UncachedTokens => InputTokens + OutputTokens;
}

public sealed record SFRoleChartSample(
    DateTimeOffset Timestamp,
    long Tokens,
    int Calls,
    double NormalizedX,
    double NormalizedY);

public sealed record SFRoleChartSeries(
    string Role,
    SFRoleChartMode Mode,
    SFRoleBucketKind BucketKind,
    long TotalTokens,
    long PeakTokens,
    double TotalCostUsd,
    int CallCount,
    DateTimeOffset StartDate,
    DateTimeOffset EndDate,
    uint NightColorRgb,
    uint DayColorRgb,
    IReadOnlyList<SFRoleChartSample> Samples)
{
    private static readonly CultureInfo FrenchCulture = CultureInfo.GetCultureInfo("fr-FR");

    public string BucketLabel => BucketKind.Label();
    public int BucketSeconds => BucketKind.Seconds();
    public long ScaleMaxTokens => Math.Max(1L, PeakTokens);

    public uint ColorFor(bool isNight) => isNight ? NightColorRgb : DayColorRgb;

    public string DefaultSummaryText
    {
        get
        {
            var tok = SoftwareFactoryFormat.FormatCompactTokens(TotalTokens);
            var callWord = CallCount == 1 ? "appel" : "appels";
            return $"{tok} tok · {CallCount} {callWord}";
        }
    }

    public string FormatHoverReadout(SFRoleChartSample sample)
    {
        var dateText = sample.Timestamp.ToLocalTime().ToString("d MMM HH:mm", FrenchCulture);
        var tokText = SoftwareFactoryFormat.FormatCompactTokens(sample.Tokens);
        return $"{dateText} · {tokText} tok";
    }

    public (string StartLabel, string EndLabel) FormatAxisDateLabels()
    {
        var spanHours = (EndDate - StartDate).TotalHours;
        var pattern = spanHours <= 48.0 ? "d MMM HH'h'" : "d MMM";
        var startText = StartDate.ToLocalTime().ToString(pattern, FrenchCulture);
        var endText = EndDate.ToLocalTime().ToString(pattern, FrenchCulture);
        return (startText, endText);
    }
}

/// <summary>
/// Loads chronological <c>agent_usage</c> records from <c>factory.sqlite3</c> locally via <see cref="SqliteReader"/>
/// or remotely over SSH / WSL via <c>python3 sqlite3</c>, and builds adaptive per-role time-series chart models
/// ready for WPF and GTK4/Cairo rendering.
/// </summary>
public static class SoftwareFactoryRoleCharts
{
    public const string UsageHistorySql =
        "SELECT created_at, project, role, input_tokens, output_tokens, thinking_tokens, " +
        "cache_read_tokens, cache_creation_tokens, cost_usd FROM agent_usage ORDER BY seq ASC";

    private const string RemoteUsagePythonScript = """
        import json, os, sqlite3, sys
        arg_home = sys.argv[1].strip() if len(sys.argv) > 1 else ""
        home = os.path.expanduser(arg_home or os.environ.get("SFACTORY_HOME", "").strip() or "~/.local/state/softwarefactory")
        path = os.path.join(home, "factory.sqlite3")
        if not os.path.isfile(path):
            sys.stdout.write("[]")
            raise SystemExit(0)
        try:
            con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=0.5)
            try:
                cur = con.execute("SELECT created_at, project, role, input_tokens, output_tokens, thinking_tokens, cache_read_tokens, cache_creation_tokens, cost_usd FROM agent_usage ORDER BY seq ASC")
                sys.stdout.write(json.dumps(cur.fetchall(), ensure_ascii=False))
            finally:
                con.close()
        except sqlite3.OperationalError:
            sys.stdout.write("[]")
        """;

    private static readonly (uint Night, uint Day)[] SeriesPalette =
    [
        (0xFF8204u, 0xFA500Fu), // Solar Orange
        (0x55B3FBu, 0x0074D9u), // Cobalt
        (0x5FD38Du, 0x1D7A42u), // Emerald
        (0xFFAF01u, 0xC97B00u), // Amber
        (0xC99CF4u, 0x7A3EB1u), // Violet
        (0x56D3C8u, 0x0F717Au), // Teal
        (0xFF6542u, 0xD93018u)  // Vermilion
    ];

    public static (uint Night, uint Day) PaletteForIndex(int index) =>
        SeriesPalette[Math.Abs(index) % SeriesPalette.Length];

    public static List<SFUsagePoint> LoadLocalUsageHistory(string? sfHomePath = null)
    {
        var baseDir = !string.IsNullOrWhiteSpace(sfHomePath)
            ? Path.GetFullPath(AppChannel.ExpandHome(sfHomePath))
            : AppChannel.SoftwareFactoryHome();
        var dbPath = Path.Combine(baseDir, "factory.sqlite3");
        using var db = SqliteReader.TryOpen(dbPath);
        if (db is null)
            return [];

        var rawRows = db.Query(
            UsageHistorySql,
            static row => (
                CreatedAt: row.GetString(0),
                Project: row.GetString(1) ?? "",
                Role: row.GetString(2) ?? "",
                Input: row.GetInt64(3),
                Output: row.GetInt64(4),
                Thinking: row.GetInt64(5),
                CacheRead: row.GetInt64(6),
                CacheCreation: row.GetInt64(7),
                CostUsd: row.GetDouble(8)));

        var points = new List<SFUsagePoint>(rawRows.Count);
        foreach (var r in rawRows)
        {
            if (string.IsNullOrWhiteSpace(r.Role))
                continue;
            if (KanbanDateCodec.TryParse(r.CreatedAt) is not { } timestamp)
                continue;
            points.Add(new SFUsagePoint(
                Timestamp: timestamp,
                Project: r.Project,
                Role: r.Role,
                InputTokens: r.Input,
                OutputTokens: r.Output,
                ThinkingTokens: r.Thinking,
                CacheReadTokens: r.CacheRead,
                CacheCreationTokens: r.CacheCreation,
                CostUsd: r.CostUsd));
        }
        return points;
    }

    public static async Task<List<SFUsagePoint>> LoadUsageHistoryAsync(
        KanbanMachineTarget target,
        string? sfHomePath = null,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(target);
        if (!target.IsRemote)
            return LoadLocalUsageHistory(sfHomePath);

        var homeLocation = target.ToExecutionLocation("~");
        var connections = target.MergeConnections();
        var homeArg = sfHomePath ?? "";

        var command = target.Kind == HostKind.Wsl
            ? homeLocation.Command(
                connections,
                "/bin/sh",
                "-c",
                ExecutionLocation.RemotePathExport + "exec python3 -c \"$1\" \"$2\"",
                "mimpli",
                RemoteUsagePythonScript,
                homeArg)
            : homeLocation.Command(connections, "python3", "-c", RemoteUsagePythonScript, homeArg);

        var stdout = await CommandRunner.Run(command, seconds: timeoutSeconds, cancellation: cancellation)
            .ConfigureAwait(false);
        return DecodeRemoteUsageRows(stdout);
    }

    public static List<SFUsagePoint> DecodeRemoteUsageRows(ReadOnlySpan<byte> utf8Json)
    {
        if (utf8Json.IsEmpty)
            return [];

        using var doc = JsonDocument.Parse(utf8Json.ToArray());
        if (doc.RootElement.ValueKind != JsonValueKind.Array)
            return [];

        var points = new List<SFUsagePoint>();
        foreach (var row in doc.RootElement.EnumerateArray())
        {
            if (row.ValueKind != JsonValueKind.Array || row.GetArrayLength() < 9)
                continue;
            var rawDate = row[0].ValueKind == JsonValueKind.String ? row[0].GetString() : null;
            var role = row[2].ValueKind == JsonValueKind.String ? row[2].GetString() ?? "" : "";
            if (string.IsNullOrWhiteSpace(role) || KanbanDateCodec.TryParse(rawDate) is not { } timestamp)
                continue;

            var project = row[1].ValueKind == JsonValueKind.String ? row[1].GetString() ?? "" : "";
            points.Add(new SFUsagePoint(
                Timestamp: timestamp,
                Project: project,
                Role: role,
                InputTokens: ReadLongCell(row[3]),
                OutputTokens: ReadLongCell(row[4]),
                ThinkingTokens: ReadLongCell(row[5]),
                CacheReadTokens: ReadLongCell(row[6]),
                CacheCreationTokens: ReadLongCell(row[7]),
                CostUsd: ReadDoubleCell(row[8])));
        }
        return points;
    }

    public static IReadOnlyList<SFRoleChartSeries> BuildSeries(
        IReadOnlyList<SFUsagePoint> points,
        string? project = null,
        SFRoleChartMode mode = SFRoleChartMode.Periodic)
    {
        if (points is null || points.Count == 0)
            return [];

        var filtered = !string.IsNullOrWhiteSpace(project)
            ? points.Where(p => string.Equals(p.Project, project.Trim(), StringComparison.OrdinalIgnoreCase)).ToList()
            : points.ToList();

        if (filtered.Count == 0)
            return [];

        filtered.Sort(static (lhs, rhs) => lhs.Timestamp.CompareTo(rhs.Timestamp));

        var globalStart = filtered[0].Timestamp;
        var globalEnd = filtered[^1].Timestamp;
        var spanSeconds = Math.Max(0.0, (globalEnd - globalStart).TotalSeconds);
        var sharedBucketKind = SelectBucketKind(spanSeconds);
        var bucketSeconds = sharedBucketKind.Seconds();

        var grouped = filtered
            .GroupBy(static p => p.Role, StringComparer.Ordinal)
            .Select(group => (
                Role: group.Key,
                Points: group.ToList(),
                TotalTokens: group.Sum(static p => p.TotalTokens)))
            .OrderByDescending(static g => g.TotalTokens)
            .ThenBy(static g => g.Role, StringComparer.Ordinal)
            .ToList();

        var result = new List<SFRoleChartSeries>(grouped.Count);

        for (var seriesIdx = 0; seriesIdx < grouped.Count; seriesIdx++)
        {
            var (role, rolePoints, totalTokens) = grouped[seriesIdx];
            var callCount = rolePoints.Count;
            var totalCost = rolePoints.Sum(static p => p.CostUsd);
            var effectiveKind = bucketSeconds <= 0 || rolePoints.Count <= 1
                ? SFRoleBucketKind.PerCall
                : sharedBucketKind;

            var rawSamples = new List<(DateTimeOffset Timestamp, long Tokens, int Calls)>();
            if (effectiveKind == SFRoleBucketKind.PerCall)
            {
                var running = 0L;
                foreach (var p in rolePoints)
                {
                    running += p.TotalTokens;
                    rawSamples.Add((
                        p.Timestamp,
                        mode == SFRoleChartMode.Cumulative ? running : p.TotalTokens,
                        1));
                }
            }
            else
            {
                var step = (double)bucketSeconds;
                var firstBucket = Math.Floor(globalStart.ToUnixTimeSeconds() / step) * step;
                var lastBucket = Math.Floor(globalEnd.ToUnixTimeSeconds() / step) * step;

                var sumsByBucket = new Dictionary<long, (long Tokens, int Calls)>();
                foreach (var p in rolePoints)
                {
                    var key = (long)(Math.Floor(p.Timestamp.ToUnixTimeSeconds() / step) * step);
                    var existing = sumsByBucket.GetValueOrDefault(key, (Tokens: 0L, Calls: 0));
                    sumsByBucket[key] = (existing.Tokens + p.TotalTokens, existing.Calls + 1);
                }

                var bucketCount = Math.Max(1, (int)Math.Round((lastBucket - firstBucket) / step) + 1);
                var running = 0L;
                if (bucketCount <= 120)
                {
                    for (var i = 0; i < bucketCount; i++)
                    {
                        var key = (long)Math.Round(firstBucket + i * step);
                        var entry = sumsByBucket.GetValueOrDefault(key, (Tokens: 0L, Calls: 0));
                        running += entry.Tokens;
                        rawSamples.Add((
                            DateTimeOffset.FromUnixTimeSeconds(key),
                            mode == SFRoleChartMode.Cumulative ? running : entry.Tokens,
                            entry.Calls));
                    }
                }
                else
                {
                    foreach (var key in sumsByBucket.Keys.OrderBy(static k => k))
                    {
                        var entry = sumsByBucket[key];
                        running += entry.Tokens;
                        rawSamples.Add((
                            DateTimeOffset.FromUnixTimeSeconds(key),
                            mode == SFRoleChartMode.Cumulative ? running : entry.Tokens,
                            entry.Calls));
                    }
                }
            }

            var peakTokens = rawSamples.Count > 0 ? rawSamples.Max(static s => s.Tokens) : 0L;
            var scaleMax = Math.Max(1L, peakTokens);
            var samples = new List<SFRoleChartSample>(rawSamples.Count);
            for (var i = 0; i < rawSamples.Count; i++)
            {
                var s = rawSamples[i];
                var normX = rawSamples.Count <= 1 ? 0.5 : (double)i / (rawSamples.Count - 1);
                var normY = Math.Clamp((double)s.Tokens / scaleMax, 0.0, 1.0);
                samples.Add(new SFRoleChartSample(s.Timestamp, s.Tokens, s.Calls, normX, normY));
            }

            var (nightRgb, dayRgb) = PaletteForIndex(seriesIdx);
            result.Add(new SFRoleChartSeries(
                Role: role,
                Mode: mode,
                BucketKind: effectiveKind,
                TotalTokens: totalTokens,
                PeakTokens: peakTokens,
                TotalCostUsd: totalCost,
                CallCount: callCount,
                StartDate: samples.Count > 0 ? samples[0].Timestamp : globalStart,
                EndDate: samples.Count > 0 ? samples[^1].Timestamp : globalEnd,
                NightColorRgb: nightRgb,
                DayColorRgb: dayRgb,
                Samples: samples));
        }

        return result;
    }

    public static SFRoleBucketKind SelectBucketKind(double spanSeconds)
    {
        if (spanSeconds < 1_800.0) return SFRoleBucketKind.PerCall;          // < 30 min: per-call
        if (spanSeconds <= 6.0 * 3_600.0) return SFRoleBucketKind.ThirtyMinutes; // <= 6h: 30m
        if (spanSeconds <= 72.0 * 3_600.0) return SFRoleBucketKind.OneHour;  // <= 3d: 1h
        if (spanSeconds <= 14.0 * 86_400.0) return SFRoleBucketKind.SixHours; // <= 14d: 6h
        return SFRoleBucketKind.OneDay;                                       // > 14d: 1d
    }

    private static long ReadLongCell(JsonElement el) =>
        el.ValueKind == JsonValueKind.Number && el.TryGetInt64(out var v)
            ? v
            : el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out var d) && double.IsFinite(d)
                ? (long)d
                : 0L;

    private static double ReadDoubleCell(JsonElement el) =>
        el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out var d) && double.IsFinite(d)
            ? d
            : 0.0;
}
