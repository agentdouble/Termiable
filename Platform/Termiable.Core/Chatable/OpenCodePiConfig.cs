using System.Text;
using System.Text.Json;

namespace Termiable.Core.Chatable;

/// <summary>Settings and model lists of OpenCode and Pi, as each one writes them.</summary>
public static class OpenCodePiConfig
{
    /// <summary>From the home folder; the first one that exists is the one OpenCode reads.</summary>
    internal static readonly string[] OpenCodeFiles = [".config/opencode/opencode.jsonc", ".config/opencode/opencode.json"];
    internal const string PiSettingsFile = ".pi/agent/settings.json";
    internal const string PiModelsFile = ".pi/agent/models.json";

    public static ChatableAgentConfigSnapshot OpenCodeSnapshot(string? config, string? modelsOutput)
    {
        var (model, effort, configured) = ParseOpenCodeConfig(config);
        return Snapshot(ChatableAgentKind.OpenCode, model, effort, ParseOpenCodeModels(modelsOutput), configured);
    }

    public static ChatableAgentConfigSnapshot PiSnapshot(string? settings, string? customModels, string? modelsOutput)
    {
        var (model, effort) = ParsePiSettings(settings);
        return Snapshot(ChatableAgentKind.Pi, model, effort, ParsePiModels(modelsOutput), ParsePiCustomModels(customModels));
    }

    /// <summary>The list the agent prints decides alone what can be chosen; its settings stand in until it is known.</summary>
    private static ChatableAgentConfigSnapshot Snapshot(
        ChatableAgentKind agent, string? model, string? effort,
        IReadOnlyList<ChatableModelOption> listed, IReadOnlyList<ChatableModelOption> configured)
    {
        var models = listed.Count > 0 ? listed : configured;
        if (listed.Count == 0 && model is not null && !models.Any(option => option.Id.Equals(model, StringComparison.OrdinalIgnoreCase)))
            models = [new(model, model), .. models];
        return new ChatableAgentConfigSnapshot(agent, model, effort, models, ChatableAgentConfig.DefaultEfforts(agent))
        {
            HasModelCatalog = listed.Count > 0
        };
    }

    public static (string? Model, string? Effort, IReadOnlyList<ChatableModelOption> Models) ParseOpenCodeConfig(string? text)
    {
        using var document = Parse(text);
        if (document is null) return (null, null, []);
        var json = document.RootElement;
        var model = json.Text("model");
        var effort = json.Text("variant");
        if (model?.Split('#', 2) is [var name, var variant])
        {
            model = Clean(name);
            effort ??= Clean(variant);
        }

        var models = new ModelList();
        foreach (var key in new[] { "providers", "provider" })
        {
            foreach (var (provider, settings) in Members(json.Object(key)))
            {
                foreach (var (id, entry) in Members(settings.Object("models")))
                {
                    var label = entry.ValueKind == JsonValueKind.Object ? entry.Text("name") : null;
                    models.Add(provider, id, label is null ? null : $"{label} ({provider})");
                }
            }
        }
        return (model, effort, models.Items);
    }

    /// <summary><c>opencode models</c>: one <c>provider/model</c> per line.</summary>
    public static IReadOnlyList<ChatableModelOption> ParseOpenCodeModels(string? output)
    {
        var models = new ModelList();
        foreach (var line in Lines(output))
        {
            if (line.Contains('/') && !line.Contains(' ') && !line.Contains("://", StringComparison.Ordinal))
                models.Add("", line);
        }
        return models.Items;
    }

    public static (string? Model, string? Effort) ParsePiSettings(string? text)
    {
        using var document = Parse(text);
        if (document is null) return (null, null);
        var json = document.RootElement;
        var model = json.Text("defaultModel");
        if (model is not null && !model.Contains('/') && json.Text("defaultProvider") is { } provider)
            model = $"{provider}/{model}";
        return (model, json.Text("defaultThinkingLevel"));
    }

    public static IReadOnlyList<ChatableModelOption> ParsePiCustomModels(string? text)
    {
        using var document = Parse(text);
        var models = new ModelList();
        if (document is null) return models.Items;
        foreach (var (provider, settings) in Members(document.RootElement.Object("providers")))
        {
            if (settings.ValueKind != JsonValueKind.Object || !settings.TryGetProperty("models", out var entries) ||
                entries.ValueKind != JsonValueKind.Array)
                continue;
            foreach (var entry in entries.EnumerateArray())
            {
                if (entry.ValueKind == JsonValueKind.Object && entry.Text("id") is { } id)
                    models.Add(provider, id, efforts: entry.Bool("reasoning") == false ? [] : null);
            }
        }
        return models.Items;
    }

    /// <summary><c>pi --list-models</c>: a table of <c>provider model context max-out thinking images</c>.</summary>
    public static IReadOnlyList<ChatableModelOption> ParsePiModels(string? output)
    {
        var models = new ModelList();
        foreach (var line in Lines(output))
        {
            var columns = line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            if (columns.Length < 2 || columns[0].ToLowerInvariant() is "provider" or "no" or "warning:" || columns[0][0] is '/' or '-')
                continue;
            models.Add(columns[0], columns[1],
                efforts: columns.Length >= 5 && columns[4].Equals("no", StringComparison.OrdinalIgnoreCase) ? [] : null);
        }
        return models.Items;
    }

    private sealed class ModelList
    {
        private readonly HashSet<string> seen = new(StringComparer.OrdinalIgnoreCase);
        public List<ChatableModelOption> Items { get; } = [];

        public void Add(string provider, string model, string? label = null, IReadOnlyList<string>? efforts = null)
        {
            var id = model.Contains('/') ? model : $"{provider}/{model}";
            if (seen.Add(id)) Items.Add(new ChatableModelOption(id, label ?? id, efforts));
        }
    }

    private static IEnumerable<(string Name, JsonElement Value)> Members(JsonElement? owner) => owner is null
        ? []
        : owner.Value.EnumerateObject().Select(static member => (member.Name, member.Value)).OrderBy(static member => member.Name, StringComparer.Ordinal);

    private static IEnumerable<string> Lines(string? output) =>
        AgentJson.WithoutEscapeCodes(output ?? "").Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

    private static string? Clean(string text) => string.IsNullOrWhiteSpace(text) ? null : text.Trim();

    /// <summary>OpenCode accepts comments and trailing commas in its settings.</summary>
    private static JsonDocument? Parse(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        try
        {
            var document = JsonDocument.Parse(Encoding.UTF8.GetBytes(text.TrimStart('\uFEFF')),
                new JsonDocumentOptions { AllowTrailingCommas = true, CommentHandling = JsonCommentHandling.Skip });
            if (document.RootElement.ValueKind == JsonValueKind.Object) return document;
            document.Dispose();
        }
        catch (JsonException)
        {
        }
        return null;
    }
}
