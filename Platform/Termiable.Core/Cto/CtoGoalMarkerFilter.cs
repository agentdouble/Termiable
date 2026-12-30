using System.Text;
using System.Text.RegularExpressions;

namespace Termiable.Core.Cto;

/// <summary>
/// Removes internal Goal control HTML comments (such as <c>&lt;!-- GOAL_COMPLETE --&gt;</c>
/// and <c>&lt;!-- GOAL_CANCELLED --&gt;</c>) outside fenced code blocks so they are never
/// displayed to the user, stored in transcripts, or sent over RPC/notifications.
/// Mirrors <c>KanbanMarkdownRenderer.strippingInternalGoalComments(from:)</c> on macOS.
/// </summary>
public static partial class CtoGoalMarkerFilter
{
    public static string StripInternalGoalComments(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
            return "";

        if (!raw.Contains("<!--", StringComparison.Ordinal) ||
            !raw.Contains("GOAL_", StringComparison.OrdinalIgnoreCase))
        {
            return raw;
        }

        var normalized = raw.Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace("\r", "\n", StringComparison.Ordinal);
        var lines = normalized.Split('\n');

        var segments = new List<(bool IsCode, string Text)>();
        var buffer = new List<string>();
        string? activeFence = null;

        void Flush(bool isCode)
        {
            if (buffer.Count == 0) return;
            segments.Add((isCode, string.Join('\n', buffer)));
            buffer.Clear();
        }

        foreach (var line in lines)
        {
            var trimmed = line.Trim();
            if (activeFence is not null)
            {
                buffer.Add(line);
                if (IsClosingFence(trimmed, activeFence))
                {
                    Flush(isCode: true);
                    activeFence = null;
                }
            }
            else if (TryParseFenceDelimiter(trimmed) is { } fence)
            {
                Flush(isCode: false);
                activeFence = fence;
                buffer.Add(line);
            }
            else
            {
                buffer.Add(line);
            }
        }
        Flush(isCode: activeFence is not null);

        var sb = new StringBuilder(normalized.Length);
        for (var i = 0; i < segments.Count; i++)
        {
            if (i > 0) sb.Append('\n');
            var (isCode, text) = segments[i];
            if (isCode || !text.Contains("<!--", StringComparison.Ordinal))
            {
                sb.Append(text);
                continue;
            }

            var stripped = InternalGoalCommentRegex().Replace(text, "");
            var cleanedLines = stripped
                .Split('\n')
                .Select(static l => l.TrimEnd(' ', '\t'));
            var rejoined = string.Join('\n', cleanedLines);
            sb.Append(MultiBlankLinesRegex().Replace(rejoined, "\n\n"));
        }

        return MultiBlankLinesRegex().Replace(sb.ToString(), "\n\n").Trim();
    }

    private static string? TryParseFenceDelimiter(string trimmedLine)
    {
        if (trimmedLine.Length < 3)
            return null;
        var ch = trimmedLine[0];
        if (ch is not ('`' or '~'))
            return null;

        var count = 0;
        while (count < trimmedLine.Length && trimmedLine[count] == ch)
            count++;
        if (count < 3)
            return null;
        if (ch == '`' && trimmedLine[count..].Contains('`', StringComparison.Ordinal))
            return null;
        return new string(ch, count);
    }

    private static bool IsClosingFence(string trimmedLine, string openingFence)
    {
        var ch = openingFence[0];
        if (trimmedLine.Length < openingFence.Length || trimmedLine[0] != ch)
            return false;
        var count = 0;
        while (count < trimmedLine.Length && trimmedLine[count] == ch)
            count++;
        return count >= openingFence.Length && trimmedLine[count..].Trim().Length == 0;
    }

    [GeneratedRegex(@"<!--\s*GOAL_(?:COMPLETE|CANCELLED)\b[\s\S]*?(?:-->|$)", RegexOptions.IgnoreCase)]
    private static partial Regex InternalGoalCommentRegex();

    [GeneratedRegex(@"\n{3,}")]
    private static partial Regex MultiBlankLinesRegex();
}
