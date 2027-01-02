using System.IO;
using System.Text;
using System.Text.Json;

namespace Termiable.Core.Chatable;

/// <summary>
/// What Claude Code can be asked for: its aliases, which follow the latest model of each family, then every exact model.
/// The CLI has no command listing them, but caches the account's catalog in <c>~/.claude/cache/model-catalog/</c>.
/// Mirrors <c>ClaudeModelCatalog.swift</c>.
/// </summary>
public static class ClaudeModelCatalog
{
    /// <summary>Value of the menu item that asks for an identifier the lists do not have; never a model.</summary>
    public const string CustomModelValue = "\u0001custom";
    public const string CustomModelTitle = "Autre modèle…";

    public static IReadOnlyList<ChatableModelOption> Aliases { get; } =
    [
        new("opus", "Opus"),
        new("sonnet", "Sonnet"),
        new("haiku", "Haiku"),
        new("fable", "Fable")
    ];

    private static readonly string[] All = ["low", "medium", "high", "xhigh", "max"];
    private static readonly string[] WithoutXHigh = ["low", "medium", "high", "max"];

    /// <summary>Stands in until Claude Code has cached a catalog on the machine.</summary>
    public static IReadOnlyList<ChatableModelOption> BuiltIn { get; } =
    [
        new("claude-opus-5-6", "Opus 5.6", All),
        new("claude-fable-5-2", "Fable 5.2", All),
        new("claude-sonnet-5-6", "Sonnet 5.6", All),
        new("claude-haiku-5-5", "Haiku 5.5", All),
        new("claude-opus-5-5", "Opus 5.5", All),
        new("claude-sonnet-5-5", "Sonnet 5.5", All),
        new("claude-opus-4-6", "Opus 4.6", WithoutXHigh),
        new("claude-sonnet-4-6", "Sonnet 4.6", WithoutXHigh),
        new("claude-haiku-4-5-20251001", "Haiku 4.5", [])
    ];

    /// <summary>The aliases, then the account's models; a configured one that neither names comes first.</summary>
    public static IReadOnlyList<ChatableModelOption> Models(string? configured, byte[]? catalog)
    {
        var exact = Parse(catalog);
        var models = new List<ChatableModelOption>(Aliases);
        models.AddRange(exact.Count > 0 ? exact : BuiltIn);
        if (!string.IsNullOrEmpty(configured) &&
            !models.Any(model => string.Equals(model.Id, configured, StringComparison.OrdinalIgnoreCase)))
        {
            models.Insert(0, new ChatableModelOption(configured, configured));
        }
        return models;
    }

    /// <summary>Models of a cached catalog, in the order of Claude's own picker.</summary>
    public static IReadOnlyList<ChatableModelOption> Parse(byte[]? jsonBytes)
    {
        if (jsonBytes is null || jsonBytes.Length == 0) return [];
        try
        {
            using var doc = JsonDocument.Parse(jsonBytes);
            if (Property(Property(Property(doc.RootElement, "catalog"), "config"), "models") is not { ValueKind: JsonValueKind.Array } entries)
                return [];

            var result = new List<ChatableModelOption>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var entry in entries.EnumerateArray())
            {
                if (Text(entry, "id") is not { } id || !seen.Add(id)) continue;
                // Retired models are greyed out in Claude's picker, yet the CLI still runs them.
                var retired = Text(entry, "section") == "deprecated";
                if (Property(entry, "disabled") is { ValueKind: JsonValueKind.True } && !retired) continue;
                string[]? efforts = null;
                if (Property(entry, "thinking") is { ValueKind: JsonValueKind.Object } thinking)
                {
                    efforts = Text(thinking, "type") == "effort" && Property(thinking, "effort_options") is { ValueKind: JsonValueKind.Array } options
                        ? [.. options.EnumerateArray().Select(static option => Text(option, "id")).OfType<string>()]
                        : [];
                }
                var name = Text(entry, "name") ?? id;
                result.Add(new ChatableModelOption(id, retired ? $"{name} (obsolète)" : name, efforts));
            }
            return result;
        }
        catch (JsonException)
        {
            return [];
        }
    }

    /// <summary>The most recently written Claude Code catalog: there is one per account used on the machine.</summary>
    internal static byte[]? Read(string home)
    {
        try
        {
            var newest = new DirectoryInfo(Path.Combine(home, ".claude", "cache", "model-catalog"))
                .GetFiles("*-cc.json")
                .MaxBy(static file => file.LastWriteTimeUtc);
            return newest is null ? null : File.ReadAllBytes(newest.FullName);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>The text when it can be an identifier: it goes to a command line, never as an option.</summary>
    public static string? Identifier(string? text)
    {
        var id = text?.Trim();
        return id is { Length: > 0 and <= 128 } && char.IsAsciiLetterOrDigit(id[0]) &&
               id.All(static c => char.IsAsciiLetterOrDigit(c) || "._:/[]@-".Contains(c))
            ? id
            : null;
    }

    private static JsonElement? Property(JsonElement? element, string name) =>
        element is { ValueKind: JsonValueKind.Object } value && value.TryGetProperty(name, out var property) ? property : null;

    private static string? Text(JsonElement element, string name) =>
        Property(element, name) is { ValueKind: JsonValueKind.String } value && value.GetString() is { Length: > 0 } text ? text : null;
}
