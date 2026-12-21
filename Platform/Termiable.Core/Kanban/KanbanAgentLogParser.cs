using System.Globalization;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Termiable.Core.Kanban;

public static partial class KanbanAgentLogParser
{
    private static readonly JsonSerializerOptions PrettyJsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    [GeneratedRegex(@"\x1B\[[0-9;?]*[ -/]*[@-~]", RegexOptions.CultureInvariant)]
    private static partial Regex AnsiEscapeRegex();

    /// <summary>
    /// Formats a raw agent/check NDJSON or plain-text log stream into clean, readable French Markdown.
    /// </summary>
    public static string FormatReadable(string rawLog, bool isLiveHint = false) =>
        Parse(rawLog, isLiveHint).Markdown;

    /// <summary>
    /// Parses raw NDJSON streams from AGY (<c>step_update</c>), Claude (<c>stream-json</c>),
    /// Codex (<c>item.completed</c> / <c>turn.completed</c>), or plain text logs into structured
    /// French Markdown alongside raw <c>Brut</c> text.
    /// </summary>
    public static KanbanParsedLog Parse(string rawLog, bool isLiveHint = false)
    {
        rawLog ??= "";
        var rawLines = rawLog.Replace("\r\n", "\n", StringComparison.Ordinal)
                             .Replace('\r', '\n')
                             .Split('\n');

        var parsedDocs = new List<JsonDocument>();
        var nonJsonLines = new List<string>();

        try
        {
            foreach (var line in rawLines)
            {
                var trimmed = line.Trim();
                if (trimmed.Length == 0)
                    continue;

                if (trimmed.StartsWith('{') && TryParseObject(trimmed, out var doc))
                {
                    parsedDocs.Add(doc);
                }
                else
                {
                    nonJsonLines.Add(StripAnsi(line));
                }
            }

            if (parsedDocs.Any(static d => d.RootElement.TryGetProperty("event", out var ev) && ev.ValueKind == JsonValueKind.String))
                return ParseAgyStream(parsedDocs, nonJsonLines, rawLog, isLiveHint);

            if (parsedDocs.Any(static d =>
                    d.RootElement.TryGetProperty("type", out var t) &&
                    t.ValueKind == JsonValueKind.String &&
                    t.GetString() is "assistant" or "user" or "system" or "result"))
            {
                return ParseClaudeStream(parsedDocs, rawLog, isLiveHint);
            }

            if (parsedDocs.Any(static d =>
                    d.RootElement.TryGetProperty("type", out var t) &&
                    t.ValueKind == JsonValueKind.String &&
                    t.GetString() is { } typeStr &&
                    (typeStr.StartsWith("item.", StringComparison.Ordinal) ||
                     typeStr.StartsWith("turn.", StringComparison.Ordinal) ||
                     typeStr is "thread.started" or "error")))
            {
                return ParseCodexStream(parsedDocs, rawLog, isLiveHint);
            }

            var cleaned = StripAnsi(rawLog).Trim();
            var md = cleaned.Length == 0
                ? (isLiveHint ? "_Démarrage de l’agent…_" : "_Journal vide._")
                : $"```\n{cleaned}\n```";

            return new KanbanParsedLog(
                Model: null,
                StatusBadge: isLiveHint ? "En cours" : null,
                IsFinished: !isLiveHint,
                Markdown: md,
                RawText: cleaned);
        }
        finally
        {
            foreach (var doc in parsedDocs)
                doc.Dispose();
        }
    }

    // MARK: - AGY NDJSON Stream

    private sealed class AgyStep
    {
        public int Index { get; init; }
        public string Type { get; set; } = "";
        public string State { get; set; } = "";
        public string? ToolName { get; set; }
        public JsonElement? Parameters { get; set; }
        public string? Output { get; set; }
        public string? Text { get; set; }
        public string? Thought { get; set; }
        public double? Duration { get; set; }
        public int? OutputTokens { get; set; }
    }

    private static KanbanParsedLog ParseAgyStream(
        List<JsonDocument> docs,
        List<string> extraLines,
        string raw,
        bool isLiveHint)
    {
        string? model = null;
        var cwdPrefix = "";
        var stepOrder = new List<int>();
        var stepsByIndex = new Dictionary<int, AgyStep>();
        string? resultStatus = null;
        string? resultResponse = null;
        string? resultError = null;

        foreach (var doc in docs)
        {
            var obj = doc.RootElement;
            var evt = GetString(obj, "event");
            if (evt is null)
                continue;

            switch (evt)
            {
                case "init":
                {
                    if (obj.TryGetProperty("init", out var info) && info.ValueKind == JsonValueKind.Object)
                    {
                        model = GetString(info, "model") ?? model;
                        if (GetString(info, "cwd") is { Length: > 0 } cwd)
                            cwdPrefix = cwd.EndsWith('/') || cwd.EndsWith('\\') ? cwd : cwd + "/";
                    }
                    break;
                }

                case "step_update":
                {
                    if (!obj.TryGetProperty("step_update", out var su) || su.ValueKind != JsonValueKind.Object)
                        break;
                    if (!su.TryGetProperty("step_index", out var idxEl) || !idxEl.TryGetInt32(out var idx))
                        break;

                    var stType = GetString(su, "step_type") ?? "";
                    if (stType is "user_input" or "finish")
                        break;

                    var stState = GetString(su, "state") ?? "";
                    var toolName = GetString(su, "tool_name");
                    JsonElement? parameters = null;
                    string? output = null;
                    if (su.TryGetProperty("tool_info", out var toolInfo) && toolInfo.ValueKind == JsonValueKind.Object)
                    {
                        if (toolInfo.TryGetProperty("parameters", out var pEl) && pEl.ValueKind == JsonValueKind.Object)
                            parameters = pEl;
                        output = GetString(toolInfo, "output");
                    }

                    double? duration = su.TryGetProperty("duration_seconds", out var durEl) &&
                                       durEl.ValueKind == JsonValueKind.Number &&
                                       durEl.TryGetDouble(out var d)
                        ? d
                        : null;

                    int? outTok = null;
                    if (su.TryGetProperty("usage", out var usage) &&
                        usage.ValueKind == JsonValueKind.Object &&
                        usage.TryGetProperty("output_tokens", out var tokEl) &&
                        tokEl.TryGetInt32(out var tVal))
                    {
                        outTok = tVal;
                    }

                    var text = GetString(su, "text") ?? GetString(su, "response");
                    var thought = GetString(su, "thought") ?? GetString(su, "thinking");

                    if (stepsByIndex.TryGetValue(idx, out var existing))
                    {
                        if (stType.Length > 0) existing.Type = stType;
                        if (stState.Length > 0) existing.State = stState;
                        if (toolName is not null) existing.ToolName = toolName;
                        if (parameters is not null) existing.Parameters = parameters;
                        if (output is not null) existing.Output = output;
                        if (!string.IsNullOrEmpty(text)) existing.Text = text;
                        if (!string.IsNullOrEmpty(thought)) existing.Thought = thought;
                        if (duration is not null) existing.Duration = duration;
                        if (outTok is not null) existing.OutputTokens = outTok;
                    }
                    else
                    {
                        stepOrder.Add(idx);
                        stepsByIndex[idx] = new AgyStep
                        {
                            Index = idx,
                            Type = stType,
                            State = stState,
                            ToolName = toolName,
                            Parameters = parameters,
                            Output = output,
                            Text = text,
                            Thought = thought,
                            Duration = duration,
                            OutputTokens = outTok
                        };
                    }
                    break;
                }

                case "result":
                {
                    if (obj.TryGetProperty("result", out var res) && res.ValueKind == JsonValueKind.Object)
                    {
                        resultStatus = GetString(res, "status");
                        resultResponse = GetString(res, "response");
                        resultError = GetString(res, "error");
                    }
                    break;
                }
            }
        }

        var md = new List<string>();
        if (extraLines.Count > 0)
        {
            var excerpt = string.Join('\n', extraLines.Take(6));
            md.Add($"```\n{excerpt}\n```");
        }

        foreach (var idx in stepOrder)
        {
            if (!stepsByIndex.TryGetValue(idx, out var step))
                continue;

            var active = string.Equals(step.State, "ACTIVE", StringComparison.OrdinalIgnoreCase);
            var dur = FormatDuration(step.Duration);

            if (step.Type == "tool")
            {
                var tool = step.ToolName ?? "tool";
                var formatted = FormatToolStep(tool, step.Parameters, cwdPrefix);
                var tail = active ? " · **En cours…**" : (dur.Length == 0 ? "" : $" · {dur}");
                md.Add($"- {formatted}{tail}");

                if (!string.IsNullOrEmpty(step.Output) && ShouldShowToolOutput(tool, step.Output))
                {
                    var snippet = CompactCommandOutput(step.Output, maxLines: 10);
                    if (snippet.Length > 0)
                        md.Add($"```\n{snippet}\n```");
                }
            }
            else if (step.Type is "thought" or "thinking")
            {
                var thoughtText = (step.Thought ?? step.Text ?? "").Trim();
                if (thoughtText.Length > 0)
                    md.Add($"> _{Truncate(thoughtText.Replace("\n", " ", StringComparison.Ordinal), 280)}_");
            }
            else if (step.Type == "agent_response")
            {
                if (!string.IsNullOrWhiteSpace(step.Thought))
                {
                    var compactThought = Truncate(step.Thought.Trim().Replace("\n", " ", StringComparison.Ordinal), 260);
                    md.Add($"- _Réflexion : {compactThought}_");
                }

                var trimmedText = step.Text?.Trim() ?? "";
                if (trimmedText.Length > 0)
                {
                    md.Add("> " + trimmedText.Replace("\n", "\n> ", StringComparison.Ordinal));
                }
                else if (!active && string.IsNullOrWhiteSpace(step.Thought))
                {
                    var parts = new List<string> { "Réflexion" };
                    if (dur.Length > 0) parts.Add(dur);
                    if (step.OutputTokens is > 0) parts.Add($"{step.OutputTokens} tok");
                    md.Add($"- _{string.Join(" · ", parts)}_");
                }
            }
        }

        var isFinished = resultStatus is not null;
        if (!string.IsNullOrEmpty(resultError))
        {
            md.Add("");
            md.Add("### Erreur");
            md.Add($"```\n{resultError}\n```");
        }
        if (!string.IsNullOrWhiteSpace(resultResponse))
        {
            md.Add("");
            md.Add("### Résultat");
            md.Add(FormatStructuredResponse(resultResponse));
        }

        if (md.Count == 0)
        {
            md.Add(isLiveHint
                ? "_Agent démarré, en attente de la première action…_"
                : "_Aucune étape enregistrée._");
        }

        string? badge;
        if (resultStatus is not null)
            badge = string.Equals(resultStatus, "SUCCESS", StringComparison.OrdinalIgnoreCase) ? "Terminé" : "Erreur";
        else if (isLiveHint)
            badge = "En cours";
        else
            badge = null;

        return new KanbanParsedLog(
            Model: model,
            StatusBadge: badge,
            IsFinished: isFinished,
            Markdown: string.Join('\n', md),
            RawText: StripAnsi(raw));
    }

    // MARK: - Claude stream-json

    private static KanbanParsedLog ParseClaudeStream(List<JsonDocument> docs, string raw, bool isLiveHint)
    {
        string? model = null;
        var md = new List<string>();
        var finished = false;
        var isError = false;

        foreach (var doc in docs)
        {
            var obj = doc.RootElement;
            var type = GetString(obj, "type") ?? "";

            if (type == "system")
            {
                model = GetString(obj, "model") ?? model;
            }
            else if (type == "assistant" &&
                     obj.TryGetProperty("message", out var message) &&
                     message.ValueKind == JsonValueKind.Object)
            {
                model ??= GetString(message, "model");
                if (message.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
                {
                    foreach (var block in content.EnumerateArray())
                    {
                        if (block.ValueKind != JsonValueKind.Object)
                            continue;
                        var bType = GetString(block, "type") ?? "";
                        if (bType == "text")
                        {
                            var cleaned = (GetString(block, "text") ?? "").Trim();
                            if (cleaned.Length > 0)
                                md.Add(cleaned);
                        }
                        else if (bType == "thinking")
                        {
                            var thought = (GetString(block, "thinking") ?? "").Trim();
                            if (thought.Length > 0)
                                md.Add($"> _{Truncate(thought.Replace("\n", " ", StringComparison.Ordinal), 280)}_");
                        }
                        else if (bType == "tool_use")
                        {
                            var name = GetString(block, "name") ?? "tool";
                            JsonElement? input = block.TryGetProperty("input", out var inp) && inp.ValueKind == JsonValueKind.Object
                                ? inp
                                : null;
                            md.Add($"- {FormatToolStep(name, input, cwdPrefix: "")}");
                        }
                    }
                }
            }
            else if (type == "user" &&
                     obj.TryGetProperty("message", out var userMsg) &&
                     userMsg.ValueKind == JsonValueKind.Object &&
                     userMsg.TryGetProperty("content", out var userContent) &&
                     userContent.ValueKind == JsonValueKind.Array)
            {
                foreach (var block in userContent.EnumerateArray())
                {
                    if (block.ValueKind != JsonValueKind.Object)
                        continue;
                    if (GetString(block, "type") == "tool_result" &&
                        block.TryGetProperty("is_error", out var errFlag) &&
                        errFlag.ValueKind == JsonValueKind.True)
                    {
                        var errContent = GetString(block, "content") ?? "";
                        var snippet = CompactCommandOutput(errContent, maxLines: 8);
                        if (snippet.Length > 0)
                            md.Add($"```\n{snippet}\n```");
                    }
                }
            }
            else if (type == "result")
            {
                finished = true;
                isError = obj.TryGetProperty("is_error", out var errEl) && errEl.ValueKind == JsonValueKind.True;
                var res = (GetString(obj, "result") ?? "").Trim();
                if (res.Length > 0)
                {
                    md.Add("");
                    md.Add("### Résultat");
                    md.Add(FormatStructuredResponse(res));
                }
            }
        }

        if (md.Count == 0)
            md.Add(isLiveHint ? "_Agent Claude en cours…_" : "_Aucune sortie._");

        var badge = finished ? (isError ? "Erreur" : "Terminé") : (isLiveHint ? "En cours" : null);
        return new KanbanParsedLog(
            Model: model,
            StatusBadge: badge,
            IsFinished: finished,
            Markdown: string.Join('\n', md),
            RawText: StripAnsi(raw));
    }

    // MARK: - Codex JSONL

    private static KanbanParsedLog ParseCodexStream(List<JsonDocument> docs, string raw, bool isLiveHint)
    {
        var md = new List<string>();
        var finished = false;
        var isError = false;

        foreach (var doc in docs)
        {
            var obj = doc.RootElement;
            var type = GetString(obj, "type") ?? "";

            if (type == "turn.completed")
            {
                finished = true;
            }
            else if (type == "turn.failed")
            {
                finished = true;
                isError = true;
            }
            else if (type is "item.completed" or "item.started" &&
                     obj.TryGetProperty("item", out var item) &&
                     item.ValueKind == JsonValueKind.Object)
            {
                var iType = GetString(item, "type") ?? "";
                var live = type == "item.started";

                if (iType == "command_execution")
                {
                    var cmd = (GetString(item, "command") ?? "").Trim();
                    var suffix = live ? " · **En cours…**" : "";
                    var truncatedCmd = Truncate(cmd, 120);
                    if (!live || md.Count == 0 || !md[^1].Contains(truncatedCmd, StringComparison.Ordinal))
                        md.Add($"- **Commande** `{truncatedCmd}`{suffix}");

                    if (!live && GetString(item, "aggregated_output") is { Length: > 0 } outText)
                    {
                        var snippet = CompactCommandOutput(outText, maxLines: 10);
                        if (snippet.Length > 0)
                            md.Add($"```\n{snippet}\n```");
                    }
                }
                else if (iType == "agent_message" && !live)
                {
                    var text = (GetString(item, "text") ?? "").Trim();
                    if (text.Length > 0)
                        md.Add(FormatStructuredResponse(text));
                }
                else if (iType == "reasoning" && !live)
                {
                    var text = (GetString(item, "text") ?? "").Trim();
                    if (text.Length > 0)
                        md.Add($"> {Truncate(text.Replace("\n", " ", StringComparison.Ordinal), 300)}");
                }
                else if (iType == "file_change" && !live)
                {
                    if (item.TryGetProperty("changes", out var changes) && changes.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var change in changes.EnumerateArray())
                        {
                            if (change.ValueKind != JsonValueKind.Object)
                                continue;
                            var path = GetString(change, "path") ?? "";
                            var kind = GetString(change, "kind") ?? "edit";
                            md.Add($"- **{kind}** `{path}`");
                        }
                    }
                    else if (GetString(item, "path") is { Length: > 0 } singlePath)
                    {
                        var kind = GetString(item, "kind") ?? "edit";
                        md.Add($"- **{kind}** `{singlePath}`");
                    }
                }
                else if (iType is "mcp_tool_call" or "tool_call")
                {
                    var tool = GetString(item, "tool") ?? GetString(item, "name") ?? "tool";
                    JsonElement? args = item.TryGetProperty("arguments", out var argEl) && argEl.ValueKind == JsonValueKind.Object
                        ? argEl
                        : null;
                    var suffix = live ? " · **En cours…**" : "";
                    md.Add($"- {FormatToolStep(tool, args, cwdPrefix: "")}{suffix}");
                }
            }
            else if (type == "error" && GetString(obj, "message") is { Length: > 0 } errMsg)
            {
                isError = true;
                md.Add($"### Erreur\n```\n{errMsg}\n```");
            }
        }

        if (md.Count == 0)
            md.Add(isLiveHint ? "_Agent Codex en cours…_" : "_Aucune sortie._");

        var badge = finished ? (isError ? "Erreur" : "Terminé") : (isLiveHint ? "En cours" : null);
        return new KanbanParsedLog(
            Model: null,
            StatusBadge: badge,
            IsFinished: finished,
            Markdown: string.Join('\n', md),
            RawText: StripAnsi(raw));
    }

    // MARK: - Step & Response Formatting Helpers

    private static string FormatToolStep(string tool, JsonElement? parameters, string cwdPrefix)
    {
        var lower = tool.ToLowerInvariant();

        string ShortenPath(string raw)
        {
            if (cwdPrefix.Length > 0 && raw.StartsWith(cwdPrefix, StringComparison.Ordinal))
                return raw[cwdPrefix.Length..];
            return raw;
        }

        string ParamStr(params string[] keys)
        {
            if (parameters is not { ValueKind: JsonValueKind.Object } p)
                return "";
            foreach (var k in keys)
            {
                if (p.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String && el.GetString() is { } s)
                    return s;
            }
            return "";
        }

        int? ParamInt(string key)
        {
            if (parameters is { ValueKind: JsonValueKind.Object } p &&
                p.TryGetProperty(key, out var el) &&
                el.ValueKind == JsonValueKind.Number &&
                el.TryGetInt32(out var val))
            {
                return val;
            }
            return null;
        }

        if (lower is "read_file" or "read")
        {
            var path = ShortenPath(ParamStr("Path", "file_path", "path"));
            var start = ParamInt("StartLine") ?? ParamInt("offset");
            var end = ParamInt("EndLine");
            var range = start.HasValue && end.HasValue ? $" (L{start.Value}–L{end.Value})" : "";
            return $"**Lecture** `{path}`{range}";
        }

        if (lower is "edit_file" or "edit" or "multiedit")
        {
            var path = ShortenPath(ParamStr("Path", "file_path", "path"));
            return $"**Édition** `{path}`";
        }

        if (lower is "write_file" or "write")
        {
            var path = ShortenPath(ParamStr("Path", "file_path", "path"));
            return $"**Écriture** `{path}`";
        }

        if (lower is "run_command" or "bash")
        {
            var rawCmd = ParamStr("CommandLine", "command", "cmd");
            var compact = string.Join(' ', rawCmd.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
            return $"**Commande** `{Truncate(compact, 120)}`";
        }

        if (lower is "grep" or "glob" or "search")
        {
            var pattern = ParamStr("pattern", "query", "Query");
            return $"**Recherche** `{Truncate(pattern, 100)}`";
        }

        if (parameters is { ValueKind: JsonValueKind.Object } obj)
        {
            foreach (var prop in obj.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.String && prop.Value.GetString() is { Length: > 0 } firstStr)
                    return $"**{tool}** `{Truncate(firstStr, 90)}`";
            }
        }
        return $"**{tool}**";
    }

    private static bool ShouldShowToolOutput(string tool, string output)
    {
        var lower = tool.ToLowerInvariant();
        if (lower is "run_command" or "bash")
            return true;
        if (lower != "read_file" &&
            (output.Contains("Error", StringComparison.Ordinal) ||
             output.Contains("Traceback", StringComparison.Ordinal) ||
             output.Contains("FAIL", StringComparison.Ordinal) ||
             output.Contains("exited with code", StringComparison.Ordinal)))
        {
            return true;
        }
        return false;
    }

    private static string CompactCommandOutput(string output, int maxLines)
    {
        var cleaned = StripAnsi(output);
        var bodyLines = cleaned
            .Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace('\r', '\n')
            .Split('\n')
            .Where(static line =>
            {
                var t = line.Trim();
                return !t.StartsWith("Created At:", StringComparison.Ordinal) &&
                       !t.StartsWith("Completed At:", StringComparison.Ordinal) &&
                       !string.Equals(t, "Command output:", StringComparison.Ordinal);
            })
            .ToList();

        while (bodyLines.Count > 0 && string.IsNullOrWhiteSpace(bodyLines[0]))
            bodyLines.RemoveAt(0);
        while (bodyLines.Count > 0 && string.IsNullOrWhiteSpace(bodyLines[^1]))
            bodyLines.RemoveAt(bodyLines.Count - 1);

        if (bodyLines.Count == 0)
            return "";

        if (bodyLines.Count > maxLines)
        {
            var hidden = bodyLines.Count - maxLines;
            var kept = new List<string>(maxLines + 1) { $"… ({hidden} lignes masquées)" };
            kept.AddRange(bodyLines.Skip(hidden));
            return string.Join('\n', kept);
        }

        return string.Join('\n', bodyLines);
    }

    private static string FormatStructuredResponse(string raw)
    {
        var trimmed = raw.Trim();
        if (!trimmed.StartsWith('{') || !TryParseObject(trimmed, out var doc))
            return trimmed;

        using (doc)
        {
            var obj = doc.RootElement;
            var lines = new List<string>();

            if (GetString(obj, "action") is { Length: > 0 } action)
            {
                var cat = GetString(obj, "category");
                var catSuffix = !string.IsNullOrEmpty(cat) ? $" ({cat})" : "";
                lines.Add($"- **Action** : `{action}`{catSuffix}");
            }
            if (GetString(obj, "verdict") is { Length: > 0 } verdict)
                lines.Add($"- **Verdict** : `{verdict}`");
            if (GetString(obj, "summary") is { Length: > 0 } summary)
                lines.Add($"- **Résumé** : {summary}");
            if (GetString(obj, "question") is { Length: > 0 } question)
                lines.Add($"- **Question** : {question}");
            if (GetString(obj, "human_message") is { Length: > 0 } human)
                lines.Add($"- **Message** : {human}");
            if (GetString(obj, "resume_feedback") is { Length: > 0 } feedback)
                lines.Add($"- **Consigne reprise** : {feedback}");

            if (obj.TryGetProperty("tasks", out var tasks) &&
                tasks.ValueKind == JsonValueKind.Array &&
                tasks.GetArrayLength() > 0)
            {
                var ids = tasks.EnumerateArray()
                    .Where(static t => t.ValueKind == JsonValueKind.Object)
                    .Select(static t => $"`{GetString(t, "id") ?? "?"}`")
                    .ToArray();
                if (ids.Length > 0)
                    lines.Add($"- **Tâches planifiées** : {string.Join(", ", ids)}");
            }

            if (obj.TryGetProperty("criteria", out var criteria) &&
                criteria.ValueKind == JsonValueKind.Array &&
                criteria.GetArrayLength() > 0)
            {
                foreach (var c in criteria.EnumerateArray().Take(6))
                {
                    if (c.ValueKind == JsonValueKind.String && c.GetString() is { Length: > 0 } cs)
                        lines.Add($"  - {cs}");
                }
            }

            if (lines.Count > 0)
                return string.Join('\n', lines);

            var pretty = JsonSerializer.Serialize(obj, PrettyJsonOptions);
            return $"```json\n{Truncate(pretty, 2400)}\n```";
        }
    }

    private static string FormatDuration(double? seconds)
    {
        if (seconds is null || !double.IsFinite(seconds.Value) || seconds.Value < 0.05)
            return "";
        if (seconds.Value < 60.0)
            return string.Create(CultureInfo.InvariantCulture, $"{seconds.Value:F1}s");
        var totalSec = (int)seconds.Value;
        var mins = totalSec / 60;
        var secs = totalSec % 60;
        return string.Create(CultureInfo.InvariantCulture, $"{mins}m{secs:D2}s");
    }

    private static string Truncate(string value, int limit) =>
        value.Length <= limit ? value : value[..Math.Max(1, limit - 1)] + "…";

    public static string StripAnsi(string text) =>
        string.IsNullOrEmpty(text) ? "" : AnsiEscapeRegex().Replace(text, "");

    private static bool TryParseObject(string json, out JsonDocument doc)
    {
        doc = null!;
        try
        {
            var parsed = JsonDocument.Parse(json);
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

    private static string? GetString(JsonElement obj, string key) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString()
            : null;
}
