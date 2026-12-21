using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Identity;

namespace Termiable.Core.Kanban;

[JsonConverter(typeof(KanbanStatusJsonConverter))]
public enum KanbanStatus
{
    Rejected = 0,
    Ideas = 1,
    Todo = 2,
    InProgress = 3,
    Review = 4,
    Merge = 5,
    Done = 6
}

public static class KanbanStatusExtensions
{
    public static readonly IReadOnlyList<KanbanStatus> AllColumns =
    [
        KanbanStatus.Rejected,
        KanbanStatus.Ideas,
        KanbanStatus.Todo,
        KanbanStatus.InProgress,
        KanbanStatus.Review,
        KanbanStatus.Merge,
        KanbanStatus.Done
    ];

    public static string ToWireValue(this KanbanStatus status) => status switch
    {
        KanbanStatus.Rejected => "rejected",
        KanbanStatus.Ideas => "ideas",
        KanbanStatus.Todo => "todo",
        KanbanStatus.InProgress => "in_progress",
        KanbanStatus.Review => "review",
        KanbanStatus.Merge => "merge",
        KanbanStatus.Done => "done",
        _ => "todo"
    };

    public static string Title(this KanbanStatus status) => status switch
    {
        KanbanStatus.Rejected => "Idées refusées",
        KanbanStatus.Ideas => "Idées agent",
        KanbanStatus.Todo => "Todo",
        KanbanStatus.InProgress => "In Progress",
        KanbanStatus.Review => "Review",
        KanbanStatus.Merge => "Merge",
        KanbanStatus.Done => "Done",
        _ => "Todo"
    };

    public static string ShortTitle(this KanbanStatus status) => status switch
    {
        KanbanStatus.Rejected => "Refusées",
        KanbanStatus.Ideas => "Idées",
        KanbanStatus.Todo => "Todo",
        KanbanStatus.InProgress => "In Progress",
        KanbanStatus.Review => "Review",
        KanbanStatus.Merge => "Merge",
        KanbanStatus.Done => "Done",
        _ => "Todo"
    };

    public static bool IsDefaultCollapsed(this KanbanStatus status) =>
        status == KanbanStatus.Rejected;

    public static bool TryParseStatus(string? raw, out KanbanStatus status)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            status = default;
            return false;
        }

        var normalized = NormalizeAliasToken(raw);
        switch (normalized)
        {
            case "rejected":
            case "refused":
            case "declined":
            case "dismissed":
            case "idees_refusees":
                status = KanbanStatus.Rejected;
                return true;

            case "ideas":
            case "idea":
            case "proposed":
            case "suggestions":
            case "idees":
            case "idees_agent":
                status = KanbanStatus.Ideas;
                return true;

            case "todo":
            case "backlog":
            case "queued":
            case "open":
                status = KanbanStatus.Todo;
                return true;

            case "in_progress":
            case "inprogress":
            case "running":
            case "working":
            case "doing":
            case "active":
                status = KanbanStatus.InProgress;
                return true;

            case "review":
            case "in_review":
            case "pr_opened":
            case "pr":
            case "awaiting_review":
            case "verified":
                status = KanbanStatus.Review;
                return true;

            case "merge":
            case "merging":
            case "to_merge":
            case "merge_queue":
                status = KanbanStatus.Merge;
                return true;

            case "done":
            case "completed":
            case "merged":
            case "closed":
                status = KanbanStatus.Done;
                return true;

            default:
                status = default;
                return false;
        }
    }

    public static KanbanStatus ParseStatus(string? raw)
    {
        if (TryParseStatus(raw, out var parsed))
            return parsed;
        throw new FormatException($"Unknown kanban status: '{raw}'.");
    }

    private static string NormalizeAliasToken(string raw)
    {
        var decomposed = raw.Trim().ToLowerInvariant().Normalize(NormalizationForm.FormD);
        var builder = new StringBuilder(decomposed.Length);
        var lastWasUnderscore = false;
        foreach (var ch in decomposed)
        {
            var category = CharUnicodeInfo.GetUnicodeCategory(ch);
            if (category == UnicodeCategory.NonSpacingMark)
                continue;

            if (ch is '-' or '_' || char.IsWhiteSpace(ch))
            {
                if (!lastWasUnderscore && builder.Length > 0)
                {
                    builder.Append('_');
                    lastWasUnderscore = true;
                }
                continue;
            }

            builder.Append(ch);
            lastWasUnderscore = false;
        }
        return builder.ToString().TrimEnd('_');
    }
}

public sealed class KanbanStatusJsonConverter : JsonConverter<KanbanStatus>
{
    public override KanbanStatus Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.String)
            throw new JsonException($"Expected string for KanbanStatus, got {reader.TokenType}.");
        var raw = reader.GetString();
        if (KanbanStatusExtensions.TryParseStatus(raw, out var parsed))
            return parsed;
        throw new JsonException($"Unknown kanban status: {raw}");
    }

    public override void Write(Utf8JsonWriter writer, KanbanStatus value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.ToWireValue());
}

public static class KanbanDateCodec
{
    private static readonly string[] ExplicitFormats =
    [
        "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK",
        "yyyy-MM-dd'T'HH:mm:ssK",
        "yyyy-MM-dd HH:mm:ss.FFFFFFFK",
        "yyyy-MM-dd HH:mm:ssK",
        "yyyy-MM-dd HH:mm:ss.FFFFFFF",
        "yyyy-MM-dd HH:mm:ss"
    ];

    public static string Format(DateTimeOffset value) =>
        value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    public static DateTimeOffset? TryParse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return null;
        var trimmed = raw.Trim();
        if (DateTimeOffset.TryParseExact(
                trimmed,
                ExplicitFormats,
                CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
                out var exact))
        {
            return exact;
        }
        if (DateTimeOffset.TryParse(
                trimmed,
                CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
                out var general))
        {
            return general;
        }
        if (double.TryParse(trimmed, NumberStyles.Float, CultureInfo.InvariantCulture, out var numericEpoch) &&
            double.IsFinite(numericEpoch))
        {
            return FromEpochSeconds(numericEpoch);
        }
        return null;
    }

    public static DateTimeOffset? Decode(JsonElement element)
    {
        return element.ValueKind switch
        {
            JsonValueKind.String => TryParse(element.GetString()),
            JsonValueKind.Number when element.TryGetDouble(out var seconds) && double.IsFinite(seconds) =>
                FromEpochSeconds(seconds),
            _ => null
        };
    }

    public static DateTimeOffset? DecodeProperty(JsonElement container, string propertyName) =>
        container.ValueKind == JsonValueKind.Object && container.TryGetProperty(propertyName, out var prop)
            ? Decode(prop)
            : null;

    private static DateTimeOffset? FromEpochSeconds(double seconds)
    {
        try
        {
            // Handle millisecond epochs gracefully if clearly > year 3000 in seconds.
            if (Math.Abs(seconds) >= 32503680000d)
                seconds /= 1000.0;
            var ticks = (long)Math.Round(seconds * TimeSpan.TicksPerSecond);
            return DateTimeOffset.UnixEpoch.AddTicks(ticks);
        }
        catch (ArgumentOutOfRangeException)
        {
            return null;
        }
    }
}

public static class KanbanModel
{
    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public static KanbanStatus ParseStatus(string? raw) => KanbanStatusExtensions.ParseStatus(raw);

    public static bool TryParseStatus(string? raw, out KanbanStatus status) =>
        KanbanStatusExtensions.TryParseStatus(raw, out status);

    public static byte[] SerializeBoard(KanbanBoardDocument document)
    {
        ArgumentNullException.ThrowIfNull(document);
        var bytes = JsonSerializer.SerializeToUtf8Bytes(document, JsonOptions);
        if (bytes.Length == 0 || bytes[^1] != (byte)'\n')
        {
            var withNewline = new byte[bytes.Length + 1];
            Buffer.BlockCopy(bytes, 0, withNewline, 0, bytes.Length);
            withNewline[^1] = (byte)'\n';
            return withNewline;
        }
        return bytes;
    }

    public static KanbanBoardDocument DeserializeBoard(ReadOnlySpan<byte> utf8Bytes)
    {
        if (utf8Bytes.IsEmpty || IsAllWhitespace(utf8Bytes))
            return new KanbanBoardDocument();
        return JsonSerializer.Deserialize<KanbanBoardDocument>(utf8Bytes, JsonOptions) ?? new KanbanBoardDocument();
    }

    public static KanbanBoardDocument DeserializeBoard(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
            return new KanbanBoardDocument();
        return JsonSerializer.Deserialize<KanbanBoardDocument>(json, JsonOptions) ?? new KanbanBoardDocument();
    }

    private static bool IsAllWhitespace(ReadOnlySpan<byte> span)
    {
        // Strip UTF-8 BOM if present.
        if (span.Length >= 3 && span[0] == 0xEF && span[1] == 0xBB && span[2] == 0xBF)
            span = span[3..];
        foreach (var b in span)
        {
            if (b is not ((byte)' ' or (byte)'\t' or (byte)'\r' or (byte)'\n'))
                return false;
        }
        return true;
    }
}

[JsonConverter(typeof(KanbanReplyJsonConverter))]
public sealed class KanbanReply : IEquatable<KanbanReply>
{
    public Guid Id { get; init; }
    public string Author { get; set; }
    public string Text { get; set; }
    public DateTimeOffset CreatedAt { get; init; }

    public KanbanReply(Guid? id = null, string? author = "user", string text = "", DateTimeOffset? createdAt = null)
    {
        Id = id ?? Guid.NewGuid();
        Author = KanbanTicket.CleanedOptional(author) ?? "user";
        Text = (text ?? "").Trim();
        CreatedAt = createdAt ?? DateTimeOffset.UtcNow;
    }

    public KanbanReply Clone() => new(Id, Author, Text, CreatedAt);

    public Dictionary<string, object?> ToControlDictionary() => new(StringComparer.Ordinal)
    {
        ["id"] = Id.ToString("D"),
        ["author"] = Author,
        ["text"] = Text,
        ["created_at"] = KanbanDateCodec.Format(CreatedAt)
    };

    public bool Equals(KanbanReply? other) =>
        other is not null &&
        Id == other.Id &&
        string.Equals(Author, other.Author, StringComparison.Ordinal) &&
        string.Equals(Text, other.Text, StringComparison.Ordinal) &&
        CreatedAt.ToUnixTimeSeconds() == other.CreatedAt.ToUnixTimeSeconds();

    public override bool Equals(object? obj) => Equals(obj as KanbanReply);

    public override int GetHashCode() => HashCode.Combine(Id, Author, Text, CreatedAt.ToUnixTimeSeconds());
}

public sealed class KanbanReplyJsonConverter : JsonConverter<KanbanReply>
{
    public override KanbanReply Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        using var doc = JsonDocument.ParseValue(ref reader);
        return TryDecode(doc.RootElement) ?? throw new JsonException("Empty or invalid kanban reply.");
    }

    internal static KanbanReply? TryDecode(JsonElement element)
    {
        if (element.ValueKind == JsonValueKind.String)
        {
            var trimmed = (element.GetString() ?? "").Trim();
            return trimmed.Length == 0 ? null : new KanbanReply(Guid.NewGuid(), "user", trimmed, DateTimeOffset.UtcNow);
        }

        if (element.ValueKind != JsonValueKind.Object)
            return null;

        var text = element.TryGetProperty("text", out var textProp) && textProp.ValueKind == JsonValueKind.String
            ? (textProp.GetString() ?? "").Trim()
            : "";
        if (text.Length == 0)
            return null;

        var id = element.TryGetProperty("id", out var idProp) &&
                 idProp.ValueKind == JsonValueKind.String &&
                 Guid.TryParse(idProp.GetString(), out var parsedId)
            ? parsedId
            : Guid.NewGuid();

        var author = element.TryGetProperty("author", out var authorProp) && authorProp.ValueKind == JsonValueKind.String
            ? KanbanTicket.CleanedOptional(authorProp.GetString()) ?? "user"
            : "user";

        var createdAt = KanbanDateCodec.DecodeProperty(element, "created_at") ?? DateTimeOffset.UtcNow;
        return new KanbanReply(id, author, text, createdAt);
    }

    public override void Write(Utf8JsonWriter writer, KanbanReply value, JsonSerializerOptions options)
    {
        writer.WriteStartObject();
        writer.WriteString("author", KanbanTicket.CleanedOptional(value.Author) ?? "user");
        writer.WriteString("created_at", KanbanDateCodec.Format(value.CreatedAt));
        writer.WriteString("id", value.Id.ToString("D"));
        writer.WriteString("text", value.Text);
        writer.WriteEndObject();
    }
}

public sealed record KanbanProjectOption(Guid Id, string Name, string Path);

public sealed class KanbanTicketDraft
{
    public string Request { get; set; } = "";
    public KanbanStatus Status { get; set; } = KanbanStatus.Todo;
    public Guid? ProjectId { get; set; }
    public string? ProjectName { get; set; }
    public string? ProjectPath { get; set; }
    public string? Progress { get; set; }
    public string? PrUrl { get; set; }
    public List<string>? PrUrls { get; set; }
    public string? Branch { get; set; }
    public string? JobId { get; set; }
    public bool Paused { get; set; }
    public bool? ResumeRequested { get; set; }
    public bool NeedsAttention { get; set; }
    public string? Error { get; set; }
    public string? ReviewFeedback { get; set; }
    public KanbanReply? AddedReply { get; set; }
    public HashSet<string>? ChangedFields { get; set; }
}

[JsonConverter(typeof(KanbanTicketJsonConverter))]
public sealed class KanbanTicket : IEquatable<KanbanTicket>
{
    public Guid Id { get; init; }
    public string Title { get; set; }
    public string Description { get; set; }
    public KanbanStatus Status { get; set; }
    public Guid? ProjectId { get; set; }
    public string? ProjectName { get; set; }
    public string? ProjectPath { get; set; }
    public string? Progress { get; set; }
    public string? PrUrl { get; set; }
    public List<string> PrUrls { get; set; }
    public string? Branch { get; set; }
    public string? JobId { get; set; }
    public bool Paused { get; set; }
    public bool ResumeRequested { get; set; }
    public bool NeedsAttention { get; set; }
    public string? Error { get; set; }
    public string? ReviewFeedback { get; set; }
    public List<KanbanReply> Replies { get; set; }
    public DateTimeOffset CreatedAt { get; init; }
    public DateTimeOffset UpdatedAt { get; set; }

    public KanbanTicket(
        Guid? id = null,
        string title = "",
        string description = "",
        KanbanStatus status = KanbanStatus.Todo,
        Guid? projectId = null,
        string? projectName = null,
        string? projectPath = null,
        string? progress = null,
        string? prUrl = null,
        IEnumerable<string>? prUrls = null,
        string? branch = null,
        string? jobId = null,
        bool paused = false,
        bool resumeRequested = false,
        bool needsAttention = false,
        string? error = null,
        string? reviewFeedback = null,
        IEnumerable<KanbanReply>? replies = null,
        DateTimeOffset? createdAt = null,
        DateTimeOffset? updatedAt = null)
    {
        var now = DateTimeOffset.UtcNow;
        Id = id ?? Guid.NewGuid();
        Title = CleanedTitle(title);
        Description = (description ?? "").Trim();
        Status = status;
        ProjectId = projectId;
        ProjectName = CleanedOptional(projectName);
        ProjectPath = CleanedOptional(projectPath);
        Progress = CleanedOptional(progress);
        var cleanedPrimary = CleanedOptional(prUrl);
        PrUrls = NormalizedUrls(prUrls, cleanedPrimary);
        PrUrl = cleanedPrimary ?? PrUrls.FirstOrDefault();
        Branch = CleanedOptional(branch);
        JobId = CleanedOptional(jobId);
        Paused = paused;
        ResumeRequested = resumeRequested;
        NeedsAttention = needsAttention;
        Error = CleanedOptional(error);
        ReviewFeedback = CleanedOptional(reviewFeedback);
        Replies = replies?.Where(r => !string.IsNullOrWhiteSpace(r.Text)).Select(r => r.Clone()).ToList() ?? [];
        CreatedAt = createdAt ?? now;
        UpdatedAt = updatedAt ?? CreatedAt;
    }

    public KanbanTicket Clone() => new(
        id: Id,
        title: Title,
        description: Description,
        status: Status,
        projectId: ProjectId,
        projectName: ProjectName,
        projectPath: ProjectPath,
        progress: Progress,
        prUrl: PrUrl,
        prUrls: PrUrls,
        branch: Branch,
        jobId: JobId,
        paused: Paused,
        resumeRequested: ResumeRequested,
        needsAttention: NeedsAttention,
        error: Error,
        reviewFeedback: ReviewFeedback,
        replies: Replies,
        createdAt: CreatedAt,
        updatedAt: UpdatedAt);

    [JsonIgnore]
    public string RequestText
    {
        get
        {
            var cleanedTitle = CleanedTitle(Title);
            var cleanedDescription = (Description ?? "").Trim();
            if (cleanedTitle.Length == 0) return cleanedDescription;
            if (cleanedDescription.Length == 0) return cleanedTitle;
            return $"{cleanedTitle}\n\n{cleanedDescription}";
        }
    }

    public static (string Title, string Description) SplitRequest(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
            return ("", "");

        var normalized = text.Replace("\r\n", "\n", StringComparison.Ordinal)
                             .Replace('\r', '\n')
                             .Trim();
        if (normalized.Length == 0)
            return ("", "");

        var cursor = 0;
        while (cursor < normalized.Length)
        {
            var newline = normalized.IndexOf('\n', cursor);
            if (newline < 0)
                return (CleanedTitle(normalized[cursor..]), "");

            var head = CleanedTitle(normalized[cursor..newline]);
            var nextStart = newline + 1;
            if (head.Length > 0)
            {
                var tail = nextStart < normalized.Length ? normalized[nextStart..].Trim() : "";
                return (head, tail);
            }
            cursor = nextStart;
        }
        return ("", "");
    }

    [JsonIgnore]
    public List<string> EffectivePrUrls => NormalizedUrls(PrUrls, PrUrl);

    [JsonIgnore]
    public string? DisplayProjectName
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(ProjectName))
                return ProjectName.Trim();
            if (!string.IsNullOrWhiteSpace(ProjectPath))
                return LastPathComponent(ProjectPath);
            return null;
        }
    }

    [JsonIgnore]
    public bool HasAttentionState => NeedsAttention || !string.IsNullOrWhiteSpace(Error);

    [JsonIgnore]
    public bool CanResumeBlocked =>
        HasAttentionState &&
        Status != KanbanStatus.Done &&
        Status != KanbanStatus.Rejected &&
        !string.Equals(Progress, "Question en attente", StringComparison.Ordinal);

    [JsonIgnore]
    public bool SupportsCardPause =>
        Paused || (Status != KanbanStatus.Done && Status != KanbanStatus.Rejected);

    [JsonIgnore]
    public bool CanSendFeedback =>
        !string.IsNullOrWhiteSpace(JobId) && (Status == KanbanStatus.Review || HasAttentionState);

    public static string MergedFeedback(string? existing, string added)
    {
        var cleanedNext = (added ?? "").Trim();
        var cleanedExisting = CleanedOptional(existing);
        if (cleanedExisting is null || string.Equals(cleanedExisting, cleanedNext, StringComparison.Ordinal))
            return cleanedNext;
        if (cleanedNext.Length == 0)
            return cleanedExisting;
        return $"{cleanedExisting}\n\n{cleanedNext}";
    }

    public static KanbanStatus ParseStatus(string? raw) => KanbanStatusExtensions.ParseStatus(raw);

    public static string CleanedTitle(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return "";
        var lines = raw.Trim()
            .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)
            .Select(line => line.Trim())
            .Where(line => line.Length > 0);
        return string.Join(' ', lines);
    }

    public static string? CleanedOptional(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return null;
        return raw.Trim();
    }

    public static List<string> NormalizedUrls(IEnumerable<string>? urls, string? primary = null)
    {
        var result = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        if (!string.IsNullOrWhiteSpace(primary))
        {
            var trimmedPrimary = primary.Trim();
            if (seen.Add(trimmedPrimary))
                result.Add(trimmedPrimary);
        }
        if (urls is not null)
        {
            foreach (var candidate in urls)
            {
                if (string.IsNullOrWhiteSpace(candidate))
                    continue;
                var trimmed = candidate.Trim();
                if (seen.Add(trimmed))
                    result.Add(trimmed);
            }
        }
        return result;
    }

    public static Uri? ValidWebUri(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return null;
        if (!Uri.TryCreate(raw.Trim(), UriKind.Absolute, out var uri))
            return null;
        if (!uri.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) &&
            !uri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }
        if (string.IsNullOrWhiteSpace(uri.Host))
            return null;
        return uri;
    }

    public static bool IsValidWebUrl(string? raw) => ValidWebUri(raw) is not null;

    public static string ShortPrLabel(string? raw)
    {
        var uri = ValidWebUri(raw);
        if (uri is null)
            return "PR";

        var segments = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        for (var i = 0; i + 1 < segments.Length; i++)
        {
            var seg = segments[i];
            var next = segments[i + 1];
            if ((seg.Equals("pull", StringComparison.OrdinalIgnoreCase) ||
                 seg.Equals("pulls", StringComparison.OrdinalIgnoreCase)) &&
                IsAllAsciiDigits(next))
            {
                return $"PR #{next}";
            }
            if (seg.Equals("merge_requests", StringComparison.OrdinalIgnoreCase) &&
                IsAllAsciiDigits(next))
            {
                return $"MR !{next}";
            }
        }
        return "PR";
    }

    private static bool IsAllAsciiDigits(string value) =>
        value.Length > 0 && value.All(char.IsAsciiDigit);

    public static string LastPathComponent(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
            return "";
        var trimmed = path.Trim().TrimEnd('/', '\\');
        if (trimmed.Length == 0)
            return "";
        var slash = trimmed.LastIndexOfAny(['/', '\\']);
        return slash >= 0 ? trimmed[(slash + 1)..] : trimmed;
    }

    /// <summary>
    /// Standardizes a path without ever expanding remote <c>~/</c> paths against local <c>$HOME</c>.
    /// Preserves POSIX paths (<c>/...</c> and <c>~/...</c>) safely even when running on Windows.
    /// </summary>
    public static string StandardizeStoredPath(string path)
    {
        var trimmed = (path ?? "").Trim();
        if (trimmed.Length == 0)
            return "";
        if (trimmed.StartsWith('~'))
            return NormalizeRemotePath(trimmed);
        return StandardizePath(trimmed, isRemote: false);
    }

    public static string StandardizePath(string path, bool isRemote = false)
    {
        var trimmed = (path ?? "").Trim();
        if (trimmed.Length == 0)
            return "";
        if (isRemote)
            return NormalizeRemotePath(trimmed);

        // On Windows, POSIX paths starting with '/' or '~/' belong to WSL or SSH and must NEVER
        // be passed to Windows Path.GetFullPath (which would prefix the local drive letter).
        if (OperatingSystem.IsWindows())
        {
            if (trimmed == "~" || trimmed.StartsWith("~/", StringComparison.Ordinal))
                return NormalizeRemotePath(trimmed);
            if (trimmed.StartsWith('/'))
                return NormalizePosixPath(trimmed);
            var expandedWin = AppChannel.ExpandHome(trimmed);
            try
            {
                return Path.TrimEndingDirectorySeparator(Path.GetFullPath(expandedWin));
            }
            catch
            {
                return expandedWin.TrimEnd('\\', '/');
            }
        }

        // POSIX host (Linux / macOS): expand local ~ only when !isRemote.
        var expanded = AppChannel.ExpandHome(trimmed);
        if (expanded.StartsWith('/'))
        {
            try
            {
                return NormalizePosixPath(Path.GetFullPath(expanded));
            }
            catch
            {
                return NormalizePosixPath(expanded);
            }
        }
        return NormalizeRemotePath(expanded);
    }

    public static string NormalizeRemotePath(string path)
    {
        var result = (path ?? "").Trim().Replace('\\', '/');
        while (result.Contains("//", StringComparison.Ordinal))
            result = result.Replace("//", "/", StringComparison.Ordinal);
        while (result.Length > 1 && result.EndsWith('/'))
            result = result[..^1];
        return result;
    }

    internal static string NormalizePosixPath(string path)
    {
        var cleaned = NormalizeRemotePath(path);
        if (!cleaned.StartsWith('/'))
            return cleaned;
        var stack = new List<string>();
        foreach (var part in cleaned.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (part == ".") continue;
            if (part == "..")
            {
                if (stack.Count > 0) stack.RemoveAt(stack.Count - 1);
                continue;
            }
            stack.Add(part);
        }
        return stack.Count == 0 ? "/" : "/" + string.Join('/', stack);
    }

    public Dictionary<string, object?> ToControlDictionary() => new(StringComparer.Ordinal)
    {
        ["id"] = Id.ToString("D"),
        ["title"] = Title,
        ["description"] = Description,
        ["status"] = Status.ToWireValue(),
        ["project_id"] = ProjectId?.ToString("D"),
        ["project_name"] = DisplayProjectName,
        ["project_path"] = ProjectPath,
        ["progress"] = Progress,
        ["pr_url"] = PrUrl ?? EffectivePrUrls.FirstOrDefault(),
        ["pr_urls"] = EffectivePrUrls,
        ["branch"] = Branch,
        ["job_id"] = JobId,
        ["paused"] = Paused,
        ["resume_requested"] = ResumeRequested,
        ["needs_attention"] = NeedsAttention,
        ["error"] = Error,
        ["review_feedback"] = ReviewFeedback,
        ["replies"] = Replies.Select(r => r.ToControlDictionary()).ToList(),
        ["created_at"] = KanbanDateCodec.Format(CreatedAt),
        ["updated_at"] = KanbanDateCodec.Format(UpdatedAt)
    };

    public bool Equals(KanbanTicket? other)
    {
        if (other is null) return false;
        if (ReferenceEquals(this, other)) return true;
        return Id == other.Id &&
               string.Equals(Title, other.Title, StringComparison.Ordinal) &&
               string.Equals(Description, other.Description, StringComparison.Ordinal) &&
               Status == other.Status &&
               ProjectId == other.ProjectId &&
               string.Equals(ProjectName, other.ProjectName, StringComparison.Ordinal) &&
               string.Equals(ProjectPath, other.ProjectPath, StringComparison.Ordinal) &&
               string.Equals(Progress, other.Progress, StringComparison.Ordinal) &&
               string.Equals(PrUrl, other.PrUrl, StringComparison.Ordinal) &&
               EffectivePrUrls.SequenceEqual(other.EffectivePrUrls, StringComparer.Ordinal) &&
               string.Equals(Branch, other.Branch, StringComparison.Ordinal) &&
               string.Equals(JobId, other.JobId, StringComparison.Ordinal) &&
               Paused == other.Paused &&
               ResumeRequested == other.ResumeRequested &&
               NeedsAttention == other.NeedsAttention &&
               string.Equals(Error, other.Error, StringComparison.Ordinal) &&
               string.Equals(ReviewFeedback, other.ReviewFeedback, StringComparison.Ordinal) &&
               Replies.SequenceEqual(other.Replies) &&
               CreatedAt.ToUnixTimeSeconds() == other.CreatedAt.ToUnixTimeSeconds() &&
               UpdatedAt.ToUnixTimeSeconds() == other.UpdatedAt.ToUnixTimeSeconds();
    }

    public override bool Equals(object? obj) => Equals(obj as KanbanTicket);

    public override int GetHashCode() => HashCode.Combine(Id, Title, Status, UpdatedAt.ToUnixTimeSeconds());
}

public sealed class KanbanTicketJsonConverter : JsonConverter<KanbanTicket>
{
    public override KanbanTicket Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        using var doc = JsonDocument.ParseValue(ref reader);
        return DecodeElement(doc.RootElement);
    }

    internal static KanbanTicket DecodeElement(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object)
            throw new JsonException($"Expected JSON object for KanbanTicket, got {root.ValueKind}.");

        var id = TryGetString(root, "id") is { } rawId && Guid.TryParse(rawId, out var parsedId)
            ? parsedId
            : Guid.NewGuid();

        var cleanedTitle = KanbanTicket.CleanedTitle(TryGetString(root, "title"));
        var cleanedDesc = (TryGetString(root, "description") ?? "").Trim();
        string title;
        string description;
        if (cleanedTitle.Length == 0 && cleanedDesc.Length == 0)
        {
            var fallback = TryGetString(root, "request") ?? TryGetString(root, "text") ?? "";
            (title, description) = KanbanTicket.SplitRequest(fallback);
        }
        else
        {
            title = cleanedTitle;
            description = cleanedDesc;
        }

        var status = KanbanStatus.Todo;
        if (root.TryGetProperty("status", out var statusEl) && statusEl.ValueKind == JsonValueKind.String)
        {
            var rawStatus = statusEl.GetString();
            if (!string.IsNullOrWhiteSpace(rawStatus))
                status = KanbanStatusExtensions.ParseStatus(rawStatus);
        }

        Guid? projectId = null;
        if (TryGetString(root, "project_id") is { } rawProjId && Guid.TryParse(rawProjId, out var parsedProjId))
            projectId = parsedProjId;

        var projectName = KanbanTicket.CleanedOptional(TryGetString(root, "project_name"));
        var projectPath = KanbanTicket.CleanedOptional(TryGetString(root, "project_path"));
        var progress = KanbanTicket.CleanedOptional(TryGetString(root, "progress"));
        var decodedPrimary = KanbanTicket.CleanedOptional(TryGetString(root, "pr_url"));

        var decodedList = new List<string>();
        if (root.TryGetProperty("pr_urls", out var prUrlsEl) && prUrlsEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in prUrlsEl.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { } u)
                    decodedList.Add(u);
            }
        }
        var normalizedUrls = KanbanTicket.NormalizedUrls(decodedList, decodedPrimary);
        var prUrl = decodedPrimary ?? normalizedUrls.FirstOrDefault();

        var branch = KanbanTicket.CleanedOptional(TryGetString(root, "branch"));
        var jobId = KanbanTicket.CleanedOptional(TryGetString(root, "job_id"));
        var paused = TryGetBool(root, "paused");
        var resumeRequested = TryGetBool(root, "resume_requested");
        var needsAttention = TryGetBool(root, "needs_attention");
        var error = KanbanTicket.CleanedOptional(TryGetString(root, "error"));
        var reviewFeedback = KanbanTicket.CleanedOptional(TryGetString(root, "review_feedback"));

        var replies = new List<KanbanReply>();
        if (root.TryGetProperty("replies", out var repliesEl) && repliesEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in repliesEl.EnumerateArray())
            {
                var reply = KanbanReplyJsonConverter.TryDecode(item);
                if (reply is not null && reply.Text.Length > 0)
                    replies.Add(reply);
            }
        }

        var now = DateTimeOffset.UtcNow;
        var createdAt = KanbanDateCodec.DecodeProperty(root, "created_at") ?? now;
        var updatedAt = KanbanDateCodec.DecodeProperty(root, "updated_at") ?? createdAt;

        return new KanbanTicket(
            id: id,
            title: title,
            description: description,
            status: status,
            projectId: projectId,
            projectName: projectName,
            projectPath: projectPath,
            progress: progress,
            prUrl: prUrl,
            prUrls: normalizedUrls,
            branch: branch,
            jobId: jobId,
            paused: paused,
            resumeRequested: resumeRequested,
            needsAttention: needsAttention,
            error: error,
            reviewFeedback: reviewFeedback,
            replies: replies,
            createdAt: createdAt,
            updatedAt: updatedAt);
    }

    public override void Write(Utf8JsonWriter writer, KanbanTicket value, JsonSerializerOptions options)
    {
        writer.WriteStartObject();

        if (KanbanTicket.CleanedOptional(value.Branch) is { } branch)
            writer.WriteString("branch", branch);

        writer.WriteString("created_at", KanbanDateCodec.Format(value.CreatedAt));
        writer.WriteString("description", value.Description ?? "");

        if (KanbanTicket.CleanedOptional(value.Error) is { } error)
            writer.WriteString("error", error);

        writer.WriteString("id", value.Id.ToString("D"));

        if (KanbanTicket.CleanedOptional(value.JobId) is { } jobId)
            writer.WriteString("job_id", jobId);

        if (value.NeedsAttention)
            writer.WriteBoolean("needs_attention", true);

        if (value.Paused)
            writer.WriteBoolean("paused", true);

        var urls = value.EffectivePrUrls;
        var primaryPr = KanbanTicket.CleanedOptional(value.PrUrl) ?? urls.FirstOrDefault();
        if (primaryPr is not null)
            writer.WriteString("pr_url", primaryPr);

        if (urls.Count > 0)
        {
            writer.WritePropertyName("pr_urls");
            writer.WriteStartArray();
            foreach (var u in urls)
                writer.WriteStringValue(u);
            writer.WriteEndArray();
        }

        if (KanbanTicket.CleanedOptional(value.Progress) is { } progress)
            writer.WriteString("progress", progress);

        if (value.ProjectId is { } projectId)
            writer.WriteString("project_id", projectId.ToString("D"));

        if (KanbanTicket.CleanedOptional(value.ProjectName) is { } projectName)
            writer.WriteString("project_name", projectName);

        if (KanbanTicket.CleanedOptional(value.ProjectPath) is { } projectPath)
            writer.WriteString("project_path", projectPath);

        var validReplies = value.Replies?.Where(r => !string.IsNullOrWhiteSpace(r.Text)).ToList() ?? [];
        if (validReplies.Count > 0)
        {
            writer.WritePropertyName("replies");
            writer.WriteStartArray();
            foreach (var reply in validReplies)
                JsonSerializer.Serialize(writer, reply, options);
            writer.WriteEndArray();
        }

        if (value.ResumeRequested)
            writer.WriteBoolean("resume_requested", true);

        if (KanbanTicket.CleanedOptional(value.ReviewFeedback) is { } reviewFeedback)
            writer.WriteString("review_feedback", reviewFeedback);

        writer.WriteString("status", value.Status.ToWireValue());
        writer.WriteString("title", value.Title ?? "");
        writer.WriteString("updated_at", KanbanDateCodec.Format(value.UpdatedAt));

        writer.WriteEndObject();
    }

    private static string? TryGetString(JsonElement obj, string key) =>
        obj.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString()
            : null;

    private static bool TryGetBool(JsonElement obj, string key)
    {
        if (!obj.TryGetProperty(key, out var prop))
            return false;
        return prop.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.Number when prop.TryGetInt32(out var n) => n != 0,
            _ => false
        };
    }
}

[JsonConverter(typeof(KanbanPausedProjectJsonConverter))]
public sealed class KanbanPausedProject : IEquatable<KanbanPausedProject>
{
    public string Name { get; set; }
    public string? Path { get; set; }

    public KanbanPausedProject(string? name, string? path = null)
    {
        var cleanedPath = KanbanTicket.CleanedOptional(path);
        Path = cleanedPath is null ? null : KanbanTicket.StandardizeStoredPath(cleanedPath);
        Name = KanbanTicket.CleanedOptional(name) ?? (Path is not null ? KanbanTicket.LastPathComponent(Path) : "");
    }

    public KanbanPausedProject Clone() => new(Name, Path);

    public bool Matches(string? candidateName, string? candidatePath)
    {
        var cleanedCandidatePath = KanbanTicket.CleanedOptional(candidatePath);
        if (Path is not null && cleanedCandidatePath is not null)
        {
            if (string.Equals(
                    KanbanTicket.StandardizeStoredPath(Path),
                    KanbanTicket.StandardizeStoredPath(cleanedCandidatePath),
                    StringComparison.Ordinal))
            {
                return true;
            }
        }
        var cleanedCandidateName = KanbanTicket.CleanedOptional(candidateName);
        if (!string.IsNullOrEmpty(Name) && cleanedCandidateName is not null &&
            string.Equals(Name, cleanedCandidateName, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        return false;
    }

    public Dictionary<string, object?> ToControlDictionary()
    {
        var dict = new Dictionary<string, object?>(StringComparer.Ordinal) { ["name"] = Name };
        if (Path is not null)
            dict["path"] = Path;
        return dict;
    }

    public bool Equals(KanbanPausedProject? other) =>
        other is not null &&
        string.Equals(Name, other.Name, StringComparison.Ordinal) &&
        string.Equals(Path, other.Path, StringComparison.Ordinal);

    public override bool Equals(object? obj) => Equals(obj as KanbanPausedProject);

    public override int GetHashCode() => HashCode.Combine(Name, Path);
}

public sealed class KanbanPausedProjectJsonConverter : JsonConverter<KanbanPausedProject>
{
    public override KanbanPausedProject Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        using var doc = JsonDocument.ParseValue(ref reader);
        return TryDecode(doc.RootElement) ?? throw new JsonException("Empty paused project.");
    }

    internal static KanbanPausedProject? TryDecode(JsonElement element)
    {
        if (element.ValueKind == JsonValueKind.String)
        {
            var trimmed = (element.GetString() ?? "").Trim();
            return trimmed.Length == 0 ? null : new KanbanPausedProject(trimmed, null);
        }
        if (element.ValueKind != JsonValueKind.Object)
            return null;

        var rawPath = element.TryGetProperty("path", out var pathEl) && pathEl.ValueKind == JsonValueKind.String
            ? KanbanTicket.CleanedOptional(pathEl.GetString())
            : null;
        var rawName = element.TryGetProperty("name", out var nameEl) && nameEl.ValueKind == JsonValueKind.String
            ? KanbanTicket.CleanedOptional(nameEl.GetString())
            : null;
        if (rawName is null && rawPath is null)
            return null;
        return new KanbanPausedProject(rawName, rawPath);
    }

    public override void Write(Utf8JsonWriter writer, KanbanPausedProject value, JsonSerializerOptions options)
    {
        writer.WriteStartObject();
        writer.WriteString("name", value.Name ?? "");
        if (KanbanTicket.CleanedOptional(value.Path) is { } path)
            writer.WriteString("path", KanbanTicket.StandardizeStoredPath(path));
        writer.WriteEndObject();
    }
}

[JsonConverter(typeof(KanbanPauseStateJsonConverter))]
public sealed class KanbanPauseState : IEquatable<KanbanPauseState>
{
    public bool All { get; set; }
    public List<KanbanPausedProject> Projects { get; set; }
    public DateTimeOffset? UpdatedAt { get; set; }

    public KanbanPauseState(bool all = false, IEnumerable<KanbanPausedProject>? projects = null, DateTimeOffset? updatedAt = null)
    {
        All = all;
        Projects = Normalize(projects);
        UpdatedAt = updatedAt;
    }

    public KanbanPauseState Clone() => new(All, Projects.Select(p => p.Clone()), UpdatedAt);

    [JsonIgnore]
    public bool IsEmpty => !All && Projects.Count == 0;

    public bool IsProjectPaused(string? name, string? path) =>
        Projects.Any(p => p.Matches(name, path));

    public bool IsEffectivelyPaused(string? name, string? path) =>
        All || IsProjectPaused(name, path);

    public void SetProjectPaused(bool paused, string name, string? path, DateTimeOffset? now = null)
    {
        var entry = new KanbanPausedProject(name, path);
        Projects.RemoveAll(existing => existing.Matches(entry.Name, entry.Path));
        if (paused && (!string.IsNullOrEmpty(entry.Name) || entry.Path is not null))
            Projects.Add(entry);
        Projects = Normalize(Projects);
        UpdatedAt = now ?? DateTimeOffset.UtcNow;
    }

    public void SetAllPaused(bool paused, bool clearProjects = false, DateTimeOffset? now = null)
    {
        All = paused;
        if (clearProjects)
            Projects.Clear();
        else
            Projects = Normalize(Projects);
        UpdatedAt = now ?? DateTimeOffset.UtcNow;
    }

    public Dictionary<string, object?> ToControlDictionary()
    {
        var dict = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["all"] = All,
            ["projects"] = Normalize(Projects).Select(p => p.ToControlDictionary()).ToList()
        };
        if (UpdatedAt is { } ts)
            dict["updated_at"] = KanbanDateCodec.Format(ts);
        return dict;
    }

    public static List<KanbanPausedProject> Normalize(IEnumerable<KanbanPausedProject>? items)
    {
        var result = new List<KanbanPausedProject>();
        if (items is null)
            return result;
        foreach (var item in items)
        {
            if (string.IsNullOrEmpty(item.Name) && item.Path is null)
                continue;
            if (!result.Any(existing => existing.Matches(item.Name, item.Path)))
                result.Add(item.Clone());
        }
        result.Sort(static (lhs, rhs) =>
        {
            var cmp = string.Compare(lhs.Name, rhs.Name, StringComparison.OrdinalIgnoreCase);
            if (cmp != 0) return cmp;
            return string.Compare(lhs.Path ?? "", rhs.Path ?? "", StringComparison.OrdinalIgnoreCase);
        });
        return result;
    }

    public bool Equals(KanbanPauseState? other) =>
        other is not null &&
        All == other.All &&
        KanbanPauseState.Normalize(Projects).SequenceEqual(KanbanPauseState.Normalize(other.Projects)) &&
        UpdatedAt?.ToUnixTimeSeconds() == other.UpdatedAt?.ToUnixTimeSeconds();

    public override bool Equals(object? obj) => Equals(obj as KanbanPauseState);

    public override int GetHashCode() => HashCode.Combine(All, Projects.Count, UpdatedAt?.ToUnixTimeSeconds());
}

public sealed class KanbanPauseStateJsonConverter : JsonConverter<KanbanPauseState>
{
    public override KanbanPauseState Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        using var doc = JsonDocument.ParseValue(ref reader);
        return DecodeElement(doc.RootElement);
    }

    internal static KanbanPauseState DecodeElement(JsonElement element)
    {
        if (element.ValueKind != JsonValueKind.Object)
            return new KanbanPauseState();

        var all = element.TryGetProperty("all", out var allEl) &&
                  (allEl.ValueKind == JsonValueKind.True ||
                   (allEl.ValueKind == JsonValueKind.Number && allEl.TryGetInt32(out var n) && n != 0));

        var items = new List<KanbanPausedProject>();
        if (element.TryGetProperty("projects", out var projEl) && projEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in projEl.EnumerateArray())
            {
                var decoded = KanbanPausedProjectJsonConverter.TryDecode(item);
                if (decoded is not null)
                    items.Add(decoded);
            }
        }
        var updatedAt = KanbanDateCodec.DecodeProperty(element, "updated_at");
        return new KanbanPauseState(all, items, updatedAt);
    }

    public override void Write(Utf8JsonWriter writer, KanbanPauseState value, JsonSerializerOptions options)
    {
        writer.WriteStartObject();
        writer.WriteBoolean("all", value.All);
        writer.WritePropertyName("projects");
        writer.WriteStartArray();
        foreach (var project in KanbanPauseState.Normalize(value.Projects))
            JsonSerializer.Serialize(writer, project, options);
        writer.WriteEndArray();
        if (value.UpdatedAt is { } updatedAt)
            writer.WriteString("updated_at", KanbanDateCodec.Format(updatedAt));
        writer.WriteEndObject();
    }
}

[JsonConverter(typeof(KanbanBoardDocumentJsonConverter))]
public sealed class KanbanBoardDocument : IEquatable<KanbanBoardDocument>
{
    internal static readonly HashSet<string> KnownTopLevelKeys = new(StringComparer.Ordinal)
    {
        "version",
        "tickets",
        "pause",
        "project_colors"
    };

    internal bool HasExplicitPause { get; set; }

    public int Version { get; set; } = 1;
    public KanbanPauseState Pause { get; set; } = new();
    public Dictionary<string, string> ProjectColors { get; set; } = new(StringComparer.Ordinal);
    public List<KanbanTicket> Tickets { get; set; } = [];
    public Dictionary<string, JsonElement> ExtraTopLevel { get; set; } = new(StringComparer.Ordinal);

    public KanbanBoardDocument()
    {
    }

    public KanbanBoardDocument(
        int version,
        IEnumerable<KanbanTicket>? tickets = null,
        KanbanPauseState? pause = null,
        IReadOnlyDictionary<string, string>? projectColors = null,
        IReadOnlyDictionary<string, JsonElement>? extraTopLevel = null)
    {
        Version = version;
        Tickets = tickets?.Select(t => t.Clone()).ToList() ?? [];
        if (pause is not null)
        {
            Pause = pause.Clone();
            HasExplicitPause = true;
        }
        ProjectColors = NormalizeProjectColors(projectColors);
        if (extraTopLevel is not null)
        {
            foreach (var (k, v) in extraTopLevel)
            {
                if (!KnownTopLevelKeys.Contains(k))
                    ExtraTopLevel[k] = v.Clone();
            }
        }
    }

    public KanbanBoardDocument Clone()
    {
        var copy = new KanbanBoardDocument(Version, Tickets, Pause, ProjectColors, ExtraTopLevel)
        {
            HasExplicitPause = HasExplicitPause
        };
        return copy;
    }

    public Dictionary<string, KanbanProjectColor> GetTypedProjectColors()
    {
        var map = new Dictionary<string, KanbanProjectColor>(StringComparer.Ordinal);
        foreach (var (rawKey, rawVal) in ProjectColors)
        {
            if (KanbanProjectPaletteResolver.NormalizeStorageKey(rawKey) is { } key &&
                KanbanProjectColorExtensions.TryParse(rawVal, out var color))
            {
                map[key] = color;
            }
        }
        return map;
    }

    public static Dictionary<string, string> NormalizeProjectColors(IReadOnlyDictionary<string, string>? raw)
    {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        if (raw is null)
            return result;
        foreach (var (rawKey, rawVal) in raw)
        {
            if (KanbanProjectPaletteResolver.NormalizeStorageKey(rawKey) is { } key &&
                KanbanProjectColorExtensions.TryParse(rawVal, out var color))
            {
                result[key] = color.WireName();
            }
        }
        return result;
    }

    public bool Equals(KanbanBoardDocument? other)
    {
        if (other is null) return false;
        if (ReferenceEquals(this, other)) return true;
        if (Version != other.Version || !Pause.Equals(other.Pause) || !Tickets.SequenceEqual(other.Tickets))
            return false;

        var lhsColors = NormalizeProjectColors(ProjectColors);
        var rhsColors = NormalizeProjectColors(other.ProjectColors);
        if (lhsColors.Count != rhsColors.Count)
            return false;
        foreach (var (k, v) in lhsColors)
        {
            if (!rhsColors.TryGetValue(k, out var rv) || !string.Equals(v, rv, StringComparison.Ordinal))
                return false;
        }

        if (ExtraTopLevel.Count != other.ExtraTopLevel.Count)
            return false;
        foreach (var (k, v) in ExtraTopLevel)
        {
            if (!other.ExtraTopLevel.TryGetValue(k, out var ov) ||
                !string.Equals(v.GetRawText(), ov.GetRawText(), StringComparison.Ordinal))
            {
                return false;
            }
        }
        return true;
    }

    public override bool Equals(object? obj) => Equals(obj as KanbanBoardDocument);

    public override int GetHashCode() => HashCode.Combine(Version, Tickets.Count, Pause);
}

public sealed class KanbanBoardDocumentJsonConverter : JsonConverter<KanbanBoardDocument>
{
    public override KanbanBoardDocument Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        using var doc = JsonDocument.ParseValue(ref reader);
        var root = doc.RootElement;

        if (root.ValueKind == JsonValueKind.Array)
        {
            var bareTickets = new List<KanbanTicket>();
            foreach (var item in root.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object)
                    bareTickets.Add(KanbanTicketJsonConverter.DecodeElement(item));
            }
            return new KanbanBoardDocument { Version = 1, Tickets = bareTickets };
        }

        if (root.ValueKind != JsonValueKind.Object)
            throw new JsonException($"Unexpected kanban.json root token: {root.ValueKind}.");

        var board = new KanbanBoardDocument
        {
            Version = root.TryGetProperty("version", out var verEl) &&
                      verEl.ValueKind == JsonValueKind.Number &&
                      verEl.TryGetInt32(out var ver)
                ? ver
                : 1
        };

        if (root.TryGetProperty("tickets", out var ticketsEl) && ticketsEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in ticketsEl.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object)
                    board.Tickets.Add(KanbanTicketJsonConverter.DecodeElement(item));
            }
        }

        if (root.TryGetProperty("pause", out var pauseEl) && pauseEl.ValueKind == JsonValueKind.Object)
        {
            board.Pause = KanbanPauseStateJsonConverter.DecodeElement(pauseEl);
            board.HasExplicitPause = true;
        }

        if (root.TryGetProperty("project_colors", out var colorsEl) && colorsEl.ValueKind == JsonValueKind.Object)
        {
            var rawColors = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var prop in colorsEl.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.String && prop.Value.GetString() is { } val)
                    rawColors[prop.Name] = val;
            }
            board.ProjectColors = KanbanBoardDocument.NormalizeProjectColors(rawColors);
        }

        foreach (var prop in root.EnumerateObject())
        {
            if (!KanbanBoardDocument.KnownTopLevelKeys.Contains(prop.Name))
                board.ExtraTopLevel[prop.Name] = prop.Value.Clone();
        }

        return board;
    }

    public override void Write(Utf8JsonWriter writer, KanbanBoardDocument value, JsonSerializerOptions options)
    {
        writer.WriteStartObject();

        // Write all top-level properties in deterministic sorted key order (matching Python sort_keys=True & Swift .sortedKeys).
        var cleanedColors = KanbanBoardDocument.NormalizeProjectColors(value.ProjectColors);
        var writePause = value.HasExplicitPause || !value.Pause.IsEmpty || value.Pause.UpdatedAt.HasValue;

        var keys = new List<string>(4 + value.ExtraTopLevel.Count) { "tickets", "version" };
        if (writePause)
            keys.Add("pause");
        if (cleanedColors.Count > 0)
            keys.Add("project_colors");
        foreach (var extraKey in value.ExtraTopLevel.Keys)
        {
            if (!KanbanBoardDocument.KnownTopLevelKeys.Contains(extraKey))
                keys.Add(extraKey);
        }
        keys.Sort(StringComparer.Ordinal);

        foreach (var key in keys)
        {
            switch (key)
            {
                case "version":
                    writer.WriteNumber("version", value.Version);
                    break;
                case "pause":
                    writer.WritePropertyName("pause");
                    JsonSerializer.Serialize(writer, value.Pause, options);
                    break;
                case "project_colors":
                    writer.WritePropertyName("project_colors");
                    writer.WriteStartObject();
                    foreach (var colorKey in cleanedColors.Keys.OrderBy(k => k, StringComparer.Ordinal))
                        writer.WriteString(colorKey, cleanedColors[colorKey]);
                    writer.WriteEndObject();
                    break;
                case "tickets":
                    writer.WritePropertyName("tickets");
                    writer.WriteStartArray();
                    foreach (var ticket in value.Tickets)
                        JsonSerializer.Serialize(writer, ticket, options);
                    writer.WriteEndArray();
                    break;
                default:
                    if (value.ExtraTopLevel.TryGetValue(key, out var extraVal))
                    {
                        writer.WritePropertyName(key);
                        extraVal.WriteTo(writer);
                    }
                    break;
            }
        }

        writer.WriteEndObject();
    }
}
