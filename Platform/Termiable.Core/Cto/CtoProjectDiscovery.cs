using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;

namespace Termiable.Core.Cto;

public sealed record CtoLocalProjectCandidate(
    string Name,
    string Path,
    DateTimeOffset ModifiedAt,
    bool IsGitRepo);

public sealed record CtoGitHubRepoCandidate(
    string Name,
    string FullName,
    string Url,
    string? Description,
    bool IsPrivate,
    string? UpdatedAt);

public sealed record CtoGitHubRepoSpec(string Owner, string Repo)
{
    public string FullName => $"{Owner}/{Repo}";
    public string HttpsUrl => $"https://github.com/{Owner}/{Repo}.git";
}

/// <summary>
/// Discovers local project folders and GitHub repositories, and clones GitHub repositories safely.
/// Mirrors <c>Sources/Termia/CTOProjectDiscovery.swift</c>.
/// </summary>
public static class CtoProjectDiscovery
{
    private static readonly HashSet<string> IgnoredDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        ".git", ".svn", ".hg", "node_modules", ".build", "dist", "build",
        "DerivedData", "__pycache__", ".venv", "venv", ".next", ".nuxt",
        ".turbo", "Pods", "target", "Library", ".Trash", ".cache", "Caches",
        "bin", "obj"
    };

    private static readonly HashSet<string> SkippedBundleExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".app", ".xcodeproj", ".xcworkspace", ".playground", ".framework",
        ".bundle", ".kext", ".plugin", ".pkg", ".photoslibrary", ".musiclibrary"
    };

    public static IReadOnlyList<string> DefaultLocalSearchRoots(string? projectsRoot, string? lastParent = null)
    {
        string?[] candidates =
        [
            projectsRoot,
            lastParent,
            "~/Projects",
            "~/Projets",
            "~/Pilotage",
            "~/Documents",
            "~/Developer",
            "~/Code",
            "~/Workspace",
            "~/src"
        ];

        var comparer = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        var seen = new HashSet<string>(comparer);
        var result = new List<string>();
        foreach (var raw in candidates)
        {
            if (string.IsNullOrWhiteSpace(raw)) continue;
            try
            {
                var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(raw.Trim())));
                if (Directory.Exists(full) && seen.Add(full))
                    result.Add(full);
            }
            catch
            {
                // Ignore invalid paths.
            }
        }
        return result;
    }

    public static IReadOnlyList<CtoLocalProjectCandidate> SearchLocal(
        string? rawQuery,
        IReadOnlyList<string> roots,
        int limit = 25,
        int maxDepth = 2,
        int maxVisited = 1500)
    {
        var clampedLimit = Math.Clamp(limit, 1, 100);
        var normalizedQuery = Normalize(rawQuery ?? "");
        var tokens = normalizedQuery.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        var comparer = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        var seenPaths = new HashSet<string>(comparer);
        var candidates = new List<(CtoLocalProjectCandidate Candidate, int Rank)>();
        var visited = 0;

        void ScanDirectory(string dirPath, int depth)
        {
            if (depth > maxDepth || visited >= maxVisited)
                return;

            IEnumerable<DirectoryInfo> subdirs;
            try
            {
                subdirs = new DirectoryInfo(dirPath).EnumerateDirectories("*", new EnumerationOptions
                {
                    IgnoreInaccessible = true,
                    RecurseSubdirectories = false,
                    ReturnSpecialDirectories = false,
                    AttributesToSkip = FileAttributes.Hidden | FileAttributes.System
                });
            }
            catch
            {
                return;
            }

            foreach (var item in subdirs)
            {
                if (visited >= maxVisited) break;
                var name = item.Name;
                if (name.StartsWith('.') || IgnoredDirectories.Contains(name))
                    continue;
                var ext = Path.GetExtension(name);
                if (!string.IsNullOrEmpty(ext) && SkippedBundleExtensions.Contains(ext))
                    continue;

                visited++;
                var canonical = Path.TrimEndingDirectorySeparator(item.FullName);
                if (!seenPaths.Add(canonical))
                    continue;

                var gitPath = Path.Combine(canonical, ".git");
                var isGitRepo = Directory.Exists(gitPath) || File.Exists(gitPath);
                DateTimeOffset modifiedAt;
                try { modifiedAt = new DateTimeOffset(item.LastWriteTimeUtc, TimeSpan.Zero); }
                catch { modifiedAt = DateTimeOffset.MinValue; }

                if (MatchRank(name, canonical, normalizedQuery, tokens) is int rank)
                {
                    candidates.Add((new CtoLocalProjectCandidate(name, canonical, modifiedAt, isGitRepo), rank));
                }

                if (!isGitRepo && depth < maxDepth)
                    ScanDirectory(canonical, depth + 1);
            }
        }

        foreach (var rawRoot in roots)
        {
            if (string.IsNullOrWhiteSpace(rawRoot)) continue;
            try
            {
                var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(rawRoot.Trim())));
                if (Directory.Exists(full))
                    ScanDirectory(full, depth: 1);
            }
            catch
            {
                // Ignore inaccessible root.
            }
        }

        return candidates
            .OrderBy(static x => x.Rank)
            .ThenByDescending(static x => x.Candidate.IsGitRepo)
            .ThenByDescending(static x => x.Candidate.ModifiedAt)
            .ThenBy(static x => x.Candidate.Name, StringComparer.OrdinalIgnoreCase)
            .Take(clampedLimit)
            .Select(static x => x.Candidate)
            .ToArray();
    }

    /// <summary>
    /// Parses <c>owner/repo</c>, <c>https://github.com/owner/repo[.git]</c>, or <c>git@github.com:owner/repo[.git]</c>.
    /// </summary>
    public static CtoGitHubRepoSpec ParseGitHubSpec(string raw)
    {
        var trimmed = (raw ?? "").Trim();
        if (trimmed.Length == 0)
            throw new InvalidOperationException("Précise un dépôt GitHub au format owner/repo ou une URL GitHub.");

        var pathPart = trimmed;
        string[] prefixes =
        [
            "https://github.com/",
            "http://github.com/",
            "ssh://git@github.com/",
            "git@github.com:",
            "github.com/"
        ];
        foreach (var prefix in prefixes)
        {
            if (pathPart.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                pathPart = pathPart[prefix.Length..];
                break;
            }
        }

        pathPart = pathPart.TrimEnd('/');
        if (pathPart.EndsWith(".git", StringComparison.OrdinalIgnoreCase))
            pathPart = pathPart[..^4];

        var parts = pathPart.Split('/', StringSplitOptions.None);
        if (parts.Length != 2)
            throw new InvalidOperationException($"Format de dépôt GitHub invalide : « {trimmed} ». Attendu : owner/repo ou URL GitHub.");

        var owner = parts[0];
        var repo = parts[1];
        if (!IsValidGitHubIdentifier(owner) || !IsValidGitHubIdentifier(repo))
            throw new InvalidOperationException($"Nom de dépôt GitHub invalide : « {trimmed} ».");

        return new CtoGitHubRepoSpec(owner, repo);
    }

    public static string? LocateGhExecutable()
    {
        if (Executable.TryFind("gh") is { } found)
            return found;
        if (!OperatingSystem.IsWindows())
        {
            foreach (var candidate in new[] { "/usr/bin/gh", "/usr/local/bin/gh", "/opt/homebrew/bin/gh" })
            {
                if (File.Exists(candidate))
                    return candidate;
            }
        }
        return null;
    }

    public static async Task<IReadOnlyList<CtoGitHubRepoCandidate>> SearchGitHubAsync(
        string? rawQuery,
        int limit = 20,
        string? ghExecutable = null,
        CancellationToken cancellation = default)
    {
        var gh = ghExecutable ?? LocateGhExecutable()
            ?? throw new InvalidOperationException("CLI GitHub (`gh`) introuvable. Installe `gh` ou connecte-le avec `gh auth login`.");

        var clampedLimit = Math.Clamp(limit, 1, 100);
        var trimmedQuery = (rawQuery ?? "").Trim();
        var normalizedQuery = Normalize(trimmedQuery);
        var queryTokens = normalizedQuery.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);

        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var results = new List<CtoGitHubRepoCandidate>();

        void AppendUnique(IEnumerable<CtoGitHubRepoCandidate> list)
        {
            foreach (var item in list)
            {
                if (seen.Add(item.FullName))
                    results.Add(item);
            }
        }

        var listLimit = trimmedQuery.Length == 0 ? clampedLimit : 100;
        var listRes = await CommandRunner.Execute(
            new ConsoleCommand(gh, ["repo", "list", "--limit", listLimit.ToString(CultureInfo.InvariantCulture), "--json", "nameWithOwner,name,description,url,updatedAt,isPrivate"]),
            seconds: 12,
            cancellation: cancellation).ConfigureAwait(false);

        string? listError = null;
        if (listRes.ExitCode == 0)
        {
            var parsed = ParseGitHubRepoJson(listRes.Stdout);
            if (queryTokens.Length == 0)
            {
                AppendUnique(parsed);
            }
            else
            {
                AppendUnique(parsed.Where(repo =>
                {
                    var haystack = Normalize($"{repo.FullName} {repo.Name} {repo.Description ?? ""}");
                    return queryTokens.All(tok => haystack.Contains(tok, StringComparison.Ordinal));
                }));
            }
        }
        else
        {
            var err = listRes.StderrText.Trim();
            listError = err.Length > 0 ? err : $"gh repo list a échoué (code {listRes.ExitCode}).";
        }

        if (trimmedQuery.Length > 0 && results.Count < clampedLimit)
        {
            var searchRes = await CommandRunner.Execute(
                new ConsoleCommand(gh, ["search", "repos", trimmedQuery, "--limit", clampedLimit.ToString(CultureInfo.InvariantCulture), "--json", "fullName,name,description,url,updatedAt,isPrivate"]),
                seconds: 12,
                cancellation: cancellation).ConfigureAwait(false);

            if (searchRes.ExitCode == 0)
            {
                AppendUnique(ParseGitHubRepoJson(searchRes.Stdout));
            }
            else if (results.Count == 0)
            {
                var err = searchRes.StderrText.Trim();
                throw new InvalidOperationException(listError ?? (err.Length > 0 ? err : $"gh search repos a échoué (code {searchRes.ExitCode})."));
            }
        }
        else if (results.Count == 0 && listError is not null)
        {
            throw new InvalidOperationException(listError);
        }

        return results.Take(clampedLimit).ToArray();
    }

    public static async Task CloneGitHubAsync(
        CtoGitHubRepoSpec spec,
        string destinationDirectory,
        string? ghExecutable = null,
        CancellationToken cancellation = default)
    {
        var gh = ghExecutable ?? LocateGhExecutable();
        ConsoleCommand cmd = gh is not null
            ? new ConsoleCommand(gh, ["repo", "clone", spec.FullName, destinationDirectory])
            : new ConsoleCommand(Executable.Find("git"), ["clone", spec.HttpsUrl, destinationDirectory]);

        var res = await CommandRunner.Execute(cmd, seconds: 120, cancellation: cancellation).ConfigureAwait(false);
        if (res.ExitCode != 0)
        {
            try
            {
                if (Directory.Exists(destinationDirectory))
                    Directory.Delete(destinationDirectory, recursive: true);
            }
            catch { }

            var stderr = res.StderrText.Trim();
            var stdout = res.StdoutText.Trim();
            var detail = stderr.Length > 0 ? stderr : (stdout.Length > 0 ? stdout : $"code {res.ExitCode}");
            throw new InvalidOperationException($"Impossible de cloner {spec.FullName} : {detail}");
        }
    }

    public static IReadOnlyList<CtoGitHubRepoCandidate> ParseGitHubRepoJson(byte[] utf8Json)
    {
        if (utf8Json.Length == 0)
            return [];
        try
        {
            using var doc = JsonDocument.Parse(utf8Json);
            if (doc.RootElement.ValueKind != JsonValueKind.Array)
                return [];

            var list = new List<CtoGitHubRepoCandidate>();
            foreach (var entry in doc.RootElement.EnumerateArray())
            {
                if (entry.ValueKind != JsonValueKind.Object) continue;
                var fullName = GetStr(entry, "nameWithOwner") ?? GetStr(entry, "fullName");
                if (string.IsNullOrWhiteSpace(fullName)) continue;

                var fallbackName = fullName.Split('/').LastOrDefault() ?? fullName;
                var name = GetStr(entry, "name");
                if (string.IsNullOrWhiteSpace(name)) name = fallbackName;

                var url = GetStr(entry, "url") ?? $"https://github.com/{fullName}";
                var desc = GetStr(entry, "description");
                if (string.IsNullOrWhiteSpace(desc)) desc = null;
                var isPrivate = entry.TryGetProperty("isPrivate", out var priv) && priv.ValueKind == JsonValueKind.True;
                var updatedAt = GetStr(entry, "updatedAt");
                list.Add(new CtoGitHubRepoCandidate(name, fullName, url, desc, isPrivate, updatedAt));
            }
            return list;
        }
        catch
        {
            return [];
        }
    }

    private static string? GetStr(JsonElement el, string key) =>
        el.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    private static bool IsValidGitHubIdentifier(string value)
    {
        if (string.IsNullOrEmpty(value) || value is "." or ".." || value.StartsWith('-'))
            return false;
        foreach (var ch in value)
        {
            if (!(char.IsAsciiLetterOrDigit(ch) || ch is '.' or '_' or '-'))
                return false;
        }
        return true;
    }

    private static string Normalize(string text)
    {
        var formD = text.Trim().Normalize(NormalizationForm.FormD);
        var sb = new StringBuilder(formD.Length);
        foreach (var ch in formD)
        {
            if (CharUnicodeInfo.GetUnicodeCategory(ch) != UnicodeCategory.NonSpacingMark)
                sb.Append(char.ToLowerInvariant(ch));
        }
        return sb.ToString().Normalize(NormalizationForm.FormC);
    }

    private static int? MatchRank(string name, string fullPath, string fullQuery, string[] tokens)
    {
        if (tokens.Length == 0) return 3;
        var normName = Normalize(name);
        var normPath = Normalize(fullPath);
        if (!tokens.All(tok => normName.Contains(tok, StringComparison.Ordinal) || normPath.Contains(tok, StringComparison.Ordinal)))
            return null;
        if (normName == fullQuery) return 0;
        if (normName.StartsWith(fullQuery, StringComparison.Ordinal)) return 1;
        if (tokens.All(tok => normName.Contains(tok, StringComparison.Ordinal))) return 2;
        return 3;
    }
}
