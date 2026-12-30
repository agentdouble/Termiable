using System.Text;
using System.Text.RegularExpressions;
using Termiable.Core.Cto;

namespace Termiable.Core.Markdown;

public sealed record MarkdownDocument(IReadOnlyList<MarkdownBlock> Blocks);

public abstract record MarkdownBlock;

public sealed record HeadingBlock(int Level, IReadOnlyList<MarkdownInline> Inlines) : MarkdownBlock;

public sealed record ParagraphBlock(IReadOnlyList<MarkdownInline> Inlines) : MarkdownBlock;

public sealed record CodeBlock(string Language, string Code) : MarkdownBlock;

public sealed record QuoteBlock(IReadOnlyList<MarkdownBlock> Children) : MarkdownBlock;

public sealed record ListBlock(
    bool Ordered,
    int StartIndex,
    IReadOnlyList<MarkdownListItem> Items) : MarkdownBlock;

public sealed record MarkdownListItem(
    IReadOnlyList<MarkdownInline> Inlines,
    bool? IsChecked = null,
    IReadOnlyList<MarkdownBlock>? Children = null)
{
    public IReadOnlyList<MarkdownBlock> NestedBlocks => Children ?? [];

    public IReadOnlyList<MarkdownBlock> AllBlocks =>
        Inlines.Count == 0
            ? NestedBlocks
            : NestedBlocks.Count == 0
                ? [new ParagraphBlock(Inlines)]
                : [new ParagraphBlock(Inlines), .. NestedBlocks];
}

public enum MarkdownTableAlign
{
    Left,
    Center,
    Right
}

public sealed record TableBlock(
    IReadOnlyList<MarkdownTableAlign> Alignments,
    IReadOnlyList<IReadOnlyList<MarkdownInline>> Header,
    IReadOnlyList<IReadOnlyList<IReadOnlyList<MarkdownInline>>> Rows) : MarkdownBlock;

public sealed record ThematicBreakBlock() : MarkdownBlock;

public abstract record MarkdownInline;

public sealed record TextInline(string Text) : MarkdownInline;

public sealed record BoldInline(IReadOnlyList<MarkdownInline> Children) : MarkdownInline;

public sealed record ItalicInline(IReadOnlyList<MarkdownInline> Children) : MarkdownInline;

public sealed record StrikethroughInline(IReadOnlyList<MarkdownInline> Children) : MarkdownInline;

public sealed record CodeInline(string Code) : MarkdownInline;

public sealed record LinkInline(string Label, string Url) : MarkdownInline
{
    public IReadOnlyList<MarkdownInline> LabelInlines { get; init; } = [new TextInline(Label)];
}

public sealed record MarkdownDetectedChoice(
    string Label,
    string Value,
    bool IsRecommended = false);

/// <summary>
/// Strongly-typed GFM Markdown parser for Chatable and CTO assistant transcripts.
/// Preserves <c>snake_case_identifiers</c> without false italic splitting.
/// </summary>
public static partial class MarkdownParser
{
    private const string EscapablePunctuation = "\\`*_{}[]()#+-.!~|>";

    public static MarkdownDocument Parse(string? markdown)
    {
        if (string.IsNullOrWhiteSpace(markdown))
            return new MarkdownDocument([]);

        var cleaned = CtoGoalMarkerFilter.StripInternalGoalComments(markdown);
        if (string.IsNullOrWhiteSpace(cleaned))
            return new MarkdownDocument([]);

        var normalized = NormalizeNewlines(cleaned);
        var lines = normalized.Split('\n');
        var blocks = ParseBlocks(lines, 0, lines.Length);
        return new MarkdownDocument(blocks);
    }

    public static IReadOnlyList<MarkdownInline> ParseInlines(string text)
    {
        if (string.IsNullOrEmpty(text)) return [];

        var output = new List<MarkdownInline>();
        var plain = new StringBuilder();
        var len = text.Length;
        var i = 0;

        void FlushPlain()
        {
            if (plain.Length == 0) return;
            output.Add(new TextInline(plain.ToString()));
            plain.Clear();
        }

        while (i < len)
        {
            var ch = text[i];

            // 1. Backslash escape for Markdown punctuation.
            if (ch == '\\' && i + 1 < len && EscapablePunctuation.Contains(text[i + 1]))
            {
                plain.Append(text[i + 1]);
                i += 2;
                continue;
            }

            // 2. Inline code span (`...` or ``...``).
            if (ch == '`')
            {
                var ticks = 0;
                while (i + ticks < len && text[i + ticks] == '`')
                    ticks++;
                var close = FindMatchingBackticks(text, ticks, i + ticks);
                if (close > i + ticks)
                {
                    FlushPlain();
                    var code = text[(i + ticks)..close];
                    if (code.Length >= 2 && code[0] == ' ' && code[^1] == ' ' && !string.IsNullOrWhiteSpace(code))
                        code = code[1..^1];
                    output.Add(new CodeInline(code));
                    i = close + ticks;
                    continue;
                }
                // Unmatched backtick run: emit entire run literally so multi-backticks don't mispair on next iteration.
                plain.Append(text, i, ticks);
                i += ticks;
                continue;
            }

            // 3. Explicit Markdown link [label](url).
            if (ch == '[' && TryParseMarkdownLink(text, i, out var linkLabel, out var linkUrl, out var nextLinkIdx))
            {
                FlushPlain();
                var labelInlines = ParseInlines(linkLabel);
                var plainLabel = FlattenInlinesToPlainText(labelInlines);
                output.Add(new LinkInline(plainLabel.Length > 0 ? plainLabel : linkLabel, linkUrl)
                {
                    LabelInlines = labelInlines
                });
                i = nextLinkIdx;
                continue;
            }

            // 4. Bare autolink: https://... or http://...
            if ((StartsWithAt(text, i, "https://") || StartsWithAt(text, i, "http://")) &&
                (i == 0 || !IsWordChar(text[i - 1])))
            {
                var end = ScanBareUrl(text, i);
                if (end > i + 8)
                {
                    FlushPlain();
                    var rawUrl = text[i..end];
                    output.Add(new LinkInline(rawUrl, rawUrl));
                    i = end;
                    continue;
                }
            }

            // 5. Bold + Italic: ***...***
            if (StartsWithAt(text, i, "***") && i + 3 < len && !char.IsWhiteSpace(text[i + 3]))
            {
                var close = FindClosingDelimiter(text, "***", i + 3, requireBoundaryAfter: false);
                if (close >= 0)
                {
                    FlushPlain();
                    var inner = ParseInlines(text[(i + 3)..close]);
                    output.Add(new BoldInline([new ItalicInline(inner)]));
                    i = close + 3;
                    continue;
                }
            }

            // 6. Bold: **...**
            if (StartsWithAt(text, i, "**") && i + 2 < len && !char.IsWhiteSpace(text[i + 2]))
            {
                var close = FindClosingDelimiter(text, "**", i + 2, requireBoundaryAfter: false);
                if (close >= 0)
                {
                    FlushPlain();
                    output.Add(new BoldInline(ParseInlines(text[(i + 2)..close])));
                    i = close + 2;
                    continue;
                }
            }

            // 7. Bold: __...__ (word-boundary guarded so __dunder__ inside foo__bar__baz identifiers stays literal).
            if (StartsWithAt(text, i, "__") &&
                (i == 0 || !IsWordChar(text[i - 1])) &&
                i + 2 < len &&
                !char.IsWhiteSpace(text[i + 2]))
            {
                var close = FindClosingDelimiter(text, "__", i + 2, requireBoundaryAfter: true);
                if (close >= 0)
                {
                    FlushPlain();
                    output.Add(new BoldInline(ParseInlines(text[(i + 2)..close])));
                    i = close + 2;
                    continue;
                }
            }

            // 8. Strikethrough: ~~...~~
            if (StartsWithAt(text, i, "~~") && i + 2 < len && !char.IsWhiteSpace(text[i + 2]))
            {
                var close = FindClosingDelimiter(text, "~~", i + 2, requireBoundaryAfter: false);
                if (close >= 0)
                {
                    FlushPlain();
                    output.Add(new StrikethroughInline(ParseInlines(text[(i + 2)..close])));
                    i = close + 2;
                    continue;
                }
            }

            // 9. Italic: *...*
            if (ch == '*' && !StartsWithAt(text, i, "**") && i + 1 < len && !char.IsWhiteSpace(text[i + 1]))
            {
                var close = FindClosingDelimiter(text, "*", i + 1, requireBoundaryAfter: false);
                if (close >= 0)
                {
                    FlushPlain();
                    output.Add(new ItalicInline(ParseInlines(text[(i + 1)..close])));
                    i = close + 1;
                    continue;
                }
            }

            // 10. Italic: _..._ (strictly word-boundary guarded so snake_case_identifiers are never mangled!).
            if (ch == '_' &&
                !StartsWithAt(text, i, "__") &&
                (i == 0 || !IsWordChar(text[i - 1])) &&
                i + 1 < len &&
                !char.IsWhiteSpace(text[i + 1]))
            {
                var close = FindClosingDelimiter(text, "_", i + 1, requireBoundaryAfter: true);
                if (close >= 0)
                {
                    FlushPlain();
                    output.Add(new ItalicInline(ParseInlines(text[(i + 1)..close])));
                    i = close + 1;
                    continue;
                }
            }

            plain.Append(ch);
            i++;
        }

        FlushPlain();
        return output;
    }

    /// <summary>
    /// Converts raw Markdown into a clean, compact plain-text preview for worker summaries and previews.
    /// </summary>
    public static string StripMarkdownPreview(string? markdown, int maxChars = 180)
    {
        if (string.IsNullOrWhiteSpace(markdown) || maxChars <= 0)
            return "";

        var doc = Parse(markdown);
        var builder = new StringBuilder();

        void AppendPiece(string piece)
        {
            var collapsed = CollapseWhitespace(piece);
            if (collapsed.Length == 0) return;
            if (builder.Length > 0 && builder[^1] != ' ')
                builder.Append(' ');
            builder.Append(collapsed);
        }

        void VisitBlock(MarkdownBlock block)
        {
            if (builder.Length >= maxChars + 32) return;
            switch (block)
            {
                case HeadingBlock h:
                    AppendPiece(FlattenInlinesToPlainText(h.Inlines));
                    break;
                case ParagraphBlock p:
                    AppendPiece(FlattenInlinesToPlainText(p.Inlines));
                    break;
                case CodeBlock c:
                    AppendPiece(c.Code);
                    break;
                case QuoteBlock q:
                    foreach (var child in q.Children) VisitBlock(child);
                    break;
                case ListBlock l:
                    for (var idx = 0; idx < l.Items.Count; idx++)
                    {
                        var item = l.Items[idx];
                        var prefix = item.IsChecked switch
                        {
                            true => "☑ ",
                            false => "☐ ",
                            null => l.Ordered ? $"{l.StartIndex + idx}. " : "• "
                        };
                        var itemText = FlattenInlinesToPlainText(item.Inlines);
                        if (itemText.Length > 0)
                            AppendPiece(prefix + itemText);
                        foreach (var nested in item.NestedBlocks)
                            VisitBlock(nested);
                    }
                    break;
                case TableBlock t:
                    AppendPiece(string.Join(" · ", t.Header.Select(FlattenInlinesToPlainText).Where(s => s.Length > 0)));
                    foreach (var row in t.Rows)
                    {
                        if (builder.Length >= maxChars + 32) break;
                        AppendPiece(string.Join(" · ", row.Select(FlattenInlinesToPlainText).Where(s => s.Length > 0)));
                    }
                    break;
                case ThematicBreakBlock:
                    break;
            }
        }

        foreach (var block in doc.Blocks)
        {
            VisitBlock(block);
            if (builder.Length >= maxChars + 32)
                break;
        }

        var flat = builder.ToString().Trim();
        if (flat.Length <= maxChars)
            return flat;

        if (maxChars == 1)
            return "…";

        var cut = maxChars - 1;
        // Prefer breaking at the nearest preceding word boundary within the final 24 chars.
        var lastSpace = flat.LastIndexOf(' ', cut, Math.Min(cut, 24));
        if (lastSpace > maxChars / 2)
            cut = lastSpace;

        return flat[..cut].TrimEnd() + "…";
    }

    /// <summary>
    /// Detects trailing numbered/lettered option lists or yes/no confirmation questions in assistant Markdown,
    /// matching macOS Chatable quick-reply prompt buttons.
    /// </summary>
    public static IReadOnlyList<MarkdownDetectedChoice> DetectTrailingChoices(string? markdown)
    {
        if (string.IsNullOrWhiteSpace(markdown))
            return [];

        var lines = NormalizeNewlines(markdown)
            .Split('\n')
            .Select(l => l.Trim())
            .Where(l => l.Length > 0)
            .ToArray();

        if (lines.Length == 0)
            return [];

        // Ignore trailing code fences: if the message ends with a closed code block, don't hallucinate choices from code.
        if (lines[^1].StartsWith("```", StringComparison.Ordinal) || lines[^1].StartsWith("~~~", StringComparison.Ordinal))
            return [];

        var tailStart = Math.Max(0, lines.Length - 8);
        var tailText = string.Join('\n', lines[tailStart..]);
        var lowerTail = tailText.ToLowerInvariant();
        var asksQuestion =
            tailText.Contains('?') ||
            lowerTail.Contains("choisis", StringComparison.Ordinal) ||
            lowerTail.Contains("préfères", StringComparison.Ordinal) ||
            lowerTail.Contains("preferes", StringComparison.Ordinal) ||
            lowerTail.Contains("dis-moi", StringComparison.Ordinal) ||
            lowerTail.Contains("which option", StringComparison.Ordinal) ||
            lowerTail.Contains("would you like", StringComparison.Ordinal) ||
            lowerTail.Contains("choose an option", StringComparison.Ordinal);

        if (!asksQuestion)
            return [];

        // 1. Detect trailing numbered or lettered option list (2..5 concise options).
        var collected = new List<(string Label, string Value, bool IsRecommended)>();
        var scanIndex = lines.Length - 1;

        // Allow a single trailing closing question line after the options list.
        if (scanIndex >= 2 && lines[scanIndex].EndsWith('?') && TryParseChoiceLine(lines[scanIndex]) is null)
            scanIndex--;

        while (scanIndex >= 0 && collected.Count < 6)
        {
            if (TryParseChoiceLine(lines[scanIndex]) is not { } parsedChoice)
                break;
            collected.Insert(0, parsedChoice);
            scanIndex--;
        }

        if (collected.Count is >= 2 and <= 5)
        {
            return collected
                .Select(c => new MarkdownDetectedChoice(c.Label, c.Value, c.IsRecommended))
                .ToArray();
        }

        // 2. Detect explicit confirmation / approval question on the final line.
        var lastLine = lines[^1];
        if (lastLine.EndsWith('?'))
        {
            var lowerLast = lastLine.ToLowerInvariant();
            if (FrenchApprovalPhrases.Any(p => lowerLast.Contains(p, StringComparison.Ordinal)))
            {
                return
                [
                    new MarkdownDetectedChoice("Oui, vas-y", "Oui, vas-y.", IsRecommended: true),
                    new MarkdownDetectedChoice("Non", "Non, annule.", IsRecommended: false)
                ];
            }
            if (EnglishApprovalPhrases.Any(p => lowerLast.Contains(p, StringComparison.Ordinal)))
            {
                return
                [
                    new MarkdownDetectedChoice("Yes, proceed", "Yes, proceed.", IsRecommended: true),
                    new MarkdownDetectedChoice("No", "No, cancel.", IsRecommended: false)
                ];
            }
        }

        return [];
    }

    private static readonly string[] FrenchApprovalPhrases =
    [
        "tu veux que je", "veux-tu que je", "souhaites-tu", "je continue",
        "je lance", "je procède", "je procede", "on passe", "on valide", "valides-tu",
        "tu valides", "confirme", "d'accord", "d’accord", "ok pour"
    ];

    private static readonly string[] EnglishApprovalPhrases =
    [
        "should i", "would you like me to", "do you want me to", "shall i", "proceed?", "continue?"
    ];

    [GeneratedRegex(@"^(?:([1-6])[\.\)]|([A-Ea-e])[\.\)]|[-*]\s+\*\*(?:Option\s+)?([A-E1-6])\*\*[:\s-])\s*(.+)$")]
    private static partial Regex ChoiceLineRegex();

    private static (string Label, string Value, bool IsRecommended)? TryParseChoiceLine(string line)
    {
        if (line.Length < 4) return null;
        var match = ChoiceLineRegex().Match(line);
        if (!match.Success) return null;

        var marker = match.Groups[1].Success ? match.Groups[1].Value
            : match.Groups[2].Success ? match.Groups[2].Value.ToUpperInvariant()
            : match.Groups[3].Value.ToUpperInvariant();
        var rawBody = match.Groups[4].Value;

        var isRecommended = rawBody.Contains("recommand", StringComparison.OrdinalIgnoreCase) ||
                            rawBody.Contains("recommend", StringComparison.OrdinalIgnoreCase);

        var cleaned = FlattenInlinesToPlainText(ParseInlines(rawBody))
            .Replace("(Recommended)", "", StringComparison.OrdinalIgnoreCase)
            .Replace("(Recommandé)", "", StringComparison.OrdinalIgnoreCase)
            .Replace("(Recommande)", "", StringComparison.OrdinalIgnoreCase)
            .Trim();

        if (cleaned.Length is 0 or > 90)
            return null;

        var shortLabel = cleaned.Length > 48 ? cleaned[..46].TrimEnd() + "…" : cleaned;
        return ($"{marker}. {shortLabel}", cleaned, isRecommended);
    }

    // -------------------------------------------------------------------------
    // Block Parsing Implementation
    // -------------------------------------------------------------------------

    private static List<MarkdownBlock> ParseBlocks(string[] lines, int start, int end)
    {
        var blocks = new List<MarkdownBlock>();
        var index = start;

        while (index < end)
        {
            var rawLine = lines[index];
            var trimmed = rawLine.Trim();

            if (trimmed.Length == 0)
            {
                index++;
                continue;
            }

            // 1. Fenced code block (``` or ~~~, >= 3 chars).
            if (TryGetFenceDelimiter(trimmed) is { } fence)
            {
                var infoString = trimmed[fence.Length..].Trim();
                var lang = infoString.Split([' ', '\t'], StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? "";
                index++;
                var codeLines = new List<string>();
                while (index < end)
                {
                    if (IsClosingFence(lines[index].Trim(), fence))
                    {
                        index++;
                        break;
                    }
                    codeLines.Add(lines[index]);
                    index++;
                }
                blocks.Add(new CodeBlock(lang, string.Join('\n', codeLines)));
                continue;
            }

            // 2. ATX Heading (# .. ######).
            if (TryParseAtxHeading(trimmed) is { } heading)
            {
                blocks.Add(new HeadingBlock(heading.Level, ParseInlines(heading.Text)));
                index++;
                continue;
            }

            // 3. Thematic break (---, ***, ___).
            if (IsThematicBreak(trimmed))
            {
                blocks.Add(new ThematicBreakBlock());
                index++;
                continue;
            }

            // 4. Blockquote (> ...), recursively parsed so nested lists, headings, and code blocks render properly.
            if (trimmed.StartsWith('>'))
            {
                var innerLines = new List<string>();
                while (index < end)
                {
                    var candidate = lines[index].TrimStart();
                    if (!candidate.StartsWith('>')) break;
                    var stripped = candidate[1..];
                    if (stripped.StartsWith(' ')) stripped = stripped[1..];
                    innerLines.Add(stripped);
                    index++;
                }
                var innerArray = innerLines.ToArray();
                blocks.Add(new QuoteBlock(ParseBlocks(innerArray, 0, innerArray.Length)));
                continue;
            }

            // 5. GFM Table (header row + alignment divider row + 0..N body rows).
            if (TryParseTable(lines, index, end, out var tableBlock, out var nextAfterTable))
            {
                blocks.Add(tableBlock);
                index = nextAfterTable;
                continue;
            }

            // 6. Ordered, unordered, or task list (including indented nested sub-lists and child blocks).
            if (TryParseListLine(rawLine) is not null)
            {
                var (listBlock, nextAfterList) = ParseListBlock(lines, index, end);
                blocks.Add(listBlock);
                index = nextAfterList;
                continue;
            }

            // 7. Setext heading (Paragraph line immediately followed by === or --- underline).
            if (index + 1 < end)
            {
                var underline = lines[index + 1].Trim();
                var setextLevel = GetSetextUnderlineLevel(underline);
                if (setextLevel > 0)
                {
                    blocks.Add(new HeadingBlock(setextLevel, ParseInlines(trimmed)));
                    index += 2;
                    continue;
                }
            }

            // 8. Paragraph (coalescing consecutive plain lines until blank line or block boundary).
            var paragraphLines = new List<string> { trimmed };
            index++;
            while (index < end)
            {
                var nextRaw = lines[index];
                var nextTrim = nextRaw.Trim();
                if (nextTrim.Length == 0 ||
                    TryGetFenceDelimiter(nextTrim) is not null ||
                    TryParseAtxHeading(nextTrim) is not null ||
                    IsThematicBreak(nextTrim) ||
                    nextTrim.StartsWith('>') ||
                    TryParseListLine(nextRaw) is not null ||
                    TryParseTable(lines, index, end, out _, out _))
                {
                    break;
                }

                // Setext underline turns accumulated paragraph lines into a heading!
                var setext = GetSetextUnderlineLevel(nextTrim);
                if (setext > 0)
                {
                    blocks.Add(new HeadingBlock(setext, ParseInlines(string.Join('\n', paragraphLines))));
                    paragraphLines.Clear();
                    index++;
                    break;
                }

                paragraphLines.Add(nextTrim);
                index++;
            }

            if (paragraphLines.Count > 0)
                blocks.Add(new ParagraphBlock(ParseInlines(string.Join('\n', paragraphLines))));
        }

        return blocks;
    }

    private readonly record struct ParsedListMarker(
        int IndentSpaces,
        bool Ordered,
        int OrderNumber,
        bool? IsChecked,
        string Body,
        int ContentIndent);

    private static (ListBlock Block, int NextIndex) ParseListBlock(string[] lines, int startIndex, int end)
    {
        var first = TryParseListLine(lines[startIndex])!.Value;
        var baseIndent = first.IndentSpaces;
        var isOrdered = first.Ordered;
        var startNum = isOrdered ? first.OrderNumber : 1;
        var items = new List<MarkdownListItem>();
        var cursor = startIndex;

        while (cursor < end)
        {
            if (lines[cursor].Trim().Length == 0)
            {
                // Peek past blank lines: keep the list alive only if the next non-blank line continues at >= baseIndent.
                var peek = cursor + 1;
                while (peek < end && lines[peek].Trim().Length == 0) peek++;
                if (peek >= end) { cursor = peek; break; }
                if (TryParseListLine(lines[peek]) is { } nextMarker &&
                    nextMarker.IndentSpaces == baseIndent &&
                    nextMarker.Ordered == isOrdered)
                {
                    cursor = peek;
                }
                else
                {
                    break;
                }
            }

            if (TryParseListLine(lines[cursor]) is not { } marker)
                break;

            if (marker.IndentSpaces < baseIndent)
                break;

            if (marker.IndentSpaces == baseIndent && marker.Ordered != isOrdered)
                break;

            if (marker.IndentSpaces > baseIndent)
            {
                // Nested sub-list attached to previous item if any; otherwise treat at current level.
                var (subList, afterSub) = ParseListBlock(lines, cursor, end);
                if (items.Count > 0)
                {
                    var prev = items[^1];
                    items[^1] = prev with { Children = [.. prev.NestedBlocks, subList] };
                }
                else
                {
                    items.Add(new MarkdownListItem([], null, [subList]));
                }
                cursor = afterSub;
                continue;
            }

            // Collect continuation lines and indented nested blocks belonging to this list item.
            var itemHeadLines = new List<string> { marker.Body };
            var childRawLines = new List<string>();
            var collectingChildren = false;
            cursor++;

            while (cursor < end)
            {
                var nextRaw = lines[cursor];
                var nextTrim = nextRaw.Trim();

                if (nextTrim.Length == 0)
                {
                    // Check if indented child content follows this blank line.
                    var peek = cursor + 1;
                    while (peek < end && lines[peek].Trim().Length == 0) peek++;
                    if (peek < end && CountLeadingSpaces(lines[peek]) >= Math.Max(baseIndent + 2, marker.ContentIndent))
                    {
                        collectingChildren = true;
                        childRawLines.Add("");
                        cursor++;
                        continue;
                    }
                    break;
                }

                var nextIndent = CountLeadingSpaces(nextRaw);
                if (TryParseListLine(nextRaw) is { } subMarker)
                {
                    if (subMarker.IndentSpaces <= baseIndent)
                        break;

                    collectingChildren = true;
                    childRawLines.Add(StripLeadingSpaces(nextRaw, baseIndent + 2));
                    cursor++;
                    continue;
                }

                if (nextIndent >= Math.Max(baseIndent + 2, marker.ContentIndent))
                {
                    if (!collectingChildren &&
                        TryGetFenceDelimiter(nextTrim) is null &&
                        !nextTrim.StartsWith('>') &&
                        TryParseAtxHeading(nextTrim) is null)
                    {
                        itemHeadLines.Add(nextTrim);
                    }
                    else
                    {
                        collectingChildren = true;
                        childRawLines.Add(StripLeadingSpaces(nextRaw, Math.Max(baseIndent + 2, marker.ContentIndent)));
                    }
                    cursor++;
                    continue;
                }

                break;
            }

            var itemInlines = ParseInlines(string.Join(' ', itemHeadLines.Where(s => s.Length > 0)));
            IReadOnlyList<MarkdownBlock> nestedBlocks = childRawLines.Count > 0
                ? ParseBlocks(childRawLines.ToArray(), 0, childRawLines.Count)
                : [];
            items.Add(new MarkdownListItem(itemInlines, marker.IsChecked, nestedBlocks));
        }

        return (new ListBlock(isOrdered, startNum, items), cursor);
    }

    private static ParsedListMarker? TryParseListLine(string rawLine)
    {
        int spaces = 0, idx = 0;
        while (idx < rawLine.Length)
        {
            if (rawLine[idx] == ' ') spaces++;
            else if (rawLine[idx] == '\t') spaces += 2;
            else break;
            idx++;
        }
        if (idx >= rawLine.Length) return null;

        var rest = rawLine.AsSpan(idx);

        // Thematic break check (`- - -` or `* * *`) must not be misread as an empty bullet!
        if (IsThematicBreak(rest.ToString().Trim()))
            return null;

        // Unordered or task list: -, *, +, •
        if (rest[0] is '-' or '*' or '+' or '•' && rest.Length >= 2 && (rest[1] == ' ' || rest[1] == '\t'))
        {
            var afterMarker = rest[2..];
            if (afterMarker.StartsWith("[ ] ", StringComparison.Ordinal) || afterMarker.SequenceEqual("[ ]"))
            {
                var body = afterMarker.Length > 4 ? afterMarker[4..].Trim().ToString() : "";
                return new ParsedListMarker(spaces, Ordered: false, 1, IsChecked: false, body, spaces + 6);
            }
            if (afterMarker.StartsWith("[x] ", StringComparison.OrdinalIgnoreCase) ||
                afterMarker.Equals("[x]", StringComparison.OrdinalIgnoreCase))
            {
                var body = afterMarker.Length > 4 ? afterMarker[4..].Trim().ToString() : "";
                return new ParsedListMarker(spaces, Ordered: false, 1, IsChecked: true, body, spaces + 6);
            }
            var unorderedBody = afterMarker.Trim().ToString();
            if (unorderedBody.Length > 0)
                return new ParsedListMarker(spaces, Ordered: false, 1, IsChecked: null, unorderedBody, spaces + 2);
        }

        // Ordered list: 1. or 1)
        var digits = 0;
        while (digits < rest.Length && digits < 9 && char.IsAsciiDigit(rest[digits]))
            digits++;

        if (digits > 0 &&
            digits + 1 < rest.Length &&
            rest[digits] is '.' or ')' &&
            rest[digits + 1] is ' ' or '\t')
        {
            var number = int.TryParse(rest[..digits], out var n) ? n : 1;
            var body = rest[(digits + 2)..].Trim().ToString();
            if (body.Length > 0)
                return new ParsedListMarker(spaces, Ordered: true, number, IsChecked: null, body, spaces + digits + 2);
        }

        return null;
    }

    private static string? TryGetFenceDelimiter(string trimmed)
    {
        if (trimmed.Length < 3 || trimmed[0] is not ('`' or '~'))
            return null;
        var marker = trimmed[0];
        var count = 0;
        while (count < trimmed.Length && trimmed[count] == marker)
            count++;
        if (count < 3) return null;
        if (marker == '`' && trimmed[count..].Contains('`'))
            return null;
        return trimmed[..count];
    }

    private static bool IsClosingFence(string candidate, string opening)
    {
        if (candidate.Length < opening.Length || candidate[0] != opening[0])
            return false;
        var count = 0;
        while (count < candidate.Length && candidate[count] == opening[0])
            count++;
        return count >= opening.Length && candidate[count..].Trim().Length == 0;
    }

    private static bool IsThematicBreak(string trimmed)
    {
        if (trimmed.Length < 3) return false;
        char? marker = null;
        var count = 0;
        foreach (var ch in trimmed)
        {
            if (char.IsWhiteSpace(ch)) continue;
            if (ch is not ('-' or '*' or '_')) return false;
            if (marker is null) marker = ch;
            else if (marker.Value != ch) return false;
            count++;
        }
        return count >= 3;
    }

    private static int GetSetextUnderlineLevel(string trimmed)
    {
        if (trimmed.Length < 3) return 0;
        if (trimmed.All(c => c == '=')) return 1;
        if (trimmed.All(c => c == '-')) return 2;
        return 0;
    }

    private static (int Level, string Text)? TryParseAtxHeading(string trimmed)
    {
        var hashes = 0;
        while (hashes < trimmed.Length && hashes < 6 && trimmed[hashes] == '#')
            hashes++;
        if (hashes == 0) return null;
        if (hashes < trimmed.Length && trimmed[hashes] is not (' ' or '\t'))
            return null;

        var body = hashes < trimmed.Length ? trimmed[(hashes + 1)..].Trim() : "";
        while (body.EndsWith('#'))
        {
            var without = body[..^1];
            if (without.Length == 0 || char.IsWhiteSpace(without[^1]))
                body = without.Trim();
            else
                break;
        }
        return body.Length > 0 ? (hashes, body) : null;
    }

    private static bool TryParseTable(
        string[] lines,
        int startIndex,
        int end,
        out TableBlock table,
        out int nextIndex)
    {
        table = null!;
        nextIndex = startIndex;
        if (startIndex + 1 >= end) return false;

        var headerLine = lines[startIndex].Trim();
        var dividerLine = lines[startIndex + 1].Trim();
        if (!headerLine.Contains('|') || !dividerLine.Contains('|') || !dividerLine.Contains('-'))
            return false;

        var headerCells = SplitTableRow(headerLine);
        var dividerCells = SplitTableRow(dividerLine);
        if (headerCells.Count < 2 || headerCells.Count != dividerCells.Count)
            return false;

        var alignments = new List<MarkdownTableAlign>(dividerCells.Count);
        foreach (var rawCell in dividerCells)
        {
            var cell = rawCell.Trim();
            if (cell.Length == 0) return false;
            var stripped = cell.Trim(':');
            if (stripped.Length == 0 || !stripped.All(c => c == '-'))
                return false;
            var left = cell.StartsWith(':');
            var right = cell.EndsWith(':');
            alignments.Add(left && right ? MarkdownTableAlign.Center
                : right ? MarkdownTableAlign.Right
                : MarkdownTableAlign.Left);
        }

        var parsedHeader = headerCells.Select(ParseInlines).ToArray();
        var rows = new List<IReadOnlyList<IReadOnlyList<MarkdownInline>>>();
        var cursor = startIndex + 2;

        while (cursor < end)
        {
            var rowTrim = lines[cursor].Trim();
            if (rowTrim.Length == 0 || !rowTrim.Contains('|'))
                break;
            var cells = SplitTableRow(rowTrim);
            if (cells.Count < 2 && !rowTrim.StartsWith('|'))
                break;

            while (cells.Count < parsedHeader.Length)
                cells.Add("");
            if (cells.Count > parsedHeader.Length)
                cells.RemoveRange(parsedHeader.Length, cells.Count - parsedHeader.Length);

            rows.Add(cells.Select(ParseInlines).ToArray());
            cursor++;
        }

        table = new TableBlock(alignments, parsedHeader, rows);
        nextIndex = cursor;
        return true;
    }

    private static List<string> SplitTableRow(string trimmed)
    {
        int start = 0, end = trimmed.Length;
        if (start < end && trimmed[start] == '|')
            start++;
        if (end > start && trimmed[end - 1] == '|')
        {
            var backslashes = 0;
            var probe = end - 2;
            while (probe >= start && trimmed[probe] == '\\')
            {
                backslashes++;
                probe--;
            }
            if (backslashes % 2 == 0)
                end--;
        }

        var cells = new List<string>();
        var current = new StringBuilder();
        var inCode = false;
        var codeTicks = 0;
        var i = start;

        while (i < end)
        {
            var ch = trimmed[i];
            if (ch == '`')
            {
                var run = 0;
                while (i + run < end && trimmed[i + run] == '`') run++;
                current.Append(trimmed, i, run);
                if (!inCode)
                {
                    inCode = true;
                    codeTicks = run;
                }
                else if (run == codeTicks)
                {
                    inCode = false;
                    codeTicks = 0;
                }
                i += run;
                continue;
            }
            if (ch == '\\' && i + 1 < end && trimmed[i + 1] == '|')
            {
                current.Append('|');
                i += 2;
                continue;
            }
            if (ch == '|' && !inCode)
            {
                cells.Add(current.ToString().Trim());
                current.Clear();
                i++;
                continue;
            }
            current.Append(ch);
            i++;
        }

        cells.Add(current.ToString().Trim());
        return cells;
    }

    // -------------------------------------------------------------------------
    // Inline Helpers
    // -------------------------------------------------------------------------

    private static bool IsWordChar(char ch) => char.IsLetterOrDigit(ch);

    private static bool StartsWithAt(string text, int index, string token) =>
        index + token.Length <= text.Length &&
        text.AsSpan(index, token.Length).SequenceEqual(token.AsSpan());

    private static int FindMatchingBackticks(string text, int tickCount, int fromIndex)
    {
        var j = fromIndex;
        while (j < text.Length)
        {
            if (text[j] == '`')
            {
                var found = 0;
                while (j + found < text.Length && text[j + found] == '`')
                    found++;
                if (found == tickCount)
                    return j;
                j += found;
                continue;
            }
            j++;
        }
        return -1;
    }

    private static int FindClosingDelimiter(string text, string token, int fromIndex, bool requireBoundaryAfter)
    {
        var j = fromIndex;
        while (j + token.Length <= text.Length)
        {
            if (text[j] == '\\' && j + 1 < text.Length)
            {
                j += 2;
                continue;
            }
            if (text[j] == '`')
            {
                var ticks = 0;
                while (j + ticks < text.Length && text[j + ticks] == '`')
                    ticks++;
                var closeTicks = FindMatchingBackticks(text, ticks, j + ticks);
                if (closeTicks >= 0)
                {
                    j = closeTicks + ticks;
                    continue;
                }
                j += ticks;
                continue;
            }
            if (StartsWithAt(text, j, token))
            {
                // Single-char emphasis delimiter (* or _) must not match the start of a double delimiter (** or __).
                var sameTrailingDelimiter = token.Length == 1 &&
                                            j + 1 < text.Length &&
                                            text[j + 1] == token[0];
                var prevNonSpace = j > fromIndex && !char.IsWhiteSpace(text[j - 1]);
                var afterPos = j + token.Length;
                var afterOk = !requireBoundaryAfter || afterPos == text.Length || !IsWordChar(text[afterPos]);
                if (!sameTrailingDelimiter && prevNonSpace && afterOk)
                    return j;
            }
            j++;
        }
        return -1;
    }

    private static bool TryParseMarkdownLink(
        string text,
        int start,
        out string label,
        out string url,
        out int nextIndex)
    {
        label = "";
        url = "";
        nextIndex = start;

        int depth = 0, closeBracket = -1;
        var j = start;
        while (j < text.Length)
        {
            if (text[j] == '\\' && j + 1 < text.Length)
            {
                j += 2;
                continue;
            }
            if (text[j] == '[') depth++;
            else if (text[j] == ']')
            {
                depth--;
                if (depth == 0)
                {
                    closeBracket = j;
                    break;
                }
            }
            j++;
        }

        if (closeBracket <= start + 1 || closeBracket + 1 >= text.Length || text[closeBracket + 1] != '(')
            return false;

        int parenDepth = 0, closeParen = -1;
        var k = closeBracket + 1;
        while (k < text.Length)
        {
            var ch = text[k];
            if (ch == '\\' && k + 1 < text.Length)
            {
                k += 2;
                continue;
            }
            if (ch == '(') parenDepth++;
            else if (ch == ')')
            {
                parenDepth--;
                if (parenDepth == 0)
                {
                    closeParen = k;
                    break;
                }
            }
            else if (char.IsWhiteSpace(ch) && parenDepth == 1)
            {
                return false;
            }
            k++;
        }

        if (closeParen <= closeBracket + 2)
            return false;

        label = text[(start + 1)..closeBracket];
        url = text[(closeBracket + 2)..closeParen].Trim();
        if (url.Length == 0)
            return false;

        nextIndex = closeParen + 1;
        return true;
    }

    private static int ScanBareUrl(string text, int start)
    {
        var end = start;
        var openParens = 0;
        while (end < text.Length)
        {
            var ch = text[end];
            if (char.IsWhiteSpace(ch) || ch is '<' or '>' or '"')
                break;
            if (ch == '(') openParens++;
            else if (ch == ')')
            {
                if (openParens == 0) break;
                openParens--;
            }
            end++;
        }

        while (end > start && text[end - 1] is '.' or ',' or ';' or ':' or '!' or '?' or '\'' or '`')
            end--;

        return end;
    }

    public static string FlattenInlinesToPlainText(IEnumerable<MarkdownInline> inlines)
    {
        var sb = new StringBuilder();
        AppendPlainInlines(sb, inlines);
        return sb.ToString();
    }

    private static void AppendPlainInlines(StringBuilder sb, IEnumerable<MarkdownInline> inlines)
    {
        foreach (var inline in inlines)
        {
            switch (inline)
            {
                case TextInline t:
                    sb.Append(t.Text);
                    break;
                case CodeInline c:
                    sb.Append(c.Code);
                    break;
                case BoldInline b:
                    AppendPlainInlines(sb, b.Children);
                    break;
                case ItalicInline it:
                    AppendPlainInlines(sb, it.Children);
                    break;
                case StrikethroughInline st:
                    AppendPlainInlines(sb, st.Children);
                    break;
                case LinkInline l:
                    sb.Append(l.Label);
                    break;
            }
        }
    }

    private static string CollapseWhitespace(string text)
    {
        var sb = new StringBuilder(text.Length);
        var prevSpace = true;
        foreach (var ch in text)
        {
            if (char.IsWhiteSpace(ch))
            {
                if (!prevSpace)
                {
                    sb.Append(' ');
                    prevSpace = true;
                }
            }
            else
            {
                sb.Append(ch);
                prevSpace = false;
            }
        }
        if (sb.Length > 0 && sb[^1] == ' ')
            sb.Length--;
        return sb.ToString();
    }

    private static int CountLeadingSpaces(string line)
    {
        var spaces = 0;
        foreach (var ch in line)
        {
            if (ch == ' ') spaces++;
            else if (ch == '\t') spaces += 2;
            else break;
        }
        return spaces;
    }

    private static string StripLeadingSpaces(string line, int maxSpaces)
    {
        int removed = 0, idx = 0;
        while (idx < line.Length && removed < maxSpaces)
        {
            if (line[idx] == ' ') { removed++; idx++; }
            else if (line[idx] == '\t') { removed += 2; idx++; }
            else break;
        }
        return line[idx..];
    }

    private static string NormalizeNewlines(string text) =>
        text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
}
