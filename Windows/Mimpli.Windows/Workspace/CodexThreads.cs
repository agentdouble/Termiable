using System.IO;
using System.Text.RegularExpressions;

namespace Mimpli.Windows.Workspace;

internal static partial class CodexThreads
{
    [GeneratedRegex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?=\\.jsonl$)", RegexOptions.IgnoreCase)]
    private static partial Regex ThreadName();

    internal static async Task<Guid?> Resolve(ExecutionLocation target, IReadOnlyList<SshConnection> connections, string prefix)
    {
        try
        {
            if (prefix.Length is < 24 or > 35 || prefix.Any(c => !char.IsAsciiHexDigit(c) && c != '-')) return null;
            IEnumerable<string> names;
            if (target.Kind == HostKind.Windows)
            {
                names = await Task.Run(() =>
                {
                    var home = Environment.GetEnvironmentVariable("CODEX_HOME");
                    if (string.IsNullOrEmpty(home) || !Path.IsPathFullyQualified(home))
                        home = Path.Combine(ExecutionLocation.Home.Directory, ".codex");
                    var directory = Path.Combine(home, "sessions");
                    return Directory.Exists(directory)
                        ? Directory.GetFiles(directory, "*.jsonl", new EnumerationOptions
                            { RecurseSubdirectories = true, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint })
                        : [];
                }).ConfigureAwait(false);
            }
            else
            {
                const string script = """
                    root="${CODEX_HOME:-$HOME/.codex}/sessions"
                    [ -d "$root" ] || exit 0
                    find "$root" -type f -name "*$1*.jsonl" -print0
                    """;
                names = CommandRunner.Decode(await CommandRunner.Run(target.Command(connections, "/bin/sh", "-c", script, "mimpli", prefix),
                    seconds: 4).ConfigureAwait(false)).Split('\0');
            }

            var ids = names.Select(name => ThreadName().Match(name).Value)
                .Where(value => value.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                .Select(Guid.Parse).Distinct().Take(2).ToArray();
            return ids.Length == 1 ? ids[0] : null;
        }
        catch (Exception error) when (error is IOException or TimeoutException or InvalidOperationException or
                                           UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            return null;
        }
    }
}
