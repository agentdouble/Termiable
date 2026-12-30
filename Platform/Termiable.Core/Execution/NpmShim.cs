using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Termiable.Core.Execution;

/// <summary>
/// The <c>.cmd</c> files npm writes for the CLIs it installs on Windows. Starting the program they point to
/// keeps <c>cmd.exe</c> away from the arguments, where it would mangle line breaks, <c>&amp;</c>, <c>|</c> and <c>%</c>.
/// </summary>
public static partial class NpmShim
{
    /// <summary>What <paramref name="executable"/> really runs; itself when it is not such a file.</summary>
    public static (string Executable, IReadOnlyList<string> Arguments) Resolve(string executable, IReadOnlyList<string> arguments)
    {
        if (!OperatingSystem.IsWindows() || !IsBatch(executable))
            return (executable, arguments);
        try
        {
            var directory = Path.GetDirectoryName(executable) ?? "";
            if (Target(File.ReadAllText(executable, Encoding.UTF8)) is not { } relative)
                return (executable, arguments);
            var target = Path.GetFullPath(Path.Combine(directory, relative));
            if (!File.Exists(target))
                return (executable, arguments);
            if (target.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                return (target, arguments);
            var besideShim = Path.Combine(directory, "node.exe");
            return (File.Exists(besideShim) ? besideShim : Executable.TryFind("node.exe")) is { } node
                ? (node, [target, .. arguments])
                : (executable, arguments);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return (executable, arguments);
        }
    }

    private static bool IsBatch(string executable) =>
        executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) || executable.EndsWith(".bat", StringComparison.OrdinalIgnoreCase);

    /// <summary>Path of the program, from the folder of the shim: a script for Node, or an <c>.exe</c>.</summary>
    internal static string? Target(string shim)
    {
        foreach (Match match in TargetPattern().Matches(shim))
        {
            var path = match.Groups["path"].Value.Replace('/', '\\');
            if (Path.GetExtension(path[(path.LastIndexOf('\\') + 1)..]).ToLowerInvariant() is "" or ".js" or ".mjs" or ".cjs" or ".exe")
                return path;
        }
        return null;
    }

    [GeneratedRegex("""
        "(?:%~dp0|%dp0%)\\?(?<path>[^"%\r\n]*node_modules[^"%\r\n]+)"\s+%\*
        """, RegexOptions.IgnoreCase)]
    private static partial Regex TargetPattern();
}
