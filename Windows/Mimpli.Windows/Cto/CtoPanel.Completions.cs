using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;

namespace Mimpli.Windows.Cto;

// Finished workers wake CTO, which reports their results in its own words.
// Mirrors handleCTOWorkerFinished in Sources/ChatableModule/ChatableView.swift.
internal sealed partial class CtoPanel
{
    private readonly CtoCompletions completions = new();
    /// <summary>Workers that finish together are reported together.</summary>
    private readonly DispatcherTimer completionTimer = new() { Interval = TimeSpan.FromMilliseconds(350) };

    private void BuildCompletions() => completionTimer.Tick += (_, _) => ReportCompletions();

    internal void NotifyWorkerFinished(CtoWorkerRecord worker)
    {
        RenderWorkers();
        completions.Add(worker);
        completionTimer.Stop();
        completionTimer.Start();
    }

    private void ForgetCompletions()
    {
        completionTimer.Stop();
        completions.Clear();
    }

    private void ReportCompletions()
    {
        completionTimer.Stop();
        if (activeTurn is not null || isCompactingContext)
            return;
        if (ShouldAutoCompact(workspace.Cto.AgentKind))
        {
            StartContextCompaction(workspace.Cto.AgentKind, focus: null);
            return;
        }
        var finished = completions.Take(answering: activeTurn is not null);
        if (finished.Count == 0)
            return;

        transcript.Messages.Add(new ChatableMessage
        {
            Role = ChatableMessageRole.System,
            Text = CtoCompletions.Describe(finished)
        });
        var goal = goalActive;
        StartTurn(
            (agent, isFirst, handoff) =>
            {
                var cto = workspace.Cto;
                var catalog = workerManager.Catalog.Snapshots;
                var report = CtoPromptBuilder.BuildWorkerCompletion(
                    finished, workerManager.Workers, cto.TabId, cto.DetailedReplies, cto.WorkerSettings, agent, catalog, goal,
                    hasStrategyMemory: CtoStrategyMemory.Shared.IsAvailable);
                var parts = new List<string>(3);
                if (cto.TakeOutdatedInstructions(agent) || isFirst)
                {
                    parts.Add(CtoPromptBuilder.BuildSystemInstructions(
                        cto.TabId, getTargets(), workerManager.Workers, cto.DetailedReplies, cto.ScreenAccessMode,
                        CtoPeekabooBridge.Inspect(), cto.WorkerSettings, agent, catalog, goal,
                        CtoStrategyMemory.Shared.Index(getTargets()), cto.KanbanMode));
                }
                if (handoff is not null)
                    parts.Add(CtoContextCompaction.FormatHandoffSection(handoff));
                parts.Add(report);
                return string.Join("\n\n", parts);
            },
            activity: "Synthèse du résultat…",
            withoutAnswer: () => CtoCompletions.Results(finished));
    }

    private static TextBlock EventLine(string text)
    {
        var line = Ui.Label(text, size: 11.5, muted: true);
        line.TextWrapping = TextWrapping.Wrap;
        line.Margin = new Thickness(0, 0, 0, 10);
        return line;
    }
}
