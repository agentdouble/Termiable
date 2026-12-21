using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Termiable.Core.Execution;
using Termiable.Core.Kanban;
using Termiable.Core.Markdown;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Kanban;

internal sealed class KanbanPanel : IDisposable
{
    private const string DragTicketFormat = "Termiable.KanbanTicket";

    private readonly Window owner;
    private readonly WorkspaceState workspace;
    private readonly KanbanStore localStore;
    private readonly RemoteKanbanBridge remoteBridge = RemoteKanbanBridge.Shared;
    private readonly Action queueSave;
    private readonly Action openSfSettings;
    private readonly Action<string> openUrl;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;

    private readonly ComboBox machineCombo = new() { MinWidth = 135, Margin = new Thickness(0, 0, 6, 0) };
    private readonly Button projectFilterBtn;
    private readonly Button pauseMenuBtn;
    private readonly Button columnsMenuBtn;
    private readonly Button syncStatusBtn;
    private readonly Grid columnsGrid = new() { Margin = new Thickness(8, 8, 8, 8) };
    private readonly TextBlock errorBanner = new() { Margin = new Thickness(12, 4, 12, 4), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly DispatcherTimer remotePollTimer;

    private KanbanBoardDocument board = new();
    private string? remoteFingerprint;
    private IReadOnlyList<RemoteDiscoveredProject> remoteProjects = [];
    private KanbanMachineTarget activeTarget = KanbanMachineTarget.Local;
    private Guid? filteredProjectId;
    private string? filteredProjectKey;
    private Guid? selectedTicketId;
    private Point cardDragOrigin;
    private bool suppressMachineCombo;
    private int loadGeneration;
    private bool isSyncing;
    private bool disposed;

    internal DockPanel View { get; } = new() { Focusable = true };
    internal event Action? LocalBoardUpdated;

    private sealed record MachineChoice(KanbanMachineTarget Target, string Label)
    {
        public override string ToString() => Label;
    }

    internal KanbanPanel(
        Window owner,
        WorkspaceState workspace,
        KanbanStore localStore,
        Func<IReadOnlyList<string>> getWslDistributions,
        Action queueSave,
        Action openSfSettings,
        Action<string> openUrl)
    {
        this.owner = owner;
        this.workspace = workspace;
        this.localStore = localStore;
        this.getWslDistributions = getWslDistributions;
        this.queueSave = queueSave;
        this.openSfSettings = openSfSettings;
        this.openUrl = openUrl;

        activeTarget = KanbanMachineTarget.FromPreferences(workspace.Preferences, workspace.Connections);

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        errorBanner.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        projectFilterBtn = Ui.Button("Tous les projets ▾", ShowProjectFilterMenu, "Filtrer par projet");
        pauseMenuBtn = Ui.Button("Pause ▾", ShowPauseMenu, "Pause globale ou par projet");
        columnsMenuBtn = Ui.Button("Colonnes ▾", ShowColumnsMenu, "Afficher ou replier les colonnes");
        syncStatusBtn = Ui.FlatButton("⟳ Synchronisé", () => _ = ReloadBoardAsync(force: true), "Actualiser le Kanban");

        BuildLayout();

        localStore.BoardChanged += OnLocalStoreBoardChanged;

        remotePollTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromSeconds(4.0)
        };
        remotePollTimer.Tick += (_, _) =>
        {
            if (activeTarget.IsRemote && View.IsVisible && owner.WindowState != WindowState.Minimized)
                _ = ReloadBoardAsync(force: false);
        };

        View.Loaded += (_, _) =>
        {
            PopulateMachineSelector();
            if (activeTarget.IsRemote)
                remotePollTimer.Start();
            _ = ReloadBoardAsync(force: true);
        };
        View.Unloaded += (_, _) => remotePollTimer.Stop();
        View.PreviewKeyDown += OnBoardKeyDown;
        View.MouseLeftButtonDown += (_, e) =>
        {
            View.Focus();
            if (e.ClickCount == 2 && ReferenceEquals(e.OriginalSource, columnsGrid))
            {
                OpenCreateTicketDialog();
                e.Handled = true;
            }
        };
    }

    internal void ApplyTheme() => RenderBoard();

    internal void RefreshMachinesAndReload()
    {
        PopulateMachineSelector();
        _ = ReloadBoardAsync(force: true);
    }

    private void OnLocalStoreBoardChanged(object? sender, KanbanLoadSnapshot snapshot)
    {
        if (disposed || activeTarget.IsRemote)
            return;

        _ = View.Dispatcher.InvokeAsync(() =>
        {
            if (disposed || activeTarget.IsRemote)
                return;
            board = snapshot.Document;
            RenderBoard();
        }, DispatcherPriority.Background);
    }

    private void BuildLayout()
    {
        var topBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 7, 12, 7)
        };
        topBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        topBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var topBar = new DockPanel();

        var rightControls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        rightControls.Children.Add(syncStatusBtn);
        rightControls.Children.Add(Ui.FlatButton("⚙ SF", openSfSettings, "Réglages SoftwareFactory"));
        rightControls.Children.Add(Ui.PrimaryButton("+ New", () => OpenCreateTicketDialog(), "Nouvelle carte (touche N ou double-clic)"));
        DockPanel.SetDock(rightControls, Dock.Right);
        topBar.Children.Add(rightControls);

        var leftControls = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };
        var title = Ui.Label("Kanban", size: 14, bold: true);
        title.Margin = new Thickness(0, 0, 12, 0);
        leftControls.Children.Add(title);

        machineCombo.SelectionChanged += (_, _) =>
        {
            if (suppressMachineCombo || machineCombo.SelectedItem is not MachineChoice choice)
                return;
            SwitchMachineTarget(choice.Target);
        };
        leftControls.Children.Add(machineCombo);
        leftControls.Children.Add(projectFilterBtn);
        leftControls.Children.Add(pauseMenuBtn);
        leftControls.Children.Add(columnsMenuBtn);
        topBar.Children.Add(leftControls);

        topBorder.Child = topBar;
        DockPanel.SetDock(topBorder, Dock.Top);
        View.Children.Add(topBorder);

        DockPanel.SetDock(errorBanner, Dock.Bottom);
        View.Children.Add(errorBanner);

        var boardScroll = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = columnsGrid
        };
        boardScroll.MouseDoubleClick += (_, e) =>
        {
            if (e.OriginalSource is ScrollViewer or Grid or Border { Tag: null })
            {
                OpenCreateTicketDialog();
                e.Handled = true;
            }
        };
        View.Children.Add(boardScroll);
    }

    private void PopulateMachineSelector()
    {
        suppressMachineCombo = true;
        machineCombo.Items.Clear();

        var localChoice = new MachineChoice(KanbanMachineTarget.Local, "Windows");
        machineCombo.Items.Add(localChoice);
        MachineChoice selected = localChoice;

        foreach (var distro in getWslDistributions())
        {
            var t = KanbanMachineTarget.ForWsl(distro);
            var item = new MachineChoice(t, $"WSL · {distro}");
            machineCombo.Items.Add(item);
            if (activeTarget.IsWsl && string.Equals(activeTarget.Distribution, distro, StringComparison.OrdinalIgnoreCase))
                selected = item;
        }

        foreach (var conn in workspace.Connections)
        {
            var t = KanbanMachineTarget.ForSsh(conn);
            var item = new MachineChoice(t, conn.Name);
            machineCombo.Items.Add(item);
            if (activeTarget.IsSsh && activeTarget.ConnectionId == conn.Id)
                selected = item;
        }

        activeTarget = selected.Target;
        machineCombo.SelectedItem = selected;
        suppressMachineCombo = false;
    }

    private void SwitchMachineTarget(KanbanMachineTarget next)
    {
        activeTarget = next;
        workspace.Preferences.KanbanConnectionId = next.IsSsh ? next.ConnectionId : null;
        workspace.Preferences.KanbanDistribution = next.IsWsl ? next.Distribution : null;
        remoteFingerprint = null;
        remoteProjects = [];
        filteredProjectId = null;
        filteredProjectKey = null;
        queueSave();

        if (activeTarget.IsRemote)
            remotePollTimer.Start();
        else
            remotePollTimer.Stop();

        _ = ReloadBoardAsync(force: true);
    }

    // -------------------------------------------------------------------------
    // Board Loading & Mutations (Local KanbanStore + WSL/SSH RemoteKanbanBridge)
    // -------------------------------------------------------------------------

    internal async Task ReloadBoardAsync(bool force)
    {
        if (disposed) return;
        var req = ++loadGeneration;

        if (!activeTarget.IsRemote)
        {
            var snap = localStore.Load();
            board = snap.Document;
            syncStatusBtn.Content = "● En direct";
            syncStatusBtn.ToolTip = localStore.FilePath;
            ReportError(null);
            RenderBoard();
            return;
        }

        if (isSyncing && !force)
            return;

        isSyncing = true;
        syncStatusBtn.Content = "◌ Sync…";
        try
        {
            var res = await remoteBridge.LoadAsync(
                activeTarget,
                previousFingerprint: force ? null : remoteFingerprint,
                projectsRoot: activeTarget.EffectiveProjectsRoot);

            if (disposed || req != loadGeneration)
                return;

            remoteProjects = res.DiscoveredProjects;
            remoteFingerprint = res.Fingerprint;
            if (!res.Unchanged && res.Board is not null)
                board = res.Board;

            syncStatusBtn.Content = $"⟳ {activeTarget.DisplayName}";
            syncStatusBtn.ToolTip = $"{activeTarget.DisplayName} · {res.KanbanFile}";
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            if (req == loadGeneration && !disposed)
            {
                syncStatusBtn.Content = "⚠ Hors ligne";
                ReportError(ex.GetBaseException().Message);
            }
        }
        finally
        {
            if (req == loadGeneration)
                isSyncing = false;
        }
    }

    private IReadOnlyList<KanbanProjectOption> AvailableProjects()
    {
        var list = new List<KanbanProjectOption>();
        var seenPaths = new HashSet<string>(StringComparer.Ordinal);

        if (!activeTarget.IsRemote)
        {
            foreach (var p in workspace.Projects.Where(p => !p.IsArchived && p.Location.Kind == HostKind.Local))
            {
                var norm = KanbanTicket.StandardizeStoredPath(p.Location.Directory);
                if (seenPaths.Add(norm))
                    list.Add(new KanbanProjectOption(p.Id, p.Name, p.Location.Directory));
            }
        }
        else if (activeTarget.IsWsl)
        {
            foreach (var p in workspace.Projects.Where(p =>
                         !p.IsArchived &&
                         p.Location.Kind == HostKind.Wsl &&
                         string.Equals(p.Location.Distribution, activeTarget.Distribution, StringComparison.OrdinalIgnoreCase)))
            {
                var norm = KanbanTicket.StandardizeStoredPath(p.Location.Directory);
                if (seenPaths.Add(norm))
                    list.Add(new KanbanProjectOption(p.Id, p.Name, p.Location.Directory));
            }
        }
        else if (activeTarget.IsSsh)
        {
            foreach (var p in workspace.Projects.Where(p =>
                         !p.IsArchived &&
                         p.Location.Kind == HostKind.Ssh &&
                         p.Location.ConnectionId == activeTarget.ConnectionId))
            {
                var norm = KanbanTicket.StandardizeStoredPath(p.Location.Directory);
                if (seenPaths.Add(norm))
                    list.Add(new KanbanProjectOption(p.Id, p.Name, p.Location.Directory));
            }
        }

        foreach (var rp in remoteProjects)
        {
            var norm = KanbanTicket.StandardizeStoredPath(rp.Path);
            if (!seenPaths.Add(norm))
                continue;
            var id = Guid.TryParse(rp.Id, out var parsed)
                ? parsed
                : RemoteKanbanBridge.StableProjectUuid(activeTarget, rp.Path);
            var name = string.IsNullOrWhiteSpace(rp.Name) ? KanbanTicket.LastPathComponent(rp.Path) : rp.Name;
            list.Add(new KanbanProjectOption(id, name, rp.Path));
        }

        return list.OrderBy(static p => p.Name, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private KanbanProjectPaletteResolver CreatePaletteResolver(IReadOnlyList<KanbanProjectOption> projects) =>
        new(projects, board.Tickets, board.ProjectColors);

    private IReadOnlyList<KanbanTicket> FilteredTickets(IReadOnlyList<KanbanProjectOption> projects, KanbanProjectPaletteResolver resolver)
    {
        if (filteredProjectId is null && string.IsNullOrEmpty(filteredProjectKey))
            return board.Tickets;

        return board.Tickets.Where(t =>
        {
            if (filteredProjectId.HasValue && t.ProjectId == filteredProjectId.Value)
                return true;
            if (!string.IsNullOrEmpty(filteredProjectKey) &&
                string.Equals(resolver.CanonicalKey(t), filteredProjectKey, StringComparison.Ordinal))
            {
                return true;
            }
            return false;
        }).ToArray();
    }

    // -------------------------------------------------------------------------
    // Top Bar Menus (Project Filter, Pause, Columns)
    // -------------------------------------------------------------------------

    private void ShowProjectFilterMenu()
    {
        var projects = AvailableProjects();
        var resolver = CreatePaletteResolver(projects);
        var items = new List<object>
        {
            Ui.Item("Tous les projets", () =>
            {
                filteredProjectId = null;
                filteredProjectKey = null;
                RenderBoard();
            }, isChecked: filteredProjectId is null && filteredProjectKey is null)
        };

        if (projects.Count > 0)
            items.Add(new Separator());

        foreach (var proj in projects)
        {
            var captured = proj;
            var color = resolver.ColorFor(captured);
            var dot = new Ellipse
            {
                Width = 9,
                Height = 9,
                Fill = Ui.Brush(color.AccentBar(Ui.Theme.IsNight))
            };
            var pausedSuffix = board.Pause.IsEffectivelyPaused(captured.Name, captured.Path) ? " · En pause" : "";
            var key = KanbanProjectPaletteResolver.ProjectKey(captured);
            var isChecked = filteredProjectId == captured.Id || string.Equals(filteredProjectKey, key, StringComparison.Ordinal);

            items.Add(Ui.Item(captured.Name + pausedSuffix, () =>
            {
                filteredProjectId = captured.Id;
                filteredProjectKey = key;
                RenderBoard();
            }, icon: dot, isChecked: isChecked));
        }

        Ui.Menu(projectFilterBtn, [.. items]);
    }

    private void ShowPauseMenu()
    {
        var projects = AvailableProjects();
        var items = new List<object>();

        if (board.Pause.All)
        {
            items.Add(Ui.Item("▶ Tout reprendre", () => _ = SetAllPauseAsync(false)));
        }
        else
        {
            items.Add(Ui.Item("⏸ Tout mettre en pause", () => _ = SetAllPauseAsync(true)));
            if (board.Pause.Projects.Count > 0)
                items.Add(Ui.Item("▶ Reprendre tous les projets", () => _ = SetAllPauseAsync(false, clearProjects: true)));
        }

        if (projects.Count > 0)
        {
            items.Add(new Separator());
            foreach (var proj in projects)
            {
                var captured = proj;
                var isPaused = board.Pause.IsProjectPaused(captured.Name, captured.Path);
                var label = isPaused ? $"⏸ {captured.Name} (En pause)" : captured.Name;
                items.Add(Ui.Item(label, () => _ = SetProjectPauseAsync(captured.Name, captured.Path, !isPaused), isChecked: isPaused));
            }
        }

        Ui.Menu(pauseMenuBtn, [.. items]);
    }

    private void ShowColumnsMenu()
    {
        var items = new List<object>();
        foreach (var status in KanbanStatusExtensions.AllColumns)
        {
            var captured = status;
            var visible = !IsColumnCollapsed(captured);
            items.Add(Ui.Item(captured.Title(), () => ToggleColumnCollapsed(captured), isChecked: visible));
        }
        Ui.Menu(columnsMenuBtn, [.. items]);
    }

    private bool IsColumnCollapsed(KanbanStatus status) =>
        workspace.Preferences.CollapsedKanbanColumns.Contains(status.ToWireValue(), StringComparer.OrdinalIgnoreCase);

    private void ToggleColumnCollapsed(KanbanStatus status)
    {
        var wire = status.ToWireValue();
        var existingIdx = workspace.Preferences.CollapsedKanbanColumns.FindIndex(
            c => string.Equals(c, wire, StringComparison.OrdinalIgnoreCase));
        if (existingIdx >= 0)
            workspace.Preferences.CollapsedKanbanColumns.RemoveAt(existingIdx);
        else
            workspace.Preferences.CollapsedKanbanColumns.Add(wire);
        queueSave();
        RenderBoard();
    }

    // -------------------------------------------------------------------------
    // Board Rendering (7 Columns + 42px Collapsed Strip + Colored Cards)
    // -------------------------------------------------------------------------

    private void RenderBoard()
    {
        var projects = AvailableProjects();
        var resolver = CreatePaletteResolver(projects);
        var visibleTickets = FilteredTickets(projects, resolver);

        // Update top-bar filter & pause button captions
        if (filteredProjectId is not null || filteredProjectKey is not null)
        {
            var activeProj = projects.FirstOrDefault(p =>
                p.Id == filteredProjectId ||
                string.Equals(KanbanProjectPaletteResolver.ProjectKey(p), filteredProjectKey, StringComparison.Ordinal));
            if (activeProj is not null)
            {
                var paused = board.Pause.IsEffectivelyPaused(activeProj.Name, activeProj.Path) ? " · En pause" : "";
                projectFilterBtn.Content = $"{activeProj.Name}{paused} ▾";
            }
            else
            {
                projectFilterBtn.Content = "Projet filtré ▾";
            }
        }
        else
        {
            projectFilterBtn.Content = "Tous les projets ▾";
        }

        pauseMenuBtn.Content = board.Pause.All
            ? "⏸ Tout en pause ▾"
            : board.Pause.Projects.Count > 0
                ? $"⏸ Pause ({board.Pause.Projects.Count}) ▾"
                : "Pause ▾";

        columnsGrid.Children.Clear();
        columnsGrid.ColumnDefinitions.Clear();

        var allColumns = KanbanStatusExtensions.AllColumns;
        for (var colIndex = 0; colIndex < allColumns.Count; colIndex++)
        {
            var status = allColumns[colIndex];
            var collapsed = IsColumnCollapsed(status);
            var colTickets = visibleTickets.Where(t => t.Status == status).ToArray();

            columnsGrid.ColumnDefinitions.Add(new ColumnDefinition
            {
                Width = collapsed ? new GridLength(42) : new GridLength(1, GridUnitType.Star),
                MinWidth = collapsed ? 42 : 246
            });

            var colElement = collapsed
                ? BuildCollapsedColumnStrip(status, colTickets.Length)
                : BuildExpandedColumn(status, colTickets, visibleTickets, projects, resolver);

            Grid.SetColumn(colElement, colIndex);
            columnsGrid.Children.Add(colElement);
        }
    }

    private FrameworkElement BuildCollapsedColumnStrip(KanbanStatus status, int count)
    {
        var strip = new Border
        {
            Width = 38,
            Margin = new Thickness(2, 0, 2, 0),
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Cursor = Cursors.Hand,
            AllowDrop = true,
            ToolTip = $"{status.Title()} ({count}) — cliquer pour déplier"
        };
        strip.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        strip.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var dock = new DockPanel { Margin = new Thickness(0, 8, 0, 8) };
        var countBadge = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(5, 1, 5, 1),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 12),
            Child = Ui.Label(count.ToString(), size: 11, muted: true, bold: true)
        };
        countBadge.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
        DockPanel.SetDock(countBadge, Dock.Top);
        dock.Children.Add(countBadge);

        var rotatedTitle = Ui.Label(status.Title(), size: 12, muted: true, bold: true);
        rotatedTitle.LayoutTransform = new RotateTransform(-90);
        rotatedTitle.HorizontalAlignment = HorizontalAlignment.Center;
        rotatedTitle.VerticalAlignment = VerticalAlignment.Top;
        dock.Children.Add(rotatedTitle);

        strip.Child = dock;
        strip.MouseLeftButtonUp += (_, e) =>
        {
            ToggleColumnCollapsed(status);
            e.Handled = true;
        };
        strip.DragOver += (_, e) =>
        {
            if (e.Data.GetDataPresent(DragTicketFormat))
            {
                e.Effects = DragDropEffects.Move;
                e.Handled = true;
            }
        };
        strip.Drop += (_, e) =>
        {
            if (e.Data.GetData(DragTicketFormat) is Guid ticketId)
            {
                _ = MoveTicketAsync(ticketId, status, null, null);
                e.Handled = true;
            }
        };
        return strip;
    }

    private FrameworkElement BuildExpandedColumn(
        KanbanStatus status,
        IReadOnlyList<KanbanTicket> tickets,
        IReadOnlyList<KanbanTicket> allVisibleTickets,
        IReadOnlyList<KanbanProjectOption> projects,
        KanbanProjectPaletteResolver resolver)
    {
        var columnBorder = new Border
        {
            Margin = new Thickness(4, 0, 4, 0),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            AllowDrop = true
        };
        columnBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        columnBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var dock = new DockPanel();

        // Column header
        var header = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(10, 7, 8, 7)
        };
        header.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerRow = new DockPanel();
        var rightActions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        if (status == KanbanStatus.Ideas && tickets.Count > 0)
        {
            var clearBtn = Ui.FlatButton("Clear All", () => _ = ClearIdeasColumnAsync(tickets), "Vider les idées proposées");
            clearBtn.FontSize = 11;
            clearBtn.MinHeight = 22;
            clearBtn.Padding = new Thickness(6, 1, 6, 1);
            rightActions.Children.Add(clearBtn);
        }
        else if (status == KanbanStatus.Todo)
        {
            var addBtn = Ui.FlatButton("+", () => OpenCreateTicketDialog(KanbanStatus.Todo), "Nouvelle tâche Todo");
            addBtn.MinHeight = 22;
            addBtn.Padding = new Thickness(7, 1, 7, 1);
            rightActions.Children.Add(addBtn);
        }

        var collapseBtn = Ui.FlatButton("«", () => ToggleColumnCollapsed(status), $"Replier {status.Title()}");
        collapseBtn.MinHeight = 22;
        collapseBtn.Padding = new Thickness(5, 1, 5, 1);
        rightActions.Children.Add(collapseBtn);

        DockPanel.SetDock(rightActions, Dock.Right);
        headerRow.Children.Add(rightActions);

        var leftHeader = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        leftHeader.Children.Add(new Ellipse
        {
            Width = 8,
            Height = 8,
            Fill = Ui.Brush(ColumnDotColor(status, Ui.Theme.IsNight)),
            Margin = new Thickness(0, 0, 7, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        leftHeader.Children.Add(Ui.Label(status.Title(), size: 12.5, bold: true));

        var countPill = new Border
        {
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(6, 1, 6, 1),
            Margin = new Thickness(7, 0, 0, 0),
            Child = Ui.Label(tickets.Count.ToString(), size: 11, muted: true, bold: true)
        };
        countPill.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
        leftHeader.Children.Add(countPill);

        headerRow.Children.Add(leftHeader);
        header.Child = headerRow;
        DockPanel.SetDock(header, Dock.Top);
        dock.Children.Add(header);

        // Cards stack
        var cardsStack = new StackPanel { Margin = new Thickness(7, 7, 7, 12), Background = Brushes.Transparent };
        var visibleIds = allVisibleTickets.Select(static t => t.Id).ToArray();

        for (var idx = 0; idx < tickets.Count; idx++)
        {
            var cardIndex = idx;
            var ticket = tickets[idx];
            var card = BuildTicketCard(ticket, projects, resolver);
            card.AllowDrop = true;
            card.DragOver += (_, e) =>
            {
                if (e.Data.GetDataPresent(DragTicketFormat))
                {
                    e.Effects = DragDropEffects.Move;
                    e.Handled = true;
                }
            };
            card.Drop += (_, e) =>
            {
                if (e.Data.GetData(DragTicketFormat) is Guid draggedId && draggedId != ticket.Id)
                {
                    var below = e.GetPosition(card).Y > card.ActualHeight * 0.5;
                    _ = MoveTicketAsync(draggedId, status, cardIndex + (below ? 1 : 0), visibleIds);
                    e.Handled = true;
                }
            };
            cardsStack.Children.Add(card);
        }

        var cardsScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = cardsStack
        };

        columnBorder.DragOver += (_, e) =>
        {
            if (e.Data.GetDataPresent(DragTicketFormat))
            {
                e.Effects = DragDropEffects.Move;
                e.Handled = true;
            }
        };
        columnBorder.Drop += (_, e) =>
        {
            if (!e.Handled && e.Data.GetData(DragTicketFormat) is Guid draggedId)
            {
                _ = MoveTicketAsync(draggedId, status, null, visibleIds);
                e.Handled = true;
            }
        };

        dock.Children.Add(cardsScroll);
        columnBorder.Child = dock;
        return columnBorder;
    }

    private FrameworkElement BuildTicketCard(
        KanbanTicket ticket,
        IReadOnlyList<KanbanProjectOption> projects,
        KanbanProjectPaletteResolver resolver)
    {
        var isNight = Ui.Theme.IsNight;
        var cardPalette = resolver.PaletteFor(ticket, isNight);
        var isSelected = selectedTicketId == ticket.Id;
        var projectPaused = board.Pause.IsEffectivelyPaused(ticket.DisplayProjectName, ticket.ProjectPath);
        var isPaused = ticket.Paused || projectPaused;

        var bgRgb = cardPalette is { } cp
            ? (isPaused ? cp.PausedBackground : cp.CardBackground)
            : (isPaused ? Ui.Theme.Sidebar : Ui.Theme.CardSurface);
        var borderRgb = isSelected
            ? Ui.Theme.Accent
            : ticket.HasAttentionState
                ? Ui.Theme.Attention
                : (cardPalette?.Border ?? Ui.Theme.Border);
        var accentBarRgb = cardPalette?.AccentBar ?? Ui.Theme.Accent;
        var labelRgb = cardPalette?.LabelText ?? Ui.Theme.Muted;

        var card = new Border
        {
            Tag = ticket.Id,
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(isSelected ? 1.5 : 1.0),
            Background = Ui.Brush(bgRgb),
            BorderBrush = Ui.Brush(borderRgb),
            Margin = new Thickness(0, 0, 0, 7),
            Cursor = Cursors.Hand,
            ClipToBounds = true
        };

        var outerGrid = new Grid();
        outerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(3.5) });
        outerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var accentStrip = new Border { Background = Ui.Brush(accentBarRgb) };
        Grid.SetColumn(accentStrip, 0);
        outerGrid.Children.Add(accentStrip);

        var body = new StackPanel { Margin = new Thickness(9, 7, 8, 8) };

        // Top project + quick actions row
        var topRow = new DockPanel { Margin = new Thickness(0, 0, 0, 4) };
        var quickBtns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        if (ticket.CanResumeBlocked)
        {
            var resumeBtn = Ui.PrimaryButton("Reprendre", () => _ = ResumeBlockedTicketAsync(ticket.Id), "Relancer la tâche bloquée");
            resumeBtn.FontSize = 10.5;
            resumeBtn.MinHeight = 20;
            resumeBtn.Padding = new Thickness(6, 1, 6, 1);
            quickBtns.Children.Add(resumeBtn);
        }

        if (ticket.SupportsCardPause)
        {
            var pauseGlyph = ticket.Paused ? "▶" : "⏸";
            var pauseTip = ticket.Paused ? "Reprendre cette carte" : "Mettre cette carte en pause";
            var pauseBtn = Ui.FlatButton(pauseGlyph, () => _ = SetTicketPauseAsync(ticket.Id, !ticket.Paused), pauseTip);
            pauseBtn.FontSize = 10.5;
            pauseBtn.MinHeight = 20;
            pauseBtn.Padding = new Thickness(5, 0, 5, 0);
            quickBtns.Children.Add(pauseBtn);
        }

        var replyBtn = Ui.FlatButton("↩", () => OpenEditTicketDialog(ticket, projects, focusReply: true), "Répondre / Réviser");
        replyBtn.FontSize = 11;
        replyBtn.MinHeight = 20;
        replyBtn.Padding = new Thickness(5, 0, 5, 0);
        quickBtns.Children.Add(replyBtn);

        DockPanel.SetDock(quickBtns, Dock.Right);
        topRow.Children.Add(quickBtns);

        var projHeaderText = ticket.DisplayProjectName ?? "Sans projet";
        if (isPaused)
            projHeaderText += " · En pause";
        var projLabel = new TextBlock
        {
            Text = projHeaderText,
            FontFamily = Ui.SansFont,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = Ui.Brush(labelRgb),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        };
        topRow.Children.Add(projLabel);
        body.Children.Add(topRow);

        // Title
        var titleBlock = new TextBlock
        {
            Text = ticket.Title,
            FontFamily = Ui.SansFont,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = Ui.Brush(Ui.Theme.Text),
            TextWrapping = TextWrapping.Wrap,
            MaxHeight = 38,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        body.Children.Add(titleBlock);

        // Compact Markdown description preview
        var previewText = MarkdownParser.StripMarkdownPreview(ticket.Description, 130);
        if (!string.IsNullOrEmpty(previewText))
        {
            var descBlock = new TextBlock
            {
                Text = previewText,
                FontFamily = Ui.SansFont,
                FontSize = 11.5,
                Foreground = Ui.Brush(Ui.Theme.Muted),
                TextWrapping = TextWrapping.Wrap,
                MaxHeight = 34,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 3, 0, 0)
            };
            body.Children.Add(descBlock);
        }

        // Error or progress status line
        if (!string.IsNullOrWhiteSpace(ticket.Error) || !string.IsNullOrWhiteSpace(ticket.Progress))
        {
            var statusText = !string.IsNullOrWhiteSpace(ticket.Error) ? $"⚠ {ticket.Error}" : ticket.Progress!;
            var statusLine = new TextBlock
            {
                Text = statusText,
                FontFamily = Ui.SansFont,
                FontSize = 11,
                Foreground = Ui.Brush(ticket.HasAttentionState ? Ui.Theme.Attention : Ui.Theme.Accent),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 5, 0, 0)
            };
            body.Children.Add(statusLine);
        }

        // PR/MR chips + Replies footer row
        var prUrls = ticket.EffectivePrUrls;
        if (prUrls.Count > 0 || ticket.Replies.Count > 0)
        {
            var chipsRow = new WrapPanel { Margin = new Thickness(0, 6, 0, 0) };
            foreach (var url in prUrls)
            {
                var captured = url;
                var prChip = Ui.Button(KanbanTicket.ShortPrLabel(captured), () => openUrl(captured), captured);
                prChip.FontSize = 10.5;
                prChip.MinHeight = 20;
                prChip.Padding = new Thickness(6, 1, 6, 1);
                prChip.Margin = new Thickness(0, 0, 4, 2);
                chipsRow.Children.Add(prChip);
            }
            if (ticket.Replies.Count > 0)
            {
                var replyBadge = Ui.Label($"💬 {ticket.Replies.Count}", size: 11, muted: true);
                replyBadge.Margin = new Thickness(4, 2, 0, 0);
                chipsRow.Children.Add(replyBadge);
            }
            body.Children.Add(chipsRow);
        }

        Grid.SetColumn(body, 1);
        outerGrid.Children.Add(body);
        card.Child = outerGrid;

        // Drag-drop & click handlers
        card.PreviewMouseLeftButtonDown += (_, e) =>
        {
            cardDragOrigin = e.GetPosition(View);
            selectedTicketId = ticket.Id;
        };
        card.MouseMove += (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed) return;
            var pos = e.GetPosition(View);
            if (Math.Abs(pos.X - cardDragOrigin.X) < SystemParameters.MinimumHorizontalDragDistance &&
                Math.Abs(pos.Y - cardDragOrigin.Y) < SystemParameters.MinimumVerticalDragDistance)
            {
                return;
            }
            DragDrop.DoDragDrop(card, new DataObject(DragTicketFormat, ticket.Id), DragDropEffects.Move);
        };
        card.MouseLeftButtonUp += (_, e) =>
        {
            if (e.OriginalSource is DependencyObject dep && FindAncestor<Button>(dep) is not null)
                return;
            selectedTicketId = ticket.Id;
            OpenEditTicketDialog(ticket, projects, focusReply: false);
            e.Handled = true;
        };

        // Context menu on card
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Ouvrir la fiche…", () => OpenEditTicketDialog(ticket, projects, focusReply: false)));
        if (!string.IsNullOrWhiteSpace(ticket.JobId))
            menu.Items.Add(Ui.Item("Inspecter l’activité agent…", () => OpenEditTicketDialog(ticket, projects, focusReply: false, startOnActivity: true)));
        menu.Items.Add(Ui.Item("Répondre / Réviser…", () => OpenEditTicketDialog(ticket, projects, focusReply: true)));
        if (ticket.CanResumeBlocked)
            menu.Items.Add(Ui.Item("Reprendre l’agent", () => _ = ResumeBlockedTicketAsync(ticket.Id)));
        if (ticket.SupportsCardPause)
            menu.Items.Add(Ui.Item(ticket.Paused ? "Reprendre la carte" : "Mettre en pause", () => _ = SetTicketPauseAsync(ticket.Id, !ticket.Paused)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Supprimer…", () =>
        {
            if (Ui.Confirm(owner, "Kanban", $"Supprimer « {ticket.Title} » ?", "Supprimer", destructive: true))
                _ = DeleteTicketAsync(ticket.Id);
        }));
        card.ContextMenu = menu;

        return card;
    }

    private static T? FindAncestor<T>(DependencyObject? current) where T : DependencyObject
    {
        while (current is not null)
        {
            if (current is T match) return match;
            current = VisualTreeHelper.GetParent(current);
        }
        return null;
    }

    private static uint ColumnDotColor(KanbanStatus status, bool isNight) => status switch
    {
        KanbanStatus.Rejected => isNight ? 0x6D6D78u : 0x71717Au,
        KanbanStatus.Ideas => isNight ? 0xC084FCu : 0x7E22CEu,
        KanbanStatus.Todo => isNight ? 0x60A5FAu : 0x2563EBu,
        KanbanStatus.InProgress => isNight ? 0xFF8204u : 0xFA500Fu,
        KanbanStatus.Review => isNight ? 0xFBBF24u : 0xD97706u,
        KanbanStatus.Merge => isNight ? 0x2DD4BFu : 0x0D9488u,
        KanbanStatus.Done => isNight ? 0x4ADE80u : 0x16A34Au,
        _ => Ui.Theme.Accent
    };

    // -------------------------------------------------------------------------
    // Dialog Invocation & Keyboard Navigation
    // -------------------------------------------------------------------------

    internal void OpenCreateTicketDialog(KanbanStatus status = KanbanStatus.Todo)
    {
        var projects = AvailableProjects();
        var dlg = new KanbanTicketDialog(
            owner: owner,
            existing: null,
            projects: projects,
            target: activeTarget,
            initialStatus: status,
            initialProjectId: filteredProjectId,
            openUrl: openUrl);

        var res = dlg.Show();
        if (res.Kind == KanbanTicketDialogOutcomeKind.Saved && res.Draft is not null)
            _ = CreateTicketAsync(res.Draft);
    }

    private void OpenEditTicketDialog(
        KanbanTicket ticket,
        IReadOnlyList<KanbanProjectOption> projects,
        bool focusReply,
        bool startOnActivity = false)
    {
        var dlg = new KanbanTicketDialog(
            owner: owner,
            existing: ticket,
            projects: projects,
            target: activeTarget,
            focusReplyOnOpen: focusReply,
            startOnActivityTab: startOnActivity,
            openUrl: openUrl);

        var res = dlg.Show();
        switch (res.Kind)
        {
            case KanbanTicketDialogOutcomeKind.Saved when res.Draft is not null:
                _ = UpdateTicketAsync(ticket, res.Draft);
                break;
            case KanbanTicketDialogOutcomeKind.Deleted:
                _ = DeleteTicketAsync(ticket.Id);
                break;
            case KanbanTicketDialogOutcomeKind.ToggledPause:
                _ = SetTicketPauseAsync(ticket.Id, res.NewPausedState);
                break;
            case KanbanTicketDialogOutcomeKind.ResumedBlocked:
                _ = ResumeBlockedTicketAsync(ticket.Id);
                break;
        }
    }

    private void OnBoardKeyDown(object sender, KeyEventArgs e)
    {
        if (Keyboard.FocusedElement is TextBox or ComboBox)
            return;

        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (Keyboard.Modifiers == ModifierKeys.None && key == Key.N)
        {
            OpenCreateTicketDialog();
            e.Handled = true;
            return;
        }

        var projects = AvailableProjects();
        var resolver = CreatePaletteResolver(projects);
        var visible = FilteredTickets(projects, resolver);
        if (visible.Count == 0)
            return;

        var expandedCols = KanbanStatusExtensions.AllColumns.Where(c => !IsColumnCollapsed(c)).ToArray();
        if (expandedCols.Length == 0)
            return;

        var current = selectedTicketId.HasValue ? visible.FirstOrDefault(t => t.Id == selectedTicketId.Value) : null;

        if (key is Key.Down or Key.Up)
        {
            if (current is null)
            {
                selectedTicketId = visible[0].Id;
            }
            else
            {
                var colCards = visible.Where(t => t.Status == current.Status).ToList();
                var idx = colCards.FindIndex(t => t.Id == current.Id);
                var nextIdx = Math.Clamp(idx + (key == Key.Down ? 1 : -1), 0, colCards.Count - 1);
                selectedTicketId = colCards[nextIdx].Id;
            }
            RenderBoard();
            e.Handled = true;
        }
        else if (key is Key.Left or Key.Right)
        {
            if (current is null)
            {
                selectedTicketId = visible[0].Id;
            }
            else
            {
                var colPos = Array.IndexOf(expandedCols, current.Status);
                var step = key == Key.Right ? 1 : -1;
                for (var p = colPos + step; p >= 0 && p < expandedCols.Length; p += step)
                {
                    var candidate = visible.FirstOrDefault(t => t.Status == expandedCols[p]);
                    if (candidate is not null)
                    {
                        selectedTicketId = candidate.Id;
                        break;
                    }
                }
            }
            RenderBoard();
            e.Handled = true;
        }
        else if (key == Key.Enter && current is not null)
        {
            OpenEditTicketDialog(current, projects, focusReply: false);
            e.Handled = true;
        }
        else if (key == Key.P && current is not null && current.SupportsCardPause)
        {
            _ = SetTicketPauseAsync(current.Id, !current.Paused);
            e.Handled = true;
        }
        else if (key == Key.Delete && current is not null)
        {
            if (Ui.Confirm(owner, "Kanban", $"Supprimer « {current.Title} » ?", "Supprimer", destructive: true))
                _ = DeleteTicketAsync(current.Id);
            e.Handled = true;
        }
    }

    // -------------------------------------------------------------------------
    // Mutation Helpers
    // -------------------------------------------------------------------------

    private async Task CreateTicketAsync(KanbanTicketDraft draft)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                var created = localStore.CreateTicket(draft);
                selectedTicketId = created.Id;
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.CreateAsync(activeTarget, draft);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task UpdateTicketAsync(KanbanTicket existingTicket, KanbanTicketDraft draft)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.UpdateTicket(existingTicket.Id, draft);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.UpdateAsync(activeTarget, existingTicket.Id, draft, existingTicket);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task MoveTicketAsync(Guid ticketId, KanbanStatus newStatus, int? targetIndex, IReadOnlyCollection<Guid>? visibleIds)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.MoveTicket(ticketId, newStatus, targetIndex, visibleIds);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.MoveAsync(activeTarget, ticketId, newStatus, targetIndex, visibleIds);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task DeleteTicketAsync(Guid ticketId)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.DeleteTicket(ticketId);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.DeleteAsync(activeTarget, ticketId);
                ApplyRemoteMutation(res);
            }
            if (selectedTicketId == ticketId)
                selectedTicketId = null;
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task ClearIdeasColumnAsync(IReadOnlyList<KanbanTicket> visibleIdeas)
    {
        if (!Ui.Confirm(owner, "Vider Idées agent", $"Supprimer les {visibleIdeas.Count} idée(s) affichée(s) ?", "Vider", destructive: true))
            return;

        try
        {
            var ids = visibleIdeas.Select(static t => t.Id).ToArray();
            if (!activeTarget.IsRemote)
            {
                localStore.DeleteTickets(ids);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.DeleteManyAsync(activeTarget, ids);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task SetAllPauseAsync(bool paused, bool clearProjects = false)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.SetAllPause(paused, clearProjects);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.SetAllPauseAsync(activeTarget, paused, clearProjects);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task SetProjectPauseAsync(string name, string? path, bool paused)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.SetProjectPause(name, path, paused);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.SetProjectPauseAsync(activeTarget, name, path, paused);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task SetTicketPauseAsync(Guid id, bool paused)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.SetTicketPause(id, paused);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.SetTicketPauseAsync(activeTarget, id, paused);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task ResumeBlockedTicketAsync(Guid id)
    {
        try
        {
            if (!activeTarget.IsRemote)
            {
                localStore.ResumeBlockedTicket(id);
                board = localStore.Load().Document;
                LocalBoardUpdated?.Invoke();
            }
            else
            {
                var res = await remoteBridge.ResumeTicketAsync(activeTarget, id);
                ApplyRemoteMutation(res);
            }
            ReportError(null);
            RenderBoard();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private void ApplyRemoteMutation(RemoteKanbanMutateResult res)
    {
        remoteFingerprint = res.Fingerprint;
        board = res.Board;
    }

    private void ReportError(string? message)
    {
        errorBanner.Text = message ?? "";
        errorBanner.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        remotePollTimer.Stop();
        localStore.BoardChanged -= OnLocalStoreBoardChanged;
    }
}
