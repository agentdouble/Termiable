using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Cto;
using Termiable.Core.Markdown;
using Termiable.Core.Workspace;

namespace Termiable.Core.Chatable;

[JsonConverter(typeof(ChatableAgentKindJsonConverter))]
public enum ChatableAgentKind
{
    Agy,
    Claude,
    Codex,
    OpenCode,
    Pi
}

public sealed class ChatableAgentKindJsonConverter : JsonConverter<ChatableAgentKind>
{
    public override ChatableAgentKind Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        ChatableAgentExtensions.ParseAgent(reader.GetString());

    public override void Write(Utf8JsonWriter writer, ChatableAgentKind value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.ToWireName());
}

[JsonConverter(typeof(ChatableMessageRoleJsonConverter))]
public enum ChatableMessageRole
{
    User,
    Assistant,
    /// <summary>Something that happened in the conversation, said by nobody.</summary>
    System
}

public sealed class ChatableMessageRoleJsonConverter : JsonConverter<ChatableMessageRole>
{
    public override ChatableMessageRole Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.GetString()?.ToLowerInvariant() switch
        {
            "assistant" => ChatableMessageRole.Assistant,
            "system" => ChatableMessageRole.System,
            _ => ChatableMessageRole.User
        };

    public override void Write(Utf8JsonWriter writer, ChatableMessageRole value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value switch
        {
            ChatableMessageRole.Assistant => "assistant",
            ChatableMessageRole.System => "system",
            _ => "user"
        });
}

/// <summary>
/// Reads both ISO-8601 strings and numeric Apple/Unix epoch timestamps (for seamless macOS transcript compatibility)
/// and writes standard UTC ISO-8601 strings matching Swift's <c>.iso8601</c> strategy.
/// </summary>
public sealed class Iso8601DateTimeOffsetJsonConverter : JsonConverter<DateTimeOffset>
{
    // Apple Foundation reference date: 2001-01-01T00:00:00Z = 978307200 Unix seconds.
    private const double AppleReferenceEpochUnixSeconds = 978_307_200.0;

    public override DateTimeOffset Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String)
        {
            var raw = reader.GetString();
            if (!string.IsNullOrWhiteSpace(raw) &&
                DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var parsed))
            {
                return parsed;
            }
            return DateTimeOffset.UtcNow;
        }

        if (reader.TokenType == JsonTokenType.Number && reader.TryGetDouble(out var number))
        {
            // Numbers < 1_200_000_000 in 2024+ transcripts are Apple reference epoch seconds; larger are Unix epoch seconds.
            var unixSeconds = number < 1_200_000_000.0 ? number + AppleReferenceEpochUnixSeconds : number;
            return DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(unixSeconds * 1000.0));
        }

        return DateTimeOffset.UtcNow;
    }

    public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture));
}

public static class ChatableAgentExtensions
{
    public static ChatableAgentKind ParseAgent(string? raw) => raw?.Trim().ToLowerInvariant() switch
    {
        "claude" or "claude-code" => ChatableAgentKind.Claude,
        "codex" => ChatableAgentKind.Codex,
        "opencode" => ChatableAgentKind.OpenCode,
        "pi" or "pi-coding-agent" => ChatableAgentKind.Pi,
        _ => ChatableAgentKind.Agy
    };

    public static ChatableAgentKind? TryParseAgent(string? raw) => raw?.Trim().ToLowerInvariant() switch
    {
        "agy" or "antigravity" => ChatableAgentKind.Agy,
        "claude" or "claude-code" => ChatableAgentKind.Claude,
        "codex" => ChatableAgentKind.Codex,
        "opencode" => ChatableAgentKind.OpenCode,
        "pi" or "pi-coding-agent" => ChatableAgentKind.Pi,
        _ => null
    };

    public static string ToWireName(this ChatableAgentKind agent) => agent switch
    {
        ChatableAgentKind.Claude => "claude",
        ChatableAgentKind.Codex => "codex",
        ChatableAgentKind.OpenCode => "opencode",
        ChatableAgentKind.Pi => "pi",
        _ => "agy"
    };

    public static string DisplayTitle(this ChatableAgentKind agent) => agent switch
    {
        ChatableAgentKind.Claude => "Claude",
        ChatableAgentKind.Codex => "Codex",
        ChatableAgentKind.OpenCode => "OpenCode",
        ChatableAgentKind.Pi => "Pi",
        _ => "AGY"
    };

    public static string ProgramApplication(this ChatableAgentKind agent) => agent switch
    {
        ChatableAgentKind.Claude => "claude",
        ChatableAgentKind.Codex => "codex",
        ChatableAgentKind.OpenCode => "opencode",
        ChatableAgentKind.Pi => "pi",
        _ => "antigravity"
    };
}

public static class ChatableTabStateExtensions
{
    public static ChatableAgentKind GetAgentKind(this ChatableTabState state) =>
        ChatableAgentExtensions.ParseAgent(state.Agent);

    public static void SetAgentKind(this ChatableTabState state, ChatableAgentKind agent) =>
        state.Agent = agent.ToWireName();

    public static string? GetConversationId(this ChatableTabState state, ChatableAgentKind agent) =>
        state.ConversationIds.TryGetValue(agent.ToWireName(), out var raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim()
            : null;

    public static void SetConversationId(this ChatableTabState state, ChatableAgentKind agent, string? id)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(id))
            state.ConversationIds[key] = id.Trim();
        else
            state.ConversationIds.Remove(key);
    }

    public static string? GetModelOverride(this ChatableTabState state, ChatableAgentKind agent) =>
        state.ModelOverrides.TryGetValue(agent.ToWireName(), out var raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim()
            : null;

    public static void SetModelOverride(this ChatableTabState state, ChatableAgentKind agent, string? model)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(model))
            state.ModelOverrides[key] = model.Trim();
        else
            state.ModelOverrides.Remove(key);
    }

    public static string? GetEffortOverride(this ChatableTabState state, ChatableAgentKind agent) =>
        state.EffortOverrides.TryGetValue(agent.ToWireName(), out var raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim()
            : null;

    public static void SetEffortOverride(this ChatableTabState state, ChatableAgentKind agent, string? effort)
    {
        var key = agent.ToWireName();
        if (!string.IsNullOrWhiteSpace(effort))
            state.EffortOverrides[key] = effort.Trim();
        else
            state.EffortOverrides.Remove(key);
    }

    public static string GetFolderName(this ChatableTabState state)
    {
        var trimmed = state.Directory.Trim();
        if (trimmed.Length == 0) return "Chatable";
        var stripped = trimmed.TrimEnd('/', '\\');
        if (stripped.Length == 0) return trimmed;
        var idx = stripped.LastIndexOfAny(['/', '\\']);
        var last = idx >= 0 ? stripped[(idx + 1)..] : stripped;
        return last.Length == 0 ? trimmed : last;
    }

    public static string GetTabTitle(this ChatableTabState state)
    {
        if (!string.IsNullOrWhiteSpace(state.Title))
            return state.Title.Trim();
        return $"{state.GetAgentKind().DisplayTitle()} · {state.GetFolderName()}";
    }
}

public sealed record ChatableImageAttachment
{
    public static readonly IReadOnlySet<string> SupportedExtensions =
        new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "tif", "bmp"
        };

    [JsonPropertyName("id")]
    public Guid Id { get; init; } = Guid.NewGuid();

    [JsonPropertyName("filename")]
    public string Filename { get; init; } = "";

    [JsonPropertyName("localPath")]
    public string LocalPath { get; init; } = "";

    [JsonPropertyName("mimeType")]
    public string MimeType { get; init; } = "image/png";

    public ChatableImageAttachment() { }

    public ChatableImageAttachment(Guid id, string filename, string localPath, string mimeType = "image/png")
    {
        Id = id;
        Filename = filename;
        LocalPath = localPath;
        MimeType = mimeType;
    }

    public static bool IsSupportedExtension(string? extensionOrPath)
    {
        if (string.IsNullOrWhiteSpace(extensionOrPath)) return false;
        var ext = extensionOrPath.Contains('.') ? Path.GetExtension(extensionOrPath) : extensionOrPath;
        return SupportedExtensions.Contains(ext.TrimStart('.'));
    }

    public static string MimeTypeForExtension(string? ext) => ext?.Trim().TrimStart('.').ToLowerInvariant() switch
    {
        "jpg" or "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "heic" => "image/heic",
        "tif" or "tiff" => "image/tiff",
        "bmp" => "image/bmp",
        _ => "image/png"
    };
}

public sealed record ChatableUsageSummary
{
    [JsonPropertyName("inputTokens")]
    public int InputTokens { get; init; }

    [JsonPropertyName("outputTokens")]
    public int OutputTokens { get; init; }

    [JsonPropertyName("cachedInputTokens")]
    public int CachedInputTokens { get; init; }

    [JsonPropertyName("costUSD")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? CostUsd { get; init; }

    [JsonPropertyName("contextWindow")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? ContextWindow { get; init; }

    [JsonPropertyName("cachedIncludedInInput")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? CachedIncludedInInput { get; init; }

    public ChatableUsageSummary() { }

    public ChatableUsageSummary(
        int inputTokens = 0,
        int outputTokens = 0,
        int cachedInputTokens = 0,
        double? costUsd = null,
        int? contextWindow = null,
        bool? cachedIncludedInInput = null)
    {
        InputTokens = Math.Max(0, inputTokens);
        OutputTokens = Math.Max(0, outputTokens);
        CachedInputTokens = Math.Max(0, cachedInputTokens);
        CostUsd = costUsd;
        ContextWindow = contextWindow;
        CachedIncludedInInput = cachedIncludedInInput;
    }

    [JsonIgnore]
    public int TotalContextTokens =>
        CachedIncludedInInput == true ? InputTokens : InputTokens + CachedInputTokens;

    [JsonIgnore]
    public int TotalTokens => TotalContextTokens + OutputTokens;

    [JsonIgnore]
    public bool HasData => TotalTokens > 0 || (CostUsd ?? 0.0) > 0.0;

    public ChatableUsageSummary Merged(ChatableUsageSummary newer)
    {
        var hasNewInput = newer.InputTokens > 0 || newer.CachedInputTokens > 0;
        return new ChatableUsageSummary(
            inputTokens: hasNewInput ? newer.InputTokens : InputTokens,
            outputTokens: newer.OutputTokens > 0 ? newer.OutputTokens : OutputTokens,
            cachedInputTokens: hasNewInput ? newer.CachedInputTokens : CachedInputTokens,
            costUsd: newer.CostUsd ?? CostUsd,
            contextWindow: newer.ContextWindow ?? ContextWindow,
            cachedIncludedInInput: newer.CachedIncludedInInput ?? CachedIncludedInInput);
    }

    public ChatableUsageSummary MergingMetadata(ChatableUsageSummary metadata) => new(
        inputTokens: InputTokens,
        outputTokens: OutputTokens > 0 ? OutputTokens : metadata.OutputTokens,
        cachedInputTokens: CachedInputTokens,
        costUsd: metadata.CostUsd ?? CostUsd,
        contextWindow: metadata.ContextWindow ?? ContextWindow,
        cachedIncludedInInput: CachedIncludedInInput);

    public int EffectiveContextWindow(ChatableAgentKind agent, string? modelHint)
    {
        if (ContextWindow is > 0)
            return ContextWindow.Value;

        var lower = (modelHint ?? "").ToLowerInvariant();
        if (lower.Contains("1m", StringComparison.Ordinal) || lower.Contains("gemini", StringComparison.Ordinal))
            return 1_000_000;
        if (lower.Contains("claude", StringComparison.Ordinal) ||
            lower.Contains("sonnet", StringComparison.Ordinal) ||
            lower.Contains("opus", StringComparison.Ordinal) ||
            lower.Contains("haiku", StringComparison.Ordinal))
        {
            return 200_000;
        }
        if (lower.Contains("gpt-6.1-terra", StringComparison.Ordinal))
            return 500_000;
        if (lower.Contains("gpt-6", StringComparison.Ordinal) ||
            lower.Contains("gpt-5", StringComparison.Ordinal) ||
            lower.Contains("codex", StringComparison.Ordinal) ||
            lower.Contains("o3", StringComparison.Ordinal) ||
            lower.Contains("o4", StringComparison.Ordinal))
        {
            return 200_000;
        }

        return agent switch
        {
            ChatableAgentKind.Agy => 1_000_000,
            _ => 200_000
        };
    }

    public string? CompactDisplay(ChatableAgentKind agent, string? modelHint = null)
    {
        if (!HasData) return null;
        var parts = new List<string>(3);
        var contextLoad = TotalContextTokens > 0 ? TotalContextTokens : TotalTokens;
        var window = EffectiveContextWindow(agent, modelHint);
        if (window > 0 && contextLoad > 0)
        {
            var pct = Math.Clamp((int)Math.Round(contextLoad / (double)window * 100.0), 1, 100);
            parts.Add($"{pct}% ctx");
        }
        if (TotalTokens > 0)
            parts.Add($"{FormatTokenCount(TotalTokens)} tok");
        if (CostUsd is >= 0.001)
            parts.Add(string.Create(CultureInfo.InvariantCulture, $"${CostUsd.Value:F2}"));

        return parts.Count == 0 ? null : string.Join(" · ", parts);
    }

    public string DetailedTooltip(ChatableAgentKind agent, string? modelHint = null)
    {
        var lines = new List<string>();
        if (InputTokens > 0) lines.Add($"Input: {InputTokens.ToString(CultureInfo.InvariantCulture)} tokens");
        if (CachedInputTokens > 0) lines.Add($"Cached: {CachedInputTokens.ToString(CultureInfo.InvariantCulture)} tokens");
        if (OutputTokens > 0) lines.Add($"Output: {OutputTokens.ToString(CultureInfo.InvariantCulture)} tokens");
        var window = EffectiveContextWindow(agent, modelHint);
        if (window > 0) lines.Add($"Context window: {FormatTokenCount(window)} tokens");
        if (CostUsd is > 0) lines.Add(string.Create(CultureInfo.InvariantCulture, $"Cost: ${CostUsd.Value:F4}"));
        return string.Join('\n', lines);
    }

    public static string FormatTokenCount(int count)
    {
        if (count >= 1_000_000)
            return string.Create(CultureInfo.InvariantCulture, $"{count / 1_000_000.0:F1}M");
        if (count >= 1_000)
            return string.Create(CultureInfo.InvariantCulture, $"{count / 1_000.0:F1}k");
        return count.ToString(CultureInfo.InvariantCulture);
    }
}

public sealed record ChatablePromptChoice
{
    [JsonPropertyName("label")]
    public string Label { get; init; } = "";

    [JsonPropertyName("value")]
    public string Value { get; init; } = "";

    [JsonPropertyName("isRecommended")]
    public bool IsRecommended { get; init; }

    public ChatablePromptChoice() { }

    public ChatablePromptChoice(string label, string? value = null, bool isRecommended = false)
    {
        Label = label;
        Value = string.IsNullOrEmpty(value) ? label : value;
        IsRecommended = isRecommended;
    }
}

public sealed record ChatableQuestionPrompt
{
    [JsonPropertyName("question")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Question { get; init; }

    [JsonPropertyName("options")]
    public IReadOnlyList<ChatablePromptChoice> Options { get; init; } = [];

    public ChatableQuestionPrompt() { }

    public ChatableQuestionPrompt(string? question, IReadOnlyList<ChatablePromptChoice> options)
    {
        Question = question;
        Options = options;
    }
}

public static class ChatableQuestionDetector
{
    public static IReadOnlyList<ChatableQuestionPrompt> ParseStructuredQuestions(JsonElement parameters)
    {
        if (parameters.ValueKind != JsonValueKind.Object ||
            !parameters.TryGetProperty("questions", out var questionsEl) ||
            questionsEl.ValueKind != JsonValueKind.Array)
        {
            return [];
        }

        var prompts = new List<ChatableQuestionPrompt>();
        foreach (var entry in questionsEl.EnumerateArray())
        {
            if (entry.ValueKind != JsonValueKind.Object) continue;

            var questionText = entry.TryGetProperty("question", out var qEl) && qEl.ValueKind == JsonValueKind.String
                ? qEl.GetString()?.Trim()
                : null;
            if (string.IsNullOrEmpty(questionText))
                questionText = null;

            var options = new List<ChatablePromptChoice>();
            if (entry.TryGetProperty("options", out var optsEl) && optsEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var optEl in optsEl.EnumerateArray())
                {
                    if (optEl.ValueKind == JsonValueKind.String)
                    {
                        var trimmed = optEl.GetString()?.Trim() ?? "";
                        if (trimmed.Length == 0) continue;
                        var recommended = trimmed.Contains("(recommended)", StringComparison.OrdinalIgnoreCase) ||
                                          trimmed.Contains("(recommandé)", StringComparison.OrdinalIgnoreCase) ||
                                          trimmed.Contains("(recommande)", StringComparison.OrdinalIgnoreCase);
                        var clean = trimmed
                            .Replace("(Recommended)", "", StringComparison.OrdinalIgnoreCase)
                            .Replace("(Recommandé)", "", StringComparison.OrdinalIgnoreCase)
                            .Replace("(Recommande)", "", StringComparison.OrdinalIgnoreCase)
                            .Trim();
                        var effective = clean.Length > 0 ? clean : trimmed;
                        options.Add(new ChatablePromptChoice(effective, effective, recommended));
                    }
                    else if (optEl.ValueKind == JsonValueKind.Object)
                    {
                        var label = optEl.TryGetProperty("label", out var lEl) && lEl.ValueKind == JsonValueKind.String
                            ? lEl.GetString()?.Trim() ?? ""
                            : "";
                        if (label.Length == 0) continue;
                        var value = optEl.TryGetProperty("value", out var vEl) && vEl.ValueKind == JsonValueKind.String
                            ? vEl.GetString()?.Trim()
                            : null;
                        var recommended = label.Contains("recommended", StringComparison.OrdinalIgnoreCase) ||
                                          label.Contains("recommandé", StringComparison.OrdinalIgnoreCase) ||
                                          label.Contains("recommande", StringComparison.OrdinalIgnoreCase);
                        options.Add(new ChatablePromptChoice(label, string.IsNullOrEmpty(value) ? label : value, recommended));
                    }
                }
            }

            if (options.Count > 0)
                prompts.Add(new ChatableQuestionPrompt(questionText, options));
        }

        return prompts;
    }

    public static IReadOnlyList<ChatableQuestionPrompt> DetectFallbackChoices(string? markdown)
    {
        var detected = MarkdownParser.DetectTrailingChoices(markdown);
        if (detected.Count == 0) return [];

        var choices = detected
            .Select(c => new ChatablePromptChoice(c.Label, c.Value, c.IsRecommended))
            .ToArray();
        return [new ChatableQuestionPrompt(null, choices)];
    }
}

public sealed record ChatableQueuedPrompt(
    Guid Id,
    string Text,
    IReadOnlyList<ChatableImageAttachment> Attachments)
{
    public ChatableQueuedPrompt(string text, IReadOnlyList<ChatableImageAttachment>? attachments = null)
        : this(Guid.NewGuid(), text, attachments ?? [])
    {
    }
}

public sealed class ChatableMessage
{
    [JsonPropertyName("id")]
    public Guid Id { get; set; } = Guid.NewGuid();

    [JsonPropertyName("role")]
    public ChatableMessageRole Role { get; set; } = ChatableMessageRole.User;

    [JsonPropertyName("agent")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ChatableAgentKind? Agent { get; set; }

    [JsonPropertyName("text")]
    public string Text { get; set; } = "";

    [JsonPropertyName("activities")]
    public List<string> Activities { get; set; } = [];

    [JsonPropertyName("attachments")]
    public List<ChatableImageAttachment> Attachments { get; set; } = [];

    [JsonPropertyName("promptChoices")]
    public List<ChatableQuestionPrompt> PromptChoices { get; set; } = [];

    [JsonPropertyName("error")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Error { get; set; }

    [JsonPropertyName("createdAt")]
    [JsonConverter(typeof(Iso8601DateTimeOffsetJsonConverter))]
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;
}

public sealed record ChatableRemoteRunRef
{
    [JsonPropertyName("runID")]
    public string RunId { get; init; } = "";

    [JsonPropertyName("agent")]
    public ChatableAgentKind Agent { get; init; } = ChatableAgentKind.Agy;

    [JsonPropertyName("messageID")]
    public Guid MessageId { get; init; }

    [JsonPropertyName("stdoutOffset")]
    public long StdoutOffset { get; init; }

    public ChatableRemoteRunRef() { }

    public ChatableRemoteRunRef(string runId, ChatableAgentKind agent, Guid messageId, long stdoutOffset = 0)
    {
        RunId = runId;
        Agent = agent;
        MessageId = messageId;
        StdoutOffset = Math.Max(0, stdoutOffset);
    }
}

public sealed class ChatableTranscriptDocument
{
    [JsonPropertyName("version")]
    public int Version { get; set; } = 1;

    [JsonPropertyName("threadID")]
    public Guid ThreadId { get; set; } = Guid.NewGuid();

    [JsonPropertyName("messages")]
    public List<ChatableMessage> Messages { get; set; } = [];

    [JsonPropertyName("usage")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ChatableUsageSummary? Usage { get; set; }

    [JsonPropertyName("usageByAgent")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public Dictionary<string, ChatableUsageSummary>? UsageByAgent { get; set; }

    [JsonPropertyName("activeRemoteRun")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ChatableRemoteRunRef? ActiveRemoteRun { get; set; }

    [JsonPropertyName("pendingCompactionHandoff")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public CtoContextCompactionHandoff? PendingCompactionHandoff { get; set; }

    public ChatableUsageSummary? GetUsage(ChatableAgentKind agent)
    {
        if (UsageByAgent is not null && UsageByAgent.TryGetValue(agent.ToWireName(), out var mapped))
            return mapped;
        return UsageByAgent is null ? Usage : null;
    }

    public void MergeUsage(ChatableUsageSummary next, ChatableAgentKind agent)
    {
        UsageByAgent ??= new Dictionary<string, ChatableUsageSummary>(StringComparer.Ordinal);
        var key = agent.ToWireName();
        var merged = UsageByAgent.TryGetValue(key, out var existing) ? existing.Merged(next) : next;
        UsageByAgent[key] = merged;
        Usage = merged;
    }

    public void ClearUsage(ChatableAgentKind agent)
    {
        UsageByAgent ??= new Dictionary<string, ChatableUsageSummary>(StringComparer.Ordinal);
        UsageByAgent.Remove(agent.ToWireName());
        Usage = null;
    }
}

public sealed class ChatableArchivedConversation
{
    [JsonPropertyName("id")]
    public Guid Id { get; set; } = Guid.NewGuid();

    [JsonPropertyName("directory")]
    public string Directory { get; set; } = "";

    [JsonPropertyName("title")]
    public string Title { get; set; } = "";

    [JsonPropertyName("agent")]
    public ChatableAgentKind Agent { get; set; } = ChatableAgentKind.Agy;

    [JsonPropertyName("conversationIDs")]
    public Dictionary<string, string> ConversationIds { get; set; } = [];

    /// <summary>WSL distribution holding each conversation of CTO, empty for Windows.</summary>
    [JsonPropertyName("conversationDistributions")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public Dictionary<string, string>? ConversationDistributions { get; set; }

    [JsonPropertyName("messages")]
    public List<ChatableMessage> Messages { get; set; } = [];

    [JsonPropertyName("usage")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ChatableUsageSummary? Usage { get; set; }

    [JsonPropertyName("updatedAt")]
    [JsonConverter(typeof(Iso8601DateTimeOffsetJsonConverter))]
    public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.UtcNow;
}

/// <summary>
/// Parses <c>OSC 7503</c> JSON payloads emitted by <c>cta</c> (<c>{cwd?, directory?, agent?, prompt?, split?}</c>),
/// accepting either decoded UTF-8 JSON or raw Base64-encoded OSC 7503 payloads.
/// </summary>
public sealed record ChatableOscPayload
{
    [JsonPropertyName("cwd")]
    public string? Cwd { get; init; }

    [JsonPropertyName("directory")]
    public string? Directory { get; init; }

    [JsonPropertyName("agent")]
    public string? Agent { get; init; }

    [JsonPropertyName("prompt")]
    public string? Prompt { get; init; }

    [JsonPropertyName("split")]
    public bool? Split { get; init; }

    [JsonIgnore]
    public string? ResolvedDirectory
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(Cwd)) return Cwd.Trim();
            if (!string.IsNullOrWhiteSpace(Directory)) return Directory.Trim();
            return null;
        }
    }

    [JsonIgnore]
    public ChatableAgentKind? ResolvedAgent => ChatableAgentExtensions.TryParseAgent(Agent);

    [JsonIgnore]
    public string? ResolvedPrompt => string.IsNullOrWhiteSpace(Prompt) ? null : Prompt.Trim();

    public static ChatableOscPayload? Parse(string? rawPayload)
    {
        if (string.IsNullOrWhiteSpace(rawPayload))
            return null;

        var trimmed = rawPayload.Trim();
        // Strip OSC 7503 framing if caller passed the raw escape sequence "\x1b]7503;...\x07".
        if (trimmed.StartsWith("\u001b]7503;", StringComparison.Ordinal))
        {
            trimmed = trimmed["\u001b]7503;".Length..];
            if (trimmed.EndsWith('\u0007'))
                trimmed = trimmed[..^1];
            else if (trimmed.EndsWith("\u001b\\", StringComparison.Ordinal))
                trimmed = trimmed[..^2];
            trimmed = trimmed.Trim();
        }

        string jsonCandidate = trimmed;
        if (!trimmed.StartsWith('{'))
        {
            try
            {
                var decodedBytes = Convert.FromBase64String(trimmed);
                jsonCandidate = Encoding.UTF8.GetString(decodedBytes).Trim();
            }
            catch
            {
                return null;
            }
        }

        if (!jsonCandidate.StartsWith('{'))
            return null;

        try
        {
            return JsonSerializer.Deserialize<ChatableOscPayload>(jsonCandidate, JsonOptions);
        }
        catch
        {
            return null;
        }
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true
    };
}
