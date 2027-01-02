using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Mimpli.Windows.Markdown;
using Mimpli.Windows.Voice;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// The CTO page: a header band, the open workers, the conversation, and one composer.
/// Mirrors <c>Sources/ChatableModule/ChatableCTOViews.swift</c>.
/// </summary>
internal sealed partial class CtoPanel : IDisposable
{
    private const double ColumnWidth = 820;

    private readonly Window owner;
    private readonly WorkspaceState workspace;
    private readonly CtoWorkerManager workerManager;
    private readonly ChatableStore chatableStore;
    private readonly ChatableAgentClient agentClient = new();
    private readonly CtoScope scope;
    private readonly Func<IReadOnlyList<CtoScopeTarget>> getTargets;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;
    private readonly Func<IReadOnlyDictionary<string, string?>> getExtraEnv;
    private readonly Func<ExecutionLocation, uint> machineColor;
    private readonly Action queueSave;
    private readonly Action<string> openLink;

    private readonly Grid root = new();
    private readonly ScrollViewer transcriptScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        Focusable = false
    };
    private readonly StackPanel transcriptStack = new()
    {
        MaxWidth = ColumnWidth,
        Margin = new Thickness(24, 22, 24, 20)
    };
    private readonly StackPanel emptyState = new()
    {
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(24)
    };
    private readonly TextBox composer = Ui.ComposerField();
    private readonly TextBlock composerHint;
    private readonly Button sendButton;
    private readonly Button stopButton;

    private ChatableTranscriptDocument transcript;
    private IChatableTurnHandle? activeTurn;
    /// <summary>Messages dictated from other applications while CTO was answering.</summary>
    private readonly Queue<string> waiting = new();
    private ChatableMessage? streamingMessage;
    private MarkdownView? streamingMarkdownView;
    private TextBlock? streamingActivityText;
    private string liveActivity = "";
    private readonly DispatcherTimer streamThrottle;
    private bool disposed;

    internal FrameworkElement View => root;

    internal CtoPanel(
        Window owner,
        WorkspaceState workspace,
        CtoWorkerManager workerManager,
        ChatableStore chatableStore,
        CtoScope scope,
        Func<IReadOnlyList<CtoScopeTarget>> getTargets,
        Func<IReadOnlyList<string>> getWslDistributions,
        Func<IReadOnlyDictionary<string, string?>> getExtraEnv,
        Func<ExecutionLocation, uint> machineColor,
        Action queueSave,
        Action<string> openLink,
        DictationClient dictationClient,
        Action<ChatableAgentKind, string, ExecutionLocation> resumeInTerminal)
    {
        this.owner = owner;
        this.workspace = workspace;
        this.workerManager = workerManager;
        this.chatableStore = chatableStore;
        this.scope = scope;
        this.getTargets = getTargets;
        this.getWslDistributions = getWslDistributions;
        this.getExtraEnv = getExtraEnv;
        this.machineColor = machineColor;
        this.queueSave = queueSave;
        this.openLink = openLink;
        this.resumeInTerminal = resumeInTerminal;
        conversations = new CtoConversations(chatableStore, workspace.Cto);

        transcript = chatableStore.LoadTranscript(workspace.Cto.TabId);

        streamThrottle = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(60) };
        streamThrottle.Tick += (_, _) =>
        {
            streamThrottle.Stop();
            if (streamingMarkdownView is not null && streamingMessage is not null)
                streamingMarkdownView.SetMarkdown(streamingMessage.Text);
        };

        composer.Padding = new Thickness(18, 13, 4, 13);
        composerHint = Ui.Placeholder(composer, "");
        (sendButton, stopButton) = Ui.ComposerButtons(composer, SubmitFromComposer, StopAnswer);

        (dictation, dictationBar, microphoneButton) = BuildDictation(dictationClient);

        BuildLayout();
        BuildCommands();
        BuildCompletions();
        scope.Noticed += OnScopeNoticed;
        workerManager.Catalog.Changed += OnCatalogChanged;
        RefreshCatalog();
        RefreshHeaderControls();
        RenderWorkers();
        RenderTranscript();
    }

    internal void ApplyTheme()
    {
        RefreshHeaderControls();
        RenderWorkers();
        if (activeTurn is null)
            RenderTranscript();
    }

    internal void RefreshScope()
    {
        RefreshHeaderControls();
        RefreshSuggestions(changed: true);
        if (transcript.Messages.Count == 0)
            RenderTranscript();
    }

    internal void RefreshWorkersUi() => RenderWorkers();

    internal void RefreshRuntimeOptions() => RefreshHeaderControls();

    internal void FocusComposer() => composer.Focus();

    internal void InspectWorker(Guid workerId)
    {
        if (workerManager.FindWorker(workerId) is { } worker)
            ShowWorkerInspectorDialog(worker);
    }

    private void BuildLayout()
    {
        root.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        void Place(UIElement element, int row)
        {
            Grid.SetRow(element, row);
            root.Children.Add(element);
        }

        Place(BuildHeader(), 0);
        BuildWorkersStrip();
        Place(workersStrip, 1);
        transcriptScroll.Content = transcriptStack;
        Place(transcriptScroll, 2);
        Place(emptyState, 2);
        Place(suggestions.View, 2);

        composer.PreviewKeyDown += (_, e) =>
        {
            if (SteerSuggestions(e.Key))
            {
                e.Handled = true;
                return;
            }
            if (e.Key == Key.Enter && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
            {
                e.Handled = true;
                SubmitFromComposer();
            }
        };
        var foot = new StackPanel { Margin = new Thickness(24, 6, 24, 16) };
        foot.Children.Add(dictationNote);
        foot.Children.Add(Ui.ComposerFrame(BuildComposerContent()));
        Place(foot, 3);
    }

    private void RenderTranscript()
    {
        // Every new thread, compaction and finished turn renders the conversation again.
        RefreshContextGauge();
        transcriptStack.Children.Clear();
        var empty = transcript.Messages.Count == 0;
        emptyState.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        transcriptScroll.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        if (empty)
        {
            RenderEmptyState();
            return;
        }

        foreach (var message in transcript.Messages)
            transcriptStack.Children.Add(BuildMessageElement(message));
        foreach (var text in waiting)
            transcriptStack.Children.Add(WaitingBubble(text));
        transcriptScroll.ScrollToEnd();
    }

    private void RenderEmptyState()
    {
        emptyState.Children.Clear();
        var heading = Ui.Label("Que veux-tu faire avancer ?", size: 18, mono: true);
        heading.FontWeight = FontWeights.Medium;
        heading.HorizontalAlignment = HorizontalAlignment.Center;
        emptyState.Children.Add(heading);

        var targets = getTargets();
        if (targets.Count > 0)
        {
            var chips = new WrapPanel
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 12, 0, 0),
                MaxWidth = 560
            };
            const int shown = 6;
            foreach (var target in targets.Take(shown))
                chips.Children.Add(ScopeChip(target));
            if (targets.Count > shown)
            {
                var rest = Ui.Label($"+{targets.Count - shown}", size: 11.5, muted: true);
                rest.Margin = new Thickness(4, 0, 0, 0);
                chips.Children.Add(rest);
            }
            emptyState.Children.Add(chips);
        }

        var buttons = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 14, 0, 0)
        };
        buttons.Children.Add(Ui.PrimaryButton("Parler à CTO", FocusComposer));
        if (targets.Count > 0)
            buttons.Children.Add(Ui.Button("Faire le point", RequestBriefing));
        emptyState.Children.Add(buttons);
    }

    private Border ScopeChip(CtoScopeTarget target)
    {
        var remote = target.HostKind != HostKind.Local;
        var label = Ui.Label(target.EffectiveLabel, size: 11.5, muted: !remote);
        var chip = new Border
        {
            CornerRadius = new CornerRadius(10),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(8, 1, 8, 2),
            Margin = new Thickness(3, 0, 3, 6),
            Child = label
        };
        if (remote)
        {
            var accent = machineColor(new ExecutionLocation(target.HostKind, target.Directory, target.Distribution, target.ConnectionId));
            label.Foreground = Ui.Brush(accent);
            chip.BorderBrush = Ui.Brush(accent, 0.36);
        }
        else
        {
            chip.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
            chip.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        }
        return chip;
    }

    private FrameworkElement BuildMessageElement(ChatableMessage message)
    {
        if (message.Role == ChatableMessageRole.User)
            return UserBubble(message.Text);
        if (message.Role == ChatableMessageRole.System)
            return CtoContextCompaction.IsCompactionSeparator(message.Text)
                ? CompactionSeparatorLine(message.Text)
                : EventLine(message.Text);
        if (message == streamingMessage)
            return LiveAnswer(message);

        var container = new StackPanel { Margin = new Thickness(0, 0, 0, 22) };
        container.Children.Add(new MarkdownView(message.Text, openLink));
        if (!string.IsNullOrWhiteSpace(message.Error))
        {
            var error = Ui.Label(message.Error, size: 12.5);
            error.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
            error.TextWrapping = TextWrapping.Wrap;
            container.Children.Add(error);
        }
        return container;
    }

    /// <summary>An answer still being written, with what the agent is doing under it.</summary>
    private StackPanel LiveAnswer(ChatableMessage message)
    {
        var container = new StackPanel { Margin = new Thickness(0, 0, 0, 22) };
        streamingMarkdownView = new MarkdownView(message.Text, openLink);
        container.Children.Add(streamingMarkdownView);
        var activityRow = new DockPanel { Margin = new Thickness(0, 6, 0, 0) };
        var spinner = Ui.SignView(ActivitySign.Working, 14);
        spinner.Margin = new Thickness(0, 0, 8, 0);
        activityRow.Children.Add(spinner);
        streamingActivityText = Ui.Label(liveActivity, size: 12.5, muted: true);
        streamingActivityText.TextTrimming = TextTrimming.CharacterEllipsis;
        activityRow.Children.Add(streamingActivityText);
        container.Children.Add(activityRow);
        return container;
    }

    private static FrameworkElement UserBubble(string text)
    {
        var goal = CtoGoalCommand.Parse(text);
        var body = Ui.Label(goal.Body, size: 13.5);
        body.TextWrapping = TextWrapping.Wrap;
        body.LineHeight = 20;
        FrameworkElement content = body;
        if (goal.IsGoal)
        {
            var badge = GoalBadge();
            content = badge;
            if (goal.Body.Length > 0)
            {
                body.Margin = new Thickness(0, 4, 0, 0);
                content = new StackPanel { Children = { badge, body } };
            }
        }
        var bubble = new Border
        {
            MaxWidth = ColumnWidth * 0.75,
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(16, 9, 16, 10),
            Margin = new Thickness(60, 0, 0, 20),
            HorizontalAlignment = HorizontalAlignment.Right,
            Child = content
        };
        bubble.SetResourceReference(Border.BackgroundProperty, Ui.KeyMessage);
        return bubble;
    }

    private static FrameworkElement WaitingBubble(string text)
    {
        var bubble = UserBubble(text);
        bubble.Opacity = 0.55;
        return bubble;
    }

    private void RequestBriefing() => SendPrompt(CtoPromptBuilder.BriefingRequest);

    private void SubmitFromComposer()
    {
        var text = composer.Text.Trim();
        // These act on the window: no need to wait for the end of an answer.
        if (CtoCommands.ImmediateIn(text) is { } command)
        {
            composer.Text = "";
            Run(command.Action);
            return;
        }
        if (text.Length == 0)
            return;
        if (CtoContextCompaction.TryParseManualCommand(text, out var focus))
        {
            composer.Text = "";
            if (activeTurn is not null || isCompactingContext)
                waiting.Enqueue(text);
            else
                StartContextCompaction(workspace.Cto.AgentKind, focus);
            return;
        }
        if (activeTurn is not null || isCompactingContext)
            return;
        composer.Text = "";
        SendPrompt(text);
    }

    /// <summary>
    /// Sends a message without going through the composer, whatever page is shown.
    /// False when CTO is still answering: the message then leaves right after that answer.
    /// </summary>
    internal bool SendOrQueue(string text)
    {
        if (activeTurn is null && !isCompactingContext)
        {
            SendPrompt(text);
            return true;
        }
        waiting.Enqueue(text);
        if (!CtoContextCompaction.TryParseManualCommand(text, out _))
        {
            transcriptStack.Children.Add(WaitingBubble(text));
            transcriptScroll.ScrollToEnd();
        }
        return false;
    }

    private void ShowTurnRunning(bool running)
    {
        sendButton.Visibility = running ? Visibility.Collapsed : Visibility.Visible;
        stopButton.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
    }

    private void SendPrompt(string userPrompt)
    {
        if (activeTurn is not null || isCompactingContext)
            return;

        if (CtoContextCompaction.TryParseManualCommand(userPrompt, out var manualFocus))
        {
            StartContextCompaction(workspace.Cto.AgentKind, manualFocus);
            return;
        }

        if (ShouldAutoCompact(workspace.Cto.AgentKind))
        {
            var pending = new Queue<string>();
            pending.Enqueue(userPrompt);
            while (waiting.TryDequeue(out var existing))
                pending.Enqueue(existing);
            while (pending.TryDequeue(out var item))
                waiting.Enqueue(item);
            StartContextCompaction(workspace.Cto.AgentKind, focus: null);
            return;
        }

        var goal = CtoGoalCommand.Parse(userPrompt);
        goalActive = goal.IsGoal;
        // The conversation keeps the message as it was written.
        transcript.Messages.Add(new ChatableMessage
        {
            Role = ChatableMessageRole.User,
            Agent = workspace.Cto.AgentKind,
            Text = userPrompt
        });
        StartTurn((agent, isFirst, handoff) => CtoPromptBuilder.WrapUserPrompt(
            userPrompt: CtoCommands.Expand(goal, commands),
            tabId: workspace.Cto.TabId,
            targets: getTargets(),
            workers: workerManager.Workers,
            includeFullInstructions: workspace.Cto.TakeOutdatedInstructions(agent) || isFirst,
            detailedReplies: workspace.Cto.DetailedReplies,
            screenMode: workspace.Cto.ScreenAccessMode,
            peekabooStatus: CtoPeekabooBridge.Inspect(),
            workerSettings: workspace.Cto.WorkerSettings,
            orchestrator: agent,
            snapshots: workerManager.Catalog.Snapshots,
            goalMode: goal.IsGoal,
            compactionHandoff: handoff,
            strategyIndex: CtoStrategyMemory.Shared.Index(getTargets()),
            kanbanMode: workspace.Cto.KanbanMode));
    }

    /// <summary>Asks CTO. The prompt depends on its agent, and on whether that agent already knows the conversation.</summary>
    /// <param name="activity">Shown until the agent says what it does.</param>
    /// <param name="withoutAnswer">What the conversation shows when the agent could not answer.</param>
    private void StartTurn(
        Func<ChatableAgentKind, bool, CtoContextCompactionHandoff?, string> prompt,
        string activity = "Réflexion…",
        Func<string>? withoutAnswer = null)
    {
        liveActivity = activity;
        var cto = workspace.Cto;
        // Another agent can be chosen while this one answers.
        var agent = cto.AgentKind;
        var launch = CtoAgentChoices.Validate(
            agent, cto.GetModelOverride(agent), cto.GetEffortOverride(agent), workerManager.Catalog.Snapshots);
        var targets = getTargets();

        var (distribution, convId) = cto.NextTurn(agent, workerManager.Catalog.Snapshots.GetValueOrDefault(agent));
        var isFreshThread = string.IsNullOrWhiteSpace(convId);
        CtoContextCompactionHandoff? consumedHandoff = null;
        if (isFreshThread && transcript.PendingCompactionHandoff is { } pendingHandoff)
        {
            consumedHandoff = pendingHandoff;
            transcript.PendingCompactionHandoff = null;
        }
        activeTurnHandoff = consumedHandoff;

        var assistantMsg = new ChatableMessage
        {
            Role = ChatableMessageRole.Assistant,
            Agent = agent,
            Text = ""
        };
        transcript.Messages.Add(assistantMsg);
        streamingMessage = assistantMsg;
        chatableStore.SaveTranscript(cto.TabId, transcript);

        RenderTranscript();

        ShowTurnRunning(true);

        // Translated for WSL when the turn starts.
        var extraDirs = distribution is not null
            ? targets
                .Where(t => t.HostKind == HostKind.Local ||
                            (t.HostKind == HostKind.Wsl && string.Equals(t.Distribution, distribution, StringComparison.OrdinalIgnoreCase)))
                .Select(static t => t.Directory)
                .ToArray()
            : targets
                .Where(static t => t.HostKind == HostKind.Local && Directory.Exists(t.Directory))
                .Select(static t => t.Directory)
                .ToArray();

        var request = new ChatableTurnRequest(
            Agent: agent,
            Prompt: prompt(agent, isFreshThread, consumedHandoff),
            Location: cto.OrchestratorLocation,
            Connections: workspace.Connections,
            ConversationId: convId,
            TabId: cto.TabId,
            Model: launch.Model,
            Effort: launch.Effort,
            ExtraEnvironment: getExtraEnv(),
            AdditionalDirectories: extraDirs)
        {
            RuntimeDistribution = distribution
        };

        var buf = new StringBuilder();
        activeTurn = agentClient.StartTurn(
            request,
            update =>
            {
                _ = owner.Dispatcher.InvokeAsync(() =>
                {
                    if (disposed || streamingMessage != assistantMsg) return;
                    switch (update)
                    {
                        case ChatableStreamUpdate.RuntimeResolved runtime:
                            cto.SetConversationDistribution(agent, runtime.Distribution);
                            break;
                        case ChatableStreamUpdate.ConversationId cid:
                            cto.SetConversationId(agent, cid.Id);
                            queueSave();
                            break;
                        case ChatableStreamUpdate.TextDelta delta:
                            buf.Append(delta.Delta);
                            assistantMsg.Text = buf.ToString();
                            if (!streamThrottle.IsEnabled)
                                streamThrottle.Start();
                            break;
                        case ChatableStreamUpdate.Activity act:
                            if (streamingActivityText is not null)
                                streamingActivityText.Text = act.Label ?? "";
                            break;
                        case ChatableStreamUpdate.Usage usage:
                            transcript.MergeUsage(usage.Summary, agent);
                            RefreshContextGauge();
                            break;
                    }
                }, DispatcherPriority.Background);
            },
            outcome =>
            {
                _ = owner.Dispatcher.InvokeAsync(() =>
                {
                    // The answer of a conversation that was left has nowhere to go.
                    if (disposed || !transcript.Messages.Contains(assistantMsg)) return;
                    var usedHandoff = activeTurnHandoff;
                    // A stopped turn may end after the next one started: leave that one alone.
                    if (streamingMessage == assistantMsg)
                    {
                        streamThrottle.Stop();
                        activeTurn = null;
                        activeTurnHandoff = null;
                        streamingMessage = null;
                        streamingMarkdownView = null;
                        streamingActivityText = null;
                        ShowTurnRunning(false);
                    }

                    switch (outcome)
                    {
                        case ChatableTurnOutcome.Succeeded ok:
                            if (!string.IsNullOrWhiteSpace(ok.Result.ConversationId))
                                cto.SetConversationId(agent, ok.Result.ConversationId);
                            if (ok.Result.Usage is { } finalUsage)
                                transcript.MergeUsage(finalUsage, agent);
                            assistantMsg.Text = string.IsNullOrWhiteSpace(ok.Result.ResponseText)
                                ? buf.ToString()
                                : ok.Result.ResponseText;
                            _ = ExecuteInlineCtoActionsAsync(assistantMsg.Text);
                            break;
                        case ChatableTurnOutcome.Failed fail:
                            if (usedHandoff is not null &&
                                string.IsNullOrWhiteSpace(cto.GetConversationId(agent)) &&
                                transcript.PendingCompactionHandoff is null)
                            {
                                transcript.PendingCompactionHandoff = usedHandoff;
                            }
                            assistantMsg.Error = fail.ErrorMessage;
                            if (withoutAnswer is not null && string.IsNullOrWhiteSpace(assistantMsg.Text))
                                assistantMsg.Text = withoutAnswer();
                            break;
                        case ChatableTurnOutcome.Cancelled:
                            if (usedHandoff is not null &&
                                string.IsNullOrWhiteSpace(cto.GetConversationId(agent)) &&
                                transcript.PendingCompactionHandoff is null)
                            {
                                transcript.PendingCompactionHandoff = usedHandoff;
                            }
                            if (string.IsNullOrWhiteSpace(assistantMsg.Text))
                                assistantMsg.Text = "_Réponse arrêtée._";
                            break;
                    }

                    chatableStore.SaveTranscript(cto.TabId, transcript);
                    RenderTranscript();
                    queueSave();
                    if (activeTurn is not null || isCompactingContext)
                        return;
                    if (outcome is ChatableTurnOutcome.Succeeded && ShouldAutoCompact(agent))
                    {
                        StartContextCompaction(agent, focus: null);
                        return;
                    }
                    if (waiting.TryDequeue(out var next))
                        SendPrompt(next);
                    // After a stop, CTO stays quiet until the next message or the next worker.
                    else if (outcome is not ChatableTurnOutcome.Cancelled)
                        ReportCompletions();
                }, DispatcherPriority.Background);
            });
    }

    private async Task ExecuteInlineCtoActionsAsync(string markdown)
    {
        var directives = CtoActionBlockParser.Parse(markdown);
        foreach (var directive in directives)
        {
            try
            {
                switch (directive)
                {
                    case CtoActionDirective.Spawn sp:
                        await workerManager.SpawnWorkerAsync(new CtoWorkerSpawnOptions(
                            Prompt: sp.Prompt,
                            Name: sp.Name,
                            Path: sp.Path,
                            Agent: sp.Agent,
                            Model: sp.Model,
                            Effort: sp.Effort,
                            Isolated: sp.Isolated,
                            TargetId: sp.TargetId,
                            ComputerUse: sp.ComputerUse));
                        break;
                    case CtoActionDirective.Send sd:
                        workerManager.SendToWorker(sd.WorkerId, sd.Prompt);
                        break;
                    case CtoActionDirective.Stop st:
                        workerManager.StopWorker(st.WorkerId);
                        break;
                }
            }
            catch
            {
                // Surface errors on next turn if needed.
            }
        }
    }

    internal bool IsRunning => activeTurn is not null || isCompactingContext;
    internal IReadOnlyList<string> QueuedPromptsSnapshot => [.. waiting];
    internal IReadOnlyList<ChatableMessage> TranscriptMessages => transcript.Messages;
    internal string? LiveStreamingActivity => activeTurn is not null ? streamingActivityText?.Text : (isCompactingContext ? "Compaction du contexte…" : null);

    internal void StopCurrentTurn() => StopAnswer();

    private void StopAnswer()
    {
        goalActive = false;
        CancelContextCompaction();
        CancelTurn();
    }

    private void CancelTurn()
    {
        activeTurn?.Cancel();
        activeTurn = null;
        ShowTurnRunning(isCompactingContext);
    }

    private void OnScopeNoticed(string message)
    {
        if (!disposed && workspace.Preferences.HideSidebar)
            ShowDictationNote(message);
    }

    public void Dispose()
    {
        disposed = true;
        scope.Noticed -= OnScopeNoticed;
        workerManager.Catalog.Changed -= OnCatalogChanged;
        streamThrottle.Stop();
        CancelContextCompaction();
        activeTurn?.Cancel();
        dictationNoteTimer.Stop();
        completionTimer.Stop();
        dictation.Dispose();
    }
}
