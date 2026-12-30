using System.Text.RegularExpressions;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

/// <summary>
/// Persisted CTO desktop notification preferences.
/// Mirrors <c>Sources/Termia/CTONotificationPreferences.swift</c>.
/// </summary>
public sealed class CtoNotificationPreferences
{
    public bool IsEnabled { get; set; }
    public bool NotifyOnCtoMessage { get; set; } = true;
    public bool NotifyOnWorkerSuccess { get; set; } = true;
    public bool NotifyOnWorkerError { get; set; } = true;
    public bool PlaySound { get; set; } = true;
    public bool OnlyWhenInBackground { get; set; } = true;
}

public sealed record CtoNotificationPayload(
    string Identifier,
    string DedupeKey,
    string Title,
    string? Subtitle,
    string Body,
    bool PlaySound,
    bool IsError,
    Guid TabId,
    Guid? WorkerId);

/// <summary>
/// Converts raw Markdown CTO responses and worker outputs into clean, concise notification excerpts.
/// Mirrors <c>CTONotificationContentBuilder</c> on macOS.
/// </summary>
public static partial class CtoNotificationContentBuilder
{
    public const int DefaultMaxBodyLength = 180;

    public static string CleanExcerpt(string? markdown, int maxLength = DefaultMaxBodyLength)
    {
        if (string.IsNullOrWhiteSpace(markdown))
            return "";

        var text = markdown
            .Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace("\r", "\n", StringComparison.Ordinal);

        // 1. Strip internal Goal markers and ```cto-action ... ``` blocks completely.
        text = CtoGoalMarkerFilter.StripInternalGoalComments(text);
        text = CtoActionBlockRegex().Replace(text, " ");

        // 2. Drop fenced code blocks when prose exists outside; otherwise keep their inner lines.
        var withoutFences = FencedCodeRegex().Replace(text, " ");
        text = string.IsNullOrWhiteSpace(withoutFences)
            ? FenceMarkerLineRegex().Replace(text, "")
            : withoutFences;

        // 3. Strip HTML comments and tags.
        text = HtmlCommentRegex().Replace(text, " ");
        text = HtmlBlockTagRegex().Replace(text, " ");
        text = HtmlInlineTagRegex().Replace(text, "");

        // 4. Replace Markdown images ![alt](url) -> alt, links [label](url) -> label.
        text = MarkdownImageRegex().Replace(text, "$1");
        text = MarkdownLinkRegex().Replace(text, "$1");

        // 5. Strip inline code backticks.
        text = text.Replace("`", "", StringComparison.Ordinal);

        // 6. Strip headings, blockquotes, list bullets/numbers, horizontal rules.
        text = MarkdownLinePrefixRegex().Replace(text, "");

        // 7. Strip bold/italic/strikethrough without damaging snake_case identifiers.
        text = BoldDoubleStarRegex().Replace(text, "$1");
        text = BoldDoubleUnderscoreRegex().Replace(text, "$1");
        text = StrikeRegex().Replace(text, "$1");
        text = ItalicStarRegex().Replace(text, "$1");
        text = ItalicUnderscoreRegex().Replace(text, "$1");

        // 8. Collapse whitespace.
        text = WhitespaceRegex().Replace(text, " ").Trim();
        if (text.Length == 0)
            return "";

        return Truncate(text, maxLength);
    }

    public static string Truncate(string text, int maxLength)
    {
        if (maxLength <= 1 || text.Length <= maxLength)
            return text;
        var limit = maxLength - 1;
        var prefix = text[..limit];
        var lastSpace = prefix.LastIndexOf(' ');
        if (lastSpace >= Math.Max(16, limit / 2))
            return prefix[..lastSpace].Trim() + "…";
        return prefix.Trim() + "…";
    }

    public static CtoNotificationPayload? BuildCtoMessagePayload(
        Guid tabId,
        string? tabTitle,
        Guid messageId,
        string? markdownText,
        bool playSound)
    {
        var excerpt = CleanExcerpt(markdownText);
        if (excerpt.Length == 0)
            return null;

        var cleanedTitle = (tabTitle ?? "").Trim();
        var title = cleanedTitle.Length == 0 || cleanedTitle.Equals("CTO", StringComparison.OrdinalIgnoreCase)
            ? "CTO"
            : cleanedTitle.StartsWith("CTO", StringComparison.OrdinalIgnoreCase)
                ? cleanedTitle
                : $"CTO · {cleanedTitle}";

        var dedupeKey = $"cto-message:{tabId:D}:{messageId:D}";
        return new CtoNotificationPayload(
            Identifier: dedupeKey,
            DedupeKey: dedupeKey,
            Title: title,
            Subtitle: null,
            Body: excerpt,
            PlaySound: playSound,
            IsError: false,
            TabId: tabId,
            WorkerId: null);
    }

    public static CtoNotificationPayload? BuildWorkerFinishedPayload(
        Guid tabId,
        CtoWorkerRecord worker,
        bool playSound)
    {
        if (worker.Status is not (CtoWorkerStatus.Done or CtoWorkerStatus.Error))
            return null;

        var isError = worker.Status == CtoWorkerStatus.Error;
        var subtitle = isError
            ? $"{worker.Agent.DisplayTitle()} · Erreur"
            : $"{worker.Agent.DisplayTitle()} · Terminé";

        var rawBody = isError
            ? (worker.LastError ?? worker.Turns.LastOrDefault()?.Error ?? "")
            : (string.IsNullOrWhiteSpace(worker.LastSummary)
                ? (worker.Turns.LastOrDefault()?.Response ?? "")
                : worker.LastSummary);

        var cleanedBody = CleanExcerpt(rawBody);
        var body = cleanedBody.Length == 0
            ? (isError ? "L’agent s’est arrêté avec une erreur." : "Tâche terminée.")
            : cleanedBody;

        var turnToken = worker.Turns.LastOrDefault()?.Id.ToString("D")
            ?? worker.UpdatedAt.ToUnixTimeSeconds().ToString();
        var dedupeKey = $"cto-worker:{tabId:D}:{worker.Id:D}:{turnToken}:{worker.Status.ToString().ToLowerInvariant()}";
        return new CtoNotificationPayload(
            Identifier: dedupeKey,
            DedupeKey: dedupeKey,
            Title: worker.Name,
            Subtitle: subtitle,
            Body: body,
            PlaySound: playSound,
            IsError: isError,
            TabId: tabId,
            WorkerId: worker.Id);
    }

    [GeneratedRegex(@"```cto-action[\s\S]*?```", RegexOptions.IgnoreCase)]
    private static partial Regex CtoActionBlockRegex();

    [GeneratedRegex(@"```[\s\S]*?```")]
    private static partial Regex FencedCodeRegex();

    [GeneratedRegex(@"^```[^\n]*$", RegexOptions.Multiline)]
    private static partial Regex FenceMarkerLineRegex();

    [GeneratedRegex(@"<!--[\s\S]*?(?:-->|$)")]
    private static partial Regex HtmlCommentRegex();

    [GeneratedRegex(@"</?(?:br|p|div|li|tr|td|th|h[1-6])\b[^<>]*>", RegexOptions.IgnoreCase)]
    private static partial Regex HtmlBlockTagRegex();

    [GeneratedRegex(@"</?[A-Za-z][A-Za-z0-9:_-]*(?:\s[^<>]*)?>")]
    private static partial Regex HtmlInlineTagRegex();

    [GeneratedRegex(@"!\[([^\]]*)\]\([^)]+\)")]
    private static partial Regex MarkdownImageRegex();

    [GeneratedRegex(@"\[([^\]]+)\]\([^)]+\)")]
    private static partial Regex MarkdownLinkRegex();

    [GeneratedRegex(@"^\s{0,3}(?:#{1,6}\s+|>\s*|[-*+•]\s+|\d+[.)]\s+|(?:[-*_]\s*){3,}$)", RegexOptions.Multiline)]
    private static partial Regex MarkdownLinePrefixRegex();

    [GeneratedRegex(@"\*\*(.+?)\*\*")]
    private static partial Regex BoldDoubleStarRegex();

    [GeneratedRegex(@"__(.+?)__")]
    private static partial Regex BoldDoubleUnderscoreRegex();

    [GeneratedRegex(@"~~(.+?)~~")]
    private static partial Regex StrikeRegex();

    [GeneratedRegex(@"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)")]
    private static partial Regex ItalicStarRegex();

    [GeneratedRegex(@"(?<![A-Za-z0-9_])_(?!\s)(.+?)(?<!\s)_(?![A-Za-z0-9_])")]
    private static partial Regex ItalicUnderscoreRegex();

    [GeneratedRegex(@"\s+")]
    private static partial Regex WhitespaceRegex();
}

/// <summary>
/// Cross-platform filtering and deduplication state machine for CTO notifications.
/// Mirrors <c>CTONotificationManager</c> on macOS; platform hosts inject <c>deliver</c> and <c>isAppActive</c>.
/// </summary>
public sealed class CtoNotificationTracker
{
    private readonly Func<CtoNotificationPreferences> preferencesProvider;
    private readonly Action<CtoNotificationPayload> deliver;
    private readonly Func<bool> isAppActiveProvider;
    private readonly Func<DateTimeOffset> nowProvider;
    private readonly TimeSpan dedupeWindow;
    private readonly TimeSpan contentDedupeWindow;
    private readonly Dictionary<string, DateTimeOffset> recentDedupeKeys = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> recentContentFingerprints = new(StringComparer.Ordinal);
    private readonly Lock gate = new();

    public CtoNotificationTracker(
        Func<CtoNotificationPreferences> preferencesProvider,
        Action<CtoNotificationPayload> deliver,
        Func<bool>? isAppActiveProvider = null,
        Func<DateTimeOffset>? nowProvider = null,
        TimeSpan? dedupeWindow = null,
        TimeSpan? contentDedupeWindow = null)
    {
        this.preferencesProvider = preferencesProvider;
        this.deliver = deliver;
        this.isAppActiveProvider = isAppActiveProvider ?? (static () => false);
        this.nowProvider = nowProvider ?? (static () => DateTimeOffset.UtcNow);
        this.dedupeWindow = dedupeWindow ?? TimeSpan.FromSeconds(60);
        this.contentDedupeWindow = contentDedupeWindow ?? TimeSpan.FromSeconds(3);
    }

    public bool NotifyCtoMessage(Guid tabId, Guid messageId, string? markdownText, string? tabTitle = null)
    {
        var prefs = preferencesProvider();
        if (!prefs.IsEnabled || !prefs.NotifyOnCtoMessage)
            return false;
        if (prefs.OnlyWhenInBackground && isAppActiveProvider())
            return false;

        var payload = CtoNotificationContentBuilder.BuildCtoMessagePayload(
            tabId, tabTitle, messageId, markdownText, prefs.PlaySound);
        return payload is not null && DeliverIfNotDuplicate(payload);
    }

    public bool NotifyWorkerFinished(Guid tabId, CtoWorkerRecord worker)
    {
        var prefs = preferencesProvider();
        if (!prefs.IsEnabled)
            return false;

        var allowed = worker.Status switch
        {
            CtoWorkerStatus.Done => prefs.NotifyOnWorkerSuccess,
            CtoWorkerStatus.Error => prefs.NotifyOnWorkerError,
            _ => false
        };
        if (!allowed)
            return false;
        if (prefs.OnlyWhenInBackground && isAppActiveProvider())
            return false;

        var payload = CtoNotificationContentBuilder.BuildWorkerFinishedPayload(tabId, worker, prefs.PlaySound);
        return payload is not null && DeliverIfNotDuplicate(payload);
    }

    private bool DeliverIfNotDuplicate(CtoNotificationPayload payload)
    {
        lock (gate)
        {
            var now = nowProvider();
            PruneExpired(now);

            if (recentDedupeKeys.TryGetValue(payload.DedupeKey, out var prevKey) &&
                now - prevKey < dedupeWindow)
            {
                return false;
            }

            var fingerprint = $"{payload.TabId:D}|{payload.WorkerId?.ToString("D") ?? ""}|{payload.Title}|{payload.Subtitle ?? ""}|{payload.Body}";
            if (recentContentFingerprints.TryGetValue(fingerprint, out var prevFp) &&
                now - prevFp < contentDedupeWindow)
            {
                return false;
            }

            recentDedupeKeys[payload.DedupeKey] = now;
            recentContentFingerprints[fingerprint] = now;
        }

        deliver(payload);
        return true;
    }

    private void PruneExpired(DateTimeOffset now)
    {
        foreach (var k in recentDedupeKeys.Where(kv => now - kv.Value >= dedupeWindow).Select(static kv => kv.Key).ToArray())
            recentDedupeKeys.Remove(k);
        foreach (var k in recentContentFingerprints.Where(kv => now - kv.Value >= contentDedupeWindow).Select(static kv => kv.Key).ToArray())
            recentContentFingerprints.Remove(k);
    }
}
