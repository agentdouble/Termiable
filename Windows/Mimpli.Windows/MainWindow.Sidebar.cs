using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using Termiable.Core.Agents;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private const string KanbanIconPath =
        "M 4,4 L 9,4 L 9,20 L 4,20 Z M 10.5,4 L 15.5,4 L 15.5,15 L 10.5,15 Z M 17,4 L 22,4 L 22,18 L 17,18 Z";
    private const string FactoryIconPath =
        "M 3,20 L 3,10 L 9,14 L 9,10 L 15,14 L 15,6 L 21,6 L 21,20 Z";
    private const string ArchiveIconPath =
        "M 3,5 L 21,5 L 21,9 L 3,9 Z M 5,9 L 5,19 L 19,19 L 19,9 M 10,13 L 14,13";
    private const string SettingsGearPath =
        "M 12,8.5 A 3.5,3.5 0 1 1 11.99,8.5 M 12,2.5 L 13.4,5 L 16.2,4.2 L 16.6,7 L 19.4,7.8 L 18.2,10.4 L 20.3,12.4 L 18.1,14.3 L 19,17 L 16.2,17.5 L 15.6,20.3 L 13,19.2 L 11,21.3 L 9.1,19.1 L 6.4,20 L 5.9,17.2 L 3.1,16.6 L 4.2,14 L 2.1,12 L 4.3,10.1 L 3.4,7.4 L 6.2,6.9 L 6.8,4.1 L 9.4,5.2 Z";
    private const string SunIconPath =
        "M 12,7.5 A 4.5,4.5 0 1 1 11.99,7.5 M 12,2 L 12,4.2 M 12,19.8 L 12,22 M 2,12 L 4.2,12 M 19.8,12 L 22,12 M 4.9,4.9 L 6.5,6.5 M 17.5,17.5 L 19.1,19.1 M 19.1,4.9 L 17.5,6.5 M 6.5,17.5 L 4.9,19.1";
    private const string MoonIconPath =
        "M 19.5,14.8 A 7.8,7.8 0 0 1 9.2,4.5 A 7.8,7.8 0 1 0 19.5,14.8 Z";
    private const string SidebarTogglePath =
        "M 3,5 L 21,5 L 21,19 L 3,19 Z M 9,5 L 9,19";
    private const string ClockIconPath =
        "M 12,3.5 A 8.5,8.5 0 1 1 11.99,3.5 M 12,7.5 L 12,12.2 L 15.4,14.2";

    private Worktrees WorktreeService => new(state, store);
    private readonly HashSet<Guid> changing = [];
    private readonly HashSet<SidebarAgentGroupKind> collapsedAgentGroups = [];
    private Point dragOrigin;

    // -------------------------------------------------------------------------
    // Machine Scope Helpers
    // -------------------------------------------------------------------------

    private void NormalizeActiveMachineScope()
    {
        if (state.ActiveConnectionId is Guid connId && state.Connections.All(c => c.Id != connId))
            state.ActiveConnectionId = null;
        if (state.ActiveConnectionId.HasValue)
            state.ActiveDistribution = null;
    }

    private string ActiveMachineDisplayTitle()
    {
        if (state.ActiveConnectionId is Guid connId)
            return state.Connections.FirstOrDefault(c => c.Id == connId)?.Name ?? "SSH";
        if (!string.IsNullOrWhiteSpace(state.ActiveDistribution))
            return state.ActiveDistribution!;
        return "Windows";
    }

    private uint ActiveMachineAccentRgb()
    {
        var isNight = Ui.Theme.IsNight;
        if (state.ActiveConnectionId is Guid connId)
            return WorkspaceTheme.AccentForMachine(connId).Color(isNight);
        if (!string.IsNullOrWhiteSpace(state.ActiveDistribution))
        {
            var distros = GetKnownWslDistributions();
            var idx = 0;
            for (var i = 0; i < distros.Count; i++)
            {
                if (string.Equals(distros[i], state.ActiveDistribution, StringComparison.OrdinalIgnoreCase))
                {
                    idx = i;
                    break;
                }
            }
            return WorkspaceTheme.AccentForMachine(1 + idx).Color(isNight);
        }
        return WorkspaceTheme.AccentForMachine(0).Color(isNight);
    }

    private static bool BelongsToMachine(ExecutionLocation location, Guid? connectionId, string? distribution)
    {
        if (connectionId is Guid sshId)
            return location.Kind == HostKind.Ssh && location.ConnectionId == sshId;
        if (!string.IsNullOrWhiteSpace(distribution))
            return location.Kind == HostKind.Wsl &&
                   string.Equals(location.Distribution, distribution, StringComparison.OrdinalIgnoreCase);
        return location.Kind == HostKind.Local;
    }

    private bool BelongsToMachine(SpaceState space, Guid? connectionId, string? distribution)
    {
        if (connectionId is Guid sshId)
            return space.ConnectionId == sshId;
        if (!string.IsNullOrWhiteSpace(distribution))
        {
            if (space.ConnectionId is not null)
                return false;
            if (!string.IsNullOrWhiteSpace(space.Distribution))
                return string.Equals(space.Distribution, distribution, StringComparison.OrdinalIgnoreCase);
            var spaceProjs = state.Projects.Where(p => p.SpaceId == space.Id).ToArray();
            return spaceProjs.Length > 0 && spaceProjs.All(p => BelongsToMachine(p.Location, null, distribution));
        }

        if (space.ConnectionId is not null || !string.IsNullOrWhiteSpace(space.Distribution))
            return false;
        var projs = state.Projects.Where(p => p.SpaceId == space.Id).ToArray();
        if (projs.Length > 0 && projs.All(p => p.Location.Kind == HostKind.Wsl))
            return false;
        return true;
    }

    private bool IsSessionProjectArchived(SessionState session) =>
        session.ProjectId is Guid pid &&
        state.Projects.FirstOrDefault(p => p.Id == pid)?.IsArchived == true;

    private void SelectMachine(Guid? connectionId, string? distribution)
    {
        var alreadyOnThisMachine =
            activeView == WorkspaceViewKind.Projects &&
            state.ActiveConnectionId == connectionId &&
            string.Equals(state.ActiveDistribution ?? "", distribution ?? "", StringComparison.OrdinalIgnoreCase);

        if (alreadyOnThisMachine && state.Preferences.HideSidebar)
        {
            ToggleSidebar();
            return;
        }

        state.ActiveConnectionId = connectionId;
        state.ActiveDistribution = connectionId.HasValue ? null : distribution;
        activeView = WorkspaceViewKind.Projects;

        RenderRail();
        RenderSidebar();

        if (active is null ||
            !state.Sessions.Contains(active) ||
            IsSessionProjectArchived(active) ||
            !BelongsToMachine(active.Location, state.ActiveConnectionId, state.ActiveDistribution))
        {
            SelectDefaultSessionForActiveMachine();
        }
        else
        {
            RenderSession();
        }

        if (store.IsPrimary)
            _ = RefreshUsage();
        QueueSave();
    }

    private void SelectDefaultSessionForActiveMachine()
    {
        var candidate = OrderedSessionsForMachine(state.ActiveConnectionId, state.ActiveDistribution).FirstOrDefault();
        if (candidate is not null)
        {
            SelectSession(candidate);
        }
        else
        {
            active = null;
            state.SelectedSession = null;
            Welcome();
        }
    }

    // -------------------------------------------------------------------------
    // Column 0: 48px Fixed WorkspaceRail
    // -------------------------------------------------------------------------

    private void RenderRail()
    {
        railTopStack.Children.Clear();
        railBottomStack.Children.Clear();

        var isNight = Ui.Theme.IsNight;

        // 1. Local Windows Machine
        var localActive = activeView == WorkspaceViewKind.Projects &&
                          state.ActiveConnectionId is null &&
                          string.IsNullOrWhiteSpace(state.ActiveDistribution);
        var localAccent = WorkspaceTheme.AccentForMachine(0).Color(isNight);
        railTopStack.Children.Add(BuildMachineRailButton(
            monogram: "WI",
            tooltip: "Windows (Local)",
            accentRgb: localAccent,
            isActive: localActive,
            onClick: () => SelectMachine(null, null),
            connectionId: null,
            distribution: null));

        // 2. Discovered / Referenced WSL Distributions
        var wslDistros = GetKnownWslDistributions();
        for (var i = 0; i < wslDistros.Count; i++)
        {
            var distro = wslDistros[i];
            var wslActive = activeView == WorkspaceViewKind.Projects &&
                            state.ActiveConnectionId is null &&
                            string.Equals(state.ActiveDistribution, distro, StringComparison.OrdinalIgnoreCase);
            var wslAccent = WorkspaceTheme.AccentForMachine(1 + i).Color(isNight);
            railTopStack.Children.Add(BuildMachineRailButton(
                monogram: WorkspaceTheme.Monogram(distro),
                tooltip: $"{distro} (WSL)",
                accentRgb: wslAccent,
                isActive: wslActive,
                onClick: () => SelectMachine(null, distro),
                connectionId: null,
                distribution: distro));
        }

        // 3. Configured SSH Connections
        foreach (var conn in state.Connections)
        {
            var captured = conn;
            var sshActive = activeView == WorkspaceViewKind.Projects && state.ActiveConnectionId == captured.Id;
            var sshAccent = WorkspaceTheme.AccentForMachine(captured.Id).Color(isNight);
            railTopStack.Children.Add(BuildMachineRailButton(
                monogram: WorkspaceTheme.Monogram(captured.Name),
                tooltip: $"{captured.Name} ({captured.User}@{captured.Host})",
                accentRgb: sshAccent,
                isActive: sshActive,
                onClick: () => SelectMachine(captured.Id, null),
                connectionId: captured.Id,
                distribution: null));
        }

        railTopStack.Children.Add(BuildRailDivider());

        // 4. Kanban & SoftwareFactory Views
        railTopStack.Children.Add(BuildNavRailButton(
            icon: Ui.StrokeIcon(KanbanIconPath, 16),
            tooltip: "Kanban Board",
            isActive: activeView == WorkspaceViewKind.Kanban,
            onClick: () => SwitchView(WorkspaceViewKind.Kanban)));

        railTopStack.Children.Add(BuildNavRailButton(
            icon: Ui.StrokeIcon(FactoryIconPath, 16),
            tooltip: "SoftwareFactory",
            isActive: activeView == WorkspaceViewKind.Factory,
            onClick: () => SwitchView(WorkspaceViewKind.Factory)));

        // Bottom stack: 3 circular usage rings + divider + Day/Night toggle + Archived Projects + Settings
        foreach (var agent in SessionAgentKindExtensions.All)
        {
            if (usageRings.TryGetValue(agent, out var ring))
            {
                Detach(ring.ButtonHost);
                railBottomStack.Children.Add(ring.ButtonHost);
            }
        }

        railBottomStack.Children.Add(BuildRailDivider());

        var modeText = state.Preferences.AppearanceMode switch
        {
            InterfaceAppearanceMode.System => $"System ({(isNight ? "Night" : "Day")})",
            InterfaceAppearanceMode.Day => "Day",
            _ => "Night"
        };
        railBottomStack.Children.Add(BuildNavRailButton(
            icon: Ui.StrokeIcon(isNight ? SunIconPath : MoonIconPath, 16),
            tooltip: $"Switch Appearance · Current: {modeText}",
            isActive: false,
            onClick: ToggleDayNightQuick));

        var archivedCount = state.Projects.Count(static p => p.IsArchived);
        var archivedTooltip = archivedCount > 0 ? $"Archived Projects ({archivedCount})" : "Archived Projects";
        railBottomStack.Children.Add(BuildNavRailButton(
            icon: Ui.StrokeIcon(ArchiveIconPath, 16),
            tooltip: archivedTooltip,
            isActive: activeView == WorkspaceViewKind.ArchivedProjects,
            onClick: () => SwitchView(WorkspaceViewKind.ArchivedProjects)));

        railBottomStack.Children.Add(BuildNavRailButton(
            icon: Ui.StrokeIcon(SettingsGearPath, 16),
            tooltip: "Settings",
            isActive: activeView == WorkspaceViewKind.Settings,
            onClick: () => SwitchView(WorkspaceViewKind.Settings)));
    }

    private FrameworkElement BuildMachineRailButton(
        string monogram,
        string tooltip,
        uint accentRgb,
        bool isActive,
        Action onClick,
        Guid? connectionId,
        string? distribution)
    {
        var label = new TextBlock
        {
            Text = monogram,
            FontFamily = Ui.MonoFont,
            FontSize = 11.5,
            FontWeight = FontWeights.Bold,
            Foreground = Ui.Brush(accentRgb),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };

        var tile = new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Background = isActive ? Ui.Brush(accentRgb, 0.18) : Brushes.Transparent,
            BorderBrush = isActive ? Ui.Brush(accentRgb, 0.55) : Brushes.Transparent,
            Child = label
        };

        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("New Space…", () =>
        {
            SelectMachine(connectionId, distribution);
            NewSpaceForMachine(connectionId, distribution);
        }));
        menu.Items.Add(Ui.Item("New Project…", () =>
        {
            SelectMachine(connectionId, distribution);
            _ = AddProject(null, create: true, connectionId, distribution);
        }));
        menu.Items.Add(Ui.Item("Existing Folder…", () =>
        {
            SelectMachine(connectionId, distribution);
            _ = AddProject(null, create: false, connectionId, distribution);
        }));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("New Terminal…", () =>
        {
            SelectMachine(connectionId, distribution);
            _ = ChooseTerminal(null, connectionId, distribution);
        }));

        return WrapRailSlot(tile, accentRgb, isActive, tooltip, onClick, menu);
    }

    private static FrameworkElement BuildNavRailButton(
        UIElement icon,
        string tooltip,
        bool isActive,
        Action onClick)
    {
        var tile = new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Child = icon
        };
        if (isActive)
        {
            tile.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
            tile.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        }
        else
        {
            tile.Background = Brushes.Transparent;
            tile.BorderBrush = Brushes.Transparent;
        }

        return WrapRailSlot(tile, Ui.Theme.Accent, isActive, tooltip, onClick, contextMenu: null);
    }

    private static FrameworkElement WrapRailSlot(
        Border tile,
        uint pillRgb,
        bool isActive,
        string tooltip,
        Action onClick,
        ContextMenu? contextMenu)
    {
        var row = new Grid
        {
            Width = 48,
            Height = 40,
            Background = Brushes.Transparent,
            Cursor = Cursors.Hand,
            ToolTip = tooltip,
            ContextMenu = contextMenu
        };

        var pill = new Border
        {
            Width = 2.5,
            Height = 16,
            CornerRadius = new CornerRadius(1.25),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Background = Ui.Brush(pillRgb),
            Visibility = isActive ? Visibility.Visible : Visibility.Collapsed
        };

        tile.HorizontalAlignment = HorizontalAlignment.Center;
        tile.VerticalAlignment = VerticalAlignment.Center;

        row.Children.Add(pill);
        row.Children.Add(tile);

        row.MouseEnter += (_, _) =>
        {
            if (!isActive)
                tile.SetResourceReference(Border.BackgroundProperty, Ui.KeyHover);
        };
        row.MouseLeave += (_, _) =>
        {
            if (!isActive)
                tile.Background = Brushes.Transparent;
        };
        row.MouseLeftButtonUp += (_, e) =>
        {
            onClick();
            e.Handled = true;
        };
        return row;
    }

    private static Border BuildRailDivider()
    {
        var line = new Border
        {
            Height = 1,
            Margin = new Thickness(10, 6, 10, 6)
        };
        line.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
        return line;
    }

    // -------------------------------------------------------------------------
    // Column 1 Header & Machine-Scoped Project Tree
    // -------------------------------------------------------------------------

    private FrameworkElement BuildSidebarColumnHeader()
    {
        var headerContainer = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(8, 7, 8, 8)
        };
        headerContainer.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        DockPanel.SetDock(headerContainer, Dock.Top);

        var stack = new StackPanel();

        var topRow = new DockPanel { Margin = new Thickness(0, 0, 0, 7) };
        var toggleBtn = Ui.FlatButton(Ui.StrokeIcon(SidebarTogglePath, 15), ToggleSidebar, "Collapse sidebar (Ctrl+Shift+B)");
        toggleBtn.Padding = new Thickness(5, 3, 5, 3);
        toggleBtn.MinHeight = 26;
        toggleBtn.Margin = new Thickness(0, 0, 6, 0);
        DockPanel.SetDock(toggleBtn, Dock.Left);
        topRow.Children.Add(toggleBtn);
        topRow.Children.Add(activeMachineTitleLabel);
        stack.Children.Add(topRow);

        var newButton = Ui.Button("+ New", () => { }, "Create in active machine");
        newButton.HorizontalAlignment = HorizontalAlignment.Stretch;
        newButton.Click += (_, _) =>
        {
            Ui.Menu(
                newButton,
                Ui.Item("Space…", () => NewSpaceForMachine(state.ActiveConnectionId, state.ActiveDistribution)),
                Ui.Item("New Project…", () => _ = AddProject(null, create: true)),
                Ui.Item("Existing Folder…", () => _ = AddProject(null, create: false)),
                Ui.Item("Terminal", () => _ = ChooseTerminal()));
        };
        stack.Children.Add(newButton);

        headerContainer.Child = stack;
        return headerContainer;
    }

    private static string FormatTrackedMachineName(string rawName)
    {
        var upper = rawName.Trim().ToUpperInvariant();
        return upper.Length <= 1 ? upper : string.Join("\u2009", upper.ToCharArray());
    }

    private void RenderSidebar()
    {
        NormalizeActiveMachineScope();
        activeMachineTitleLabel.Text = FormatTrackedMachineName(ActiveMachineDisplayTitle());
        activeMachineTitleLabel.Foreground = Ui.Brush(ActiveMachineAccentRgb());

        updatingSidebar = true;
        sidebar.Items.Clear();
        sidebarRows.Clear();
        sidebar.AllowDrop = true;
        sidebar.Drop -= DropAtRoot;
        sidebar.Drop += DropAtRoot;

        var connId = state.ActiveConnectionId;
        var distro = state.ActiveDistribution;
        var paletteResolver = BuildSidebarColorResolver();

        foreach (var project in state.Projects.Where(p => !p.IsArchived && p.SpaceId is null && BelongsToMachine(p.Location, connId, distro)))
            sidebar.Items.Add(ProjectRow(project, paletteResolver));

        foreach (var session in state.Sessions.Where(s => s.SpaceId is null && s.ProjectId is null && BelongsToMachine(s.Location, connId, distro)))
            sidebar.Items.Add(SessionRow(session));

        foreach (var space in state.Spaces.Where(s => BelongsToMachine(s, connId, distro)))
        {
            var captured = space;
            var menu = new ContextMenu();
            menu.Items.Add(Ui.Item("New Project…", () => _ = AddProject(captured.Id, create: true)));
            menu.Items.Add(Ui.Item("Existing Folder…", () => _ = AddProject(captured.Id, create: false)));
            menu.Items.Add(Ui.Item("New Terminal…", () => _ = ChooseTerminal(captured.Id)));
            menu.Items.Add(new Separator());
            menu.Items.Add(Ui.Item("Rename…", () => Rename("space", captured.Name, name => captured.Name = name)));
            menu.Items.Add(Ui.Item("Remove Space", () => RemoveSpace(captured)));

            var row = BuildSidebarTreeRow(
                label: captured.Name,
                record: captured,
                menu: menu,
                leadingVisual: null,
                bold: true,
                actions: [("+", () => _ = AddProject(captured.Id, create: false), "Add project to space")]);

            foreach (var project in state.Projects.Where(p => !p.IsArchived && p.SpaceId == captured.Id))
                row.Items.Add(ProjectRow(project, paletteResolver));

            foreach (var session in state.Sessions.Where(s => s.SpaceId == captured.Id && s.ProjectId is null))
                row.Items.Add(SessionRow(session));

            row.IsExpanded = !captured.Collapsed;
            row.Expanded += (_, e) =>
            {
                if (e.Source == row)
                {
                    captured.Collapsed = false;
                    QueueSave();
                }
            };
            row.Collapsed += (_, e) =>
            {
                if (e.Source != row) return;
                captured.Collapsed = true;
                foreach (var project in state.Projects.Where(p => p.SpaceId == captured.Id))
                    project.Collapsed = true;
                foreach (var child in row.Items.OfType<TreeViewItem>().Where(static item => item.Tag is ProjectState))
                    child.IsExpanded = false;
                QueueSave();
            };
            sidebar.Items.Add(row);
        }

        if (state.SelectedSession is Guid selected && sidebarRows.TryGetValue(selected, out var selectedItem))
            selectedItem.IsSelected = true;

        updatingSidebar = false;
    }

    private KanbanProjectPaletteResolver BuildSidebarColorResolver()
    {
        var projectOptions = state.Projects
            .Where(static p => !p.IsArchived)
            .Select(static p => new KanbanProjectOption(p.Id, p.Name, p.Location.Directory))
            .ToArray();
        return new KanbanProjectPaletteResolver(projectOptions, cachedLocalKanbanBoard.Tickets, cachedLocalKanbanBoard.ProjectColors);
    }

    private TreeViewItem ProjectRow(ProjectState project, KanbanProjectPaletteResolver colorResolver)
    {
        var projOption = new KanbanProjectOption(project.Id, project.Name, project.Location.Directory);
        var resolvedColor = colorResolver.ColorFor(projOption);
        var customColor = colorResolver.CustomColorFor(projOption);

        var dot = new Ellipse
        {
            Width = 8,
            Height = 8,
            Fill = Ui.Brush(resolvedColor.AccentBar(Ui.Theme.IsNight)),
            Margin = new Thickness(0, 0, 7, 0),
            VerticalAlignment = VerticalAlignment.Center
        };

        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("New Terminal", () => AddSession(project.Location, project)));
        menu.Items.Add(Ui.Item("New Chatable", () =>
        {
            var session = state.Sessions.FirstOrDefault(s => s.ProjectId == project.Id)
                          ?? AddSession(project.Location, project);
            SelectSession(session);
            OpenChatable(session, null, directory: project.Location.Directory);
        }));
        menu.Items.Add(Ui.Item("New Worktree", () => _ = AddWorktree(project)));
        menu.Items.Add(BuildProjectColorSubmenu(project, projOption, customColor));
        menu.Items.Add(Ui.Item("Open in Explorer", () => RevealLocationInExplorer(project.Location)));
        if (project.Location.Kind == HostKind.Ssh)
            menu.Items.Add(Ui.Item("Refresh Remote Sessions", () => _ = DiscoverRemote(project)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Rename…", () => Rename("project", project.Name, name => project.Name = name)));
        menu.Items.Add(Ui.Item("Archive Project", () => ArchiveProject(project)));
        menu.Items.Add(Ui.Item("Remove Project…", () => _ = RemoveProject(project)));

        var row = BuildSidebarTreeRow(
            label: project.Name,
            record: project,
            menu: menu,
            leadingVisual: dot,
            bold: true,
            actions:
            [
                ("⑂", () => _ = AddWorktree(project), "New Git worktree"),
                ("+", () => AddSession(project.Location, project), "New terminal")
            ]);

        row.ToolTip = $"{project.Location.Label(state.Connections)} · {project.Location.Directory}";
        foreach (var session in state.Sessions.Where(s => s.ProjectId == project.Id))
            row.Items.Add(SessionRow(session));

        row.IsExpanded = !project.Collapsed;
        row.Expanded += (_, e) =>
        {
            if (e.Source == row)
            {
                project.Collapsed = false;
                QueueSave();
            }
        };
        row.Collapsed += (_, e) =>
        {
            if (e.Source == row)
            {
                project.Collapsed = true;
                QueueSave();
            }
        };
        return row;
    }

    private MenuItem BuildProjectColorSubmenu(ProjectState project, KanbanProjectOption option, KanbanProjectColor? customColor)
    {
        var sub = new MenuItem { Header = "Couleur des cartes" };
        sub.Items.Add(Ui.Item(
            "Automatique",
            () => _ = SetProjectCardColorAsync(project, option, null),
            isChecked: customColor is null));
        sub.Items.Add(new Separator());

        foreach (var color in KanbanProjectColorExtensions.AllColors)
        {
            var captured = color;
            var swatch = new Ellipse
            {
                Width = 10,
                Height = 10,
                Fill = Ui.Brush(captured.AccentBar(Ui.Theme.IsNight))
            };
            sub.Items.Add(Ui.Item(
                captured.DisplayName(),
                () => _ = SetProjectCardColorAsync(project, option, captured),
                icon: swatch,
                isChecked: customColor == captured));
        }

        return sub;
    }

    private async Task SetProjectCardColorAsync(ProjectState project, KanbanProjectOption option, KanbanProjectColor? color)
    {
        var key = KanbanProjectPaletteResolver.ProjectKey(option);
        string[] legacyKeys = [$"name:{project.Name.ToLowerInvariant()}", $"id:{project.Id.ToString("D").ToUpperInvariant()}"];

        try
        {
            if (project.Location.Kind == HostKind.Local)
            {
                kanbanStore.SetProjectColor(key, color, legacyKeys);
                cachedLocalKanbanBoard = kanbanStore.Load().Document;
            }
            else
            {
                var target = project.Location.Kind == HostKind.Wsl
                    ? KanbanMachineTarget.ForWsl(project.Location.Distribution!)
                    : KanbanMachineTarget.ForSsh(project.Location.Connection(state.Connections));

                await RemoteKanbanBridge.Shared.SetProjectColorAsync(target, key, color, legacyKeys);
                // Also mirror locally so local sidebar dots update immediately
                kanbanStore.SetProjectColor(key, color, legacyKeys);
                cachedLocalKanbanBoard = kanbanStore.Load().Document;
            }

            RenderSidebar();
            kanbanPanel?.RefreshMachinesAndReload();
        }
        catch (Exception ex)
        {
            Report(ex.GetBaseException().Message);
        }
    }

    private void ArchiveProject(ProjectState project)
    {
        project.ArchivedAt = DateTimeOffset.UtcNow;
        foreach (var session in state.Sessions.Where(s => s.ProjectId == project.Id))
        {
            foreach (var pane in session.Tabs.SelectMany(static t => t.Root.Panes()))
            {
                if (panes.TryGetValue(pane.Id, out var term))
                    term.Stop(preserveConversation: true);
            }
        }

        if (active?.ProjectId == project.Id)
            SelectDefaultSessionForActiveMachine();

        RenderRail();
        RenderSidebar();
        RenderAgentsPanel();
        archivedProjectsPanel?.Refresh();
        kanbanPanel?.RefreshMachinesAndReload();
        QueueSave();
    }

    private void RestoreArchivedProject(ProjectState project)
    {
        project.ArchivedAt = null;
        RenderRail();
        RenderSidebar();
        archivedProjectsPanel?.Refresh();
        kanbanPanel?.RefreshMachinesAndReload();
        QueueSave();
    }

    private TreeViewItem SessionRow(SessionState session)
    {
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Rename…", () => Rename("terminal", session.Name, name => session.Name = name)));
        menu.Items.Add(Ui.Item("Open in Window", () => OpenDetached(session)));
        menu.Items.Add(Ui.Item("Open in Explorer", () => RevealLocationInExplorer(session.Location, session)));
        if (session.Location.Kind == HostKind.Ssh)
            menu.Items.Add(Ui.Item("Reconnect", () => SelectSession(session)));
        menu.Items.Add(Ui.Item(session.Location.Kind == HostKind.Ssh ? "Disconnect" : "Stop Terminals", () =>
        {
            foreach (var pane in session.Tabs.SelectMany(static tab => tab.Root.Panes()))
            {
                if (panes.TryGetValue(pane.Id, out var terminal))
                    terminal.Stop();
            }
            RenderAgentsPanel();
        }));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Remove Terminal…", () => _ = RemoveSession(session)));

        var leadingSlot = new ContentControl { VerticalAlignment = VerticalAlignment.Center };
        var row = BuildSidebarTreeRow(
            label: session.Name,
            record: session,
            menu: menu,
            leadingVisual: leadingSlot,
            bold: false,
            actions: []);

        sidebarRows[session.Id] = row;
        UpdateSessionRow(session);
        return row;
    }

    private TreeViewItem BuildSidebarTreeRow(
        string label,
        object record,
        ContextMenu menu,
        FrameworkElement? leadingVisual,
        bool bold,
        (string Glyph, Action Action, string Title)[] actions)
    {
        var header = new DockPanel { LastChildFill = true, MinWidth = 148, Background = Brushes.Transparent };

        var actionPanel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed
        };

        foreach (var action in actions)
        {
            var captured = action;
            var btn = Ui.FlatButton(captured.Glyph, captured.Action, captured.Title);
            btn.Padding = new Thickness(5, 1, 5, 1);
            btn.MinHeight = 20;
            btn.FontSize = 11.5;
            btn.Margin = new Thickness(1, 0, 0, 0);
            actionPanel.Children.Add(btn);
        }

        var moreBtn = Ui.FlatButton("⋯", () => { }, "More actions");
        moreBtn.Padding = new Thickness(5, 1, 5, 1);
        moreBtn.MinHeight = 20;
        moreBtn.FontSize = 11.5;
        moreBtn.Margin = new Thickness(1, 0, 0, 0);
        moreBtn.Click += (_, e) =>
        {
            menu.PlacementTarget = moreBtn;
            menu.IsOpen = true;
            e.Handled = true;
        };
        actionPanel.Children.Add(moreBtn);

        DockPanel.SetDock(actionPanel, Dock.Right);
        header.Children.Add(actionPanel);

        if (leadingVisual is not null)
        {
            DockPanel.SetDock(leadingVisual, Dock.Left);
            header.Children.Add(leadingVisual);
        }

        var textBlock = new TextBlock
        {
            Name = "RowTitleText",
            Text = label,
            FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        textBlock.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);
        header.Children.Add(textBlock);

        header.MouseEnter += (_, _) => actionPanel.Visibility = Visibility.Visible;
        header.MouseLeave += (_, _) => actionPanel.Visibility = Visibility.Collapsed;

        var row = new TreeViewItem
        {
            Tag = record,
            Header = header,
            ContextMenu = menu,
            AllowDrop = true
        };

        header.PreviewMouseLeftButtonDown += (_, e) => dragOrigin = e.GetPosition(this);
        header.MouseMove += (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed) return;
            var point = e.GetPosition(this);
            if (Math.Abs(point.X - dragOrigin.X) < SystemParameters.MinimumHorizontalDragDistance &&
                Math.Abs(point.Y - dragOrigin.Y) < SystemParameters.MinimumVerticalDragDistance)
            {
                return;
            }
            DragDrop.DoDragDrop(row, new DataObject(typeof(SidebarDrag), new SidebarDrag(record)), DragDropEffects.Move);
        };
        row.Drop += (_, e) =>
        {
            if (e.Data.GetData(typeof(SidebarDrag)) is not SidebarDrag drag)
                return;
            if (MoveRecord(drag.Record, record, e.GetPosition(header).Y >= header.ActualHeight / 2))
            {
                e.Handled = true;
                e.Effects = DragDropEffects.Move;
            }
        };

        return row;
    }

    private sealed record SidebarDrag(object Record);

    private void DropAtRoot(object sender, DragEventArgs e)
    {
        if (e.Data.GetData(typeof(SidebarDrag)) is SidebarDrag drag && MoveRecord(drag.Record, null, false))
            e.Handled = true;
    }

    private bool MoveRecord(object record, object? target, bool after)
    {
        if (ReferenceEquals(record, target))
            return false;

        switch (record)
        {
            case SpaceState space when target is SpaceState to:
                Insert(state.Spaces, space, to, after);
                break;

            case ProjectState project when target is null or SpaceState or ProjectState:
                project.SpaceId = target switch
                {
                    SpaceState folder => folder.Id,
                    ProjectState to => to.SpaceId,
                    _ => null
                };
                Insert(state.Projects, project, target as ProjectState, after);
                break;

            case SessionState session:
                session.ProjectId = target switch
                {
                    ProjectState parent => parent.Id,
                    SessionState to => to.ProjectId,
                    _ => null
                };
                session.SpaceId = target switch
                {
                    SpaceState folder => folder.Id,
                    ProjectState parent => parent.SpaceId,
                    SessionState to => to.SpaceId,
                    _ => null
                };
                Insert(state.Sessions, session, target as SessionState, after);
                break;

            default:
                return false;
        }

        RenderSidebar();
        QueueSave();
        return true;
    }

    private static void Insert<T>(List<T> list, T item, T? next, bool after) where T : class
    {
        list.Remove(item);
        var index = next is null ? -1 : list.IndexOf(next);
        if (index < 0)
            list.Add(item);
        else
            list.Insert(index + (after ? 1 : 0), item);
    }

    private void UpdateSessionRow(SessionState session)
    {
        if (!sidebarRows.TryGetValue(session.Id, out var row) || row.Header is not DockPanel header)
            return;

        var textBlock = header.Children.OfType<TextBlock>().LastOrDefault();
        var leadingSlot = header.Children.OfType<ContentControl>().FirstOrDefault();
        if (textBlock is null)
            return;

        var livePanes = session.Tabs
            .SelectMany(static tab => tab.Root.Panes())
            .Select(pane => panes.GetValueOrDefault(pane.Id))
            .Where(static pane => pane is not null && pane.AgentKind.HasValue)
            .ToArray();

        if (leadingSlot is not null)
        {
            if (livePanes.FirstOrDefault() is { AgentKind: { } primaryAgent } primaryPane)
            {
                var statusColor = StatusColorRgb(primaryPane.ProgramState);
                var badge = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
                badge.Children.Add(Ui.AgentIcon(primaryAgent, 12, Ui.Brush(statusColor)));
                leadingSlot.Content = badge;
            }
            else if (session.Worktree is not null)
            {
                var wt = Ui.Label("⑂", size: 12, muted: true, mono: true);
                wt.Margin = new Thickness(0, 0, 5, 0);
                leadingSlot.Content = wt;
            }
            else
            {
                leadingSlot.Content = null;
            }
        }

        var wtPrefix = session.Worktree is not null && livePanes.Length > 0 ? "⑂ " : "";
        textBlock.Text = wtPrefix + (session.Conversation ?? session.Name);
        row.ToolTip = string.Join(
            "\n",
            new[]
            {
                $"{session.Location.Label(state.Connections)} · {session.Location.Directory}",
                session.Worktree?.Branch
            }.OfType<string>().Concat(livePanes.Select(static p => $"{p!.Agent} ({p.ProgramState.ToStatusLabel()})")));
    }

    private IEnumerable<SessionState> OrderedSessionsForMachine(Guid? connId, string? distro)
    {
        foreach (var project in state.Projects.Where(p => !p.IsArchived && p.SpaceId is null && BelongsToMachine(p.Location, connId, distro)))
        {
            foreach (var session in state.Sessions.Where(s => s.ProjectId == project.Id))
                yield return session;
        }

        foreach (var session in state.Sessions.Where(s => s.SpaceId is null && s.ProjectId is null && BelongsToMachine(s.Location, connId, distro)))
            yield return session;

        foreach (var space in state.Spaces.Where(s => BelongsToMachine(s, connId, distro)))
        {
            foreach (var project in state.Projects.Where(p => !p.IsArchived && p.SpaceId == space.Id))
            {
                foreach (var session in state.Sessions.Where(s => s.ProjectId == project.Id))
                    yield return session;
            }
            foreach (var session in state.Sessions.Where(s => s.SpaceId == space.Id && s.ProjectId is null))
                yield return session;
        }
    }

    // -------------------------------------------------------------------------
    // Persistent Bottom Running Agents Panel (SidebarAgentsPanel)
    // -------------------------------------------------------------------------

    private void BuildAgentsPanel()
    {
        agentsPanelBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        agentsPanelBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var dock = new DockPanel();
        var headerBorder = new Border
        {
            Height = 33,
            Padding = new Thickness(10, 4, 8, 4)
        };

        var headerRow = new DockPanel();
        agentsSortButton = Ui.FlatButton(
            Ui.StrokeIcon(ClockIconPath, 13.5),
            () =>
            {
                state.Preferences.SidebarAgentsSortRecent = !state.Preferences.SidebarAgentsSortRecent;
                RenderAgentsPanel();
                QueueSave();
            },
            "Toggle sort: Group by state / Sort by recent activity");
        agentsSortButton.Padding = new Thickness(5, 2, 5, 2);
        agentsSortButton.MinHeight = 22;
        DockPanel.SetDock(agentsSortButton, Dock.Right);
        headerRow.Children.Add(agentsSortButton);

        var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleStack.Children.Add(Ui.Label("Agents", size: 12, bold: true));

        var pill = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(6, 1, 6, 1),
            Margin = new Thickness(6, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = agentsCountBadge
        };
        pill.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
        agentsCountBadge.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        titleStack.Children.Add(pill);
        headerRow.Children.Add(titleStack);

        headerBorder.Child = headerRow;
        DockPanel.SetDock(headerBorder, Dock.Top);
        dock.Children.Add(headerBorder);

        agentsListScroll.Content = agentsListStack;
        dock.Children.Add(agentsListScroll);
        agentsPanelBorder.Child = dock;
    }

    private IReadOnlyList<LiveAgentEntry> BuildLiveAgentEntries()
    {
        var livePaneMap = new Dictionary<Guid, LivePaneAgentInfo>();
        foreach (var (paneId, pane) in panes)
        {
            if (pane.GetLiveAgentInfo() is { } info)
                livePaneMap[paneId] = info;
        }

        var liveChatMap = new Dictionary<Guid, LiveChatableAgentInfo>();
        foreach (var (tabId, chatPanel) in chatables)
            liveChatMap[tabId] = chatPanel.GetLiveAgentInfo();

        return SidebarAgentsAggregator.BuildEntries(state, livePaneMap, liveChatMap);
    }

    internal void RenderAgentsPanel()
    {
        var entries = BuildLiveAgentEntries();
        agentsCountBadge.Text = entries.Count.ToString(CultureInfo.InvariantCulture);

        if (agentsSortButton is not null)
        {
            Ui.SetButtonSelected(agentsSortButton, state.Preferences.SidebarAgentsSortRecent);
            agentsSortButton.Visibility = entries.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            agentsSortButton.ToolTip = state.Preferences.SidebarAgentsSortRecent
                ? "Sorted by recent activity (click to group by state)"
                : "Grouped by state (click to sort by recent activity)";
        }

        agentsListStack.Children.Clear();

        if (entries.Count == 0)
        {
            agentsSplitter.Visibility = Visibility.Collapsed;
            agentsListScroll.Visibility = Visibility.Collapsed;
            sidebarLayoutGrid.RowDefinitions[1].Height = new GridLength(0);
            sidebarLayoutGrid.RowDefinitions[2].Height = new GridLength(34);
            return;
        }

        agentsSplitter.Visibility = Visibility.Visible;
        agentsListScroll.Visibility = Visibility.Visible;
        sidebarLayoutGrid.RowDefinitions[1].Height = new GridLength(5);
        sidebarLayoutGrid.RowDefinitions[2].Height = new GridLength(Math.Clamp(state.Preferences.SidebarAgentsHeight, 90, 520));

        var now = DateTimeOffset.UtcNow;
        var shortcutOrder = SidebarAgentsAggregator.OrderedForShortcuts(entries, state.Preferences.SidebarAgentsSortRecent, collapsedAgentGroups);
        var shortcutMap = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var i = 0; i < shortcutOrder.Count; i++)
            shortcutMap[shortcutOrder[i].Key] = i + 1;

        if (state.Preferences.SidebarAgentsSortRecent)
        {
            foreach (var entry in SidebarAgentsAggregator.SortByRecentActivity(entries))
                agentsListStack.Children.Add(BuildAgentEntryRow(entry, now, shortcutMap.GetValueOrDefault(entry.Key)));
        }
        else
        {
            foreach (var section in SidebarAgentsAggregator.GroupByState(entries))
            {
                var capturedGroup = section.Group;
                var isCollapsed = collapsedAgentGroups.Contains(capturedGroup);

                var groupHeader = new DockPanel
                {
                    Margin = new Thickness(4, 5, 4, 2),
                    Cursor = Cursors.Hand,
                    Background = Brushes.Transparent
                };
                var chevron = Ui.Label(isCollapsed ? "▸ " : "▾ ", size: 10.5, muted: true, mono: true);
                groupHeader.Children.Add(chevron);
                groupHeader.Children.Add(Ui.Label($"{section.Title.ToUpperInvariant()} ({section.Entries.Count})", size: 10.5, muted: true, bold: true, mono: true));
                groupHeader.MouseLeftButtonUp += (_, e) =>
                {
                    if (!collapsedAgentGroups.Add(capturedGroup))
                        collapsedAgentGroups.Remove(capturedGroup);
                    RenderAgentsPanel();
                    e.Handled = true;
                };
                agentsListStack.Children.Add(groupHeader);

                if (!isCollapsed)
                {
                    foreach (var entry in section.Entries)
                        agentsListStack.Children.Add(BuildAgentEntryRow(entry, now, shortcutMap.GetValueOrDefault(entry.Key)));
                }
            }
        }
    }

    private FrameworkElement BuildAgentEntryRow(LiveAgentEntry entry, DateTimeOffset now, int shortcutIndex)
    {
        var isSelected = activeView == WorkspaceViewKind.Projects &&
                         active?.Id == entry.SessionId &&
                         ((entry.PaneId.HasValue && active.ActiveTab.ActivePane.Id == entry.PaneId.Value && active.FocusedDockTab == active.ActiveTab.Id) ||
                          (entry.ChatableTabId.HasValue && active.FocusedDockTab == entry.ChatableTabId.Value));

        var card = new Border
        {
            CornerRadius = new CornerRadius(5),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(7, 5, 7, 5),
            Margin = new Thickness(0, 1, 0, 2),
            Cursor = Cursors.Hand
        };
        if (isSelected)
        {
            card.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
            card.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        }
        else
        {
            card.Background = Brushes.Transparent;
            card.BorderBrush = Brushes.Transparent;
        }

        card.MouseEnter += (_, _) =>
        {
            if (!isSelected)
                card.SetResourceReference(Border.BackgroundProperty, Ui.KeyHover);
        };
        card.MouseLeave += (_, _) =>
        {
            if (!isSelected)
                card.Background = Brushes.Transparent;
        };

        var row = new DockPanel();

        var rightInfo = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 0, 0)
        };
        var elapsed = Ui.Label(SidebarAgentsAggregator.FormatElapsed(entry.ActivitySince, now), size: 10.5, muted: true, mono: true);
        rightInfo.Children.Add(elapsed);

        var dot = new Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = Ui.Brush(StatusColorRgb(entry.State)),
            Margin = new Thickness(6, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center
        };
        rightInfo.Children.Add(dot);
        DockPanel.SetDock(rightInfo, Dock.Right);
        row.Children.Add(rightInfo);

        var iconBox = Ui.AgentIcon(entry.Agent, 13);
        iconBox.Margin = new Thickness(0, 0, 7, 0);
        iconBox.VerticalAlignment = VerticalAlignment.Center;
        DockPanel.SetDock(iconBox, Dock.Left);
        row.Children.Add(iconBox);

        var textStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var mainLine = new TextBlock
        {
            Text = $"{entry.ProjectName} · {entry.ConversationTitle}",
            FontSize = 12,
            FontWeight = entry.State.IsWaiting() ? FontWeights.SemiBold : FontWeights.Normal,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        mainLine.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);
        textStack.Children.Add(mainLine);

        var subText = (entry.IsChatable ? "Chatable · " : "") + entry.State.ToStatusLabel();
        var subLine = Ui.Label(subText, size: 10.5, muted: true);
        subLine.TextTrimming = TextTrimming.CharacterEllipsis;
        if (entry.State is AgentProgramState.Approval or AgentProgramState.Error)
            subLine.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        textStack.Children.Add(subLine);

        row.Children.Add(textStack);
        card.Child = row;

        var tipHint = shortcutIndex is >= 1 and <= 9 ? $" (Ctrl+{shortcutIndex})" : "";
        card.ToolTip = $"{entry.Agent.ToDisplayName()} · {entry.ProjectName} · {entry.ConversationTitle}\n{subText}{tipHint}";

        card.MouseLeftButtonUp += (_, e) =>
        {
            JumpToAgent(entry);
            e.Handled = true;
        };

        return card;
    }

    private static uint StatusColorRgb(AgentProgramState state) => state switch
    {
        AgentProgramState.Approval or AgentProgramState.Error => Ui.Theme.Attention,
        AgentProgramState.Blocked or AgentProgramState.Done => 0xFFAF01u,
        AgentProgramState.Working => Ui.Theme.Accent,
        _ => Ui.Theme.Muted
    };

    private void JumpToAgent(LiveAgentEntry entry)
    {
        var session = state.Sessions.FirstOrDefault(s => s.Id == entry.SessionId);
        if (session is null)
            return;

        state.ActiveConnectionId = entry.ConnectionId;
        state.ActiveDistribution = entry.ConnectionId.HasValue ? null : entry.Distribution;
        activeView = WorkspaceViewKind.Projects;
        RenderRail();
        RenderSidebar();

        if (entry.PaneId is Guid paneId)
            SelectSession(session, paneId: paneId);
        else if (entry.ChatableTabId is Guid chatTabId)
            SelectSession(session, dockTabId: chatTabId);
        else
            SelectSession(session);

        RenderAgentsPanel();
    }

    // -------------------------------------------------------------------------
    // Space / Project / Worktree / Session Mutations
    // -------------------------------------------------------------------------

    private void NewSpaceForMachine(Guid? connectionId, string? distribution)
    {
        if (Ui.Ask(this, "New Space", "Space name") is not { } name)
            return;
        state.Spaces.Add(new SpaceState
        {
            Name = name,
            ConnectionId = connectionId,
            Distribution = connectionId.HasValue ? null : distribution
        });
        RenderSidebar();
        QueueSave();
    }

    private void RemoveSpace(SpaceState space)
    {
        foreach (var project in state.Projects.Where(p => p.SpaceId == space.Id))
            project.SpaceId = null;
        foreach (var session in state.Sessions.Where(s => s.SpaceId == space.Id))
            session.SpaceId = null;
        state.Spaces.Remove(space);
        RenderSidebar();
        QueueSave();
    }

    private void Rename(string kind, string current, Action<string> change)
    {
        if (Ui.Ask(this, $"Rename {kind}", "Name", current) is not { } name)
            return;
        change(name);
        RenderSidebar();
        RenderAgentsPanel();
        QueueSave();
    }

    private Task AddProject(
        Guid? space,
        bool create,
        Guid? preferredConnectionId = null,
        string? preferredDistribution = null)
    {
        var prefConn = preferredConnectionId ?? state.ActiveConnectionId;
        var prefDist = prefConn.HasValue ? null : (preferredDistribution ?? state.ActiveDistribution);

        if (new LocationDialog(this, state, create, terminal: false, prefConn, prefDist).Show() is not { } location)
            return Task.CompletedTask;

        AttachOrSelectProjectLocation(location, space);
        return Task.CompletedTask;
    }

    internal ProjectState AttachOrSelectProjectLocation(ExecutionLocation location, Guid? space = null, SessionState? bindLooseSession = null)
    {
        var comparison = location.UsesWindowsPaths ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var existing = state.Projects.FirstOrDefault(project =>
            project.Location.Kind == location.Kind &&
            string.Equals(project.Location.Distribution, location.Distribution, StringComparison.OrdinalIgnoreCase) &&
            project.Location.ConnectionId == location.ConnectionId &&
            project.Location.Directory.Equals(location.Directory, comparison));

        state.ActiveConnectionId = location.ConnectionId;
        state.ActiveDistribution = location.Kind == HostKind.Wsl ? location.Distribution : null;
        activeView = WorkspaceViewKind.Projects;

        if (existing is not null)
        {
            if (existing.IsArchived)
                existing.ArchivedAt = null;
            if (bindLooseSession is not null && bindLooseSession.ProjectId is null)
                bindLooseSession.ProjectId = existing.Id;

            RenderRail();
            RenderSidebar();
            if (bindLooseSession is not null)
                SelectSession(bindLooseSession);
            else if (state.Sessions.FirstOrDefault(s => s.ProjectId == existing.Id) is { } existingSession)
                SelectSession(existingSession);
            else
                AddSession(existing.Location, existing);
            QueueSave();
            return existing;
        }

        var project = new ProjectState
        {
            Name = location.Name.Length == 0 ? location.Directory : location.Name,
            Location = location,
            SpaceId = space
        };
        state.Projects.Add(project);

        if (bindLooseSession is not null && bindLooseSession.ProjectId is null)
        {
            bindLooseSession.ProjectId = project.Id;
            RenderRail();
            RenderSidebar();
            SelectSession(bindLooseSession);
            QueueSave();
            return project;
        }

        RenderRail();
        if (location.Kind == HostKind.Ssh)
        {
            RenderSidebar();
            QueueSave();
            _ = DiscoverRemote(project);
        }
        else
        {
            AddSession(location, project);
        }
        return project;
    }

    private Task ChooseTerminal(
        Guid? space = null,
        Guid? preferredConnectionId = null,
        string? preferredDistribution = null)
    {
        var prefConn = preferredConnectionId ?? state.ActiveConnectionId;
        var prefDist = prefConn.HasValue ? null : (preferredDistribution ?? state.ActiveDistribution);

        if (new LocationDialog(this, state, create: false, terminal: true, prefConn, prefDist).Show() is { } location)
            AddSession(location, space: space);
        return Task.CompletedTask;
    }

    private async Task AddWorktree(ProjectState project)
    {
        if (!changing.Add(project.Id))
            return;
        try
        {
            Report("Creating isolated Git worktree…");
            var id = Guid.NewGuid();
            var result = await WorktreeService.Create(project, id);
            AddSession(result.Location, project, worktree: result.Worktree, id: id);
            Report(result.Dirty ? "Worktree created from the last commit. Local changes remain in the source project." : null);
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
        finally
        {
            changing.Remove(project.Id);
        }
    }

    private async Task<bool> RemoveProject(ProjectState project, bool confirm = true)
    {
        if (confirm && !Ui.Confirm(this, Title, $"Remove '{project.Name}' from {AppChannel.Title}? Project files on disk are kept.", "Remove", destructive: true))
            return false;

        foreach (var session in state.Sessions.Where(s => s.ProjectId == project.Id).ToArray())
        {
            if (!await RemoveSession(session, confirm: false))
                return false;
        }

        state.Projects.Remove(project);
        RenderRail();
        RenderSidebar();
        RenderAgentsPanel();
        archivedProjectsPanel?.Refresh();
        QueueSave();
        return true;
    }

    private async Task<bool> RemoveSession(SessionState session, bool confirm = true)
    {
        if (confirm && !Ui.Confirm(this, Title, $"Remove session '{session.Name}'?", "Remove", destructive: true))
            return false;
        if (!changing.Add(session.Id))
            return false;

        ArchivedWorktree? archive = null;
        try
        {
            if (session.Worktree is not null)
            {
                var projName = state.Projects.FirstOrDefault(p => p.Id == session.ProjectId)?.Name ?? session.Name;
                archive = await WorktreeService.ArchivePlan(session, projName);
            }

            var ids = session.Tabs.SelectMany(static tab => tab.Root.Panes()).Select(static pane => pane.Id).ToArray();
            if (!await CloseRemote(session, ids))
                return false;
            if (!await RemoveRemoteCatalog(session))
                return false;

            StopPanes(session, ids, closeOwnedBrowsers: true);
            DisposeSessionTabs(session, detachRemoteChatableOnly: false);
            ExplorerRecovery.CleanSession(store.DirectoryPath, session.Id);

            state.Sessions.Remove(session);
            if (floating.TryGetValue(session.Id, out var window))
                window.Close();

            if (active == session)
                SelectDefaultSessionForActiveMachine();

            if (archive is not null)
            {
                state.Archives.Add(archive);
                Save();
                var updated = await WorktreeService.Move(archive);
                var idx = state.Archives.IndexOf(archive);
                if (idx >= 0)
                    state.Archives[idx] = updated;
            }
            return true;
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
            return !state.Sessions.Contains(session);
        }
        finally
        {
            changing.Remove(session.Id);
            RenderSidebar();
            RenderAgentsPanel();
            QueueSave();
        }
    }
}
