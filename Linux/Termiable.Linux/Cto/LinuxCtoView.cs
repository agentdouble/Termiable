using System.Text;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Voice;
using Termiable.Core.Workspace;
using Termiable.Linux.Markdown;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;
using Termiable.Linux.Voice;

namespace Termiable.Linux.Cto;

/// <summary>
/// Full CTO Orchestrator View for Linux GTK4:
/// header bar, live worker cards strip, Markdown transcript with Goal marker filtering,
/// visual prompt queue bar above composer, @project &amp; /command autocomplete,
/// image attachments (Ctrl+V &amp; picker), and Linux local voice dictation.
/// </summary>
internal sealed partial class LinuxCtoView : IDisposable
{
    private readonly MainWindow mainWindow;
    private readonly WorkspaceState workspace;
    private readonly CtoWorkerManager workerManager;
    private readonly ChatableStore chatableStore;
    private readonly LinuxCtoScope scope;
    private readonly LinuxCtoNotificationService notifications;
    private readonly LinuxDictationService dictation;
    private readonly CtoConversations conversations;
    private readonly ChatableAgentClient agentClient = new();
    private readonly Func<IReadOnlyDictionary<string, string?>> extraEnvProvider;
    private readonly Action<ChatableAgentKind, string, ExecutionLocation> resumeInTerminal;
    private readonly Action queueSave;

    private readonly nint transcriptScroll;
    private readonly nint transcriptColumn;
    private readonly nint emptyStateBox;
    private readonly nint liveStatusRow;
    private readonly nint liveStatusLabel;
    private readonly nint queuedBar;
    private readonly nint attachmentsBar;
    private readonly nint voiceBar;
    private readonly nint voiceStatusLabel;
    private readonly nint voiceLevelLabel;
    private readonly nint noticeBar;
    private readonly nint autocompleteBox;
    private readonly nint composerTextView;
    private readonly nint micBtn;
    private readonly nint sendStopBtn;

    private ChatableTranscriptDocument transcript;
    private readonly List<ChatableImageAttachment> pendingAttachments = [];
    private readonly List<ChatableQueuedPrompt> queuedPrompts = [];
    private IChatableTurnHandle? activeTurn;
    private ChatableMessage? streamingMessage;
    private LinuxMarkdownView? streamingMarkdownView;
    private string liveActivity = "";
    private uint streamTimerId;
    private uint noticeTimerId;
    private bool streamDirty;
    private bool disposed;

    public nint RootWidget { get; }
    public bool IsRunning => activeTurn is not null || isCompactingContext;
    public IReadOnlyList<ChatableQueuedPrompt> QueuedPrompts => queuedPrompts;
    public IReadOnlyList<ChatableMessage> TranscriptMessages => transcript.Messages;
    public string? LiveStreamingActivity => activeTurn is not null ? liveActivity : (isCompactingContext ? "Compaction du contexte…" : null);

    public LinuxCtoView(
        MainWindow mainWindow,
        WorkspaceState workspace,
        CtoWorkerManager workerManager,
        ChatableStore chatableStore,
        LinuxCtoScope scope,
        LinuxCtoNotificationService notifications,
        LinuxDictationService dictation,
        Func<IReadOnlyDictionary<string, string?>> extraEnvProvider,
        Action<ChatableAgentKind, string, ExecutionLocation> resumeInTerminal,
        Action queueSave)
    {
        this.mainWindow = mainWindow;
        this.workspace = workspace;
        this.workerManager = workerManager;
        this.chatableStore = chatableStore;
        this.scope = scope;
        this.notifications = notifications;
        this.dictation = dictation;
        this.extraEnvProvider = extraEnvProvider;
        this.resumeInTerminal = resumeInTerminal;
        this.queueSave = queueSave;
        conversations = new CtoConversations(chatableStore, workspace.Cto);

        transcript = chatableStore.LoadTranscript(workspace.Cto.TabId);

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // 1. Header Band
        LinuxNative.tl_gtk_box_append(RootWidget, BuildHeader());

        // 2. Active Workers Strip
        LinuxNative.tl_gtk_box_append(RootWidget, BuildWorkersStrip());

        // 3. Transcript + Empty State
        var scrollContent = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(scrollContent, 1, 1);

        emptyStateBox = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_align(emptyStateBox, 3, 3);
        LinuxNative.tl_gtk_widget_set_expand(emptyStateBox, 1, 1);
        LinuxNative.tl_gtk_widget_set_margins(emptyStateBox, 32, 32, 24, 24);
        LinuxNative.tl_gtk_box_append(scrollContent, emptyStateBox);

        transcriptColumn = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_expand(transcriptColumn, 1, 0);
        LinuxNative.tl_gtk_widget_set_margins(transcriptColumn, 18, 12, 28, 28);
        LinuxNative.tl_gtk_box_append(scrollContent, transcriptColumn);

        liveStatusRow = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_margins(liveStatusRow, 0, 12, 28, 28);
        liveStatusLabel = GtkUi.Label("Réflexion…", cssClass: "tl-accent tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(liveStatusLabel, 1, 0);
        LinuxNative.tl_gtk_box_append(liveStatusRow, liveStatusLabel);
        LinuxNative.tl_gtk_widget_set_visible(liveStatusRow, 0);
        LinuxNative.tl_gtk_box_append(scrollContent, liveStatusRow);

        transcriptScroll = GtkUi.Scrolled(scrollContent);
        LinuxNative.tl_gtk_box_append(RootWidget, transcriptScroll);

        // 4. Bottom Composer Stack (Queue ABOVE composer, Voice bar, Attachments, Autocomplete, TextView, Actions)
        var bottomOuter = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-footer-bar");
        var composerCol = GtkUi.Box(vertical: true, spacing: 6);
        LinuxNative.tl_gtk_widget_set_expand(composerCol, 1, 0);
        LinuxNative.tl_gtk_widget_set_margins(composerCol, 6, 10, 28, 28);

        noticeBar = GtkUi.Label("", cssClass: "tl-muted tl-small", wrap: true);
        LinuxNative.tl_gtk_widget_set_visible(noticeBar, 0);
        LinuxNative.tl_gtk_box_append(composerCol, noticeBar);

        // Visual Queue Bar ABOVE the composer
        queuedBar = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-cto-queue-bar");
        LinuxNative.tl_gtk_widget_set_visible(queuedBar, 0);
        LinuxNative.tl_gtk_box_append(composerCol, queuedBar);

        // Live Voice Dictation Bar ABOVE the composer
        voiceBar = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-voice-bar");
        voiceStatusLabel = GtkUi.Label("Écoute…", cssClass: "tl-spark tl-small");
        voiceLevelLabel = GtkUi.Label("▁▁▁▁▁", cssClass: "tl-mono tl-accent tl-small");
        var voiceSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(voiceSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(voiceBar, voiceStatusLabel);
        LinuxNative.tl_gtk_box_append(voiceBar, voiceLevelLabel);
        LinuxNative.tl_gtk_box_append(voiceBar, voiceSpacer);
        LinuxNative.tl_gtk_box_append(voiceBar, GtkUi.Button("Valider ↵", () => dictation.Finish(), cssClass: "tl-btn-primary tl-small"));
        LinuxNative.tl_gtk_box_append(voiceBar, GtkUi.Button("Annuler", () => dictation.Cancel(), cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_widget_set_visible(voiceBar, 0);
        LinuxNative.tl_gtk_box_append(composerCol, voiceBar);

        attachmentsBar = GtkUi.Box(vertical: false, spacing: 6);
        LinuxNative.tl_gtk_widget_set_visible(attachmentsBar, 0);
        LinuxNative.tl_gtk_box_append(composerCol, attachmentsBar);

        autocompleteBox = GtkUi.Box(vertical: true, spacing: 2, cssClass: "tl-autocomplete-box");
        LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 0);
        LinuxNative.tl_gtk_box_append(composerCol, autocompleteBox);

        composerTextView = GtkUi.TextView(monospace: false, editable: true, wrap: true, onChanged: OnComposerTextChanged);
        var composerScroll = GtkUi.Scrolled(composerTextView, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_widget_set_size_request(composerScroll, -1, 74);
        AttachComposerKeyboard();
        LinuxNative.tl_gtk_box_append(composerCol, composerScroll);

        var actionsRow = GtkUi.Box(vertical: false, spacing: 6);
        LinuxNative.tl_gtk_box_append(actionsRow, GtkUi.Button("+ Image", () => _ = AttachImageInteractiveAsync(),
            "Joindre une image (ou coller avec Ctrl+V)", "tl-btn-flat tl-small"));
        micBtn = GtkUi.Button("🎤", ToggleDictation, "Dicter à CTO (Ctrl+Shift+M)", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(actionsRow, micBtn);

        var actSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(actSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(actionsRow, actSpacer);

        sendStopBtn = GtkUi.Button("Envoyer ↵", OnSendOrStopClicked, cssClass: "tl-btn-primary");
        LinuxNative.tl_gtk_box_append(actionsRow, sendStopBtn);
        LinuxNative.tl_gtk_box_append(composerCol, actionsRow);

        LinuxNative.tl_gtk_box_append(bottomOuter, composerCol);
        LinuxNative.tl_gtk_box_append(RootWidget, bottomOuter);

        // Wire dictation & catalog events
        dictation.PhaseChanged += OnDictationPhaseChanged;
        dictation.LevelChanged += OnDictationLevelChanged;
        dictation.Transcribed += OnDictationTranscribed;
        dictation.Noticed += ShowNotice;
        workerManager.Catalog.Changed += OnCatalogChanged;

        StartWorkerElapsedTimer();
        RefreshCatalog();
        _ = DiscoverSkillsAsync();
        RefreshHeaderControls();
        RenderWorkers();
        RenderTranscript();
    }

    public void FocusComposer() => LinuxNative.tl_gtk_widget_grab_focus(composerTextView);

    public void RefreshTheme()
    {
        RefreshHeaderControls();
        RenderWorkers();
        if (activeTurn is null)
            RenderTranscript();
    }

    public void RefreshScope()
    {
        RefreshHeaderControls();
        RefreshSuggestions(force: true);
        if (transcript.Messages.Count == 0)
            RenderTranscript();
    }

    public void RefreshWorkersUi() => RenderWorkers();

    public void ShowNotice(string message)
    {
        GtkUi.StopTimer(ref noticeTimerId);
        if (string.IsNullOrWhiteSpace(message))
        {
            LinuxNative.tl_gtk_label_set_text(noticeBar, "");
            LinuxNative.tl_gtk_widget_set_visible(noticeBar, 0);
            return;
        }
        LinuxNative.tl_gtk_label_set_text(noticeBar, message);
        LinuxNative.tl_gtk_widget_set_visible(noticeBar, 1);
        noticeTimerId = GtkUi.StartTimer(5500, () =>
        {
            LinuxNative.tl_gtk_label_set_text(noticeBar, "");
            LinuxNative.tl_gtk_widget_set_visible(noticeBar, 0);
            noticeTimerId = 0;
            return false;
        });
    }

    // =========================================================================
    // DICTATION INTEGRATION
    // =========================================================================

    public void ToggleDictation()
    {
        if (dictation.Phase == DictationPhase.Idle)
        {
            var names = CtoProjectControl.BuildEnabledTargets(workspace).Select(static t => t.EffectiveLabel);
            dictation.Start(VoiceText.Prompt(names));
        }
        else if (dictation.Phase == DictationPhase.Recording)
        {
            dictation.Finish();
        }
        else
        {
            dictation.Cancel();
        }
    }

    private void OnDictationPhaseChanged()
    {
        var p = dictation.Phase;
        var active = p != DictationPhase.Idle;
        LinuxNative.tl_gtk_widget_set_visible(voiceBar, active ? 1 : 0);
        LinuxNative.tl_gtk_button_set_label(micBtn, p == DictationPhase.Recording ? "■ Micro" : "🎤");
        var status = p switch
        {
            DictationPhase.Starting => "Démarrage micro…",
            DictationPhase.Recording => "Écoute en cours… (Entrée pour valider, Échap pour annuler)",
            DictationPhase.Transcribing => "Transcription locale…",
            _ => ""
        };
        LinuxNative.tl_gtk_label_set_text(voiceStatusLabel, status);
        if (!active)
            LinuxNative.tl_gtk_label_set_text(voiceLevelLabel, "▁▁▁▁▁");
    }

    private void OnDictationLevelChanged(double level)
    {
        const string bars = "▁▂▃▄▅▆▇█";
        var scaled = (int)Math.Clamp(Math.Round(level * (bars.Length - 1)), 0, bars.Length - 1);
        var visual = new string(bars[scaled], Math.Clamp(1 + scaled / 2, 1, 6));
        LinuxNative.tl_gtk_label_set_text(voiceLevelLabel, visual);
    }

    private void OnDictationTranscribed(string words)
    {
        var current = GtkUi.GetTextViewText(composerTextView);
        var caret = GtkUi.GetTextViewCursorUtf16Offset(composerTextView, current);
        var (next, nextCaret) = VoiceText.Insert(current, caret, 0, words);
        SetComposerText(next, nextCaret);
        FocusComposer();
    }

    // =========================================================================
    // TRANSCRIPT RENDERING
    // =========================================================================

    private void RenderTranscript()
    {
        // Every new thread, compaction and finished turn renders the conversation again.
        RefreshContextGauge();
        LinuxNative.tl_gtk_box_clear(transcriptColumn);
        var empty = transcript.Messages.Count == 0;
        LinuxNative.tl_gtk_widget_set_visible(emptyStateBox, empty ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_visible(transcriptColumn, empty ? 0 : 1);

        if (empty)
        {
            RenderEmptyState();
            return;
        }

        foreach (var msg in transcript.Messages)
            LinuxNative.tl_gtk_box_append(transcriptColumn, BuildMessageWidget(msg));

        LinuxNative.tl_gtk_scrolled_scroll_to_bottom(transcriptScroll);
    }

    private void RenderEmptyState()
    {
        LinuxNative.tl_gtk_box_clear(emptyStateBox);
        LinuxNative.tl_gtk_box_append(emptyStateBox, GtkUi.Label("Que veux-tu faire avancer ?", cssClass: "tl-h2 tl-mono", xalign: 0.5f));

        var targets = CtoProjectControl.BuildEnabledTargets(workspace);
        if (targets.Count > 0)
        {
            var chips = GtkUi.Box(vertical: false, spacing: 6);
            LinuxNative.tl_gtk_widget_set_align(chips, 3, 3);
            foreach (var target in targets.Take(6))
            {
                var idx = mainWindow.MachineAccentIndex(target.ConnectionId);
                var css = idx is int i ? $"tl-pill tl-machine-accent-{i}" : "tl-pill tl-muted";
                LinuxNative.tl_gtk_box_append(chips, GtkUi.Label(target.EffectiveLabel, cssClass: css));
            }
            if (targets.Count > 6)
                LinuxNative.tl_gtk_box_append(chips, GtkUi.Label($"+{targets.Count - 6}", cssClass: "tl-muted tl-small"));
            LinuxNative.tl_gtk_box_append(emptyStateBox, chips);
        }

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_align(btns, 3, 3);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Parler à CTO", FocusComposer, cssClass: "tl-btn-primary"));
        if (targets.Count > 0)
            LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Faire le point", RequestBriefing));
        LinuxNative.tl_gtk_box_append(emptyStateBox, btns);
    }

    private nint BuildMessageWidget(ChatableMessage message)
    {
        if (message.Role == ChatableMessageRole.User)
            return BuildUserBubble(message);

        if (message.Role == ChatableMessageRole.System)
            return CtoContextCompaction.IsCompactionSeparator(message.Text)
                ? BuildCompactionSeparatorWidget(message.Text)
                : GtkUi.Label(message.Text, cssClass: "tl-muted tl-small", wrap: true);

        var col = GtkUi.Box(vertical: true, spacing: 6);
        LinuxNative.tl_gtk_widget_set_expand(col, 1, 0);

        var md = new LinuxMarkdownView(mainWindow.CurrentThemePalette, mainWindow.OpenCtoProofLink);
        var cleanText = CtoGoalMarkerFilter.StripInternalGoalComments(message.Text);
        md.SetMarkdown(cleanText);
        if (message == streamingMessage)
            streamingMarkdownView = md;
        LinuxNative.tl_gtk_box_append(col, md.RootWidget);

        if (!string.IsNullOrWhiteSpace(message.Error))
            LinuxNative.tl_gtk_box_append(col, GtkUi.Label(message.Error, cssClass: "tl-attention", selectable: true, wrap: true));

        return col;
    }

    private static nint BuildUserBubble(ChatableMessage message)
    {
        var outer = GtkUi.Box(vertical: false, spacing: 0);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(outer, sp);

        var bubble = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-bubble-user");
        var goal = CtoGoalCommand.Parse(message.Text);
        if (goal.IsGoal)
            LinuxNative.tl_gtk_box_append(bubble, GtkUi.Label("◎ GOAL", cssClass: "tl-goal-badge"));
        if (!string.IsNullOrWhiteSpace(goal.Body))
            LinuxNative.tl_gtk_box_append(bubble, GtkUi.Label(goal.Body, selectable: true, wrap: true));
        if (message.Attachments.Count > 0)
        {
            var attRow = GtkUi.Box(vertical: false, spacing: 4);
            foreach (var att in message.Attachments)
                LinuxNative.tl_gtk_box_append(attRow, GtkUi.Label($"🖼 {att.Filename}", cssClass: "tl-pill tl-small"));
            LinuxNative.tl_gtk_box_append(bubble, attRow);
        }

        LinuxNative.tl_gtk_box_append(outer, bubble);
        return outer;
    }

    // =========================================================================
    // QUEUE BAR ABOVE COMPOSER & ATTACHMENTS
    // =========================================================================

    private void RenderQueuedPrompts()
    {
        LinuxNative.tl_gtk_box_clear(queuedBar);
        if (queuedPrompts.Count == 0)
        {
            LinuxNative.tl_gtk_widget_set_visible(queuedBar, 0);
            return;
        }

        LinuxNative.tl_gtk_widget_set_visible(queuedBar, 1);
        LinuxNative.tl_gtk_box_append(queuedBar, GtkUi.Label($"FILE D’ATTENTE ({queuedPrompts.Count})", cssClass: "tl-section-title"));

        foreach (var item in queuedPrompts)
        {
            var captured = item;
            var row = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-cto-queue-item");
            var preview = string.IsNullOrWhiteSpace(item.Text)
                ? $"[{item.Attachments.Count} image(s)]"
                : CtoText.Shorten(item.Text.Replace('\n', ' '), 96);
            var lbl = GtkUi.Label(preview, cssClass: "tl-small", ellipsize: true);
            LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
            LinuxNative.tl_gtk_box_append(row, lbl);
            LinuxNative.tl_gtk_box_append(row, GtkUi.Button("×", () =>
            {
                queuedPrompts.Remove(captured);
                RenderQueuedPrompts();
            }, "Retirer de la file", "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(queuedBar, row);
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
                try { LinuxNative.tl_gtk_box_append(chip, GtkUi.PictureFromBytes(File.ReadAllBytes(att.LocalPath), 24, 24)); }
                catch { }
            }
            LinuxNative.tl_gtk_box_append(chip, GtkUi.Label(att.Filename, cssClass: "tl-small"));
            LinuxNative.tl_gtk_box_append(chip, GtkUi.Button("×", () =>
            {
                pendingAttachments.Remove(captured);
                RenderPendingAttachments();
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(attachmentsBar, chip);
        }
    }

    private async Task TryPasteClipboardImageOrTextAsync()
    {
        var png = await GtkUi.ReadClipboardPngAsync();
        if (png is { Length: > 0 })
        {
            var saved = chatableStore.SaveAttachmentBytes(workspace.Cto.TabId, png, $"capture-{DateTime.Now:HHmmss}.png", "png");
            GtkUi.Dispatch(() =>
            {
                pendingAttachments.Add(saved);
                RenderPendingAttachments();
            });
            return;
        }

        var text = await GtkUi.ReadClipboardTextAsync();
        if (!string.IsNullOrEmpty(text))
            GtkUi.Dispatch(() => LinuxNative.tl_gtk_textview_insert_at_cursor(composerTextView, text));
    }

    private async Task AttachImageInteractiveAsync()
    {
        var path = await GtkDialogs.PickImageFileAsync(mainWindow.WindowHandle);
        if (string.IsNullOrWhiteSpace(path)) return;
        try
        {
            var att = chatableStore.CopyAttachmentFile(workspace.Cto.TabId, path);
            pendingAttachments.Add(att);
            RenderPendingAttachments();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(mainWindow.WindowHandle, "Pièce jointe impossible", ex.Message);
        }
    }

    // =========================================================================
    // SUBMIT, QUEUE, STREAMING & STOP
    // =========================================================================

    private void RequestBriefing() => SubmitPrompt(CtoPromptBuilder.BriefingRequest, []);

    private void OnSendOrStopClicked()
    {
        if ((activeTurn is not null || isCompactingContext) && string.IsNullOrWhiteSpace(GtkUi.GetTextViewText(composerTextView)) && pendingAttachments.Count == 0)
            StopCurrentTurn();
        else
            SubmitFromComposer();
    }

    private void SubmitFromComposer()
    {
        var text = GtkUi.GetTextViewText(composerTextView).Trim();
        if (CtoCommands.ImmediateIn(text) is { } cmd)
        {
            SetComposerText("", 0);
            RunImmediateCommand(cmd.Action);
            return;
        }

        if (text.Length == 0 && pendingAttachments.Count == 0)
            return;

        var attached = pendingAttachments.ToList();
        pendingAttachments.Clear();
        RenderPendingAttachments();
        SetComposerText("", 0);
        SubmitPrompt(text, attached);
    }

    public bool SubmitExternalPrompt(string prompt, IReadOnlyList<string>? imagePaths = null)
    {
        var attached = new List<ChatableImageAttachment>();
        if (imagePaths is { Count: > 0 })
        {
            foreach (var p in imagePaths.Take(10))
                attached.Add(chatableStore.CopyAttachmentFile(workspace.Cto.TabId, p));
        }
        return SubmitPrompt(prompt.Trim(), attached);
    }

    private bool SubmitPrompt(string userPrompt, List<ChatableImageAttachment> attachments)
    {
        if (attachments.Count == 0 && CtoContextCompaction.TryParseManualCommand(userPrompt, out var manualFocus))
        {
            if (activeTurn is not null || isCompactingContext)
            {
                queuedPrompts.Add(new ChatableQueuedPrompt(userPrompt, []));
                RenderQueuedPrompts();
                return false;
            }
            StartContextCompaction(workspace.Cto.AgentKind, manualFocus);
            return true;
        }

        if (activeTurn is not null || isCompactingContext)
        {
            queuedPrompts.Add(new ChatableQueuedPrompt(userPrompt, attachments));
            RenderQueuedPrompts();
            return false;
        }

        if (ShouldAutoCompact(workspace.Cto.AgentKind))
        {
            queuedPrompts.Insert(0, new ChatableQueuedPrompt(userPrompt, attachments));
            RenderQueuedPrompts();
            StartContextCompaction(workspace.Cto.AgentKind, focus: null);
            return false;
        }

        var goal = CtoGoalCommand.Parse(userPrompt);
        goalActive = goal.IsGoal;

        transcript.Messages.Add(new ChatableMessage
        {
            Role = ChatableMessageRole.User,
            Agent = workspace.Cto.AgentKind,
            Text = userPrompt,
            Attachments = attachments
        });

        StartTurn(
            (agent, isFirst, handoff) => CtoPromptBuilder.WrapUserPrompt(
                userPrompt: CtoCommands.Expand(goal, commands),
                tabId: workspace.Cto.TabId,
                targets: CtoProjectControl.BuildEnabledTargets(workspace),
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
                strategyIndex: CtoStrategyMemory.Shared.Index(CtoProjectControl.BuildEnabledTargets(workspace)),
                kanbanMode: workspace.Cto.KanbanMode),
            attachments: attachments);
        return true;
    }

    private void StartTurn(
        Func<ChatableAgentKind, bool, CtoContextCompactionHandoff?, string> buildPrompt,
        string activity = "Réflexion…",
        Func<string>? withoutAnswer = null,
        IReadOnlyList<ChatableImageAttachment>? attachments = null)
    {
        liveActivity = activity;
        var cto = workspace.Cto;
        var agent = cto.AgentKind;
        var launch = CtoAgentChoices.Validate(
            agent, cto.GetModelOverride(agent), cto.GetEffortOverride(agent), workerManager.Catalog.Snapshots);

        var convId = cto.GetConversationId(agent);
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
        SetRunningUi(true, activity);

        var extraDirs = CtoProjectControl.BuildEnabledTargets(workspace)
            .Where(static t => t.HostKind == HostKind.Local && Directory.Exists(t.Directory))
            .Select(static t => t.Directory)
            .ToArray();
        var imagePaths = attachments?.Select(static a => a.LocalPath).Where(File.Exists).ToArray();

        var request = new ChatableTurnRequest(
            Agent: agent,
            Prompt: buildPrompt(agent, isFreshThread, consumedHandoff),
            Location: cto.OrchestratorLocation,
            Connections: workspace.Connections,
            ConversationId: convId,
            TabId: cto.TabId,
            ImagePaths: imagePaths,
            Model: launch.Model,
            Effort: launch.Effort,
            ExtraEnvironment: extraEnvProvider(),
            AdditionalDirectories: extraDirs);

        var buf = new StringBuilder();
        activeTurn = agentClient.StartTurn(
            request,
            update =>
            {
                GtkUi.Dispatch(() =>
                {
                    if (disposed || streamingMessage != assistantMsg) return;
                    switch (update)
                    {
                        case ChatableStreamUpdate.ConversationId cid:
                            cto.SetConversationId(agent, cid.Id);
                            queueSave();
                            break;
                        case ChatableStreamUpdate.TextDelta delta:
                            buf.Append(delta.Delta);
                            assistantMsg.Text = CtoGoalMarkerFilter.StripInternalGoalComments(buf.ToString());
                            ScheduleStreamMarkdownRefresh();
                            break;
                        case ChatableStreamUpdate.Activity act:
                            liveActivity = string.IsNullOrWhiteSpace(act.Label) ? "En cours…" : act.Label!;
                            LinuxNative.tl_gtk_label_set_text(liveStatusLabel, liveActivity);
                            break;
                        case ChatableStreamUpdate.Usage usage:
                            transcript.MergeUsage(usage.Summary, agent);
                            RefreshContextGauge();
                            break;
                    }
                });
            },
            outcome =>
            {
                GtkUi.Dispatch(() =>
                {
                    if (disposed || !transcript.Messages.Contains(assistantMsg)) return;
                    var usedHandoff = activeTurnHandoff;
                    if (streamingMessage == assistantMsg)
                    {
                        GtkUi.StopTimer(ref streamTimerId);
                        streamDirty = false;
                        activeTurn = null;
                        activeTurnHandoff = null;
                        streamingMessage = null;
                        streamingMarkdownView = null;
                        SetRunningUi(false, "");
                    }

                    switch (outcome)
                    {
                        case ChatableTurnOutcome.Succeeded ok:
                        {
                            if (!string.IsNullOrWhiteSpace(ok.Result.ConversationId))
                                cto.SetConversationId(agent, ok.Result.ConversationId);
                            if (ok.Result.Usage is { } finalUsage)
                                transcript.MergeUsage(finalUsage, agent);
                            var raw = string.IsNullOrWhiteSpace(ok.Result.ResponseText)
                                ? buf.ToString()
                                : ok.Result.ResponseText;
                            assistantMsg.Text = CtoGoalMarkerFilter.StripInternalGoalComments(raw);
                            _ = ExecuteInlineCtoActionsAsync(raw);
                            notifications.NotifyCtoMessage(cto.TabId, assistantMsg.Id, assistantMsg.Text, "CTO");
                            break;
                        }
                        case ChatableTurnOutcome.Failed fail:
                            if (usedHandoff is not null &&
                                string.IsNullOrWhiteSpace(cto.GetConversationId(agent)) &&
                                transcript.PendingCompactionHandoff is null)
                            {
                                transcript.PendingCompactionHandoff = usedHandoff;
                            }
                            assistantMsg.Error = fail.ErrorMessage;
                            if (withoutAnswer is not null && string.IsNullOrWhiteSpace(assistantMsg.Text))
                                assistantMsg.Text = CtoGoalMarkerFilter.StripInternalGoalComments(withoutAnswer());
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

                    if (activeTurn is not null || isCompactingContext) return;
                    if (outcome is ChatableTurnOutcome.Succeeded && ShouldAutoCompact(agent))
                    {
                        StartContextCompaction(agent, focus: null);
                        return;
                    }
                    if (queuedPrompts.Count > 0)
                    {
                        var next = queuedPrompts[0];
                        queuedPrompts.RemoveAt(0);
                        RenderQueuedPrompts();
                        SubmitPrompt(next.Text, [.. next.Attachments]);
                    }
                    else if (outcome is not ChatableTurnOutcome.Cancelled)
                    {
                        ReportCompletions();
                    }
                });
            });
    }

    private void ScheduleStreamMarkdownRefresh()
    {
        streamDirty = true;
        if (streamTimerId != 0) return;
        streamTimerId = GtkUi.StartTimer(70, () =>
        {
            streamTimerId = 0;
            if (disposed || !streamDirty || streamingMarkdownView is null || streamingMessage is null)
                return false;
            streamDirty = false;
            streamingMarkdownView.SetMarkdown(streamingMessage.Text);
            LinuxNative.tl_gtk_scrolled_scroll_to_bottom(transcriptScroll);
            return false;
        });
    }

    private void SetRunningUi(bool running, string status)
    {
        LinuxNative.tl_gtk_widget_set_visible(liveStatusRow, running ? 1 : 0);
        if (running)
            LinuxNative.tl_gtk_label_set_text(liveStatusLabel, status);
        LinuxNative.tl_gtk_button_set_label(sendStopBtn, running ? "■ Arrêter" : "Envoyer ↵");
        if (running)
        {
            LinuxNative.tl_gtk_widget_remove_css_class(sendStopBtn, "tl-btn-primary");
            LinuxNative.tl_gtk_widget_add_css_class(sendStopBtn, "tl-btn-danger");
        }
        else
        {
            LinuxNative.tl_gtk_widget_remove_css_class(sendStopBtn, "tl-btn-danger");
            LinuxNative.tl_gtk_widget_add_css_class(sendStopBtn, "tl-btn-primary");
        }
    }

    private async Task ExecuteInlineCtoActionsAsync(string markdown)
    {
        foreach (var directive in CtoActionBlockParser.Parse(markdown))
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
                            ComputerUse: sp.ComputerUse)).ConfigureAwait(false);
                        break;
                    case CtoActionDirective.Send sd:
                        workerManager.SendToWorker(sd.WorkerId, sd.Prompt);
                        break;
                    case CtoActionDirective.Stop st:
                        workerManager.StopWorker(st.WorkerId);
                        break;
                }
            }
            catch { }
        }
    }

    public void StopCurrentTurn()
    {
        goalActive = false;
        CancelContextCompaction();
        CancelTurn();
    }

    private void CancelTurn()
    {
        activeTurn?.Cancel();
        activeTurn = null;
        SetRunningUi(isCompactingContext, isCompactingContext ? "Compaction du contexte…" : "");
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        dictation.PhaseChanged -= OnDictationPhaseChanged;
        dictation.LevelChanged -= OnDictationLevelChanged;
        dictation.Transcribed -= OnDictationTranscribed;
        dictation.Noticed -= ShowNotice;
        workerManager.Catalog.Changed -= OnCatalogChanged;
        GtkUi.StopTimer(ref streamTimerId);
        GtkUi.StopTimer(ref noticeTimerId);
        GtkUi.StopTimer(ref completionTimerId);
        GtkUi.StopTimer(ref workerElapsedTimerId);
        CancelContextCompaction();
        activeTurn?.Cancel();
    }
}
