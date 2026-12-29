using System.IO;
using System.Text.Json;
using System.Text.RegularExpressions;
using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.Cto;

public sealed record CtoWorkerExtractedArtifacts(
    IReadOnlyList<CtoWorkerLink> Links,
    IReadOnlyList<CtoWorkerScreenshot> Screenshots)
{
    public bool IsEmpty => Links.Count == 0 && Screenshots.Count == 0;
}

/// <summary>
/// Extracts clickable proof links (web URLs, PR/commit links, .exe/.msi/.app/.html/.pdf deliverables)
/// and local screenshot paths (.png/.jpg/.jpeg/.webp) from a CTO worker's report.
/// </summary>
public static partial class CtoWorkerArtifactsExtractor
{
    public const int MaxLinks = 8;
    public const int MaxScreenshots = 6;

    private static readonly HashSet<string> ScreenshotExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".png", ".jpg", ".jpeg", ".webp"
    };

    private static readonly HashSet<string> RelevantLocalExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".exe", ".msi", ".msix", ".app", ".dmg", ".pkg", ".html", ".htm", ".pdf",
        ".mp4", ".mov", ".webm", ".svg", ".zip", ".apk", ".ipa", ".csv", ".xlsx", ".docx", ".pptx"
    };

    public static CtoWorkerExtractedArtifacts Extract(
        string? text,
        string? workingDirectory = null,
        Func<string, bool>? fileExists = null)
    {
        if (string.IsNullOrWhiteSpace(text))
            return new([], []);

        fileExists ??= static p => File.Exists(p) || Directory.Exists(p);

        var links = new List<CtoWorkerLink>();
        var shots = new List<CtoWorkerScreenshot>();

        // 1. Structured ```cto-artifacts``` or ```cto-proof``` JSON blocks
        foreach (Match match in StructuredBlockRegex().Matches(text))
        {
            var body = match.Groups[1].Value.Trim();
            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind != JsonValueKind.Object) continue;

                if (doc.RootElement.TryGetProperty("links", out var linksEl) && linksEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in linksEl.EnumerateArray())
                    {
                        if (item.ValueKind == JsonValueKind.String)
                            TryAddTarget(item.GetString(), null, workingDirectory, fileExists, links, shots);
                        else if (item.ValueKind == JsonValueKind.Object)
                        {
                            var rawTarget = GetStr(item, "url") ?? GetStr(item, "target") ?? GetStr(item, "path");
                            var title = GetStr(item, "title") ?? GetStr(item, "label");
                            TryAddTarget(rawTarget, title, workingDirectory, fileExists, links, shots);
                        }
                    }
                }

                if (doc.RootElement.TryGetProperty("screenshots", out var shotsEl) && shotsEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in shotsEl.EnumerateArray())
                    {
                        var rawPath = item.ValueKind == JsonValueKind.String
                            ? item.GetString()
                            : (item.ValueKind == JsonValueKind.Object ? GetStr(item, "path") ?? GetStr(item, "file") : null);
                        var title = item.ValueKind == JsonValueKind.Object ? GetStr(item, "title") ?? GetStr(item, "label") : null;
                        if (ResolveLocalPath(rawPath, workingDirectory, fileExists) is { } resolved && IsScreenshot(resolved))
                            shots.Add(new CtoWorkerScreenshot { Path = resolved, Title = CleanTitle(title) });
                    }
                }
            }
            catch
            {
                // Ignore malformed structured blocks.
            }
        }

        // 2. Strip fenced code blocks before scanning prose
        var prose = FencedBlockRegex().Replace(text, "\n");

        // 3. Markdown images: ![alt](path)
        prose = MarkdownImageRegex().Replace(prose, m =>
        {
            var alt = m.Groups[1].Value;
            var dest = m.Groups[2].Value.Trim().Trim('<', '>');
            if (ResolveLocalPath(dest, workingDirectory, fileExists) is { } resolved && IsScreenshot(resolved))
                shots.Add(new CtoWorkerScreenshot { Path = resolved, Title = CleanTitle(alt) });
            return " ";
        });

        // 4. Markdown links: [label](dest)
        prose = MarkdownLinkRegex().Replace(prose, m =>
        {
            var label = m.Groups[1].Value;
            var dest = m.Groups[2].Value.Trim().Trim('<', '>');
            TryAddTarget(dest, label, workingDirectory, fileExists, links, shots, requireRelevantLocal: true);
            return " ";
        });

        // 5. Bare web URLs
        foreach (Match m in BareWebUrlRegex().Matches(prose))
        {
            var raw = m.Value.TrimEnd('.', ',', ';', ':', '!', '?', ')', ']', '}', '\'', '"', '`');
            if (TryValidWebUri(raw, out var uri))
                links.Add(new CtoWorkerLink { Title = DefaultTitle(uri), Target = uri.AbsoluteUri });
        }

        // 6. Backticked spans and Windows/POSIX paths for screenshots & deliverables
        foreach (Match m in BacktickRegex().Matches(prose))
            TryAddTarget(m.Groups[1].Value, null, workingDirectory, fileExists, links, shots, requireRelevantLocal: true);

        foreach (Match m in WindowsPathRegex().Matches(prose))
            TryAddTarget(m.Value, null, workingDirectory, fileExists, links, shots, requireRelevantLocal: true);

        foreach (Match m in PosixPathRegex().Matches(prose))
            TryAddTarget(m.Value, null, workingDirectory, fileExists, links, shots, requireRelevantLocal: true);

        return new CtoWorkerExtractedArtifacts(DeduplicateLinks(links), DeduplicateScreenshots(shots));
    }

    public static List<CtoWorkerLink> DeduplicateLinks(IEnumerable<CtoWorkerLink> input)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var result = new List<CtoWorkerLink>();
        foreach (var item in input)
        {
            if (result.Count >= MaxLinks) break;
            var key = item.Target.Trim().TrimEnd('/');
            if (key.Length == 0 || !seen.Add(key)) continue;
            result.Add(item);
        }
        return result;
    }

    public static List<CtoWorkerScreenshot> DeduplicateScreenshots(IEnumerable<CtoWorkerScreenshot> input)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var result = new List<CtoWorkerScreenshot>();
        foreach (var item in input)
        {
            if (result.Count >= MaxScreenshots) break;
            var key = item.Path.Trim();
            if (key.Length == 0 || !seen.Add(key)) continue;
            result.Add(item);
        }
        return result;
    }

    private static void TryAddTarget(
        string? rawTarget,
        string? rawTitle,
        string? workingDirectory,
        Func<string, bool> fileExists,
        List<CtoWorkerLink> links,
        List<CtoWorkerScreenshot> shots,
        bool requireRelevantLocal = false)
    {
        if (string.IsNullOrWhiteSpace(rawTarget)) return;
        var cleaned = rawTarget.Trim().Trim('<', '>', '"', '\'', '`')
            .TrimEnd('.', ',', ';', ':', '!', '?', ')', ']');
        if (cleaned.Length == 0) return;

        if (TryValidWebUri(cleaned, out var webUri))
        {
            links.Add(new CtoWorkerLink
            {
                Title = CleanTitle(rawTitle) ?? DefaultTitle(webUri),
                Target = webUri.AbsoluteUri
            });
            return;
        }

        if (ResolveLocalPath(cleaned, workingDirectory, fileExists) is { } localPath)
        {
            if (IsScreenshot(localPath))
            {
                shots.Add(new CtoWorkerScreenshot { Path = localPath, Title = CleanTitle(rawTitle) });
            }
            else if (!requireRelevantLocal || IsRelevantLocal(localPath))
            {
                links.Add(new CtoWorkerLink
                {
                    Title = CleanTitle(rawTitle) ?? Truncate(Path.GetFileName(localPath)),
                    Target = localPath
                });
            }
        }
    }

    private static string? ResolveLocalPath(string? raw, string? workingDirectory, Func<string, bool> fileExists)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var value = raw.Trim().Trim('<', '>', '"', '\'', '`');
        if (value.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
            value.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        if (value.StartsWith("file://", StringComparison.OrdinalIgnoreCase) &&
            Uri.TryCreate(value, UriKind.Absolute, out var fileUri) && fileUri.IsFile)
        {
            value = fileUri.LocalPath;
        }

        var hashIdx = value.IndexOf('#');
        if (hashIdx > 0) value = value[..hashIdx];
        if (value.Length == 0) return null;

        try
        {
            string candidate;
            if (WindowsRemoteShell.LooksLikeWindowsPath(value) || value.StartsWith('/') || value.StartsWith("~/"))
            {
                candidate = AppChannel.ExpandHome(value);
                if (OperatingSystem.IsWindows() && WindowsRemoteShell.LooksLikeWindowsPath(candidate))
                    candidate = Path.GetFullPath(candidate);
            }
            else if (!string.IsNullOrWhiteSpace(workingDirectory))
            {
                candidate = Path.GetFullPath(Path.Combine(AppChannel.ExpandHome(workingDirectory), value));
            }
            else
            {
                return null;
            }

            return fileExists(candidate) ? candidate : null;
        }
        catch
        {
            return null;
        }
    }

    private static bool TryValidWebUri(string raw, out Uri uri)
    {
        if (Uri.TryCreate(raw, UriKind.Absolute, out uri!) &&
            (uri.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase) ||
             uri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)) &&
            !string.IsNullOrWhiteSpace(uri.Host) &&
            !uri.Host.Contains("...", StringComparison.Ordinal) &&
            !uri.Host.Contains('<') && !uri.Host.Contains('>'))
        {
            return true;
        }
        uri = null!;
        return false;
    }

    private static bool IsScreenshot(string path) =>
        ScreenshotExtensions.Contains(Path.GetExtension(path));

    private static bool IsRelevantLocal(string path) =>
        RelevantLocalExtensions.Contains(Path.GetExtension(path));

    private static string? GetStr(JsonElement el, string name) =>
        el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static string? CleanTitle(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var clean = raw.Replace("**", "").Replace("__", "").Replace("`", "").Trim();
        return clean.Length == 0 ? null : Truncate(clean);
    }

    private static string DefaultTitle(Uri uri)
    {
        var host = uri.Host.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ? uri.Host[4..] : uri.Host;
        var segs = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (host.Contains("github.com", StringComparison.OrdinalIgnoreCase) ||
            host.Contains("gitlab.com", StringComparison.OrdinalIgnoreCase))
        {
            var prIdx = Array.IndexOf(segs, "pull");
            if (prIdx >= 0 && prIdx + 1 < segs.Length) return $"PR #{segs[prIdx + 1]}";
            var mrIdx = Array.IndexOf(segs, "merge_requests");
            if (mrIdx >= 0 && mrIdx + 1 < segs.Length) return $"MR !{segs[mrIdx + 1]}";
            var cIdx = Array.IndexOf(segs, "commit");
            if (cIdx >= 0 && cIdx + 1 < segs.Length) return $"Commit {segs[cIdx + 1][..Math.Min(7, segs[cIdx + 1].Length)]}";
        }
        var label = uri.IsDefaultPort ? host : $"{host}:{uri.Port}";
        if (!string.IsNullOrEmpty(uri.AbsolutePath) && uri.AbsolutePath != "/")
            label += uri.AbsolutePath;
        return Truncate(label);
    }

    private static string Truncate(string value, int max = 34) =>
        value.Length <= max ? value : value[..(max - 1)] + "…";

    [GeneratedRegex(@"```cto-(?:artifacts|proof)\s*\r?\n([\s\S]*?)```", RegexOptions.IgnoreCase)]
    private static partial Regex StructuredBlockRegex();

    [GeneratedRegex(@"```[^\r\n]*\r?\n[\s\S]*?```|~~~[^\r\n]*\r?\n[\s\S]*?~~~")]
    private static partial Regex FencedBlockRegex();

    [GeneratedRegex(@"!\[([^\]]*)\]\(([^)\r\n]+)\)")]
    private static partial Regex MarkdownImageRegex();

    [GeneratedRegex(@"(?<!\!)\[([^\]]+)\]\(([^)\r\n]+)\)")]
    private static partial Regex MarkdownLinkRegex();

    [GeneratedRegex(@"https?://[^\s<>""'`\]]+")]
    private static partial Regex BareWebUrlRegex();

    [GeneratedRegex(@"`([^`\r\n]+)`")]
    private static partial Regex BacktickRegex();

    [GeneratedRegex(@"[A-Za-z]:\\[^\s<>""'`\r\n|*?]+\.(?:png|jpg|jpeg|webp|exe|msi|html|pdf|zip)", RegexOptions.IgnoreCase)]
    private static partial Regex WindowsPathRegex();

    [GeneratedRegex(@"(?:/|~/)[A-Za-z0-9._/\-]+\.(?:png|jpg|jpeg|webp|app|html|pdf|zip)", RegexOptions.IgnoreCase)]
    private static partial Regex PosixPathRegex();
}
