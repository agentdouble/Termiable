using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Termiable.Core.Kanban;

[JsonConverter(typeof(KanbanProjectColorJsonConverter))]
public enum KanbanProjectColor
{
    Cobalt = 0,
    Teal = 1,
    Emerald = 2,
    Violet = 3,
    Rose = 4,
    Amber = 5,
    Sky = 6,
    Coral = 7,
    Sage = 8,
    Indigo = 9
}

public readonly record struct KanbanCardPalette(
    uint CardBackground,
    uint PausedBackground,
    uint Border,
    uint AccentBar,
    uint LabelText);

public readonly record struct KanbanProjectColorTheme(
    KanbanProjectColor Color,
    string Name,
    string DisplayName,
    KanbanCardPalette Night,
    KanbanCardPalette Day)
{
    public KanbanCardPalette ForAppearance(bool isNight) => isNight ? Night : Day;
    public uint CardBackground(bool isNight) => isNight ? Night.CardBackground : Day.CardBackground;
    public uint PausedBackground(bool isNight) => isNight ? Night.PausedBackground : Day.PausedBackground;
    public uint Border(bool isNight) => isNight ? Night.Border : Day.Border;
    public uint AccentBar(bool isNight) => isNight ? Night.AccentBar : Day.AccentBar;
    public uint LabelText(bool isNight) => isNight ? Night.LabelText : Day.LabelText;
}

public static class KanbanProjectColorExtensions
{
    public static readonly IReadOnlyList<KanbanProjectColor> AllColors =
    [
        KanbanProjectColor.Cobalt,
        KanbanProjectColor.Teal,
        KanbanProjectColor.Emerald,
        KanbanProjectColor.Violet,
        KanbanProjectColor.Rose,
        KanbanProjectColor.Amber,
        KanbanProjectColor.Sky,
        KanbanProjectColor.Coral,
        KanbanProjectColor.Sage,
        KanbanProjectColor.Indigo
    ];

    public static readonly IReadOnlyList<KanbanProjectColorTheme> AllThemes =
    [
        new(
            KanbanProjectColor.Cobalt, "cobalt", "Bleu",
            Night: new(CardBackground: 0x152544u, PausedBackground: 0x121F38u, Border: 0x2B4B7Au, AccentBar: 0x6BA6FFu, LabelText: 0x99C2FFu),
            Day:   new(CardBackground: 0xDCE4EEu, PausedBackground: 0xE3E6E4u, Border: 0xAABED9u, AccentBar: 0x265CB0u, LabelText: 0x214E94u)),
        new(
            KanbanProjectColor.Teal, "teal", "Sarcelle",
            Night: new(CardBackground: 0x102A38u, PausedBackground: 0x0F2230u, Border: 0x235566u, AccentBar: 0x4FD1C5u, LabelText: 0x86E0D7u),
            Day:   new(CardBackground: 0xD7EAE2u, PausedBackground: 0xDFE9DEu, Border: 0x9BC7BDu, AccentBar: 0x15736Eu, LabelText: 0x13615Du)),
        new(
            KanbanProjectColor.Emerald, "emerald", "Émeraude",
            Night: new(CardBackground: 0x132B34u, PausedBackground: 0x10232Eu, Border: 0x28594Cu, AccentBar: 0x5ECF8Au, LabelText: 0x8BE0AAu),
            Day:   new(CardBackground: 0xDBE9D5u, PausedBackground: 0xE2E8D4u, Border: 0xA3C9A4u, AccentBar: 0x1F7844u, LabelText: 0x1C653Au)),
        new(
            KanbanProjectColor.Violet, "violet", "Violet",
            Night: new(CardBackground: 0x211E42u, PausedBackground: 0x191A38u, Border: 0x453B7Au, AccentBar: 0xB695FFu, LabelText: 0xCBB4FFu),
            Day:   new(CardBackground: 0xE5DEF0u, PausedBackground: 0xE8E2E6u, Border: 0xBCB0DCu, AccentBar: 0x623EB0u, LabelText: 0x523394u)),
        new(
            KanbanProjectColor.Rose, "rose", "Rose",
            Night: new(CardBackground: 0x2C1B37u, PausedBackground: 0x201931u, Border: 0x633556u, AccentBar: 0xF08AB0u, LabelText: 0xF6B0CBu),
            Day:   new(CardBackground: 0xF1DCE0u, PausedBackground: 0xEFE1DBu, Border: 0xD9AEBCu, AccentBar: 0xA83264u, LabelText: 0x8F2955u)),
        new(
            KanbanProjectColor.Amber, "amber", "Or",
            Night: new(CardBackground: 0x262632u, PausedBackground: 0x1C202Eu, Border: 0x595136u, AccentBar: 0xE6BE5Cu, LabelText: 0xF0D284u),
            Day:   new(CardBackground: 0xF2E6C4u, PausedBackground: 0xEEE6CBu, Border: 0xD6BF86u, AccentBar: 0x946812u, LabelText: 0x7C560Eu)),
        new(
            KanbanProjectColor.Sky, "sky", "Cyan",
            Night: new(CardBackground: 0x122840u, PausedBackground: 0x102136u, Border: 0x275478u, AccentBar: 0x5EC6F0u, LabelText: 0x91D9F7u),
            Day:   new(CardBackground: 0xD7E8EEu, PausedBackground: 0xDFE8E4u, Border: 0x9EC4D8u, AccentBar: 0x176B94u, LabelText: 0x145A7Du)),
        new(
            KanbanProjectColor.Coral, "coral", "Corail",
            Night: new(CardBackground: 0x2B1F33u, PausedBackground: 0x1F1C2Fu, Border: 0x643E40u, AccentBar: 0xEB8D73u, LabelText: 0xF4B29Fu),
            Day:   new(CardBackground: 0xF2DED2u, PausedBackground: 0xEFE2D3u, Border: 0xDBAFA0u, AccentBar: 0xAB442Bu, LabelText: 0x913822u)),
        new(
            KanbanProjectColor.Sage, "sage", "Sauge",
            Night: new(CardBackground: 0x1C2A30u, PausedBackground: 0x16222Cu, Border: 0x41593Cu, AccentBar: 0xA4C966u, LabelText: 0xC0DC8Eu),
            Day:   new(CardBackground: 0xE4EBD0u, PausedBackground: 0xE7EAD0u, Border: 0xB8C897u, AccentBar: 0x54701Du, LabelText: 0x455D17u)),
        new(
            KanbanProjectColor.Indigo, "indigo", "Indigo",
            Night: new(CardBackground: 0x1A2145u, PausedBackground: 0x151D3Au, Border: 0x37427Du, AccentBar: 0x8B9CFFu, LabelText: 0xB1BDFFu),
            Day:   new(CardBackground: 0xDFE2F2u, PausedBackground: 0xE5E5E7u, Border: 0xB1B8DCu, AccentBar: 0x3B4EB0u, LabelText: 0x314296u))
    ];

    public static KanbanProjectColorTheme Theme(this KanbanProjectColor color) =>
        AllThemes[(int)color];

    public static KanbanCardPalette Palette(this KanbanProjectColor color, bool isNight) =>
        color.Theme().ForAppearance(isNight);

    public static string WireName(this KanbanProjectColor color) => color.Theme().Name;

    public static string DisplayName(this KanbanProjectColor color) => color.Theme().DisplayName;

    public static uint CardBackground(this KanbanProjectColor color, bool isNight) => color.Theme().CardBackground(isNight);

    public static uint PausedBackground(this KanbanProjectColor color, bool isNight) => color.Theme().PausedBackground(isNight);

    public static uint Border(this KanbanProjectColor color, bool isNight) => color.Theme().Border(isNight);

    public static uint AccentBar(this KanbanProjectColor color, bool isNight) => color.Theme().AccentBar(isNight);

    public static uint LabelText(this KanbanProjectColor color, bool isNight) => color.Theme().LabelText(isNight);

    public static bool TryParse(string? raw, out KanbanProjectColor color)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            color = default;
            return false;
        }
        switch (raw.Trim().ToLowerInvariant())
        {
            case "cobalt": color = KanbanProjectColor.Cobalt; return true;
            case "teal": color = KanbanProjectColor.Teal; return true;
            case "emerald": color = KanbanProjectColor.Emerald; return true;
            case "violet": color = KanbanProjectColor.Violet; return true;
            case "rose": color = KanbanProjectColor.Rose; return true;
            case "amber": color = KanbanProjectColor.Amber; return true;
            case "sky": color = KanbanProjectColor.Sky; return true;
            case "coral": color = KanbanProjectColor.Coral; return true;
            case "sage": color = KanbanProjectColor.Sage; return true;
            case "indigo": color = KanbanProjectColor.Indigo; return true;
            default:
                color = default;
                return false;
        }
    }

    public static KanbanProjectColor Parse(string? raw) =>
        TryParse(raw, out var color) ? color : throw new FormatException($"Unknown Kanban project color: '{raw}'.");
}

public sealed class KanbanProjectColorJsonConverter : JsonConverter<KanbanProjectColor>
{
    public override KanbanProjectColor Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.String)
            throw new JsonException($"Expected string for KanbanProjectColor, got {reader.TokenType}.");
        var raw = reader.GetString();
        if (KanbanProjectColorExtensions.TryParse(raw, out var color))
            return color;
        throw new JsonException($"Unknown Kanban project color: '{raw}'.");
    }

    public override void Write(Utf8JsonWriter writer, KanbanProjectColor value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.WireName());
}

/// <summary>
/// Resolves deterministic, collision-free (up to the 10-color palette size) card palettes per project
/// while honoring explicit user overrides stored in <c>kanban.json</c>.
/// Keys follow <c>/abs/path</c>, <c>~/remote/path</c> (never expanded against local <c>$HOME</c>),
/// <c>name:&lt;lower&gt;</c>, or <c>id:&lt;UPPER-UUID&gt;</c>.
/// </summary>
public sealed class KanbanProjectPaletteResolver
{
    private readonly IReadOnlyList<KanbanProjectOption> projects;
    private readonly Dictionary<string, KanbanProjectColor> overrides;
    private readonly Dictionary<string, KanbanProjectColor> resolvedByKey;

    public KanbanProjectPaletteResolver(
        IEnumerable<KanbanProjectOption>? projects = null,
        IEnumerable<KanbanTicket>? tickets = null,
        IReadOnlyDictionary<string, string>? rawOverrides = null)
        : this(projects, tickets, ParseRawOverrides(rawOverrides))
    {
    }

    public KanbanProjectPaletteResolver(
        IEnumerable<KanbanProjectOption>? projects,
        IEnumerable<KanbanTicket>? tickets,
        IReadOnlyDictionary<string, KanbanProjectColor>? typedOverrides)
    {
        this.projects = projects?.ToList() ?? [];
        overrides = new Dictionary<string, KanbanProjectColor>(StringComparer.Ordinal);
        if (typedOverrides is not null)
        {
            foreach (var (rawKey, color) in typedOverrides)
            {
                if (NormalizeStorageKey(rawKey) is { } key)
                    overrides[key] = color;
            }
        }

        var allKeys = new HashSet<string>(StringComparer.Ordinal);
        foreach (var project in this.projects)
        {
            var pKey = ProjectKey(project);
            if (pKey.Length > 0)
                allKeys.Add(pKey);
        }
        if (tickets is not null)
        {
            foreach (var ticket in tickets)
            {
                if (CanonicalKey(ticket, this.projects) is { Length: > 0 } tKey)
                    allKeys.Add(tKey);
            }
        }
        foreach (var key in overrides.Keys)
            allKeys.Add(key);

        var sortedKeys = allKeys.OrderBy(static k => k, StringComparer.Ordinal).ToArray();
        var assigned = new Dictionary<string, KanbanProjectColor>(sortedKeys.Length, StringComparer.Ordinal);
        var usedColors = new HashSet<KanbanProjectColor>();

        // 1. Apply explicit overrides first so automatic assignments avoid colliding with them.
        foreach (var key in sortedKeys)
        {
            if (LookupOverride(key, this.projects, overrides) is { } custom)
            {
                assigned[key] = custom;
                usedColors.Add(custom);
            }
        }

        // 2. Deterministically assign remaining keys via FNV-1a 64-bit + linear probing.
        var palette = KanbanProjectColorExtensions.AllColors;
        foreach (var key in sortedKeys)
        {
            if (assigned.ContainsKey(key))
                continue;

            var preferredIndex = (int)(Fnv1a64(key) % (ulong)palette.Count);
            var chosen = palette[preferredIndex];
            if (usedColors.Count < palette.Count)
            {
                for (var offset = 0; offset < palette.Count; offset++)
                {
                    var candidate = palette[(preferredIndex + offset) % palette.Count];
                    if (!usedColors.Contains(candidate))
                    {
                        chosen = candidate;
                        break;
                    }
                }
            }
            assigned[key] = chosen;
            usedColors.Add(chosen);
        }

        resolvedByKey = assigned;
    }

    private static Dictionary<string, KanbanProjectColor> ParseRawOverrides(IReadOnlyDictionary<string, string>? raw)
    {
        var map = new Dictionary<string, KanbanProjectColor>(StringComparer.Ordinal);
        if (raw is null)
            return map;
        foreach (var (rawKey, rawVal) in raw)
        {
            if (NormalizeStorageKey(rawKey) is { } key &&
                KanbanProjectColorExtensions.TryParse(rawVal, out var color))
            {
                map[key] = color;
            }
        }
        return map;
    }

    public static string ProjectKey(KanbanProjectOption project) =>
        ProjectKeyForPath(project.Path);

    public static string ProjectKeyForPath(string path) =>
        KanbanTicket.StandardizeStoredPath(path);

    public static string? NormalizeStorageKey(string? raw)
    {
        var cleaned = KanbanTicket.CleanedOptional(raw);
        if (cleaned is null)
            return null;

        if (cleaned.StartsWith("name:", StringComparison.OrdinalIgnoreCase))
        {
            var suffix = cleaned[5..].Trim().ToLowerInvariant();
            return suffix.Length == 0 ? null : $"name:{suffix}";
        }

        if (cleaned.StartsWith("id:", StringComparison.OrdinalIgnoreCase))
        {
            var suffix = cleaned[3..].Trim();
            if (suffix.Length == 0)
                return null;
            return Guid.TryParse(suffix, out var guid)
                ? $"id:{guid.ToString("D").ToUpperInvariant()}"
                : $"id:{suffix.ToUpperInvariant()}";
        }

        if (LooksLikePath(cleaned))
        {
            var standardized = KanbanTicket.StandardizeStoredPath(cleaned);
            return standardized.Length == 0 ? null : standardized;
        }

        return $"name:{cleaned.ToLowerInvariant()}";
    }

    private static bool LooksLikePath(string value) =>
        value.StartsWith('/') ||
        value.StartsWith('~') ||
        value.StartsWith(@"\\", StringComparison.Ordinal) ||
        (value.Length >= 3 && char.IsAsciiLetter(value[0]) && value[1] == ':' && value[2] is '\\' or '/');

    public static string? CanonicalKey(KanbanTicket ticket, IReadOnlyList<KanbanProjectOption> projects)
    {
        if (ticket.ProjectId is { } projectId)
        {
            var byId = projects.FirstOrDefault(p => p.Id == projectId);
            if (byId is not null)
                return ProjectKey(byId);
        }

        if (!string.IsNullOrWhiteSpace(ticket.ProjectPath))
        {
            var normalized = KanbanTicket.StandardizeStoredPath(ticket.ProjectPath);
            var byPath = projects.FirstOrDefault(p =>
                string.Equals(KanbanTicket.StandardizeStoredPath(p.Path), normalized, StringComparison.Ordinal));
            if (byPath is not null)
                return ProjectKey(byPath);
            if (normalized.Length > 0)
                return normalized;
        }

        if (ticket.DisplayProjectName is { Length: > 0 } name)
        {
            var byName = projects.FirstOrDefault(p =>
                string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase));
            if (byName is not null)
                return ProjectKey(byName);
            return $"name:{name.ToLowerInvariant()}";
        }

        if (ticket.ProjectId is { } fallbackId)
            return $"id:{fallbackId.ToString("D").ToUpperInvariant()}";

        return null;
    }

    public string? CanonicalKey(KanbanTicket ticket) =>
        CanonicalKey(ticket, projects);

    public KanbanProjectColor ColorForKey(string key)
    {
        var normalized = NormalizeStorageKey(key) ?? key;
        if (resolvedByKey.TryGetValue(normalized, out var resolved))
            return resolved;
        if (LookupOverride(normalized, projects, overrides) is { } custom)
            return custom;
        var palette = KanbanProjectColorExtensions.AllColors;
        return palette[(int)(Fnv1a64(normalized) % (ulong)palette.Count)];
    }

    public KanbanProjectColor ColorFor(KanbanProjectOption project) =>
        ColorForKey(ProjectKey(project));

    public KanbanProjectColor? ColorFor(KanbanTicket ticket) =>
        CanonicalKey(ticket) is { } key ? ColorForKey(key) : null;

    public KanbanCardPalette? PaletteFor(KanbanTicket ticket, bool isNight) =>
        ColorFor(ticket)?.Palette(isNight);

    public KanbanProjectColor? CustomColorForKey(string key) =>
        NormalizeStorageKey(key) is { } normalized
            ? LookupOverride(normalized, projects, overrides)
            : null;

    public KanbanProjectColor? CustomColorFor(KanbanProjectOption project) =>
        CustomColorForKey(ProjectKey(project));

    public KanbanProjectColor? CustomColorFor(KanbanTicket ticket) =>
        CanonicalKey(ticket) is { } key ? CustomColorForKey(key) : null;

    private static KanbanProjectColor? LookupOverride(
        string key,
        IReadOnlyList<KanbanProjectOption> projects,
        Dictionary<string, KanbanProjectColor> overrides)
    {
        if (overrides.TryGetValue(key, out var direct))
            return direct;

        var matched = projects.FirstOrDefault(p => string.Equals(ProjectKey(p), key, StringComparison.Ordinal));
        if (matched is not null)
        {
            if (overrides.TryGetValue($"name:{matched.Name.ToLowerInvariant()}", out var byName))
                return byName;
        }
        else if (LooksLikePath(key))
        {
            var last = KanbanTicket.LastPathComponent(key).ToLowerInvariant();
            if (last.Length > 0 && overrides.TryGetValue($"name:{last}", out var byLast))
                return byLast;
        }

        return null;
    }

    public static ulong Fnv1a64(string text)
    {
        var hash = 0xCBF29CE484222325UL;
        var utf8 = Encoding.UTF8.GetBytes(text);
        foreach (var b in utf8)
        {
            hash ^= b;
            hash *= 0x100000001B3UL;
        }
        return hash;
    }
}
