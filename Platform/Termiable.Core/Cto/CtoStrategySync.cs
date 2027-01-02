using System.IO;
using System.Text;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Cto;

/// <summary>
/// Publishes the vault with <c>work-sync</c> after a change, in the background. A machine without the command keeps
/// working: the note is already saved locally.
/// </summary>
public sealed class CtoStrategySync(Func<Task>? runner, TimeSpan? delay = null)
{
    private readonly Lock gate = new();
    private readonly SemaphoreSlim running = new(1, 1);
    private int request;
    private string? lastError;

    public bool IsAvailable => runner is not null;

    /// <summary>Why the last synchronization failed, until one succeeds.</summary>
    public string? LastError { get { lock (gate) return lastError; } }

    /// <summary>Several sections are often written in a row: one synchronization covers them.</summary>
    public void Schedule()
    {
        if (runner is null) return;
        var current = Interlocked.Increment(ref request);
        _ = Task.Run(async () =>
        {
            await Task.Delay(delay ?? TimeSpan.FromSeconds(3)).ConfigureAwait(false);
            if (current != Volatile.Read(ref request)) return;
            await running.WaitAsync().ConfigureAwait(false);
            string? message = null;
            try { await runner().ConfigureAwait(false); }
            catch (Exception error) { message = error.GetBaseException().Message; }
            finally { running.Release(); }
            lock (gate) lastError = message;
        });
    }

    /// <summary>The command installed for this user, or <c>null</c> when this machine does not have it.</summary>
    public static Func<Task>? WorkSync(string home, string? path = null, TimeSpan? retryDelay = null)
    {
        // An app opened from the desktop does not always inherit the folders of the shell.
        string[] folders = [Path.Combine(home, ".local", "bin"), .. (OperatingSystem.IsWindows() ? [] : new[] { "/opt/homebrew/bin", "/usr/local/bin" }),
            .. (path ?? Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)];
        string[] names = OperatingSystem.IsWindows() ? ["work-sync.cmd", "work-sync.exe"] : ["work-sync"];
        if (folders.SelectMany(folder => names.Select(name => Path.Combine(folder, name))).FirstOrDefault(File.Exists) is not { } executable)
            return null;
        var environment = new Dictionary<string, string?> { ["PATH"] = string.Join(Path.PathSeparator, folders) };
        var command = executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase)
            ? new ConsoleCommand(Path.Combine(Environment.SystemDirectory, "cmd.exe"), ["/d", "/c", executable, "sync"], home, environment)
            : new ConsoleCommand(executable, ["sync"], home, environment);
        return async () =>
        {
            var message = "";
            // Another synchronization may already hold the lock.
            for (var attempt = 0; attempt < 2; attempt++)
            {
                if (attempt > 0) await Task.Delay(retryDelay ?? TimeSpan.FromSeconds(10)).ConfigureAwait(false);
                var result = await CommandRunner.Execute(command, seconds: 150).ConfigureAwait(false);
                if (result.ExitCode == 0) return;
                message = new[] { result.Stderr, result.Stdout }.Select(static output => Encoding.UTF8.GetString(output).Trim())
                    .FirstOrDefault(static output => output.Length > 0) ?? "work-sync a échoué.";
            }
            throw new InvalidOperationException(message.Length > 600 ? message[^600..] : message);
        };
    }
}
