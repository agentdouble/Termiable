using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;

namespace Mimpli.Windows.Cto;

// Transparent CTO context compaction & thread rotation (auto threshold + manual `/compact`).
// Mirrors `Sources/ChatableModule/ChatableView+CTOCompaction.swift`.
internal sealed partial class CtoPanel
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
        var (distribution, convId) = cto.NextTurn(agent, workerManager.Catalog.Snapshots.GetValueOrDefault(agent));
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
        ShowTurnRunning(true);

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
            _ = owner.Dispatcher.InvokeAsync(() =>
            {
                if (disposed || activeCompactionToken != token) return;
                var handle = activeCompactionHandle;
                activeCompactionHandle = null;
                handle?.Cancel();
                FinishContextCompaction(token, agent, rawSummary: null, focus, previousTokens);
            }, DispatcherPriority.Background);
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
            ExtraEnvironment: getExtraEnv())
        {
            RuntimeDistribution = distribution
        };

        activeCompactionHandle = agentClient.StartTurn(
            request,
            static _ => { /* Deliberately silent: never pollutes chat timeline or usage. */ },
            outcome =>
            {
                _ = owner.Dispatcher.InvokeAsync(() =>
                {
                    if (disposed || activeCompactionToken != token) return;
                    var summary = outcome is ChatableTurnOutcome.Succeeded ok ? ok.Result.ResponseText : null;
                    FinishContextCompaction(token, agent, summary, focus, previousTokens);
                }, DispatcherPriority.Background);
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
        ShowTurnRunning(false);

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
        ShowTurnRunning(activeTurn is not null);
    }

    private void DrainPostCompactionQueues()
    {
        if (activeTurn is not null || isCompactingContext)
            return;
        if (waiting.TryDequeue(out var next))
            SendPrompt(next);
        else
            ReportCompletions();
    }

    private static FrameworkElement CompactionSeparatorLine(string text)
    {
        var grid = new Grid { Margin = new Thickness(0, 6, 0, 14) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var left = new Border { Height = 1, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
        left.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
        var label = Ui.Label(text, size: 11, muted: true);
        label.VerticalAlignment = VerticalAlignment.Center;
        var right = new Border { Height = 1, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 0, 0, 0) };
        right.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);

        Grid.SetColumn(left, 0);
        Grid.SetColumn(label, 1);
        Grid.SetColumn(right, 2);
        grid.Children.Add(left);
        grid.Children.Add(label);
        grid.Children.Add(right);
        return grid;
    }
}
