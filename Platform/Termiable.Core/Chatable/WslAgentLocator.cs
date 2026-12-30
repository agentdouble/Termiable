using System.IO;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Chatable;

/// <summary>What one WSL distribution offers.</summary>
/// <param name="MountRoot">Where its Windows drives are: <c>/mnt</c> unless <c>wsl.conf</c> says otherwise, empty for <c>/c</c>.</param>
/// <param name="Agents">Linux path of each agent installed there.</param>
public sealed record WslAgentProbe(
    string Distribution,
    string MountRoot,
    IReadOnlyDictionary<ChatableAgentKind, string> Agents);

/// <summary>
/// Finds the agents installed inside WSL. A distribution takes seconds to answer when it has to start,
/// so its answer is kept, and callers asking at the same time share one question.
/// </summary>
public sealed class WslAgentLocator
{
    public delegate Task<IReadOnlyList<WslDistributionInfo>> DistributionList(CancellationToken cancellation);
    public delegate Task<CommandResult> Runner(ConsoleCommand command, CancellationToken cancellation);

    /// <summary>An agent that was found rarely moves; one that was not may be installed any minute.</summary>
    private static readonly TimeSpan FoundLifetime = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan MissingLifetime = TimeSpan.FromMinutes(1);
    private const int ProbeSeconds = 25;
    private const string MountMarker = "termiable-mount:";
    private const string AgentMarker = "termiable-agent:";

    public static WslAgentLocator Shared { get; } = new();

    private readonly DistributionList distributions;
    private readonly Runner run;
    private readonly TimeProvider clock;
    private readonly Lock gate = new();
    private readonly Dictionary<string, Entry> probes = new(StringComparer.OrdinalIgnoreCase);
    private (Task<IReadOnlyList<WslDistributionInfo>> List, DateTimeOffset At)? known;

    private sealed record Entry(Task<WslAgentProbe?> Probe, DateTimeOffset At);

    public WslAgentLocator(
        DistributionList? distributions = null, Runner? run = null, TimeProvider? clock = null, bool? isSupported = null)
    {
        this.distributions = distributions ?? CommandRunner.WslDistributionsVerboseAsync;
        this.run = run ?? (static (command, cancellation) =>
            CommandRunner.Execute(command, seconds: ProbeSeconds, maxOutputBytes: 256 * 1024, cancellation: cancellation));
        this.clock = clock ?? TimeProvider.System;
        IsSupported = isSupported ?? (OperatingSystem.IsWindows() && File.Exists(ExecutionLocation.WslExe));
    }

    /// <summary>Whether this machine can have WSL at all.</summary>
    public bool IsSupported { get; }

    /// <summary>
    /// The distribution that has <paramref name="agent"/>: the default one first, then those already running.
    /// The others are not started for this; they are only looked at when they are chosen.
    /// </summary>
    public async Task<WslAgentProbe?> FindAsync(ChatableAgentKind agent, CancellationToken cancellation = default)
    {
        if (!IsSupported) return null;
        foreach (var distribution in (await ListAsync(cancellation).ConfigureAwait(false)).Where(static d => d.IsDefault || d.IsRunning))
        {
            if (await ProbeAsync(distribution.Name, agent, cancellation).ConfigureAwait(false) is { } probe && probe.Agents.ContainsKey(agent))
                return probe;
        }
        return null;
    }

    /// <summary>What a distribution offers; <c>null</c> when it did not answer.</summary>
    /// <param name="wanted">When this agent was missing, the distribution is asked again sooner.</param>
    public Task<WslAgentProbe?> ProbeAsync(string distribution, ChatableAgentKind? wanted = null, CancellationToken cancellation = default)
    {
        if (!IsSupported || !IsValidName(distribution)) return Task.FromResult<WslAgentProbe?>(null);
        lock (gate)
        {
            var now = clock.GetUtcNow();
            if (!probes.TryGetValue(distribution, out var entry) || IsStale(entry, wanted, now))
                probes[distribution] = entry = new Entry(Task.Run(() => AskAsync(distribution), CancellationToken.None), now);
            return entry.Probe.WaitAsync(cancellation);
        }
    }

    public void Forget()
    {
        lock (gate)
        {
            probes.Clear();
            known = null;
        }
    }

    private static bool IsStale(Entry entry, ChatableAgentKind? wanted, DateTimeOffset now)
    {
        if (!entry.Probe.IsCompleted) return false;
        var found = entry.Probe.Result is { } probe && (wanted is not { } agent || probe.Agents.ContainsKey(agent));
        return now - entry.At > (found ? FoundLifetime : MissingLifetime);
    }

    private Task<IReadOnlyList<WslDistributionInfo>> ListAsync(CancellationToken cancellation)
    {
        lock (gate)
        {
            var now = clock.GetUtcNow();
            if (known is not { } current || (current.List.IsCompleted && now - current.At > MissingLifetime))
                known = current = (Task.Run(async () =>
                {
                    try { return await distributions(CancellationToken.None).ConfigureAwait(false); }
                    catch (Exception error) when (error is not OutOfMemoryException) { return []; }
                }, CancellationToken.None), now);
            return current.List.WaitAsync(cancellation);
        }
    }

    private async Task<WslAgentProbe?> AskAsync(string distribution)
    {
        try
        {
            var result = await run(ProbeCommand(distribution), CancellationToken.None).ConfigureAwait(false);
            return result.ExitCode == 0 ? Parse(distribution, result.StdoutText) : null;
        }
        catch (Exception error) when (error is not OutOfMemoryException)
        {
            return null;
        }
    }

    private static bool IsValidName(string? distribution) =>
        !string.IsNullOrWhiteSpace(distribution) && !distribution.StartsWith('-') && !distribution.Contains('\0');

    public static ConsoleCommand ProbeCommand(string distribution) => new(
        ExecutionLocation.WslExe,
        ["--distribution", distribution, "--cd", "~", "--exec", "/bin/sh", "-c", ProbeScript,
            "termiable", .. Enum.GetValues<ChatableAgentKind>().Select(static agent => agent.ToWireName())]);

    /// <summary>
    /// Looks in the usual folders, then in the PATH of the user's own login shell, which is slower to read.
    /// WSL adds the Windows PATH to its own: a program found under a Windows drive is not a Linux one.
    /// </summary>
    public const string ProbeScript =
        WslEnvironment.WslPathExport + "set -f\n" +
        """
        m=$(wslpath -u 'C:\' 2>/dev/null) || m=/mnt/c/
        m=${m%/}; m=${m%/[cC]}
        printf 'termiable-mount:%s\n' "$m"
        look() {
            old=$IFS; IFS=:
            for d in $2; do
                case "$d/" in "$m"/[a-zA-Z]/*|[!/]*) continue ;; esac
                if [ -f "$d/$1" ] && [ -x "$d/$1" ]; then
                    IFS=$old
                    printf 'termiable-agent:%s=%s\n' "$1" "${d%/}/$1"
                    return 0
                fi
            done
            IFS=$old
            return 1
        }
        missing=
        for a do look "$a" "$PATH" || missing="$missing $a"; done
        [ -n "$missing" ] || exit 0
        s=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f7)
        s=${s:-${SHELL:-/bin/sh}}
        t=; command -v timeout >/dev/null 2>&1 && t='timeout 8'
        p=$($t "$s" -lic 'printf "\ntermiable-path:%s\n" "$PATH"' </dev/null 2>/dev/null | sed -n 's/^termiable-path://p' | tail -n 1)
        [ -n "$p" ] || exit 0
        for a in $missing; do look "$a" "$p"; done
        exit 0
        """;

    public static WslAgentProbe Parse(string distribution, string output)
    {
        var mount = "/mnt";
        var agents = new Dictionary<ChatableAgentKind, string>();
        foreach (var raw in output.Split('\n'))
        {
            var line = raw.TrimEnd('\r');
            if (line.StartsWith(MountMarker, StringComparison.Ordinal))
            {
                mount = line[MountMarker.Length..].TrimEnd('/');
            }
            else if (line.StartsWith(AgentMarker, StringComparison.Ordinal))
            {
                var parts = line[AgentMarker.Length..].Split('=', 2);
                if (parts.Length == 2 && parts[1].StartsWith('/') && ChatableAgentExtensions.TryParseAgent(parts[0]) is { } agent)
                    agents.TryAdd(agent, parts[1]);
            }
        }
        return new WslAgentProbe(distribution, mount, agents);
    }
}
