using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.SoftwareFactory;
using Termiable.Linux.Markdown;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Kanban;

internal enum KanbanDialogResultKind
{
    Cancelled,
    Saved,
    Deleted
}

internal sealed record KanbanDialogOutcome(
    KanbanDialogResultKind Kind,
    KanbanTicketDraft? Draft = null);

/// <summary>
/// Resizable 2-Tab Kanban Ticket Dialog:
/// 1. Tâche (single-field unified Markdown request, Aperçu/Éditer Ctrl+E toggle, Status &amp; Project dropdowns
///    preserving external projects, Agent attention banner, Replies thread + Reply/Revision composer, Pause/Resume/Delete, advanced fields).
/// 2. Activité (KanbanAgentActivityStore + KanbanAgentLogParser live SoftwareFactory SQLite &amp; NDJSON log inspector
///    with Lisible / Brut toggle!).
/// </summary>
internal static class LinuxKanbanTicketDialog
{
    public static Task<KanbanDialogOutcome> ShowAsync(
        nint parentWindow,
        KanbanTicket? existingTicket,
        KanbanStatus initialStatus,
        IReadOnlyList<KanbanProjectOption> availableProjects,
        Guid? defaultProjectId,
        KanbanMachineTarget machineTarget,
        Func<ThemePalette> paletteProvider,
        Func<Guid, Task>? onQuickResumeTicket = null,
        Func<Guid, bool, Task>? onQuickTogglePause = null,
        SoftwareFactoryClient? sfClient = null)
    {
        var tcs = new TaskCompletionSource<KanbanDialogOutcome>(TaskCreationOptions.RunContinuationsAsynchronously);
        var isNew = existingTicket is null;
        nint dialog = 0;
        uint activityPollTimer = 0;
        var closed = false;

        void Complete(KanbanDialogOutcome outcome)
        {
            if (closed) return;
            closed = true;
            GtkUi.StopTimer(ref activityPollTimer);
            if (dialog != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dialog);
                dialog = 0;
            }
            tcs.TrySetResult(outcome);
        }

        var closeCb = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Complete(new KanbanDialogOutcome(KanbanDialogResultKind.Cancelled));
            return 1;
        });

        var windowTitle = isNew ? "Nouvelle tâche Kanban" : $"Tâche · {existingTicket!.Title}";
        dialog = LinuxNative.tl_gtk_dialog_new(parentWindow, windowTitle, 800, 640, 1, closeCb, 0);

        var outer = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-window");

        // Top 2-Tab Switcher: Tâche | Activité
        var tabBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        var activeTab = 0;
        nint tacheTabBtn = 0;
        nint activiteTabBtn = 0;
        var bodyStack = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(bodyStack, 1, 1);

        var tachePage = GtkUi.Box(vertical: true, spacing: 10);
        LinuxNative.tl_gtk_widget_set_margins(tachePage, 14, 14, 16, 16);
        LinuxNative.tl_gtk_widget_set_expand(tachePage, 1, 1);

        var activitePage = GtkUi.Box(vertical: true, spacing: 8);
        LinuxNative.tl_gtk_widget_set_margins(activitePage, 10, 10, 12, 12);
        LinuxNative.tl_gtk_widget_set_expand(activitePage, 1, 1);
        LinuxNative.tl_gtk_widget_set_visible(activitePage, 0);

        Action? refreshActivityNow = null;

        void SwitchMainTab(int index)
        {
            activeTab = index;
            LinuxNative.tl_gtk_widget_set_visible(tachePage, index == 0 ? 1 : 0);
            LinuxNative.tl_gtk_widget_set_visible(activitePage, index == 1 ? 1 : 0);
            if (index == 0)
            {
                LinuxNative.tl_gtk_widget_add_css_class(tacheTabBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_remove_css_class(activiteTabBtn, "tl-btn-selected");
            }
            else
            {
                LinuxNative.tl_gtk_widget_remove_css_class(tacheTabBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_add_css_class(activiteTabBtn, "tl-btn-selected");
                refreshActivityNow?.Invoke();
            }
        }

        tacheTabBtn = GtkUi.Button("📝 Tâche", () => SwitchMainTab(0), cssClass: "tl-btn-flat tl-btn-selected");
        var actLabel = !string.IsNullOrWhiteSpace(existingTicket?.JobId)
            ? $"⚡ Activité ({existingTicket.JobId})"
            : "⚡ Activité";
        activiteTabBtn = GtkUi.Button(actLabel, () => SwitchMainTab(1), cssClass: "tl-btn-flat");
        if (isNew)
            LinuxNative.tl_gtk_widget_set_sensitive(activiteTabBtn, 0);

        LinuxNative.tl_gtk_box_append(tabBar, tacheTabBtn);
        LinuxNative.tl_gtk_box_append(tabBar, activiteTabBtn);
        LinuxNative.tl_gtk_box_append(outer, tabBar);

        // =====================================================================
        // TAB 1: TÂCHE
        // =====================================================================
        var tacheScrollInner = GtkUi.Box(vertical: true, spacing: 10);
        LinuxNative.tl_gtk_widget_set_expand(tacheScrollInner, 1, 0);

        // Status & Project Row (preserving ticket's existing project even if external!)
        var metaRow = GtkUi.Box(vertical: false, spacing: 10);
        var statuses = KanbanStatusExtensions.AllColumns;
        var initialStatusVal = existingTicket?.Status ?? initialStatus;
        var statusIdx = Math.Max(0, statuses.ToList().IndexOf(initialStatusVal));
        var statusDropdown = GtkUi.DropDown(statuses.Select(s => s.Title()).ToArray(), statusIdx);

        // Build project list preserving any existing unattached project on the ticket
        var projectChoices = new List<(Guid? Id, string? Name, string? Path, string Label)>
        {
            (null, null, null, "Aucun projet")
        };
        foreach (var p in availableProjects)
            projectChoices.Add((p.Id, p.Name, p.Path, $"{p.Name}  ({p.Path})"));

        var selectedProjIdx = 0;
        if (existingTicket is not null)
        {
            var matchIdx = projectChoices.FindIndex(c =>
                (existingTicket.ProjectId.HasValue && c.Id == existingTicket.ProjectId) ||
                (!string.IsNullOrWhiteSpace(existingTicket.ProjectPath) &&
                 c.Path is not null &&
                 string.Equals(
                     KanbanTicket.StandardizeStoredPath(c.Path),
                     KanbanTicket.StandardizeStoredPath(existingTicket.ProjectPath),
                     StringComparison.Ordinal)));

            if (matchIdx > 0)
            {
                selectedProjIdx = matchIdx;
            }
            else if (existingTicket.ProjectId.HasValue ||
                     !string.IsNullOrWhiteSpace(existingTicket.ProjectName) ||
                     !string.IsNullOrWhiteSpace(existingTicket.ProjectPath))
            {
                var preservedName = existingTicket.DisplayProjectName ?? "Projet externe";
                var preservedLabel = !string.IsNullOrWhiteSpace(existingTicket.ProjectPath)
                    ? $"{preservedName}  ({existingTicket.ProjectPath})"
                    : preservedName;
                projectChoices.Add((existingTicket.ProjectId, existingTicket.ProjectName ?? preservedName, existingTicket.ProjectPath, preservedLabel));
                selectedProjIdx = projectChoices.Count - 1;
            }
        }
        else if (defaultProjectId.HasValue)
        {
            var defIdx = projectChoices.FindIndex(c => c.Id == defaultProjectId);
            if (defIdx > 0) selectedProjIdx = defIdx;
        }

        var projectDropdown = GtkUi.DropDown(projectChoices.Select(c => c.Label).ToArray(), selectedProjIdx);

        LinuxNative.tl_gtk_box_append(metaRow, GtkUi.Label("Colonne :", cssClass: "tl-muted tl-small"));
        LinuxNative.tl_gtk_box_append(metaRow, statusDropdown);
        LinuxNative.tl_gtk_box_append(metaRow, GtkUi.Label("Projet :", cssClass: "tl-muted tl-small"));
        LinuxNative.tl_gtk_widget_set_expand(projectDropdown, 1, 0);
        LinuxNative.tl_gtk_box_append(metaRow, projectDropdown);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, metaRow);

        // Agent Attention / Error Banner
        if (existingTicket is { HasAttentionState: true })
        {
            var attCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card-attention");
            var headline = !string.IsNullOrWhiteSpace(existingTicket.Progress)
                ? $"⚠ {existingTicket.Progress}"
                : "⚠ Intervention requise";
            LinuxNative.tl_gtk_box_append(attCard, GtkUi.Label(headline, cssClass: "tl-attention tl-bold", wrap: true));
            if (!string.IsNullOrWhiteSpace(existingTicket.Error))
                LinuxNative.tl_gtk_box_append(attCard, GtkUi.Label(existingTicket.Error, selectable: true, wrap: true));

            if (existingTicket.CanResumeBlocked && onQuickResumeTicket is not null)
            {
                var tid = existingTicket.Id;
                var resumeBtn = GtkUi.Button("▶ Reprendre l’exécution", () =>
                {
                    _ = onQuickResumeTicket(tid);
                    Complete(new KanbanDialogOutcome(KanbanDialogResultKind.Cancelled));
                }, cssClass: "tl-btn-primary");
                LinuxNative.tl_gtk_widget_set_align(resumeBtn, 1, 3);
                LinuxNative.tl_gtk_box_append(attCard, resumeBtn);
            }
            LinuxNative.tl_gtk_box_append(tacheScrollInner, attCard);
        }

        // PR/MR chips row if present
        if (existingTicket is not null && existingTicket.EffectivePrUrls.Count > 0)
        {
            var prRow = GtkUi.Box(vertical: false, spacing: 6);
            LinuxNative.tl_gtk_box_append(prRow, GtkUi.Label("Pull Requests :", cssClass: "tl-muted tl-small"));
            foreach (var prUrl in existingTicket.EffectivePrUrls)
            {
                var target = prUrl;
                LinuxNative.tl_gtk_box_append(prRow, GtkUi.Button(
                    $"↗ {KanbanTicket.ShortPrLabel(prUrl)}",
                    () => GtkUi.OpenExternally(target),
                    tooltip: prUrl,
                    cssClass: "tl-pill"));
            }
            LinuxNative.tl_gtk_box_append(tacheScrollInner, prRow);
        }

        // Unified single-field Markdown Request + Éditer / Aperçu (Ctrl+E) toggle
        var reqHeader = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(reqHeader, GtkUi.Label("Demande (1re ligne = titre, suite = description Markdown)", cssClass: "tl-section-title"));
        var reqSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(reqSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(reqHeader, reqSpacer);

        var previewMode = !isNew && !string.IsNullOrWhiteSpace(existingTicket?.Description);
        nint editModeBtn = 0;
        nint previewModeBtn = 0;
        var requestTextView = GtkUi.TextView(monospace: false, editable: true, wrap: true);
        LinuxNative.tl_gtk_textview_set_text(requestTextView, existingTicket?.RequestText ?? "");
        var requestEditScroll = GtkUi.Scrolled(requestTextView, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true);
        LinuxNative.tl_gtk_widget_set_size_request(requestEditScroll, -1, 200);

        var mdPreview = new LinuxMarkdownView(paletteProvider, GtkUi.OpenExternally);
        var previewCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(previewCard, mdPreview.RootWidget);

        void SetMarkdownPreviewMode(bool preview)
        {
            previewMode = preview;
            if (preview)
            {
                mdPreview.SetMarkdown(GtkUi.GetTextViewText(requestTextView));
                LinuxNative.tl_gtk_widget_set_visible(requestEditScroll, 0);
                LinuxNative.tl_gtk_widget_set_visible(previewCard, 1);
                LinuxNative.tl_gtk_widget_remove_css_class(editModeBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_add_css_class(previewModeBtn, "tl-btn-selected");
            }
            else
            {
                LinuxNative.tl_gtk_widget_set_visible(previewCard, 0);
                LinuxNative.tl_gtk_widget_set_visible(requestEditScroll, 1);
                LinuxNative.tl_gtk_widget_add_css_class(editModeBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_remove_css_class(previewModeBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_grab_focus(requestTextView);
            }
        }

        editModeBtn = GtkUi.Button("Éditer", () => SetMarkdownPreviewMode(false), "Ctrl+E", "tl-btn-flat");
        previewModeBtn = GtkUi.Button("Aperçu", () => SetMarkdownPreviewMode(true), "Ctrl+E", "tl-btn-flat");
        LinuxNative.tl_gtk_box_append(reqHeader, editModeBtn);
        LinuxNative.tl_gtk_box_append(reqHeader, previewModeBtn);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, reqHeader);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, requestEditScroll);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, previewCard);
        SetMarkdownPreviewMode(previewMode);

        // Replies Thread + Reply / Revision Composer
        nint replyTextView = 0;
        if (existingTicket is not null)
        {
            if (existingTicket.Replies.Count > 0)
            {
                LinuxNative.tl_gtk_box_append(tacheScrollInner, GtkUi.Label($"Échanges ({existingTicket.Replies.Count})", cssClass: "tl-section-title"));
                foreach (var reply in existingTicket.Replies)
                {
                    var rCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
                    var rHdr = $"{reply.Author} · {reply.CreatedAt.ToLocalTime():MMM d HH:mm}";
                    LinuxNative.tl_gtk_box_append(rCard, GtkUi.Label(rHdr, cssClass: "tl-muted tl-small tl-mono"));
                    var rMd = new LinuxMarkdownView(paletteProvider, GtkUi.OpenExternally);
                    rMd.SetMarkdown(reply.Text);
                    LinuxNative.tl_gtk_box_append(rCard, rMd.RootWidget);
                    LinuxNative.tl_gtk_box_append(tacheScrollInner, rCard);
                }
            }

            var replyHeader = existingTicket.Status == KanbanStatus.Review
                ? "Demander une révision / Répondre à l’agent"
                : "Ajouter une réponse ou consigne";
            LinuxNative.tl_gtk_box_append(tacheScrollInner, GtkUi.Label(replyHeader, cssClass: "tl-section-title"));
            replyTextView = GtkUi.TextView(monospace: false, editable: true, wrap: true);
            var replyScroll = GtkUi.Scrolled(replyTextView, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: false);
            LinuxNative.tl_gtk_widget_set_size_request(replyScroll, -1, 76);
            LinuxNative.tl_gtk_box_append(tacheScrollInner, replyScroll);
        }

        // Collapsible Extra Options (Branch, PR URL, Progress, Job ID)
        var extraVisible = false;
        var extraBox = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        var branchEntry = GtkUi.Entry(existingTicket?.Branch ?? "", "feature/branch-name");
        var prUrlEntry = GtkUi.Entry(existingTicket is not null ? string.Join(", ", existingTicket.EffectivePrUrls) : "", "https://github.com/org/repo/pull/123");
        var progressEntry = GtkUi.Entry(existingTicket?.Progress ?? "", "Progression…");
        var jobIdEntry = GtkUi.Entry(existingTicket?.JobId ?? "", "sf-job-id");

        void AppendLabeledField(string lbl, nint field)
        {
            var r = GtkUi.Box(vertical: false, spacing: 8);
            var l = GtkUi.Label(lbl, cssClass: "tl-muted tl-small");
            LinuxNative.tl_gtk_widget_set_size_request(l, 95, -1);
            LinuxNative.tl_gtk_widget_set_expand(field, 1, 0);
            LinuxNative.tl_gtk_box_append(r, l);
            LinuxNative.tl_gtk_box_append(r, field);
            LinuxNative.tl_gtk_box_append(extraBox, r);
        }

        AppendLabeledField("Branche :", branchEntry);
        AppendLabeledField("PR / MR URLs :", prUrlEntry);
        AppendLabeledField("Progression :", progressEntry);
        AppendLabeledField("Job ID (SF) :", jobIdEntry);
        LinuxNative.tl_gtk_widget_set_visible(extraBox, 0);

        nint extraToggleBtn = 0;
        extraToggleBtn = GtkUi.Button("▸ Options avancées", () =>
        {
            extraVisible = !extraVisible;
            LinuxNative.tl_gtk_button_set_label(extraToggleBtn, extraVisible ? "▾ Options avancées" : "▸ Options avancées");
            LinuxNative.tl_gtk_widget_set_visible(extraBox, extraVisible ? 1 : 0);
        }, cssClass: "tl-btn-flat tl-small tl-muted");
        LinuxNative.tl_gtk_widget_set_align(extraToggleBtn, 1, 3);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, extraToggleBtn);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, extraBox);

        var errorNotice = GtkUi.Label("", cssClass: "tl-attention tl-small", wrap: true);
        LinuxNative.tl_gtk_widget_set_visible(errorNotice, 0);
        LinuxNative.tl_gtk_box_append(tacheScrollInner, errorNotice);

        LinuxNative.tl_gtk_box_append(tachePage, GtkUi.Scrolled(tacheScrollInner));

        // Footer Action Bar on Tâche tab
        var pausedState = existingTicket?.Paused ?? false;
        var footer = GtkUi.Box(vertical: false, spacing: 8);

        if (!isNew)
        {
            LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Supprimer…", () =>
            {
                _ = Task.Run(async () =>
                {
                    var confirmed = await GtkUi.InvokeAsync(() =>
                        GtkDialogs.ConfirmAsync(dialog, "Supprimer la tâche",
                            $"Supprimer définitivement « {existingTicket!.Title} » ?",
                            confirmLabel: "Supprimer", destructive: true)).Unwrap();
                    if (confirmed)
                        GtkUi.Dispatch(() => Complete(new KanbanDialogOutcome(KanbanDialogResultKind.Deleted)));
                });
            }, cssClass: "tl-btn-danger"));

            if (existingTicket!.SupportsCardPause && onQuickTogglePause is not null)
            {
                var pauseLabel = pausedState ? "▶ Reprendre" : "⏸ Pause";
                LinuxNative.tl_gtk_box_append(footer, GtkUi.Button(pauseLabel, () =>
                {
                    pausedState = !pausedState;
                    _ = onQuickTogglePause(existingTicket.Id, pausedState);
                    Complete(new KanbanDialogOutcome(KanbanDialogResultKind.Cancelled));
                }));
            }
        }

        var footerSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(footerSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(footer, footerSpacer);

        void SaveAndClose()
        {
            var reqText = GtkUi.GetTextViewText(requestTextView).Trim();
            var (parsedTitle, _) = KanbanTicket.SplitRequest(reqText);
            if (string.IsNullOrWhiteSpace(parsedTitle))
            {
                LinuxNative.tl_gtk_label_set_text(errorNotice, "Saisissez au moins un titre sur la première ligne.");
                LinuxNative.tl_gtk_widget_set_visible(errorNotice, 1);
                return;
            }

            var chosenStatusIdx = Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(statusDropdown), 0, statuses.Count - 1);
            var chosenProjIdx = Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(projectDropdown), 0, projectChoices.Count - 1);
            var chosenProj = projectChoices[chosenProjIdx];

            var prParts = GtkUi.GetEntryText(prUrlEntry)
                .Split([',', ' ', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .ToList();
            var replyText = replyTextView != 0 ? GtkUi.GetTextViewText(replyTextView).Trim() : "";

            var draft = new KanbanTicketDraft
            {
                Request = reqText,
                Status = statuses[chosenStatusIdx],
                ProjectId = chosenProj.Id,
                ProjectName = chosenProj.Name,
                ProjectPath = chosenProj.Path,
                Branch = KanbanTicket.CleanedOptional(GtkUi.GetEntryText(branchEntry)),
                PrUrl = prParts.FirstOrDefault(),
                PrUrls = prParts,
                Progress = KanbanTicket.CleanedOptional(GtkUi.GetEntryText(progressEntry)),
                JobId = KanbanTicket.CleanedOptional(GtkUi.GetEntryText(jobIdEntry)),
                Paused = pausedState,
                NeedsAttention = existingTicket?.NeedsAttention ?? false,
                Error = existingTicket?.Error,
                ReviewFeedback = existingTicket?.ReviewFeedback,
                AddedReply = !string.IsNullOrWhiteSpace(replyText) ? new KanbanReply(author: "user", text: replyText) : null
            };

            // Also forward direct answer/revision to SoftwareFactory daemon if linked job exists
            if (!string.IsNullOrWhiteSpace(replyText) &&
                !string.IsNullOrWhiteSpace(draft.JobId) &&
                sfClient is not null &&
                existingTicket is not null)
            {
                var jobId = draft.JobId!;
                var isRev = existingTicket.Status == KanbanStatus.Review && !existingTicket.HasAttentionState;
                _ = Task.Run(async () =>
                {
                    try
                    {
                        if (isRev) await sfClient.ReviseJobAsync(machineTarget, jobId, replyText);
                        else await sfClient.AnswerJobAsync(machineTarget, jobId, replyText);
                    }
                    catch { /* Kanban mutation already records reply + review_feedback */ }
                });
            }

            Complete(new KanbanDialogOutcome(KanbanDialogResultKind.Saved, draft));
        }

        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Annuler", () => Complete(new KanbanDialogOutcome(KanbanDialogResultKind.Cancelled))));
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button(isNew ? "Créer la tâche" : "Enregistrer", SaveAndClose, "Ctrl+S", "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(tachePage, footer);

        // =====================================================================
        // TAB 2: ACTIVITÉ (SoftwareFactory SQLite & NDJSON Log Inspector)
        // =====================================================================
        BuildActivityInspectorInto(
            activitePage,
            existingTicket,
            machineTarget,
            paletteProvider,
            isClosed: () => closed || activeTab != 1,
            out refreshActivityNow,
            out activityPollTimer);

        LinuxNative.tl_gtk_box_append(bodyStack, tachePage);
        LinuxNative.tl_gtk_box_append(bodyStack, activitePage);
        LinuxNative.tl_gtk_box_append(outer, bodyStack);

        // Dialog keyboard shortcuts: Ctrl+E toggle Markdown preview, Ctrl+S / Ctrl+Enter save, Escape cancel
        var keyCb = GtkUi.Pin<LinuxNative.KeyCb>((_, keyval, _, gdkState, isRelease, _) =>
        {
            if (isRelease != 0) return 0;
            var ctrl = (gdkState & (1u << 2)) != 0;
            if (ctrl && keyval is 'e' or 'E' && activeTab == 0)
            {
                SetMarkdownPreviewMode(!previewMode);
                return 1;
            }
            if (ctrl && (keyval is 's' or 'S' or 0xFF0D or 0xFF8D) && activeTab == 0)
            {
                SaveAndClose();
                return 1;
            }
            return 0;
        });
        LinuxNative.tl_gtk_attach_window_keys(dialog, keyCb, 0);

        LinuxNative.tl_gtk_window_set_child(dialog, outer);
        LinuxNative.tl_gtk_window_present(dialog);
        if (!previewMode)
            LinuxNative.tl_gtk_widget_grab_focus(requestTextView);

        return tcs.Task;
    }

    internal static void BuildActivityInspectorInto(
        nint container,
        KanbanTicket? ticket,
        KanbanMachineTarget machineTarget,
        Func<ThemePalette> paletteProvider,
        Func<bool> isClosed,
        out Action triggerRefresh,
        out uint pollTimerId,
        string? explicitJobId = null)
    {
        var jobId = explicitJobId ?? ticket?.JobId;
        if (string.IsNullOrWhiteSpace(jobId))
        {
            var empty = GtkUi.Label("Aucun job SoftwareFactory associé à cette tâche.", cssClass: "tl-muted", xalign: 0.5f);
            LinuxNative.tl_gtk_widget_set_expand(empty, 1, 1);
            LinuxNative.tl_gtk_widget_set_align(empty, 3, 3);
            LinuxNative.tl_gtk_box_append(container, empty);
            triggerRefresh = () => { };
            pollTimerId = 0;
            return;
        }

        var activityStore = new KanbanAgentActivityStore(target: machineTarget);
        var prUrls = ticket?.EffectivePrUrls ?? [];

        var topRow = GtkUi.Box(vertical: false, spacing: 8);
        var stateBadge = GtkUi.Label($"Job {jobId}", cssClass: "tl-pill tl-mono");
        var modelBadge = GtkUi.Label("", cssClass: "tl-pill tl-mono tl-small");
        LinuxNative.tl_gtk_widget_set_visible(modelBadge, 0);

        var showRaw = false;
        nint readableBtn = 0;
        nint rawBtn = 0;
        var mdLogView = new LinuxMarkdownView(paletteProvider, GtkUi.OpenExternally);
        var mdLogScroll = GtkUi.Scrolled(mdLogView.RootWidget);
        var rawLogTv = GtkUi.TextView(monospace: true, editable: false, wrap: false);
        var rawLogScroll = GtkUi.Scrolled(rawLogTv);
        LinuxNative.tl_gtk_widget_set_visible(rawLogScroll, 0);

        KanbanTaskActivitySnapshot? currentSnap = null;
        string? selectedSourceId = null;
        var userPickedSource = false;
        KanbanParsedLog? currentParsedLog = null;
        var loadBusy = 0;

        void ApplyLogViewMode()
        {
            LinuxNative.tl_gtk_widget_set_visible(mdLogScroll, showRaw ? 0 : 1);
            LinuxNative.tl_gtk_widget_set_visible(rawLogScroll, showRaw ? 1 : 0);
            if (showRaw)
            {
                LinuxNative.tl_gtk_widget_remove_css_class(readableBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_add_css_class(rawBtn, "tl-btn-selected");
            }
            else
            {
                LinuxNative.tl_gtk_widget_add_css_class(readableBtn, "tl-btn-selected");
                LinuxNative.tl_gtk_widget_remove_css_class(rawBtn, "tl-btn-selected");
            }
        }

        readableBtn = GtkUi.Button("Lisible", () => { showRaw = false; ApplyLogViewMode(); }, cssClass: "tl-btn-flat tl-btn-selected");
        rawBtn = GtkUi.Button("Brut", () => { showRaw = true; ApplyLogViewMode(); }, cssClass: "tl-btn-flat");

        var sourcesBox = GtkUi.Box(vertical: true, spacing: 2, cssClass: "tl-sidebar");
        LinuxNative.tl_gtk_widget_set_margins(sourcesBox, 4, 4, 4, 4);
        var sourcesScroll = GtkUi.Scrolled(sourcesBox);
        LinuxNative.tl_gtk_widget_set_size_request(sourcesScroll, 220, -1);

        async Task LoadSelectedSourceAsync(KanbanActivitySource src, KanbanTaskActivitySnapshot snap)
        {
            var parsed = await activityStore.LoadSourceContentAsync(src, snap);
            GtkUi.Dispatch(() =>
            {
                currentParsedLog = parsed;
                mdLogView.SetMarkdown(parsed.Markdown);
                LinuxNative.tl_gtk_textview_set_text(rawLogTv, parsed.RawText);

                if (!string.IsNullOrEmpty(parsed.Model))
                {
                    LinuxNative.tl_gtk_label_set_text(modelBadge, parsed.Model);
                    LinuxNative.tl_gtk_widget_set_visible(modelBadge, 1);
                }
                else
                {
                    LinuxNative.tl_gtk_widget_set_visible(modelBadge, 0);
                }
            });
        }

        void RenderSources(KanbanTaskActivitySnapshot snap)
        {
            LinuxNative.tl_gtk_box_clear(sourcesBox);
            foreach (var src in snap.Sources)
            {
                var captured = src;
                var isSel = src.Id == selectedSourceId;
                var liveDot = src.IsLive ? "● " : "";
                var btn = GtkUi.Button($"{liveDot}{src.Title}\n{src.Subtitle}", () =>
                {
                    selectedSourceId = captured.Id;
                    userPickedSource = true;
                    RenderSources(snap);
                    _ = LoadSelectedSourceAsync(captured, snap);
                }, cssClass: isSel ? "tl-btn-flat tl-row-selected" : "tl-btn-flat");
                LinuxNative.tl_gtk_box_append(sourcesBox, btn);
            }
        }

        async Task RefreshActivityAsync(bool force)
        {
            if (Interlocked.Exchange(ref loadBusy, 1) != 0) return;
            try
            {
                var snap = await activityStore.LoadSnapshotAsync(jobId, prUrls);
                if (!force && currentSnap is not null && snap.Equals(currentSnap) && currentParsedLog is not null && !snap.HasLiveAgent)
                    return;

                var chosen = KanbanAgentActivityStore.PickSelectedSource(snap, selectedSourceId, userPickedSource);
                selectedSourceId = chosen?.Id;
                currentSnap = snap;

                GtkUi.Dispatch(() =>
                {
                    var liveSuffix = snap.IsControllerLive || snap.HasLiveAgent ? " · En cours" : "";
                    LinuxNative.tl_gtk_label_set_text(stateBadge, $"Job {snap.JobId} · {snap.State} (T{snap.Attempt}){liveSuffix}");
                    RenderSources(snap);
                });

                if (chosen is not null)
                    await LoadSelectedSourceAsync(chosen, snap);
            }
            catch (Exception ex)
            {
                GtkUi.Dispatch(() => mdLogView.SetMarkdown($"_Erreur : {ex.Message}_"));
            }
            finally
            {
                Interlocked.Exchange(ref loadBusy, 0);
            }
        }

        LinuxNative.tl_gtk_box_append(topRow, stateBadge);
        LinuxNative.tl_gtk_box_append(topRow, modelBadge);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(topRow, sp);
        LinuxNative.tl_gtk_box_append(topRow, readableBtn);
        LinuxNative.tl_gtk_box_append(topRow, rawBtn);
        LinuxNative.tl_gtk_box_append(topRow, GtkUi.Button("↻ Rafraîchir", () => _ = RefreshActivityAsync(force: true), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(container, topRow);

        var logRightBox = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_expand(logRightBox, 1, 1);
        LinuxNative.tl_gtk_box_append(logRightBox, mdLogScroll);
        LinuxNative.tl_gtk_box_append(logRightBox, rawLogScroll);

        var split = LinuxNative.tl_gtk_paned_new(vertical: 0);
        LinuxNative.tl_gtk_widget_set_expand(split, 1, 1);
        LinuxNative.tl_gtk_paned_set_children(split, sourcesScroll, logRightBox, 0, 0, 1, 0);
        LinuxNative.tl_gtk_paned_set_position(split, 230);
        LinuxNative.tl_gtk_box_append(container, split);

        triggerRefresh = () => _ = RefreshActivityAsync(force: true);
        pollTimerId = GtkUi.StartTimer(2500, () =>
        {
            if (!isClosed())
                _ = RefreshActivityAsync(force: false);
            return true;
        });
    }
}
