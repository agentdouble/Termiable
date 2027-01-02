using System.Collections.Specialized;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Microsoft.Win32;
using Mimpli.Windows.Cto;
using Mimpli.Windows.Markdown;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Chatable;

internal sealed class ChatablePanel : IDisposable
{
    private readonly Window owner;
    private readonly SessionState session;
    private readonly ChatableTabState tabState;
    private readonly WorkspaceState workspace;
    private readonly ChatableStore store;
    private readonly ChatableAgentClient client = new();
    private readonly Action queueSave;
    private readonly Action stateChanged;
    private readonly Action<string, string, ExecutionLocation> resumeInTerminal;
    private readonly Action<string> openLink;

    private readonly ChoiceBox agentBox = new("Agent") { Width = 112 };
    /// <summary>For a Windows folder, the WSL distribution each agent runs in; none for Windows.</summary>
    private readonly Dictionary<ChatableAgentKind, string?> runtimeDistributions = [];
    private readonly ComboBox modelCombo = new() { MinWidth = 130, MaxWidth = 210, Margin = new Thickness(8, 0, 6, 0) };
    private readonly ComboBox effortCombo = new() { MinWidth = 92, MaxWidth = 130, Margin = new Thickness(0, 0, 6, 0) };
    private readonly Button historyBtn;

    private readonly ScrollViewer transcriptScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
    };
    private readonly StackPanel transcriptStack = new()
    {
        MaxWidth = 820,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        Margin = new Thickness(24, 20, 24, 24)
    };
    private readonly Button scrollToBottomBtn;

    private readonly Border queuedBar = new()
    {
        CornerRadius = new CornerRadius(6),
        BorderThickness = new Thickness(1),
        Padding = new Thickness(10, 6, 10, 6),
        Margin = new Thickness(0, 0, 0, 6),
        Visibility = Visibility.Collapsed
    };
    private readonly StackPanel queuedItemsStack = new();

    private readonly WrapPanel pendingAttachmentsPanel = new() { Margin = new Thickness(0, 0, 0, 6), Visibility = Visibility.Collapsed };
    private readonly TextBox composer = Ui.ComposerField();
    private readonly TextBlock composerHint;
    private readonly Popup autocompletePopup = new()
    {
        Placement = PlacementMode.Top,
        StaysOpen = false,
        AllowsTransparency = true
    };
    private readonly ListBox autocompleteList = new() { MinWidth = 340, MaxHeight = 230 };

    private readonly TextBlock usageGaugeText = new() { FontSize = 11.5, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button stopTurnBtn;
    private readonly Button sendTurnBtn;

    private readonly DispatcherTimer streamRenderThrottle;
    private ChatableTranscriptDocument transcript;
    private readonly List<ChatableImageAttachment> pendingAttachments = [];
    private readonly List<ChatableQueuedPrompt> queuedPrompts = [];
    private readonly List<string> promptHistory = [];
    private int historyCursor = -1;
    private string draftBeforeHistory = "";

    private IReadOnlyList<string> indexedFiles = [];
    private IReadOnlyList<ChatableSlashCommand> slashCommands = ChatableAutocomplete.BuiltInCommands;
    private ChatableAutocompleteTrigger? activeTrigger;
    private IReadOnlyList<ChatableAutocompleteItem> activeSuggestions = [];

    private IChatableTurnHandle? activeTurn;
    private ChatableMessage? streamingMessage;
    private MarkdownView? streamingMarkdownView;
    private TextBlock? streamingActivityHeader;
    private Border? streamingLiveOutputCard;
    private TextBlock? streamingLiveOutputText;
    private string? currentLiveActivity;
    private string? currentLiveOutput;

    private AgentProgramState liveAgentState = AgentProgramState.Idle;
    private DateTimeOffset activitySince = DateTimeOffset.UtcNow;
    private bool turnRunning;
    private bool pinnedToBottom = true;
    private bool suppressPickers;
    private bool suppressAutocomplete;
    private int configLoadVersion;
    private ChatableAgentConfigSnapshot? shownConfig;
    private bool disposed;

    internal Grid View { get; } = new();
    internal ChatableTabState TabState => tabState;

    internal ChatablePanel(
        Window owner,
        SessionState session,
        ChatableTabState tabState,
        WorkspaceState workspace,
        ChatableStore store,
        Action queueSave,
        Action stateChanged,
        Action<string, string, ExecutionLocation> resumeInTerminal,
        Action<string> openLink)
    {
        this.owner = owner;
        this.session = session;
        this.tabState = tabState;
        this.workspace = workspace;
        this.store = store;
        this.queueSave = queueSave;
        this.stateChanged = stateChanged;
        this.resumeInTerminal = resumeInTerminal;
        this.openLink = openLink;

        if (string.IsNullOrWhiteSpace(tabState.Directory))
            tabState.Directory = session.Location.Directory;

        transcript = store.LoadTranscript(tabState.Id);
        RebuildPromptHistoryFromTranscript();

        streamRenderThrottle = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromMilliseconds(55)
        };
        streamRenderThrottle.Tick += (_, _) =>
        {
            streamRenderThrottle.Stop();
            FlushStreamingMarkdown();
        };

        historyBtn = Ui.IconButton(Icons.History, ShowHistoryMenu, "Conversations de ce dossier", iconSize: 16);
        scrollToBottomBtn = Ui.Button(Ui.StrokeIcon(Icons.ChevronDown, 14), ScrollToBottom, "Revenir en bas");
        composer.Padding = new Thickness(8, 13, 4, 13);
        composerHint = Ui.Placeholder(composer, "");
        (sendTurnBtn, stopTurnBtn) = Ui.ComposerButtons(composer, SubmitFromComposer, CancelActiveTurn);
        composer.TextChanged += (_, _) => UpdateComposerButtons();

        BuildLayout();
        RenderTranscript();
        RefreshAgentConfigPickers();
        UpdateUsageGauge();

        View.Loaded += (_, _) =>
        {
            _ = RefreshAutocompleteIndexesAsync();
            TryReattachDetachedRemoteRun();
        };
    }

    internal ExecutionLocation EffectiveLocation =>
        session.Location with { Directory = string.IsNullOrWhiteSpace(tabState.Directory) ? session.Location.Directory : tabState.Directory };

    internal LiveChatableAgentInfo GetLiveAgentInfo()
    {
        var kind = SessionAgentKindExtensions.Parse(tabState.GetAgentKind().ToWireName());
        return new LiveChatableAgentInfo(
            TabId: tabState.Id,
            Agent: kind,
            State: liveAgentState,
            ConversationTitle: tabState.GetTabTitle(),
            ActivitySince: activitySince);
    }

    internal void FocusComposer() => composer.Focus();

    internal void ApplyTheme() => RenderTranscript();

    internal void SendExternalPrompt(string promptText)
    {
        if (string.IsNullOrWhiteSpace(promptText))
            return;
        DispatchOrQueuePrompt(promptText.Trim(), []);
    }

    private void BuildLayout()
    {
        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);

        var dock = new DockPanel();

        // Toolbar: who answers on the left, what to do with the conversation on the right.
        var toolbar = new Border
        {
            Height = 44,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 0, 8, 0)
        };
        toolbar.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var toolbarRow = new DockPanel();
        var rightActions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        rightActions.Children.Add(historyBtn);
        rightActions.Children.Add(Ui.IconButton(Icons.Terminal, ResumeCurrentInTerminal, "Reprendre dans un terminal", iconSize: 16));
        rightActions.Children.Add(Ui.IconButton(Icons.Plus, StartNewConversation, "Nouvelle conversation"));
        DockPanel.SetDock(rightActions, Dock.Right);
        toolbarRow.Children.Add(rightActions);

        var leftControls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        agentBox.Chosen += value => SwitchAgent(ChatableAgentExtensions.ParseAgent(value));
        leftControls.Children.Add(agentBox);

        modelCombo.SelectionChanged += (_, _) =>
        {
            if (suppressPickers || modelCombo.SelectedItem is not OptionItem selected)
                return;
            ChooseModel(selected.Id);
        };
        effortCombo.SelectionChanged += (_, _) =>
        {
            if (suppressPickers || effortCombo.SelectedItem is not OptionItem selected)
                return;
            tabState.SetEffortOverride(tabState.GetAgentKind(), selected.Id);
            queueSave();
        };

        leftControls.Children.Add(modelCombo);
        leftControls.Children.Add(effortCombo);
        toolbarRow.Children.Add(leftControls);
        toolbar.Child = toolbarRow;
        DockPanel.SetDock(toolbar, Dock.Top);
        dock.Children.Add(toolbar);

        // Composer: one frame holds the attachments, the field and its actions.
        var composerColumn = new StackPanel { MaxWidth = 820, Margin = new Thickness(24, 6, 24, 10) };
        queuedBar.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
        queuedBar.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        queuedBar.Child = queuedItemsStack;
        composerColumn.Children.Add(queuedBar);

        var attachBtn = Ui.IconButton(Icons.Attach, PickImageAttachments, "Joindre une image", iconSize: 17, size: 32);
        var composerStack = new StackPanel();
        pendingAttachmentsPanel.Margin = new Thickness(12, 10, 12, 0);
        composerStack.Children.Add(pendingAttachmentsPanel);
        composerStack.Children.Add(Ui.ComposerRow(attachBtn, composer, composerHint, sendTurnBtn, stopTurnBtn));
        composerColumn.Children.Add(Ui.ComposerFrame(composerStack));

        // Autocomplete popup attached above composer
        autocompletePopup.PlacementTarget = composer;
        var popupCard = Ui.Card(autocompleteList, padding: new Thickness(2), margin: new Thickness(0));
        autocompletePopup.Child = popupCard;
        autocompleteList.MouseLeftButtonUp += (_, _) => AcceptSelectedAutocomplete();

        DataObject.AddPastingHandler(composer, OnComposerPasting);
        composer.TextChanged += (_, _) => UpdateAutocompletePopup();
        composer.SelectionChanged += (_, _) => UpdateAutocompletePopup();
        composer.PreviewKeyDown += OnComposerPreviewKeyDown;

        var info = new DockPanel { Margin = new Thickness(12, 7, 12, 0), LastChildFill = true };
        usageGaugeText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        DockPanel.SetDock(usageGaugeText, Dock.Right);
        info.Children.Add(usageGaugeText);
        var folderIcon = Ui.MutedIcon(Icons.Folder, 12);
        folderIcon.Margin = new Thickness(0, 0, 6, 0);
        info.Children.Add(folderIcon);
        var folder = Ui.Label(tabState.GetFolderName(), size: 11.5, muted: true);
        folder.ToolTip = EffectiveLocation.Directory;
        folder.TextTrimming = TextTrimming.CharacterEllipsis;
        info.Children.Add(folder);
        composerColumn.Children.Add(info);
        DockPanel.SetDock(composerColumn, Dock.Bottom);
        dock.Children.Add(composerColumn);

        // Center transcript ScrollViewer + Floating "↓ Bas" button
        transcriptScroll.Content = transcriptStack;
        transcriptScroll.ScrollChanged += (_, e) =>
        {
            var distanceFromBottom = transcriptScroll.ExtentHeight - (transcriptScroll.VerticalOffset + transcriptScroll.ViewportHeight);
            if (e.ExtentHeightChange == 0)
                pinnedToBottom = distanceFromBottom <= 42;
            else if (pinnedToBottom)
                transcriptScroll.ScrollToEnd();

            scrollToBottomBtn.Visibility = pinnedToBottom ? Visibility.Collapsed : Visibility.Visible;
        };

        var transcriptOverlay = new Grid();
        transcriptOverlay.Children.Add(transcriptScroll);
        scrollToBottomBtn.HorizontalAlignment = HorizontalAlignment.Right;
        scrollToBottomBtn.VerticalAlignment = VerticalAlignment.Bottom;
        scrollToBottomBtn.Margin = new Thickness(0, 0, 24, 14);
        scrollToBottomBtn.Visibility = Visibility.Collapsed;
        transcriptOverlay.Children.Add(scrollToBottomBtn);

        dock.Children.Add(transcriptOverlay);
        View.Children.Add(dock);
        SyncAgentButtonSelection();
    }

    private void SwitchAgent(ChatableAgentKind nextAgent)
    {
        if (tabState.GetAgentKind() == nextAgent)
            return;
        tabState.SetAgentKind(nextAgent);
        SyncAgentButtonSelection();
        RefreshAgentConfigPickers();
        UpdateUsageGauge();
        stateChanged();
        queueSave();
    }

    private void SyncAgentButtonSelection()
    {
        var current = tabState.GetAgentKind();
        agentBox.Show([.. CtoAgentChoices.Agents.Select(static kind => new ChoiceBox.Choice(kind.DisplayTitle(), kind.ToWireName()))], current.ToWireName());
        composerHint.Text = $"Écrire à {current.DisplayTitle()}…";
    }

    /// <summary>
    /// An answer in progress shows stop, until something is typed: sending then queues the message.
    /// </summary>
    private void UpdateComposerButtons()
    {
        var hasDraft = !string.IsNullOrWhiteSpace(composer.Text) || pendingAttachments.Count > 0;
        var showStop = turnRunning && !hasDraft;
        stopTurnBtn.Visibility = showStop ? Visibility.Visible : Visibility.Collapsed;
        sendTurnBtn.Visibility = showStop ? Visibility.Collapsed : Visibility.Visible;
        sendTurnBtn.IsEnabled = hasDraft;
    }

    private void RefreshAgentConfigPickers()
    {
        var agent = tabState.GetAgentKind();
        var req = ++configLoadVersion;

        if (EffectiveLocation.Kind == HostKind.Local)
            ApplyConfigSnapshot(ChatableAgentConfig.LoadLocalQuick(agent));
        else
            ApplyConfigSnapshot(new ChatableAgentConfigSnapshot(agent, null, null, [], ChatableAgentConfig.DefaultEfforts(agent)));

        _ = Task.Run(async () =>
        {
            var resolved = await ChatableAgentConfig.ResolveAsync(
                agent,
                EffectiveLocation,
                workspace.Connections,
                includeCliDiscovery: true).ConfigureAwait(false);

            _ = View.Dispatcher.InvokeAsync(() =>
            {
                if (!disposed && req == configLoadVersion && tabState.GetAgentKind() == agent)
                    ApplyConfigSnapshot(resolved);
            }, DispatcherPriority.Background);
        });
    }

    private void ChooseModel(string? value)
    {
        var agent = tabState.GetAgentKind();
        if (!CtoChoices.TryModel(owner, value, out var chosen))
        {
            if (shownConfig is not null) ApplyConfigSnapshot(shownConfig);
            return;
        }
        tabState.SetModelOverride(agent, chosen);
        // A Claude model may refuse the recorded effort: it would go to the CLI all the same.
        if (agent == ChatableAgentKind.Claude && shownConfig is not null && tabState.GetEffortOverride(agent) is { } effort &&
            CtoAgentChoices.AcceptedEffort(agent, chosen, effort, shownConfig) is null)
        {
            tabState.SetEffortOverride(agent, null);
        }
        if (shownConfig is not null) ApplyConfigSnapshot(shownConfig);
        UpdateUsageGauge();
        queueSave();
    }

    private void ApplyConfigSnapshot(ChatableAgentConfigSnapshot config)
    {
        shownConfig = config;
        suppressPickers = true;
        var agent = config.Agent;
        if (config.Distribution is not null) runtimeDistributions.TryAdd(agent, config.Distribution);

        // Models
        var modelOverride = tabState.GetModelOverride(agent);
        modelCombo.Items.Clear();
        var defaultModelLabel = string.IsNullOrEmpty(config.ConfiguredModel)
            ? "Modèle par défaut"
            : $"Par défaut ({config.ConfiguredModel})";
        var defaultModelOpt = new OptionItem(null, defaultModelLabel);
        modelCombo.Items.Add(defaultModelOpt);

        OptionItem? chosenModel = defaultModelOpt;
        var seenModels = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var m in config.AvailableModels)
        {
            if (!seenModels.Add(m.Id)) continue;
            var item = new OptionItem(m.Id, m.Label);
            modelCombo.Items.Add(item);
            if (modelOverride is not null && string.Equals(m.Id, modelOverride, StringComparison.OrdinalIgnoreCase))
                chosenModel = item;
        }
        if (modelOverride is not null && chosenModel == defaultModelOpt)
        {
            chosenModel = new OptionItem(modelOverride, modelOverride);
            modelCombo.Items.Add(chosenModel);
        }
        if (agent == ChatableAgentKind.Claude)
            modelCombo.Items.Add(new OptionItem(ClaudeModelCatalog.CustomModelValue, ClaudeModelCatalog.CustomModelTitle));
        modelCombo.SelectedItem = chosenModel;

        // Efforts
        var effortOverride = tabState.GetEffortOverride(agent);
        effortCombo.Items.Clear();
        var defaultEffortLabel = string.IsNullOrEmpty(config.ConfiguredEffort)
            ? "Effort auto"
            : $"Auto ({ChatableAgentConfig.FormatEffortLabel(config.ConfiguredEffort)})";
        var defaultEffortOpt = new OptionItem(null, defaultEffortLabel);
        effortCombo.Items.Add(defaultEffortOpt);

        OptionItem? chosenEffort = defaultEffortOpt;
        var efforts = agent == ChatableAgentKind.Claude
            ? CtoAgentChoices.Efforts(agent, modelOverride ?? config.ConfiguredModel, config)
            : config.AvailableEfforts;
        foreach (var eff in efforts)
        {
            var item = new OptionItem(eff, ChatableAgentConfig.FormatEffortLabel(eff));
            effortCombo.Items.Add(item);
            if (effortOverride is not null && string.Equals(eff, effortOverride, StringComparison.OrdinalIgnoreCase))
                chosenEffort = item;
        }
        effortCombo.SelectedItem = chosenEffort;
        suppressPickers = false;
    }

    // -------------------------------------------------------------------------
    // History, New & Resume in Terminal
    // -------------------------------------------------------------------------

    private void ShowHistoryMenu()
    {
        var location = EffectiveLocation;
        var archived = store.LoadHistory(location);
        var items = new List<object>();

        if (archived.Count == 0)
        {
            var empty = new MenuItem { Header = "Aucune conversation archivée", IsEnabled = false };
            items.Add(empty);
        }
        else
        {
            foreach (var entry in archived.Take(ChatableStore.MaxHistoryEntriesPerFolder))
            {
                var captured = entry;
                var label = $"{captured.Agent.DisplayTitle()} · {captured.Title} ({captured.UpdatedAt.ToLocalTime():d MMM HH:mm})";
                items.Add(Ui.Item(label, () => RestoreArchivedConversation(captured)));
            }
            items.Add(new Separator());
            items.Add(Ui.Item("Effacer l’historique", () =>
            {
                if (Ui.Confirm(owner, "Chatable", "Effacer l’historique Chatable de ce dossier ?", "Effacer", destructive: true))
                    store.ClearHistory(location);
            }));
        }

        Ui.Menu(historyBtn, [.. items]);
    }

    private void RestoreArchivedConversation(ChatableArchivedConversation archived)
    {
        if (activeTurn is not null)
            CancelActiveTurn();

        if (transcript.Messages.Count > 0)
            store.ArchiveTabTranscript(EffectiveLocation, tabState, transcript);

        transcript = store.RestoreConversation(archived, tabState);
        RebuildPromptHistoryFromTranscript();
        SyncAgentButtonSelection();
        RefreshAgentConfigPickers();
        RenderTranscript();
        UpdateUsageGauge();
        stateChanged();
        queueSave();
    }

    private void StartNewConversation()
    {
        if (activeTurn is not null)
            CancelActiveTurn();

        if (transcript.Messages.Count > 0)
            store.ArchiveTabTranscript(EffectiveLocation, tabState, transcript);

        tabState.ConversationIds.Clear();
        tabState.Title = null;
        transcript = new ChatableTranscriptDocument();
        store.SaveTranscript(tabState.Id, transcript);
        liveAgentState = AgentProgramState.Idle;
        activitySince = DateTimeOffset.UtcNow;

        RenderTranscript();
        UpdateUsageGauge();
        stateChanged();
        queueSave();
        composer.Focus();
    }

    private void ResumeCurrentInTerminal()
    {
        var agent = tabState.GetAgentKind();
        var convId = tabState.GetConversationId(agent) ?? "";
        var location = EffectiveLocation;
        // The conversation is where the agent answered from.
        if (location.Kind == HostKind.Local && runtimeDistributions.GetValueOrDefault(agent) is { } distribution)
            location = new ExecutionLocation(HostKind.Wsl, location.Directory, distribution);
        resumeInTerminal(agent.ToWireName(), convId, location);
    }

    // -------------------------------------------------------------------------
    // Clipboard Image Paste, File Attachments & Autocomplete
    // -------------------------------------------------------------------------

    private void OnComposerPasting(object sender, DataObjectPastingEventArgs e)
    {
        if (TryCaptureClipboardImages())
        {
            e.CancelCommand();
            e.Handled = true;
        }
    }

    private bool TryCaptureClipboardImages()
    {
        try
        {
            if (Clipboard.ContainsImage() && Clipboard.GetImage() is { } bitmapSource)
            {
                using var ms = new MemoryStream();
                var encoder = new PngBitmapEncoder();
                encoder.Frames.Add(BitmapFrame.Create(bitmapSource));
                encoder.Save(ms);
                var attachment = store.SaveAttachmentBytes(
                    tabState.Id,
                    ms.ToArray(),
                    $"screenshot-{DateTime.Now:HHmmss}.png",
                    "png");
                pendingAttachments.Add(attachment);
                RenderPendingAttachments();
                return true;
            }

            if (Clipboard.ContainsFileDropList())
            {
                StringCollection files = Clipboard.GetFileDropList();
                var addedAny = false;
                foreach (var file in files)
                {
                    if (!string.IsNullOrWhiteSpace(file) && ChatableImageAttachment.IsSupportedExtension(file) && File.Exists(file))
                    {
                        pendingAttachments.Add(store.CopyAttachmentFile(tabState.Id, file));
                        addedAny = true;
                    }
                }
                if (addedAny)
                {
                    RenderPendingAttachments();
                    return true;
                }
            }
        }
        catch
        {
            // Fall through to text paste if clipboard image decode fails.
        }
        return false;
    }

    private void PickImageAttachments()
    {
        var dialog = new OpenFileDialog
        {
            Title = "Joindre une image",
            Multiselect = true,
            Filter = "Images (*.png;*.jpg;*.jpeg;*.webp;*.gif;*.bmp;*.tiff;*.heic)|*.png;*.jpg;*.jpeg;*.webp;*.gif;*.bmp;*.tif;*.tiff;*.heic"
        };
        if (dialog.ShowDialog(owner) != true)
            return;

        foreach (var path in dialog.FileNames)
        {
            try
            {
                pendingAttachments.Add(store.CopyAttachmentFile(tabState.Id, path));
            }
            catch
            {
                // Skip unreadable files.
            }
        }
        RenderPendingAttachments();
        composer.Focus();
    }

    private void RenderPendingAttachments()
    {
        UpdateComposerButtons();
        pendingAttachmentsPanel.Children.Clear();
        pendingAttachmentsPanel.Visibility = pendingAttachments.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (var att in pendingAttachments)
        {
            var captured = att;
            var chip = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(6, 4, 6, 4),
                Margin = new Thickness(0, 0, 6, 4)
            };
            chip.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
            chip.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

            var row = new StackPanel { Orientation = Orientation.Horizontal };
            if (TryLoadThumbnail(captured.LocalPath, 36) is { } thumb)
            {
                thumb.Margin = new Thickness(0, 0, 6, 0);
                row.Children.Add(thumb);
            }
            row.Children.Add(Ui.Label(captured.Filename, size: 11.5));

            var removeBtn = Ui.FlatButton("✕", () =>
            {
                pendingAttachments.Remove(captured);
                store.CleanupUnusedAttachments([captured], transcript, pendingAttachments, queuedPrompts, EffectiveLocation);
                RenderPendingAttachments();
            }, "Retirer cette image");
            removeBtn.MinHeight = 20;
            removeBtn.Padding = new Thickness(4, 0, 4, 0);
            removeBtn.Margin = new Thickness(4, 0, 0, 0);
            row.Children.Add(removeBtn);

            chip.Child = row;
            pendingAttachmentsPanel.Children.Add(chip);
        }
    }

    private async Task RefreshAutocompleteIndexesAsync()
    {
        var location = EffectiveLocation;
        var filesTask = ChatableAutocomplete.IndexFilesAsync(location, workspace.Connections);
        var cmdsTask = ChatableAutocomplete.DiscoverSlashCommandsAsync(location, workspace.Connections);
        await Task.WhenAll(filesTask, cmdsTask).ConfigureAwait(false);
        if (disposed) return;

        var files = await filesTask.ConfigureAwait(false);
        var cmds = await cmdsTask.ConfigureAwait(false);
        _ = View.Dispatcher.InvokeAsync(() =>
        {
            if (disposed) return;
            indexedFiles = files;
            slashCommands = cmds;
        }, DispatcherPriority.Background);
    }

    private void UpdateAutocompletePopup()
    {
        if (suppressAutocomplete)
            return;

        activeTrigger = ChatableAutocomplete.DetectTrigger(composer.Text, composer.CaretIndex);
        if (activeTrigger is null)
        {
            autocompletePopup.IsOpen = false;
            activeSuggestions = [];
            return;
        }

        if (activeTrigger.Kind == ChatableTriggerKind.File)
        {
            var matched = ChatableAutocomplete.FilterFiles(indexedFiles, activeTrigger.Query, limit: 9);
            activeSuggestions = matched.Select(ChatableAutocompleteItem.ForFile).ToArray();
        }
        else
        {
            var matched = ChatableAutocomplete.FilterSlashCommands(slashCommands, activeTrigger.Query, limit: 9);
            activeSuggestions = matched.Select(ChatableAutocompleteItem.ForSlash).ToArray();
        }

        if (activeSuggestions.Count == 0)
        {
            autocompletePopup.IsOpen = false;
            return;
        }

        autocompleteList.Items.Clear();
        foreach (var item in activeSuggestions)
        {
            var row = new DockPanel();
            if (!string.IsNullOrEmpty(item.Subtitle))
            {
                var sub = Ui.Label(item.Subtitle, size: 11, muted: true);
                sub.Margin = new Thickness(12, 0, 0, 0);
                DockPanel.SetDock(sub, Dock.Right);
                row.Children.Add(sub);
            }
            var prefix = item.Kind == ChatableTriggerKind.File ? "@" : "";
            row.Children.Add(Ui.Label(prefix + item.Title, size: 12.5, bold: true, mono: true));
            autocompleteList.Items.Add(row);
        }
        autocompleteList.SelectedIndex = 0;
        autocompletePopup.IsOpen = true;
    }

    private void AcceptSelectedAutocomplete()
    {
        var idx = autocompleteList.SelectedIndex;
        if (idx < 0 || idx >= activeSuggestions.Count || activeTrigger is null)
            return;

        var chosen = activeSuggestions[idx];
        autocompletePopup.IsOpen = false;

        if (chosen.Kind == ChatableTriggerKind.Slash && chosen.SlashCommand is { } cmd)
        {
            switch (cmd.Action)
            {
                case ChatableSlashActionKind.NewConversation:
                    ClearComposerText();
                    StartNewConversation();
                    return;
                case ChatableSlashActionKind.OpenHistory:
                    ClearComposerText();
                    ShowHistoryMenu();
                    return;
                case ChatableSlashActionKind.OpenModelPicker:
                    ClearComposerText();
                    modelCombo.IsDropDownOpen = true;
                    return;
                case ChatableSlashActionKind.OpenEffortPicker:
                    ClearComposerText();
                    effortCombo.IsDropDownOpen = true;
                    return;
                case ChatableSlashActionKind.OpenTerminal:
                    ClearComposerText();
                    ResumeCurrentInTerminal();
                    return;
            }
        }

        var token = chosen.Kind == ChatableTriggerKind.File && chosen.RelativePath is not null
            ? ChatableAutocomplete.FormatFileMention(chosen.RelativePath, EffectiveLocation.Directory, EffectiveLocation.UsesWindowsPaths) + " "
            : (chosen.SlashCommand?.Command ?? chosen.Title) + " ";

        suppressAutocomplete = true;
        var (nextText, nextCaret) = ChatableAutocomplete.ApplyReplacement(composer.Text, activeTrigger, token);
        composer.Text = nextText;
        composer.CaretIndex = nextCaret;
        suppressAutocomplete = false;
        composer.Focus();
    }

    private void ClearComposerText()
    {
        suppressAutocomplete = true;
        composer.Text = "";
        suppressAutocomplete = false;
    }

    private void OnComposerPreviewKeyDown(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;

        // Ctrl+V screenshot paste check before TextBox consumes paste
        if (Keyboard.Modifiers == ModifierKeys.Control && key == Key.V)
        {
            if (TryCaptureClipboardImages())
            {
                e.Handled = true;
                return;
            }
        }

        // Autocomplete keyboard navigation
        if (autocompletePopup.IsOpen && activeSuggestions.Count > 0)
        {
            if (key == Key.Down)
            {
                autocompleteList.SelectedIndex = (autocompleteList.SelectedIndex + 1) % activeSuggestions.Count;
                autocompleteList.ScrollIntoView(autocompleteList.SelectedItem);
                e.Handled = true;
                return;
            }
            if (key == Key.Up)
            {
                autocompleteList.SelectedIndex = (autocompleteList.SelectedIndex - 1 + activeSuggestions.Count) % activeSuggestions.Count;
                autocompleteList.ScrollIntoView(autocompleteList.SelectedItem);
                e.Handled = true;
                return;
            }
            if (key is Key.Tab or Key.Enter && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
            {
                AcceptSelectedAutocomplete();
                e.Handled = true;
                return;
            }
            if (key == Key.Escape)
            {
                autocompletePopup.IsOpen = false;
                e.Handled = true;
                return;
            }
        }

        // Enter submits, Shift+Enter inserts newline
        if (key == Key.Enter && Keyboard.Modifiers == ModifierKeys.None)
        {
            SubmitFromComposer();
            e.Handled = true;
            return;
        }

        // Up / Down prompt history when on first / last line
        if (Keyboard.Modifiers == ModifierKeys.None && promptHistory.Count > 0)
        {
            var currentLine = composer.GetLineIndexFromCharacterIndex(composer.CaretIndex);
            var lastLine = Math.Max(0, composer.LineCount - 1);

            if (key == Key.Up && currentLine == 0)
            {
                if (historyCursor < 0)
                {
                    draftBeforeHistory = composer.Text;
                    historyCursor = promptHistory.Count - 1;
                }
                else if (historyCursor > 0)
                {
                    historyCursor--;
                }
                SetComposerFromHistory(promptHistory[historyCursor]);
                e.Handled = true;
                return;
            }

            if (key == Key.Down && currentLine == lastLine && historyCursor >= 0)
            {
                if (historyCursor + 1 < promptHistory.Count)
                {
                    historyCursor++;
                    SetComposerFromHistory(promptHistory[historyCursor]);
                }
                else
                {
                    historyCursor = -1;
                    SetComposerFromHistory(draftBeforeHistory);
                }
                e.Handled = true;
            }
        }
    }

    private void SetComposerFromHistory(string text)
    {
        suppressAutocomplete = true;
        composer.Text = text;
        composer.CaretIndex = text.Length;
        suppressAutocomplete = false;
    }

    private void RebuildPromptHistoryFromTranscript()
    {
        promptHistory.Clear();
        foreach (var msg in transcript.Messages)
        {
            if (msg.Role == ChatableMessageRole.User && !string.IsNullOrWhiteSpace(msg.Text))
                promptHistory.Add(msg.Text);
        }
        historyCursor = -1;
    }

    // -------------------------------------------------------------------------
    // Turn Execution, Streaming & Queued Prompts
    // -------------------------------------------------------------------------

    private void SubmitFromComposer()
    {
        var raw = composer.Text.Trim();
        if (raw.Length == 0 && pendingAttachments.Count == 0)
            return;

        // Immediate UI slash command actions
        var lower = raw.ToLowerInvariant();
        if (pendingAttachments.Count == 0)
        {
            if (lower is "/new" or "/clear") { ClearComposerText(); StartNewConversation(); return; }
            if (lower == "/history") { ClearComposerText(); ShowHistoryMenu(); return; }
            if (lower == "/model") { ClearComposerText(); modelCombo.IsDropDownOpen = true; return; }
            if (lower == "/effort") { ClearComposerText(); effortCombo.IsDropDownOpen = true; return; }
            if (lower == "/terminal") { ClearComposerText(); ResumeCurrentInTerminal(); return; }
        }

        var attachments = pendingAttachments.ToList();
        pendingAttachments.Clear();
        RenderPendingAttachments();
        ClearComposerText();
        historyCursor = -1;

        if (raw.Length > 0)
            promptHistory.Add(raw);

        DispatchOrQueuePrompt(raw, attachments);
    }

    private void DispatchOrQueuePrompt(string rawPrompt, IReadOnlyList<ChatableImageAttachment> attachments)
    {
        if (activeTurn is not null)
        {
            queuedPrompts.Add(new ChatableQueuedPrompt(rawPrompt, attachments));
            RenderQueuedPromptsBar();
            return;
        }

        StartTurnNow(rawPrompt, attachments);
    }

    private void RenderQueuedPromptsBar()
    {
        queuedItemsStack.Children.Clear();
        queuedBar.Visibility = queuedPrompts.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (queuedPrompts.Count == 0)
            return;

        queuedItemsStack.Children.Add(Ui.Label($"En file d’attente ({queuedPrompts.Count})", size: 11.5, muted: true, bold: true));
        foreach (var item in queuedPrompts)
        {
            var captured = item;
            var row = new DockPanel { Margin = new Thickness(0, 3, 0, 0) };
            var cancel = Ui.FlatButton("✕", () =>
            {
                queuedPrompts.Remove(captured);
                store.CleanupUnusedAttachments(captured.Attachments, transcript, pendingAttachments, queuedPrompts, EffectiveLocation);
                RenderQueuedPromptsBar();
            }, "Retirer de la file");
            cancel.MinHeight = 20;
            cancel.Padding = new Thickness(5, 0, 5, 0);
            DockPanel.SetDock(cancel, Dock.Right);
            row.Children.Add(cancel);

            var preview = string.IsNullOrWhiteSpace(captured.Text)
                ? $"[{captured.Attachments.Count} image(s)]"
                : captured.Text.Replace('\n', ' ');
            var lbl = Ui.Label(preview, size: 12);
            lbl.TextTrimming = TextTrimming.CharacterEllipsis;
            row.Children.Add(lbl);
            queuedItemsStack.Children.Add(row);
        }
    }

    private void StartTurnNow(string rawPrompt, IReadOnlyList<ChatableImageAttachment> attachments)
    {
        var agent = tabState.GetAgentKind();
        var location = EffectiveLocation;
        var expandedPrompt = ChatableAutocomplete.ExpandSlashPrompt(rawPrompt, slashCommands, isRemoteSsh: location.Kind == HostKind.Ssh);

        var userMessage = new ChatableMessage
        {
            Role = ChatableMessageRole.User,
            Agent = agent,
            Text = rawPrompt,
            Attachments = [.. attachments],
            CreatedAt = DateTimeOffset.UtcNow
        };
        transcript.Messages.Add(userMessage);

        if (string.IsNullOrWhiteSpace(tabState.Title) && !string.IsNullOrWhiteSpace(rawPrompt))
        {
            var cleanTitle = rawPrompt.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries).FirstOrDefault()?.Trim() ?? "";
            if (cleanTitle.Length > 48) cleanTitle = cleanTitle[..46].TrimEnd() + "…";
            if (cleanTitle.Length > 0)
                tabState.Title = cleanTitle;
        }

        var assistantMessage = new ChatableMessage
        {
            Role = ChatableMessageRole.Assistant,
            Agent = agent,
            Text = "",
            CreatedAt = DateTimeOffset.UtcNow
        };
        transcript.Messages.Add(assistantMessage);
        store.SaveTranscript(tabState.Id, transcript);

        pinnedToBottom = true;
        BeginTurnUi(assistantMessage);

        var request = new ChatableTurnRequest(
            Agent: agent,
            Prompt: expandedPrompt,
            Location: location,
            Connections: workspace.Connections,
            ConversationId: tabState.GetConversationId(agent),
            TabId: tabState.Id,
            ImagePaths: attachments.Select(static a => a.LocalPath).ToArray(),
            Model: tabState.GetModelOverride(agent),
            Effort: tabState.GetEffortOverride(agent));

        activeTurn = client.StartTurn(
            request,
            update => _ = View.Dispatcher.InvokeAsync(() => HandleStreamUpdate(agent, assistantMessage, update), DispatcherPriority.Background),
            outcome => _ = View.Dispatcher.InvokeAsync(() => HandleTurnCompleted(agent, assistantMessage, outcome), DispatcherPriority.Background));
    }

    private void TryReattachDetachedRemoteRun()
    {
        if (activeTurn is not null ||
            EffectiveLocation.Kind != HostKind.Ssh ||
            transcript.ActiveRemoteRun is not { } remoteRun ||
            string.IsNullOrWhiteSpace(remoteRun.RunId))
        {
            return;
        }

        var targetMsg = transcript.Messages.FirstOrDefault(m => m.Id == remoteRun.MessageId);
        if (targetMsg is null)
        {
            targetMsg = new ChatableMessage
            {
                Id = remoteRun.MessageId,
                Role = ChatableMessageRole.Assistant,
                Agent = remoteRun.Agent,
                CreatedAt = DateTimeOffset.UtcNow
            };
            transcript.Messages.Add(targetMsg);
        }

        var agent = remoteRun.Agent;
        BeginTurnUi(targetMsg);

        var reattachReq = ChatableTurnRequest.ForRemoteReattach(
            remoteRun,
            EffectiveLocation,
            workspace.Connections,
            conversationId: tabState.GetConversationId(agent),
            tabId: tabState.Id,
            model: tabState.GetModelOverride(agent),
            effort: tabState.GetEffortOverride(agent),
            initialResponseText: targetMsg.Text);

        activeTurn = client.StartTurn(
            reattachReq,
            update => _ = View.Dispatcher.InvokeAsync(() => HandleStreamUpdate(agent, targetMsg, update), DispatcherPriority.Background),
            outcome => _ = View.Dispatcher.InvokeAsync(() => HandleTurnCompleted(agent, targetMsg, outcome), DispatcherPriority.Background));
    }

    private void BeginTurnUi(ChatableMessage assistantMessage)
    {
        streamingMessage = assistantMessage;
        currentLiveActivity = "Réflexion en cours…";
        currentLiveOutput = null;
        turnRunning = true;
        UpdateComposerButtons();
        liveAgentState = AgentProgramState.Working;
        activitySince = DateTimeOffset.UtcNow;
        RenderTranscript();
        ScrollToBottom();
        stateChanged();
    }

    private void HandleStreamUpdate(ChatableAgentKind agent, ChatableMessage message, ChatableStreamUpdate update)
    {
        if (disposed) return;

        switch (update)
        {
            case ChatableStreamUpdate.RuntimeResolved runtime:
                runtimeDistributions[agent] = runtime.Distribution;
                break;

            case ChatableStreamUpdate.ConversationId cid:
                tabState.SetConversationId(agent, cid.Id);
                queueSave();
                break;

            case ChatableStreamUpdate.TextDelta delta:
                message.Text += delta.Delta;
                if (!streamRenderThrottle.IsEnabled)
                    streamRenderThrottle.Start();
                break;

            case ChatableStreamUpdate.Activity act:
                currentLiveActivity = act.Label;
                UpdateStreamingActivityVisuals();
                break;

            case ChatableStreamUpdate.ActivityLog log:
                if (!string.IsNullOrWhiteSpace(log.Entry))
                {
                    message.Activities.Add(log.Entry);
                    UpdateStreamingActivityVisuals();
                }
                break;

            case ChatableStreamUpdate.LiveOutput live:
                currentLiveOutput = live.Preview;
                UpdateStreamingLiveOutputVisuals();
                break;

            case ChatableStreamUpdate.Usage usage:
                transcript.MergeUsage(usage.Summary, agent);
                UpdateUsageGauge();
                break;

            case ChatableStreamUpdate.QuestionPrompts prompts:
                message.PromptChoices = [.. prompts.Prompts];
                break;

            case ChatableStreamUpdate.RemoteRunStarted started:
                transcript.ActiveRemoteRun = new ChatableRemoteRunRef(started.RunId, agent, message.Id, 0);
                store.SaveTranscript(tabState.Id, transcript);
                break;

            case ChatableStreamUpdate.RemoteRunProgress prog:
                transcript.ActiveRemoteRun = new ChatableRemoteRunRef(prog.RunId, agent, message.Id, prog.StdoutOffset);
                store.SaveTranscript(tabState.Id, transcript);
                break;
        }
    }

    private void FlushStreamingMarkdown()
    {
        if (streamingMessage is not null && streamingMarkdownView is not null)
        {
            streamingMarkdownView.SetMarkdown(streamingMessage.Text);
            if (pinnedToBottom)
                transcriptScroll.ScrollToEnd();
        }
    }

    private void UpdateStreamingActivityVisuals()
    {
        if (streamingActivityHeader is null || streamingMessage is null)
            return;

        var stepCount = streamingMessage.Activities.Count;
        var label = !string.IsNullOrWhiteSpace(currentLiveActivity)
            ? $"◌ {currentLiveActivity}" + (stepCount > 0 ? $" ({stepCount} étapes)" : "")
            : (stepCount > 0 ? $"▸ {stepCount} étape(s) d’outils" : "◌ En cours…");
        streamingActivityHeader.Text = label;
    }

    private void UpdateStreamingLiveOutputVisuals()
    {
        if (streamingLiveOutputCard is null || streamingLiveOutputText is null)
            return;

        if (string.IsNullOrWhiteSpace(currentLiveOutput))
        {
            streamingLiveOutputCard.Visibility = Visibility.Collapsed;
            streamingLiveOutputText.Text = "";
        }
        else
        {
            streamingLiveOutputText.Text = currentLiveOutput.TrimEnd();
            streamingLiveOutputCard.Visibility = Visibility.Visible;
            if (pinnedToBottom)
                transcriptScroll.ScrollToEnd();
        }
    }

    private void HandleTurnCompleted(ChatableAgentKind agent, ChatableMessage message, ChatableTurnOutcome outcome)
    {
        if (disposed) return;

        streamRenderThrottle.Stop();
        activeTurn = null;
        streamingMessage = null;
        streamingMarkdownView = null;
        streamingActivityHeader = null;
        streamingLiveOutputCard = null;
        streamingLiveOutputText = null;
        currentLiveActivity = null;
        currentLiveOutput = null;
        transcript.ActiveRemoteRun = null;
        turnRunning = false;
        UpdateComposerButtons();

        switch (outcome)
        {
            case ChatableTurnOutcome.Succeeded ok:
                if (!string.IsNullOrWhiteSpace(ok.Result.ConversationId))
                    tabState.SetConversationId(agent, ok.Result.ConversationId);
                if (!string.IsNullOrEmpty(ok.Result.ResponseText))
                    message.Text = ok.Result.ResponseText;
                if (ok.Result.Usage is not null)
                    transcript.MergeUsage(ok.Result.Usage, agent);
                if (ok.Result.PromptChoices.Count > 0)
                    message.PromptChoices = [.. ok.Result.PromptChoices];
                else if (message.PromptChoices.Count == 0)
                    message.PromptChoices = [.. ChatableQuestionDetector.DetectFallbackChoices(message.Text)];

                liveAgentState = message.PromptChoices.Count > 0
                    ? AgentProgramState.Approval
                    : AgentProgramState.Done;
                break;

            case ChatableTurnOutcome.Failed fail:
                message.Error = fail.ErrorMessage;
                liveAgentState = AgentProgramState.Error;
                break;

            case ChatableTurnOutcome.Cancelled:
                if (string.IsNullOrWhiteSpace(message.Text))
                    message.Error = "Génération interrompue.";
                liveAgentState = AgentProgramState.Idle;
                break;
        }

        activitySince = DateTimeOffset.UtcNow;
        store.SaveTranscript(tabState.Id, transcript);
        UpdateUsageGauge();
        RenderTranscript();
        if (pinnedToBottom)
            ScrollToBottom();
        stateChanged();
        queueSave();

        // Automatically dequeue next prompt if any
        if (queuedPrompts.Count > 0 && outcome is not ChatableTurnOutcome.Cancelled)
        {
            var next = queuedPrompts[0];
            queuedPrompts.RemoveAt(0);
            RenderQueuedPromptsBar();
            StartTurnNow(next.Text, next.Attachments);
        }
    }

    private void CancelActiveTurn()
    {
        activeTurn?.Cancel();
    }

    private void ScrollToBottom()
    {
        pinnedToBottom = true;
        scrollToBottomBtn.Visibility = Visibility.Collapsed;
        transcriptScroll.ScrollToEnd();
    }

    private void UpdateUsageGauge()
    {
        var agent = tabState.GetAgentKind();
        var modelHint = tabState.GetModelOverride(agent);
        var usage = transcript.GetUsage(agent);
        var compact = usage?.CompactDisplay(agent, modelHint);
        usageGaugeText.Text = compact ?? "";
        usageGaugeText.ToolTip = usage is { HasData: true } ? usage.DetailedTooltip(agent, modelHint) : null;
    }

    // -------------------------------------------------------------------------
    // Transcript Rendering
    // -------------------------------------------------------------------------

    private void RenderTranscript()
    {
        transcriptStack.Children.Clear();
        streamingMarkdownView = null;
        streamingActivityHeader = null;
        streamingLiveOutputCard = null;
        streamingLiveOutputText = null;

        if (transcript.Messages.Count == 0)
        {
            var welcome = new StackPanel
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 80, 0, 40)
            };
            var agent = tabState.GetAgentKind();
            var iconHost = Ui.AgentIcon(agent.ToWireName(), 28);
            iconHost.HorizontalAlignment = HorizontalAlignment.Center;
            iconHost.Margin = new Thickness(0, 0, 0, 12);
            welcome.Children.Add(iconHost);

            var title = Ui.Label($"{agent.DisplayTitle()} · {tabState.GetFolderName()}", size: 16, bold: true);
            title.HorizontalAlignment = HorizontalAlignment.Center;
            welcome.Children.Add(title);

            var hint = Ui.Label("Utilisez @fichier pour référencer le code, /commande pour les skills, ou Ctrl+V pour coller une capture.", size: 12.5, muted: true);
            hint.HorizontalAlignment = HorizontalAlignment.Center;
            hint.Margin = new Thickness(0, 6, 0, 0);
            welcome.Children.Add(hint);

            transcriptStack.Children.Add(welcome);
            return;
        }

        for (var i = 0; i < transcript.Messages.Count; i++)
        {
            var msg = transcript.Messages[i];
            var isLatest = i == transcript.Messages.Count - 1;
            if (msg.Role == ChatableMessageRole.User)
                transcriptStack.Children.Add(RenderUserBubble(msg));
            else
                transcriptStack.Children.Add(RenderAssistantTurn(msg, isLatest));
        }
    }

    private FrameworkElement RenderUserBubble(ChatableMessage msg)
    {
        var bubble = new Border
        {
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(16, 9, 16, 10),
            Margin = new Thickness(60, 0, 0, 20),
            HorizontalAlignment = HorizontalAlignment.Right,
            MaxWidth = 615
        };
        bubble.SetResourceReference(Border.BackgroundProperty, Ui.KeyMessage);

        var body = new StackPanel();
        if (msg.Attachments.Count > 0)
        {
            var gallery = new WrapPanel { Margin = new Thickness(0, 0, 0, string.IsNullOrEmpty(msg.Text) ? 0 : 8) };
            foreach (var att in msg.Attachments)
            {
                if (TryLoadThumbnail(att.LocalPath, 140) is { } img)
                {
                    var frame = new Border
                    {
                        CornerRadius = new CornerRadius(6),
                        ClipToBounds = true,
                        Margin = new Thickness(0, 0, 6, 4),
                        Cursor = Cursors.Hand,
                        ToolTip = att.Filename,
                        Child = img
                    };
                    var path = att.LocalPath;
                    frame.MouseLeftButtonUp += (_, _) =>
                    {
                        if (File.Exists(path))
                        {
                            try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); } catch { }
                        }
                    };
                    gallery.Children.Add(frame);
                }
            }
            body.Children.Add(gallery);
        }

        if (!string.IsNullOrEmpty(msg.Text))
        {
            var text = new TextBlock
            {
                Text = msg.Text,
                FontFamily = Ui.SansFont,
                FontSize = 13.5,
                LineHeight = 19.5,
                TextWrapping = TextWrapping.Wrap
            };
            text.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);
            body.Children.Add(text);
        }

        bubble.Child = body;
        return bubble;
    }

    private FrameworkElement RenderAssistantTurn(ChatableMessage msg, bool isLatest)
    {
        var isStreamingThis = ReferenceEquals(msg, streamingMessage);
        var container = new StackPanel { Margin = new Thickness(0, 2, 0, 18) };

        // Agent header
        var agent = msg.Agent ?? tabState.GetAgentKind();
        var headerRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 6) };
        headerRow.Children.Add(Ui.AgentIcon(agent.ToWireName(), 13));
        var nameLbl = Ui.Label(agent.DisplayTitle(), size: 12.5, bold: true);
        nameLbl.Margin = new Thickness(6, 0, 8, 0);
        headerRow.Children.Add(nameLbl);
        headerRow.Children.Add(Ui.Label(msg.CreatedAt.ToLocalTime().ToString("HH:mm"), size: 11, muted: true));
        container.Children.Add(headerRow);

        // Collapsible tool-step summary
        if (isStreamingThis || msg.Activities.Count > 0)
        {
            var stepBox = new StackPanel { Margin = new Thickness(0, 0, 0, 8) };
            var detailsPanel = new StackPanel
            {
                Margin = new Thickness(12, 4, 0, 4),
                Visibility = Visibility.Collapsed
            };
            foreach (var step in msg.Activities)
            {
                var line = Ui.Label("• " + step, size: 11.5, muted: true, mono: true);
                line.TextWrapping = TextWrapping.Wrap;
                line.Margin = new Thickness(0, 1, 0, 1);
                detailsPanel.Children.Add(line);
            }

            var headerText = new TextBlock
            {
                FontFamily = Ui.SansFont,
                FontSize = 12,
                Cursor = Cursors.Hand
            };
            headerText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
            headerText.Text = isStreamingThis
                ? (!string.IsNullOrWhiteSpace(currentLiveActivity) ? $"◌ {currentLiveActivity}" : "◌ Réflexion en cours…")
                : $"▸ {msg.Activities.Count} étape(s) d’outils";

            headerText.MouseLeftButtonUp += (_, _) =>
            {
                if (detailsPanel.Children.Count == 0 && msg.Activities.Count > 0)
                {
                    foreach (var s in msg.Activities)
                        detailsPanel.Children.Add(Ui.Label("• " + s, size: 11.5, muted: true, mono: true));
                }
                if (detailsPanel.Children.Count == 0) return;
                var open = detailsPanel.Visibility != Visibility.Visible;
                detailsPanel.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
                if (!isStreamingThis)
                    headerText.Text = $"{(open ? "▾" : "▸")} {msg.Activities.Count} étape(s) d’outils";
            };

            if (isStreamingThis)
                streamingActivityHeader = headerText;

            stepBox.Children.Add(headerText);
            stepBox.Children.Add(detailsPanel);
            container.Children.Add(stepBox);
        }

        // Transient 6-line live tool output card (active turn only)
        if (isStreamingThis)
        {
            var outText = new TextBlock
            {
                FontFamily = Ui.MonoFont,
                FontSize = 11.5,
                LineHeight = 16.5,
                TextWrapping = TextWrapping.NoWrap
            };
            outText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
            var outCard = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10, 7, 10, 7),
                Margin = new Thickness(0, 0, 0, 8),
                Visibility = string.IsNullOrWhiteSpace(currentLiveOutput) ? Visibility.Collapsed : Visibility.Visible,
                Child = outText
            };
            outCard.SetResourceReference(Border.BackgroundProperty, Ui.KeyInput);
            outCard.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
            if (!string.IsNullOrWhiteSpace(currentLiveOutput))
                outText.Text = currentLiveOutput.TrimEnd();

            streamingLiveOutputCard = outCard;
            streamingLiveOutputText = outText;
            container.Children.Add(outCard);
        }

        // Rich Markdown body
        var mdView = new MarkdownView(msg.Text, openLink);
        if (isStreamingThis)
            streamingMarkdownView = mdView;
        container.Children.Add(mdView);

        // Error card
        if (!string.IsNullOrWhiteSpace(msg.Error))
        {
            var errText = Ui.Label(msg.Error, size: 12.5);
            errText.TextWrapping = TextWrapping.Wrap;
            errText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
            var errCard = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10, 7, 10, 7),
                Margin = new Thickness(0, 8, 0, 0),
                Child = errText
            };
            errCard.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
            errCard.SetResourceReference(Border.BorderBrushProperty, Ui.KeyAttention);
            container.Children.Add(errCard);
        }

        // Clickable ask_question / trailing choice buttons on latest assistant message
        if (isLatest && !isStreamingThis && msg.PromptChoices.Count > 0)
        {
            var choicesStack = new StackPanel { Margin = new Thickness(0, 10, 0, 0) };
            foreach (var promptGroup in msg.PromptChoices)
            {
                if (!string.IsNullOrWhiteSpace(promptGroup.Question))
                {
                    var qLabel = Ui.Label(promptGroup.Question, size: 12.5, muted: true, bold: true);
                    qLabel.TextWrapping = TextWrapping.Wrap;
                    qLabel.Margin = new Thickness(0, 0, 0, 5);
                    choicesStack.Children.Add(qLabel);
                }

                var wrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 6) };
                foreach (var opt in promptGroup.Options)
                {
                    var capturedValue = opt.Value;
                    var btn = opt.IsRecommended
                        ? Ui.PrimaryButton(opt.Label, () => DispatchOrQueuePrompt(capturedValue, []), capturedValue)
                        : Ui.Button(opt.Label, () => DispatchOrQueuePrompt(capturedValue, []), capturedValue);
                    btn.Margin = new Thickness(0, 0, 6, 6);
                    wrap.Children.Add(btn);
                }
                choicesStack.Children.Add(wrap);
            }
            container.Children.Add(choicesStack);
        }

        return container;
    }

    private static Image? TryLoadThumbnail(string path, int decodePixelHeight)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
            return null;
        try
        {
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.DecodePixelHeight = decodePixelHeight;
            bmp.UriSource = new Uri(path);
            bmp.EndInit();
            bmp.Freeze();
            return new Image
            {
                Source = bmp,
                MaxHeight = decodePixelHeight,
                MaxWidth = decodePixelHeight * 1.6,
                Stretch = Stretch.Uniform
            };
        }
        catch
        {
            return null;
        }
    }

    private sealed record OptionItem(string? Id, string Label)
    {
        public override string ToString() => Label;
    }

    internal void Dispose(bool detachRemoteOnly)
    {
        if (disposed) return;
        disposed = true;
        streamRenderThrottle.Stop();
        autocompletePopup.IsOpen = false;
        if (detachRemoteOnly)
            activeTurn?.Detach();
        else
            activeTurn?.Cancel();
    }

    public void Dispose() => Dispose(detachRemoteOnly: false);
}
