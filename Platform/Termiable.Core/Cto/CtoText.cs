using System.Text.RegularExpressions;

namespace Termiable.Core.Cto;

/// <summary>Short forms of what a worker wrote. None of them stops in the middle of a word.</summary>
public static partial class CtoText
{
    /// <summary>The start of a text, up to the last whole word that fits.</summary>
    public static string Shorten(string? text, int limit, string more = "…")
    {
        var clean = (text ?? "").Trim();
        if (clean.Length <= limit)
            return clean;
        var end = limit;
        while (end > 0 && !char.IsWhiteSpace(clean[end]))
            end--;
        if (end == 0)
        {
            // A single word longer than the limit: there is no better place.
            end = char.IsLowSurrogate(clean[limit]) ? limit - 1 : limit;
        }
        return clean[..end].TrimEnd().TrimEnd(',', ';', ':', '(', '«', '—', ' ') + more;
    }

    /// <summary>First line that says something, as plain text: headings are skipped, Markdown marks dropped.</summary>
    public static string? Headline(string? text, int limit = 320)
    {
        if (string.IsNullOrWhiteSpace(text))
            return null;
        var lines = text.Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
        var line = lines.FirstOrDefault(static candidate => !candidate.StartsWith('#')) ?? lines[0];
        line = LinkRegex().Replace(line, "$1").TrimStart('#', '*', '-', '>', '•', ' ').Replace("**", "").Replace("`", "");
        return Shorten(line, limit);
    }

    /// <summary>
    /// The conclusion inside a whole turn, when only its text is left: a worker announces each step in a
    /// sentence of its own, then concludes with an introduction followed by headings or lists.
    /// </summary>
    public static string ConclusionIn(string? journal)
    {
        var paragraphs = BlankLineRegex().Split((journal ?? "").Trim());
        var structured = Array.FindIndex(paragraphs, static paragraph => StructureRegex().IsMatch(paragraph));
        if (structured == 0)
            return string.Join("\n\n", paragraphs);
        var start = structured < 0 ? paragraphs.Length - 1 : structured - 1;
        // AGY puts its steps on consecutive lines.
        paragraphs[start] = paragraphs[start].Split('\n')[^1].Trim();
        return string.Join("\n\n", paragraphs[start..]);
    }

    [GeneratedRegex(@"!?\[([^\]]+)\]\([^)]*\)")]
    private static partial Regex LinkRegex();

    [GeneratedRegex(@"\r?\n[ \t]*\r?\n\s*")]
    private static partial Regex BlankLineRegex();

    [GeneratedRegex(@"^(#{1,6} |[-*+] |\d+[.)] |\*\*|\||> |```|---)")]
    private static partial Regex StructureRegex();
}
