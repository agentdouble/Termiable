using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.Chatable;

/// <summary>Where an agent really runs for a folder.</summary>
/// <param name="Executable">Linux path of the agent, when it was looked up in WSL.</param>
/// <param name="Error">Why it cannot run, when that is known.</param>
public sealed record ChatableAgentRuntime(
    ExecutionLocation Location, string? Executable = null, string MountRoot = WslPaths.DefaultMountRoot, string? Error = null)
{
    /// <summary>PATH of a shell that runs the agent: its own folder first, which also holds the Node it was installed with.</summary>
    public string PathSetup => Location.Kind != HostKind.Wsl
        ? ExecutionLocation.RemotePathExport
        : WslEnvironment.WslPathExport + (Executable is { } path && path.LastIndexOf('/') is > 0 and var end
            ? $"export PATH={Posix.Quote(path[..end])}:\"$PATH\"; "
            : "");

    /// <summary>
    /// A Windows folder keeps its Windows agent; without one, or when <paramref name="distribution"/> was chosen,
    /// the agent of WSL works on the same folder.
    /// </summary>
    public static async Task<ChatableAgentRuntime> ResolveAsync(
        ChatableAgentKind agent,
        ExecutionLocation location,
        string? distribution = null,
        WslAgentLocator? locator = null,
        Func<string, bool>? onWindows = null,
        CancellationToken cancellation = default)
    {
        locator ??= WslAgentLocator.Shared;
        if (!locator.IsSupported || location.Kind == HostKind.Ssh)
            return new(location);

        if (location.Kind == HostKind.Wsl)
        {
            if (string.IsNullOrWhiteSpace(location.Distribution))
                return new(location);
            var own = await locator.ProbeAsync(location.Distribution, agent, cancellation).ConfigureAwait(false);
            // A distribution that did not answer may still start the agent.
            if (own is null) return new(location);
            return own.Agents.TryGetValue(agent, out var path)
                ? new(location, path, own.MountRoot)
                : new(location, MountRoot: own.MountRoot, Error: Missing(agent, own.Distribution));
        }

        var chosen = string.IsNullOrWhiteSpace(distribution) ? null : distribution.Trim();
        if (chosen is null && (onWindows ?? (static name => Execution.Executable.TryFind(name) is not null))(agent.ToWireName()))
            return new(location);

        var directory = AppChannel.ExpandHome(location.Directory);
        // The files of a distribution are only reachable from that one.
        if (WslPaths.TryParseWslUncPath(directory, out var owner, out _))
        {
            if (chosen is not null && !chosen.Equals(owner, StringComparison.OrdinalIgnoreCase))
                return new(location, Error: $"Ce dossier appartient à la distribution WSL {owner}, pas à {chosen}.");
            chosen = owner;
        }

        var probe = chosen is null
            ? await locator.FindAsync(agent, cancellation).ConfigureAwait(false)
            : await locator.ProbeAsync(chosen, agent, cancellation).ConfigureAwait(false);
        if (probe is null)
            return new(location, Error: chosen is null ? null : $"La distribution WSL {chosen} ne répond pas.");
        if (!probe.Agents.TryGetValue(agent, out var executable))
            return new(location, Error: Missing(agent, probe.Distribution));
        if (WslPaths.IsNetworkPath(directory))
            return new(location, Error: $"{agent.DisplayTitle()} est installé dans WSL, qui ne voit pas le dossier réseau {directory}.");
        return new(
            new ExecutionLocation(HostKind.Wsl, WslPaths.ToWslPath(directory, probe.MountRoot), probe.Distribution),
            executable, probe.MountRoot);
    }

    private static string Missing(ChatableAgentKind agent, string distribution) =>
        $"{agent.DisplayTitle()} n’est pas installé dans la distribution WSL {distribution}.";
}
