using System.Text.RegularExpressions;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Chatable;

/// <summary>
/// Tells which agents cannot run: not installed, or signed out. In doubt, an agent is considered usable.
/// Mirrors <c>Sources/ChatableModule/ChatableAgentAvailability.swift</c>.
/// </summary>
public static partial class ChatableAgentAvailability
{
    private const int NotFound = 127;

    /// <summary>Sign-in state as each CLI reports it, without starting a sign-in.</summary>
    private static string[] StatusCommand(ChatableAgentKind agent) => agent switch
    {
        ChatableAgentKind.Claude => ["auth", "status"],
        ChatableAgentKind.Codex => ["login", "status"],
        _ => ChatableAgentConfig.ModelsCommand(agent) ?? []
    };

    public static async Task<bool> IsAvailableAsync(
        ChatableAgentKind agent,
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        CancellationToken cancellation = default)
    {
        try
        {
            var runtime = await ChatableAgentRuntime.ResolveAsync(agent, location, cancellation: cancellation).ConfigureAwait(false);
            if (runtime.Error is not null) return false;
            location = runtime.Location;
            ConsoleCommand command;
            if (location.Kind == HostKind.Local)
            {
                if (Executable.TryFind(agent.ToWireName()) is not { } found)
                    return false;
                var (executable, arguments) = NpmShim.Resolve(found, StatusCommand(agent));
                command = new ConsoleCommand(executable, arguments,
                    Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
            }
            else
            {
                var script = runtime.PathSetup +
                             $"command -v {agent.ToWireName()} >/dev/null 2>&1 || exit {NotFound}; " +
                             Posix.Command([agent.ToWireName(), .. StatusCommand(agent)]);
                command = location.Kind == HostKind.Wsl
                    ? new ConsoleCommand(ExecutionLocation.WslExe,
                        ["--distribution", location.Distribution!, "--cd", "~", "--exec", "/bin/sh", "-c", script])
                    : (location with { Directory = "~" }).Command(connections, "/bin/sh", "-c", script);
            }

            var result = await CommandRunner.Execute(command, seconds: 10, maxOutputBytes: 512 * 1024, cancellation: cancellation)
                .ConfigureAwait(false);
            if (location.Kind != HostKind.Local && result.ExitCode == NotFound)
                return false;
            return !SaysSignedOut(agent, result.StdoutText + result.StderrText, result.ExitCode);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            return true;
        }
    }

    public static bool SaysSignedOut(ChatableAgentKind agent, string output, int exitCode) => agent switch
    {
        ChatableAgentKind.Claude => ClaudeSignedOut().IsMatch(output),
        ChatableAgentKind.Codex => output.Contains("not logged in", StringComparison.OrdinalIgnoreCase),
        ChatableAgentKind.OpenCode => exitCode != 0 && OpenCodeSignedOut().IsMatch(output),
        ChatableAgentKind.Pi => output.Contains("no models available", StringComparison.OrdinalIgnoreCase)
                                || exitCode != 0 && PiSignedOut().IsMatch(output),
        _ => exitCode != 0 && AgySignedOut().IsMatch(output)
    };

    [GeneratedRegex("""
        "loggedIn"\s*:\s*false
        """)]
    private static partial Regex ClaudeSignedOut();

    [GeneratedRegex("log ?in|sign ?in|logged out|unauthenticated", RegexOptions.IgnoreCase)]
    private static partial Regex AgySignedOut();

    [GeneratedRegex("log ?in|sign ?in|logged out|unauthenticated|no providers", RegexOptions.IgnoreCase)]
    private static partial Regex OpenCodeSignedOut();

    [GeneratedRegex("log ?in|sign ?in|no models|unauthenticated|api key", RegexOptions.IgnoreCase)]
    private static partial Regex PiSignedOut();
}
