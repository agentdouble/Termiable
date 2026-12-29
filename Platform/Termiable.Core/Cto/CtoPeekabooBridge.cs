using System.IO;
using System.Text;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Cto;

public sealed record CtoPeekabooExecution(
    string ExecutablePath,
    IReadOnlyList<string> Arguments,
    CtoScreenAccessMode Mode,
    int ExitCode,
    string Stdout,
    string Stderr,
    bool StdoutTruncated,
    bool StderrTruncated,
    CtoPeekabooStatus Status)
{
    public object ToControlDictionary(Guid tabId) => new
    {
        tab_id = tabId.ToString("D"),
        mode = Mode.ToWireValue(),
        executable = ExecutablePath,
        args = Arguments,
        exit_code = ExitCode,
        stdout = Stdout,
        stderr = Stderr,
        stdout_truncated = StdoutTruncated,
        stderr_truncated = StderrTruncated,
        permissions = new
        {
            screen_recording = Status.ScreenAccessReady,
            accessibility = Status.ScreenAccessReady,
            diagnostic = Status.DiagnosticMessage(Mode)
        }
    };
}

/// <summary>
/// Validates and executes <c>peekaboo-win</c> (on Windows) or <c>peekaboo</c> (on POSIX) directly from Termiable
/// for CTO screen observation and control, enforcing <c>off</c> / <c>viewOnly</c> / <c>control</c>.
/// </summary>
public static class CtoPeekabooBridge
{
    public const int DefaultTimeoutSeconds = 45;
    public const int MaxStdoutBytes = 1_000_000;
    public const int MaxStderrBytes = 256_000;

    private static readonly HashSet<string> ViewOnlyStandalone = new(StringComparer.OrdinalIgnoreCase)
    {
        "see", "verify", "list", "tools", "learn", "help", "--help", "-h", "--version", "-V"
    };

    private static readonly Dictionary<string, HashSet<string>> ViewOnlySubcommands = new(StringComparer.OrdinalIgnoreCase)
    {
        ["windows"] = new(["list"], StringComparer.OrdinalIgnoreCase),
        ["screens"] = new(["list"], StringComparer.OrdinalIgnoreCase),
        ["screen"] = new(["list", "capture"], StringComparer.OrdinalIgnoreCase),
        ["window"] = new(["list", "capture", "wait"], StringComparer.OrdinalIgnoreCase),
        ["app"] = new(["list"], StringComparer.OrdinalIgnoreCase),
        ["dialog"] = new(["list"], StringComparer.OrdinalIgnoreCase),
        ["menu"] = new(["list"], StringComparer.OrdinalIgnoreCase),
        ["snapshot"] = new(["list", "show"], StringComparer.OrdinalIgnoreCase),
        ["ui"] = new(["find", "wait"], StringComparer.OrdinalIgnoreCase),
        ["ai"] = new(["brief"], StringComparer.OrdinalIgnoreCase),
        ["recipe"] = new(["list"], StringComparer.OrdinalIgnoreCase),
        ["goal"] = new(["plan"], StringComparer.OrdinalIgnoreCase),
        ["permissions"] = new(["status"], StringComparer.OrdinalIgnoreCase),
        ["clipboard"] = new(["status"], StringComparer.OrdinalIgnoreCase),
        ["bridge"] = new(["status"], StringComparer.OrdinalIgnoreCase)
    };

    public static CtoPeekabooStatus Inspect()
    {
        if (OperatingSystem.IsWindows())
        {
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            string[] explicitCandidates =
            [
                Path.Combine(home, ".local", "bin", "peekaboo-win.cmd"),
                Path.Combine(home, ".local", "bin", "peekaboo-win.exe"),
                Path.Combine(home, ".local", "bin", "peekaboo-win.bat")
            ];
            var found = explicitCandidates.FirstOrDefault(File.Exists)
                        ?? Executable.TryFind("peekaboo-win")
                        ?? Executable.TryFind("peekaboo");
            return new CtoPeekabooStatus(
                ExecutablePath: found,
                IsWindowsBridge: true,
                ScreenAccessReady: found is not null);
        }

        var posixExe = Executable.TryFind("peekaboo");
        return new CtoPeekabooStatus(
            ExecutablePath: posixExe,
            IsWindowsBridge: false,
            ScreenAccessReady: posixExe is not null);
    }

    public static void Validate(IReadOnlyList<string> args, CtoScreenAccessMode mode)
    {
        if (mode == CtoScreenAccessMode.Off)
            throw new InvalidOperationException("L’accès à l’écran est désactivé pour CTO. Activez le mode « Voir l’écran » ou « Voir + Contrôler ».");

        if (args.Count == 0 || string.IsNullOrWhiteSpace(args[0]) || args.Any(a => a.Contains('\0')))
            throw new InvalidOperationException("Arguments Peekaboo manquants (ex. [\"windows\", \"list\"] ou [\"see\", \"--mode\", \"screen\"]).");

        if (mode == CtoScreenAccessMode.Control)
            return;

        var first = args[0].Trim();
        if (ViewOnlyStandalone.Contains(first))
        {
            if (first.Equals("see", StringComparison.OrdinalIgnoreCase) &&
                args.Skip(1).Any(a => a.Equals("--web-focus", StringComparison.OrdinalIgnoreCase)))
            {
                throw new InvalidOperationException("Commande Peekaboo refusée en mode lecture seule (see --web-focus).");
            }
            return;
        }

        if (ViewOnlySubcommands.TryGetValue(first, out var allowedSubs))
        {
            var second = args.Skip(1).FirstOrDefault(a => !a.StartsWith('-'))?.Trim();
            if (second is not null && allowedSubs.Contains(second))
                return;
            throw new InvalidOperationException($"Commande Peekaboo refusée en mode lecture seule ({first} {second}). Passez en mode « Voir + Contrôler ».");
        }

        throw new InvalidOperationException($"Commande Peekaboo refusée en mode lecture seule ({first}). Passez en mode « Voir + Contrôler ».");
    }

    public static async Task<CtoPeekabooExecution> RunAsync(
        IReadOnlyList<string> args,
        CtoScreenAccessMode mode,
        string? workingDirectory = null,
        int timeoutSeconds = DefaultTimeoutSeconds,
        Func<CtoPeekabooStatus>? statusProvider = null,
        CancellationToken cancellation = default)
    {
        Validate(args, mode);
        var status = (statusProvider ?? Inspect)();
        if (string.IsNullOrWhiteSpace(status.ExecutablePath))
        {
            throw new InvalidOperationException(
                status.DiagnosticMessage(mode) ?? "peekaboo-win est introuvable sur cette machine.");
        }

        var exe = status.ExecutablePath!;
        ConsoleCommand cmd;
        var cwd = !string.IsNullOrWhiteSpace(workingDirectory) && Directory.Exists(workingDirectory)
            ? workingDirectory
            : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

        if (OperatingSystem.IsWindows() &&
            (exe.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) ||
             exe.EndsWith(".bat", StringComparison.OrdinalIgnoreCase)))
        {
            // Invoke via cmd.exe /d /c when executing .cmd wrapper (e.g. peekaboo-win.cmd).
            var cmdExe = Path.Combine(Environment.SystemDirectory, "cmd.exe");
            cmd = new ConsoleCommand(cmdExe, ["/d", "/c", exe, .. args], cwd);
        }
        else
        {
            cmd = new ConsoleCommand(exe, [.. args], cwd);
        }

        var result = await CommandRunner.Execute(
            cmd,
            seconds: timeoutSeconds,
            maxOutputBytes: MaxStdoutBytes + 4096,
            cancellation: cancellation).ConfigureAwait(false);

        var (stdout, outTrunc) = TruncateUtf8(result.Stdout, MaxStdoutBytes);
        var (stderr, errTrunc) = TruncateUtf8(result.Stderr, MaxStderrBytes);

        return new CtoPeekabooExecution(
            ExecutablePath: exe,
            Arguments: args,
            Mode: mode,
            ExitCode: result.ExitCode,
            Stdout: stdout,
            Stderr: stderr,
            StdoutTruncated: outTrunc,
            StderrTruncated: errTrunc,
            Status: status);
    }

    private static (string Text, bool Truncated) TruncateUtf8(byte[] bytes, int maxBytes)
    {
        if (bytes.Length <= maxBytes)
            return (Encoding.UTF8.GetString(bytes), false);
        return (Encoding.UTF8.GetString(bytes, 0, maxBytes), true);
    }
}
