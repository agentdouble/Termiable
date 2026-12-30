using System.Globalization;
using System.IO;
using System.Text.RegularExpressions;

namespace Termiable.Core.Execution;

public sealed record WslDistributionInfo(
    string Name,
    string State,
    int Version,
    bool IsDefault)
{
    public bool IsRunning => State.Equals("Running", StringComparison.OrdinalIgnoreCase);
    public bool IsWsl2 => Version == 2;
    public bool IsInternalDocker =>
        Name.Equals("docker-desktop", StringComparison.OrdinalIgnoreCase) ||
        Name.Equals("docker-desktop-data", StringComparison.OrdinalIgnoreCase);
}

/// <summary>
/// WSL 2 distribution detection, UTF-16LE output parsing, PATH bootstrap for CLI agents
/// (<c>agy</c>, <c>claude</c>, <c>codex</c>), and bidirectional Windows &lt;-&gt; WSL path translation.
/// </summary>
public static partial class WslEnvironment
{
    /// <summary>
    /// POSIX shell snippet exported before non-interactive WSL commands so CLI agents installed via
    /// <c>~/.local/bin</c>, npm global, volta, bun, cargo, nvm, or fnm are always discoverable.
    /// </summary>
    public const string WslPathExport =
        "export PATH=\"$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.opencode/bin:$HOME/.volta/bin:$HOME/.bun/bin:$HOME/.cargo/bin:/usr/local/bin:$PATH\"; " +
        "for _d in \"$HOME/.nvm/versions/node\"/*/bin \"$HOME/.local/share/fnm/node-versions\"/*/installation/bin; do " +
        "[ -d \"$_d\" ] && PATH=\"$_d:$PATH\"; done; export PATH; ";

    /// <summary>
    /// Parses output from <c>wsl.exe --list --verbose</c> (including English/French/localized headers,
    /// UTF-16LE NUL padding, default <c>*</c> marker, and distros with spaces or hyphens).
    /// </summary>
    public static IReadOnlyList<WslDistributionInfo> ParseVerboseList(string? rawOutput, bool includeInternalDocker = false)
    {
        if (string.IsNullOrWhiteSpace(rawOutput))
            return [];

        var cleaned = rawOutput.Replace("\0", "", StringComparison.Ordinal).TrimStart('\uFEFF');
        if (LooksLikeWslUnavailableMessage(cleaned))
            return [];

        var result = new List<WslDistributionInfo>();
        var lines = cleaned.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        foreach (var rawLine in lines)
        {
            var trimmed = rawLine.Trim();
            if (trimmed.Length == 0)
                continue;

            var isDefault = false;
            if (trimmed.StartsWith('*'))
            {
                isDefault = true;
                trimmed = trimmed[1..].TrimStart();
            }

            // Expected columns: <NAME>  <STATE>  <VERSION(1|2)>
            var match = VerboseRowRegex().Match(trimmed);
            if (!match.Success)
                continue;

            var name = match.Groups["name"].Value.Trim();
            var state = match.Groups["state"].Value.Trim();
            if (!int.TryParse(match.Groups["version"].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var version))
                continue;
            if (string.IsNullOrWhiteSpace(name) || version is < 1 or > 2)
                continue;

            var info = new WslDistributionInfo(name, state, version, isDefault);
            if (!includeInternalDocker && info.IsInternalDocker)
                continue;
            if (result.All(d => !d.Name.Equals(info.Name, StringComparison.OrdinalIgnoreCase)))
                result.Add(info);
        }

        // Put default distro first while preserving relative order for the rest.
        return result
            .OrderByDescending(static d => d.IsDefault)
            .ToArray();
    }

    /// <summary>
    /// Parses output from <c>wsl.exe --list --quiet</c>, ignoring error/install notices and internal Docker distros.
    /// </summary>
    public static IReadOnlyList<string> ParseQuietList(string? rawOutput, bool includeInternalDocker = false)
    {
        if (string.IsNullOrWhiteSpace(rawOutput))
            return [];

        var cleaned = rawOutput.Replace("\0", "", StringComparison.Ordinal).TrimStart('\uFEFF');
        if (LooksLikeWslUnavailableMessage(cleaned))
            return [];

        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var result = new List<string>();
        foreach (var rawLine in cleaned.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var name = rawLine.Trim().TrimStart('*').Trim();
            if (name.Length == 0 || name.Length > 80)
                continue;
            // Filter out localized error sentences or help URLs that wsl.exe prints on stdout when unconfigured.
            if (name.Contains("://", StringComparison.Ordinal) ||
                name.Contains("wsl.exe", StringComparison.OrdinalIgnoreCase) ||
                name.EndsWith('.') ||
                name.Count(static c => c == ' ') >= 4)
            {
                continue;
            }
            if (!includeInternalDocker &&
                (name.Equals("docker-desktop", StringComparison.OrdinalIgnoreCase) ||
                 name.Equals("docker-desktop-data", StringComparison.OrdinalIgnoreCase)))
            {
                continue;
            }
            if (seen.Add(name))
                result.Add(name);
        }

        return result;
    }

    private static bool LooksLikeWslUnavailableMessage(string text) =>
        text.Contains("aka.ms/wsl", StringComparison.OrdinalIgnoreCase) ||
        text.Contains("wsl.exe --install", StringComparison.OrdinalIgnoreCase) ||
        text.Contains("no installed distributions", StringComparison.OrdinalIgnoreCase) ||
        text.Contains("n'est pas installé", StringComparison.OrdinalIgnoreCase) ||
        text.Contains("aucune distribution installée", StringComparison.OrdinalIgnoreCase);

    [GeneratedRegex(@"^(?<name>.+?)\s{2,}(?<state>\S+)\s+(?<version>[12])$")]
    private static partial Regex VerboseRowRegex();
}

/// <summary>
/// Pure, cross-platform bidirectional path translation between Windows paths
/// (<c>C:\Users\...</c>, <c>\\wsl.localhost\Ubuntu\home\...</c>, <c>\\wsl$\Ubuntu\...</c>)
/// and WSL Linux paths (<c>/mnt/c/Users/...</c>, <c>/home/...</c>, <c>~/...</c>).
/// </summary>
public static class WslPaths
{
    /// <summary>Where WSL shows the Windows drives, unless <c>/etc/wsl.conf</c> moves them.</summary>
    public const string DefaultMountRoot = "/mnt";

    /// <summary>A folder of another computer (<c>\\server\share</c>), which WSL does not mount.</summary>
    public static bool IsNetworkPath(string? path)
    {
        var normalized = path?.Trim().Replace('/', '\\') ?? "";
        return normalized.StartsWith(@"\\", StringComparison.Ordinal)
               && !normalized.StartsWith(@"\\?\", StringComparison.Ordinal)
               && !TryParseWslUncPath(path, out _, out _);
    }

    public static bool TryParseWslUncPath(string? path, out string distribution, out string linuxPath)
    {
        distribution = "";
        linuxPath = "";
        if (string.IsNullOrWhiteSpace(path))
            return false;

        var normalized = path.Trim().Replace('/', '\\');
        string remainder;
        if (normalized.StartsWith(@"\\wsl.localhost\", StringComparison.OrdinalIgnoreCase))
            remainder = normalized[@"\\wsl.localhost\".Length..];
        else if (normalized.StartsWith(@"\\wsl$\", StringComparison.OrdinalIgnoreCase))
            remainder = normalized[@"\\wsl$\".Length..];
        else
            return false;

        var sepIdx = remainder.IndexOf('\\');
        if (sepIdx < 0)
        {
            if (remainder.Length == 0)
                return false;
            distribution = remainder;
            linuxPath = "/";
            return true;
        }

        distribution = remainder[..sepIdx];
        if (string.IsNullOrWhiteSpace(distribution))
            return false;

        var sub = remainder[(sepIdx + 1)..].Replace('\\', '/').TrimStart('/');
        linuxPath = sub.Length == 0 ? "/" : "/" + sub.TrimEnd('/');
        return true;
    }

    public static bool TryParseDrivePath(string? path, out char driveLetter, out string remainder)
    {
        driveLetter = '\0';
        remainder = "";
        if (string.IsNullOrWhiteSpace(path))
            return false;

        var trimmed = path.Trim();
        // Long paths: \\?\C:\…
        if (trimmed.StartsWith(@"\\?\", StringComparison.Ordinal))
            trimmed = trimmed[4..];
        if (trimmed.Length < 2 || !char.IsAsciiLetter(trimmed[0]) || trimmed[1] != ':')
            return false;

        if (trimmed.Length == 2)
        {
            driveLetter = char.ToLowerInvariant(trimmed[0]);
            remainder = "";
            return true;
        }

        if (trimmed[2] is not ('\\' or '/'))
            return false;

        driveLetter = char.ToLowerInvariant(trimmed[0]);
        remainder = trimmed[3..].Replace('\\', '/').TrimEnd('/');
        return true;
    }

    /// <summary>
    /// Converts a Windows drive path (<c>C:\foo\bar</c>), WSL UNC path (<c>\\wsl.localhost\Ubuntu\home\u</c>),
    /// or POSIX path (<c>/home/u</c>, <c>~/proj</c>) into a clean WSL Linux path.
    /// </summary>
    /// <param name="mountRoot">The folder holding the drives; empty when they are at the root (<c>/c</c>).</param>
    public static string ToWslPath(string? path, string mountRoot = DefaultMountRoot)
    {
        if (string.IsNullOrWhiteSpace(path))
            return "~";

        var trimmed = path.Trim();
        if (trimmed == "~")
            return "~";
        if (trimmed.StartsWith("~/", StringComparison.Ordinal) || trimmed.StartsWith("~\\", StringComparison.Ordinal))
        {
            var rest = trimmed[2..].Replace('\\', '/').TrimEnd('/');
            return rest.Length == 0 ? "~" : "~/" + rest;
        }

        if (TryParseWslUncPath(trimmed, out _, out var uncLinux))
            return uncLinux;

        if (TryParseDrivePath(trimmed, out var drive, out var driveRest))
            return driveRest.Length == 0 ? $"{mountRoot}/{drive}" : $"{mountRoot}/{drive}/{driveRest}";

        var posix = trimmed.Replace('\\', '/');
        if (posix.Length > 1)
            posix = posix.TrimEnd('/');
        return posix;
    }

    /// <summary>
    /// Converts a WSL Linux path into a native Windows path for Explorer or Win32 tools:
    /// <list type="bullet">
    ///   <item><c>/mnt/c/Users/foo</c> -&gt; <c>C:\Users\foo</c></item>
    ///   <item><c>/home/foo/app</c> -&gt; <c>\\wsl.localhost\&lt;distro&gt;\home\foo\app</c></item>
    ///   <item><c>C:\Users\foo</c> -&gt; <c>C:\Users\foo</c></item>
    ///   <item><c>~</c> / <c>~/...</c> -&gt; <c>null</c> (requires live WSL <c>$HOME</c> resolution)</item>
    /// </list>
    /// </summary>
    public static string? ToWindowsPath(string? path, string? distribution = null)
    {
        if (string.IsNullOrWhiteSpace(path))
            return null;

        var trimmed = path.Trim();
        if (trimmed == "~" || trimmed.StartsWith("~/", StringComparison.Ordinal) || trimmed.StartsWith("~\\", StringComparison.Ordinal))
            return null;

        if (TryParseDrivePath(trimmed, out var drive, out var rest))
        {
            var upperDrive = char.ToUpperInvariant(drive);
            return rest.Length == 0
                ? $"{upperDrive}:\\"
                : $"{upperDrive}:\\{rest.Replace('/', '\\')}";
        }

        if (trimmed.StartsWith(@"\\", StringComparison.Ordinal) || trimmed.StartsWith("//", StringComparison.Ordinal))
            return trimmed.Replace('/', '\\');

        var posix = trimmed.Replace('\\', '/');
        if (posix.StartsWith("/mnt/", StringComparison.OrdinalIgnoreCase) &&
            posix.Length >= 6 &&
            char.IsAsciiLetter(posix[5]) &&
            (posix.Length == 6 || posix[6] == '/'))
        {
            var letter = char.ToUpperInvariant(posix[5]);
            var tail = posix.Length > 7 ? posix[7..].Replace('/', '\\').TrimEnd('\\') : "";
            return tail.Length == 0 ? $"{letter}:\\" : $"{letter}:\\{tail}";
        }

        if (posix.StartsWith('/') && !string.IsNullOrWhiteSpace(distribution))
        {
            var cleanDistro = distribution.Trim();
            var rel = posix.TrimStart('/').Replace('/', '\\').TrimEnd('\\');
            return rel.Length == 0
                ? $@"\\wsl.localhost\{cleanDistro}"
                : $@"\\wsl.localhost\{cleanDistro}\{rel}";
        }

        return null;
    }

    /// <summary>
    /// Normalizes a directory for WSL execution, accepting Linux paths, <c>~</c>, Windows drive paths,
    /// and WSL UNC paths. Throws if the resulting path is not a valid Linux absolute or home path.
    /// </summary>
    public static string ResolveWslDirectory(string? rawDirectory)
    {
        if (string.IsNullOrWhiteSpace(rawDirectory))
            return "~";
        if (rawDirectory.Any(char.IsControl))
            throw new InvalidOperationException("Enter a valid WSL directory path.");

        var converted = ToWslPath(rawDirectory);
        if (converted != "~" && !converted.StartsWith("~/", StringComparison.Ordinal) && !converted.StartsWith('/'))
            throw new InvalidOperationException("Enter an absolute Linux path or a Windows path (e.g. /home/user, ~/Projects, or C:\\Projects).");
        return converted;
    }
}
