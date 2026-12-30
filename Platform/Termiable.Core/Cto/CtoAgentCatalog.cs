using Termiable.Core.Chatable;
using Termiable.Core.Execution;

namespace Termiable.Core.Cto;

using Snapshots = IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>;

/// <summary>
/// Models and efforts the agents offer on the machine that runs CTO, discovered in the background.
/// </summary>
public sealed class CtoAgentCatalog
{
    public delegate Task<ChatableAgentConfigSnapshot> Discovery(
        ChatableAgentKind agent, ExecutionLocation location, IReadOnlyList<SshConnection> connections);

    private readonly Discovery discover;
    private readonly object gate = new();
    private Dictionary<ChatableAgentKind, ChatableAgentConfigSnapshot> snapshots = [];
    private ExecutionLocation? location;
    private Task loading = Task.CompletedTask;
    private int version;

    /// <summary>Raised on any thread, each time an agent becomes known or changes.</summary>
    public event Action? Changed;

    public CtoAgentCatalog(Discovery? discover = null) => this.discover = discover ?? DiscoverAsync;

    public Snapshots Snapshots
    {
        get { lock (gate) return snapshots; }
    }

    /// <summary>
    /// What is known for a worker running at <paramref name="worker"/>. The lists come from another machine
    /// than its own: they name the models, without telling which ones are missing there.
    /// </summary>
    public Snapshots For(ExecutionLocation worker)
    {
        lock (gate)
        {
            if (location is null || SameMachine(worker, location))
                return snapshots;
            return snapshots.ToDictionary(
                static entry => entry.Key,
                static entry => entry.Value with { HasModelCatalog = false, IsAvailable = true });
        }
    }

    /// <summary>Reads the lists again: models come and go with the account.</summary>
    public Task RefreshAsync(ExecutionLocation machine, IReadOnlyList<SshConnection> connections)
    {
        lock (gate)
        {
            if (location is null || !SameMachine(machine, location))
                snapshots = [];
            else if (!loading.IsCompleted)
                return loading;
            location = machine;
            var request = ++version;
            loading = Task.WhenAll(CtoAgentChoices.Agents.Select(agent => Task.Run(async () =>
            {
                try
                {
                    Record(request, await discover(agent, machine, connections).ConfigureAwait(false));
                }
                catch (Exception error) when (error is not OutOfMemoryException)
                {
                    // An agent that cannot be read stays unknown: its saved choices are trusted.
                }
            })));
            return loading;
        }
    }

    /// <summary>Waits for a first reading, for a short while.</summary>
    public async Task EnsureLoadedAsync(ExecutionLocation machine, IReadOnlyList<SshConnection> connections, CancellationToken cancellation = default)
    {
        Task pending;
        lock (gate)
            pending = location is not null && SameMachine(machine, location) ? loading : RefreshAsync(machine, connections);
        try
        {
            await pending.WaitAsync(TimeSpan.FromSeconds(12), cancellation).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
        }
    }

    private void Record(int request, ChatableAgentConfigSnapshot fresh)
    {
        lock (gate)
        {
            if (request != version) return;
            // A reading that failed does not erase the list already known.
            if (!fresh.HasModelCatalog && snapshots.GetValueOrDefault(fresh.Agent) is { HasModelCatalog: true } known
                && CtoAgentChoices.Same(known.Distribution, fresh.Distribution))
                fresh = fresh with { AvailableModels = known.AvailableModels, HasModelCatalog = true };
            snapshots = new Dictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>(snapshots) { [fresh.Agent] = fresh };
        }
        Changed?.Invoke();
    }

    private static async Task<ChatableAgentConfigSnapshot> DiscoverAsync(
        ChatableAgentKind agent, ExecutionLocation location, IReadOnlyList<SshConnection> connections)
    {
        var snapshot = await ChatableAgentConfig.ResolveAsync(agent, location, connections).ConfigureAwait(false);
        // It just listed its models itself: it is installed and signed in.
        if (ChatableAgentConfig.ModelsCommand(agent) is not null && snapshot.HasModelCatalog)
            return snapshot;
        return snapshot with
        {
            IsAvailable = await ChatableAgentAvailability.IsAvailableAsync(agent, location, connections).ConfigureAwait(false)
        };
    }

    private static bool SameMachine(ExecutionLocation left, ExecutionLocation right) =>
        left.Kind == right.Kind
        && string.Equals(left.Distribution, right.Distribution, StringComparison.OrdinalIgnoreCase)
        && left.ConnectionId == right.ConnectionId;
}
