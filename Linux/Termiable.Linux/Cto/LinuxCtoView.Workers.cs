using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

internal sealed partial class LinuxCtoView
{
    private readonly Dictionary<Guid, LinuxCtoWorkerCard> workerCards = [];
    private readonly CtoCompletions completions = new();
    private nint workersStripOuter;
    private nint workersRow;
    private uint completionTimerId;
    private uint workerElapsedTimerId;

    private LinuxCtoWorkerActions WorkerActions => new(
        Inspect: InspectWorker,
        Resume: PromptResumeWorker,
        Stop: w => workerManager.StopWorker(w.Id),
        Close: w => workerManager.CloseWorker(w.Id),
        Remove: w => workerManager.RemoveWorker(w.Id),
        OpenProof: mainWindow.OpenCtoProofLink);

    private nint BuildWorkersStrip()
    {
        workersStripOuter = GtkUi.Box(vertical: false, spacing: 0, cssClass: "tl-cto-workers-strip");
        workersRow = GtkUi.Box(vertical: false, spacing: 8);
        var hScroll = GtkUi.Scrolled(workersRow, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_widget_set_size_request(hScroll, -1, 70);
        LinuxNative.tl_gtk_box_append(workersStripOuter, hScroll);
        LinuxNative.tl_gtk_widget_set_visible(workersStripOuter, 0);
        return workersStripOuter;
    }

    private void StartWorkerElapsedTimer()
    {
        workerElapsedTimerId = GtkUi.StartTimer(1000, () =>
        {
            if (disposed) return false;
            var now = DateTimeOffset.UtcNow;
            foreach (var card in workerCards.Values)
                card.TickElapsed(now);
            return true;
        });
    }

    public void InspectWorker(Guid workerId)
    {
        if (workerManager.FindWorker(workerId) is { } worker)
            InspectWorker(worker);
    }

    private void InspectWorker(CtoWorkerRecord worker) =>
        LinuxCtoWorkerCard.ShowInspectorDialog(
            mainWindow.WindowHandle,
            worker,
            mainWindow.CurrentThemePalette,
            onResume: PromptResumeWorker,
            onStop: w => workerManager.StopWorker(w.Id),
            onOpenProof: mainWindow.OpenCtoProofLink);

    private void RenderWorkers()
    {
        var all = workerManager.Workers;
        var open = all.Where(static w => w.Lifecycle != CtoWorkerLifecycle.Closed).ToArray();
        var closedCount = all.Count - open.Length;

        LinuxNative.tl_gtk_widget_set_visible(closedWorkersBtn, closedCount > 0 ? 1 : 0);
        LinuxNative.tl_gtk_button_set_label(closedWorkersBtn, $"✓ {closedCount}");
        LinuxNative.tl_gtk_widget_set_visible(workersStripOuter, open.Length > 0 ? 1 : 0);

        var openIds = open.Select(static w => w.Id).ToHashSet();
        foreach (var goneId in workerCards.Keys.Where(id => !openIds.Contains(id)).ToArray())
        {
            LinuxNative.tl_gtk_box_remove(workersRow, workerCards[goneId].RootWidget);
            workerCards.Remove(goneId);
        }

        foreach (var worker in open)
        {
            var accentIdx = mainWindow.MachineAccentIndex(worker.ConnectionId);
            if (workerCards.TryGetValue(worker.Id, out var card))
            {
                card.Update(worker, accentIdx);
            }
            else
            {
                card = new LinuxCtoWorkerCard(worker, accentIdx, WorkerActions);
                workerCards[worker.Id] = card;
                LinuxNative.tl_gtk_box_append(workersRow, card.RootWidget);
            }
        }
    }

    private void PromptResumeWorker(CtoWorkerRecord worker)
    {
        _ = Task.Run(async () =>
        {
            var followUp = await GtkUi.InvokeAsync(() =>
                GtkDialogs.PromptTextAsync(
                    mainWindow.WindowHandle,
                    $"Relancer {worker.Name}",
                    "Nouvelle consigne :",
                    initialText: "Continue et vérifie le résultat.",
                    confirmLabel: "Relancer")).Unwrap();

            if (string.IsNullOrWhiteSpace(followUp))
                return;

            GtkUi.Dispatch(() =>
            {
                try { workerManager.SendToWorker(worker.Id, followUp); }
                catch (Exception ex) { GtkDialogs.ShowInfo(mainWindow.WindowHandle, "CTO", ex.Message); }
            });
        });
    }

    private void ShowClosedWorkersDialog()
    {
        var closed = workerManager.Workers
            .Where(static w => w.Lifecycle == CtoWorkerLifecycle.Closed)
            .Reverse()
            .ToArray();

        nint dlg = 0;
        void Close()
        {
            if (dlg != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dlg);
                dlg = 0;
            }
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { Close(); return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(mainWindow.WindowHandle, $"Workers terminés ({closed.Length})", 540, 460, 1, onClose, 0);

        var root = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 14, 14, 16, 16);

        var list = GtkUi.Box(vertical: true, spacing: 8);
        var dlgActions = WorkerActions with
        {
            Inspect = w => { Close(); InspectWorker(w); },
            Resume = w => { Close(); PromptResumeWorker(w); },
            Remove = w => { Close(); workerManager.RemoveWorker(w.Id); }
        };

        foreach (var w in closed)
        {
            var card = new LinuxCtoWorkerCard(w, mainWindow.MachineAccentIndex(w.ConnectionId), dlgActions, stretch: true);
            LinuxNative.tl_gtk_box_append(list, card.RootWidget);
        }

        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(list));

        var footer = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(footer, sp);
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Tout supprimer", () =>
        {
            workerManager.RemoveClosedWorkers();
            Close();
        }, cssClass: "tl-btn-danger"));
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Fermer", Close, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(root, footer);

        LinuxNative.tl_gtk_window_set_child(dlg, root);
        LinuxNative.tl_gtk_window_present(dlg);
    }

    public void NotifyWorkerFinished(CtoWorkerRecord worker)
    {
        RenderWorkers();
        notifications.NotifyWorkerFinished(workspace.Cto.TabId, worker);
        completions.Add(worker);
        GtkUi.StopTimer(ref completionTimerId);
        completionTimerId = GtkUi.StartTimer(350, () =>
        {
            completionTimerId = 0;
            ReportCompletions();
            return false;
        });
    }

    private void ForgetCompletions()
    {
        GtkUi.StopTimer(ref completionTimerId);
        completions.Clear();
    }

    private void ReportCompletions()
    {
        GtkUi.StopTimer(ref completionTimerId);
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
                var snaps = workerManager.Catalog.Snapshots;
                var report = CtoPromptBuilder.BuildWorkerCompletion(
                    finished, workerManager.Workers, cto.TabId, cto.DetailedReplies, cto.WorkerSettings, agent, snaps, goal,
                    hasStrategyMemory: CtoStrategyMemory.Shared.IsAvailable);
                var parts = new List<string>(3);
                if (cto.TakeOutdatedInstructions(agent) || isFirst)
                {
                    parts.Add(CtoPromptBuilder.BuildSystemInstructions(
                        cto.TabId, CtoProjectControl.BuildEnabledTargets(workspace), workerManager.Workers,
                        cto.DetailedReplies, cto.ScreenAccessMode, CtoPeekabooBridge.Inspect(), cto.WorkerSettings, agent, snaps, goal,
                        CtoStrategyMemory.Shared.Index(CtoProjectControl.BuildEnabledTargets(workspace)), cto.KanbanMode));
                }
                if (handoff is not null)
                    parts.Add(CtoContextCompaction.FormatHandoffSection(handoff));
                parts.Add(report);
                return string.Join("\n\n", parts);
            },
            activity: "Synthèse du résultat…",
            withoutAnswer: () => CtoCompletions.Results(finished));
    }
}
