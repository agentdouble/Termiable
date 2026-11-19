using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Threading;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private void NewTerminal()
    {
        var project = state.Projects.FirstOrDefault(candidate => candidate.Id == active?.ProjectId);
        AddSession(project?.Location ?? active?.Location ?? ExecutionLocation.Home, project, active?.SpaceId);
    }

    private SessionState AddSession(ExecutionLocation location, ProjectState? project = null, Guid? space = null,
        IsolatedWorktree? worktree = null, Guid? id = null, string? requestedName = null)
    {
        var name = project is null ? "Terminal" :
            $"{project.Name} {state.Sessions.Count(session => session.ProjectId == project.Id) + 1}";
        var model = new SessionState { Id = id ?? Guid.NewGuid(), Name = requestedName ?? name, Location = location,
            ProjectId = project?.Id, SpaceId = project?.SpaceId ?? space, Worktree = worktree,
            RemoteProjectPath = location.Kind == HostKind.Ssh ? project?.Location.Directory ?? location.Directory : null };
        state.Sessions.Add(model);
        if (project is not null) project.Collapsed = false;
        var parent = state.Spaces.FirstOrDefault(candidate => candidate.Id == model.SpaceId);
        if (parent is not null) parent.Collapsed = false;
        RenderSidebar();
        SelectSession(model);
        return model;
    }

    private void RenderSession()
    {
        if (active is not { } session) return;
        var focused = Keyboard.FocusedElement as UIElement;
        ParkBrowsers(body);
        body.Content = BuildDock(session, DockLayout.Ensure(session));
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (focused?.IsVisible == true && IsActive && focused.IsDescendantOf(body)) focused.Focus();
        }, DispatcherPriority.Loaded);
    }

    private FrameworkElement BuildPane(SessionState session, TerminalTabState tab, PaneNode node)
    {
        if (node.Pane is { } model)
        {
            var terminal = Pane(session, tab, model);
            Detach(terminal.View);
            var border = new Border { Margin = new Thickness(2), CornerRadius = new CornerRadius(4),
                Background = Ui.Brush(state.Preferences.Dark ? 0x151d2au : 0xf8f2e7u), Child = terminal.View };
            return border;
        }
        if (node.Split is not { } split) return new Border();
        return BuildSplit(split.Vertical, split.Fraction, BuildPane(session, tab, split.First),
            BuildPane(session, tab, split.Second), fraction => { split.Fraction = fraction; QueueSave(); });
    }

    private static Grid BuildSplit(bool vertical, double fraction, UIElement first, UIElement second, Action<double> changed)
    {
        var grid = new Grid();
        var weight = Math.Clamp(fraction, 0.05, 0.95);
        GridLength A() => new(weight, GridUnitType.Star);
        GridLength B() => new(1 - weight, GridUnitType.Star);
        var splitter = new GridSplitter { Background = System.Windows.Media.Brushes.Transparent, ShowsPreview = true,
            HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch,
            ResizeBehavior = GridResizeBehavior.PreviousAndNext };
        if (vertical)
        {
            grid.RowDefinitions.Add(new() { Height = A(), MinHeight = 45 });
            grid.RowDefinitions.Add(new() { Height = new GridLength(6) });
            grid.RowDefinitions.Add(new() { Height = B(), MinHeight = 45 });
            splitter.ResizeDirection = GridResizeDirection.Rows;
            Grid.SetRow(splitter, 1);
            Grid.SetRow(second, 2);
        }
        else
        {
            grid.ColumnDefinitions.Add(new() { Width = A(), MinWidth = 60 });
            grid.ColumnDefinitions.Add(new() { Width = new GridLength(6) });
            grid.ColumnDefinitions.Add(new() { Width = B(), MinWidth = 60 });
            splitter.ResizeDirection = GridResizeDirection.Columns;
            Grid.SetColumn(splitter, 1);
            Grid.SetColumn(second, 2);
        }
        splitter.DragCompleted += (_, _) =>
        {
            var a = vertical ? grid.RowDefinitions[0].ActualHeight : grid.ColumnDefinitions[0].ActualWidth;
            var b = vertical ? grid.RowDefinitions[2].ActualHeight : grid.ColumnDefinitions[2].ActualWidth;
            if (a + b > 0) changed(a / (a + b));
        };
        grid.Children.Add(first);
        grid.Children.Add(splitter);
        grid.Children.Add(second);
        return grid;
    }

    private TerminalPane Pane(SessionState session, TerminalTabState tab, PaneState model)
    {
        if (panes.TryGetValue(model.Id, out var existing)) return existing;
        var pane = new TerminalPane(model, session, state);
        panes[model.Id] = pane;
        pane.ConfigureLaunch = (location, command) => ConfigureTerminal(location, model, command);
        pane.Focused = () =>
        {
            DockLayout.Select(session, tab.Id);
            tab.SelectedPane = model.Id;
            QueueSave();
        };
        pane.Changed = () =>
        {
            var title = session.Tabs.SelectMany(value => value.Root.Panes()).Select(value => panes.GetValueOrDefault(value.Id)?.Title)
                .FirstOrDefault(value => !string.IsNullOrEmpty(value));
            session.Conversation = title;
            UpdateSessionRow(session);
            if (explorers.TryGetValue(session.Id, out var explorer)) explorer.ReloadRoots();
            QueueSave();
        };
        pane.Link = url => OpenTerminalLink(session, url);
        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Copy", pane.Copy, "Ctrl+Shift+C"));
        menu.Items.Add(Ui.Item("Paste", pane.Paste, "Ctrl+Shift+V"));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Split right", () => Split(false, session, tab, model)));
        menu.Items.Add(Ui.Item("Split down", () => Split(true, session, tab, model)));
        menu.Items.Add(Ui.Item("Close pane", () => _ = ClosePane(session, tab, model)));
        menu.Items.Add(Ui.Item("Restart pane", () => { pane.Stop(); pane.Activate(); }));
        pane.View.ContextMenu = menu;
        return pane;
    }

    private static void Detach(FrameworkElement element)
    {
        switch (element.Parent)
        {
            case Border border: border.Child = null; break;
            case Panel panel: panel.Children.Remove(element); break;
            case ContentControl host: host.Content = null; break;
        }
    }

    private static void ActivateWhenReady(TerminalPane pane) =>
        pane.View.Dispatcher.InvokeAsync(() => { if (pane.View.IsVisible) pane.Activate(); }, DispatcherPriority.Loaded);

    private TerminalPane? ActivePane() =>
        active is { } session ? Pane(session, session.ActiveTab, session.ActiveTab.ActivePane) : null;

    private async Task RecoverLiveWslThreads()
    {
        var targets = state.Sessions.Where(session => session.Location.Kind == HostKind.Wsl)
            .SelectMany(session => session.Tabs.SelectMany(tab => tab.Root.Panes()).Select(model =>
                (session.Location, Model: model, Pane: panes.GetValueOrDefault(model.Id))))
            .Where(target => target.Model.CodexThread is null && target.Pane?.Running == true)
            .Select(target => (target.Location, target.Model, Tty: target.Pane!.Device))
            .Where(target => target.Tty.Length > 0).GroupBy(target => target.Location.Distribution);
        await Task.WhenAll(targets.Select(async target =>
        {
            var entries = target.ToArray();
            var threads = await WslCheckpoint.InspectThreads(entries[0].Location, entries.Select(entry => entry.Tty).Distinct().ToArray());
            foreach (var entry in entries)
                if (entry.Model.CodexThread is null && threads.TryGetValue(entry.Tty, out var id)) entry.Model.CodexThread = id;
        }));
    }

    private void AddTerminalTab() => AddTerminalTab(active, null);

    private void AddTerminalTab(SessionState? session, DockNode? group)
    {
        if (session is null)
        {
            NewTerminal();
            return;
        }
        var tab = new TerminalTabState { Name = "Terminal " + (session.Tabs.Count + 1) };
        var target = group ?? DockLayout.Find(DockLayout.Ensure(session), session.FocusedDockTab ?? session.ActiveTab.Id);
        session.Tabs.Add(tab);
        DockLayout.Insert(session, target, tab.Id);
        RedrawSession(session);
        ActivateWhenReady(Pane(session, tab, tab.ActivePane));
        QueueSave();
    }

    private void Split(bool vertical, SessionState? session = null, TerminalTabState? tab = null, PaneState? source = null)
    {
        session ??= active;
        if (session is null) return;
        tab ??= session.ActiveTab;
        source ??= tab.ActivePane;
        var newPane = new PaneState();
        if (!tab.Root.Divide(source.Id, vertical, newPane)) return;
        tab.SelectedPane = newPane.Id;
        RedrawSession(session);
        ActivateWhenReady(Pane(session, tab, newPane));
        QueueSave();
    }

    private async Task ClosePane(SessionState? session = null, TerminalTabState? tab = null, PaneState? model = null)
    {
        session ??= active;
        if (session is null) return;
        tab ??= session.ActiveTab;
        model ??= tab.ActivePane;
        if (tab.Root.Split is null) return;
        if (!await CloseRemote(session, [model.Id])) return;
        if (!tab.Root.Remove(model.Id)) return;
        StopPanes([model.Id]);
        tab.SelectedPane = tab.ActivePane.Id;
        RedrawSession(session);
        ActivateWhenReady(Pane(session, tab, tab.ActivePane));
        QueueSave();
    }

    private async Task CloseTab(TerminalTabState? tab = null, SessionState? session = null)
    {
        session ??= active;
        if (session is null) return;
        if (tab is null && session.FocusedDockTab is Guid focused && session.Tabs.All(item => item.Id != focused))
        {
            CloseDockTab(session, focused);
            return;
        }
        if (session.Tabs.Count <= 1) return;
        tab ??= session.ActiveTab;
        var ids = tab.Root.Panes().Select(pane => pane.Id).ToArray();
        if (!await CloseRemote(session, ids)) return;
        if (session.Tabs.Count <= 1 || !session.Tabs.Remove(tab)) return;
        StopPanes(ids);
        DockLayout.Close(session, tab.Id);
        if (session.SelectedTab == tab.Id) session.SelectedTab = session.Tabs[0].Id;
        RedrawSession(session);
        if (session.FocusedDockTab == session.ActiveTab.Id)
            ActivateWhenReady(Pane(session, session.ActiveTab, session.ActiveTab.ActivePane));
        QueueSave();
    }

    private void StopPanes(IEnumerable<Guid> ids)
    {
        foreach (var id in ids)
        {
            browserTokens.Remove(id);
            if (panes.Remove(id, out var terminal))
                terminal.Dispose();
        }
    }

    private async Task<bool> CloseRemote(SessionState session, IReadOnlyList<Guid> ids)
    {
        try
        {
            await SshSessions.Close(session.Location, state.Connections, ids);
            return true;
        }
        catch (Exception error) { Report(error.GetBaseException().Message); return false; }
    }

    private void RestartPane()
    {
        var pane = ActivePane();
        pane?.Stop();
        pane?.Activate();
    }

    private void OpenStandalone()
    {
        var model = AddSession(active?.Location ?? ExecutionLocation.Home);
        OpenDetached(model);
    }

    private void OpenDetached(SessionState session)
    {
        if (floating.TryGetValue(session.Id, out var visible))
        {
            visible.Activate();
            return;
        }
        var window = new Window { Owner = this, Title = session.Name, Width = 840, Height = 520,
            Background = Background, Foreground = Foreground,
            WindowStartupLocation = WindowStartupLocation.CenterOwner };
        floating[session.Id] = window;
        RedrawSession(session);
        if (active == session) Welcome();
        window.Closing += (_, _) => ParkBrowsers(window);
        window.Closed += (_, _) =>
        {
            floating.Remove(session.Id);
            window.Content = null;
            if (closing || !state.Sessions.Contains(session)) return;
            SelectSession(session);
        };
        window.Show();
        ActivateWhenReady(Pane(session, session.ActiveTab, session.ActiveTab.ActivePane));
    }

    private void RedrawSession(SessionState session)
    {
        if (floating.TryGetValue(session.Id, out var window))
        {
            ParkBrowsers(window);
            window.Content = BuildDock(session, DockLayout.Ensure(session));
        }
        else if (active == session)
            RenderSession();
    }

    private IEnumerable<(SessionState Session, Guid Pane, TerminalPane Terminal)> AgentPanes()
    {
        foreach (var session in OrderedSessions())
            foreach (var pane in session.Tabs.SelectMany(tab => tab.Root.Panes()))
                if (panes.TryGetValue(pane.Id, out var terminal) && terminal.Agent.Length != 0)
                    yield return (session, pane.Id, terminal);
    }

    private void Agents()
    {
        var panel = new StackPanel { Margin = new Thickness(13) };
        var dialog = Ui.Dialog(this, "Agents", new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        foreach (var agent in AgentPanes())
        {
            var title = agent.Terminal.Title.Length == 0 ? agent.Session.Name : agent.Terminal.Title;
            panel.Children.Add(Ui.Button($"{agent.Terminal.Agent} · {title}", () =>
            {
                dialog.Close();
                SelectSession(agent.Session, paneId: agent.Pane);
            }, agent.Terminal.AgentState));
        }
        if (panel.Children.Count == 0) panel.Children.Add(new TextBlock { Text = "No active agents." });
        dialog.ShowDialog();
    }
}
