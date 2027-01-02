using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

// Transparent CTO context compaction & thread rotation (auto threshold + manual `/compact`).
// Mirrors `Sources/ChatableModule/ChatableView+CTOCompaction.swift` and `CtoPanel.Compaction.cs`.
internal sealed partial class LinuxCtoView
{
    private bool isCompactingContext;
    private IChatableTurnHandle? activeCompactionHandle;
    private CancellationTokenSource? compactionTimeoutCts;
    private Guid? activeCompactionToken;
    private CtoContextCompactionHandoff? activeTurnHandoff;

    private string? EffectiveModelHint(ChatableAgentKind agent) =>
        workspace.Cto.GetModelOverride(agent) ?? workerManager.Catalog.Snapshots.GetValueOrDefault(agent)?.ConfiguredModel;

    private bool ShouldAutoCompact(ChatableAgentKind agent)
    {
        if (isCompactingContext || string.IsNullOrWhiteSpace(workspace.Cto.GetConversationId(agent)))
            return false;
        var evaluation = CtoContextCompaction.Evaluate(
            transcript.GetUsage(agent),
            agent,
            EffectiveModelHint(agent),
            workspace.Cto.AutoCompactThresholdTokens);
        return evaluation.ShouldCompact;
    }

    private void StartContextCompaction(ChatableAgentKind agent, string? focus)
    {
        if (activeTurn is not null || isCompactingContext)
            return;

        var cto = workspace.Cto;
        var convId = cto.GetConversationId(agent);
        var previousTokens = CtoContextCompaction.ContextLoadTokens(transcript.GetUsage(agent));
        var hasMessages = transcript.Messages.Any(static m => m.Role is ChatableMessageRole.User or ChatableMessageRole.Assistant);

        if (string.IsNullOrWhiteSpace(convId) && !hasMessages && previousTokens == 0)
        {
            DrainPostCompactionQueues();
            return;
        }

        var token = Guid.NewGuid();
        isCompactingContext = true;
        activeCompactionToken = token;
        SetRunningUi(true, "Compaction du contexte…");

        if (string.IsNullOrWhiteSpace(convId))
        {
            FinishContextCompaction(token, agent, rawSummary: null, focus, previousTokens);
            return;
        }

        var launch = CtoAgentChoices.Validate(
            agent, cto.GetModelOverride(agent), cto.GetEffortOverride(agent), workerManager.Catalog.Snapshots);

        var timeoutCts = new CancellationTokenSource();
        compactionTimeoutCts = timeoutCts;
        _ = Task.Delay(CtoContextCompaction.DefaultSummaryTimeout, timeoutCts.Token).ContinueWith(t =>
        {
            if (t.IsCanceled) return;
            GtkUi.Dispatch(() =>
            {
                if (disposed || activeCompactionToken != token) return;
                var handle = activeCompactionHandle;
                activeCompactionHandle = null;
                handle?.Cancel();
                FinishContextCompaction(token, agent, rawSummary: null, focus, previousTokens);
            });
        }, TaskScheduler.Default);

        var request = new ChatableTurnRequest(
            Agent: agent,
            Prompt: CtoContextCompaction.SummarizationPrompt(focus),
            Location: cto.OrchestratorLocation,
            Connections: workspace.Connections,
            ConversationId: convId,
            TabId: cto.TabId,
            Model: launch.Model,
            Effort: launch.Effort,
            ExtraEnvironment: extraEnvProvider());

        activeCompactionHandle = agentClient.StartTurn(
            request,
            static _ => { /* Deliberately silent: never pollutes chat timeline, usage, or notifications. */ },
            outcome =>
            {
                GtkUi.Dispatch(() =>
                {
                    if (disposed || activeCompactionToken != token) return;
                    var summary = outcome is ChatableTurnOutcome.Succeeded ok ? ok.Result.ResponseText : null;
                    FinishContextCompaction(token, agent, summary, focus, previousTokens);
                });
            });
    }

    private void FinishContextCompaction(
        Guid token,
        ChatableAgentKind agent,
        string? rawSummary,
        string? focus,
        int previousTokens)
    {
        if (activeCompactionToken != token)
            return;

        activeCompactionToken = null;
        compactionTimeoutCts?.Cancel();
        compactionTimeoutCts?.Dispose();
        compactionTimeoutCts = null;
        activeCompactionHandle = null;
        isCompactingContext = false;
        SetRunningUi(false, "");

        var handoff = CtoContextCompaction.MakeHandoff(
            rawSummary,
            transcript.Messages,
            workerManager.Workers,
            focus,
            previousTokens);

        workspace.Cto.SetConversationId(agent, null);
        workspace.Cto.ConversationDistributions.Remove(agent.ToWireName());
        transcript.ClearUsage(agent);
        transcript.PendingCompactionHandoff = handoff;
        transcript.Messages.Add(new ChatableMessage
        {
            Role = ChatableMessageRole.System,
            Text = CtoContextCompaction.SeparatorText(previousTokens)
        });

        chatableStore.SaveTranscript(workspace.Cto.TabId, transcript);
        RenderTranscript();
        queueSave();

        DrainPostCompactionQueues();
    }

    private void CancelContextCompaction()
    {
        if (!isCompactingContext && activeCompactionHandle is null && compactionTimeoutCts is null)
            return;
        activeCompactionToken = null;
        compactionTimeoutCts?.Cancel();
        compactionTimeoutCts?.Dispose();
        compactionTimeoutCts = null;
        var handle = activeCompactionHandle;
        activeCompactionHandle = null;
        isCompactingContext = false;
        handle?.Cancel();
        SetRunningUi(activeTurn is not null, liveActivity);
    }

    private void DrainPostCompactionQueues()
    {
        if (activeTurn is not null || isCompactingContext)
            return;
        if (queuedPrompts.Count > 0)
        {
            var next = queuedPrompts[0];
            queuedPrompts.RemoveAt(0);
            RenderQueuedPrompts();
            SubmitPrompt(next.Text, [.. next.Attachments]);
        }
        else
        {
            ReportCompletions();
        }
    }

    private static nint BuildCompactionSeparatorWidget(string text)
    {
        var row = GtkUi.Box(vertical: false, spacing: 10);
        var left = GtkUi.Divider();
        var right = GtkUi.Divider();
        LinuxNative.tl_gtk_widget_set_expand(left, 1, 0);
        LinuxNative.tl_gtk_widget_set_expand(right, 1, 0);
        LinuxNative.tl_gtk_widget_set_align(left, 0, 3);
        LinuxNative.tl_gtk_widget_set_align(right, 0, 3);
        LinuxNative.tl_gtk_box_append(row, left);
        LinuxNative.tl_gtk_box_append(row, GtkUi.Label(text, cssClass: "tl-muted tl-small"));
        LinuxNative.tl_gtk_box_append(row, right);
        return row;
    }
}
