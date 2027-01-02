using System.Text;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Markdown;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Chatable;

internal sealed class LinuxChatableView : IDisposable
{
    private readonly ChatableTabState model;
    private readonly SessionState session;
    private readonly ChatableStore store;
    private readonly ChatableAgentClient client = new();
    private readonly nint parentWindow;
    private readonly Func<IReadOnlyList<SshConnection>> connectionsProvider;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Action<ChatableTabState, string> onResumeInTerminal;
    private readonly Action onChanged;

    private readonly Dictionary<ChatableAgentKind, nint> agentButtons = [];
    private readonly nint modelDropdown;
    private readonly nint effortDropdown;
    private readonly nint usageLabel;
    private readonly nint historyBtn;
    private readonly nint transcriptScroll;
    private readonly nint transcriptColumn;
    private readonly nint liveStatusRow;
    private readonly nint liveStatusLabel;
    private readonly nint liveOutputCard;
    private readonly nint liveOutputText;
    private readonly nint queuedBar;
    private readonly nint attachmentsBar;
    private readonly nint autocompleteBox;
    private readonly nint composerTextView;
    private readonly nint sendStopBtn;

    private ChatableTranscriptDocument transcript;
    private readonly List<ChatableImageAttachment> pendingAttachments = [];
    private readonly List<ChatableQueuedPrompt> queuedPrompts = [];
    private readonly List<string> promptHistory = [];
    private readonly HashSet<Guid> expandedActivityMsgIds = [];

    private IReadOnlyList<ChatableModelOption> availableModels = [];
    private IReadOnlyList<string> availableEfforts = [];
    private IReadOnlyList<string> indexedFiles = [];
    private IReadOnlyList<ChatableSlashCommand> slashCommands = ChatableAutocomplete.BuiltInCommands;
    private IReadOnlyList<ChatableAutocompleteItem> activeSuggestions = [];
    private ChatableAutocompleteTrigger? activeTrigger;

    private IChatableTurnHandle? activeTurn;
    private LinuxMarkdownView? streamingMarkdownView;
    private uint streamRenderTimer;
    private bool streamDirty;
    private bool suppressDropdownEvents;
    private bool offersCustomModel;
    private ChatableAgentConfigSnapshot? shownConfig;
    private bool suppressAutocomplete;
    private int historyCursor = -1;
    private DateTimeOffset activitySince = DateTimeOffset.UtcNow;
    private AgentProgramState liveState = AgentProgramState.Idle;
    private bool disposed;

    public ChatableTabState Model => model;
    public nint RootWidget { get; }

    public LiveChatableAgentInfo LiveAgentInfo => new(
        TabId: model.Id,
        Agent: SessionAgentKindExtensions.Parse(model.GetAgentKind().ToWireName(), SessionAgentKind.Agy),
        State: ComputeEffectiveAgentState(),
        ConversationTitle: model.GetTabTitle(),
        ActivitySince: activitySince);

    public LinuxChatableView(
        ChatableTabState model,
        SessionState session,
        ChatableStore store,
        nint parentWindow,
        Func<IReadOnlyList<SshConnection>> connectionsProvider,
        Func<ThemePalette> paletteProvider,
        Action<ChatableTabState, string> onResumeInTerminal,
        Action onChanged)
    {
        this.model = model;
        this.session = session;
        this.store = store;
        this.parentWindow = parentWindow;
        this.connectionsProvider = connectionsProvider;
        this.paletteProvider = paletteProvider;
        this.onResumeInTerminal = onResumeInTerminal;
        this.onChanged = onChanged;

        if (string.IsNullOrWhiteSpace(model.Directory))
            model.Directory = session.Location.Directory;

        transcript = store.LoadTranscript(model.Id);
        foreach (var userMsg in transcript.Messages.Where(m => m.Role == ChatableMessageRole.User && !string.IsNullOrWhiteSpace(m.Text)))
            promptHistory.Add(userMsg.Text);

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // Top Bar: AGY / Claude / Codex / OpenCode / Pi switcher + Model & Effort dropdowns + Usage + History + Nouveau + Reprendre dans un terminal
        var topBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        foreach (var agentKind in CtoAgentChoices.Agents)
        {
            var captured = agentKind;
            var btn = GtkUi.Button(agentKind.DisplayTitle(), () => SwitchAgent(captured), cssClass: "tl-btn-flat");
            agentButtons[agentKind] = btn;
            LinuxNative.tl_gtk_box_append(topBar, btn);
        }

        modelDropdown = GtkUi.DropDown(["Default model"], 0, OnModelDropdownChanged);
        effortDropdown = GtkUi.DropDown(["Default effort"], 0, OnEffortDropdownChanged);
        usageLabel = GtkUi.Label("", cssClass: "tl-pill tl-mono tl-small");
        LinuxNative.tl_gtk_widget_set_visible(usageLabel, 0);

        LinuxNative.tl_gtk_box_append(topBar, modelDropdown);
        LinuxNative.tl_gtk_box_append(topBar, effortDropdown);
        LinuxNative.tl_gtk_box_append(topBar, usageLabel);

        var topSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(topSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(topBar, topSpacer);

        historyBtn = GtkUi.Button("🕘 History", ShowHistoryMenu, "Archived conversations in this folder", "tl-btn-flat");
        LinuxNative.tl_gtk_box_append(topBar, historyBtn);
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Button("Nouveau", StartNewConversation, "Archive & start a fresh conversation", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Button("Terminal ↗", ResumeInTerminal, "Reprendre dans un terminal", "tl-btn-flat"));
        var topBarScroll = GtkUi.Scrolled(topBar, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_box_append(RootWidget, topBarScroll);

        // Responsive Transcript Column (expands naturally inside full or split dock panes)
        var scrollContent = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(scrollContent, 1, 0);
        transcriptColumn = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_expand(transcriptColumn, 1, 0);
        LinuxNative.tl_gtk_widget_set_margins(transcriptColumn, 16, 18, 24, 24);
        LinuxNative.tl_gtk_box_append(scrollContent, transcriptColumn);

        // Live activity + transient 6-line tool output tail
        var liveWrapper = GtkUi.Box(vertical: true, spacing: 6);
        LinuxNative.tl_gtk_widget_set_expand(liveWrapper, 1, 0);
        LinuxNative.tl_gtk_widget_set_margins(liveWrapper, 0, 12, 24, 24);

        liveStatusRow = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
        liveStatusLabel = GtkUi.Label("Thinking…", cssClass: "tl-accent tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(liveStatusLabel, 1, 0);
        LinuxNative.tl_gtk_box_append(liveStatusRow, liveStatusLabel);
        LinuxNative.tl_gtk_widget_set_visible(liveStatusRow, 0);

        liveOutputCard = GtkUi.Box(vertical: true, spacing: 2, cssClass: "tl-code-block");
        liveOutputText = GtkUi.Label("", cssClass: "tl-mono tl-small tl-muted", wrap: true, xalign: 0f);
        LinuxNative.tl_gtk_box_append(liveOutputCard, liveOutputText);
        LinuxNative.tl_gtk_widget_set_visible(liveOutputCard, 0);

        LinuxNative.tl_gtk_box_append(liveWrapper, liveStatusRow);
        LinuxNative.tl_gtk_box_append(liveWrapper, liveOutputCard);
        LinuxNative.tl_gtk_box_append(scrollContent, liveWrapper);

        transcriptScroll = GtkUi.Scrolled(scrollContent);
        LinuxNative.tl_gtk_box_append(RootWidget, transcriptScroll);

        // Bottom Composer Area
        var bottomOuter = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-footer-bar");
        var composerColumn = GtkUi.Box(vertical: true, spacing: 6);
        LinuxNative.tl_gtk_widget_set_expand(composerColumn, 1, 0);
        LinuxNative.tl_gtk_widget_set_margins(composerColumn, 4, 8, 24, 24);

        queuedBar = GtkUi.Box(vertical: true, spacing: 4);
        LinuxNative.tl_gtk_widget_set_visible(queuedBar, 0);
        LinuxNative.tl_gtk_box_append(composerColumn, queuedBar);

        attachmentsBar = GtkUi.Box(vertical: false, spacing: 6);
        LinuxNative.tl_gtk_widget_set_visible(attachmentsBar, 0);
        LinuxNative.tl_gtk_box_append(composerColumn, attachmentsBar);

        autocompleteBox = GtkUi.Box(vertical: true, spacing: 2, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 0);
        LinuxNative.tl_gtk_box_append(composerColumn, autocompleteBox);

        composerTextView = GtkUi.TextView(monospace: false, editable: true, wrap: true, onChanged: OnComposerTextChanged);
        var composerScroll = GtkUi.Scrolled(composerTextView, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_widget_set_size_request(composerScroll, -1, 74);
        AttachComposerKeyboard();
        LinuxNative.tl_gtk_box_append(composerColumn, composerScroll);

        var composerActions = GtkUi.Box(vertical: false, spacing: 8);
        var attachBtn = GtkUi.Button("+ Image", () => _ = AttachImageInteractiveAsync(), "Attach image or paste PNG screenshot with Ctrl+V", "tl-btn-flat");
        var dirPill = GtkUi.Label($"📁 {model.GetFolderName()}", cssClass: "tl-muted tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(dirPill, 1, 0);
        sendStopBtn = GtkUi.Button("Send ↵", OnSendOrStopClicked, cssClass: "tl-btn-primary");

        LinuxNative.tl_gtk_box_append(composerActions, attachBtn);
        LinuxNative.tl_gtk_box_append(composerActions, dirPill);
        LinuxNative.tl_gtk_box_append(composerActions, sendStopBtn);
        LinuxNative.tl_gtk_box_append(composerColumn, composerActions);

        LinuxNative.tl_gtk_box_append(bottomOuter, composerColumn);
        LinuxNative.tl_gtk_box_append(RootWidget, bottomOuter);

        UpdateAgentSwitcherUi();
        PopulateQuickLocalAgentConfig();
        RenderTranscript();
        UpdateUsageBadge();

        _ = RefreshAgentConfigAndAutocompleteAsync();
        TryReattachDetachedRemoteRun();
    }

    public ExecutionLocation EffectiveLocation =>
        session.Location with { Directory = string.IsNullOrWhiteSpace(model.Directory) ? session.Location.Directory : model.Directory };

    public void FocusComposer() => LinuxNative.tl_gtk_widget_grab_focus(composerTextView);

    public void RefreshTheme() => RenderTranscript();

    public void SubmitExternalPrompt(string promptText)
    {
        if (string.IsNullOrWhiteSpace(promptText)) return;
        LinuxNative.tl_gtk_textview_set_text(composerTextView, promptText.Trim());
        SubmitFromComposer();
    }

    private AgentProgramState ComputeEffectiveAgentState()
    {
        if (activeTurn is not null)
            return AgentProgramState.Working;
        if (transcript.Messages.LastOrDefault() is { Role: ChatableMessageRole.Assistant } lastAssistant)
        {
            if (!string.IsNullOrEmpty(lastAssistant.Error))
                return AgentProgramState.Error;
            if (lastAssistant.PromptChoices.Count > 0)
                return AgentProgramState.Blocked;
        }
        return liveState;
    }

    private void AttachComposerKeyboard()
    {
        var keyCb = GtkUi.Pin<LinuxNative.KeyCb>((_, keyval, _, gdkState, isRelease, _) =>
        {
            if (isRelease != 0) return 0;
            var shift = (gdkState & (1u << 0)) != 0;
            var ctrl = (gdkState & (1u << 2)) != 0;
            var alt = (gdkState & (1u << 3)) != 0;

            // Ctrl+V: intercept if clipboard holds a PNG screenshot!
            if (ctrl && !shift && !alt && keyval is 'v' or 'V')
            {
                _ = TryPasteClipboardImageOrTextAsync();
                return 1;
            }

            // Tab accepts first autocomplete item when visible
            if (!ctrl && !shift && !alt && keyval == 0xFF09 && activeSuggestions.Count > 0)
            {
                AcceptAutocompleteItem(activeSuggestions[0]);
                return 1;
            }

            // Escape closes autocomplete or cancels active turn
            if (keyval == 0xFF1B)
            {
                if (activeSuggestions.Count > 0)
                {
                    ClearAutocomplete();
                    return 1;
                }
                if (activeTurn is not null)
                {
                    activeTurn.Cancel();
                    return 1;
                }
            }

            // Enter (without Shift) submits prompt (or runs pure UI slash action)
            if (!shift && !ctrl && !alt && keyval is 0xFF0D or 0xFF8D)
            {
                if (activeSuggestions.Count > 0 && activeTrigger?.Kind == ChatableTriggerKind.File)
                {
                    AcceptAutocompleteItem(activeSuggestions[0]);
                    return 1;
                }
                SubmitFromComposer();
                return 1;
            }

            // Up/Down prompt history when composer is single-line or empty
            if (!ctrl && !shift && !alt && (keyval == 0xFF52 || keyval == 0xFF54) && promptHistory.Count > 0)
            {
                var cur = GtkUi.GetTextViewText(composerTextView);
                if (!cur.Contains('\n'))
                {
                    if (keyval == 0xFF52) // Up
                    {
                        historyCursor = historyCursor < 0
                            ? promptHistory.Count - 1
                            : Math.Max(0, historyCursor - 1);
                        SetComposerTextSilently(promptHistory[historyCursor]);
                        return 1;
                    }
                    if (historyCursor >= 0) // Down
                    {
                        historyCursor++;
                        if (historyCursor >= promptHistory.Count)
                        {
                            historyCursor = -1;
                            SetComposerTextSilently("");
                        }
                        else
                        {
                            SetComposerTextSilently(promptHistory[historyCursor]);
                        }
                        return 1;
                    }
                }
            }

            return 0;
        });

        // Attach capture-phase key handler via terminal input helper (leaving mouse/IM untouched on GtkTextView is not possible with attach_terminal_input, so attach_window_keys works on any GtkWidget!)
        LinuxNative.tl_gtk_attach_window_keys(composerTextView, keyCb, 0);
    }

    private async Task TryPasteClipboardImageOrTextAsync()
    {
        var png = await GtkUi.ReadClipboardPngAsync();
        if (png is { Length: > 0 })
        {
            var saved = store.SaveAttachmentBytes(model.Id, png, $"screenshot-{DateTime.Now:HHmmss}.png", "png");
            GtkUi.Dispatch(() =>
            {
                pendingAttachments.Add(saved);
                RenderPendingAttachments();
            });
            return;
        }

        var text = await GtkUi.ReadClipboardTextAsync();
        if (!string.IsNullOrEmpty(text))
        {
            GtkUi.Dispatch(() => LinuxNative.tl_gtk_textview_insert_at_cursor(composerTextView, text));
        }
    }

    private async Task AttachImageInteractiveAsync()
    {
        var path = await GtkDialogs.PickImageFileAsync(
            parentWindow,
            EffectiveLocation.Kind == HostKind.Local ? EffectiveLocation.Directory : null);
        if (string.IsNullOrWhiteSpace(path)) return;

        try
        {
            var att = store.CopyAttachmentFile(model.Id, path);
            pendingAttachments.Add(att);
            RenderPendingAttachments();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Image Attachment Error", ex.Message);
        }
    }

    private void RenderPendingAttachments()
    {
        LinuxNative.tl_gtk_box_clear(attachmentsBar);
        if (pendingAttachments.Count == 0)
        {
            LinuxNative.tl_gtk_widget_set_visible(attachmentsBar, 0);
            return;
        }

        LinuxNative.tl_gtk_widget_set_visible(attachmentsBar, 1);
        foreach (var att in pendingAttachments)
        {
            var captured = att;
            var chip = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-card");
            if (File.Exists(att.LocalPath))
            {
                try
                {
                    var thumb = GtkUi.PictureFromBytes(File.ReadAllBytes(att.LocalPath), 28, 28);
                    LinuxNative.tl_gtk_box_append(chip, thumb);
                }
                catch { }
            }
            LinuxNative.tl_gtk_box_append(chip, GtkUi.Label(att.Filename, cssClass: "tl-small"));
            LinuxNative.tl_gtk_box_append(chip, GtkUi.Button("×", () =>
            {
                pendingAttachments.Remove(captured);
                store.CleanupUnusedAttachments([captured], transcript, pendingAttachments, queuedPrompts, EffectiveLocation);
                RenderPendingAttachments();
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(attachmentsBar, chip);
        }
    }

    // -------------------------------------------------------------------------
    // Agent, Model & Effort Configuration + @file / /skills Autocomplete
    // -------------------------------------------------------------------------

    private void SwitchAgent(ChatableAgentKind next)
    {
        if (model.GetAgentKind() == next) return;
        model.SetAgentKind(next);
        UpdateAgentSwitcherUi();
        PopulateQuickLocalAgentConfig();
        UpdateUsageBadge();
        onChanged();
        _ = RefreshAgentConfigAndAutocompleteAsync();
    }

    private void UpdateAgentSwitcherUi()
    {
        var current = model.GetAgentKind();
        foreach (var (kind, btn) in agentButtons)
            SetBtnSelected(btn, current == kind);
    }

    private static void SetBtnSelected(nint btn, bool selected)
    {
        if (selected) LinuxNative.tl_gtk_widget_add_css_class(btn, "tl-btn-selected");
        else LinuxNative.tl_gtk_widget_remove_css_class(btn, "tl-btn-selected");
    }

    private void PopulateQuickLocalAgentConfig()
    {
        if (EffectiveLocation.Kind != HostKind.Local) return;
        ApplyAgentConfigSnapshot(ChatableAgentConfig.LoadLocalQuick(model.GetAgentKind()));
    }

    private async Task RefreshAgentConfigAndAutocompleteAsync()
    {
        var agent = model.GetAgentKind();
        var loc = EffectiveLocation;
        var conns = connectionsProvider();

        var cfgTask = ChatableAgentConfig.ResolveAsync(agent, loc, conns, includeCliDiscovery: true);
        var filesTask = ChatableAutocomplete.IndexFilesAsync(loc, conns);
        var skillsTask = ChatableAutocomplete.DiscoverSlashCommandsAsync(loc, conns);

        await Task.WhenAll(cfgTask, filesTask, skillsTask);

        GtkUi.Dispatch(() =>
        {
            if (disposed) return;
            indexedFiles = filesTask.Result;
            slashCommands = skillsTask.Result;
            if (model.GetAgentKind() == agent)
                ApplyAgentConfigSnapshot(cfgTask.Result);
        });
    }

    private void ApplyAgentConfigSnapshot(ChatableAgentConfigSnapshot snap)
    {
        var agent = snap.Agent;
        shownConfig = snap;
        availableModels = snap.AvailableModels;
        availableEfforts = snap.AvailableEfforts;

        var modelOverride = model.GetModelOverride(agent);
        var defaultModelLabel = string.IsNullOrEmpty(snap.ConfiguredModel) ? "Model: Default" : $"Model: {snap.ConfiguredModel}";
        var modelLabels = new List<string> { defaultModelLabel };
        modelLabels.AddRange(availableModels.Select(m => m.Label));

        var selectedModelIdx = 0;
        if (!string.IsNullOrEmpty(modelOverride))
        {
            var found = availableModels.ToList().FindIndex(m => m.Id == modelOverride || m.Label == modelOverride);
            if (found >= 0) selectedModelIdx = found + 1;
            else
            {
                availableModels = [new ChatableModelOption(modelOverride, modelOverride), .. availableModels];
                modelLabels.Insert(1, modelOverride);
                selectedModelIdx = 1;
            }
        }

        offersCustomModel = agent == ChatableAgentKind.Claude;
        if (offersCustomModel) modelLabels.Add(ClaudeModelCatalog.CustomModelTitle);

        var effectiveModel = modelOverride ?? snap.ConfiguredModel;
        availableEfforts = CtoAgentChoices.Efforts(agent, effectiveModel, snap);
        var effortOverride = model.GetEffortOverride(agent);
        var defaultEffortLabel = string.IsNullOrEmpty(snap.ConfiguredEffort)
            ? "Effort: Default"
            : $"Effort: {ChatableAgentConfig.FormatEffortLabel(snap.ConfiguredEffort)}";
        var effortLabels = new List<string> { defaultEffortLabel };
        effortLabels.AddRange(availableEfforts.Select(ChatableAgentConfig.FormatEffortLabel));

        var selectedEffortIdx = 0;
        if (!string.IsNullOrEmpty(effortOverride))
        {
            var found = availableEfforts.ToList().FindIndex(e => string.Equals(e, effortOverride, StringComparison.OrdinalIgnoreCase));
            if (found >= 0) selectedEffortIdx = found + 1;
        }

        suppressDropdownEvents = true;
        try
        {
            GtkUi.SetDropDownItems(modelDropdown, modelLabels, selectedModelIdx);
            GtkUi.SetDropDownItems(effortDropdown, effortLabels, selectedEffortIdx);
            LinuxNative.tl_gtk_widget_set_visible(effortDropdown, availableEfforts.Count > 1 ? 1 : 0);
        }
        finally
        {
            suppressDropdownEvents = false;
        }
    }

    private async void OnModelDropdownChanged(int idx)
    {
        if (suppressDropdownEvents) return;
        var agent = model.GetAgentKind();
        if (!offersCustomModel || idx != availableModels.Count + 1)
        {
            ChooseModel(agent, idx > 0 && idx - 1 < availableModels.Count ? availableModels[idx - 1].Id : null);
            return;
        }
        var typed = ClaudeModelCatalog.Identifier(await GtkDialogs.PromptTextAsync(parentWindow, "Autre modèle", "Identifiant du modèle"));
        // The dialog answers off the GTK thread.
        GtkUi.Dispatch(() =>
        {
            if (disposed || model.GetAgentKind() != agent) return;
            if (typed is not null) ChooseModel(agent, typed);
            else if (shownConfig is not null) ApplyAgentConfigSnapshot(shownConfig);
        });
    }

    private void ChooseModel(ChatableAgentKind agent, string? chosen)
    {
        model.SetModelOverride(agent, chosen);
        // A Claude model may refuse the recorded effort: it would go to the CLI all the same.
        if (agent == ChatableAgentKind.Claude && shownConfig is not null && model.GetEffortOverride(agent) is { } effort &&
            CtoAgentChoices.AcceptedEffort(agent, chosen, effort, shownConfig) is null)
        {
            model.SetEffortOverride(agent, null);
        }
        if (shownConfig is not null) ApplyAgentConfigSnapshot(shownConfig);
        UpdateUsageBadge();
        onChanged();
    }

    private void OnEffortDropdownChanged(int idx)
    {
        if (suppressDropdownEvents) return;
        var agent = model.GetAgentKind();
        model.SetEffortOverride(agent, idx > 0 && idx - 1 < availableEfforts.Count ? availableEfforts[idx - 1] : null);
        onChanged();
    }

    private void OnComposerTextChanged()
    {
        if (suppressAutocomplete) return;
        var text = GtkUi.GetTextViewText(composerTextView);
        activeTrigger = ChatableAutocomplete.DetectTrigger(text, text.Length);
        if (activeTrigger is null)
        {
            ClearAutocomplete();
            return;
        }

        if (activeTrigger.Kind == ChatableTriggerKind.Slash)
        {
            var matches = ChatableAutocomplete.FilterSlashCommands(slashCommands, activeTrigger.Query, limit: 7);
            activeSuggestions = matches.Select(ChatableAutocompleteItem.ForSlash).ToArray();
        }
        else
        {
            var matches = ChatableAutocomplete.FilterFiles(indexedFiles, activeTrigger.Query, limit: 7);
            activeSuggestions = matches.Select(ChatableAutocompleteItem.ForFile).ToArray();
        }

        RenderAutocompleteSuggestions();
    }

    private void RenderAutocompleteSuggestions()
    {
        LinuxNative.tl_gtk_box_clear(autocompleteBox);
        if (activeSuggestions.Count == 0)
        {
            LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 0);
            return;
        }

        LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 1);
        foreach (var item in activeSuggestions)
        {
            var captured = item;
            var label = item.Kind == ChatableTriggerKind.File
                ? (string.IsNullOrEmpty(item.Subtitle) ? $"📄 @{item.Title}" : $"📄 @{item.Title}  ·  {item.Subtitle}")
                : $"⚡ {item.Title}  —  {item.Subtitle}";
            var btn = GtkUi.Button(label, () => AcceptAutocompleteItem(captured), cssClass: "tl-menu-item");
            LinuxNative.tl_gtk_box_append(autocompleteBox, btn);
        }
    }

    private void AcceptAutocompleteItem(ChatableAutocompleteItem item)
    {
        var cur = GtkUi.GetTextViewText(composerTextView);
        if (item.Kind == ChatableTriggerKind.File && item.RelativePath is not null)
        {
            var token = item.RelativePath.Any(char.IsWhiteSpace) ? $"@\"{item.RelativePath}\" " : $"@{item.RelativePath} ";
            var (updated, _) = ChatableAutocomplete.ApplyReplacement(cur, activeTrigger, token);
            SetComposerTextSilently(updated);
            ClearAutocomplete();
            return;
        }

        if (item.SlashCommand is { } cmd)
        {
            ClearAutocomplete();
            switch (cmd.Action)
            {
                case ChatableSlashActionKind.NewConversation:
                    SetComposerTextSilently("");
                    StartNewConversation();
                    return;
                case ChatableSlashActionKind.OpenHistory:
                    SetComposerTextSilently("");
                    ShowHistoryMenu();
                    return;
                case ChatableSlashActionKind.OpenTerminal:
                    SetComposerTextSilently("");
                    ResumeInTerminal();
                    return;
                case ChatableSlashActionKind.OpenModelPicker:
                    SetComposerTextSilently("");
                    LinuxNative.tl_gtk_widget_grab_focus(modelDropdown);
                    return;
                case ChatableSlashActionKind.OpenEffortPicker:
                    SetComposerTextSilently("");
                    LinuxNative.tl_gtk_widget_grab_focus(effortDropdown);
                    return;
                default:
                    var (updated, _) = ChatableAutocomplete.ApplyReplacement(cur, activeTrigger, cmd.Command + " ");
                    SetComposerTextSilently(updated);
                    return;
            }
        }
    }

    private void ClearAutocomplete()
    {
        activeSuggestions = [];
        activeTrigger = null;
        LinuxNative.tl_gtk_box_clear(autocompleteBox);
        LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 0);
    }

    private void SetComposerTextSilently(string text)
    {
        suppressAutocomplete = true;
        try
        {
            LinuxNative.tl_gtk_textview_set_text(composerTextView, text);
        }
        finally
        {
            suppressAutocomplete = false;
        }
    }

    // -------------------------------------------------------------------------
    // Turn Execution, Streaming, Queued Prompts, History & Terminal Resume
    // -------------------------------------------------------------------------

    private void OnSendOrStopClicked()
    {
        var composerText = GtkUi.GetTextViewText(composerTextView).Trim();
        if (activeTurn is not null && composerText.Length == 0 && pendingAttachments.Count == 0)
        {
            activeTurn.Cancel();
            return;
        }
        SubmitFromComposer();
    }

    private void SubmitFromComposer()
    {
        var raw = GtkUi.GetTextViewText(composerTextView).Trim();
        if (raw.Length == 0 && pendingAttachments.Count == 0)
            return;

        // Pure UI slash commands when entered directly
        if (pendingAttachments.Count == 0 && raw.StartsWith('/'))
        {
            var lower = raw.ToLowerInvariant();
            if (lower is "/new" or "/clear") { SetComposerTextSilently(""); StartNewConversation(); return; }
            if (lower == "/history") { SetComposerTextSilently(""); ShowHistoryMenu(); return; }
            if (lower == "/terminal") { SetComposerTextSilently(""); ResumeInTerminal(); return; }
        }

        var attachments = pendingAttachments.ToArray();
        pendingAttachments.Clear();
        RenderPendingAttachments();
        SetComposerTextSilently("");
        ClearAutocomplete();
        historyCursor = -1;

        if (raw.Length > 0)
            promptHistory.Add(raw);

        if (activeTurn is not null)
        {
            queuedPrompts.Add(new ChatableQueuedPrompt(raw, attachments));
            RenderQueuedBar();
            return;
        }

        BeginTurn(raw, attachments);
    }

    private void RenderQueuedBar()
    {
        LinuxNative.tl_gtk_box_clear(queuedBar);
        if (queuedPrompts.Count == 0)
        {
            LinuxNative.tl_gtk_widget_set_visible(queuedBar, 0);
            return;
        }

        LinuxNative.tl_gtk_widget_set_visible(queuedBar, 1);
        for (var i = 0; i < queuedPrompts.Count; i++)
        {
            var item = queuedPrompts[i];
            var row = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-card");
            var preview = item.Text.Length > 72 ? item.Text[..69] + "…" : (item.Text.Length > 0 ? item.Text : $"[{item.Attachments.Count} image(s)]");
            var lbl = GtkUi.Label($"Queued #{i + 1}: {preview}", cssClass: "tl-small tl-muted", ellipsize: true);
            LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
            LinuxNative.tl_gtk_box_append(row, lbl);
            LinuxNative.tl_gtk_box_append(row, GtkUi.Button("Send Now", () =>
            {
                queuedPrompts.Remove(item);
                RenderQueuedBar();
                activeTurn?.Cancel();
                GtkUi.Dispatch(() => BeginTurn(item.Text, item.Attachments));
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(row, GtkUi.Button("×", () =>
            {
                queuedPrompts.Remove(item);
                store.CleanupUnusedAttachments(item.Attachments, transcript, pendingAttachments, queuedPrompts, EffectiveLocation);
                RenderQueuedBar();
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(queuedBar, row);
        }
    }

    private void BeginTurn(string rawPrompt, IReadOnlyList<ChatableImageAttachment> attachments)
    {
        var agent = model.GetAgentKind();
        var loc = EffectiveLocation;
        var expandedPrompt = ChatableAutocomplete.ExpandSlashPrompt(rawPrompt, slashCommands, loc.Kind == HostKind.Ssh);

        var userMessage = new ChatableMessage
        {
            Role = ChatableMessageRole.User,
            Agent = agent,
            Text = rawPrompt,
            Attachments = [.. attachments],
            CreatedAt = DateTimeOffset.UtcNow
        };
        transcript.Messages.Add(userMessage);

        if (string.IsNullOrWhiteSpace(model.Title) && !string.IsNullOrWhiteSpace(rawPrompt))
            model.Title = AgentProcessIdentity.FormatTitle(rawPrompt, 42);

        var assistantMessage = new ChatableMessage
        {
            Role = ChatableMessageRole.Assistant,
            Agent = agent,
            Text = "",
            CreatedAt = DateTimeOffset.UtcNow
        };
        transcript.Messages.Add(assistantMessage);
        store.SaveTranscript(model.Id, transcript);

        RenderTranscript();
        LinuxNative.tl_gtk_scrolled_scroll_to_bottom(transcriptScroll);

        var req = new ChatableTurnRequest(
            Agent: agent,
            Prompt: expandedPrompt,
            Location: loc,
            Connections: connectionsProvider(),
            ConversationId: model.GetConversationId(agent),
            TabId: model.Id,
            ImagePaths: attachments.Select(a => a.LocalPath).ToArray(),
            Model: model.GetModelOverride(agent),
            Effort: model.GetEffortOverride(agent));

        StartTurnExecution(req, assistantMessage);
    }

    private void TryReattachDetachedRemoteRun()
    {
        if (transcript.ActiveRemoteRun is not { } remoteRun || EffectiveLocation.Kind != HostKind.Ssh)
            return;

        var targetMsg = transcript.Messages.FirstOrDefault(m => m.Id == remoteRun.MessageId);
        if (targetMsg is null)
        {
            targetMsg = new ChatableMessage
            {
                Id = remoteRun.MessageId,
                Role = ChatableMessageRole.Assistant,
                Agent = remoteRun.Agent,
                Text = ""
            };
            transcript.Messages.Add(targetMsg);
            RenderTranscript();
        }

        var agent = remoteRun.Agent;
        var req = ChatableTurnRequest.ForRemoteReattach(
            remoteRun,
            EffectiveLocation,
            connectionsProvider(),
            conversationId: model.GetConversationId(agent),
            tabId: model.Id,
            model: model.GetModelOverride(agent),
            effort: model.GetEffortOverride(agent),
            initialResponseText: targetMsg.Text);

        StartTurnExecution(req, targetMsg);
    }

    private void StartTurnExecution(ChatableTurnRequest request, ChatableMessage assistantMessage)
    {
        activitySince = DateTimeOffset.UtcNow;
        liveState = AgentProgramState.Working;
        UpdateSendStopButton();
        LinuxNative.tl_gtk_label_set_text(liveStatusLabel, $"{request.Agent.DisplayTitle()} is working…");
        LinuxNative.tl_gtk_widget_set_visible(liveStatusRow, 1);
        onChanged();

        activeTurn = client.StartTurn(
            request,
            update => GtkUi.Dispatch(() => HandleStreamUpdate(request.Agent, assistantMessage, update)),
            outcome => GtkUi.Dispatch(() => HandleTurnCompleted(request.Agent, assistantMessage, outcome)));
    }

    private void HandleStreamUpdate(ChatableAgentKind agent, ChatableMessage msg, ChatableStreamUpdate update)
    {
        if (disposed) return;

        switch (update)
        {
            case ChatableStreamUpdate.ConversationId cid:
                model.SetConversationId(agent, cid.Id);
                onChanged();
                break;

            case ChatableStreamUpdate.TextDelta delta:
                msg.Text += delta.Delta;
                ScheduleStreamingMarkdownRefresh(msg);
                break;

            case ChatableStreamUpdate.Activity act:
                LinuxNative.tl_gtk_label_set_text(liveStatusLabel,
                    string.IsNullOrWhiteSpace(act.Label) ? $"{agent.DisplayTitle()} is working…" : act.Label);
                break;

            case ChatableStreamUpdate.ActivityLog entry:
                if (!string.IsNullOrWhiteSpace(entry.Entry) &&
                    (msg.Activities.Count == 0 || msg.Activities[^1] != entry.Entry))
                {
                    msg.Activities.Add(entry.Entry);
                }
                break;

            case ChatableStreamUpdate.LiveOutput live:
                if (string.IsNullOrWhiteSpace(live.Preview))
                {
                    LinuxNative.tl_gtk_widget_set_visible(liveOutputCard, 0);
                }
                else
                {
                    var lines = live.Preview.Split('\n');
                    var tail6 = lines.Length <= 6 ? live.Preview : string.Join('\n', lines[^6..]);
                    LinuxNative.tl_gtk_label_set_text(liveOutputText, tail6);
                    LinuxNative.tl_gtk_widget_set_visible(liveOutputCard, 1);
                }
                break;

            case ChatableStreamUpdate.Usage u:
                transcript.MergeUsage(u.Summary, agent);
                UpdateUsageBadge();
                break;

            case ChatableStreamUpdate.QuestionPrompts q:
                msg.PromptChoices = [.. q.Prompts];
                break;

            case ChatableStreamUpdate.RemoteRunStarted started:
                transcript.ActiveRemoteRun = new ChatableRemoteRunRef(started.RunId, agent, msg.Id, 0);
                store.SaveTranscript(model.Id, transcript);
                break;

            case ChatableStreamUpdate.RemoteRunProgress prog:
                transcript.ActiveRemoteRun = new ChatableRemoteRunRef(prog.RunId, agent, msg.Id, prog.StdoutOffset);
                store.SaveTranscript(model.Id, transcript);
                break;
        }
    }

    private void ScheduleStreamingMarkdownRefresh(ChatableMessage msg)
    {
        streamDirty = true;
        if (streamRenderTimer != 0) return;
        streamRenderTimer = GtkUi.StartTimer(95, () =>
        {
            streamRenderTimer = 0;
            if (disposed || !streamDirty) return false;
            streamDirty = false;
            if (streamingMarkdownView is not null)
            {
                streamingMarkdownView.SetMarkdown(msg.Text);
                LinuxNative.tl_gtk_scrolled_scroll_to_bottom(transcriptScroll);
            }
            return false;
        });
    }

    private void HandleTurnCompleted(ChatableAgentKind agent, ChatableMessage msg, ChatableTurnOutcome outcome)
    {
        if (disposed) return;
        GtkUi.StopTimer(ref streamRenderTimer);
        activeTurn = null;
        transcript.ActiveRemoteRun = null;
        LinuxNative.tl_gtk_widget_set_visible(liveStatusRow, 0);
        LinuxNative.tl_gtk_widget_set_visible(liveOutputCard, 0);

        switch (outcome)
        {
            case ChatableTurnOutcome.Succeeded ok:
                if (!string.IsNullOrWhiteSpace(ok.Result.ConversationId))
                    model.SetConversationId(agent, ok.Result.ConversationId);
                if (!string.IsNullOrEmpty(ok.Result.ResponseText))
                    msg.Text = ok.Result.ResponseText;
                if (ok.Result.Usage is not null)
                    transcript.MergeUsage(ok.Result.Usage, agent);
                if (ok.Result.PromptChoices.Count > 0)
                    msg.PromptChoices = [.. ok.Result.PromptChoices];
                else if (msg.PromptChoices.Count == 0)
                    msg.PromptChoices = [.. ChatableQuestionDetector.DetectFallbackChoices(msg.Text)];
                liveState = msg.PromptChoices.Count > 0 ? AgentProgramState.Blocked : AgentProgramState.Done;
                break;

            case ChatableTurnOutcome.Failed err:
                msg.Error = err.ErrorMessage;
                liveState = AgentProgramState.Error;
                break;

            case ChatableTurnOutcome.Cancelled:
                if (string.IsNullOrWhiteSpace(msg.Text))
                    msg.Text = "_Cancelled._";
                liveState = AgentProgramState.Idle;
                break;
        }

        activitySince = DateTimeOffset.UtcNow;
        store.SaveTranscript(model.Id, transcript);
        UpdateSendStopButton();
        UpdateUsageBadge();
        RenderTranscript();
        LinuxNative.tl_gtk_scrolled_scroll_to_bottom(transcriptScroll);
        onChanged();

        // Dequeue next queued prompt if present
        if (queuedPrompts.Count > 0 && outcome is not ChatableTurnOutcome.Cancelled)
        {
            var next = queuedPrompts[0];
            queuedPrompts.RemoveAt(0);
            RenderQueuedBar();
            BeginTurn(next.Text, next.Attachments);
        }
    }

    private void UpdateSendStopButton()
    {
        if (activeTurn is not null)
        {
            LinuxNative.tl_gtk_button_set_label(sendStopBtn, "Stop ■");
            LinuxNative.tl_gtk_widget_remove_css_class(sendStopBtn, "tl-btn-primary");
            LinuxNative.tl_gtk_widget_add_css_class(sendStopBtn, "tl-btn-danger");
        }
        else
        {
            LinuxNative.tl_gtk_button_set_label(sendStopBtn, "Send ↵");
            LinuxNative.tl_gtk_widget_remove_css_class(sendStopBtn, "tl-btn-danger");
            LinuxNative.tl_gtk_widget_add_css_class(sendStopBtn, "tl-btn-primary");
        }
    }

    private void UpdateUsageBadge()
    {
        var agent = model.GetAgentKind();
        var usage = transcript.GetUsage(agent);
        var modelHint = model.GetModelOverride(agent);
        var compact = usage?.CompactDisplay(agent, modelHint);
        if (string.IsNullOrEmpty(compact))
        {
            LinuxNative.tl_gtk_widget_set_visible(usageLabel, 0);
            return;
        }
        LinuxNative.tl_gtk_label_set_text(usageLabel, compact);
        LinuxNative.tl_gtk_widget_set_tooltip(usageLabel, usage!.DetailedTooltip(agent, modelHint));
        LinuxNative.tl_gtk_widget_set_visible(usageLabel, 1);
    }

    // -------------------------------------------------------------------------
    // Transcript Rendering (User Bubbles, Tool Steps, Rich Markdown & Choices)
    // -------------------------------------------------------------------------

    private void RenderTranscript()
    {
        LinuxNative.tl_gtk_box_clear(transcriptColumn);
        streamingMarkdownView = null;
        var pal = paletteProvider();

        if (transcript.Messages.Count == 0)
        {
            var welcome = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
            LinuxNative.tl_gtk_widget_set_margins(welcome, 24, 12, 0, 0);
            LinuxNative.tl_gtk_box_append(welcome, GtkUi.Label(
                $"{model.GetAgentKind().DisplayTitle()} · {model.GetFolderName()}",
                cssClass: "tl-h2"));
            LinuxNative.tl_gtk_box_append(transcriptColumn, welcome);
            return;
        }

        for (var idx = 0; idx < transcript.Messages.Count; idx++)
        {
            var msg = transcript.Messages[idx];
            var isLast = idx == transcript.Messages.Count - 1;

            if (msg.Role == ChatableMessageRole.User)
            {
                var row = GtkUi.Box(vertical: false, spacing: 0);
                var pushRight = GtkUi.Box(false);
                LinuxNative.tl_gtk_widget_set_expand(pushRight, 1, 0);
                LinuxNative.tl_gtk_box_append(row, pushRight);

                var bubble = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-bubble-user");
                if (msg.Attachments.Count > 0)
                {
                    var thumbs = GtkUi.Box(vertical: false, spacing: 6);
                    foreach (var att in msg.Attachments)
                    {
                        if (File.Exists(att.LocalPath))
                        {
                            try
                            {
                                var pic = GtkUi.PictureFromBytes(File.ReadAllBytes(att.LocalPath), 120, 90);
                                LinuxNative.tl_gtk_widget_set_tooltip(pic, att.Filename);
                                LinuxNative.tl_gtk_box_append(thumbs, pic);
                            }
                            catch { }
                        }
                        else
                        {
                            LinuxNative.tl_gtk_box_append(thumbs, GtkUi.Label($"🖼 {att.Filename}", cssClass: "tl-pill"));
                        }
                    }
                    LinuxNative.tl_gtk_box_append(bubble, thumbs);
                }

                if (!string.IsNullOrWhiteSpace(msg.Text))
                    LinuxNative.tl_gtk_box_append(bubble, GtkUi.Label(msg.Text, selectable: true, wrap: true, xalign: 0f));

                LinuxNative.tl_gtk_box_append(row, bubble);
                LinuxNative.tl_gtk_box_append(transcriptColumn, row);
            }
            else
            {
                var block = GtkUi.Box(vertical: true, spacing: 6);
                var agentName = (msg.Agent ?? model.GetAgentKind()).ToWireName();
                var header = GtkUi.Box(vertical: false, spacing: 6);
                var iconSvg = AgentVectorIcons.SvgFor(agentName, pal.Accent, 15);
                LinuxNative.tl_gtk_box_append(header, GtkUi.PictureFromSvg(iconSvg, 15, 15));
                LinuxNative.tl_gtk_box_append(header, GtkUi.Label(
                    (msg.Agent ?? model.GetAgentKind()).DisplayTitle(),
                    cssClass: "tl-bold tl-small"));
                LinuxNative.tl_gtk_box_append(block, header);

                // Collapsible tool-step summary
                if (msg.Activities.Count > 0)
                {
                    var msgId = msg.Id;
                    var isExpanded = expandedActivityMsgIds.Contains(msgId);
                    var arrow = isExpanded ? "▾" : "▸";
                    var toggleBtn = GtkUi.Button($"{arrow} {msg.Activities.Count} tool step(s)", () =>
                    {
                        if (!expandedActivityMsgIds.Remove(msgId))
                            expandedActivityMsgIds.Add(msgId);
                        RenderTranscript();
                    }, cssClass: "tl-btn-flat tl-small tl-muted");
                    LinuxNative.tl_gtk_widget_set_align(toggleBtn, 1, 3);
                    LinuxNative.tl_gtk_box_append(block, toggleBtn);

                    if (isExpanded)
                    {
                        var stepsCard = GtkUi.Box(vertical: true, spacing: 2, cssClass: "tl-card");
                        foreach (var act in msg.Activities)
                            LinuxNative.tl_gtk_box_append(stepsCard, GtkUi.Label($"• {act}", cssClass: "tl-mono tl-small tl-muted", wrap: true));
                        LinuxNative.tl_gtk_box_append(block, stepsCard);
                    }
                }

                var mdView = new LinuxMarkdownView(paletteProvider, GtkUi.OpenExternally);
                mdView.SetMarkdown(msg.Text);
                LinuxNative.tl_gtk_box_append(block, mdView.RootWidget);
                if (isLast)
                    streamingMarkdownView = mdView;

                if (!string.IsNullOrWhiteSpace(msg.Error))
                {
                    var errCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card-attention");
                    LinuxNative.tl_gtk_box_append(errCard, GtkUi.Label($"Error: {msg.Error}", cssClass: "tl-attention", selectable: true, wrap: true));
                    LinuxNative.tl_gtk_box_append(block, errCard);
                }

                // Clickable ask_question / trailing choice buttons
                if (msg.PromptChoices.Count > 0 && isLast && activeTurn is null)
                {
                    foreach (var promptGroup in msg.PromptChoices)
                    {
                        var choicesCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
                        if (!string.IsNullOrWhiteSpace(promptGroup.Question))
                            LinuxNative.tl_gtk_box_append(choicesCard, GtkUi.Label(promptGroup.Question, cssClass: "tl-bold tl-small", wrap: true));

                        var btnsRow = GtkUi.Box(vertical: false, spacing: 6);
                        foreach (var choice in promptGroup.Options)
                        {
                            var replyVal = choice.Value;
                            var css = choice.IsRecommended ? "tl-btn-primary" : "";
                            LinuxNative.tl_gtk_box_append(btnsRow, GtkUi.Button(choice.Label, () => SubmitExternalPrompt(replyVal), cssClass: css));
                        }
                        LinuxNative.tl_gtk_box_append(choicesCard, btnsRow);
                        LinuxNative.tl_gtk_box_append(block, choicesCard);
                    }
                }

                LinuxNative.tl_gtk_box_append(transcriptColumn, block);
            }
        }
    }

    private void StartNewConversation()
    {
        activeTurn?.Cancel();
        activeTurn = null;
        if (transcript.Messages.Count > 0)
            store.ArchiveTabTranscript(EffectiveLocation, model, transcript);

        transcript = new ChatableTranscriptDocument();
        model.ConversationIds.Clear();
        model.Title = null;
        liveState = AgentProgramState.Idle;
        store.SaveTranscript(model.Id, transcript);
        UpdateUsageBadge();
        UpdateSendStopButton();
        RenderTranscript();
        onChanged();
    }

    private void ShowHistoryMenu()
    {
        var loc = EffectiveLocation;
        var entries = store.LoadHistory(loc);
        var menuItems = new List<(string Label, Action? Handler, bool Enabled)>();

        if (entries.Count == 0)
        {
            menuItems.Add(("No archived conversations for this folder", null, false));
        }
        else
        {
            foreach (var entry in entries.Take(ChatableStore.MaxHistoryEntriesPerFolder))
            {
                var captured = entry;
                var when = entry.UpdatedAt.ToLocalTime().ToString("MMM d HH:mm");
                var title = string.IsNullOrWhiteSpace(entry.Title) ? "Conversation" : entry.Title;
                menuItems.Add(($"[{entry.Agent.DisplayTitle()}] {title}  ({when})", () => RestoreFromHistory(captured), true));
            }
            menuItems.Add(("---", null, false));
            menuItems.Add(("Clear Folder History", () =>
            {
                store.ClearHistory(loc);
            }, true));
        }

        GtkUi.ShowMenu(historyBtn, menuItems);
    }

    private void RestoreFromHistory(ChatableArchivedConversation archived)
    {
        activeTurn?.Cancel();
        activeTurn = null;
        if (transcript.Messages.Count > 0 && transcript.ThreadId != archived.Id)
            store.ArchiveTabTranscript(EffectiveLocation, model, transcript);

        transcript = store.RestoreConversation(archived, model);
        liveState = AgentProgramState.Idle;
        UpdateAgentSwitcherUi();
        PopulateQuickLocalAgentConfig();
        UpdateUsageBadge();
        RenderTranscript();
        onChanged();
    }

    private void ResumeInTerminal()
    {
        var agent = model.GetAgentKind();
        var cid = model.GetConversationId(agent) ?? "";
        var cmd = ChatableAgentClient.BuildResumeTerminalCommand(agent.ToWireName(), cid, EffectiveLocation);
        onResumeInTerminal(model, cmd);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        GtkUi.StopTimer(ref streamRenderTimer);
        if (activeTurn is { } running)
        {
            if (EffectiveLocation.Kind == HostKind.Ssh)
                running.Detach();
            else
                running.Cancel();
        }
    }
}
