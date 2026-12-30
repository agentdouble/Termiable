using System.Text.Json;
using System.Text.RegularExpressions;

namespace Termiable.Core.Chatable;

/// <summary>What one line of OpenCode or Pi says. Both agents report the same kinds of things.</summary>
public abstract record ChatableAgentEvent
{
    public sealed record Session(string Id) : ChatableAgentEvent;
    public sealed record Model(string Id) : ChatableAgentEvent;
    public sealed record Text(string Delta) : ChatableAgentEvent;
    /// <param name="Label">What the agent is doing; <c>null</c> once it is done.</param>
    /// <param name="Log">What to keep of it in the list of actions.</param>
    public sealed record Activity(string? Label, string? Log = null, bool IsTool = false) : ChatableAgentEvent;
    public sealed record ToolOutput(string Preview) : ChatableAgentEvent;
    public sealed record Questions(IReadOnlyList<ChatableQuestionPrompt> Prompts) : ChatableAgentEvent;
    public sealed record Usage(ChatableUsageSummary Summary) : ChatableAgentEvent;
    /// <summary>A whole message, already sent as <see cref="Text"/> when the agent streams.</summary>
    public sealed record WholeMessage(string Content) : ChatableAgentEvent;
    public sealed record Retry(string Label) : ChatableAgentEvent;
    /// <param name="IsFinal"><c>false</c> when it only settles a turn that nothing else decided.</param>
    public sealed record Completed(bool IsFinal) : ChatableAgentEvent;
    public sealed record Error(string Message) : ChatableAgentEvent;
}

/// <summary>Reads <c>opencode run --format json</c>. Mirrors <c>ChatableOpenCodePiParsers.swift</c>.</summary>
public static class OpenCodeStreamParser
{
    public static IReadOnlyList<ChatableAgentEvent> Parse(ReadOnlySpan<byte> line)
    {
        using var document = AgentJson.TryParse(line);
        if (document is null || document.RootElement.Text("type") is not { } type) return [];
        var json = document.RootElement;
        var part = json.Object("part");
        List<ChatableAgentEvent> events = [];
        if ((json.Text("sessionID") ?? json.Text("session_id") ?? part.Text("sessionID") ?? part.Text("session_id")) is { } session)
            events.Add(new ChatableAgentEvent.Session(session));

        switch (type.ToLowerInvariant())
        {
            case "step_start" or "step-start":
                AddModel(events, json, part);
                break;
            case "text":
                AddModel(events, json, part);
                if ((part.Raw("text") ?? part.Raw("delta") ?? json.Raw("text")) is { Length: > 0 } text)
                    events.Add(new ChatableAgentEvent.Text(text));
                break;
            case "reasoning" or "thinking":
                events.Add(new ChatableAgentEvent.Activity("Réflexion…"));
                break;
            case "tool_use" or "tool":
                AddTool(events, json, part);
                break;
            case "step_finish" or "step-finish":
                AddModel(events, json, part);
                if (ParseUsage(json, part) is { } usage)
                    events.Add(new ChatableAgentEvent.Usage(usage));
                if ((part.Text("reason") ?? json.Text("reason"))?.ToLowerInvariant() == "stop")
                    events.Add(new ChatableAgentEvent.Completed(IsFinal: true));
                break;
            case "error":
                var error = json.Object("error") ?? part.Object("error");
                events.Add(new ChatableAgentEvent.Error(
                    error.Object("data").Text("message") ?? error.Text("message") ?? json.Text("error") ?? part.Text("error")
                    ?? json.Text("message") ?? error.Text("name") ?? "OpenCode a retourné une erreur."));
                break;
        }
        return events;
    }

    private static void AddTool(List<ChatableAgentEvent> events, JsonElement json, JsonElement? part)
    {
        var name = part.Text("tool") ?? part.Text("name") ?? json.Text("tool") ?? "outil";
        var state = part.Object("state");
        var input = state.Object("input") ?? part.Object("input");
        if (AgentTools.Questions(name, input) is { Count: > 0 } prompts)
        {
            events.Add(new ChatableAgentEvent.Questions(prompts));
            return;
        }

        var label = AgentTools.Describe(name, input, state.Text("title"));
        var status = state.Text("status")?.ToLowerInvariant();
        if (status is not ("completed" or "error"))
        {
            events.Add(new ChatableAgentEvent.Activity(label + "…", IsTool: true));
            return;
        }
        events.Add(new ChatableAgentEvent.Activity(null, label, IsTool: true));
        var output = status == "error" ? state.Text("error") ?? state.Raw("output") : state.Raw("output");
        if (ChatableNdjsonParser.FormatLiveOutputPreview(output) is { } preview)
            events.Add(new ChatableAgentEvent.ToolOutput(preview));
    }

    private static void AddModel(List<ChatableAgentEvent> events, JsonElement json, JsonElement? part)
    {
        var model = part.Text("model") ?? json.Text("model");
        if (model is null && (part.Text("modelID") ?? json.Text("modelID")) is { } id)
            model = !id.Contains('/') && (part.Text("providerID") ?? json.Text("providerID")) is { } provider ? $"{provider}/{id}" : id;
        if (model is not null)
            events.Add(new ChatableAgentEvent.Model(model));
    }

    private static ChatableUsageSummary? ParseUsage(JsonElement json, JsonElement? part)
    {
        var tokens = part.Object("tokens") ?? json.Object("tokens");
        var cache = tokens.Object("cache");
        return AgentJson.Usage(
            input: tokens.Int("input") ?? 0,
            output: (tokens.Int("output") ?? 0) + (tokens.Int("reasoning") ?? 0),
            cached: (cache.Int("read") ?? 0) + (cache.Int("write") ?? 0),
            cost: part.Double("cost") ?? json.Double("cost"));
    }
}

/// <summary>Reads <c>pi --mode json</c>. Mirrors <c>ChatableOpenCodePiParsers.swift</c>.</summary>
public static class PiStreamParser
{
    public static IReadOnlyList<ChatableAgentEvent> Parse(ReadOnlySpan<byte> line)
    {
        using var document = AgentJson.TryParse(line);
        if (document is null || document.RootElement.Text("type") is not { } type) return [];
        var json = document.RootElement;
        switch (type.ToLowerInvariant())
        {
            case "session":
                return json.Text("id") is { } id ? [new ChatableAgentEvent.Session(id)] : [];
            case "message_start":
                return AssistantMessage(json) is { } started && Model(started) is { } model ? [new ChatableAgentEvent.Model(model)] : [];
            case "message_update":
                return Update(json);
            case "tool_execution_start":
                var name = json.Text("toolName") ?? "outil";
                var arguments = json.Object("args");
                if (AgentTools.Questions(name, arguments) is { Count: > 0 } prompts)
                    return [new ChatableAgentEvent.Questions(prompts)];
                var label = AgentTools.Describe(name, arguments);
                return [new ChatableAgentEvent.Activity(label + "…", label, IsTool: true)];
            case "tool_execution_update":
                return ToolResult(json, "partialResult") is { } partial ? [new ChatableAgentEvent.ToolOutput(partial)] : [];
            case "tool_execution_end":
                return ToolResult(json, "result") is { } result
                    ? [new ChatableAgentEvent.Activity(null, IsTool: true), new ChatableAgentEvent.ToolOutput(result)]
                    : [new ChatableAgentEvent.Activity(null, IsTool: true)];
            case "message_end":
                return AssistantMessage(json) is { } ended ? MessageEnd(ended) : [];
            case "auto_retry_start":
                return [new ChatableAgentEvent.Retry($"Nouvelle tentative ({json.Int("attempt") ?? 1}/{json.Int("maxAttempts") ?? 3})…")];
            case "auto_retry_end":
                return json.Bool("success") == false
                    ? [new ChatableAgentEvent.Error(json.Text("finalError") ?? "Échec après plusieurs tentatives.")]
                    : [new ChatableAgentEvent.Activity(null)];
            case "compaction_start":
                return [new ChatableAgentEvent.Activity("Compaction du contexte…")];
            case "compaction_end":
                return [new ChatableAgentEvent.Activity(null)];
            case "agent_settled":
                return json.Bool("aborted") == true
                    ? [new ChatableAgentEvent.Error("Exécution interrompue.")]
                    : [new ChatableAgentEvent.Completed(IsFinal: false)];
            case "agent_end":
                return json.Bool("willRetry") == true ? [] : [new ChatableAgentEvent.Completed(IsFinal: false)];
            default:
                return [];
        }
    }

    private static List<ChatableAgentEvent> Update(JsonElement json)
    {
        List<ChatableAgentEvent> events = [];
        if (ParseUsage(json.Object("usage")) is { } usage)
            events.Add(new ChatableAgentEvent.Usage(usage));
        var update = json.Object("assistantMessageEvent");
        switch (update.Text("type")?.ToLowerInvariant())
        {
            case "text_delta" when update.Raw("delta") is { Length: > 0 } delta:
                events.Add(new ChatableAgentEvent.Text(delta));
                break;
            case "thinking_start" or "thinking_delta":
                events.Add(new ChatableAgentEvent.Activity("Réflexion…"));
                break;
            case "thinking_end":
                events.Add(new ChatableAgentEvent.Activity(null));
                break;
            case "toolcall_start":
                events.Add(new ChatableAgentEvent.Activity(AgentTools.Describe(update.Text("toolName") ?? "outil", null) + "…", IsTool: true));
                break;
            case "error":
                var error = update.Object("error");
                events.Add(new ChatableAgentEvent.Error(
                    error.Text("errorMessage") ?? error.Text("message") ?? update.Text("error") ?? "Pi a retourné une erreur."));
                break;
        }
        return events;
    }

    private static List<ChatableAgentEvent> MessageEnd(JsonElement message)
    {
        List<ChatableAgentEvent> events = [];
        if (Model(message) is { } model)
            events.Add(new ChatableAgentEvent.Model(model));
        if (ParseUsage(message.Object("usage")) is { } usage)
            events.Add(new ChatableAgentEvent.Usage(usage));
        if (message.Text("errorMessage") is { } error)
            events.Add(new ChatableAgentEvent.Error(error));
        else if (message.Text("stopReason")?.ToLowerInvariant() == "error")
            events.Add(new ChatableAgentEvent.Error("Pi a terminé sur une erreur."));
        else if (Content(message, "", "content") is { Length: > 0 } text)
            events.Add(new ChatableAgentEvent.WholeMessage(text));
        return events;
    }

    private static JsonElement? AssistantMessage(JsonElement json) =>
        json.Object("message") is { } message && message.Text("role") == "assistant" ? message : null;

    private static string? Model(JsonElement message) => message.Text("model") is not { } model
        ? null
        : !model.Contains('/') && message.Text("provider") is { } provider ? $"{provider}/{model}" : model;

    private static string? ToolResult(JsonElement json, string property) => ChatableNdjsonParser.FormatLiveOutputPreview(
        json.Raw(property) ?? (json.Object(property) is { } result ? Content(result, "\n", "content") : null));

    /// <summary>A string, or the texts of a list of blocks.</summary>
    private static string? Content(JsonElement owner, string separator, string property)
    {
        if (owner.Raw(property) is { } direct) return direct;
        if (!owner.TryGetProperty(property, out var blocks) || blocks.ValueKind != JsonValueKind.Array) return null;
        return string.Join(separator, blocks.EnumerateArray()
            .Where(static block => block.ValueKind == JsonValueKind.Object && block.Text("type") is null or "text")
            .Select(static block => block.Raw("text"))
            .OfType<string>());
    }

    private static ChatableUsageSummary? ParseUsage(JsonElement? usage) => AgentJson.Usage(
        input: usage.Int("input") ?? usage.Int("input_tokens") ?? 0,
        output: (usage.Int("output") ?? usage.Int("output_tokens") ?? 0) + (usage.Int("reasoning") ?? 0),
        cached: (usage.Int("cacheRead") ?? usage.Int("cache_read") ?? 0) + (usage.Int("cacheWrite") ?? usage.Int("cache_write") ?? 0),
        cost: usage.Object("cost").Double("total") ?? usage.Double("cost_usd"));
}

internal static class AgentTools
{
    public static IReadOnlyList<ChatableQuestionPrompt> Questions(string name, JsonElement? input) =>
        input is { } arguments && name.ToLowerInvariant() is "question" or "ask_question" or "askuserquestion"
            ? ChatableQuestionDetector.ParseStructuredQuestions(input!.Value)
            : [];

    public static string Describe(string name, JsonElement? input, string? title = null)
    {
        var file = FileName(input.Text("filePath") ?? input.Text("file_path") ?? input.Text("path") ?? input.Text("target"));
        switch (name.ToLowerInvariant())
        {
            case "read" or "view":
                return $"Lecture {file ?? "d’un fichier"}";
            case "write":
                return $"Écriture {file ?? "d’un fichier"}";
            case "edit" or "multiedit" or "patch" or "apply_patch":
                return $"Modification {file ?? "d’un fichier"}";
            case "grep":
                return (input.Text("pattern") ?? input.Text("query")) is { } searched
                    ? $"Recherche « {Truncate(searched, 28)} »"
                    : "Recherche dans le code";
            case "glob" or "list" or "ls" or "find":
                return input.Text("pattern") is { } pattern
                    ? $"Exploration {Truncate(pattern, 28)}"
                    : $"Exploration {file ?? "des fichiers"}";
            case "bash" or "shell" or "terminal" or "powershell":
                return input.Text("command") is { } command
                    ? $"Commande : {Truncate(command.Split('\r', '\n')[0], 42)}"
                    : title ?? "Exécution d’une commande";
            case "webfetch" or "websearch" or "fetch":
                return "Recherche en ligne";
            case "task" or "subagent" or "agent":
                return "Sous-agent";
            case "codemode":
                return "Exécution codemode";
            case "tool_search":
                return "Recherche d’outils";
            default:
                return title is null ? $"Action : {name}" : Truncate(title, 48);
        }
    }

    private static string? FileName(string? path)
    {
        var name = path?.TrimEnd('/', '\\').Split('/', '\\')[^1];
        return string.IsNullOrEmpty(name) ? null : $"de {name}";
    }

    private static string Truncate(string text, int limit)
    {
        var trimmed = text.Trim();
        return trimmed.Length <= limit ? trimmed : trimmed[..limit] + "…";
    }
}

internal static partial class AgentJson
{
    public static JsonDocument? TryParse(ReadOnlySpan<byte> line)
    {
        if (line.TrimStart(" \t"u8) is not [(byte)'{', ..]) return null;
        try { return JsonDocument.Parse(line.ToArray()); }
        catch (JsonException) { return null; }
    }

    public static ChatableUsageSummary? Usage(int input, int output, int cached, double? cost)
    {
        var summary = new ChatableUsageSummary(input, output, cached, cost > 0 ? cost : null);
        return summary.HasData ? summary : null;
    }

    public static string WithoutEscapeCodes(string text) => EscapeCodes().Replace(text, "");

    public static JsonElement? Object(this JsonElement? owner, string name) => owner?.Object(name);
    public static JsonElement? Object(this JsonElement owner, string name) =>
        Property(owner, name) is { ValueKind: JsonValueKind.Object } value ? value : null;

    /// <summary>The string as written, blanks included.</summary>
    public static string? Raw(this JsonElement? owner, string name) => owner?.Raw(name);
    public static string? Raw(this JsonElement owner, string name) =>
        Property(owner, name) is { ValueKind: JsonValueKind.String } value ? value.GetString() : null;

    public static string? Text(this JsonElement? owner, string name) => owner?.Text(name);
    public static string? Text(this JsonElement owner, string name) =>
        owner.Raw(name)?.Trim() is { Length: > 0 } text ? text : null;

    public static bool? Bool(this JsonElement owner, string name) => Property(owner, name)?.ValueKind switch
    {
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        _ => null
    };

    public static double? Double(this JsonElement? owner, string name) => owner?.Double(name);
    public static double? Double(this JsonElement owner, string name) =>
        Property(owner, name) is { ValueKind: JsonValueKind.Number } value && value.TryGetDouble(out var number) ? number : null;

    public static int? Int(this JsonElement? owner, string name) =>
        owner.Double(name) is { } number ? (int)Math.Clamp(number, int.MinValue, int.MaxValue) : null;
    public static int? Int(this JsonElement owner, string name) => ((JsonElement?)owner).Int(name);

    private static JsonElement? Property(JsonElement owner, string name) =>
        owner.ValueKind == JsonValueKind.Object && owner.TryGetProperty(name, out var value) ? value : null;

    [GeneratedRegex(@"\x1B\[[0-9;?]*[ -/]*[@-~]")]
    private static partial Regex EscapeCodes();
}
