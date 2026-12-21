using System.IO;
using Termiable.Core.Identity;

namespace Termiable.Core.Explorer;

public enum SyntaxTokenKind
{
    Keyword,
    Type,
    String,
    Comment,
    Number,
    Function,
    Attribute,
    Heading,
    Operator
}

public enum SyntaxLanguage
{
    PlainText,
    Swift,
    CSharp,
    Rust,
    Go,
    Python,
    JavaScriptTypeScript,
    ShellPowerShell,
    Json,
    Yaml,
    Toml,
    HtmlXml,
    Css,
    Sql,
    CCpp
}

public readonly record struct SyntaxSpan(int Start, int Length, SyntaxTokenKind Kind)
{
    public int End => Start + Length;
}

public static class SyntaxHighlighter
{
    public static uint RgbFor(SyntaxTokenKind kind, bool isNight) => isNight
        ? kind switch
        {
            SyntaxTokenKind.Keyword => 0xFF8204u,
            SyntaxTokenKind.Type => 0x5CC8FFu,
            SyntaxTokenKind.String => 0x7AD98Cu,
            SyntaxTokenKind.Comment => 0x7D828Fu,
            SyntaxTokenKind.Number => 0xFFB454u,
            SyntaxTokenKind.Function => 0xE6C567u,
            SyntaxTokenKind.Attribute => 0xFA6E43u,
            SyntaxTokenKind.Heading => 0xFF9E3Du,
            SyntaxTokenKind.Operator => 0xB4B7C2u,
            _ => 0xFAFAF4u
        }
        : kind switch
        {
            SyntaxTokenKind.Keyword => 0xC83E00u,
            SyntaxTokenKind.Type => 0x0B6399u,
            SyntaxTokenKind.String => 0x1A7A3Au,
            SyntaxTokenKind.Comment => 0x767682u,
            SyntaxTokenKind.Number => 0xB55400u,
            SyntaxTokenKind.Function => 0x8A5A00u,
            SyntaxTokenKind.Attribute => 0xB82E14u,
            SyntaxTokenKind.Heading => 0xD94407u,
            SyntaxTokenKind.Operator => 0x52525Eu,
            _ => 0x18181Bu
        };

    public static string ColorFor(SyntaxTokenKind kind, bool isNight) =>
        WorkspaceTheme.Hex(RgbFor(kind, isNight));

    public static SyntaxLanguage DetectLanguage(string? languageOrFilePath)
    {
        if (string.IsNullOrWhiteSpace(languageOrFilePath))
            return SyntaxLanguage.PlainText;

        var trimmed = languageOrFilePath.Trim();
        var fileName = Path.GetFileName(trimmed);
        if (fileName.Equals("Dockerfile", StringComparison.OrdinalIgnoreCase) ||
            fileName.Equals("Makefile", StringComparison.OrdinalIgnoreCase) ||
            fileName.Equals(".bashrc", StringComparison.OrdinalIgnoreCase) ||
            fileName.Equals(".zshrc", StringComparison.OrdinalIgnoreCase) ||
            fileName.Equals(".zshenv", StringComparison.OrdinalIgnoreCase) ||
            fileName.Equals(".zprofile", StringComparison.OrdinalIgnoreCase) ||
            fileName.Equals(".zlogin", StringComparison.OrdinalIgnoreCase))
        {
            return SyntaxLanguage.ShellPowerShell;
        }

        var token = trimmed.Contains('.') && (trimmed.Contains('/') || trimmed.Contains('\\') || trimmed.StartsWith('.') || Path.HasExtension(trimmed))
            ? Path.GetExtension(trimmed).TrimStart('.').ToLowerInvariant()
            : trimmed.Split([' ', '\t', ',', ';'], StringSplitOptions.RemoveEmptyEntries)[0].TrimStart('.').ToLowerInvariant();

        return token switch
        {
            "swift" => SyntaxLanguage.Swift,
            "cs" or "csharp" or "c#" or "csx" => SyntaxLanguage.CSharp,
            "rs" or "rust" => SyntaxLanguage.Rust,
            "go" or "golang" => SyntaxLanguage.Go,
            "py" or "pyi" or "pyw" or "python" or "python3" => SyntaxLanguage.Python,
            "js" or "jsx" or "mjs" or "cjs" or "ts" or "tsx" or "mts" or "cts" or "javascript" or "typescript" => SyntaxLanguage.JavaScriptTypeScript,
            "sh" or "bash" or "zsh" or "fish" or "shell" or "console" or "ps1" or "psm1" or "psd1" or "powershell" or "pwsh" => SyntaxLanguage.ShellPowerShell,
            "json" or "jsonc" or "jsonl" => SyntaxLanguage.Json,
            "yml" or "yaml" => SyntaxLanguage.Yaml,
            "toml" or "ini" or "cfg" or "conf" => SyntaxLanguage.Toml,
            "html" or "htm" or "xml" or "svg" or "xaml" or "axaml" or "csproj" or "props" or "targets" or "plist" => SyntaxLanguage.HtmlXml,
            "css" or "scss" or "less" => SyntaxLanguage.Css,
            "sql" or "postgres" or "postgresql" or "sqlite" or "mysql" or "tsql" => SyntaxLanguage.Sql,
            "c" or "h" or "cpp" or "cc" or "cxx" or "hpp" or "hxx" or "c++" or "objc" or "m" or "mm" => SyntaxLanguage.CCpp,
            _ => SyntaxLanguage.PlainText
        };
    }

    public static IReadOnlyList<SyntaxSpan> Highlight(string code, string? languageOrFilePath) =>
        Highlight(code, DetectLanguage(languageOrFilePath));

    public static IReadOnlyList<SyntaxSpan> Highlight(string code, SyntaxLanguage language)
    {
        if (string.IsNullOrEmpty(code) || language == SyntaxLanguage.PlainText)
            return [];

        return language switch
        {
            SyntaxLanguage.HtmlXml => HighlightMarkup(code),
            SyntaxLanguage.Css => HighlightCss(code),
            SyntaxLanguage.Json => HighlightJson(code),
            SyntaxLanguage.Yaml => HighlightYaml(code),
            SyntaxLanguage.Toml => HighlightToml(code),
            _ => HighlightCode(code, language)
        };
    }

    private static List<SyntaxSpan> HighlightMarkup(string code)
    {
        var spans = new List<SyntaxSpan>();
        var len = code.Length;
        var i = 0;

        while (i < len)
        {
            if (code[i] != '<')
            {
                if (code[i] == '&')
                {
                    var semi = code.IndexOf(';', i + 1);
                    if (semi > i + 1 && semi - i <= 12 && IsEntityBody(code.AsSpan(i + 1, semi - i - 1)))
                    {
                        spans.Add(new SyntaxSpan(i, semi - i + 1, SyntaxTokenKind.Number));
                        i = semi + 1;
                        continue;
                    }
                }
                i++;
                continue;
            }

            if (StartsWithAt(code, i, "<!--"))
            {
                var end = code.IndexOf("-->", i + 4, StringComparison.Ordinal);
                var commentEnd = end >= 0 ? end + 3 : len;
                spans.Add(new SyntaxSpan(i, commentEnd - i, SyntaxTokenKind.Comment));
                i = commentEnd;
                continue;
            }

            if (StartsWithAt(code, i, "<![CDATA["))
            {
                var end = code.IndexOf("]]>", i + 9, StringComparison.Ordinal);
                var cdataEnd = end >= 0 ? end + 3 : len;
                spans.Add(new SyntaxSpan(i, cdataEnd - i, SyntaxTokenKind.String));
                i = cdataEnd;
                continue;
            }

            if (StartsWithAt(code, i, "<!") || StartsWithAt(code, i, "<?"))
            {
                var close = code.IndexOf('>', i + 2);
                var declEnd = close >= 0 ? close + 1 : len;
                spans.Add(new SyntaxSpan(i, declEnd - i, SyntaxTokenKind.Heading));
                i = declEnd;
                continue;
            }

            var openStart = i;
            i++;
            if (i < len && code[i] == '/')
                i++;
            spans.Add(new SyntaxSpan(openStart, i - openStart, SyntaxTokenKind.Operator));

            var tagStart = i;
            while (i < len && (IsAsciiIdentPart(code[i]) || code[i] is '-' or ':' or '.'))
                i++;
            if (i > tagStart)
                spans.Add(new SyntaxSpan(tagStart, i - tagStart, SyntaxTokenKind.Keyword));

            while (i < len && code[i] != '>')
            {
                var ch = code[i];
                if (ch is '"' or '\'')
                {
                    var sEnd = ScanQuotedString(code, i, ch, allowMultiline: true, allowEscape: false);
                    spans.Add(new SyntaxSpan(i, sEnd - i, SyntaxTokenKind.String));
                    i = sEnd;
                    continue;
                }
                if (ch == '/' && i + 1 < len && code[i + 1] == '>')
                {
                    spans.Add(new SyntaxSpan(i, 2, SyntaxTokenKind.Operator));
                    i += 2;
                    goto NextOuter;
                }
                if (ch == '=')
                {
                    spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));
                    i++;
                    continue;
                }
                if (IsAsciiIdentStart(ch) || ch == ':')
                {
                    var attrStart = i;
                    i++;
                    while (i < len && (IsAsciiIdentPart(code[i]) || code[i] is '-' or ':' or '.'))
                        i++;
                    spans.Add(new SyntaxSpan(attrStart, i - attrStart, SyntaxTokenKind.Attribute));
                    continue;
                }
                i++;
            }

            if (i < len && code[i] == '>')
            {
                spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));
                i++;
            }

            NextOuter:;
        }

        return spans;
    }

    private static List<SyntaxSpan> HighlightCss(string code)
    {
        var spans = new List<SyntaxSpan>();
        var len = code.Length;
        var i = 0;
        var braceDepth = 0;

        while (i < len)
        {
            var ch = code[i];

            if (ch == '/' && i + 1 < len && code[i + 1] == '*')
            {
                var end = ScanBlockComment(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }
            if (ch == '/' && i + 1 < len && code[i + 1] == '/')
            {
                var end = ScanLineEnd(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }
            if (ch is '"' or '\'')
            {
                var end = ScanQuotedString(code, i, ch, allowMultiline: false, allowEscape: true);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.String));
                i = end;
                continue;
            }
            if (ch == '{')
            {
                braceDepth++;
                spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));
                i++;
                continue;
            }
            if (ch == '}')
            {
                braceDepth = Math.Max(0, braceDepth - 1);
                spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));
                i++;
                continue;
            }
            if (ch == '@' && i + 1 < len && IsAsciiIdentStart(code[i + 1]))
            {
                var start = i++;
                while (i < len && (IsAsciiIdentPart(code[i]) || code[i] == '-'))
                    i++;
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Keyword));
                continue;
            }
            if (ch == '#' && i + 1 < len)
            {
                var start = i++;
                var hexOnly = true;
                while (i < len && (IsAsciiIdentPart(code[i]) || code[i] == '-'))
                {
                    if (!char.IsAsciiHexDigit(code[i]))
                        hexOnly = false;
                    i++;
                }
                var tokLen = i - start;
                var isColor = braceDepth > 0 && hexOnly && tokLen is 4 or 5 or 7 or 9;
                spans.Add(new SyntaxSpan(start, tokLen, isColor ? SyntaxTokenKind.Number : SyntaxTokenKind.Type));
                continue;
            }
            if (braceDepth == 0 && ch == '.' && i + 1 < len && (IsAsciiIdentStart(code[i + 1]) || code[i + 1] == '-'))
            {
                var start = i++;
                while (i < len && (IsAsciiIdentPart(code[i]) || code[i] == '-'))
                    i++;
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Type));
                continue;
            }
            if ((char.IsAsciiDigit(ch) || (ch == '-' && i + 1 < len && char.IsAsciiDigit(code[i + 1]))) && braceDepth > 0)
            {
                var start = i++;
                while (i < len && (char.IsAsciiDigit(code[i]) || code[i] == '.'))
                    i++;
                while (i < len && (char.IsAsciiLetter(code[i]) || code[i] == '%'))
                    i++;
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Number));
                continue;
            }
            if (IsAsciiIdentStart(ch) || (ch == '-' && i + 1 < len && (code[i + 1] == '-' || IsAsciiIdentStart(code[i + 1]))))
            {
                var start = i++;
                while (i < len && (IsAsciiIdentPart(code[i]) || code[i] == '-'))
                    i++;

                var look = SkipHorizontalWhitespace(code, i);
                if (braceDepth > 0 && look < len && code[look] == ':')
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));
                }
                else if (i < len && code[i] == '(')
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Function));
                }
                else if (braceDepth == 0)
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Keyword));
                }
                else
                {
                    var word = code.AsSpan(start, i - start);
                    if (word.Equals("important", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("inherit", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("initial", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("none", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("auto", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("solid", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("flex", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("grid", StringComparison.OrdinalIgnoreCase))
                    {
                        spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Keyword));
                    }
                }
                continue;
            }
            if (ch is ':' or ';' or ',' or '>' or '+' or '~' or '*')
            {
                spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));
            }
            i++;
        }

        return spans;
    }

    private static List<SyntaxSpan> HighlightJson(string code)
    {
        var spans = new List<SyntaxSpan>();
        var len = code.Length;
        var i = 0;

        while (i < len)
        {
            var ch = code[i];
            if (ch == '/' && i + 1 < len && code[i + 1] == '/')
            {
                var end = ScanLineEnd(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }
            if (ch == '/' && i + 1 < len && code[i + 1] == '*')
            {
                var end = ScanBlockComment(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }
            if (ch == '"')
            {
                var end = ScanQuotedString(code, i, '"', allowMultiline: false, allowEscape: true);
                var look = SkipHorizontalWhitespace(code, end);
                var isKey = look < len && code[look] == ':';
                spans.Add(new SyntaxSpan(i, end - i, isKey ? SyntaxTokenKind.Attribute : SyntaxTokenKind.String));
                i = end;
                continue;
            }
            if (char.IsAsciiDigit(ch) || (ch == '-' && i + 1 < len && char.IsAsciiDigit(code[i + 1])))
            {
                var end = ScanNumber(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Number));
                i = end;
                continue;
            }
            if (IsAsciiIdentStart(ch))
            {
                var start = i++;
                while (i < len && IsAsciiIdentPart(code[i]))
                    i++;
                var word = code.AsSpan(start, i - start);
                if (word is "true" or "false" or "null")
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Keyword));
                continue;
            }
            if (ch is '{' or '}' or '[' or ']' or ':')
            {
                spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));
            }
            i++;
        }

        return spans;
    }

    private static List<SyntaxSpan> HighlightYaml(string code)
    {
        var spans = new List<SyntaxSpan>();
        var len = code.Length;
        var i = 0;

        while (i < len)
        {
            var lineStart = i;
            var lineEnd = ScanLineEnd(code, i);
            var cur = SkipHorizontalWhitespace(code, lineStart, lineEnd);

            if (cur < lineEnd &&
                ((StartsWithAt(code, cur, "---") && (cur + 3 == lineEnd || char.IsWhiteSpace(code[cur + 3]))) ||
                 (StartsWithAt(code, cur, "...") && (cur + 3 == lineEnd || char.IsWhiteSpace(code[cur + 3])))))
            {
                spans.Add(new SyntaxSpan(cur, 3, SyntaxTokenKind.Heading));
                cur += 3;
            }

            if (cur < lineEnd && code[cur] == '-' && (cur + 1 == lineEnd || char.IsWhiteSpace(code[cur + 1])))
            {
                spans.Add(new SyntaxSpan(cur, 1, SyntaxTokenKind.Operator));
                cur = SkipHorizontalWhitespace(code, cur + 1, lineEnd);
            }

            // Key detection at beginning of mapping entry
            if (cur < lineEnd && code[cur] is not ('#' or '"' or '\''))
            {
                var colon = FindUnquotedColonInYamlLine(code, cur, lineEnd);
                if (colon > cur)
                {
                    spans.Add(new SyntaxSpan(cur, colon - cur, SyntaxTokenKind.Attribute));
                    spans.Add(new SyntaxSpan(colon, 1, SyntaxTokenKind.Operator));
                    cur = colon + 1;
                }
            }

            while (cur < lineEnd)
            {
                var ch = code[cur];
                if (ch == '#' && (cur == lineStart || char.IsWhiteSpace(code[cur - 1])))
                {
                    spans.Add(new SyntaxSpan(cur, lineEnd - cur, SyntaxTokenKind.Comment));
                    break;
                }
                if (ch is '"' or '\'')
                {
                    var sEnd = Math.Min(lineEnd, ScanQuotedString(code, cur, ch, allowMultiline: false, allowEscape: ch == '"'));
                    var after = SkipHorizontalWhitespace(code, sEnd, lineEnd);
                    var isQuotedKey = after < lineEnd && code[after] == ':';
                    spans.Add(new SyntaxSpan(cur, sEnd - cur, isQuotedKey ? SyntaxTokenKind.Attribute : SyntaxTokenKind.String));
                    cur = sEnd;
                    continue;
                }
                if (ch is '&' or '*' or '!' && cur + 1 < lineEnd && !char.IsWhiteSpace(code[cur + 1]))
                {
                    var tStart = cur++;
                    while (cur < lineEnd && !char.IsWhiteSpace(code[cur]) && code[cur] is not (',' or ']' or '}'))
                        cur++;
                    spans.Add(new SyntaxSpan(tStart, cur - tStart, SyntaxTokenKind.Type));
                    continue;
                }
                if ((char.IsAsciiDigit(ch) || (ch == '-' && cur + 1 < lineEnd && char.IsAsciiDigit(code[cur + 1]))) &&
                    (cur == lineStart || !IsAsciiIdentPart(code[cur - 1])))
                {
                    var nEnd = Math.Min(lineEnd, ScanIsoDateOrNumber(code, cur, lineEnd));
                    spans.Add(new SyntaxSpan(cur, nEnd - cur, SyntaxTokenKind.Number));
                    cur = nEnd;
                    continue;
                }
                if (IsAsciiIdentStart(ch))
                {
                    var wStart = cur++;
                    while (cur < lineEnd && (IsAsciiIdentPart(code[cur]) || code[cur] == '-'))
                        cur++;
                    var word = code.AsSpan(wStart, cur - wStart);
                    if (word.Equals("true", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("false", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("null", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("yes", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("no", StringComparison.OrdinalIgnoreCase) ||
                        word.Equals("~", StringComparison.Ordinal))
                    {
                        spans.Add(new SyntaxSpan(wStart, cur - wStart, SyntaxTokenKind.Keyword));
                    }
                    continue;
                }
                cur++;
            }

            i = AdvancePastNewline(code, lineEnd);
        }

        return spans;
    }

    private static int FindUnquotedColonInYamlLine(string code, int start, int end)
    {
        for (var j = start; j < end; j++)
        {
            var c = code[j];
            if (c is '"' or '\'' or '#' or '{' or '[')
                return -1;
            if (c == ':' && (j + 1 == end || char.IsWhiteSpace(code[j + 1])))
                return j;
        }
        return -1;
    }

    private static List<SyntaxSpan> HighlightToml(string code)
    {
        var spans = new List<SyntaxSpan>();
        var len = code.Length;
        var i = 0;
        var atLineStart = true;

        while (i < len)
        {
            var ch = code[i];
            if (ch is '\r' or '\n')
            {
                atLineStart = true;
                i++;
                continue;
            }
            if (ch is ' ' or '\t')
            {
                i++;
                continue;
            }

            if (ch == '#')
            {
                var end = ScanLineEnd(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }

            if (atLineStart && ch == '[')
            {
                var lineEnd = ScanLineEnd(code, i);
                var closeIdx = i;
                while (closeIdx < lineEnd && code[closeIdx] != '#')
                    closeIdx++;
                var sectionEnd = closeIdx;
                while (sectionEnd > i && char.IsWhiteSpace(code[sectionEnd - 1]))
                    sectionEnd--;
                if (sectionEnd > i && code[sectionEnd - 1] == ']')
                {
                    spans.Add(new SyntaxSpan(i, sectionEnd - i, SyntaxTokenKind.Heading));
                    atLineStart = false;
                    i = sectionEnd;
                    continue;
                }
            }

            if (StartsWithAt(code, i, "\"\"\"") || StartsWithAt(code, i, "'''"))
            {
                var end = ScanTripleQuotedString(code, i, ch, allowEscape: ch == '"');
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.String));
                atLineStart = false;
                i = end;
                continue;
            }

            if (ch is '"' or '\'')
            {
                var end = ScanQuotedString(code, i, ch, allowMultiline: false, allowEscape: ch == '"');
                var look = SkipHorizontalWhitespace(code, end);
                var isKey = atLineStart && look < len && (code[look] == '=' || code[look] == '.');
                spans.Add(new SyntaxSpan(i, end - i, isKey ? SyntaxTokenKind.Attribute : SyntaxTokenKind.String));
                if (!isKey)
                    atLineStart = false;
                i = end;
                continue;
            }

            if (atLineStart && (IsAsciiIdentStart(ch) || char.IsAsciiDigit(ch)))
            {
                var kStart = i;
                while (i < len && (IsAsciiIdentPart(code[i]) || code[i] is '-' or '.'))
                    i++;
                var look = SkipHorizontalWhitespace(code, i);
                if (look < len && code[look] == '=')
                {
                    spans.Add(new SyntaxSpan(kStart, i - kStart, SyntaxTokenKind.Attribute));
                    spans.Add(new SyntaxSpan(look, 1, SyntaxTokenKind.Operator));
                    atLineStart = false;
                    i = look + 1;
                    continue;
                }
                i = kStart;
            }

            atLineStart = false;

            if (char.IsAsciiDigit(ch) || ((ch is '-' or '+') && i + 1 < len && char.IsAsciiDigit(code[i + 1])))
            {
                var lineEnd = ScanLineEnd(code, i);
                var nEnd = ScanIsoDateOrNumber(code, i, lineEnd);
                spans.Add(new SyntaxSpan(i, nEnd - i, SyntaxTokenKind.Number));
                i = nEnd;
                continue;
            }

            if (IsAsciiIdentStart(ch))
            {
                var wStart = i++;
                while (i < len && IsAsciiIdentPart(code[i]))
                    i++;
                var word = code.AsSpan(wStart, i - wStart);
                if (word is "true" or "false" or "inf" or "nan")
                    spans.Add(new SyntaxSpan(wStart, i - wStart, SyntaxTokenKind.Keyword));
                continue;
            }

            if (ch is '=' or '{' or '}' or '[' or ']')
                spans.Add(new SyntaxSpan(i, 1, SyntaxTokenKind.Operator));

            i++;
        }

        return spans;
    }

    private static List<SyntaxSpan> HighlightCode(string code, SyntaxLanguage language)
    {
        var spans = new List<SyntaxSpan>();
        var len = code.Length;
        var i = 0;
        var keywords = GetKeywords(language);
        var builtinTypes = GetBuiltinTypes(language);
        var caseInsensitive = language is SyntaxLanguage.Sql or SyntaxLanguage.ShellPowerShell;

        var supportsSlashComments = language is
            SyntaxLanguage.Swift or
            SyntaxLanguage.CSharp or
            SyntaxLanguage.Rust or
            SyntaxLanguage.Go or
            SyntaxLanguage.JavaScriptTypeScript or
            SyntaxLanguage.CCpp;

        var supportsBlockComments = supportsSlashComments || language == SyntaxLanguage.Sql;
        var supportsHashComments = language is SyntaxLanguage.Python or SyntaxLanguage.ShellPowerShell;
        var supportsDashComments = language == SyntaxLanguage.Sql;

        while (i < len)
        {
            var ch = code[i];

            // PowerShell block comment <# ... #>
            if (language == SyntaxLanguage.ShellPowerShell && ch == '<' && i + 1 < len && code[i + 1] == '#')
            {
                var close = code.IndexOf("#>", i + 2, StringComparison.Ordinal);
                var end = close >= 0 ? close + 2 : len;
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }

            // Block comment /* ... */ (with nested support for Swift & Rust)
            if (supportsBlockComments && ch == '/' && i + 1 < len && code[i + 1] == '*')
            {
                var end = language is SyntaxLanguage.Swift or SyntaxLanguage.Rust
                    ? ScanNestedBlockComment(code, i)
                    : ScanBlockComment(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }

            // Line comment // ...
            if (supportsSlashComments && ch == '/' && i + 1 < len && code[i + 1] == '/')
            {
                var end = ScanLineEnd(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }

            // SQL line comment -- ...
            if (supportsDashComments && ch == '-' && i + 1 < len && code[i + 1] == '-')
            {
                var end = ScanLineEnd(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }

            // Rust attribute #[...] or #![...]
            if (language == SyntaxLanguage.Rust && ch == '#' && i + 1 < len &&
                (code[i + 1] == '[' || (code[i + 1] == '!' && i + 2 < len && code[i + 2] == '[')))
            {
                var start = i;
                i += code[i + 1] == '!' ? 3 : 2;
                var depth = 1;
                while (i < len && depth > 0)
                {
                    if (code[i] == '"') { i = ScanQuotedString(code, i, '"', allowMultiline: true, allowEscape: true); continue; }
                    if (code[i] == '[') depth++;
                    else if (code[i] == ']') depth--;
                    i++;
                }
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));
                continue;
            }

            // C/C++ / C# / Swift preprocessor directives (#include, #define, #region, #if, etc.)
            if (ch == '#' && language is SyntaxLanguage.CCpp or SyntaxLanguage.CSharp or SyntaxLanguage.Swift &&
                IsAtStartOfCodeLine(code, i))
            {
                var start = i++;
                while (i < len && char.IsWhiteSpace(code[i]) && code[i] is not ('\r' or '\n'))
                    i++;
                while (i < len && IsAsciiIdentPart(code[i]))
                    i++;
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));

                if (language == SyntaxLanguage.CCpp)
                {
                    var look = SkipHorizontalWhitespace(code, i);
                    if (look < len && code[look] == '<')
                    {
                        var close = code.IndexOf('>', look + 1);
                        var lineEnd = ScanLineEnd(code, look);
                        if (close > look && close < lineEnd)
                        {
                            spans.Add(new SyntaxSpan(look, close - look + 1, SyntaxTokenKind.String));
                            i = close + 1;
                        }
                    }
                }
                continue;
            }

            // Hash comment # ... (including #! shebangs)
            if ((supportsHashComments && ch == '#') || (i == 0 && ch == '#' && i + 1 < len && code[i + 1] == '!'))
            {
                var end = ScanLineEnd(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Comment));
                i = end;
                continue;
            }

            // Rust raw string r#"..."# / br#"..."#
            if (language == SyntaxLanguage.Rust &&
                ((ch is 'r' or 'b') && TryScanRustRawString(code, i, out var rustRawEnd)))
            {
                spans.Add(new SyntaxSpan(i, rustRawEnd - i, SyntaxTokenKind.String));
                i = rustRawEnd;
                continue;
            }

            // C++ raw string R"delim(...)delim"
            if (language == SyntaxLanguage.CCpp && ch == 'R' && i + 1 < len && code[i + 1] == '"' &&
                TryScanCppRawString(code, i, out var cppRawEnd))
            {
                spans.Add(new SyntaxSpan(i, cppRawEnd - i, SyntaxTokenKind.String));
                i = cppRawEnd;
                continue;
            }

            // C# verbatim / interpolated strings @"...", $"...", $@"...", """..."""
            if (language == SyntaxLanguage.CSharp)
            {
                if (StartsWithAt(code, i, "\"\"\""))
                {
                    var end = ScanCSharpRawTripleString(code, i);
                    spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.String));
                    i = end;
                    continue;
                }
                if ((ch == '@' && i + 1 < len && code[i + 1] == '"') ||
                    (ch == '$' && i + 2 < len && code[i + 1] == '@' && code[i + 2] == '"') ||
                    (ch == '@' && i + 2 < len && code[i + 1] == '$' && code[i + 2] == '"'))
                {
                    var qIdx = code.IndexOf('"', i);
                    var p = qIdx + 1;
                    while (p < len)
                    {
                        if (code[p] == '"')
                        {
                            if (p + 1 < len && code[p + 1] == '"') { p += 2; continue; }
                            p++;
                            break;
                        }
                        p++;
                    }
                    spans.Add(new SyntaxSpan(i, p - i, SyntaxTokenKind.String));
                    i = p;
                    continue;
                }
                if (ch == '$' && i + 1 < len && code[i + 1] == '"')
                {
                    var end = ScanQuotedString(code, i + 1, '"', allowMultiline: false, allowEscape: true);
                    spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.String));
                    i = end;
                    continue;
                }
            }

            // Python prefixed strings f"...", r'...', b"""..."""
            if (language == SyntaxLanguage.Python && (ch is 'f' or 'F' or 'r' or 'R' or 'b' or 'B' or 'u' or 'U'))
            {
                var p = i + 1;
                if (p < len && (code[p] is 'r' or 'R' or 'f' or 'F' or 'b' or 'B') && char.ToLowerInvariant(code[p]) != char.ToLowerInvariant(ch))
                    p++;
                if (p < len && code[p] is '"' or '\'')
                {
                    var q = code[p];
                    var sEnd = (StartsWithAt(code, p, "\"\"\"") || StartsWithAt(code, p, "'''"))
                        ? ScanTripleQuotedString(code, p, q, allowEscape: true)
                        : ScanQuotedString(code, p, q, allowMultiline: false, allowEscape: true);
                    spans.Add(new SyntaxSpan(i, sEnd - i, SyntaxTokenKind.String));
                    i = sEnd;
                    continue;
                }
            }

            // Triple-quoted strings (Swift """...""", Python """...""" / '''...''')
            if ((language is SyntaxLanguage.Swift or SyntaxLanguage.Python) &&
                (StartsWithAt(code, i, "\"\"\"") || (language == SyntaxLanguage.Python && StartsWithAt(code, i, "'''"))))
            {
                var end = ScanTripleQuotedString(code, i, ch, allowEscape: true);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.String));
                i = end;
                continue;
            }

            // Rust lifetimes ('a, 'static, '_) vs char literals ('x', '\n')
            if (language == SyntaxLanguage.Rust && ch == '\'')
            {
                if (TryScanRustCharLiteral(code, i, out var charEnd))
                {
                    spans.Add(new SyntaxSpan(i, charEnd - i, SyntaxTokenKind.String));
                    i = charEnd;
                    continue;
                }
                if (i + 1 < len && IsAsciiIdentStart(code[i + 1]))
                {
                    var start = i;
                    i += 2;
                    while (i < len && IsAsciiIdentPart(code[i]))
                        i++;
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));
                    continue;
                }
            }

            // Standard quoted strings and template/raw backtick strings
            if (ch == '"' || ch == '\'' ||
                (ch == '`' && language is SyntaxLanguage.JavaScriptTypeScript or SyntaxLanguage.Go or SyntaxLanguage.ShellPowerShell or SyntaxLanguage.Sql))
            {
                var multiline = ch == '`' || language == SyntaxLanguage.Sql;
                var end = ScanQuotedString(code, i, ch, allowMultiline: multiline, allowEscape: language != SyntaxLanguage.Sql || ch != '\'');
                if (language == SyntaxLanguage.Sql && ch == '\'')
                {
                    // Handle doubled '' escape in SQL strings.
                    while (end < len && code[end] == '\'')
                        end = ScanQuotedString(code, end, '\'', allowMultiline: true, allowEscape: false);
                }
                var kind = (language == SyntaxLanguage.Sql && ch is '"' or '`')
                    ? SyntaxTokenKind.Attribute
                    : SyntaxTokenKind.String;
                spans.Add(new SyntaxSpan(i, end - i, kind));
                i = end;
                continue;
            }

            // Shell / PowerShell variables ($VAR, ${VAR}, $env:PATH, $?)
            if (language == SyntaxLanguage.ShellPowerShell && ch == '$' && i + 1 < len)
            {
                var start = i++;
                if (code[i] == '{')
                {
                    var close = code.IndexOf('}', i + 1);
                    i = close >= 0 ? close + 1 : i + 1;
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));
                    continue;
                }
                if (IsAsciiIdentStart(code[i]) || char.IsAsciiDigit(code[i]) || code[i] is '?' or '#' or '@' or '*' or '!')
                {
                    i++;
                    while (i < len && (IsAsciiIdentPart(code[i]) || code[i] == ':'))
                        i++;
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));
                    continue;
                }
            }

            // Decorators / attributes (@MainActor, @dataclass, @Component)
            if (ch == '@' && i + 1 < len && IsAsciiIdentStart(code[i + 1]) &&
                language is SyntaxLanguage.Swift or SyntaxLanguage.Python or SyntaxLanguage.JavaScriptTypeScript)
            {
                var start = i++;
                while (i < len && (IsAsciiIdentPart(code[i]) || code[i] == '.'))
                    i++;
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Attribute));
                continue;
            }

            // PowerShell [TypeName] attribute/type accelerator
            if (language == SyntaxLanguage.ShellPowerShell && ch == '[' && i + 1 < len && char.IsAsciiLetter(code[i + 1]))
            {
                var lineEnd = ScanLineEnd(code, i);
                var close = code.IndexOf(']', i + 1);
                if (close > i + 1 && close < lineEnd && close - i <= 64)
                {
                    spans.Add(new SyntaxSpan(i, close - i + 1, SyntaxTokenKind.Type));
                    i = close + 1;
                    continue;
                }
            }

            // Numbers
            if (char.IsAsciiDigit(ch) && (i == 0 || !IsAsciiIdentPart(code[i - 1])))
            {
                var end = ScanNumber(code, i);
                spans.Add(new SyntaxSpan(i, end - i, SyntaxTokenKind.Number));
                i = end;
                continue;
            }

            // Identifiers, keywords, types, function calls
            if (IsAsciiIdentStart(ch))
            {
                var start = i++;
                while (i < len && (IsAsciiIdentPart(code[i]) || (language == SyntaxLanguage.ShellPowerShell && code[i] == '-')))
                    i++;

                // Rust macro invocation foo!
                if (language == SyntaxLanguage.Rust && i < len && code[i] == '!')
                {
                    i++;
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Function));
                    continue;
                }

                var word = code.Substring(start, i - start);
                if (keywords.Contains(word))
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Keyword));
                    continue;
                }

                if (builtinTypes.Contains(word))
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Type));
                    continue;
                }

                if (!caseInsensitive && IsPascalCaseType(word))
                {
                    var look = SkipHorizontalWhitespace(code, i);
                    // In C#/Go/Python/JS, PascalCase followed by '(' in `new Foo()` is Type, whereas `Foo()` method call in C# can be Function unless preceded by `new`/type context; keeping PascalCase as Type unless preceded by `func`/`def`/`fn` is crisp and readable.
                    if (!IsPrecededByFunctionDeclarator(code, start))
                    {
                        spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Type));
                        continue;
                    }
                }

                if (language == SyntaxLanguage.CCpp && word.EndsWith("_t", StringComparison.Ordinal) && word.Length > 2)
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Type));
                    continue;
                }

                var nextNonWs = SkipHorizontalWhitespace(code, i);
                if ((nextNonWs < len && code[nextNonWs] == '(') ||
                    IsPrecededByFunctionDeclarator(code, start) ||
                    (language == SyntaxLanguage.ShellPowerShell && word.Contains('-') && char.IsAsciiLetterUpper(word[0])))
                {
                    spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Function));
                }
                continue;
            }

            // Operators
            if (IsOperatorChar(ch))
            {
                var start = i++;
                while (i < len && IsOperatorChar(code[i]) && !(code[i] == '/' && i + 1 < len && code[i + 1] is '/' or '*'))
                    i++;
                spans.Add(new SyntaxSpan(start, i - start, SyntaxTokenKind.Operator));
                continue;
            }

            i++;
        }

        return spans;
    }

    private static bool IsPascalCaseType(string word)
    {
        if (word.Length < 2 || !char.IsAsciiLetterUpper(word[0]))
            return false;
        for (var i = 1; i < word.Length; i++)
        {
            if (char.IsAsciiLetterLower(word[i]))
                return true;
        }
        return false;
    }

    private static bool IsPrecededByFunctionDeclarator(string code, int identStart)
    {
        var p = identStart - 1;
        while (p >= 0 && code[p] is ' ' or '\t')
            p--;
        if (p < 1)
            return false;

        var wordEnd = p + 1;
        while (p >= 0 && IsAsciiIdentPart(code[p]))
            p--;
        var prev = code.AsSpan(p + 1, wordEnd - (p + 1));
        return prev is "func" or "fn" or "def" or "function";
    }

    private static bool IsAtStartOfCodeLine(string code, int index)
    {
        var p = index - 1;
        while (p >= 0 && code[p] is ' ' or '\t')
            p--;
        return p < 0 || code[p] is '\n' or '\r';
    }

    private static bool IsOperatorChar(char c) =>
        c is '=' or '+' or '-' or '*' or '/' or '%' or '!' or '<' or '>' or '&' or '|' or '^' or '~' or '?' or ':';

    private static bool IsAsciiIdentStart(char c) =>
        (c is >= 'A' and <= 'Z') || (c is >= 'a' and <= 'z') || c == '_';

    private static bool IsAsciiIdentPart(char c) =>
        IsAsciiIdentStart(c) || (c is >= '0' and <= '9');

    private static bool IsEntityBody(ReadOnlySpan<char> body)
    {
        if (body.IsEmpty) return false;
        foreach (var ch in body)
        {
            if (!char.IsAsciiLetterOrDigit(ch) && ch != '#')
                return false;
        }
        return true;
    }

    private static bool StartsWithAt(string text, int offset, string value) =>
        offset + value.Length <= text.Length &&
        text.AsSpan(offset, value.Length).Equals(value.AsSpan(), StringComparison.Ordinal);

    private static int SkipHorizontalWhitespace(string text, int index, int limit = -1)
    {
        var max = limit < 0 ? text.Length : limit;
        while (index < max && text[index] is ' ' or '\t')
            index++;
        return index;
    }

    private static int ScanLineEnd(string text, int index)
    {
        var len = text.Length;
        while (index < len && text[index] is not ('\r' or '\n'))
            index++;
        return index;
    }

    private static int AdvancePastNewline(string text, int lineEnd)
    {
        if (lineEnd >= text.Length) return text.Length;
        if (text[lineEnd] == '\r' && lineEnd + 1 < text.Length && text[lineEnd + 1] == '\n')
            return lineEnd + 2;
        return lineEnd + 1;
    }

    private static int ScanBlockComment(string text, int start)
    {
        var close = text.IndexOf("*/", start + 2, StringComparison.Ordinal);
        return close >= 0 ? close + 2 : text.Length;
    }

    private static int ScanNestedBlockComment(string text, int start)
    {
        var len = text.Length;
        var i = start + 2;
        var depth = 1;
        while (i < len && depth > 0)
        {
            if (text[i] == '/' && i + 1 < len && text[i + 1] == '*')
            {
                depth++;
                i += 2;
                continue;
            }
            if (text[i] == '*' && i + 1 < len && text[i + 1] == '/')
            {
                depth--;
                i += 2;
                continue;
            }
            i++;
        }
        return i;
    }

    private static int ScanQuotedString(string text, int start, char quote, bool allowMultiline, bool allowEscape)
    {
        var len = text.Length;
        var i = start + 1;
        while (i < len)
        {
            var c = text[i];
            if (allowEscape && c == '\\' && i + 1 < len)
            {
                i += 2;
                continue;
            }
            if (c == quote)
                return i + 1;
            if (!allowMultiline && c is '\r' or '\n')
                return i;
            i++;
        }
        return len;
    }

    private static int ScanTripleQuotedString(string text, int start, char quote, bool allowEscape)
    {
        var len = text.Length;
        var i = start + 3;
        while (i < len)
        {
            if (allowEscape && text[i] == '\\' && i + 1 < len)
            {
                i += 2;
                continue;
            }
            if (text[i] == quote && i + 2 < len && text[i + 1] == quote && text[i + 2] == quote)
                return i + 3;
            i++;
        }
        return len;
    }

    private static int ScanCSharpRawTripleString(string text, int start)
    {
        var len = text.Length;
        var quoteCount = 0;
        var i = start;
        while (i < len && text[i] == '"')
        {
            quoteCount++;
            i++;
        }
        while (i < len)
        {
            if (text[i] == '"')
            {
                var run = 0;
                while (i < len && text[i] == '"')
                {
                    run++;
                    i++;
                }
                if (run >= quoteCount)
                    return i;
                continue;
            }
            i++;
        }
        return len;
    }

    private static bool TryScanRustRawString(string text, int start, out int end)
    {
        end = start;
        var i = start;
        if (text[i] == 'b')
        {
            i++;
            if (i >= text.Length || text[i] != 'r')
                return false;
        }
        if (text[i] != 'r')
            return false;
        i++;

        var hashes = 0;
        while (i < text.Length && text[i] == '#')
        {
            hashes++;
            i++;
        }
        if (i >= text.Length || text[i] != '"')
            return false;
        i++;

        while (i < text.Length)
        {
            if (text[i] == '"')
            {
                var match = true;
                for (var h = 0; h < hashes; h++)
                {
                    if (i + 1 + h >= text.Length || text[i + 1 + h] != '#')
                    {
                        match = false;
                        break;
                    }
                }
                if (match)
                {
                    end = i + 1 + hashes;
                    return true;
                }
            }
            i++;
        }
        end = text.Length;
        return true;
    }

    private static bool TryScanCppRawString(string text, int start, out int end)
    {
        end = start;
        var i = start + 2; // after R"
        var openParen = text.IndexOf('(', i);
        if (openParen < 0 || openParen - i > 16)
            return false;
        for (var k = i; k < openParen; k++)
        {
            if (char.IsWhiteSpace(text[k]) || text[k] is ')' or '\\')
                return false;
        }
        var closing = ")" + text.Substring(i, openParen - i) + "\"";
        var found = text.IndexOf(closing, openParen + 1, StringComparison.Ordinal);
        end = found >= 0 ? found + closing.Length : text.Length;
        return true;
    }

    private static bool TryScanRustCharLiteral(string text, int start, out int end)
    {
        end = start;
        var len = text.Length;
        var p = start + 1;
        if (p >= len || text[p] is '\r' or '\n')
            return false;

        if (text[p] == '\\')
        {
            p += 2;
            while (p < len && text[p] is not ('\'' or '\r' or '\n') && p - start <= 14)
                p++;
            if (p < len && text[p] == '\'')
            {
                end = p + 1;
                return true;
            }
            return false;
        }

        if (p + 1 < len && text[p + 1] == '\'')
        {
            end = p + 2;
            return true;
        }
        return false;
    }

    private static int ScanNumber(string text, int start)
    {
        var len = text.Length;
        var i = start;
        if (text[i] is '-' or '+')
            i++;

        if (i + 1 < len && text[i] == '0' && text[i + 1] is 'x' or 'X' or 'b' or 'B' or 'o' or 'O')
        {
            i += 2;
            while (i < len && (char.IsAsciiHexDigit(text[i]) || text[i] == '_'))
                i++;
        }
        else
        {
            while (i < len && (char.IsAsciiDigit(text[i]) || text[i] == '_'))
                i++;
            if (i + 1 < len && text[i] == '.' && char.IsAsciiDigit(text[i + 1]))
            {
                i++;
                while (i < len && (char.IsAsciiDigit(text[i]) || text[i] == '_'))
                    i++;
            }
            if (i < len && text[i] is 'e' or 'E')
            {
                var exp = i + 1;
                if (exp < len && text[exp] is '+' or '-')
                    exp++;
                if (exp < len && char.IsAsciiDigit(text[exp]))
                {
                    i = exp + 1;
                    while (i < len && (char.IsAsciiDigit(text[i]) || text[i] == '_'))
                        i++;
                }
            }
        }

        while (i < len && char.IsAsciiLetterOrDigit(text[i]))
            i++;
        return i;
    }

    private static int ScanIsoDateOrNumber(string text, int start, int lineEnd)
    {
        var end = Math.Min(lineEnd, ScanNumber(text, start));
        // Support TOML/YAML ISO-8601 dates like 2026-12-21T08:00:07Z
        if (end < lineEnd && text[end] == '-' && end - start == 4)
        {
            var p = end;
            while (p < lineEnd && (char.IsAsciiDigit(text[p]) || text[p] is '-' or ':' or 'T' or 't' or 'Z' or 'z' or '.' or '+'))
                p++;
            return p;
        }
        return end;
    }

    private static HashSet<string> GetKeywords(SyntaxLanguage language) => language switch
    {
        SyntaxLanguage.Swift => SwiftKeywords,
        SyntaxLanguage.CSharp => CSharpKeywords,
        SyntaxLanguage.Rust => RustKeywords,
        SyntaxLanguage.Go => GoKeywords,
        SyntaxLanguage.Python => PythonKeywords,
        SyntaxLanguage.JavaScriptTypeScript => JsTsKeywords,
        SyntaxLanguage.ShellPowerShell => ShellPsKeywords,
        SyntaxLanguage.Sql => SqlKeywords,
        SyntaxLanguage.CCpp => CCppKeywords,
        _ => EmptySet
    };

    private static HashSet<string> GetBuiltinTypes(SyntaxLanguage language) => language switch
    {
        SyntaxLanguage.CSharp => CSharpTypes,
        SyntaxLanguage.Rust => RustTypes,
        SyntaxLanguage.Go => GoTypes,
        SyntaxLanguage.Python => PythonTypes,
        SyntaxLanguage.JavaScriptTypeScript => JsTsTypes,
        SyntaxLanguage.Sql => SqlTypes,
        SyntaxLanguage.CCpp => CCppTypes,
        _ => EmptySet
    };

    private static readonly HashSet<string> EmptySet = [];

    private static readonly HashSet<string> SwiftKeywords =
    [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class",
        "continue", "convenience", "default", "defer", "deinit", "do", "else", "enum", "extension",
        "fallthrough", "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in",
        "init", "inout", "internal", "is", "lazy", "let", "mutating", "nil", "nonisolated", "open",
        "operator", "override", "private", "protocol", "public", "repeat", "required", "rethrows",
        "return", "Self", "self", "some", "static", "struct", "subscript", "super", "switch", "throw",
        "throws", "true", "try", "typealias", "unowned", "var", "weak", "where", "while"
    ];

    private static readonly HashSet<string> CSharpKeywords =
    [
        "abstract", "as", "async", "await", "base", "break", "case", "catch", "checked", "class",
        "const", "continue", "default", "delegate", "do", "else", "enum", "event", "explicit",
        "extern", "false", "file", "finally", "fixed", "for", "foreach", "goto", "if", "implicit",
        "in", "init", "interface", "internal", "is", "lock", "namespace", "new", "not", "null",
        "operator", "or", "out", "override", "params", "partial", "private", "protected", "public",
        "readonly", "record", "ref", "required", "return", "scoped", "sealed", "sizeof", "stackalloc",
        "static", "struct", "switch", "this", "throw", "true", "try", "typeof", "unchecked", "unsafe",
        "using", "var", "virtual", "volatile", "when", "where", "while", "with", "yield"
    ];

    private static readonly HashSet<string> CSharpTypes =
    [
        "bool", "byte", "char", "decimal", "double", "dynamic", "float", "int", "long", "nint",
        "nuint", "object", "sbyte", "short", "string", "uint", "ulong", "ushort", "void"
    ];

    private static readonly HashSet<string> RustKeywords =
    [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
        "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move",
        "mut", "pub", "ref", "return", "Self", "self", "static", "struct", "super", "trait", "true",
        "type", "unsafe", "use", "where", "while"
    ];

    private static readonly HashSet<string> RustTypes =
    [
        "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "str", "u8", "u16", "u32", "u64", "u128", "usize", "Box", "Option", "Result", "String", "Vec"
    ];

    private static readonly HashSet<string> GoKeywords =
    [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
        "false", "for", "func", "go", "goto", "if", "import", "interface", "map", "nil", "package",
        "range", "return", "select", "struct", "switch", "true", "type", "var"
    ];

    private static readonly HashSet<string> GoTypes =
    [
        "any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32", "float64",
        "int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8", "uint16",
        "uint32", "uint64", "uintptr"
    ];

    private static readonly HashSet<string> PythonKeywords =
    [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break", "case", "class",
        "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if",
        "import", "in", "is", "lambda", "match", "nonlocal", "not", "or", "pass", "raise", "return",
        "self", "try", "while", "with", "yield"
    ];

    private static readonly HashSet<string> PythonTypes =
    [
        "bool", "bytes", "dict", "float", "frozenset", "int", "list", "object", "set", "str", "tuple", "type"
    ];

    private static readonly HashSet<string> JsTsKeywords =
    [
        "abstract", "as", "async", "await", "break", "case", "catch", "class", "const", "continue",
        "debugger", "declare", "default", "delete", "do", "else", "enum", "export", "extends", "false",
        "finally", "for", "from", "function", "get", "if", "implements", "import", "in", "infer",
        "instanceof", "interface", "is", "keyof", "let", "module", "namespace", "new", "null", "of",
        "override", "private", "protected", "public", "readonly", "return", "satisfies", "set",
        "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined",
        "var", "void", "while", "yield"
    ];

    private static readonly HashSet<string> JsTsTypes =
    [
        "any", "bigint", "boolean", "never", "number", "object", "string", "symbol", "unknown"
    ];

    private static readonly HashSet<string> ShellPsKeywords = new(StringComparer.OrdinalIgnoreCase)
    {
        "begin", "break", "case", "catch", "class", "continue", "do", "done", "elif", "else", "end",
        "esac", "exit", "export", "false", "fi", "filter", "finally", "for", "foreach", "from",
        "function", "if", "in", "local", "param", "process", "readonly", "return", "select", "set",
        "shift", "source", "switch", "then", "throw", "trap", "true", "try", "unset", "until", "while"
    };

    private static readonly HashSet<string> SqlKeywords = new(StringComparer.OrdinalIgnoreCase)
    {
        "ADD", "ALL", "ALTER", "AND", "AS", "ASC", "BETWEEN", "BY", "CASCADE", "CASE", "CHECK",
        "COALESCE", "COMMIT", "CONFLICT", "CONSTRAINT", "CREATE", "CROSS", "CURRENT_TIMESTAMP",
        "DATABASE", "DEFAULT", "DELETE", "DESC", "DISTINCT", "DO", "DROP", "ELSE", "END", "EXISTS",
        " explain", "FALSE", "FOREIGN", "FROM", "FULL", "GROUP", "HAVING", "IF", "ILIKE", "IN",
        "INDEX", "INNER", "INSERT", "INTERSECT", "INTO", "IS", "JOIN", "KEY", "LEFT", "LIKE", "LIMIT",
        "NOT", "NOTHING", "NULL", "OFFSET", "ON", "OR", "ORDER", "OUTER", "OVER", "PARTITION",
        "PRIMARY", "REFERENCES", " replace", "RETURNING", "RIGHT", "ROLLBACK", "ROW", "SELECT", "SET",
        "TABLE", "THEN", "TRANSACTION", "TRIGGER", "TRUE", "TRUNCATE", "UNION", "UNIQUE", "UPDATE",
        "USING", "VALUES", "VIEW", "WHEN", "WHERE", "WINDOW", "WITH"
    };

    private static readonly HashSet<string> SqlTypes = new(StringComparer.OrdinalIgnoreCase)
    {
        "BIGINT", "BIGSERIAL", "BLOB", "BOOL", "BOOLEAN", "BYTEA", "CHAR", "DATE", "DATETIME",
        "DECIMAL", "DOUBLE", "FLOAT", "INT", "INTEGER", "INTERVAL", "JSON", "JSONB", "NUMERIC",
        "REAL", "SERIAL", "SMALLINT", "TEXT", "TIME", "TIMESTAMP", "TIMESTAMPTZ", "UUID", "VARCHAR"
    };

    private static readonly HashSet<string> CCppKeywords =
    [
        "alignas", "alignof", "asm", "break", "case", "catch", "class", "co_await", "co_return",
        "co_yield", "concept", "const", "const_cast", "consteval", "constexpr", "constinit",
        "continue", "decltype", "default", "delete", "do", "dynamic_cast", "else", "enum", "explicit",
        "export", "extern", "false", "final", "for", "friend", "goto", "if", "inline", "mutable",
        "namespace", "new", "noexcept", "NULL", "nullptr", "operator", "override", "private",
        "protected", "public", "register", "reinterpret_cast", "requires", "return", "sizeof",
        "static", "static_assert", "static_cast", "struct", "switch", "template", "this",
        "thread_local", "throw", "true", "try", "typedef", "typeid", "typename", "union", "using",
        "virtual", "volatile", "while"
    ];

    private static readonly HashSet<string> CCppTypes =
    [
        "auto", "bool", "char", "char8_t", "char16_t", "char32_t", "double", "float", "int",
        "int8_t", "int16_t", "int32_t", "int64_t", "intptr_t", "long", "ptrdiff_t", "short",
        "signed", "size_t", "ssize_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "uintptr_t",
        "unsigned", "void", "wchar_t"
    ];
}
