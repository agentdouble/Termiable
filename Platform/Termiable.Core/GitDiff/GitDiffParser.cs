using System.Globalization;
using System.Text;

namespace Termiable.Core.GitDiff;

public static class GitDiffParser
{
    public const int MaxUntrackedFileBytes = 512 * 1024;
    public const int MaxLinesPerFile = 12_000;
    private const int MaxIntralineUtf16Length = 2_000;
    private const int MaxIntralineTokens = 220;

    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    /// <summary>
    /// Parses <c>git status --porcelain=v1 -z</c> NUL-delimited output, including rename/copy two-path NUL entries
    /// and unmerged conflict states (<c>UU</c>, <c>AA</c>, <c>DD</c>, <c>AU</c>, <c>UA</c>, <c>DU</c>, <c>UD</c>).
    /// </summary>
    public static IReadOnlyList<GitStatusEntry> ParseStatusPorcelainZ(byte[] data) =>
        ParseStatusPorcelainZ(data.AsSpan());

    public static IReadOnlyList<GitStatusEntry> ParseStatusPorcelainZ(ReadOnlySpan<byte> data)
    {
        if (data.IsEmpty) return [];

        var entries = new List<GitStatusEntry>();
        var cursor = 0;
        while (cursor < data.Length)
        {
            var nul = data[cursor..].IndexOf((byte)0);
            ReadOnlySpan<byte> chunk;
            if (nul < 0)
            {
                chunk = data[cursor..];
                cursor = data.Length;
            }
            else
            {
                chunk = data.Slice(cursor, nul);
                cursor += nul + 1;
            }

            if (chunk.Length < 4) continue;

            var record = Encoding.UTF8.GetString(chunk);
            if (record.Length < 4) continue;

            var x = record[0];
            var y = record[1];
            if (x == '!' && y == '!') continue;

            var path = record[3..];
            if (path.Length == 0) continue;

            string? originalPath = null;
            if (x is 'R' or 'C' || y is 'R' or 'C')
            {
                if (cursor < data.Length)
                {
                    var nextNul = data[cursor..].IndexOf((byte)0);
                    ReadOnlySpan<byte> origChunk;
                    if (nextNul < 0)
                    {
                        origChunk = data[cursor..];
                        cursor = data.Length;
                    }
                    else
                    {
                        origChunk = data.Slice(cursor, nextNul);
                        cursor += nextNul + 1;
                    }
                    if (!origChunk.IsEmpty)
                        originalPath = Encoding.UTF8.GetString(origChunk);
                }
            }

            entries.Add(new GitStatusEntry(path, originalPath, x, y));
        }

        return entries;
    }

    /// <summary>
    /// Parses unified git diff output (<c>diff --git</c>, <c>diff --cc</c>, <c>diff --combined</c>, renames,
    /// mode/type changes, binary notices, and hunks) into structured file diffs with both unified lines and
    /// synchronized side-by-side split rows with UTF-16 intraline highlights.
    /// </summary>
    public static IReadOnlyList<GitFileDiff> ParseUnifiedDiff(
        string diffText,
        IReadOnlyList<GitStatusEntry>? statusEntries = null,
        GitDiffScope scope = GitDiffScope.All)
    {
        if (string.IsNullOrEmpty(diffText)) return [];

        var entryByPath = new Dictionary<string, GitStatusEntry>(StringComparer.Ordinal);
        if (statusEntries is not null)
        {
            foreach (var entry in statusEntries)
                entryByPath.TryAdd(entry.Path, entry);
        }

        var allLines = SplitLinesPreservingOrder(diffText);
        var sections = new List<List<string>>();
        List<string>? current = null;

        foreach (var line in allLines)
        {
            if (line.StartsWith("diff --git ", StringComparison.Ordinal) ||
                line.StartsWith("diff --cc ", StringComparison.Ordinal) ||
                line.StartsWith("diff --combined ", StringComparison.Ordinal))
            {
                if (current is { Count: > 0 })
                    sections.Add(current);
                current = [line];
            }
            else
            {
                current?.Add(line);
            }
        }
        if (current is { Count: > 0 })
            sections.Add(current);

        var parsed = new List<GitFileDiff>(sections.Count);
        foreach (var section in sections)
        {
            if (ParseFileSection(section, entryByPath, scope) is { } fileDiff)
                parsed.Add(fileDiff);
        }
        return parsed;
    }

    /// <summary>
    /// Synthesizes a full-addition diff for an untracked file (up to 512 KB), detecting binary content via NUL/UTF-8 checks.
    /// </summary>
    public static GitFileDiff SynthesizeUntrackedDiff(
        string path,
        byte[]? content,
        long? fileSize = null,
        int maxBytes = MaxUntrackedFileBytes)
    {
        var effectiveSize = fileSize ?? content?.LongLength;
        if (effectiveSize is { } sz && sz > maxBytes)
        {
            var notice = $"Untracked file is {FormatByteSize(sz)} (too large to preview inline).";
            return CreateNoticeOnlyFileDiff(path, null, GitFileChangeStatus.Untracked, isBinary: false, isTruncated: true, notice: notice);
        }

        if (content is null)
        {
            return CreateNoticeOnlyFileDiff(path, null, GitFileChangeStatus.Untracked, isBinary: false, isTruncated: false,
                notice: "Untracked file could not be read.");
        }

        if (content.Length == 0)
        {
            return CreateNoticeOnlyFileDiff(
                path,
                null,
                GitFileChangeStatus.Untracked,
                isBinary: false,
                isTruncated: false,
                notice: "New empty untracked file.",
                rawDiff: $"diff --git a/{path} b/{path}\nnew file mode 100644\n");
        }

        var sampleLen = Math.Min(content.Length, 8192);
        if (content.AsSpan(0, sampleLen).IndexOf((byte)0) >= 0 || !TryDecodeStrictUtf8(content, out var text))
        {
            var notice = $"Untracked binary file ({FormatByteSize(content.LongLength)}).";
            return CreateNoticeOnlyFileDiff(path, null, GitFileChangeStatus.Untracked, isBinary: true, isTruncated: false, notice: notice);
        }

        var hasTrailingNewline = text.EndsWith('\n');
        var rawLines = SplitContentLines(text);
        var total = rawLines.Count;
        var truncated = total > MaxLinesPerFile;
        var visibleCount = Math.Min(total, MaxLinesPerFile);

        var hunkLines = new List<GitUnifiedLine>(visibleCount + 1);
        for (var i = 0; i < visibleCount; i++)
        {
            hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Addition, null, i + 1, rawLines[i], []));
        }
        if (!hasTrailingNewline && !truncated)
        {
            hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Notice, null, null, "\\ No newline at end of file", []));
        }

        var header = $"@@ -0,0 +1,{total} @@";
        var hunk = new GitDiffHunk(header, 0, 0, 1, total, hunkLines);
        var truncNotice = truncated ? $"Diff truncated after {MaxLinesPerFile} lines for responsiveness." : null;

        var rawBuilder = new StringBuilder();
        rawBuilder.Append("diff --git a/").Append(path).Append(" b/").Append(path).Append('\n');
        rawBuilder.Append("new file mode 100644\n--- /dev/null\n+++ b/").Append(path).Append('\n');
        rawBuilder.Append(header);
        for (var i = 0; i < visibleCount; i++)
            rawBuilder.Append('\n').Append('+').Append(rawLines[i]);

        var (unified, split) = BuildViews(path, null, GitFileChangeStatus.Untracked, [hunk], truncNotice);
        return new GitFileDiff(
            Path: path,
            OriginalPath: null,
            IsBinary: false,
            IsTruncated: truncated,
            Additions: total,
            Deletions: 0,
            Hunks: [hunk],
            UnifiedLines: unified,
            SplitRows: split)
        {
            Status = GitFileChangeStatus.Untracked,
            Notice = truncNotice,
            RawDiff = rawBuilder.ToString()
        };
    }

    public static GitFileDiff CreateStatusFallbackDiff(GitStatusEntry entry, GitDiffScope scope)
    {
        var status = entry.StatusFor(scope);
        var notice = status == GitFileChangeStatus.Unmerged
            ? "File has unresolved merge conflicts."
            : "No textual diff available.";
        return CreateNoticeOnlyFileDiff(entry.Path, entry.OriginalPath, status, isBinary: false, isTruncated: false, notice: notice);
    }

    /// <summary>
    /// Computes UTF-16 word/character intraline highlight spans between a paired deletion and addition line.
    /// Uses word/punctuation token LCS with character-level prefix/suffix refinement so unchanged inner tokens
    /// stay unhighlighted and UTF-16 surrogate pairs are never split.
    /// </summary>
    public static (IReadOnlyList<GitDiffSpan> OldSpans, IReadOnlyList<GitDiffSpan> NewSpans) ComputeIntralineSpans(
        string oldText,
        string newText)
    {
        if (string.IsNullOrEmpty(oldText) ||
            string.IsNullOrEmpty(newText) ||
            string.Equals(oldText, newText, StringComparison.Ordinal) ||
            oldText.Length > MaxIntralineUtf16Length ||
            newText.Length > MaxIntralineUtf16Length)
        {
            return ([], []);
        }

        var oldTokens = TokenizeIntraline(oldText);
        var newTokens = TokenizeIntraline(newText);

        if (oldTokens.Count <= MaxIntralineTokens && newTokens.Count <= MaxIntralineTokens)
        {
            return ComputeTokenLevelSpans(oldText, newText, oldTokens, newTokens);
        }

        return ComputePrefixSuffixSpans(oldText, newText);
    }

    private static (IReadOnlyList<GitDiffSpan> OldSpans, IReadOnlyList<GitDiffSpan> NewSpans) ComputeTokenLevelSpans(
        string oldText,
        string newText,
        List<TextToken> oldTokens,
        List<TextToken> newTokens)
    {
        // Trim common leading and trailing tokens first to keep DP matrix tiny on typical code edits.
        var start = 0;
        while (start < oldTokens.Count &&
               start < newTokens.Count &&
               TokensEqual(oldText, oldTokens[start], newText, newTokens[start]))
        {
            start++;
        }

        var oldEnd = oldTokens.Count;
        var newEnd = newTokens.Count;
        while (oldEnd > start &&
               newEnd > start &&
               TokensEqual(oldText, oldTokens[oldEnd - 1], newText, newTokens[newEnd - 1]))
        {
            oldEnd--;
            newEnd--;
        }

        var m = oldEnd - start;
        var n = newEnd - start;

        var oldChanged = new bool[oldTokens.Count];
        var newChanged = new bool[newTokens.Count];

        if (m == 0)
        {
            for (var j = start; j < newEnd; j++) newChanged[j] = true;
        }
        else if (n == 0)
        {
            for (var i = start; i < oldEnd; i++) oldChanged[i] = true;
        }
        else
        {
            // LCS dynamic programming over middle slice [start..oldEnd) x [start..newEnd).
            var dp = new int[(m + 1) * (n + 1)];
            var stride = n + 1;
            for (var i = m - 1; i >= 0; i--)
            {
                var rowOffset = i * stride;
                var nextRowOffset = (i + 1) * stride;
                for (var j = n - 1; j >= 0; j--)
                {
                    if (TokensEqual(oldText, oldTokens[start + i], newText, newTokens[start + j]))
                        dp[rowOffset + j] = dp[nextRowOffset + j + 1] + 1;
                    else
                        dp[rowOffset + j] = Math.Max(dp[nextRowOffset + j], dp[rowOffset + j + 1]);
                }
            }

            int oi = 0, nj = 0;
            while (oi < m && nj < n)
            {
                if (TokensEqual(oldText, oldTokens[start + oi], newText, newTokens[start + nj]))
                {
                    oi++;
                    nj++;
                }
                else if (dp[(oi + 1) * stride + nj] >= dp[oi * stride + nj + 1])
                {
                    oldChanged[start + oi] = true;
                    oi++;
                }
                else
                {
                    newChanged[start + nj] = true;
                    nj++;
                }
            }
            while (oi < m) { oldChanged[start + oi] = true; oi++; }
            while (nj < n) { newChanged[start + nj] = true; nj++; }
        }

        // Measure unchanged non-whitespace context; if the lines are basically unrelated, skip noisy intraline spans.
        var unchangedNonWsChars = 0;
        for (var i = 0; i < oldTokens.Count; i++)
        {
            if (!oldChanged[i] && !oldTokens[i].IsWhitespace)
                unchangedNonWsChars += oldTokens[i].Length;
        }
        var totalNonWs = Math.Max(1, Math.Min(CountNonWhitespace(oldText), CountNonWhitespace(newText)));
        if (unchangedNonWsChars == 0 || (unchangedNonWsChars < 2 && totalNonWs > 2))
        {
            // Fall back to character prefix/suffix check in case a single identifier line had common prefix/suffix (e.g. "fooBar" -> "fooBaz").
            return ComputePrefixSuffixSpans(oldText, newText);
        }

        var oldSpans = CoalesceTokenSpans(oldTokens, oldChanged);
        var newSpans = CoalesceTokenSpans(newTokens, newChanged);

        // Character-level refinement when two single spans replace one another (e.g. "myVariable1" -> "myVariable2").
        if (oldSpans.Count == 1 && newSpans.Count == 1)
        {
            var refined = RefineSpanPair(oldText, oldSpans[0], newText, newSpans[0]);
            oldSpans = refined.Old is { Length: > 0 } os ? [os] : [];
            newSpans = refined.New is { Length: > 0 } ns ? [ns] : [];
        }

        return (oldSpans, newSpans);
    }

    private static (IReadOnlyList<GitDiffSpan> OldSpans, IReadOnlyList<GitDiffSpan> NewSpans) ComputePrefixSuffixSpans(
        string oldText,
        string newText)
    {
        var minLen = Math.Min(oldText.Length, newText.Length);
        var prefix = 0;
        while (prefix < minLen && oldText[prefix] == newText[prefix])
            prefix++;

        // Avoid splitting a UTF-16 surrogate pair at the prefix boundary.
        if (prefix > 0 && prefix < minLen && char.IsHighSurrogate(oldText[prefix - 1]))
            prefix--;

        var suffix = 0;
        while (suffix < minLen - prefix &&
               oldText[oldText.Length - 1 - suffix] == newText[newText.Length - 1 - suffix])
        {
            suffix++;
        }

        if (suffix > 0 &&
            oldText.Length - suffix > prefix &&
            char.IsLowSurrogate(oldText[oldText.Length - suffix]))
        {
            suffix--;
        }

        var oldChanged = oldText.Length - prefix - suffix;
        var newChanged = newText.Length - prefix - suffix;
        var unchanged = prefix + suffix;
        if (unchanged < 2 && !(oldChanged < oldText.Length && newChanged < newText.Length && unchanged > 0))
            return ([], []);

        IReadOnlyList<GitDiffSpan> oldSpans = oldChanged > 0 ? [new GitDiffSpan(prefix, oldChanged)] : [];
        IReadOnlyList<GitDiffSpan> newSpans = newChanged > 0 ? [new GitDiffSpan(prefix, newChanged)] : [];
        return (oldSpans, newSpans);
    }

    private static (GitDiffSpan? Old, GitDiffSpan? New) RefineSpanPair(
        string oldText,
        GitDiffSpan oldSpan,
        string newText,
        GitDiffSpan newSpan)
    {
        var minLen = Math.Min(oldSpan.Length, newSpan.Length);
        var prefix = 0;
        while (prefix < minLen && oldText[oldSpan.Start + prefix] == newText[newSpan.Start + prefix])
            prefix++;
        if (prefix > 0 && char.IsHighSurrogate(oldText[oldSpan.Start + prefix - 1]))
            prefix--;

        var suffix = 0;
        while (suffix < minLen - prefix &&
               oldText[oldSpan.End - 1 - suffix] == newText[newSpan.End - 1 - suffix])
        {
            suffix++;
        }
        if (suffix > 0 && char.IsLowSurrogate(oldText[oldSpan.End - suffix]))
            suffix--;

        var oldLen = oldSpan.Length - prefix - suffix;
        var newLen = newSpan.Length - prefix - suffix;
        return (
            oldLen > 0 ? new GitDiffSpan(oldSpan.Start + prefix, oldLen) : null,
            newLen > 0 ? new GitDiffSpan(newSpan.Start + prefix, newLen) : null);
    }

    private readonly record struct TextToken(int Start, int Length, bool IsWhitespace);

    private static List<TextToken> TokenizeIntraline(string text)
    {
        var tokens = new List<TextToken>();
        var i = 0;
        while (i < text.Length)
        {
            var start = i;
            var ch = text[i];
            if (char.IsWhiteSpace(ch))
            {
                while (i < text.Length && char.IsWhiteSpace(text[i])) i++;
                tokens.Add(new TextToken(start, i - start, IsWhitespace: true));
            }
            else if (char.IsLetterOrDigit(ch) || ch == '_')
            {
                while (i < text.Length && (char.IsLetterOrDigit(text[i]) || text[i] == '_')) i++;
                tokens.Add(new TextToken(start, i - start, IsWhitespace: false));
            }
            else
            {
                if (char.IsHighSurrogate(ch) && i + 1 < text.Length && char.IsLowSurrogate(text[i + 1]))
                    i += 2;
                else
                    i++;
                tokens.Add(new TextToken(start, i - start, IsWhitespace: false));
            }
        }
        return tokens;
    }

    private static bool TokensEqual(string a, TextToken ta, string b, TextToken tb) =>
        ta.Length == tb.Length &&
        a.AsSpan(ta.Start, ta.Length).SequenceEqual(b.AsSpan(tb.Start, tb.Length));

    private static List<GitDiffSpan> CoalesceTokenSpans(List<TextToken> tokens, bool[] changed)
    {
        var spans = new List<GitDiffSpan>();
        var i = 0;
        while (i < tokens.Count)
        {
            if (!changed[i])
            {
                i++;
                continue;
            }
            var spanStart = tokens[i].Start;
            var spanEnd = spanStart + tokens[i].Length;
            i++;
            while (i < tokens.Count)
            {
                if (changed[i])
                {
                    spanEnd = tokens[i].Start + tokens[i].Length;
                    i++;
                }
                else if (tokens[i].IsWhitespace && i + 1 < tokens.Count && changed[i + 1])
                {
                    // Bridge single whitespace between adjacent changed words for cleaner continuous pill rendering.
                    spanEnd = tokens[i + 1].Start + tokens[i + 1].Length;
                    i += 2;
                }
                else
                {
                    break;
                }
            }
            if (spanEnd > spanStart)
                spans.Add(new GitDiffSpan(spanStart, spanEnd - spanStart));
        }
        return spans;
    }

    private static int CountNonWhitespace(string text)
    {
        var count = 0;
        foreach (var ch in text)
        {
            if (!char.IsWhiteSpace(ch)) count++;
        }
        return count;
    }

    private static GitFileDiff? ParseFileSection(
        List<string> lines,
        Dictionary<string, GitStatusEntry> entryByPath,
        GitDiffScope scope)
    {
        if (lines.Count == 0) return null;
        var first = lines[0];
        bool isCombined;
        string? oldPath = null;
        string? newPath = null;
        var inferredStatus = GitFileChangeStatus.Modified;
        string? oldMode = null;
        string? newMode = null;

        if (first.StartsWith("diff --git ", StringComparison.Ordinal))
        {
            isCombined = false;
            (oldPath, newPath) = ParseDiffHeaderPaths(first);
        }
        else if (first.StartsWith("diff --cc ", StringComparison.Ordinal))
        {
            isCombined = true;
            var path = UnquoteIfNeeded(first["diff --cc ".Length..]);
            oldPath = path;
            newPath = path;
            inferredStatus = GitFileChangeStatus.Unmerged;
        }
        else if (first.StartsWith("diff --combined ", StringComparison.Ordinal))
        {
            isCombined = true;
            var path = UnquoteIfNeeded(first["diff --combined ".Length..]);
            oldPath = path;
            newPath = path;
            inferredStatus = GitFileChangeStatus.Unmerged;
        }
        else
        {
            return null;
        }

        var isBinary = false;
        var index = 1;
        while (index < lines.Count)
        {
            var line = lines[index];
            if (line.StartsWith("@@ ", StringComparison.Ordinal) || line.StartsWith("@@@ ", StringComparison.Ordinal))
                break;

            if (line.StartsWith("new file mode ", StringComparison.Ordinal))
                inferredStatus = GitFileChangeStatus.Added;
            else if (line.StartsWith("deleted file mode ", StringComparison.Ordinal))
                inferredStatus = GitFileChangeStatus.Deleted;
            else if (line.StartsWith("old mode ", StringComparison.Ordinal))
                oldMode = line["old mode ".Length..].Trim();
            else if (line.StartsWith("new mode ", StringComparison.Ordinal))
                newMode = line["new mode ".Length..].Trim();
            else if (line.StartsWith("rename from ", StringComparison.Ordinal))
            {
                oldPath = UnquoteIfNeeded(line["rename from ".Length..]);
                inferredStatus = GitFileChangeStatus.Renamed;
            }
            else if (line.StartsWith("rename to ", StringComparison.Ordinal))
            {
                newPath = UnquoteIfNeeded(line["rename to ".Length..]);
                inferredStatus = GitFileChangeStatus.Renamed;
            }
            else if (line.StartsWith("copy from ", StringComparison.Ordinal))
            {
                oldPath = UnquoteIfNeeded(line["copy from ".Length..]);
                inferredStatus = GitFileChangeStatus.Copied;
            }
            else if (line.StartsWith("copy to ", StringComparison.Ordinal))
            {
                newPath = UnquoteIfNeeded(line["copy to ".Length..]);
                inferredStatus = GitFileChangeStatus.Copied;
            }
            else if (line.StartsWith("--- ", StringComparison.Ordinal))
            {
                var raw = StripHeaderTrailingTab(line[4..]);
                if (!string.Equals(raw, "/dev/null", StringComparison.Ordinal))
                    oldPath = StripDiffPrefix(UnquoteIfNeeded(raw), "a/");
            }
            else if (line.StartsWith("+++ ", StringComparison.Ordinal))
            {
                var raw = StripHeaderTrailingTab(line[4..]);
                if (!string.Equals(raw, "/dev/null", StringComparison.Ordinal))
                    newPath = StripDiffPrefix(UnquoteIfNeeded(raw), "b/");
            }
            else if (line.StartsWith("Binary files ", StringComparison.Ordinal) ||
                     string.Equals(line, "GIT binary patch", StringComparison.Ordinal))
            {
                isBinary = true;
            }

            index++;
        }

        if (inferredStatus == GitFileChangeStatus.Modified &&
            oldMode is not null &&
            newMode is not null &&
            !string.Equals(oldMode[..Math.Min(3, oldMode.Length)], newMode[..Math.Min(3, newMode.Length)], StringComparison.Ordinal))
        {
            // e.g. 100644 -> 120000 (regular file <-> symlink) or 160000 gitlink.
            inferredStatus = GitFileChangeStatus.TypeChanged;
        }

        var resolvedPath = (inferredStatus == GitFileChangeStatus.Deleted ? (oldPath ?? newPath) : (newPath ?? oldPath)) ?? "";
        if (resolvedPath.Length == 0) return null;

        var resolvedOriginalPath = string.Equals(oldPath, resolvedPath, StringComparison.Ordinal) ? null : oldPath;

        var rawHunks = new List<(string Header, int OldStart, int OldCount, int NewStart, int NewCount, List<GitUnifiedLine> Lines)>();
        var additions = 0;
        var deletions = 0;
        var parsedLineCount = 0;
        var truncatedFile = false;

        while (index < lines.Count)
        {
            var line = lines[index];
            var isCombinedHunk = line.StartsWith("@@@ ", StringComparison.Ordinal);
            if (!line.StartsWith("@@ ", StringComparison.Ordinal) && !isCombinedHunk)
            {
                index++;
                continue;
            }

            var (oldStart, oldCount, newStart, newCount, prefixColumns) = ParseHunkHeader(line, isCombined || isCombinedHunk);
            var oldLine = oldStart;
            var newLine = newStart;
            var hunkLines = new List<GitUnifiedLine>();
            index++;

            while (index < lines.Count &&
                   !lines[index].StartsWith("@@ ", StringComparison.Ordinal) &&
                   !lines[index].StartsWith("@@@ ", StringComparison.Ordinal))
            {
                var raw = lines[index];
                index++;

                if (isCombined || isCombinedHunk)
                {
                    if (raw.StartsWith("\\ ", StringComparison.Ordinal))
                    {
                        if (parsedLineCount < MaxLinesPerFile)
                        {
                            parsedLineCount++;
                            hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Notice, null, null, raw, []));
                        }
                        else
                        {
                            truncatedFile = true;
                        }
                        continue;
                    }

                    var cols = Math.Max(2, prefixColumns);
                    var markerLen = Math.Min(cols, raw.Length);
                    var marker = raw.AsSpan(0, markerLen);
                    var content = raw.Length > cols ? raw[cols..] : "";
                    var isAdd = marker.IndexOf('+') >= 0;
                    var isDel = !isAdd && marker.IndexOf('-') >= 0;

                    if (parsedLineCount >= MaxLinesPerFile)
                    {
                        truncatedFile = true;
                        if (isAdd) additions++;
                        else if (isDel) deletions++;
                        continue;
                    }

                    if (isAdd)
                    {
                        additions++;
                        parsedLineCount++;
                        hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Addition, null, newLine, content, []));
                        newLine++;
                    }
                    else if (isDel)
                    {
                        deletions++;
                        parsedLineCount++;
                        hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Deletion, oldLine, null, content, []));
                        oldLine++;
                    }
                    else
                    {
                        parsedLineCount++;
                        hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Context, oldLine, newLine, content, []));
                        oldLine++;
                        newLine++;
                    }
                    continue;
                }

                if (parsedLineCount >= MaxLinesPerFile)
                {
                    truncatedFile = true;
                    if (raw.StartsWith('+')) additions++;
                    else if (raw.StartsWith('-')) deletions++;
                    continue;
                }

                if (raw.StartsWith('+'))
                {
                    additions++;
                    parsedLineCount++;
                    hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Addition, null, newLine, raw[1..], []));
                    newLine++;
                }
                else if (raw.StartsWith('-'))
                {
                    deletions++;
                    parsedLineCount++;
                    hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Deletion, oldLine, null, raw[1..], []));
                    oldLine++;
                }
                else if (raw.StartsWith(' '))
                {
                    parsedLineCount++;
                    hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Context, oldLine, newLine, raw[1..], []));
                    oldLine++;
                    newLine++;
                }
                else if (raw.StartsWith("\\ ", StringComparison.Ordinal))
                {
                    parsedLineCount++;
                    hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Notice, null, null, raw, []));
                }
                else if (raw.Length == 0)
                {
                    parsedLineCount++;
                    hunkLines.Add(new GitUnifiedLine(GitDiffLineKind.Context, oldLine, newLine, "", []));
                    oldLine++;
                    newLine++;
                }
            }

            rawHunks.Add((line, oldStart, oldCount, newStart, newCount, hunkLines));
        }

        entryByPath.TryGetValue(resolvedPath, out var statusEntry);
        var status = statusEntry?.StatusFor(scope) ?? inferredStatus;
        var finalOriginalPath = resolvedOriginalPath ?? statusEntry?.OriginalPath;

        string? notice = null;
        if (truncatedFile)
        {
            notice = $"Diff truncated after {MaxLinesPerFile} lines for responsiveness.";
        }
        else if (isBinary)
        {
            notice = "Binary file changed.";
        }
        else if (rawHunks.Count == 0)
        {
            notice = status switch
            {
                GitFileChangeStatus.Renamed => "File renamed without content changes.",
                GitFileChangeStatus.Copied => "File copied without content changes.",
                GitFileChangeStatus.Added => "Empty file added.",
                GitFileChangeStatus.Deleted => "Empty file deleted.",
                GitFileChangeStatus.TypeChanged => "File type changed.",
                _ => "File mode or metadata changed."
            };
        }

        // Apply intraline highlight spans to paired deletion/addition runs inside each hunk.
        var enrichedHunks = new List<GitDiffHunk>(rawHunks.Count);
        foreach (var rawHunk in rawHunks)
        {
            var enrichedLines = ApplyIntralineHighlights(rawHunk.Lines);
            enrichedHunks.Add(new GitDiffHunk(
                rawHunk.Header,
                rawHunk.OldStart,
                rawHunk.OldCount,
                rawHunk.NewStart,
                rawHunk.NewCount,
                enrichedLines));
        }

        var (unified, split) = BuildViews(resolvedPath, finalOriginalPath, status, enrichedHunks, notice);

        return new GitFileDiff(
            Path: resolvedPath,
            OriginalPath: finalOriginalPath,
            IsBinary: isBinary,
            IsTruncated: truncatedFile,
            Additions: additions,
            Deletions: deletions,
            Hunks: enrichedHunks,
            UnifiedLines: unified,
            SplitRows: split)
        {
            Status = status,
            Notice = notice,
            RawDiff = string.Join('\n', lines)
        };
    }

    private static IReadOnlyList<GitUnifiedLine> ApplyIntralineHighlights(List<GitUnifiedLine> lines)
    {
        var output = new List<GitUnifiedLine>(lines.Count);
        var i = 0;
        while (i < lines.Count)
        {
            var line = lines[i];
            if (line.Kind is not (GitDiffLineKind.Deletion or GitDiffLineKind.Addition))
            {
                output.Add(line);
                i++;
                continue;
            }

            var dels = new List<GitUnifiedLine>();
            var adds = new List<GitUnifiedLine>();
            while (i < lines.Count && lines[i].Kind == GitDiffLineKind.Deletion)
            {
                dels.Add(lines[i]);
                i++;
            }
            while (i < lines.Count && lines[i].Kind == GitDiffLineKind.Addition)
            {
                adds.Add(lines[i]);
                i++;
            }

            var paired = Math.Min(dels.Count, adds.Count);
            for (var p = 0; p < paired; p++)
            {
                var (oldSpans, newSpans) = ComputeIntralineSpans(dels[p].Text, adds[p].Text);
                if (oldSpans.Count > 0)
                    dels[p] = dels[p] with { Highlights = oldSpans };
                if (newSpans.Count > 0)
                    adds[p] = adds[p] with { Highlights = newSpans };
            }

            output.AddRange(dels);
            output.AddRange(adds);
        }
        return output;
    }

    private static (IReadOnlyList<GitUnifiedLine> Unified, IReadOnlyList<GitSplitRow> Split) BuildViews(
        string path,
        string? originalPath,
        GitFileChangeStatus status,
        IReadOnlyList<GitDiffHunk> hunks,
        string? notice)
    {
        var unified = new List<GitUnifiedLine>();
        var split = new List<GitSplitRow>();

        var displayPath = !string.IsNullOrEmpty(originalPath) && !string.Equals(originalPath, path, StringComparison.Ordinal)
            ? $"{originalPath} → {path}"
            : path;
        unified.Add(new GitUnifiedLine(GitDiffLineKind.Header, null, null, $"[{status.Badge()}] {displayPath}", []));

        if (hunks.Count == 0)
        {
            if (!string.IsNullOrEmpty(notice))
            {
                var noticeLine = new GitUnifiedLine(GitDiffLineKind.Notice, null, null, notice, []);
                unified.Add(noticeLine);
                split.Add(new GitSplitRow(noticeLine, noticeLine, IsHunkHeader: false, HunkHeaderText: null));
            }
            return (unified, split);
        }

        foreach (var hunk in hunks)
        {
            var hunkHeaderLine = new GitUnifiedLine(GitDiffLineKind.HunkHeader, null, null, hunk.Header, []);
            unified.Add(hunkHeaderLine);
            split.Add(new GitSplitRow(null, null, IsHunkHeader: true, HunkHeaderText: hunk.Header));

            var lines = hunk.Lines;
            var i = 0;
            while (i < lines.Count)
            {
                var line = lines[i];
                switch (line.Kind)
                {
                    case GitDiffLineKind.Context:
                        unified.Add(line);
                        split.Add(new GitSplitRow(line, line, IsHunkHeader: false, HunkHeaderText: null));
                        i++;
                        break;

                    case GitDiffLineKind.Notice:
                        unified.Add(line);
                        split.Add(new GitSplitRow(line, line, IsHunkHeader: false, HunkHeaderText: null));
                        i++;
                        break;

                    case GitDiffLineKind.Deletion:
                    case GitDiffLineKind.Addition:
                    {
                        var dels = new List<GitUnifiedLine>();
                        var adds = new List<GitUnifiedLine>();
                        while (i < lines.Count && lines[i].Kind == GitDiffLineKind.Deletion)
                        {
                            dels.Add(lines[i]);
                            i++;
                        }
                        while (i < lines.Count && lines[i].Kind == GitDiffLineKind.Addition)
                        {
                            adds.Add(lines[i]);
                            i++;
                        }

                        unified.AddRange(dels);
                        unified.AddRange(adds);

                        var rowCount = Math.Max(dels.Count, adds.Count);
                        for (var r = 0; r < rowCount; r++)
                        {
                            var left = r < dels.Count ? dels[r] : null;
                            var right = r < adds.Count ? adds[r] : null;
                            split.Add(new GitSplitRow(left, right, IsHunkHeader: false, HunkHeaderText: null));
                        }
                        break;
                    }

                    default:
                        unified.Add(line);
                        i++;
                        break;
                }
            }
        }

        if (!string.IsNullOrEmpty(notice))
        {
            var noticeLine = new GitUnifiedLine(GitDiffLineKind.Notice, null, null, notice, []);
            unified.Add(noticeLine);
            split.Add(new GitSplitRow(noticeLine, noticeLine, IsHunkHeader: false, HunkHeaderText: null));
        }

        return (unified, split);
    }

    private static GitFileDiff CreateNoticeOnlyFileDiff(
        string path,
        string? originalPath,
        GitFileChangeStatus status,
        bool isBinary,
        bool isTruncated,
        string notice,
        string rawDiff = "")
    {
        var (unified, split) = BuildViews(path, originalPath, status, [], notice);
        return new GitFileDiff(
            Path: path,
            OriginalPath: originalPath,
            IsBinary: isBinary,
            IsTruncated: isTruncated,
            Additions: 0,
            Deletions: 0,
            Hunks: [],
            UnifiedLines: unified,
            SplitRows: split)
        {
            Status = status,
            Notice = notice,
            RawDiff = rawDiff
        };
    }

    private static List<string> SplitLinesPreservingOrder(string text)
    {
        var result = new List<string>();
        var start = 0;
        while (start < text.Length)
        {
            var nl = text.IndexOf('\n', start);
            if (nl >= 0)
            {
                var end = nl > start && text[nl - 1] == '\r' ? nl - 1 : nl;
                result.Add(text[start..end]);
                start = nl + 1;
            }
            else
            {
                var end = text.Length > start && text[^1] == '\r' ? text.Length - 1 : text.Length;
                result.Add(text[start..end]);
                break;
            }
        }
        return result;
    }

    private static List<string> SplitContentLines(string text)
    {
        if (text.Length == 0) return [];
        var trimmed = text.EndsWith("\r\n", StringComparison.Ordinal)
            ? text[..^2]
            : text.EndsWith('\n')
                ? text[..^1]
                : text;
        return SplitLinesPreservingOrder(trimmed);
    }

    private static string StripHeaderTrailingTab(string raw)
    {
        if (raw.StartsWith('"'))
        {
            var escaped = false;
            for (var i = 1; i < raw.Length; i++)
            {
                var ch = raw[i];
                if (escaped) escaped = false;
                else if (ch == '\\') escaped = true;
                else if (ch == '"') return raw[..(i + 1)];
            }
            return raw;
        }

        var tab = raw.IndexOf('\t');
        return tab >= 0 ? raw[..tab] : raw;
    }

    private static (string? OldPath, string? NewPath) ParseDiffHeaderPaths(string header)
    {
        var rest = header["diff --git ".Length..];

        // Fast exact symmetric check for unquoted "a/<path> b/<path>" so paths containing " b/" parse unambiguously.
        if (rest.StartsWith("a/", StringComparison.Ordinal) &&
            !rest.EndsWith('"') &&
            rest.Length >= 5 &&
            (rest.Length - 1) % 2 == 0)
        {
            var half = (rest.Length - 1) / 2;
            if (rest[half] == ' ')
            {
                var left = rest.AsSpan(0, half);
                var right = rest.AsSpan(half + 1);
                if (left.StartsWith("a/", StringComparison.Ordinal) &&
                    right.StartsWith("b/", StringComparison.Ordinal) &&
                    left[2..].SequenceEqual(right[2..]))
                {
                    var path = left[2..].ToString();
                    return (path, path);
                }
            }
        }

        if (rest.StartsWith('"'))
        {
            var closeEnd = FindClosingQuoteEnd(rest);
            if (closeEnd > 0 && closeEnd < rest.Length && rest[closeEnd] == ' ')
            {
                var leftRaw = rest[..closeEnd];
                var rightRaw = rest[(closeEnd + 1)..];
                return (
                    StripDiffPrefix(UnquoteIfNeeded(leftRaw), "a/"),
                    StripDiffPrefix(UnquoteIfNeeded(rightRaw), "b/"));
            }
        }

        if (rest.EndsWith('"'))
        {
            var quotedRightIdx = rest.LastIndexOf(" \"b/", StringComparison.Ordinal);
            if (quotedRightIdx >= 0)
            {
                var leftRaw = rest[..quotedRightIdx];
                var rightRaw = rest[(quotedRightIdx + 1)..];
                return (
                    StripDiffPrefix(UnquoteIfNeeded(leftRaw), "a/"),
                    StripDiffPrefix(UnquoteIfNeeded(rightRaw), "b/"));
            }
        }

        var sepIdx = rest.LastIndexOf(" b/", StringComparison.Ordinal);
        if (sepIdx >= 0)
        {
            var leftRaw = rest[..sepIdx];
            var rightRaw = rest[(sepIdx + 1)..];
            return (
                StripDiffPrefix(UnquoteIfNeeded(leftRaw), "a/"),
                StripDiffPrefix(UnquoteIfNeeded(rightRaw), "b/"));
        }

        return (null, null);
    }

    private static int FindClosingQuoteEnd(string text)
    {
        if (!text.StartsWith('"')) return -1;
        var escaped = false;
        for (var i = 1; i < text.Length; i++)
        {
            var ch = text[i];
            if (escaped) escaped = false;
            else if (ch == '\\') escaped = true;
            else if (ch == '"') return i + 1;
        }
        return -1;
    }

    private static string StripDiffPrefix(string value, string prefix) =>
        value.StartsWith(prefix, StringComparison.Ordinal) ? value[prefix.Length..] : value;

    private static string UnquoteIfNeeded(string value)
    {
        if (value.Length < 2 || value[0] != '"' || value[^1] != '"')
            return value;

        var inner = value.AsSpan(1, value.Length - 2);
        var bytes = new List<byte>(inner.Length);
        Span<byte> utf8Buf = stackalloc byte[4];
        var i = 0;
        while (i < inner.Length)
        {
            var ch = inner[i];
            if (ch == '\\' && i + 1 < inner.Length)
            {
                var escaped = inner[i + 1];
                switch (escaped)
                {
                    case 'n': bytes.Add(0x0A); i += 2; break;
                    case 't': bytes.Add(0x09); i += 2; break;
                    case 'r': bytes.Add(0x0D); i += 2; break;
                    case 'a': bytes.Add(0x07); i += 2; break;
                    case 'b': bytes.Add(0x08); i += 2; break;
                    case 'f': bytes.Add(0x0C); i += 2; break;
                    case 'v': bytes.Add(0x0B); i += 2; break;
                    case '"': bytes.Add(0x22); i += 2; break;
                    case '\\': bytes.Add(0x5C); i += 2; break;
                    case >= '0' and <= '7':
                    {
                        var octVal = 0;
                        var octCount = 0;
                        var probe = i + 1;
                        while (probe < inner.Length && octCount < 3 && inner[probe] is >= '0' and <= '7')
                        {
                            octVal = (octVal * 8) + (inner[probe] - '0');
                            probe++;
                            octCount++;
                        }
                        bytes.Add((byte)(octVal & 0xFF));
                        i = probe;
                        break;
                    }
                    default:
                    {
                        var written = Encoding.UTF8.GetBytes(inner.Slice(i + 1, 1), utf8Buf);
                        for (var b = 0; b < written; b++) bytes.Add(utf8Buf[b]);
                        i += 2;
                        break;
                    }
                }
            }
            else
            {
                var charLen = char.IsHighSurrogate(ch) && i + 1 < inner.Length && char.IsLowSurrogate(inner[i + 1]) ? 2 : 1;
                var written = Encoding.UTF8.GetBytes(inner.Slice(i, charLen), utf8Buf);
                for (var b = 0; b < written; b++) bytes.Add(utf8Buf[b]);
                i += charLen;
            }
        }

        return Encoding.UTF8.GetString(bytes.ToArray());
    }

    private static (int OldStart, int OldCount, int NewStart, int NewCount, int PrefixColumns) ParseHunkHeader(
        string header,
        bool combined)
    {
        if (combined && header.StartsWith("@@@ ", StringComparison.Ordinal))
        {
            var atCount = 0;
            while (atCount < header.Length && header[atCount] == '@')
                atCount++;
            var searchStart = Math.Min(header.Length, atCount + 1);
            var closing = " " + new string('@', atCount);
            var endIdx = header.IndexOf(closing, searchStart, StringComparison.Ordinal);
            if (endIdx < 0)
                return (1, 0, 1, 0, Math.Max(2, atCount - 1));

            var tokens = header[searchStart..endIdx].Split(' ', StringSplitOptions.RemoveEmptyEntries);
            var oldTok = tokens.FirstOrDefault(t => t.StartsWith('-'));
            var newTok = tokens.LastOrDefault(t => t.StartsWith('+'));
            var oldRange = oldTok is not null ? ParseRangeToken(oldTok.AsSpan(1)) : (1, 0);
            var newRange = newTok is not null ? ParseRangeToken(newTok.AsSpan(1)) : (1, 0);
            return (oldRange.Item1, oldRange.Item2, newRange.Item1, newRange.Item2, Math.Max(2, atCount - 1));
        }

        if (header.Length < 4)
            return (1, 0, 1, 0, 1);

        var closeIdx = header.IndexOf(" @@", 3, StringComparison.Ordinal);
        if (closeIdx < 0)
            return (1, 0, 1, 0, 1);

        var rangePart = header[3..closeIdx];
        var parts = rangePart.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length < 2 || parts[0].Length < 2 || parts[1].Length < 2)
            return (1, 0, 1, 0, 1);

        var oldParsed = ParseRangeToken(parts[0].AsSpan(1));
        var newParsed = ParseRangeToken(parts[1].AsSpan(1));
        return (oldParsed.Start, oldParsed.Count, newParsed.Start, newParsed.Count, 1);
    }

    private static (int Start, int Count) ParseRangeToken(ReadOnlySpan<char> token)
    {
        var comma = token.IndexOf(',');
        if (comma >= 0)
        {
            var start = int.TryParse(token[..comma], NumberStyles.Integer, CultureInfo.InvariantCulture, out var s) ? s : 1;
            var count = int.TryParse(token[(comma + 1)..], NumberStyles.Integer, CultureInfo.InvariantCulture, out var c) ? c : 1;
            return (start, count);
        }
        var single = int.TryParse(token, NumberStyles.Integer, CultureInfo.InvariantCulture, out var v) ? v : 1;
        return (single, 1);
    }

    private static bool TryDecodeStrictUtf8(byte[] data, out string decoded)
    {
        try
        {
            decoded = StrictUtf8.GetString(data);
            return true;
        }
        catch (DecoderFallbackException)
        {
            decoded = "";
            return false;
        }
    }

    public static string FormatByteSize(long bytes)
    {
        if (bytes >= 1024 * 1024)
            return string.Create(CultureInfo.InvariantCulture, $"{bytes / (1024.0 * 1024.0):F1} MB");
        if (bytes >= 1024)
            return string.Create(CultureInfo.InvariantCulture, $"{bytes / 1024.0:F1} KB");
        return string.Create(CultureInfo.InvariantCulture, $"{bytes} B");
    }
}
