using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

internal sealed partial class LinuxCtoView
{
    private sealed record ComposerSuggestion(string Primary, string? Secondary, Action Accept);

    private IReadOnlyList<ChatableSlashCommand> commands = CtoCommands.BuiltIn;
    private IReadOnlyList<ComposerSuggestion> activeSuggestions = [];
    private ChatableAutocompleteTrigger? activeTrigger;
    private int selectedSuggestionIndex;
    private int dismissedAt = -1;
    private bool suppressComposerEvents;
    private bool goalActive;

    private void AttachComposerKeyboard()
    {
        var keyCb = GtkUi.Pin<LinuxNative.KeyCb>((_, keyval, _, gdkState, isRelease, _) =>
        {
            if (isRelease != 0 || disposed) return 0;
            var shift = (gdkState & (1u << 0)) != 0;
            var ctrl = (gdkState & (1u << 2)) != 0;
            var alt = (gdkState & (1u << 3)) != 0;

            // Ctrl+Shift+M -> Toggle dictation
            if (ctrl && shift && !alt && keyval is 'm' or 'M')
            {
                ToggleDictation();
                return 1;
            }

            // Ctrl+V -> Paste PNG screenshot or text
            if (ctrl && !shift && !alt && keyval is 'v' or 'V')
            {
                _ = TryPasteClipboardImageOrTextAsync();
                return 1;
            }

            // While dictation is active: Enter validates, Escape cancels
            if (dictation.Phase != Core.Voice.DictationPhase.Idle)
            {
                if (!ctrl && !shift && !alt && keyval is 0xFF0D or 0xFF8D)
                {
                    dictation.Finish();
                    return 1;
                }
                if (keyval == 0xFF1B)
                {
                    dictation.Cancel();
                    return 1;
                }
            }

            // Autocomplete menu steering (Up, Down, Enter, Tab, Escape)
            if (activeSuggestions.Count > 0 && !shift && !ctrl && !alt)
            {
                if (keyval == 0xFF54) // Down
                {
                    selectedSuggestionIndex = (selectedSuggestionIndex + 1) % activeSuggestions.Count;
                    RenderAutocompleteMenu();
                    return 1;
                }
                if (keyval == 0xFF52) // Up
                {
                    selectedSuggestionIndex = (selectedSuggestionIndex - 1 + activeSuggestions.Count) % activeSuggestions.Count;
                    RenderAutocompleteMenu();
                    return 1;
                }
                if (keyval is 0xFF09 or 0xFF0D or 0xFF8D) // Tab or Enter
                {
                    var chosen = activeSuggestions[Math.Clamp(selectedSuggestionIndex, 0, activeSuggestions.Count - 1)];
                    chosen.Accept();
                    return 1;
                }
                if (keyval == 0xFF1B) // Escape
                {
                    dismissedAt = activeTrigger?.StartOffset ?? -1;
                    CloseSuggestions();
                    return 1;
                }
            }

            // Escape cancels active turn or compaction if no autocomplete is open
            if (keyval == 0xFF1B && (activeTurn is not null || isCompactingContext))
            {
                StopCurrentTurn();
                return 1;
            }

            // Enter (without Shift) submits message (or queues it if CTO is running)
            if (!shift && !ctrl && !alt && keyval is 0xFF0D or 0xFF8D)
            {
                SubmitFromComposer();
                return 1;
            }

            return 0;
        });

        LinuxNative.tl_gtk_attach_window_keys(composerTextView, keyCb, 0);
    }

    private void OnComposerTextChanged()
    {
        if (suppressComposerEvents || disposed)
            return;
        RefreshSuggestions(force: false);
    }

    private void RefreshSuggestions(bool force)
    {
        var text = GtkUi.GetTextViewText(composerTextView);
        var caret = GtkUi.GetTextViewCursorUtf16Offset(composerTextView, text);
        var trigger = CtoCommands.Detect(text, caret);
        if (trigger is null)
            dismissedAt = -1;
        if (trigger is null || trigger.StartOffset == dismissedAt)
        {
            CloseSuggestions();
            return;
        }
        if (trigger == activeTrigger && !force)
            return;

        activeTrigger = trigger;
        selectedSuggestionIndex = 0;

        if (trigger.Kind == ChatableTriggerKind.Project)
        {
            var targets = CtoProjectControl.BuildEnabledTargets(workspace).Select(CtoProjectMention.For);
            activeSuggestions = CtoProjectMention.Filter(targets, trigger.Query)
                .Select(project => new ComposerSuggestion(
                    project.Name,
                    project.Machine,
                    () => ApplyEdit(CtoCommands.Insert(text, trigger, project.Token))))
                .ToArray();
        }
        else
        {
            activeSuggestions = CtoCommands.Filter(commands, trigger, text)
                .Select(cmd => new ComposerSuggestion(
                    cmd.Command,
                    cmd.Subtitle,
                    () => ChooseSlashCommand(cmd, trigger, text)))
                .ToArray();
        }

        RenderAutocompleteMenu();
    }

    private void RenderAutocompleteMenu()
    {
        LinuxNative.tl_gtk_box_clear(autocompleteBox);
        if (activeSuggestions.Count == 0)
        {
            LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 0);
            return;
        }

        LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 1);
        for (var i = 0; i < activeSuggestions.Count; i++)
        {
            var item = activeSuggestions[i];
            var selected = i == selectedSuggestionIndex;
            var label = string.IsNullOrWhiteSpace(item.Secondary)
                ? item.Primary
                : $"{item.Primary}   —   {item.Secondary}";
            var css = selected
                ? "tl-autocomplete-row tl-autocomplete-row-selected tl-small"
                : "tl-autocomplete-row tl-small";
            var btn = GtkUi.LeftButton(label, item.Accept, cssClass: css);
            LinuxNative.tl_gtk_box_append(autocompleteBox, btn);
        }
    }

    private void ChooseSlashCommand(ChatableSlashCommand command, ChatableAutocompleteTrigger trigger, string currentText)
    {
        if (!CtoCommands.IsImmediate(command.Action))
        {
            ApplyEdit(CtoCommands.Prefix(currentText, trigger, command.Command));
            return;
        }
        ApplyEdit(CtoCommands.Remove(currentText, trigger));
        RunImmediateCommand(command.Action);
    }

    private void ApplyEdit((string Text, int Caret) edit)
    {
        SetComposerText(edit.Text, edit.Caret);
        CloseSuggestions();
        FocusComposer();
    }

    private void SetComposerText(string text, int caretUtf16)
    {
        suppressComposerEvents = true;
        try
        {
            LinuxNative.tl_gtk_textview_set_text(composerTextView, text);
            GtkUi.SetTextViewCursorUtf16Offset(composerTextView, text, caretUtf16);
        }
        finally
        {
            suppressComposerEvents = false;
        }
    }

    private void CloseSuggestions()
    {
        activeTrigger = null;
        activeSuggestions = [];
        selectedSuggestionIndex = 0;
        LinuxNative.tl_gtk_box_clear(autocompleteBox);
        LinuxNative.tl_gtk_widget_set_visible(autocompleteBox, 0);
    }

    private async Task DiscoverSkillsAsync()
    {
        try
        {
            var found = await ChatableAutocomplete.DiscoverSlashCommandsAsync(
                workspace.Cto.OrchestratorLocation,
                workspace.Connections.ToArray()).ConfigureAwait(false);
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                commands = CtoCommands.With(found);
                if (activeSuggestions.Count > 0)
                    RefreshSuggestions(force: true);
            });
        }
        catch { }
    }

    private void RunImmediateCommand(ChatableSlashActionKind action)
    {
        switch (action)
        {
            case ChatableSlashActionKind.NewConversation:
                ResetConversation();
                break;
            case ChatableSlashActionKind.OpenHistory:
                ShowHistoryMenu();
                break;
            case ChatableSlashActionKind.OpenModelPicker:
            case ChatableSlashActionKind.OpenEffortPicker:
                ShowCtoSettingsDialog();
                break;
            case ChatableSlashActionKind.OpenTerminal:
            {
                var agent = workspace.Cto.AgentKind;
                var convId = workspace.Cto.GetConversationId(agent) ?? "";
                resumeInTerminal(agent, convId, workspace.Cto.OrchestratorLocation);
                break;
            }
            case ChatableSlashActionKind.Help:
                ShowHelpMessage();
                break;
        }
    }

    public void ResetConversation()
    {
        LeaveConversation();
        transcript = conversations.StartNew(transcript);
        RefreshHeaderControls();
        RenderTranscript();
        queueSave();
    }

    private void ResumeConversation(ChatableArchivedConversation earlier)
    {
        LeaveConversation();
        transcript = conversations.Resume(earlier, transcript);
        RefreshHeaderControls();
        RenderTranscript();
        queueSave();
    }

    private void LeaveConversation()
    {
        queuedPrompts.Clear();
        RenderQueuedPrompts();
        goalActive = false;
        activeTurnHandoff = null;
        ForgetCompletions();
        CancelContextCompaction();
        CancelTurn();
        GtkUi.StopTimer(ref streamTimerId);
        streamingMessage = null;
        streamingMarkdownView = null;
    }

    private void ShowHistoryMenu()
    {
        var earlier = conversations.Earlier(transcript);
        var items = new List<(string Label, Action? Handler, bool Enabled)>();
        if (earlier.Count == 0)
        {
            items.Add(("Aucune conversation précédente", null, false));
        }
        else
        {
            foreach (var conv in earlier.Take(20))
            {
                var captured = conv;
                var stamp = conv.UpdatedAt.ToLocalTime().ToString("d MMM HH:mm");
                items.Add(($"{conv.Title}  ·  {stamp}", () => ResumeConversation(captured), true));
            }
        }
        GtkUi.ShowMenu(historyBtn, items);
    }

    private void ShowHelpMessage()
    {
        var msg = new ChatableMessage
        {
            Role = ChatableMessageRole.Assistant,
            Text = CtoCommands.Help()
        };
        transcript.Messages.Add(msg);
        chatableStore.SaveTranscript(workspace.Cto.TabId, transcript);
        if (activeTurn is null)
        {
            RenderTranscript();
            return;
        }
        LinuxNative.tl_gtk_box_append(transcriptColumn, BuildMessageWidget(msg));
        LinuxNative.tl_gtk_scrolled_scroll_to_bottom(transcriptScroll);
    }
}
