using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

public sealed class CtoCompactionExchange
{
    [JsonPropertyName("user")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? User { get; set; }

    [JsonPropertyName("assistant")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Assistant { get; set; }

    public CtoCompactionExchange() { }

    public CtoCompactionExchange(string? user = null, string? assistant = null)
    {
        User = user;
        Assistant = assistant;
    }
}

public sealed class CtoContextCompactionHandoff
{
    [JsonPropertyName("summary")]
    public string Summary { get; set; } = "";

    [JsonPropertyName("recentExchanges")]
    public List<CtoCompactionExchange> RecentExchanges { get; set; } = [];

    [JsonPropertyName("previousContextTokens")]
    public int PreviousContextTokens { get; set; }

    [JsonPropertyName("createdAt")]
    [JsonConverter(typeof(Iso8601DateTimeOffsetJsonConverter))]
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;

    public CtoContextCompactionHandoff() { }

    public CtoContextCompactionHandoff(
        string summary,
        IEnumerable<CtoCompactionExchange>? recentExchanges = null,
        int previousContextTokens = 0,
        DateTimeOffset? createdAt = null)
    {
        Summary = summary;
        RecentExchanges = recentExchanges is null ? [] : [.. recentExchanges];
        PreviousContextTokens = Math.Max(0, previousContextTokens);
        CreatedAt = createdAt ?? DateTimeOffset.UtcNow;
    }
}

public sealed record CtoCompactionEvaluation(
    bool ShouldCompact,
    int ContextTokens,
    int? EffectiveThreshold,
    int? ContextWindow);

/// <summary>
/// Transparent CTO context rotation / compaction policy, summary builder, and helpers.
/// Mirrors <c>Sources/ChatableModule/CTOContextCompaction.swift</c>.
/// </summary>
public static class CtoContextCompaction
{
    public const int DefaultThresholdTokens = 200_000;
    public const double ContextWindowSafetyRatio = 0.85;
    public const int MaxRecentExchanges = 4;
    public const int MaxExchangeMessageChars = 1_500;
    public const int MaxSummaryChars = 4_000;
    public static readonly TimeSpan DefaultSummaryTimeout = TimeSpan.FromSeconds(45);
    public const string SeparatorPrefix = "Contexte compacté · nouveau thread";

    public static IReadOnlyList<int> PresetThresholds { get; } =
        [0, 100_000, 150_000, 200_000, 300_000, 500_000];

    public static int NormalizedThreshold(int value) => Math.Max(0, value);

    public static string ThresholdLabel(int tokens)
    {
        if (tokens <= 0)
            return "Désactivé";
        if (tokens >= 1_000_000 && tokens % 1_000_000 == 0)
            return $"{tokens / 1_000_000} M";
        if (tokens >= 1_000 && tokens % 1_000 == 0)
            return $"{tokens / 1_000} k";
        return ChatableUsageSummary.FormatTokenCount(tokens);
    }

    public static int? EffectiveThresholdTokens(int configuredThreshold, int? contextWindow)
    {
        if (configuredThreshold <= 0)
            return null;
        if (contextWindow is > 0)
        {
            var clampedWindow = Math.Max(1, (int)(contextWindow.Value * ContextWindowSafetyRatio));
            return Math.Min(configuredThreshold, clampedWindow);
        }
        return configuredThreshold;
    }

    public static int ContextLoadTokens(ChatableUsageSummary? usage)
    {
        if (usage is null)
            return 0;
        return usage.TotalContextTokens > 0 ? usage.TotalContextTokens : usage.TotalTokens;
    }

    public static CtoCompactionEvaluation Evaluate(
        ChatableUsageSummary? usage,
        ChatableAgentKind agent,
        string? modelHint,
        int configuredThreshold)
    {
        var window = (usage ?? new ChatableUsageSummary()).EffectiveContextWindow(agent, modelHint);
        var effective = EffectiveThresholdTokens(configuredThreshold, window);
        var load = ContextLoadTokens(usage);
        if (effective is null)
            return new CtoCompactionEvaluation(false, load, null, window);
        return new CtoCompactionEvaluation(load >= effective.Value, load, effective.Value, window);
    }

    public static bool TryParseManualCommand(string? rawText, out string? focus)
    {
        focus = null;
        if (string.IsNullOrWhiteSpace(rawText))
            return false;
        var trimmed = rawText.Trim();
        if (!trimmed.StartsWith("/compact", StringComparison.OrdinalIgnoreCase))
            return false;
        var suffix = trimmed["/compact".Length..];
        if (suffix.Length == 0)
            return true;
        if (!char.IsWhiteSpace(suffix[0]))
            return false;
        var cleaned = suffix.Trim();
        focus = cleaned.Length == 0 ? null : cleaned;
        return true;
    }

    public static string SummarizationPrompt(string? focus = null)
    {
        var cleanedFocus = focus?.Trim();
        var focusLine = string.IsNullOrEmpty(cleanedFocus)
            ? ""
            : $"\n- **Accent particulier demandé** : {cleanedFocus}";

        return $"""
            [Compaction interne — Ne rien modifier, n’exécute aucun outil, ne lance aucun worker]
            Produis uniquement un résumé structuré et concis en français de notre session en cours pour permettre une reprise transparente sur un nouveau thread CLI neuf :
            - **Objectif** : ce que l’utilisateur cherche à accomplir
            - **Décisions validées** : choix techniques ou produit déjà arrêtés
            - **Préférences utilisateur** : contraintes, règles ou style exprimés pendant la session
            - **Travaux et workers en cours** : état des chantiers et workers pertinents
            - **Prochaines étapes** : actions immédiates ou vérifications restantes{focusLine}

            Reste bref et factuel (350 mots maximum), sans salutation ni commentaire méta.
            """;
    }

    public static IReadOnlyList<CtoCompactionExchange> ExtractRecentExchanges(
        IReadOnlyList<ChatableMessage> messages,
        int limit = MaxRecentExchanges,
        int maxCharsPerMessage = MaxExchangeMessageChars)
    {
        if (limit <= 0 || messages.Count == 0)
            return [];

        var exchanges = new List<CtoCompactionExchange>();
        foreach (var message in messages)
        {
            if (message.Role == ChatableMessageRole.User)
            {
                var cleaned = (message.Text ?? "").Trim();
                if (cleaned.Length == 0 || TryParseManualCommand(cleaned, out _))
                    continue;
                exchanges.Add(new CtoCompactionExchange(user: Truncate(cleaned, maxCharsPerMessage)));
            }
            else if (message.Role == ChatableMessageRole.Assistant)
            {
                var stripped = CtoGoalMarkerFilter.StripInternalGoalComments(message.Text ?? "").Trim();
                if (stripped.Length == 0)
                    continue;
                var bounded = Truncate(stripped, maxCharsPerMessage);
                if (exchanges.Count > 0 && exchanges[^1].Assistant is null)
                    exchanges[^1].Assistant = bounded;
                else
                    exchanges.Add(new CtoCompactionExchange(assistant: bounded));
            }
        }

        if (exchanges.Count <= limit)
            return exchanges;
        return exchanges.GetRange(exchanges.Count - limit, limit);
    }

    public static string DeterministicSummary(
        IReadOnlyList<ChatableMessage> messages,
        IReadOnlyList<CtoWorkerRecord> workers,
        string? focus = null)
    {
        var userMessages = messages
            .Where(static m => m.Role == ChatableMessageRole.User)
            .Select(static m => (m.Text ?? "").Trim())
            .Where(static t => t.Length > 0 && !TryParseManualCommand(t, out _))
            .ToArray();

        var assistantMessages = messages
            .Where(static m => m.Role == ChatableMessageRole.Assistant)
            .Select(static m => CtoGoalMarkerFilter.StripInternalGoalComments(m.Text ?? "").Trim())
            .Where(static t => t.Length > 0)
            .ToArray();

        var lines = new List<string>();
        var cleanedFocus = focus?.Trim();
        if (!string.IsNullOrEmpty(cleanedFocus))
            lines.Add($"- **Accent demandé** : {Truncate(cleanedFocus, 240)}");
        if (userMessages.Length > 0)
            lines.Add($"- **Objectif initial** : {Truncate(SingleLine(userMessages[0]), 320)}");
        if (userMessages.Length > 1)
        {
            var recent = userMessages.Skip(1).TakeLast(3).Select(static m => Truncate(SingleLine(m), 220));
            lines.Add($"- **Demandes récentes** : {string.Join(" ; ", recent)}");
        }
        if (assistantMessages.Length > 0)
            lines.Add($"- **Dernier point de synthèse** : {Truncate(SingleLine(assistantMessages[^1]), 420)}");

        var active = workers.Where(static w => w.Lifecycle == CtoWorkerLifecycle.Active).ToArray();
        var attention = workers.Where(static w => w.Lifecycle == CtoWorkerLifecycle.Attention).ToArray();
        var recentClosed = workers
            .Where(static w => w.Lifecycle == CtoWorkerLifecycle.Closed)
            .OrderByDescending(static w => w.UpdatedAt)
            .Take(5)
            .ToArray();

        if (active.Length > 0)
            lines.Add($"- **Workers actifs** : {string.Join(", ", active.Select(static w => $"{w.Name} (`{w.RelativePath}`)"))}");
        if (attention.Length > 0)
        {
            var items = attention.Select(static w =>
                string.IsNullOrWhiteSpace(w.LastError) ? w.Name : $"{w.Name} — {Truncate(SingleLine(w.LastError), 80)}");
            lines.Add($"- **Workers en attention/erreur** : {string.Join(", ", items)}");
        }
        if (recentClosed.Length > 0)
            lines.Add($"- **Derniers workers clôturés** : {string.Join(", ", recentClosed.Select(static w => w.Name))}");

        if (lines.Count == 0)
            return "- Session CTO compactée pour reprendre sur un nouveau thread.";

        return Truncate(string.Join('\n', lines), MaxSummaryChars);
    }

    public static CtoContextCompactionHandoff MakeHandoff(
        string? rawSummary,
        IReadOnlyList<ChatableMessage> messages,
        IReadOnlyList<CtoWorkerRecord> workers,
        string? focus,
        int previousContextTokens,
        DateTimeOffset? createdAt = null)
    {
        var cleaned = rawSummary is null
            ? ""
            : CtoGoalMarkerFilter.StripInternalGoalComments(rawSummary).Trim();
        var summary = cleaned.Length > 0
            ? Truncate(cleaned, MaxSummaryChars)
            : DeterministicSummary(messages, workers, focus);
        var recent = ExtractRecentExchanges(messages);
        return new CtoContextCompactionHandoff(summary, recent, previousContextTokens, createdAt);
    }

    public static string FormatHandoffSection(CtoContextCompactionHandoff handoff)
    {
        var sb = new StringBuilder();
        sb.AppendLine("[Reprise de contexte CTO — Session précédente compactée]");
        sb.AppendLine("Ce thread CLI est neuf ; la conversation visuelle avec l’utilisateur continue de manière transparente sans interruption. Ne mentionne pas cette compaction sauf si l’utilisateur t’interroge dessus.");
        sb.AppendLine();
        sb.AppendLine("### Résumé de la session");
        sb.Append(handoff.Summary);

        if (handoff.RecentExchanges.Count > 0)
        {
            sb.AppendLine();
            sb.AppendLine();
            sb.AppendLine("### Derniers échanges récents");
            for (var i = 0; i < handoff.RecentExchanges.Count; i++)
            {
                if (i > 0) sb.AppendLine();
                var exchange = handoff.RecentExchanges[i];
                sb.AppendLine($"#### Échange {i + 1}");
                if (!string.IsNullOrWhiteSpace(exchange.User))
                    sb.AppendLine($"Utilisateur : {exchange.User}");
                if (!string.IsNullOrWhiteSpace(exchange.Assistant))
                    sb.AppendLine($"Assistant : {exchange.Assistant}");
            }
        }

        return sb.ToString().TrimEnd();
    }

    public static string SeparatorText(int previousContextTokens) =>
        previousContextTokens > 0
            ? $"{SeparatorPrefix} ({ChatableUsageSummary.FormatTokenCount(previousContextTokens)} tok)"
            : SeparatorPrefix;

    public static bool IsCompactionSeparator(string? text) =>
        !string.IsNullOrWhiteSpace(text) &&
        text.Trim().StartsWith(SeparatorPrefix, StringComparison.Ordinal);

    private static string SingleLine(string text) =>
        string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    private static string Truncate(string text, int limit) =>
        limit > 0 && text.Length > limit ? text[..limit] + "… [tronqué]" : text;
}

/// <summary>
/// Reads exact single-call context token usage (<c>last_token_usage</c> + <c>model_context_window</c>) from
/// Codex's local session rollout JSONL, mirroring <c>CodexSessionUsageReader</c> in Swift.
/// </summary>
public static class CodexSessionUsageReader
{
    public static ChatableUsageSummary? LatestContextUsage(string? threadId, string? codexHome = null)
    {
        if (string.IsNullOrWhiteSpace(threadId) || !Guid.TryParse(threadId.Trim(), out var parsed))
            return null;

        var lowerId = parsed.ToString("D").ToLowerInvariant();
        var home = codexHome;
        if (string.IsNullOrWhiteSpace(home))
        {
            var envHome = Environment.GetEnvironmentVariable("CODEX_HOME");
            home = !string.IsNullOrWhiteSpace(envHome)
                ? envHome
                : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex");
        }

        var sessionsRoot = Path.Combine(home, "sessions");
        var filePath = FindRolloutFile(lowerId, sessionsRoot);
        if (filePath is null)
            return null;

        try
        {
            using var stream = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            var size = stream.Length;
            foreach (var length in new long[] { 256 * 1024, 1 << 20 })
            {
                var start = Math.Max(0, size - length);
                stream.Seek(start, SeekOrigin.Begin);
                var toRead = (int)(size - start);
                var buffer = new byte[toRead];
                var read = 0;
                while (read < toRead)
                {
                    var n = stream.Read(buffer, read, toRead - read);
                    if (n <= 0) break;
                    read += n;
                }
                if (ParseRolloutBytes(buffer.AsSpan(0, read)) is { } usage)
                    return usage;
                if (size <= length)
                    break;
            }
        }
        catch
        {
            // Ignore unreadable or locked rollout files.
        }

        return null;
    }

    public static ChatableUsageSummary? ParseRolloutBytes(ReadOnlySpan<byte> data)
    {
        if (data.IsEmpty)
            return null;

        var text = Encoding.UTF8.GetString(data);
        var lines = text.Split('\n');
        for (var i = lines.Length - 1; i >= 0; i--)
        {
            var line = lines[i].Trim();
            if (line.Length == 0 || !line.Contains("\"token_count\"", StringComparison.Ordinal))
                continue;
            try
            {
                using var doc = JsonDocument.Parse(line);
                var root = doc.RootElement;
                if (root.ValueKind != JsonValueKind.Object) continue;
                if (!root.TryGetProperty("type", out var typeEl) || typeEl.GetString() != "event_msg") continue;
                if (!root.TryGetProperty("payload", out var payload) || payload.ValueKind != JsonValueKind.Object) continue;
                if (!payload.TryGetProperty("type", out var pType) || pType.GetString() != "token_count") continue;
                if (!payload.TryGetProperty("info", out var info) || info.ValueKind != JsonValueKind.Object) continue;
                if (!info.TryGetProperty("last_token_usage", out var last) || last.ValueKind != JsonValueKind.Object) continue;

                var input = TryInt(last, "input_tokens") ?? 0;
                var cached = TryInt(last, "cached_input_tokens") ?? 0;
                var output = (TryInt(last, "output_tokens") ?? 0) + (TryInt(last, "reasoning_output_tokens") ?? 0);
                var window = TryInt(info, "model_context_window");
                var summary = new ChatableUsageSummary(
                    inputTokens: input,
                    outputTokens: output,
                    cachedInputTokens: cached,
                    costUsd: null,
                    contextWindow: window is > 0 ? window : null,
                    cachedIncludedInInput: true);
                if (summary.HasData)
                    return summary;
            }
            catch
            {
                // Ignore truncated first line when tail-reading.
            }
        }
        return null;
    }

    private static string? FindRolloutFile(string lowerUuid, string sessionsRoot)
    {
        if (!Directory.Exists(sessionsRoot))
            return null;

        var suffix = $"-{lowerUuid}.jsonl";
        var exact = $"{lowerUuid}.jsonl";

        string? Search(string dir, int depth)
        {
            if (depth > 4) return null;
            try
            {
                foreach (var file in Directory.GetFiles(dir).OrderByDescending(static f => f, StringComparer.Ordinal))
                {
                    var name = Path.GetFileName(file).ToLowerInvariant();
                    if (name.EndsWith(suffix, StringComparison.Ordinal) || name == exact)
                        return file;
                }
                foreach (var sub in Directory.GetDirectories(dir).OrderByDescending(static d => d, StringComparer.Ordinal))
                {
                    if (Search(sub, depth + 1) is { } found)
                        return found;
                }
            }
            catch
            {
                // Ignore inaccessible subdirectories.
            }
            return null;
        }

        return Search(sessionsRoot, 0);
    }

    private static int? TryInt(JsonElement obj, string key) =>
        obj.TryGetProperty(key, out var el) && el.ValueKind == JsonValueKind.Number && el.TryGetInt32(out var n)
            ? n
            : null;
}
