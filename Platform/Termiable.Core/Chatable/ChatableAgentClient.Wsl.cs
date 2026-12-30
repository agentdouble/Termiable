using System.Diagnostics;
using System.IO;
using System.Text;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Chatable;

public sealed partial class ChatableAgentClient
{
    /// <summary>Marks every process of a turn, so that stopping it reaches them inside the distribution.</summary>
    private const string WslRunVariable = "TERMIABLE_RUN_ID";

    private static async Task<ChatableTurnOutcome> RunWslTurnAsync(
        ChatableTurnRequest request,
        ChatableAgentRuntime runtime,
        TurnHandle handle,
        StreamAccumulator accumulator)
    {
        if (string.IsNullOrWhiteSpace(runtime.Location.Distribution))
            return new ChatableTurnOutcome.Failed("Select a WSL distribution.");

        var runId = Guid.NewGuid().ToString("N");
        var (command, input) = BuildWslTurn(request, runtime, runId);
        handle.SetRemoteCancelAction(() => StopWslTurn(runtime.Location.Distribution, runId));

        var (exitCode, stderrText, stopped) = await StreamProcessLinesAsync(
            command,
            Encoding.UTF8.GetBytes(input),
            handle,
            lineBytes => accumulator.HandleLine(lineBytes)).ConfigureAwait(false);

        if (stopped || handle.IsStopped)
            return new ChatableTurnOutcome.Cancelled();

        return accumulator.Finish(exitCode, stderrText);
    }

    /// <summary>
    /// The command of a turn, and what it reads. The message always goes through the standard input: a Windows
    /// command line holds 32,767 characters, fewer than some messages have.
    /// </summary>
    internal static (ConsoleCommand Command, string Input) BuildWslTurn(ChatableTurnRequest request, ChatableAgentRuntime runtime, string runId)
    {
        string[] Translated(IReadOnlyList<string>? paths) => (paths ?? [])
            .Where(static path => !string.IsNullOrWhiteSpace(path))
            .Select(path => WslPaths.ToWslPath(path, runtime.MountRoot))
            .ToArray();

        var directory = WslPaths.ToWslPath(runtime.Location.Directory, runtime.MountRoot);
        var (arguments, stdin) = BuildCliInvocation(
            request.Agent,
            request.Prompt,
            directory,
            request.ConversationId,
            Translated(request.ImagePaths),
            request.Model,
            request.Effort,
            posixPaths: true,
            additionalDirectories: Translated(request.AdditionalDirectories));

        var script = new StringBuilder(runtime.PathSetup)
            .Append("export AGY_CLI_DISABLE_AUTO_UPDATE=true AGY_CLI_FORCE_FILE_TOKEN_STORAGE=\"${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-1}\"; ");
        foreach (var (name, value) in request.ExtraEnvironment ?? new Dictionary<string, string?>())
        {
            // The Windows PATH means nothing there, and would hide the agent.
            if (value is null || name.Equals("PATH", StringComparison.OrdinalIgnoreCase) || !IsVariableName(name)) continue;
            var translated = name is "MIMPLI_CONTROL_EXE" or "MIMPLI_SHELL_ROOT" ? WslPaths.ToWslPath(value, runtime.MountRoot) : value;
            script.Append($"export {name}={Posix.Quote(translated)}; ");
        }

        var agent = runtime.Executable ?? request.Agent.ToWireName();
        // Claude and AGY take their message as their last argument; the others read it by themselves.
        if (stdin is null) script.Append("termiable_prompt=$(cat) && ");
        script.Append($"cd {Posix.Path(directory)} && exec ");
        script.Append(stdin is null
            ? $"{Posix.Command([agent, .. arguments.SkipLast(1)])} \"$termiable_prompt\" </dev/null"
            : Posix.Command([agent, .. arguments]));

        return (
            new ConsoleCommand(ExecutionLocation.WslExe,
                ["--distribution", runtime.Location.Distribution!, "--exec", "/usr/bin/env", $"{WslRunVariable}={runId}",
                    "/bin/sh", "-c", script.ToString()]),
            stdin ?? arguments[^1]);
    }

    private static bool IsVariableName(string name) =>
        name.Length > 0 && !char.IsAsciiDigit(name[0]) && name.All(static character => char.IsAsciiLetterOrDigit(character) || character == '_');

    /// <summary>Ending <c>wsl.exe</c> leaves what it started in the distribution: that is stopped from the inside.</summary>
    internal const string WslStopScript = """
        stop() {
            for p in /proc/[0-9]*; do
                p=${p#/proc/}
                [ "$p" != "$$" ] && tr '\0' '\n' <"/proc/$p/environ" 2>/dev/null | grep -qx "$2" && kill -"$1" "$p" 2>/dev/null
            done
        }
        stop TERM "$1"; sleep 1; stop KILL "$1"; exit 0
        """;

    private static void StopWslTurn(string distribution, string runId)
    {
        var start = new ProcessStartInfo(ExecutionLocation.WslExe) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var argument in new[]
                 { "--distribution", distribution, "--exec", "/bin/sh", "-c", WslStopScript, "termiable", $"{WslRunVariable}={runId}" })
            start.ArgumentList.Add(argument);
        try
        {
            // Not waited for: it also has to finish when Termiable is closing.
            using var _ = Process.Start(start);
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException)
        {
        }
    }
}
