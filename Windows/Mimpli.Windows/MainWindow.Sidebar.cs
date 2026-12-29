using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Termiable.Core.Agents;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private Worktrees WorktreeService => new(state, store);
    private readonly HashSet<Guid> changing = [];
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
            return $"{state.ActiveDistribution} (WSL)";
        return "Ce PC";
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

        UpdateSidebarModeForView();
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
    // Column 1 Header & Machine-Scoped Project Tree
    // -------------------------------------------------------------------------

    private FrameworkElement BuildSidebarColumnHeader()
    {
        var plus = Ui.StrokeIcon(Icons.Plus, 13, thickness: 2.2);
        plus.Margin = new Thickness(0, 0, 8, 0);
        sidebarNewIcon.Content = plus;

        var label = new StackPanel { Orientation = Orientation.Horizontal };
        label.Children.Add(sidebarNewIcon);
        label.Children.Add(new TextBlock { Text = "Nouvelle session", VerticalAlignment = VerticalAlignment.Center });

        Button Half(object content, Action click, string tooltip)
        {
            var button = new Button
            {
                Content = content,
                Style = Ui.ShellStyle("Pill"),
                Height = double.NaN,
                FontSize = 12.5,
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                ToolTip = tooltip
            };
            button.Click += (_, _) => click();
            return button;
        }

        var create = Half(label, NewTerminal, "Ouvrir un terminal dans le projet courant");
        create.HorizontalContentAlignment = HorizontalAlignment.Left;
        create.Padding = new Thickness(10, 0, 8, 0);
        Button? more = null;
        var chevron = Ui.StrokeIcon(Icons.ChevronDown, 12);
        chevron.Opacity = 0.7;
        more = Half(chevron, () => ShowNewMenu(more!), "Autres créations");
        AutomationProperties.SetName(more, "Autres créations");
        more.Width = 25;
        more.Padding = new Thickness(0);

        var divider = new Border { Width = 1 };
        divider.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
        DockPanel.SetDock(more, Dock.Right);
        DockPanel.SetDock(divider, Dock.Right);
        var row = new DockPanel();
        row.Children.Add(more);
        row.Children.Add(divider);
        row.Children.Add(create);

        var frameBorder = new Border
        {
            Height = 31,
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(1),
            Margin = new Thickness(12, 10, 12, 6),
            Child = row
        };
        frameBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
        frameBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        sidebarHeader = frameBorder;
        DockPanel.SetDock(frameBorder, Dock.Top);
        return frameBorder;
    }

    private void ShowNewMenu(FrameworkElement target)
    {
        var items = new List<object>
        {
            Ui.Item("Nouveau terminal", NewHomeTerminal, "Ctrl+T"),
            Ui.Item("Terminal dans un dossier…", () => _ = ChooseTerminal())
        };
        if (state.ActiveConnectionId is null && string.IsNullOrWhiteSpace(state.ActiveDistribution))
        {
            foreach (var distro in GetKnownWslDistributions())
                items.Add(Ui.Item($"Terminal {distro}", () => NewWslTerminal(distro)));
        }
        items.Add(new Separator());
        items.Add(Ui.Item("Nouveau projet…", () => _ = AddProject(null, create: true)));
        items.Add(Ui.Item("Ouvrir un dossier…", () => _ = AddProject(null, create: false)));
        items.Add(Ui.Item("Nouvel espace…", () => NewSpaceForMachine(state.ActiveConnectionId, state.ActiveDistribution)));
        Ui.Menu(target, [.. items]);
    }

    private void RenderSidebar()
    {
        NormalizeActiveMachineScope();
        // The tree hands its Foreground to the mark of the current session.
        var accent = Ui.Brush(ActiveMachineAccentRgb());
        sidebar.Foreground = accent;
        sidebarNewIcon.Foreground = accent;

        updatingSidebar = true;
        sidebar.Items.Clear();
        sidebarRows.Clear();
        sidebar.AllowDrop = true;
        sidebar.Drop -= DropAtRoot;
        sidebar.Drop += DropAtRoot;

        var connId = state.ActiveConnectionId;
        var distro = state.ActiveDistribution;

        foreach (var project in state.Projects.Where(p => !p.IsArchived && p.SpaceId is null && BelongsToMachine(p.Location, connId, distro)))
            sidebar.Items.Add(ProjectRow(project, depth: 0));

        foreach (var session in state.Sessions.Where(s => s.SpaceId is null && s.ProjectId is null && BelongsToMachine(s.Location, connId, distro)))
            sidebar.Items.Add(SessionRow(session, depth: 0));

        foreach (var space in state.Spaces.Where(s => BelongsToMachine(s, connId, distro)))
        {
            var captured = space;
            var menu = new ContextMenu();
            menu.Items.Add(Ui.Item("Nouveau terminal…", () => _ = ChooseTerminal(captured.Id)));
            menu.Items.Add(Ui.Item("Nouveau projet…", () => _ = AddProject(captured.Id, create: true)));
            menu.Items.Add(Ui.Item("Ouvrir un dossier…", () => _ = AddProject(captured.Id, create: false)));
            menu.Items.Add(new Separator());
            menu.Items.Add(Ui.Item("Renommer…", () => Rename("l’espace", captured.Name, name => captured.Name = name)));
            menu.Items.Add(Ui.Item("Retirer l’espace", () => RemoveSpace(captured)));

            var row = BuildSidebarTreeRow(
                label: captured.Name,
                record: captured,
                menu: menu,
                kind: SidebarRowKind.Space,
                depth: 0,
                actions: [(Icons.Plus, () => _ = AddProject(captured.Id, create: false), "Ajouter un projet à l’espace")]);

            foreach (var project in state.Projects.Where(p => !p.IsArchived && p.SpaceId == captured.Id))
                row.Items.Add(ProjectRow(project, depth: 1));

            foreach (var session in state.Sessions.Where(s => s.SpaceId == captured.Id && s.ProjectId is null))
                row.Items.Add(SessionRow(session, depth: 1));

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
        MarkCurrentSession();
    }

    /// <summary>
    /// Highlights the session on screen. Kept apart from the tree selection, which also follows
    /// the keyboard onto projects and spaces.
    /// </summary>
    private void MarkCurrentSession()
    {
        foreach (var (id, row) in sidebarRows)
        {
            var current = activeView == WorkspaceViewKind.Projects && active?.Id == id;
            AutomationProperties.SetItemStatus(row, current ? Ui.CurrentRowStatus : "");
        }
    }

    private TreeViewItem ProjectRow(ProjectState project, int depth)
    {
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Nouveau terminal", () => AddSession(project.Location, project)));
        menu.Items.Add(Ui.Item("Nouveau Chatable", () =>
        {
            var session = state.Sessions.FirstOrDefault(s => s.ProjectId == project.Id)
                          ?? AddSession(project.Location, project);
            SelectSession(session);
            OpenChatable(session, null, directory: project.Location.Directory);
        }));
        menu.Items.Add(Ui.Item("Nouveau worktree", () => _ = AddWorktree(project)));
        menu.Items.Add(Ui.Item("Afficher dans l’Explorateur", () => RevealLocationInExplorer(project.Location)));
        if (project.Location.Kind == HostKind.Ssh)
            menu.Items.Add(Ui.Item("Actualiser les sessions distantes", () => _ = DiscoverRemote(project)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Renommer…", () => Rename("le projet", project.Name, name => project.Name = name)));
        menu.Items.Add(Ui.Item("Archiver le projet", () => ArchiveProject(project)));
        menu.Items.Add(Ui.Item("Retirer le projet…", () => _ = RemoveProject(project)));

        var row = BuildSidebarTreeRow(
            label: project.Name,
            record: project,
            menu: menu,
            kind: SidebarRowKind.Project,
            depth: depth,
            actions:
            [
                (Icons.Branch, () => _ = AddWorktree(project), "Nouveau worktree Git"),
                (Icons.Plus, () => AddSession(project.Location, project), "Nouveau terminal")
            ]);

        row.ToolTip = $"{project.Location.Label(state.Connections)} · {project.Location.Directory}";
        foreach (var session in state.Sessions.Where(s => s.ProjectId == project.Id))
            row.Items.Add(SessionRow(session, depth));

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
        QueueSave();
    }

    private void RestoreArchivedProject(ProjectState project)
    {
        project.ArchivedAt = null;
        RenderRail();
        RenderSidebar();
        archivedProjectsPanel?.Refresh();
        QueueSave();
    }

    private TreeViewItem SessionRow(SessionState session, int depth)
    {
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Renommer…", () => Rename("la session", session.Name, name => session.Name = name)));
        menu.Items.Add(Ui.Item("Ouvrir dans une fenêtre", () => OpenDetached(session)));
        menu.Items.Add(Ui.Item("Afficher dans l’Explorateur", () => RevealLocationInExplorer(session.Location, session)));
        if (session.Location.Kind == HostKind.Ssh)
            menu.Items.Add(Ui.Item("Reconnecter", () => SelectSession(session)));
        menu.Items.Add(Ui.Item(session.Location.Kind == HostKind.Ssh ? "Déconnecter" : "Arrêter les terminaux", () =>
        {
            foreach (var pane in session.Tabs.SelectMany(static tab => tab.Root.Panes()))
            {
                if (panes.TryGetValue(pane.Id, out var terminal))
                    terminal.Stop();
            }
            RenderAgentsPanel();
        }));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Retirer la session…", () => _ = RemoveSession(session)));

        var row = BuildSidebarTreeRow(
            label: session.Name,
            record: session,
            menu: menu,
            kind: SidebarRowKind.Session,
            depth: depth,
            actions: []);

        sidebarRows[session.Id] = row;
        UpdateSessionRow(session);
        return row;
    }

    private enum SidebarRowKind
    {
        Space,
        Project,
        Session
    }

    /// <summary>One line of the tree: a 16 px slot (chevron or agent), the name, actions on hover.</summary>
    private sealed class SidebarRowHeader : DockPanel
    {
        internal ContentControl Slot { get; } = new()
        {
            Width = 16,
            Focusable = false,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center
        };

        internal TextBlock Title { get; } = Ui.Label("");
    }

    private TreeViewItem BuildSidebarTreeRow(
        string label,
        object record,
        ContextMenu menu,
        SidebarRowKind kind,
        int depth,
        (string Icon, Action Action, string Title)[] actions)
    {
        var header = new SidebarRowHeader { LastChildFill = true, Background = Brushes.Transparent };

        var actionPanel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(4, 0, 4, 0),
            Visibility = Visibility.Collapsed
        };
        foreach (var (icon, action, title) in actions)
            actionPanel.Children.Add(Ui.IconButton(icon, action, title, iconSize: 12, size: 20));

        Button? more = null;
        more = Ui.IconButton(DotsIcon(12), () =>
        {
            menu.PlacementTarget = more;
            menu.Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom;
            menu.IsOpen = true;
        }, "Autres actions", size: 20);
        actionPanel.Children.Add(more);
        DockPanel.SetDock(actionPanel, Dock.Right);
        header.Children.Add(actionPanel);
        header.Children.Add(header.Slot);

        header.Title.Text = label;
        header.Title.TextTrimming = TextTrimming.CharacterEllipsis;
        if (kind != SidebarRowKind.Session)
            header.Title.FontWeight = FontWeights.SemiBold;
        if (kind == SidebarRowKind.Space)
            header.Title.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        header.Children.Add(header.Title);

        header.MouseEnter += (_, _) => actionPanel.Visibility = Visibility.Visible;
        header.MouseLeave += (_, _) => actionPanel.Visibility = Visibility.Collapsed;

        var row = new TreeViewItem
        {
            Tag = record,
            Header = header,
            ContextMenu = menu,
            AllowDrop = true,
            Style = Ui.ShellStyle("SidebarItem"),
            Padding = new Thickness(8 + 12 * depth, 0, 0, 0)
        };
        AutomationProperties.SetName(row, label);

        if (kind != SidebarRowKind.Session)
        {
            var turn = new RotateTransform(0, 5.5, 5.5);
            var chevron = Ui.StrokeIcon(Icons.ChevronRight, 11, Ui.Brush(Ui.Theme.Muted), thickness: 2);
            chevron.HorizontalAlignment = HorizontalAlignment.Left;
            chevron.RenderTransform = turn;
            row.Expanded += (_, e) => { if (e.Source == row) turn.Angle = 90; };
            row.Collapsed += (_, e) => { if (e.Source == row) turn.Angle = 0; };
            row.Loaded += (_, _) =>
            {
                turn.Angle = row.IsExpanded ? 90 : 0;
                header.Slot.Content = row.HasItems ? chevron : null;
            };
        }

        // A click anywhere on a project or a space folds it; a session opens.
        var pressed = false;
        header.MouseLeftButtonDown += (_, e) =>
        {
            pressed = true;
            if (kind != SidebarRowKind.Session)
                e.Handled = true;
        };
        header.MouseLeftButtonUp += (_, _) =>
        {
            if (!pressed)
                return;
            pressed = false;
            if (kind != SidebarRowKind.Session)
                row.IsExpanded = !row.IsExpanded;
            else if (record is SessionState session && (activeView != WorkspaceViewKind.Projects || active != session))
                SelectSession(session);
        };

        header.PreviewMouseLeftButtonDown += (_, e) => dragOrigin = e.GetPosition(this);
        header.MouseMove += (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed || !pressed) return;
            var point = e.GetPosition(this);
            if (Math.Abs(point.X - dragOrigin.X) < SystemParameters.MinimumHorizontalDragDistance &&
                Math.Abs(point.Y - dragOrigin.Y) < SystemParameters.MinimumVerticalDragDistance)
            {
                return;
            }
            pressed = false;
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
        if (!sidebarRows.TryGetValue(session.Id, out var row) || row.Header is not SidebarRowHeader header)
            return;

        var livePanes = session.Tabs
            .SelectMany(static tab => tab.Root.Panes())
            .Select(pane => panes.GetValueOrDefault(pane.Id))
            .Where(static pane => pane is not null && pane.AgentKind.HasValue)
            .ToArray();

        if (livePanes.FirstOrDefault() is { AgentKind: { } primaryAgent } primaryPane)
        {
            var ink = Ui.SignFor(primaryPane.ProgramState) switch
            {
                ActivitySign.Waiting => Ui.Theme.Attention,
                ActivitySign.Working => Ui.Theme.Text,
                _ => Ui.Theme.Muted
            };
            header.Slot.Content = LeadingIcon(Ui.AgentIcon(primaryAgent, 11, Ui.Brush(ink)));
        }
        else if (session.Worktree is not null)
        {
            header.Slot.Content = LeadingIcon(Ui.StrokeIcon(Icons.Branch, 12, Ui.Brush(Ui.Theme.Muted), thickness: 2));
        }
        else
        {
            header.Slot.Content = null;
        }

        var title = session.Conversation ?? session.Name;
        header.Title.Text = title;
        AutomationProperties.SetName(row, title);
        row.ToolTip = string.Join(
            "\n",
            new[]
            {
                $"{session.Location.Label(state.Connections)} · {session.Location.Directory}",
                session.Worktree?.Branch
            }.OfType<string>().Concat(livePanes.Select(static p => $"{p!.Agent} ({p.ProgramState.ToStatusLabel()})")));
    }

    private static FrameworkElement LeadingIcon(FrameworkElement icon)
    {
        icon.HorizontalAlignment = HorizontalAlignment.Left;
        return icon;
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
    // Space / Project / Worktree / Session Mutations
    // -------------------------------------------------------------------------

    private void NewSpaceForMachine(Guid? connectionId, string? distribution)
    {
        if (Ui.Ask(this, "Nouvel espace", "Nom de l’espace") is not { } name)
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
        if (Ui.Ask(this, $"Renommer {kind}", "Nom", current) is not { } name)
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
            Report("Création du worktree Git…");
            var id = Guid.NewGuid();
            var result = await WorktreeService.Create(project, id);
            AddSession(result.Location, project, worktree: result.Worktree, id: id);
            Report(result.Dirty ? "Le worktree part du dernier commit. Les modifications locales restent dans le projet d’origine." : null);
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
        if (confirm && !Ui.Confirm(this, Title, $"Retirer « {project.Name} » de {AppChannel.Title} ? Les fichiers du projet restent sur le disque.", "Retirer", destructive: true))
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
        if (confirm && !Ui.Confirm(this, Title, $"Retirer la session « {session.Name} » ?", "Retirer", destructive: true))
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
