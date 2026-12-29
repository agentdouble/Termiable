using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

/// <summary>
/// Workers that finished and that CTO has not heard about yet. They wait while it answers, and those
/// that finish together are reported together.
/// </summary>
public sealed class CtoCompletions
{
    private readonly List<CtoWorkerRecord> waiting = [];

    public void Add(CtoWorkerRecord worker)
    {
        waiting.RemoveAll(other => other.Id == worker.Id);
        waiting.Add(worker);
    }

    public void Clear() => waiting.Clear();

    /// <summary>What to report now; nothing while CTO answers, and the workers keep waiting.</summary>
    public IReadOnlyList<CtoWorkerRecord> Take(bool answering)
    {
        if (answering)
            return [];
        // One that was sent back to work meanwhile reports when it finishes again.
        var finished = waiting.Where(static worker => worker.Status is CtoWorkerStatus.Done or CtoWorkerStatus.Error).ToArray();
        waiting.Clear();
        return finished;
    }

    /// <summary>The line the conversation keeps where CTO was woken.</summary>
    public static string Describe(IReadOnlyList<CtoWorkerRecord> finished)
    {
        if (finished is [var only])
            return $"↳ {only.Name} ({only.Agent.DisplayTitle()}) {(only.Status == CtoWorkerStatus.Error ? "en erreur" : "terminé")}";
        var names = finished.Select(static worker => worker.Status == CtoWorkerStatus.Error ? $"{worker.Name} (en erreur)" : worker.Name);
        return $"↳ {finished.Count} agents terminés : {string.Join(", ", names)}";
    }

    /// <summary>What the workers concluded, in their own words, for when CTO could not report it.</summary>
    public static string Results(IReadOnlyList<CtoWorkerRecord> finished) =>
        string.Join("\n\n", finished.Select(static worker =>
        {
            var result = worker.Status == CtoWorkerStatus.Error && !string.IsNullOrWhiteSpace(worker.LastError)
                ? worker.LastError
                : worker.LastSummary;
            return $"**{worker.Name}**\n\n{CtoText.Shorten(result, 1500)}".Trim();
        }));
}
