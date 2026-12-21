using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Mimpli.Windows.Markdown;
using Termiable.Core.Kanban;

namespace Mimpli.Windows.Kanban;

internal enum KanbanTicketDialogOutcomeKind
{
    Cancelled,
    Saved,
    Deleted,
    ToggledPause,
    ResumedBlocked
}

internal sealed record KanbanTicketDialogResult(
    KanbanTicketDialogOutcomeKind Kind,
    KanbanTicketDraft? Draft = null,
    bool NewPausedState = false);

internal sealed class KanbanTicketDialog
{
    private readonly Window dialog;
    private readonly KanbanTicket? existing;
    private readonly IReadOnlyList<KanbanProjectOption> projects;
    private readonly KanbanAgentActivityStore activityStore;
    private readonly Action<string>? openUrl;

    private readonly Button taskTabBtn;
    private readonly Button activityTabBtn;
    private readonly Grid tabHost = new();
    private readonly FrameworkElement taskTabContent;
    private readonly FrameworkElement activityTabContent;

    // Task tab fields
    private readonly TextBox requestEditor = new()
    {
        AcceptsReturn = true,
        TextWrapping = TextWrapping.Wrap,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        VerticalContentAlignment = VerticalAlignment.Top,
        FontFamily = Ui.SansFont,
        FontSize = 13.5,
        MinHeight = 160,
        Padding = new Thickness(10, 8, 10, 8)
    };
    private readonly ScrollViewer requestPreviewScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        MinHeight = 160,
        MaxHeight = 280
    };
    private readonly MarkdownView requestMarkdownPreview;
    private readonly Button modePreviewBtn;
    private readonly Button modeEditBtn;
    private bool isPreviewMode;

    private readonly ComboBox statusCombo = new() { MinWidth = 150, Margin = new Thickness(0, 4, 10, 0) };
    private readonly ComboBox projectCombo = new() { MinWidth = 220, Margin = new Thickness(0, 4, 0, 0) };
    private readonly TextBox replyInput = new()
    {
        AcceptsReturn = true,
        TextWrapping = TextWrapping.Wrap,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        VerticalContentAlignment = VerticalAlignment.Top,
        MinHeight = 64,
        MaxHeight = 130,
        Padding = new Thickness(9, 6, 9, 6)
    };
    private readonly TextBox branchInput = new() { Margin = new Thickness(0, 3, 0, 8) };
    private readonly TextBox prUrlsInput = new() { Margin = new Thickness(0, 3, 0, 8) };
    private readonly TextBox progressInput = new() { Margin = new Thickness(0, 3, 0, 8) };
    private readonly TextBox jobIdInput = new() { Margin = new Thickness(0, 3, 0, 8), FontFamily = Ui.MonoFont };
    private readonly CheckBox needsAttentionCheck = new() { Content = "Nécessite une attention humaine", Margin = new Thickness(0, 2, 0, 4) };
    private readonly TextBlock validationLabel = new() { Margin = new Thickness(0, 4, 0, 0), Visibility = Visibility.Collapsed };

    // Activity tab fields
    private readonly StackPanel sourcesStack = new() { Margin = new Thickness(4) };
    private readonly TextBlock activityMetaBadge = new() { FontFamily = Ui.MonoFont, FontSize = 11.5, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button modeReadableBtn;
    private readonly Button modeRawBtn;
    private readonly ScrollViewer activityContentScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
        Padding = new Thickness(14, 10, 14, 14)
    };
    private readonly MarkdownView activityMarkdownView;
    private readonly TextBox activityRawBox = new()
    {
        IsReadOnly = true,
        AcceptsReturn = true,
        BorderThickness = new Thickness(0),
        FontFamily = Ui.MonoFont,
        FontSize = 12,
        TextWrapping = TextWrapping.NoWrap,
        VerticalContentAlignment = VerticalAlignment.Top
    };
    private readonly DispatcherTimer activityPollTimer;

    private KanbanTaskActivitySnapshot? currentActivitySnapshot;
    private KanbanParsedLog? currentParsedLog;
    private string? selectedSourceId;
    private bool userSelectedSource;
    private bool readableMode = true;
    private bool showingActivityTab;
    private int activityLoadVersion;
    private KanbanTicketDialogResult outcome = new(KanbanTicketDialogOutcomeKind.Cancelled);

    private sealed record StatusChoice(KanbanStatus Status)
    {
        public override string ToString() => Status.Title();
    }

    private sealed record ProjectChoice(Guid? Id, string? Name, string? Path, string Display)
    {
        public override string ToString() => Display;
    }

    internal KanbanTicketDialog(
        Window? owner,
        KanbanTicket? existing,
        IReadOnlyList<KanbanProjectOption> projects,
        KanbanMachineTarget target,
        KanbanStatus initialStatus = KanbanStatus.Todo,
        Guid? initialProjectId = null,
        bool focusReplyOnOpen = false,
        bool startOnActivityTab = false,
        Action<string>? openUrl = null)
    {
        this.existing = existing;
        this.projects = projects;
        this.openUrl = openUrl;
        activityStore = new KanbanAgentActivityStore(target: target);

        requestMarkdownPreview = new MarkdownView(onLinkClicked: LaunchUrl);
        activityMarkdownView = new MarkdownView(onLinkClicked: LaunchUrl);
        activityRawBox.SetResourceReference(Control.BackgroundProperty, Ui.KeyCanvas);
        activityRawBox.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
        validationLabel.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        taskTabBtn = Ui.FlatButton("Tâche", () => SwitchDialogTab(activity: false));
        var actHeader = new StackPanel { Orientation = Orientation.Horizontal };
        if (!string.IsNullOrWhiteSpace(existing?.JobId))
        {
            actHeader.Children.Add(new Ellipse
            {
                Width = 7,
                Height = 7,
                Fill = Ui.Brush(Ui.Theme.Accent),
                Margin = new Thickness(0, 0, 6, 0),
                VerticalAlignment = VerticalAlignment.Center
            });
        }
        actHeader.Children.Add(new TextBlock { Text = "Activité" });
        activityTabBtn = Ui.FlatButton(actHeader, () => SwitchDialogTab(activity: true));

        modePreviewBtn = Ui.FlatButton("Aperçu", () => SetMarkdownPreviewMode(true), "Aperçu Markdown (Ctrl+E)");
        modeEditBtn = Ui.FlatButton("Éditer", () => SetMarkdownPreviewMode(false), "Éditer la demande (Ctrl+E)");

        modeReadableBtn = Ui.FlatButton("Lisible", () => SetLogReadableMode(true));
        modeRawBtn = Ui.FlatButton("Brut", () => SetLogReadableMode(false));

        taskTabContent = BuildTaskTab(initialStatus, initialProjectId);
        activityTabContent = BuildActivityTab();

        var root = new DockPanel();
        var headerBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(14, 8, 14, 8)
        };
        headerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerRow = new DockPanel();
        var tabsRow = new StackPanel { Orientation = Orientation.Horizontal };
        tabsRow.Children.Add(taskTabBtn);
        tabsRow.Children.Add(activityTabBtn);
        headerRow.Children.Add(tabsRow);
        if (existing is not null && !string.IsNullOrWhiteSpace(existing.JobId))
        {
            var jobBadge = Ui.Label($"Job {existing.JobId}", size: 11.5, muted: true, mono: true);
            DockPanel.SetDock(jobBadge, Dock.Right);
            headerRow.Children.Add(jobBadge);
        }
        headerBorder.Child = headerRow;
        DockPanel.SetDock(headerBorder, Dock.Top);
        root.Children.Add(headerBorder);
        root.Children.Add(tabHost);

        var winTitle = existing is null ? "Nouvelle demande Kanban" : existing.Title;
        dialog = Ui.ResizableDialog(owner, winTitle, root, width: 780, height: 660, minWidth: 540, minHeight: 460);

        activityPollTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromSeconds(2.5)
        };
        activityPollTimer.Tick += (_, _) =>
        {
            if (showingActivityTab && dialog.IsVisible)
                _ = RefreshActivityAsync(silent: true);
        };

        dialog.PreviewKeyDown += (_, e) =>
        {
            var key = e.Key == Key.System ? e.SystemKey : e.Key;
            if (Keyboard.Modifiers == ModifierKeys.Control && key == Key.E && !showingActivityTab)
            {
                SetMarkdownPreviewMode(!isPreviewMode);
                e.Handled = true;
            }
            else if (Keyboard.Modifiers == ModifierKeys.Control && key == Key.Enter && !showingActivityTab)
            {
                TrySaveAndClose();
                e.Handled = true;
            }
            else if (key == Key.Escape && Keyboard.Modifiers == ModifierKeys.None)
            {
                dialog.DialogResult = false;
                e.Handled = true;
            }
        };

        dialog.Closed += (_, _) => activityPollTimer.Stop();

        var startPreview = existing is not null && !string.IsNullOrWhiteSpace(existing.Description) && !focusReplyOnOpen;
        SetMarkdownPreviewMode(startPreview);
        SetLogReadableMode(true);
        SwitchDialogTab(activity: startOnActivityTab);

        dialog.Loaded += (_, _) =>
        {
            if (startOnActivityTab)
                return;
            if (focusReplyOnOpen && existing is not null)
                replyInput.Focus();
            else if (!isPreviewMode)
                requestEditor.Focus();
        };
    }

    internal KanbanTicketDialogResult Show()
    {
        _ = dialog.ShowDialog();
        return outcome;
    }

    /// <summary>
    /// Opens the live SoftwareFactory job activity / NDJSON log inspector directly for a given job ID.
    /// </summary>
    internal static void ShowJobActivityModal(
        Window? owner,
        string jobId,
        string title,
        IReadOnlyList<string>? prUrls,
        KanbanMachineTarget target,
        Action<string>? openUrl = null)
    {
        var synthetic = new KanbanTicket(
            title: string.IsNullOrWhiteSpace(title) ? $"Job {jobId}" : title,
            jobId: jobId,
            prUrls: prUrls);
        var dlg = new KanbanTicketDialog(
            owner: owner,
            existing: synthetic,
            projects: [],
            target: target,
            startOnActivityTab: true,
            openUrl: openUrl);
        _ = dlg.Show();
    }

    private void SwitchDialogTab(bool activity)
    {
        showingActivityTab = activity;
        Ui.SetButtonSelected(taskTabBtn, !activity);
        Ui.SetButtonSelected(activityTabBtn, activity);
        tabHost.Children.Clear();
        tabHost.Children.Add(activity ? activityTabContent : taskTabContent);

        if (activity)
        {
            activityPollTimer.Start();
            _ = RefreshActivityAsync(silent: false);
        }
        else
        {
            activityPollTimer.Stop();
        }
    }

    // -------------------------------------------------------------------------
    // Tab 1: Tâche
    // -------------------------------------------------------------------------

    private FrameworkElement BuildTaskTab(KanbanStatus initialStatus, Guid? initialProjectId)
    {
        var outer = new DockPanel();

        // Bottom footer action bar
        var footerBorder = new Border
        {
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(16, 10, 16, 10)
        };
        footerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        footerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var footerRow = new DockPanel();
        var rightBtns = new StackPanel { Orientation = Orientation.Horizontal };
        var cancelBtn = Ui.Button("Annuler", () => dialog.DialogResult = false);
        var saveBtn = Ui.PrimaryButton(existing is null ? "Créer" : "Enregistrer", TrySaveAndClose, "Enregistrer (Ctrl+Entrée)");
        rightBtns.Children.Add(cancelBtn);
        rightBtns.Children.Add(saveBtn);
        DockPanel.SetDock(rightBtns, Dock.Right);
        footerRow.Children.Add(rightBtns);

        var leftBtns = new StackPanel { Orientation = Orientation.Horizontal };
        if (existing is not null)
        {
            leftBtns.Children.Add(Ui.DangerButton("Supprimer", () =>
            {
                if (!Ui.Confirm(dialog, "Supprimer la carte", $"Supprimer « {existing.Title} » ?", "Supprimer", destructive: true))
                    return;
                outcome = new KanbanTicketDialogResult(KanbanTicketDialogOutcomeKind.Deleted);
                dialog.DialogResult = true;
            }));

            if (existing.SupportsCardPause)
            {
                var pauseLabel = existing.Paused ? "▶ Reprendre la carte" : "⏸ Mettre en pause";
                leftBtns.Children.Add(Ui.Button(pauseLabel, () =>
                {
                    outcome = new KanbanTicketDialogResult(KanbanTicketDialogOutcomeKind.ToggledPause, NewPausedState: !existing.Paused);
                    dialog.DialogResult = true;
                }));
            }
        }
        footerRow.Children.Add(leftBtns);
        footerBorder.Child = footerRow;
        DockPanel.SetDock(footerBorder, Dock.Bottom);
        outer.Children.Add(footerBorder);

        // Scrollable form body
        var form = new StackPanel { Margin = new Thickness(18, 14, 18, 16) };

        // Request header + Aperçu / Éditer toggle
        var reqHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
        var toggleGroup = new StackPanel { Orientation = Orientation.Horizontal };
        toggleGroup.Children.Add(modePreviewBtn);
        toggleGroup.Children.Add(modeEditBtn);
        DockPanel.SetDock(toggleGroup, Dock.Right);
        reqHeader.Children.Add(toggleGroup);
        reqHeader.Children.Add(Ui.Label("Demande (1re ligne = titre, suite = description Markdown)", size: 12, muted: true));
        form.Children.Add(reqHeader);

        requestEditor.Text = existing?.RequestText ?? "";
        requestPreviewScroll.Content = Ui.Card(requestMarkdownPreview, padding: new Thickness(14, 12, 14, 12), margin: new Thickness(0));
        requestPreviewScroll.MouseDoubleClick += (_, _) => SetMarkdownPreviewMode(false);
        form.Children.Add(requestEditor);
        form.Children.Add(requestPreviewScroll);
        form.Children.Add(validationLabel);

        // Status & Project dropdowns
        var metaGrid = new WrapPanel { Margin = new Thickness(0, 12, 0, 10) };

        var statusCol = new StackPanel { Margin = new Thickness(0, 0, 12, 6) };
        statusCol.Children.Add(Ui.Label("Colonne", size: 11.5, muted: true));
        var targetStatus = existing?.Status ?? initialStatus;
        foreach (var col in KanbanStatusExtensions.AllColumns)
        {
            var choice = new StatusChoice(col);
            statusCombo.Items.Add(choice);
            if (col == targetStatus)
                statusCombo.SelectedItem = choice;
        }
        statusCol.Children.Add(statusCombo);
        metaGrid.Children.Add(statusCol);

        var projCol = new StackPanel { Margin = new Thickness(0, 0, 0, 6) };
        projCol.Children.Add(Ui.Label("Projet", size: 11.5, muted: true));
        PopulateProjectChoices(initialProjectId);
        projCol.Children.Add(projectCombo);
        metaGrid.Children.Add(projCol);
        form.Children.Add(metaGrid);

        // Agent attention / progress box
        if (existing is not null && (existing.HasAttentionState || !string.IsNullOrWhiteSpace(existing.Progress)))
        {
            var attStack = new StackPanel();
            var attRow = new DockPanel();
            if (existing.CanResumeBlocked)
            {
                var resumeBtn = Ui.PrimaryButton("Reprendre l’agent", () =>
                {
                    outcome = new KanbanTicketDialogResult(KanbanTicketDialogOutcomeKind.ResumedBlocked);
                    dialog.DialogResult = true;
                });
                DockPanel.SetDock(resumeBtn, Dock.Right);
                attRow.Children.Add(resumeBtn);
            }

            var msgText = !string.IsNullOrWhiteSpace(existing.Error)
                ? existing.Error
                : existing.Progress ?? "Attention requise";
            var lbl = Ui.Label(msgText, size: 12.5, bold: existing.HasAttentionState);
            lbl.TextWrapping = TextWrapping.Wrap;
            if (existing.HasAttentionState)
                lbl.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
            attRow.Children.Add(lbl);
            attStack.Children.Add(attRow);

            var attCard = Ui.Card(attStack, padding: new Thickness(12, 9, 12, 9), margin: new Thickness(0, 4, 0, 10));
            if (existing.HasAttentionState)
                attCard.SetResourceReference(Border.BorderBrushProperty, Ui.KeyAttention);
            form.Children.Add(attCard);
        }

        // PR chips row if existing ticket has PRs
        if (existing is { EffectivePrUrls.Count: > 0 })
        {
            var prWrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 10) };
            foreach (var prUrl in existing.EffectivePrUrls)
            {
                var captured = prUrl;
                var chip = Ui.Button($"⑂ {KanbanTicket.ShortPrLabel(captured)}", () => LaunchUrl(captured), captured);
                chip.Margin = new Thickness(0, 0, 6, 4);
                prWrap.Children.Add(chip);
            }
            form.Children.Add(prWrap);
        }

        // Replies thread + Reply/Revision composer (for existing tickets)
        if (existing is not null)
        {
            form.Children.Add(Ui.Label(
                existing.Replies.Count > 0 ? $"Échanges ({existing.Replies.Count})" : "Répondre ou demander une révision",
                size: 12, muted: true, bold: true));

            if (existing.Replies.Count > 0)
            {
                var threadStack = new StackPanel { Margin = new Thickness(0, 6, 0, 8) };
                foreach (var reply in existing.Replies)
                {
                    var itemStack = new StackPanel();
                    var head = Ui.Label($"{reply.Author} · {reply.CreatedAt.ToLocalTime():d MMM HH:mm}", size: 11, muted: true);
                    var body = Ui.Label(reply.Text, size: 12.5);
                    body.TextWrapping = TextWrapping.Wrap;
                    body.Margin = new Thickness(0, 3, 0, 0);
                    itemStack.Children.Add(head);
                    itemStack.Children.Add(body);
                    threadStack.Children.Add(Ui.Card(itemStack, padding: new Thickness(10, 7, 10, 7), margin: new Thickness(0, 0, 0, 5)));
                }
                form.Children.Add(threadStack);
            }

            replyInput.Margin = new Thickness(0, 5, 0, 10);
            form.Children.Add(replyInput);
        }

        // Collapsible advanced options
        var advBody = new StackPanel { Visibility = Visibility.Collapsed, Margin = new Thickness(0, 8, 0, 0) };
        branchInput.Text = existing?.Branch ?? "";
        prUrlsInput.Text = existing is not null ? string.Join(", ", existing.EffectivePrUrls) : "";
        progressInput.Text = existing?.Progress ?? "";
        jobIdInput.Text = existing?.JobId ?? "";
        needsAttentionCheck.IsChecked = existing?.NeedsAttention == true;

        advBody.Children.Add(Ui.Label("Branche Git", size: 11.5, muted: true));
        advBody.Children.Add(branchInput);
        advBody.Children.Add(Ui.Label("URL(s) PR / MR (séparées par des virgules)", size: 11.5, muted: true));
        advBody.Children.Add(prUrlsInput);
        advBody.Children.Add(Ui.Label("Progression", size: 11.5, muted: true));
        advBody.Children.Add(progressInput);
        advBody.Children.Add(Ui.Label("SoftwareFactory Job ID", size: 11.5, muted: true));
        advBody.Children.Add(jobIdInput);
        advBody.Children.Add(needsAttentionCheck);

        Button? advToggle = null;
        advToggle = Ui.FlatButton("▸ Options avancées", () =>
        {
            var open = advBody.Visibility != Visibility.Visible;
            advBody.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
            if (advToggle is not null)
                advToggle.Content = open ? "▾ Options avancées" : "▸ Options avancées";
        });
        advToggle.HorizontalAlignment = HorizontalAlignment.Left;
        form.Children.Add(advToggle);
        form.Children.Add(advBody);

        outer.Children.Add(new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = form
        });
        return outer;
    }

    private void PopulateProjectChoices(Guid? initialProjectId)
    {
        projectCombo.Items.Clear();
        var noneChoice = new ProjectChoice(null, null, null, "Aucun projet");
        projectCombo.Items.Add(noneChoice);

        ProjectChoice? selected = null;
        foreach (var proj in projects)
        {
            var item = new ProjectChoice(proj.Id, proj.Name, proj.Path, proj.Name);
            projectCombo.Items.Add(item);

            if (existing is not null)
            {
                var idMatch = existing.ProjectId.HasValue && existing.ProjectId.Value == proj.Id;
                var pathMatch = !string.IsNullOrWhiteSpace(existing.ProjectPath) &&
                                string.Equals(
                                    KanbanTicket.StandardizeStoredPath(existing.ProjectPath),
                                    KanbanTicket.StandardizeStoredPath(proj.Path),
                                    StringComparison.Ordinal);
                var nameMatch = string.IsNullOrWhiteSpace(existing.ProjectPath) &&
                                !string.IsNullOrWhiteSpace(existing.ProjectName) &&
                                string.Equals(existing.ProjectName, proj.Name, StringComparison.OrdinalIgnoreCase);
                if (idMatch || pathMatch || nameMatch)
                    selected = item;
            }
            else if (initialProjectId.HasValue && initialProjectId.Value == proj.Id)
            {
                selected = item;
            }
        }

        // strictly preserve an existing ticket's unlisted / external project!
        if (existing is not null && selected is null &&
            (existing.ProjectId.HasValue || !string.IsNullOrWhiteSpace(existing.ProjectPath) || !string.IsNullOrWhiteSpace(existing.ProjectName)))
        {
            var display = existing.DisplayProjectName ?? existing.ProjectPath ?? existing.ProjectId?.ToString("D") ?? "Projet";
            selected = new ProjectChoice(existing.ProjectId, existing.ProjectName, existing.ProjectPath, $"{display} (externe)");
            projectCombo.Items.Insert(1, selected);
        }

        projectCombo.SelectedItem = selected ?? noneChoice;
    }

    private void SetMarkdownPreviewMode(bool preview)
    {
        isPreviewMode = preview;
        Ui.SetButtonSelected(modePreviewBtn, preview);
        Ui.SetButtonSelected(modeEditBtn, !preview);

        if (preview)
        {
            var raw = requestEditor.Text.Trim();
            var (title, desc) = KanbanTicket.SplitRequest(raw);
            var md = string.IsNullOrEmpty(title)
                ? "_Demande vide._"
                : string.IsNullOrEmpty(desc)
                    ? $"# {title}"
                    : $"# {title}\n\n{desc}";
            requestMarkdownPreview.SetMarkdown(md);
            requestEditor.Visibility = Visibility.Collapsed;
            requestPreviewScroll.Visibility = Visibility.Visible;
        }
        else
        {
            requestPreviewScroll.Visibility = Visibility.Collapsed;
            requestEditor.Visibility = Visibility.Visible;
            if (dialog is { IsLoaded: true })
                requestEditor.Focus();
        }
    }

    private void TrySaveAndClose()
    {
        var (title, _) = KanbanTicket.SplitRequest(requestEditor.Text);
        if (string.IsNullOrWhiteSpace(title))
        {
            validationLabel.Text = "Saisissez au moins un titre sur la première ligne de la demande.";
            validationLabel.Visibility = Visibility.Visible;
            SetMarkdownPreviewMode(false);
            return;
        }

        var chosenStatus = (statusCombo.SelectedItem as StatusChoice)?.Status ?? KanbanStatus.Todo;
        var chosenProj = projectCombo.SelectedItem as ProjectChoice;
        var parsedPrs = prUrlsInput.Text
            .Split([',', '\n', '\r'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Where(static u => u.Length > 0)
            .ToList();

        var replyText = replyInput.Text.Trim();
        var draft = new KanbanTicketDraft
        {
            Request = requestEditor.Text.Trim(),
            Status = chosenStatus,
            ProjectId = chosenProj?.Id,
            ProjectName = chosenProj?.Name,
            ProjectPath = chosenProj?.Path,
            Branch = KanbanTicket.CleanedOptional(branchInput.Text),
            PrUrl = parsedPrs.FirstOrDefault(),
            PrUrls = parsedPrs,
            Progress = KanbanTicket.CleanedOptional(progressInput.Text),
            JobId = KanbanTicket.CleanedOptional(jobIdInput.Text),
            Paused = existing?.Paused ?? false,
            NeedsAttention = needsAttentionCheck.IsChecked == true,
            Error = existing?.Error,
            ReviewFeedback = existing?.ReviewFeedback,
            AddedReply = replyText.Length > 0 ? new KanbanReply(author: "user", text: replyText) : null
        };

        outcome = new KanbanTicketDialogResult(KanbanTicketDialogOutcomeKind.Saved, Draft: draft);
        dialog.DialogResult = true;
    }

    // -------------------------------------------------------------------------
    // Tab 2: Activité (SoftwareFactory SQLite + NDJSON Log Inspector)
    // -------------------------------------------------------------------------

    private FrameworkElement BuildActivityTab()
    {
        if (existing is null || string.IsNullOrWhiteSpace(existing.JobId))
        {
            var msg = Ui.Label("Aucun job SoftwareFactory n’est encore associé à cette carte.", size: 13.5, muted: true);
            msg.HorizontalAlignment = HorizontalAlignment.Center;
            msg.VerticalAlignment = VerticalAlignment.Center;
            return new Grid { Children = { msg } };
        }

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(220), MinWidth = 150 });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(5) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 240 });

        var leftBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 1, 0),
            Child = new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                Content = sourcesStack
            }
        };
        leftBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        leftBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var splitter = new GridSplitter
        {
            Width = 5,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            Background = Brushes.Transparent,
            ResizeBehavior = GridResizeBehavior.PreviousAndNext
        };

        var rightDock = new DockPanel();
        var logToolbar = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(10, 6, 10, 6)
        };
        logToolbar.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        logToolbar.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var barRow = new DockPanel();
        var rightActions = new StackPanel { Orientation = Orientation.Horizontal };
        rightActions.Children.Add(modeReadableBtn);
        rightActions.Children.Add(modeRawBtn);
        rightActions.Children.Add(Ui.FlatButton("Copier", () =>
        {
            var text = readableMode ? (currentParsedLog?.Markdown ?? "") : (currentParsedLog?.RawText ?? "");
            if (text.Length > 0)
            {
                try { Clipboard.SetText(text); } catch { }
            }
        }));
        rightActions.Children.Add(Ui.Button("⟳", () => _ = RefreshActivityAsync(silent: false), "Actualiser l’activité"));
        DockPanel.SetDock(rightActions, Dock.Right);
        barRow.Children.Add(rightActions);

        activityMetaBadge.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        barRow.Children.Add(activityMetaBadge);
        logToolbar.Child = barRow;

        DockPanel.SetDock(logToolbar, Dock.Top);
        rightDock.Children.Add(logToolbar);
        rightDock.Children.Add(activityContentScroll);

        Grid.SetColumn(leftBorder, 0);
        Grid.SetColumn(splitter, 1);
        Grid.SetColumn(rightDock, 2);
        grid.Children.Add(leftBorder);
        grid.Children.Add(splitter);
        grid.Children.Add(rightDock);
        return grid;
    }

    private void SetLogReadableMode(bool readable)
    {
        readableMode = readable;
        Ui.SetButtonSelected(modeReadableBtn, readable);
        Ui.SetButtonSelected(modeRawBtn, !readable);
        RenderCurrentParsedLog();
    }

    private async Task RefreshActivityAsync(bool silent)
    {
        if (existing is null || string.IsNullOrWhiteSpace(existing.JobId))
            return;

        var req = ++activityLoadVersion;
        if (!silent && currentActivitySnapshot is null)
            activityMetaBadge.Text = "Chargement de l’activité…";

        var snap = await activityStore.LoadSnapshotAsync(existing.JobId, existing.EffectivePrUrls);
        if (req != activityLoadVersion || !dialog.IsVisible)
            return;

        var snapshotChanged = !snap.Equals(currentActivitySnapshot);
        currentActivitySnapshot = snap;

        var picked = KanbanAgentActivityStore.PickSelectedSource(snap, selectedSourceId, userSelectedSource);
        var sourceChanged = picked?.Id != selectedSourceId;
        selectedSourceId = picked?.Id;

        if (snapshotChanged || sourceChanged || sourcesStack.Children.Count == 0)
            RenderActivitySources(snap);

        if (picked is not null && (snapshotChanged || sourceChanged || currentParsedLog is null || picked.IsLive))
        {
            var parsed = await activityStore.LoadSourceContentAsync(picked, snap);
            if (req != activityLoadVersion || !dialog.IsVisible)
                return;
            currentParsedLog = parsed;
            RenderCurrentParsedLog();
        }
    }

    private void RenderActivitySources(KanbanTaskActivitySnapshot snap)
    {
        sourcesStack.Children.Clear();
        foreach (var src in snap.Sources)
        {
            var captured = src;
            var isSelected = string.Equals(captured.Id, selectedSourceId, StringComparison.Ordinal);

            var card = new Border
            {
                CornerRadius = new CornerRadius(5),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(8, 6, 8, 6),
                Margin = new Thickness(2, 1, 2, 2),
                Cursor = Cursors.Hand
            };
            card.SetResourceReference(Border.BackgroundProperty, isSelected ? Ui.KeySelected : Ui.KeySidebar);
            card.SetResourceReference(Border.BorderBrushProperty, isSelected ? Ui.KeyAccent : Ui.KeySidebar);

            var stack = new StackPanel();
            var topRow = new StackPanel { Orientation = Orientation.Horizontal };
            if (captured.IsLive)
            {
                topRow.Children.Add(new Ellipse
                {
                    Width = 7,
                    Height = 7,
                    Fill = Ui.Brush(Ui.Theme.Accent),
                    Margin = new Thickness(0, 0, 6, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            topRow.Children.Add(Ui.Label(captured.Title, size: 12.5, bold: isSelected || captured.IsLive));
            stack.Children.Add(topRow);

            if (!string.IsNullOrEmpty(captured.Subtitle))
                stack.Children.Add(Ui.Label(captured.Subtitle, size: 11, muted: true));

            card.Child = stack;
            card.MouseLeftButtonUp += async (_, _) =>
            {
                userSelectedSource = true;
                selectedSourceId = captured.Id;
                RenderActivitySources(snap);
                currentParsedLog = await activityStore.LoadSourceContentAsync(captured, snap);
                RenderCurrentParsedLog();
            };
            sourcesStack.Children.Add(card);
        }
    }

    private void RenderCurrentParsedLog()
    {
        if (currentParsedLog is null)
            return;

        var parts = new List<string>(3);
        if (!string.IsNullOrEmpty(currentParsedLog.StatusBadge))
            parts.Add(currentParsedLog.StatusBadge);
        if (!string.IsNullOrEmpty(currentParsedLog.Model))
            parts.Add(currentParsedLog.Model);
        if (currentActivitySnapshot is { Attempt: > 0 } snap)
            parts.Add($"Tentative {snap.Attempt}");
        activityMetaBadge.Text = string.Join(" · ", parts);

        if (readableMode)
        {
            activityMarkdownView.SetMarkdown(currentParsedLog.Markdown);
            activityContentScroll.Content = activityMarkdownView;
        }
        else
        {
            activityRawBox.Text = currentParsedLog.RawText;
            activityContentScroll.Content = activityRawBox;
        }
    }

    private void LaunchUrl(string url)
    {
        if (openUrl is not null)
        {
            openUrl(url);
            return;
        }
        if (KanbanTicket.ValidWebUri(url) is { } uri)
        {
            try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); }
            catch { }
        }
    }
}
