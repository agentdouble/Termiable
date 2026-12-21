using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Markdown;
using Termiable.Core.SoftwareFactory;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Kanban;

internal sealed class LinuxKanbanView : IDisposable
{
    private readonly WorkspaceState state;
    private readonly KanbanStore localStore;
    private readonly SoftwareFactoryClient sfClient = new();
    private readonly nint parentWindow;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Action onOpenSfSettings;
    private readonly Action onWorkspaceDirty;

    private readonly nint machineDropdown;
    private readonly nint projectFilterDropdown;
    private readonly nint pauseBtn;
    private readonly nint columnsBtn;
    private readonly nint syncStatusBtn;
    private readonly nint boardColumnsRow;

    private KanbanBoardDocument board = new();
    private string? remoteFingerprint;
    private IReadOnlyList<RemoteDiscoveredProject> remoteProjects = [];
    private List<KanbanMachineTarget> machineTargets = [];
    private List<KanbanProjectOption> projectOptions = [];
    private Guid? selectedProjectFilterId;

    private uint remotePollTimerId;
    private int remoteSyncBusy;
    private bool suppressMachineDropdown;
    private bool suppressProjectDropdown;
    private bool isVisible;
    private bool disposed;

    public KanbanStore LocalStore => localStore;
    public KanbanBoardDocument CurrentBoard => board;
    public nint RootWidget { get; }

    public LinuxKanbanView(
        WorkspaceState state,
        KanbanStore localStore,
        nint parentWindow,
        Func<ThemePalette> paletteProvider,
        Action onOpenSfSettings,
        Action onWorkspaceDirty)
    {
        this.state = state;
        this.localStore = localStore;
        this.parentWindow = parentWindow;
        this.paletteProvider = paletteProvider;
        this.onOpenSfSettings = onOpenSfSettings;
        this.onWorkspaceDirty = onWorkspaceDirty;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // Top Toolbar: Machine selector, Project filter, Pause menu, Colonnes menu, Sync status, SF Settings, + New
        var topBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Label("KANBAN", cssClass: "tl-section-title"));

        machineDropdown = GtkUi.DropDown(["Ce PC Linux"], 0, OnMachineDropdownChanged);
        projectFilterDropdown = GtkUi.DropDown(["Tous les projets"], 0, OnProjectFilterChanged);
        pauseBtn = GtkUi.Button("⏸ Pause", ShowPauseMenu, "Pause / Resume SoftwareFactory execution", "tl-btn-flat");
        columnsBtn = GtkUi.Button("Colonnes ▾", ShowColumnsMenu, "Collapse or expand Kanban columns", "tl-btn-flat");
        syncStatusBtn = GtkUi.Button("↻ Local", () => _ = ReloadBoardAsync(forceRemote: true), "Refresh Kanban board", "tl-btn-flat tl-small");

        LinuxNative.tl_gtk_box_append(topBar, machineDropdown);
        LinuxNative.tl_gtk_box_append(topBar, projectFilterDropdown);
        LinuxNative.tl_gtk_box_append(topBar, pauseBtn);
        LinuxNative.tl_gtk_box_append(topBar, columnsBtn);
        LinuxNative.tl_gtk_box_append(topBar, syncStatusBtn);

        var spacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(spacer, 1, 0);
        LinuxNative.tl_gtk_box_append(topBar, spacer);

        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Button("⚙ SoftwareFactory", onOpenSfSettings, "Configure AI roles & Ideator", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Button("+ Nouvelle tâche", () => _ = OpenTicketDialogAsync(null, KanbanStatus.Todo), "Shortcut: N", "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(RootWidget, topBar);

        // 7-Column Board Area (with double-click background to create ticket!)
        boardColumnsRow = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_margins(boardColumnsRow, 10, 10, 10, 10);
        LinuxNative.tl_gtk_widget_set_expand(boardColumnsRow, 1, 1);
        GtkUi.AttachRightClick(
            boardColumnsRow,
            onRightClick: (_, _) => { },
            onLeftDoubleClick: () => _ = OpenTicketDialogAsync(null, KanbanStatus.Todo));

        var boardScroll = GtkUi.Scrolled(boardColumnsRow, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: true);
        LinuxNative.tl_gtk_box_append(RootWidget, boardScroll);

        localStore.BoardChanged += (_, snap) =>
        {
            if (!disposed && ActiveMachineTarget().IsLocal)
            {
                GtkUi.Dispatch(() =>
                {
                    board = snap.Document;
                    RenderBoard();
                });
            }
        };
        localStore.StartWatching();

        RebuildMachineDropdown();
        _ = ReloadBoardAsync(forceRemote: true);

        remotePollTimerId = GtkUi.StartTimer(5000, () =>
        {
            if (disposed) return false;
            if (isVisible && ActiveMachineTarget().IsRemote)
                _ = ReloadBoardAsync(forceRemote: false);
            return true;
        });
    }

    public KanbanMachineTarget ActiveMachineTarget() =>
        KanbanMachineTarget.FromPreferences(state.Preferences, state.Connections);

    public void SetVisible(bool visible)
    {
        isVisible = visible;
        if (visible)
        {
            RebuildMachineDropdown();
            _ = ReloadBoardAsync(forceRemote: true);
        }
    }

    public void SelectMachine(Guid? connectionId)
    {
        if (state.Preferences.KanbanConnectionId == connectionId) return;
        state.Preferences.KanbanConnectionId = connectionId;
        remoteFingerprint = null;
        remoteProjects = [];
        selectedProjectFilterId = null;
        onWorkspaceDirty();
        RebuildMachineDropdown();
        _ = ReloadBoardAsync(forceRemote: true);
    }

    public void RefreshTheme() => RenderBoard();

    public bool HandleKey(uint keyval, bool ctrl, bool shift, bool alt)
    {
        if (!ctrl && !shift && !alt && keyval is 'n' or 'N')
        {
            _ = OpenTicketDialogAsync(null, KanbanStatus.Todo);
            return true;
        }
        return false;
    }

    public void RebuildMachineDropdown()
    {
        machineTargets = [KanbanMachineTarget.Local];
        foreach (var conn in state.Connections)
            machineTargets.Add(KanbanMachineTarget.ForSsh(conn));

        var activeConnId = state.Preferences.KanbanConnectionId;
        var selectedIdx = 0;
        if (activeConnId.HasValue)
        {
            var idx = machineTargets.FindIndex(t => t.ConnectionId == activeConnId.Value);
            if (idx >= 0) selectedIdx = idx;
            else state.Preferences.KanbanConnectionId = null;
        }

        suppressMachineDropdown = true;
        try
        {
            GtkUi.SetDropDownItems(machineDropdown, machineTargets.Select(t => t.DisplayName).ToArray(), selectedIdx);
        }
        finally
        {
            suppressMachineDropdown = false;
        }

        RebuildProjectOptions();
    }

    private void OnMachineDropdownChanged(int idx)
    {
        if (suppressMachineDropdown || idx < 0 || idx >= machineTargets.Count) return;
        SelectMachine(machineTargets[idx].ConnectionId);
    }

    private void RebuildProjectOptions()
    {
        var target = ActiveMachineTarget();
        var options = new List<KanbanProjectOption>();
        var seenPaths = new HashSet<string>(StringComparer.Ordinal);

        foreach (var p in state.Projects.Where(p => !p.IsArchived && p.Location.ConnectionId == target.ConnectionId))
        {
            var norm = KanbanTicket.StandardizeStoredPath(p.Location.Directory);
            if (seenPaths.Add(norm))
                options.Add(new KanbanProjectOption(p.Id, p.Name, p.Location.Directory));
        }

        if (target.IsRemote)
        {
            foreach (var rp in remoteProjects)
            {
                var norm = KanbanTicket.StandardizeStoredPath(rp.Path);
                if (!seenPaths.Add(norm)) continue;
                var id = Guid.TryParse(rp.Id, out var parsed)
                    ? parsed
                    : RemoteKanbanBridge.StableProjectUuid(target, rp.Path);
                options.Add(new KanbanProjectOption(id, string.IsNullOrWhiteSpace(rp.Name) ? KanbanTicket.LastPathComponent(rp.Path) : rp.Name, rp.Path));
            }
        }

        projectOptions = options;
        var labels = new List<string> { "Tous les projets" };
        labels.AddRange(projectOptions.Select(p => p.Name));

        var selIdx = 0;
        if (selectedProjectFilterId.HasValue)
        {
            var found = projectOptions.FindIndex(p => p.Id == selectedProjectFilterId.Value);
            if (found >= 0) selIdx = found + 1;
            else selectedProjectFilterId = null;
        }

        suppressProjectDropdown = true;
        try
        {
            GtkUi.SetDropDownItems(projectFilterDropdown, labels, selIdx);
        }
        finally
        {
            suppressProjectDropdown = false;
        }
    }

    private void OnProjectFilterChanged(int idx)
    {
        if (suppressProjectDropdown) return;
        selectedProjectFilterId = idx > 0 && idx - 1 < projectOptions.Count ? projectOptions[idx - 1].Id : null;
        RenderBoard();
    }

    public async Task ReloadBoardAsync(bool forceRemote = false)
    {
        if (disposed) return;
        var target = ActiveMachineTarget();

        if (target.IsLocal)
        {
            var snap = localStore.Load();
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                board = snap.Document;
                LinuxNative.tl_gtk_button_set_label(syncStatusBtn, "↻ Local");
                LinuxNative.tl_gtk_widget_set_tooltip(syncStatusBtn, localStore.FilePath);
                RebuildProjectOptions();
                RenderBoard();
            });
            return;
        }

        if (Interlocked.Exchange(ref remoteSyncBusy, 1) != 0)
            return;

        GtkUi.Dispatch(() => LinuxNative.tl_gtk_button_set_label(syncStatusBtn, "⟳ Sync…"));
        try
        {
            var res = await RemoteKanbanBridge.Shared.LoadAsync(
                target,
                previousFingerprint: forceRemote ? null : remoteFingerprint);

            GtkUi.Dispatch(() =>
            {
                if (disposed || ActiveMachineTarget().ConnectionId != target.ConnectionId) return;
                remoteFingerprint = res.Fingerprint;
                remoteProjects = res.DiscoveredProjects;
                if (!res.Unchanged && res.Board is not null)
                    board = res.Board;

                LinuxNative.tl_gtk_button_set_label(syncStatusBtn, $"✓ {target.DisplayName}");
                LinuxNative.tl_gtk_widget_set_tooltip(syncStatusBtn, $"{target.DisplayName}: {res.KanbanFile}");
                RebuildProjectOptions();
                RenderBoard();
            });
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                LinuxNative.tl_gtk_button_set_label(syncStatusBtn, "⚠ Offline");
                LinuxNative.tl_gtk_widget_set_tooltip(syncStatusBtn, ex.Message);
            });
        }
        finally
        {
            Interlocked.Exchange(ref remoteSyncBusy, 0);
        }
    }

    // -------------------------------------------------------------------------
    // 7-Column Rendering + Project-Colored Cards
    // -------------------------------------------------------------------------

    private void RenderBoard()
    {
        if (disposed) return;
        LinuxNative.tl_gtk_box_clear(boardColumnsRow);

        UpdatePauseButtonUi();
        var paletteResolver = new KanbanProjectPaletteResolver(projectOptions, board.Tickets, board.ProjectColors);
        var collapsedSet = state.Preferences.CollapsedKanbanColumns.ToHashSet(StringComparer.OrdinalIgnoreCase);

        var filteredTickets = FilterTickets(board.Tickets);

        foreach (var status in KanbanStatusExtensions.AllColumns)
        {
            var wire = status.ToWireValue();
            var isCollapsed = collapsedSet.Contains(wire);
            var colTickets = filteredTickets.Where(t => t.Status == status).ToArray();

            if (isCollapsed)
            {
                // Compact 42px vertical collapsed strip
                var strip = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-column");
                LinuxNative.tl_gtk_widget_set_size_request(strip, 42, -1);
                LinuxNative.tl_gtk_widget_set_expand(strip, 0, 1);
                LinuxNative.tl_gtk_widget_set_margins(strip, 0, 0, 0, 0);

                var capturedStatus = status;
                var expandBtn = GtkUi.Button("▸", () => ToggleColumnCollapsed(capturedStatus),
                    tooltip: $"Déplier {status.Title()} ({colTickets.Length})",
                    cssClass: "tl-btn-flat");
                LinuxNative.tl_gtk_box_append(strip, expandBtn);
                LinuxNative.tl_gtk_box_append(strip, GtkUi.Label(colTickets.Length.ToString(), cssClass: "tl-pill tl-mono", xalign: 0.5f));

                // Vertical stacked short label characters
                var verticalTitle = string.Join("\n", status.ShortTitle().ToUpperInvariant().ToCharArray());
                LinuxNative.tl_gtk_box_append(strip, GtkUi.Label(verticalTitle, cssClass: "tl-section-title", xalign: 0.5f));

                LinuxNative.tl_gtk_box_append(boardColumnsRow, strip);
                continue;
            }

            var colBox = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-column");
            LinuxNative.tl_gtk_widget_set_size_request(colBox, 265, -1);
            LinuxNative.tl_gtk_widget_set_expand(colBox, 1, 1);

            // Column Header
            var colHeader = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
            LinuxNative.tl_gtk_box_append(colHeader, GtkUi.Label(status.Title(), cssClass: "tl-bold"));
            LinuxNative.tl_gtk_box_append(colHeader, GtkUi.Label(colTickets.Length.ToString(), cssClass: "tl-pill tl-mono"));

            var hdrSpacer = GtkUi.Box(false);
            LinuxNative.tl_gtk_widget_set_expand(hdrSpacer, 1, 0);
            LinuxNative.tl_gtk_box_append(colHeader, hdrSpacer);

            var capturedColStatus = status;
            if (status == KanbanStatus.Ideas && colTickets.Length > 0)
            {
                LinuxNative.tl_gtk_box_append(colHeader, GtkUi.Button("Clear All", () => _ = ClearAllIdeasInteractiveAsync(colTickets),
                    "Supprimer toutes les idées affichées", "tl-btn-flat tl-small tl-attention"));
            }
            if (status == KanbanStatus.Todo)
            {
                LinuxNative.tl_gtk_box_append(colHeader, GtkUi.Button("+", () => _ = OpenTicketDialogAsync(null, KanbanStatus.Todo),
                    "Nouvelle tâche Todo", "tl-btn-flat tl-bold"));
            }
            LinuxNative.tl_gtk_box_append(colHeader, GtkUi.Button("−", () => ToggleColumnCollapsed(capturedColStatus),
                $"Replier {status.Title()}", "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(colBox, colHeader);

            // Scrollable Cards List
            var cardsList = GtkUi.Box(vertical: true, spacing: 8);
            LinuxNative.tl_gtk_widget_set_margins(cardsList, 6, 8, 6, 6);
            GtkUi.AttachRightClick(
                cardsList,
                onRightClick: (_, _) => { },
                onLeftDoubleClick: () => _ = OpenTicketDialogAsync(null, capturedColStatus));

            foreach (var ticket in colTickets)
                LinuxNative.tl_gtk_box_append(cardsList, BuildTicketCardWidget(ticket, paletteResolver));

            LinuxNative.tl_gtk_box_append(colBox, GtkUi.Scrolled(cardsList, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true));
            LinuxNative.tl_gtk_box_append(boardColumnsRow, colBox);
        }
    }

    private nint BuildTicketCardWidget(KanbanTicket ticket, KanbanProjectPaletteResolver paletteResolver)
    {
        var projColor = paletteResolver.ColorFor(ticket);
        var projPaused = board.Pause.IsEffectivelyPaused(ticket.ProjectName, ticket.ProjectPath);
        var isPaused = ticket.Paused || projPaused;

        string cardCss;
        if (ticket.HasAttentionState)
        {
            cardCss = "tl-card-attention";
        }
        else if (projColor is { } pc)
        {
            var slug = pc.WireName();
            cardCss = isPaused ? $"tl-kcard-{slug}-paused" : $"tl-kcard-{slug}";
        }
        else
        {
            cardCss = "tl-card";
        }

        var card = GtkUi.Box(vertical: true, spacing: 6, cssClass: cardCss);

        // Card Top Row: Project badge + Status/Pause/Attention badge + Action menu
        var topRow = GtkUi.Box(vertical: false, spacing: 6);
        if (!string.IsNullOrWhiteSpace(ticket.DisplayProjectName))
        {
            var lblCss = projColor is { } pc ? $"tl-kcard-label-{pc.WireName()}" : "tl-section-title";
            LinuxNative.tl_gtk_box_append(topRow, GtkUi.Label(ticket.DisplayProjectName, cssClass: lblCss, ellipsize: true));
        }

        var topSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(topSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(topRow, topSpacer);

        if (ticket.Paused)
            LinuxNative.tl_gtk_box_append(topRow, GtkUi.Label("⏸ Pause", cssClass: "tl-pill"));
        else if (ticket.HasAttentionState)
            LinuxNative.tl_gtk_box_append(topRow, GtkUi.Label("⚠ Attention", cssClass: "tl-pill tl-attention"));

        nint menuBtn = 0;
        menuBtn = GtkUi.Button("⋯", () => ShowCardContextMenu(menuBtn, ticket), "Actions", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(topRow, menuBtn);
        LinuxNative.tl_gtk_box_append(card, topRow);

        // Clickable Title
        var titleBtn = GtkUi.Button(ticket.Title, () => _ = OpenTicketDialogAsync(ticket, ticket.Status), cssClass: "tl-btn-flat tl-bold");
        LinuxNative.tl_gtk_box_append(card, titleBtn);

        // Stripped Markdown Preview
        if (!string.IsNullOrWhiteSpace(ticket.Description))
        {
            var preview = MarkdownParser.StripMarkdownPreview(ticket.Description, 140);
            if (!string.IsNullOrEmpty(preview))
                LinuxNative.tl_gtk_box_append(card, GtkUi.Label(preview, cssClass: "tl-muted tl-small", wrap: true, xalign: 0f));
        }

        // Progress / Error line
        if (!string.IsNullOrWhiteSpace(ticket.Error))
        {
            var shortErr = ticket.Error.Length > 100 ? ticket.Error[..97] + "…" : ticket.Error;
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label(shortErr, cssClass: "tl-attention tl-small", wrap: true, xalign: 0f));
        }
        else if (!string.IsNullOrWhiteSpace(ticket.Progress))
        {
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label(ticket.Progress, cssClass: "tl-accent tl-small", ellipsize: true, xalign: 0f));
        }

        // PR/MR chips row (opens externally via xdg-open)
        var prs = ticket.EffectivePrUrls;
        if (prs.Count > 0)
        {
            var prRow = GtkUi.Box(vertical: false, spacing: 4);
            foreach (var pr in prs.Take(3))
            {
                var targetUrl = pr;
                LinuxNative.tl_gtk_box_append(prRow, GtkUi.Button(
                    $"↗ {KanbanTicket.ShortPrLabel(pr)}",
                    () => GtkUi.OpenExternally(targetUrl),
                    tooltip: pr,
                    cssClass: "tl-pill"));
            }
            LinuxNative.tl_gtk_box_append(card, prRow);
        }

        // Bottom Quick-Action Row (Reprendre, Répondre, Pause toggle, Move left/right)
        var actionsRow = GtkUi.Box(vertical: false, spacing: 4);
        if (ticket.CanResumeBlocked)
        {
            LinuxNative.tl_gtk_box_append(actionsRow, GtkUi.Button("▶ Reprendre",
                () => _ = ResumeBlockedTicketAsync(ticket.Id),
                cssClass: "tl-btn-primary tl-small"));
        }
        if (ticket.CanSendFeedback || ticket.Replies.Count > 0)
        {
            var replyLabel = ticket.Replies.Count > 0 ? $"💬 {ticket.Replies.Count}" : "💬 Répondre";
            LinuxNative.tl_gtk_box_append(actionsRow, GtkUi.Button(replyLabel,
                () => _ = OpenTicketDialogAsync(ticket, ticket.Status),
                cssClass: "tl-btn-flat tl-small"));
        }

        var actSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(actSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(actionsRow, actSpacer);

        if (ticket.SupportsCardPause)
        {
            var pGlyph = ticket.Paused ? "▶" : "⏸";
            LinuxNative.tl_gtk_box_append(actionsRow, GtkUi.Button(pGlyph,
                () => _ = SetTicketPauseAsync(ticket.Id, !ticket.Paused),
                tooltip: ticket.Paused ? "Reprendre cette carte" : "Mettre cette carte en pause",
                cssClass: "tl-btn-flat tl-small"));
        }

        if (ticket.Status > KanbanStatus.Rejected)
        {
            var prev = ticket.Status - 1;
            LinuxNative.tl_gtk_box_append(actionsRow, GtkUi.Button("←",
                () => _ = MoveTicketAsync(ticket.Id, prev),
                tooltip: $"Déplacer vers {prev.Title()}",
                cssClass: "tl-btn-flat tl-small"));
        }
        if (ticket.Status < KanbanStatus.Done)
        {
            var next = ticket.Status + 1;
            LinuxNative.tl_gtk_box_append(actionsRow, GtkUi.Button("→",
                () => _ = MoveTicketAsync(ticket.Id, next),
                tooltip: $"Déplacer vers {next.Title()}",
                cssClass: "tl-btn-flat tl-small"));
        }

        LinuxNative.tl_gtk_box_append(card, actionsRow);
        GtkUi.AttachRightClick(
            card,
            onRightClick: (x, y) => ShowCardContextMenu(card, ticket, x, y),
            onLeftDoubleClick: () => _ = OpenTicketDialogAsync(ticket, ticket.Status));

        return card;
    }

    private IReadOnlyList<KanbanTicket> FilterTickets(IReadOnlyList<KanbanTicket> all)
    {
        if (!selectedProjectFilterId.HasValue)
            return all;

        var chosen = projectOptions.FirstOrDefault(p => p.Id == selectedProjectFilterId.Value);
        if (chosen is null)
            return all;

        var normChosenPath = KanbanTicket.StandardizeStoredPath(chosen.Path);
        return all.Where(t =>
            t.ProjectId == chosen.Id ||
            (!string.IsNullOrWhiteSpace(t.ProjectPath) &&
             string.Equals(KanbanTicket.StandardizeStoredPath(t.ProjectPath), normChosenPath, StringComparison.Ordinal)) ||
            (!string.IsNullOrWhiteSpace(t.ProjectName) &&
             string.Equals(t.ProjectName, chosen.Name, StringComparison.OrdinalIgnoreCase))).ToArray();
    }

    // -------------------------------------------------------------------------
    // Menus & Mutations (Local flock KanbanStore + Remote SSH RemoteKanbanBridge)
    // -------------------------------------------------------------------------

    private void UpdatePauseButtonUi()
    {
        if (board.Pause.All)
        {
            LinuxNative.tl_gtk_button_set_label(pauseBtn, "▶ Tout en pause");
            LinuxNative.tl_gtk_widget_add_css_class(pauseBtn, "tl-attention");
        }
        else if (board.Pause.Projects.Count > 0)
        {
            LinuxNative.tl_gtk_button_set_label(pauseBtn, $"⏸ Pause ({board.Pause.Projects.Count})");
            LinuxNative.tl_gtk_widget_remove_css_class(pauseBtn, "tl-attention");
        }
        else
        {
            LinuxNative.tl_gtk_button_set_label(pauseBtn, "⏸ Pause");
            LinuxNative.tl_gtk_widget_remove_css_class(pauseBtn, "tl-attention");
        }
    }

    private void ShowPauseMenu()
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            (board.Pause.All ? "✓ Tout mettre en pause (Global)" : "Tout mettre en pause (Global)",
                () => _ = SetGlobalPauseAsync(!board.Pause.All), true)
        };

        if (projectOptions.Count > 0)
        {
            items.Add(("---", null, false));
            foreach (var proj in projectOptions)
            {
                var captured = proj;
                var isPaused = board.Pause.IsProjectPaused(proj.Name, proj.Path);
                var prefix = isPaused ? "✓ " : "   ";
                items.Add(($"{prefix}{proj.Name}", () => _ = SetProjectPauseAsync(captured.Name, captured.Path, !isPaused), true));
            }
        }

        if (!board.Pause.IsEmpty)
        {
            items.Add(("---", null, false));
            items.Add(("▶ Tout reprendre", () => _ = SetGlobalPauseAsync(false, clearProjects: true), true));
        }

        GtkUi.ShowMenu(pauseBtn, items);
    }

    private void ShowColumnsMenu()
    {
        var collapsed = state.Preferences.CollapsedKanbanColumns.ToHashSet(StringComparer.OrdinalIgnoreCase);
        var items = new List<(string Label, Action? Handler, bool Enabled)>();

        foreach (var col in KanbanStatusExtensions.AllColumns)
        {
            var captured = col;
            var isVisibleCol = !collapsed.Contains(col.ToWireValue());
            var mark = isVisibleCol ? "✓ " : "   ";
            items.Add(($"{mark}{col.Title()}", () => ToggleColumnCollapsed(captured), true));
        }

        GtkUi.ShowMenu(columnsBtn, items);
    }

    private void ToggleColumnCollapsed(KanbanStatus status)
    {
        var wire = status.ToWireValue();
        if (!state.Preferences.CollapsedKanbanColumns.RemoveAll(c => string.Equals(c, wire, StringComparison.OrdinalIgnoreCase)).Equals(0))
        {
            // Removed from collapsed -> now expanded
        }
        else
        {
            state.Preferences.CollapsedKanbanColumns.Add(wire);
        }
        onWorkspaceDirty();
        RenderBoard();
    }

    private void ShowCardContextMenu(nint anchor, KanbanTicket ticket, double x = -1, double y = -1)
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Ouvrir / Modifier…", () => _ = OpenTicketDialogAsync(ticket, ticket.Status), true)
        };

        if (ticket.CanResumeBlocked)
            items.Add(("▶ Reprendre l’agent", () => _ = ResumeBlockedTicketAsync(ticket.Id), true));

        if (ticket.SupportsCardPause)
        {
            items.Add((ticket.Paused ? "▶ Retirer la pause" : "⏸ Mettre en pause",
                () => _ = SetTicketPauseAsync(ticket.Id, !ticket.Paused), true));
        }

        items.Add(("---", null, false));
        foreach (var st in KanbanStatusExtensions.AllColumns)
        {
            var dst = st;
            var mark = ticket.Status == dst ? "● " : "   ";
            items.Add(($"{mark}Déplacer vers {dst.Title()}", () => _ = MoveTicketAsync(ticket.Id, dst), ticket.Status != dst));
        }

        items.Add(("---", null, false));
        items.Add(("Supprimer…", () => _ = DeleteTicketInteractiveAsync(ticket), true));
        GtkUi.ShowMenu(anchor, items, x, y);
    }

    public async Task OpenTicketDialogAsync(KanbanTicket? existing, KanbanStatus defaultStatus)
    {
        var target = ActiveMachineTarget();
        var outcome = await LinuxKanbanTicketDialog.ShowAsync(
            parentWindow,
            existing,
            defaultStatus,
            projectOptions,
            selectedProjectFilterId ?? projectOptions.FirstOrDefault()?.Id,
            target,
            paletteProvider,
            onQuickResumeTicket: ResumeBlockedTicketAsync,
            onQuickTogglePause: SetTicketPauseAsync,
            sfClient: sfClient);

        if (outcome.Kind == KanbanDialogResultKind.Cancelled)
            return;

        try
        {
            if (outcome.Kind == KanbanDialogResultKind.Deleted && existing is not null)
            {
                await DeleteTicketByIdAsync(existing.Id);
                return;
            }

            if (outcome.Kind == KanbanDialogResultKind.Saved && outcome.Draft is { } draft)
            {
                if (existing is null)
                    await CreateTicketFromDraftAsync(draft);
                else
                    await UpdateTicketFromDraftAsync(existing, draft);
            }
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Kanban Error", ex.Message);
        }
    }

    private async Task CreateTicketFromDraftAsync(KanbanTicketDraft draft)
    {
        var target = ActiveMachineTarget();
        if (target.IsLocal)
        {
            localStore.CreateTicket(draft);
            board = localStore.Load().Document;
        }
        else
        {
            var res = await RemoteKanbanBridge.Shared.CreateAsync(target, draft);
            remoteFingerprint = res.Fingerprint;
            board = res.Board;
        }
        GtkUi.Dispatch(RenderBoard);
    }

    private async Task UpdateTicketFromDraftAsync(KanbanTicket existing, KanbanTicketDraft draft)
    {
        var target = ActiveMachineTarget();
        if (target.IsLocal)
        {
            localStore.UpdateTicket(existing.Id, draft);
            board = localStore.Load().Document;
        }
        else
        {
            var res = await RemoteKanbanBridge.Shared.UpdateAsync(target, existing.Id, draft, existing);
            remoteFingerprint = res.Fingerprint;
            board = res.Board;
        }
        GtkUi.Dispatch(RenderBoard);
    }

    private async Task MoveTicketAsync(Guid ticketId, KanbanStatus newStatus)
    {
        var target = ActiveMachineTarget();
        try
        {
            if (target.IsLocal)
            {
                localStore.MoveTicket(ticketId, newStatus);
                board = localStore.Load().Document;
            }
            else
            {
                var res = await RemoteKanbanBridge.Shared.MoveAsync(target, ticketId, newStatus);
                remoteFingerprint = res.Fingerprint;
                board = res.Board;
            }
            GtkUi.Dispatch(RenderBoard);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Move Failed", ex.Message);
        }
    }

    private async Task SetTicketPauseAsync(Guid ticketId, bool paused)
    {
        var target = ActiveMachineTarget();
        try
        {
            if (target.IsLocal)
            {
                localStore.SetTicketPause(ticketId, paused);
                board = localStore.Load().Document;
            }
            else
            {
                var res = await RemoteKanbanBridge.Shared.SetTicketPauseAsync(target, ticketId, paused);
                remoteFingerprint = res.Fingerprint;
                board = res.Board;
            }
            GtkUi.Dispatch(RenderBoard);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Pause Failed", ex.Message);
        }
    }

    private async Task ResumeBlockedTicketAsync(Guid ticketId)
    {
        var target = ActiveMachineTarget();
        try
        {
            if (target.IsLocal)
            {
                localStore.ResumeBlockedTicket(ticketId);
                board = localStore.Load().Document;
            }
            else
            {
                var res = await RemoteKanbanBridge.Shared.ResumeTicketAsync(target, ticketId);
                remoteFingerprint = res.Fingerprint;
                board = res.Board;
            }
            GtkUi.Dispatch(RenderBoard);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Resume Failed", ex.Message);
        }
    }

    private async Task SetGlobalPauseAsync(bool paused, bool clearProjects = false)
    {
        var target = ActiveMachineTarget();
        try
        {
            if (target.IsLocal)
            {
                localStore.SetAllPause(paused, clearProjects);
                board = localStore.Load().Document;
            }
            else
            {
                var res = await RemoteKanbanBridge.Shared.SetAllPauseAsync(target, paused, clearProjects);
                remoteFingerprint = res.Fingerprint;
                board = res.Board;
            }
            GtkUi.Dispatch(RenderBoard);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Global Pause Failed", ex.Message);
        }
    }

    private async Task SetProjectPauseAsync(string name, string? path, bool paused)
    {
        var target = ActiveMachineTarget();
        try
        {
            if (target.IsLocal)
            {
                localStore.SetProjectPause(name, path, paused);
                board = localStore.Load().Document;
            }
            else
            {
                var res = await RemoteKanbanBridge.Shared.SetProjectPauseAsync(target, name, path, paused);
                remoteFingerprint = res.Fingerprint;
                board = res.Board;
            }
            GtkUi.Dispatch(RenderBoard);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Project Pause Failed", ex.Message);
        }
    }

    private async Task DeleteTicketInteractiveAsync(KanbanTicket ticket)
    {
        var ok = await GtkDialogs.ConfirmAsync(
            parentWindow,
            "Supprimer la tâche",
            $"Supprimer « {ticket.Title} » ?",
            confirmLabel: "Supprimer",
            destructive: true);
        if (!ok) return;
        await DeleteTicketByIdAsync(ticket.Id);
    }

    private async Task DeleteTicketByIdAsync(Guid id)
    {
        var target = ActiveMachineTarget();
        if (target.IsLocal)
        {
            localStore.DeleteTicket(id);
            board = localStore.Load().Document;
        }
        else
        {
            var res = await RemoteKanbanBridge.Shared.DeleteAsync(target, id);
            remoteFingerprint = res.Fingerprint;
            board = res.Board;
        }
        GtkUi.Dispatch(RenderBoard);
    }

    private async Task ClearAllIdeasInteractiveAsync(IReadOnlyList<KanbanTicket> visibleIdeas)
    {
        var ok = await GtkDialogs.ConfirmAsync(
            parentWindow,
            "Vider les idées",
            $"Supprimer définitivement les {visibleIdeas.Count} idée(s) affichée(s) ?",
            confirmLabel: "Tout supprimer",
            destructive: true);
        if (!ok) return;

        var ids = visibleIdeas.Select(t => t.Id).ToArray();
        var target = ActiveMachineTarget();
        if (target.IsLocal)
        {
            localStore.DeleteTickets(ids);
            board = localStore.Load().Document;
        }
        else
        {
            var res = await RemoteKanbanBridge.Shared.DeleteManyAsync(target, ids);
            remoteFingerprint = res.Fingerprint;
            board = res.Board;
        }
        GtkUi.Dispatch(RenderBoard);
    }

    public async Task SetProjectColorAsync(ProjectState project, KanbanProjectColor? color)
    {
        var key = KanbanProjectPaletteResolver.ProjectKeyForPath(project.Location.Directory);
        string[] removeKeys = [$"name:{project.Name.ToLowerInvariant()}", $"id:{project.Id.ToString("D").ToUpperInvariant()}"];

        if (project.Location.ConnectionId is { } connId &&
            state.Connections.FirstOrDefault(c => c.Id == connId) is { } conn)
        {
            var remoteTarget = KanbanMachineTarget.ForSsh(conn);
            var res = await RemoteKanbanBridge.Shared.SetProjectColorAsync(remoteTarget, key, color, removeKeys);
            if (ActiveMachineTarget().ConnectionId == connId)
            {
                remoteFingerprint = res.Fingerprint;
                board = res.Board;
                GtkUi.Dispatch(RenderBoard);
            }
        }
        else
        {
            localStore.SetProjectColor(key, color, removeKeys);
            if (ActiveMachineTarget().IsLocal)
            {
                board = localStore.Load().Document;
                GtkUi.Dispatch(RenderBoard);
            }
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        GtkUi.StopTimer(ref remotePollTimerId);
        localStore.StopWatching();
    }
}
