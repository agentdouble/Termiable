using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Termiable.Core.Cto;

/// <summary>The five sections of a project's strategy note, in the order they are written.</summary>
public enum CtoStrategySection { Roadmap, Decisions, Progress, Debt, Blockers }

public static class CtoStrategySections
{
    public static IReadOnlyList<CtoStrategySection> All { get; } = Enum.GetValues<CtoStrategySection>();

    public static string ToWireName(this CtoStrategySection section) => section.ToString().ToLowerInvariant();

    public static CtoStrategySection? Parse(string? name) =>
        All.Where(section => section.ToWireName() == name).Select(static section => (CtoStrategySection?)section).FirstOrDefault();

    public static string ToTitle(this CtoStrategySection section) => section switch
    {
        CtoStrategySection.Roadmap => "Roadmap",
        CtoStrategySection.Decisions => "Décisions architecturales",
        CtoStrategySection.Progress => "Avancement",
        CtoStrategySection.Debt => "Dette technique",
        _ => "Blocages"
    };

    /// <summary>Entries that only make sense with the day they were written.</summary>
    internal static bool IsDated(this CtoStrategySection section) =>
        section is CtoStrategySection.Decisions or CtoStrategySection.Progress;

    internal static bool Matches(this CtoStrategySection section, string heading) => Fold(section.ToTitle()) == Fold(heading);

    /// <summary>Lower case without accents.</summary>
    internal static string Fold(string text)
    {
        var folded = new StringBuilder(text.Length);
        foreach (var character in text.Trim().Normalize(NormalizationForm.FormD))
            if (CharUnicodeInfo.GetUnicodeCategory(character) != UnicodeCategory.NonSpacingMark)
                folded.Append(character);
        return folded.ToString().Normalize(NormalizationForm.FormC).ToLowerInvariant();
    }
}

/// <summary>
/// Markdown of a strategy note. Only the edited section and the <c>updated</c> date change: everything else,
/// including sections the user added in Obsidian, is kept as written.
/// Mirrors <c>Sources/ChatableModule/CTOStrategyNote.swift</c>: both apps write the same files.
/// </summary>
internal sealed partial class CtoStrategyNote
{
    private readonly List<string> lines;
    private readonly bool usesCrlf;

    internal CtoStrategyNote(string text)
    {
        usesCrlf = text.Contains("\r\n", StringComparison.Ordinal);
        lines = [.. text.Replace("\r\n", "\n").Split('\n')];
    }

    /// <summary>An empty note. Sections appear with their first entry, so the vault never holds empty headings.</summary>
    internal static CtoStrategyNote Create(string project, string? generalNote, string day)
    {
        var name = project.Replace("\\", "\\\\").Replace("\"", "\\\"");
        string[] header =
        [
            "---",
            $"title: \"Stratégie CTO — {name}\"",
            $"aliases: [\"Stratégie CTO {name}\"]",
            $"created: {day}",
            $"updated: {day}",
            "tags: [projet, strategie, cto]",
            "---",
            "",
            $"# Stratégie CTO — {project}",
            ""
        ];
        var text = string.Join('\n', header);
        if (generalNote is not null)
            text += $"\nFiche générale : [[{generalNote}|{project}]]\n";
        return new CtoStrategyNote(text);
    }

    internal string Text => string.Join(usesCrlf ? "\r\n" : "\n", lines);

    /// <summary>Content of a section. A merge between two machines may have left it twice: both parts are returned.</summary>
    internal string Body(CtoStrategySection section) => string.Join('\n',
        Ranges(section).Select(range => Trimmed(lines.GetRange(range.Start, range.End - range.Start)))
            .Where(static body => body.Length > 0));

    internal string? Updated =>
        FrontmatterLine("updated") is { } index ? lines[index]["updated:".Length..].Trim(' ', '\t', '"', '\'') : null;

    internal static string Revision(string body) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(body)).AsSpan(0, 6));

    internal void Append(string entry, CtoStrategySection section)
    {
        var added = entry.Split('\n');
        if (Ranges(section) is not [var range, ..])
        {
            Insert(added, section);
            return;
        }
        var end = range.End;
        while (end > range.Start && IsBlank(lines[end - 1])) end--;
        // Bullets follow one another; anything else starts its own block.
        var continuesList = end > range.Start && added[0].StartsWith("- ", StringComparison.Ordinal) && IsListLine(lines[end - 1]);
        string[] block = continuesList ? added : ["", .. added];
        lines.InsertRange(end, block);
        end += block.Length;
        if (end == lines.Count || !IsBlank(lines[end])) lines.Insert(end, "");
    }

    /// <summary>Replaces the whole section. An empty body removes it.</summary>
    internal void Replace(CtoStrategySection section, string body)
    {
        var found = Ranges(section);
        foreach (var extra in found.Skip(1).Reverse())
            lines.RemoveRange(extra.Start - 1, extra.End - extra.Start + 1);
        if (found.Count == 0)
        {
            if (body.Length > 0) Insert(body.Split('\n'), section);
            return;
        }
        var range = found[0];
        if (body.Length == 0)
        {
            lines.RemoveRange(range.Start - 1, range.End - range.Start + 1);
            if (lines.Count == 0 || lines[^1].Length > 0) lines.Add("");
            return;
        }
        lines.RemoveRange(range.Start, range.End - range.Start);
        lines.InsertRange(range.Start, ["", .. body.Split('\n'), ""]);
    }

    internal void SetUpdated(string day)
    {
        if (FrontmatterLine("updated") is { } index)
            lines[index] = $"updated: {day}";
        else if (FrontmatterEnd is { } end)
            lines.Insert(end, $"updated: {day}");
    }

    private void Insert(IEnumerable<string> body, CtoStrategySection section)
    {
        string[] block = [$"## {section.ToTitle()}", "", .. body, ""];
        var following = CtoStrategySections.All.Where(other => other > section)
            .SelectMany(other => Ranges(other).Take(1)).Select(static range => range.Start - 1).ToArray();
        if (following.Length > 0)
        {
            var next = following.Min();
            lines.InsertRange(next, next > 0 && !IsBlank(lines[next - 1]) ? ["", .. block] : block);
            return;
        }
        while (lines.Count > 0 && IsBlank(lines[^1])) lines.RemoveAt(lines.Count - 1);
        if (lines.Count > 0) lines.Add("");
        lines.AddRange(block);
    }

    /// <summary>Lines under each heading of this section, heading excluded.</summary>
    private List<(int Start, int End)> Ranges(CtoStrategySection section)
    {
        var headings = Headings();
        var ranges = new List<(int, int)>();
        for (var index = 0; index < headings.Count; index++)
        {
            var (line, level, title) = headings[index];
            if (level == 2 && section.Matches(title))
                ranges.Add((line + 1, index + 1 < headings.Count ? headings[index + 1].Line : lines.Count));
        }
        return ranges;
    }

    /// <summary>Level 1 and 2 headings, ignoring the frontmatter and code blocks.</summary>
    private List<(int Line, int Level, string Title)> Headings()
    {
        var result = new List<(int, int, string)>();
        var fence = new CtoStrategyFence();
        for (var index = FrontmatterEnd + 1 ?? 0; index < lines.Count; index++)
            if (!fence.Consume(lines[index]) && Heading(lines[index]) is { Level: <= 2 } heading)
                result.Add((index, heading.Level, heading.Title));
        return result;
    }

    private int? FrontmatterEnd
    {
        get
        {
            if (lines.Count == 0 || lines[0].Trim() != "---") return null;
            var end = lines.FindIndex(1, static line => line.Trim() == "---");
            return end < 0 ? null : end;
        }
    }

    private int? FrontmatterLine(string key)
    {
        if (FrontmatterEnd is not { } end) return null;
        var index = lines.FindIndex(1, end - 1, line => line.StartsWith(key + ":", StringComparison.Ordinal));
        return index < 0 ? null : index;
    }

    internal static (int Level, string Title)? Heading(string line)
    {
        var match = HeadingRegex().Match(line);
        return match.Success ? (match.Groups[1].Length, match.Groups[2].Value.Trim(' ', '\t', '#')) : null;
    }

    internal static bool IsBlank(string line) => string.IsNullOrWhiteSpace(line);

    private static bool IsListLine(string line) =>
        line.StartsWith("- ", StringComparison.Ordinal) || line.StartsWith("* ", StringComparison.Ordinal) ||
        line.StartsWith("+ ", StringComparison.Ordinal) || line.StartsWith(' ') || line.StartsWith('\t');

    private static string Trimmed(List<string> body)
    {
        var start = body.FindIndex(static line => !IsBlank(line));
        if (start < 0) return "";
        var end = body.FindLastIndex(static line => !IsBlank(line));
        return string.Join('\n', body.GetRange(start, end - start + 1));
    }

    [GeneratedRegex(@"^ {0,3}(#{1,6})(?:[ \t](.*))?$")]
    private static partial Regex HeadingRegex();
}

/// <summary>Follows ``` and ~~~ blocks line by line, including those indented under a bullet.</summary>
internal sealed class CtoStrategyFence
{
    private (char Mark, int Length)? open;

    internal bool IsOpen => open is not null;

    /// <summary>True when the line belongs to a code block, its delimiters included.</summary>
    internal bool Consume(string line)
    {
        var content = line.Trim();
        var mark = content.Length > 0 ? content[0] : '\0';
        var length = mark is '`' or '~' ? content.Length - content.TrimStart(mark).Length : 0;
        if (open is { } current)
        {
            if (mark == current.Mark && length >= current.Length && content.Length == length) open = null;
            return true;
        }
        if (length < 3 || mark == '`' && content[length..].Contains('`')) return false;
        open = (mark, length);
        return true;
    }
}

/// <summary>Turns what CTO writes into Markdown that cannot break the note apart.</summary>
internal static partial class CtoStrategyEntry
{
    internal static string Clean(string content)
    {
        var fence = new CtoStrategyFence();
        // A level 1 or 2 heading would start another section.
        var lines = content.Replace("\r\n", "\n").Trim().Split('\n').Select(line =>
            !fence.Consume(line) && CtoStrategyNote.Heading(line) is { Level: <= 2 } heading ? $"### {heading.Title}" : line).ToArray();
        if (fence.IsOpen)
            throw new InvalidOperationException("Le contenu ouvre un bloc de code sans le fermer. Rien n’a été écrit.");
        return string.Join('\n', lines);
    }

    /// <summary>One bullet per entry, dated in the sections that tell a story.</summary>
    internal static string Format(string text, CtoStrategySection section, string day)
    {
        string Dated(string entry) =>
            section.IsDated() && !DateRegex().IsMatch(entry) ? $"- {day} — {entry}" : $"- {entry}";
        static bool IsBullet(string line) => line.Length > 1 && (line[0] is '-' or '*' or '+') && line[1] == ' ';

        var lines = text.Split('\n');
        if (IsBullet(lines[0]))
        {
            var fence = new CtoStrategyFence();
            return string.Join('\n', lines.Select(line => !fence.Consume(line) && IsBullet(line) ? Dated(line[2..]) : line));
        }
        if (BlockRegex().IsMatch(lines[0]))
            return text;
        return string.Join('\n', lines.Select((line, index) =>
            index == 0 ? Dated(line) : CtoStrategyNote.IsBlank(line) ? line : "  " + line));
    }

    [GeneratedRegex(@"^\**[0-9]{4}-[0-9]{2}-[0-9]{2}")]
    private static partial Regex DateRegex();

    [GeneratedRegex(@"^(?:[#|>]|```|~~~|[0-9]+[.)] )")]
    private static partial Regex BlockRegex();
}
