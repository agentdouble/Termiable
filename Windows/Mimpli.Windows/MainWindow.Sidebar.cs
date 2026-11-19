using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private Worktrees WorktreeService => new(state, store);
    private readonly HashSet<Guid> changing = [];
    private Point dragOrigin;

    private void RenderSidebar()
    {
        updatingSidebar = true;
        sidebar.Items.Clear();
        sidebarRows.Clear();
        sidebar.AllowDrop = true;
        sidebar.Drop -= DropAtRoot;
        sidebar.Drop += DropAtRoot;
        foreach (var project in state.Projects.Where(project => project.SpaceId is null))
            sidebar.Items.Add(ProjectRow(project));
        foreach (var session in state.Sessions.Where(session => session.SpaceId is null && session.ProjectId is null))
            sidebar.Items.Add(SessionRow(session));
        foreach (var space in state.Spaces)
        {
            var menu = new ContextMenu();
            menu.Items.Add(Ui.Item("Rename…", () => Rename("space", space.Name, name => space.Name = name)));
            menu.Items.Add(Ui.Item("New project…", () => _ = AddProject(space.Id, true)));
            menu.Items.Add(Ui.Item("Existing folder…", () => _ = AddProject(space.Id, false)));
            menu.Items.Add(Ui.Item("New terminal…", () => _ = ChooseTerminal(space.Id)));
            menu.Items.Add(Ui.Item("Remove space", () => RemoveSpace(space)));
            var row = Row(space.Name, space, menu, ("+", () => _ = AddProject(space.Id, false), "Open project in space"));
            foreach (var project in state.Projects.Where(project => project.SpaceId == space.Id))
                row.Items.Add(ProjectRow(project));
            foreach (var session in state.Sessions.Where(session => session.SpaceId == space.Id && session.ProjectId is null))
                row.Items.Add(SessionRow(session));
            row.IsExpanded = !space.Collapsed;
            row.Expanded += (_, e) => { if (e.Source == row) { space.Collapsed = false; QueueSave(); } };
            row.Collapsed += (_, e) =>
            {
                if (e.Source != row) return;
                space.Collapsed = true;
                foreach (var project in state.Projects.Where(project => project.SpaceId == space.Id))
                    project.Collapsed = true;
                foreach (var child in row.Items.OfType<TreeViewItem>().Where(item => item.Tag is ProjectState))
                    child.IsExpanded = false;
                QueueSave();
            };
            sidebar.Items.Add(row);
        }
        if (state.SelectedSession is Guid selected && sidebarRows.TryGetValue(selected, out var item))
            item.IsSelected = true;
        updatingSidebar = false;
    }

    private TreeViewItem ProjectRow(ProjectState project)
    {
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("New terminal", () => AddSession(project.Location, project)));
        menu.Items.Add(Ui.Item("New worktree", () => _ = AddWorktree(project)));
        if (project.Location.Kind == HostKind.Ssh)
            menu.Items.Add(Ui.Item("Refresh Remote Sessions", () => _ = DiscoverRemote(project)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Rename…", () => Rename("project", project.Name, name => project.Name = name)));
        menu.Items.Add(Ui.Item("Remove project…", () => _ = RemoveProject(project)));
        var row = Row(project.Name, project, menu, ("⑂", () => _ = AddWorktree(project), "New Git worktree"),
            ("+", () => AddSession(project.Location, project), "New terminal"));
        row.ToolTip = $"{project.Location.Label(state.Connections)} · {project.Location.Directory}";
        foreach (var session in state.Sessions.Where(session => session.ProjectId == project.Id))
            row.Items.Add(SessionRow(session));
        row.IsExpanded = !project.Collapsed;
        row.Expanded += (_, e) => { if (e.Source == row) { project.Collapsed = false; QueueSave(); } };
        row.Collapsed += (_, e) => { if (e.Source == row) { project.Collapsed = true; QueueSave(); } };
        return row;
    }

    private TreeViewItem SessionRow(SessionState session)
    {
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Rename…", () => Rename("terminal", session.Name, name => session.Name = name)));
        menu.Items.Add(Ui.Item("Open in window", () => OpenDetached(session)));
        if (session.Location.Kind == HostKind.Ssh)
            menu.Items.Add(Ui.Item("Reconnect", () => SelectSession(session)));
        menu.Items.Add(Ui.Item(session.Location.Kind == HostKind.Ssh ? "Disconnect" : "Stop terminals", () =>
        {
            foreach (var pane in session.Tabs.SelectMany(tab => tab.Root.Panes()))
                if (panes.TryGetValue(pane.Id, out var terminal)) terminal.Stop();
        }));
        menu.Items.Add(Ui.Item("Remove terminal…", () => _ = RemoveSession(session)));
        var row = Row(session.Name, session, menu);
        sidebarRows[session.Id] = row;
        UpdateSessionRow(session);
        return row;
    }

    private TreeViewItem Row(string name, object record, ContextMenu menu, params (string Glyph, Action Action, string Title)[] actions)
    {
        var header = new DockPanel { LastChildFill = true, MinWidth = 140 };
        foreach (var action in actions.Reverse())
        {
            var button = Ui.Button(action.Glyph, action.Action, action.Title);
            button.Padding = new Thickness(5, 0, 5, 0);
            button.MinHeight = 19;
            button.Margin = new Thickness(1, 0, 0, 0);
            DockPanel.SetDock(button, Dock.Right);
            header.Children.Add(button);
        }
        header.Children.Add(new TextBlock { Text = name, VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis });
        var row = new TreeViewItem { Tag = record, Header = header, ContextMenu = menu, AllowDrop = true, Foreground = Foreground };
        header.PreviewMouseLeftButtonDown += (_, e) => dragOrigin = e.GetPosition(this);
        header.MouseMove += (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed) return;
            var point = e.GetPosition(this);
            if (Math.Abs(point.X - dragOrigin.X) < SystemParameters.MinimumHorizontalDragDistance &&
                Math.Abs(point.Y - dragOrigin.Y) < SystemParameters.MinimumVerticalDragDistance) return;
            DragDrop.DoDragDrop(row, new DataObject(typeof(SidebarDrag), new SidebarDrag(record)), DragDropEffects.Move);
        };
        row.Drop += (_, e) =>
        {
            if (e.Data.GetData(typeof(SidebarDrag)) is not SidebarDrag drag) return;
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
        if (ReferenceEquals(record, target)) return false;
        switch (record)
        {
            case SpaceState space when target is SpaceState to:
                Insert(state.Spaces, space, to, after);
                break;
            case ProjectState project when target is null or SpaceState or ProjectState:
                project.SpaceId = target switch { SpaceState folder => folder.Id, ProjectState to => to.SpaceId, _ => null };
                Insert(state.Projects, project, target as ProjectState, after);
                break;
            case SessionState session:
                session.ProjectId = target switch { ProjectState parent => parent.Id, SessionState to => to.ProjectId, _ => null };
                session.SpaceId = target switch { SpaceState folder => folder.Id, ProjectState parent => parent.SpaceId,
                    SessionState to => to.SpaceId, _ => null };
                Insert(state.Sessions, session, target as SessionState, after);
                break;
            default: return false;
        }
        RenderSidebar();
        QueueSave();
        return true;
    }

    private static void Insert<T>(List<T> list, T item, T? next, bool after) where T : class
    {
        list.Remove(item);
        var index = next is null ? -1 : list.IndexOf(next);
        if (index < 0) list.Add(item);
        else list.Insert(index + (after ? 1 : 0), item);
    }

    private void UpdateSessionRow(SessionState session)
    {
        if (!sidebarRows.TryGetValue(session.Id, out var row) ||
            (row.Header as DockPanel)?.Children.OfType<TextBlock>().LastOrDefault() is not { } text) return;
        var agents = session.Tabs.SelectMany(tab => tab.Root.Panes()).Select(pane => panes.GetValueOrDefault(pane.Id))
            .Where(pane => pane is not null && pane.Agent.Length > 0).ToArray();
        var symbols = string.Concat(agents.Select(pane => pane!.AgentState switch
        {
            "working" => "◌ ", "blocked" or "done" => "? ", "error" => "! " , _ => "• "
        }));
        text.Text = (session.Worktree is null ? "" : "⑂ ") + symbols + (session.Conversation ?? session.Name);
        row.ToolTip = string.Join("\n", new[] { session.Location.Label(state.Connections) + " · " + session.Location.Directory,
            session.Worktree?.Branch }.OfType<string>().Concat(agents.Select(pane => pane!.Agent)));
    }

    private IEnumerable<SessionState> OrderedSessions()
    {
        foreach (var spaceId in new Guid?[] { null }.Concat(state.Spaces.Select(space => (Guid?)space.Id)))
        {
            foreach (var project in state.Projects.Where(project => project.SpaceId == spaceId))
                foreach (var session in state.Sessions.Where(session => session.ProjectId == project.Id))
                    yield return session;
            foreach (var session in state.Sessions.Where(session => session.SpaceId == spaceId && session.ProjectId is null))
                yield return session;
        }
    }

    private void NewSpace()
    {
        if (Ui.Ask(this, "New space", "Name") is not { } name) return;
        state.Spaces.Add(new() { Name = name });
        RenderSidebar();
        QueueSave();
    }

    private void RemoveSpace(SpaceState space)
    {
        foreach (var project in state.Projects.Where(project => project.SpaceId == space.Id)) project.SpaceId = null;
        foreach (var session in state.Sessions.Where(session => session.SpaceId == space.Id)) session.SpaceId = null;
        state.Spaces.Remove(space);
        RenderSidebar();
        QueueSave();
    }

    private void Rename(string kind, string current, Action<string> change)
    {
        if (Ui.Ask(this, $"Rename {kind}", "Name", current) is not { } name) return;
        change(name);
        RenderSidebar();
        QueueSave();
    }

    private Task AddProject(Guid? space, bool create)
    {
        if (new LocationDialog(this, state, create).Show() is not { } location) return Task.CompletedTask;
        var comparison = location.Kind == HostKind.Windows ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var existing = state.Projects.FirstOrDefault(project => project.Location.Kind == location.Kind &&
            project.Location.Distribution == location.Distribution && project.Location.ConnectionId == location.ConnectionId &&
            project.Location.Directory.Equals(location.Directory, comparison));
        if (existing is not null)
        {
            if (state.Sessions.FirstOrDefault(session => session.ProjectId == existing.Id) is { } session) SelectSession(session);
            else AddSession(existing.Location, existing);
            return Task.CompletedTask;
        }
        var project = new ProjectState { Name = location.Name.Length == 0 ? location.Directory : location.Name,
            Location = location, SpaceId = space };
        state.Projects.Add(project);
        if (location.Kind == HostKind.Ssh)
        {
            RenderSidebar();
            QueueSave();
            _ = DiscoverRemote(project);
        }
        else AddSession(location, project);
        return Task.CompletedTask;
    }

    private Task ChooseTerminal(Guid? space = null)
    {
        if (new LocationDialog(this, state, terminal: true).Show() is { } location) AddSession(location, space: space);
        return Task.CompletedTask;
    }

    private async Task AddWorktree(ProjectState project)
    {
        if (!changing.Add(project.Id)) return;
        try
        {
            Report("Creating worktree…");
            var id = Guid.NewGuid();
            var result = await WorktreeService.Create(project, id);
            AddSession(result.Location, project, worktree: result.Worktree, id: id);
            Report(result.Dirty ? "Worktree created from the last commit. Local changes remain in the source project." : null);
        }
        catch (Exception error) { Report(error.GetBaseException().Message); }
        finally { changing.Remove(project.Id); }
    }

    private async Task<bool> RemoveProject(ProjectState project, bool confirm = true)
    {
        if (confirm && MessageBox.Show(this, $"Remove {project.Name} from Mimpli?", Title, MessageBoxButton.YesNo) != MessageBoxResult.Yes)
            return false;
        foreach (var session in state.Sessions.Where(session => session.ProjectId == project.Id).ToArray())
            if (!await RemoveSession(session, false)) return false;
        state.Projects.Remove(project);
        RenderSidebar();
        QueueSave();
        return true;
    }

    private async Task<bool> RemoveSession(SessionState session, bool confirm = true)
    {
        if (confirm && MessageBox.Show(this, $"Remove {session.Name}?", Title, MessageBoxButton.YesNo) != MessageBoxResult.Yes)
            return false;
        if (!changing.Add(session.Id)) return false;
        ArchivedWorktree? archive = null;
        try
        {
            if (session.Worktree is not null)
                archive = await WorktreeService.ArchivePlan(session,
                    state.Projects.FirstOrDefault(project => project.Id == session.ProjectId)?.Name ?? session.Name);
            var ids = session.Tabs.SelectMany(tab => tab.Root.Panes()).Select(pane => pane.Id).ToArray();
            if (!await CloseRemote(session, ids)) return false;
            if (!await RemoveRemoteCatalog(session)) return false;
            StopPanes(ids);
            DisposeSessionTabs(session);
            state.Sessions.Remove(session);
            if (floating.TryGetValue(session.Id, out var window)) window.Close();
            if (active == session)
            {
                active = null;
                state.SelectedSession = null;
                Welcome();
            }
            if (archive is not null)
            {
                state.Archives.Add(archive);
                Save();
                var updated = await WorktreeService.Move(archive);
                state.Archives[state.Archives.IndexOf(archive)] = updated;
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
            QueueSave();
        }
    }
}
