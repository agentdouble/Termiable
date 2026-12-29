using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Mimpli.Windows.Terminal;
using Termiable.Core.Agents;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private void NewHomeTerminal()
    {
        if (state.ActiveConnectionId is Guid connId && state.Connections.FirstOrDefault(c => c.Id == connId) is { } conn)
        {
            AddSession(new ExecutionLocation(HostKind.Ssh, "~", ConnectionId: conn.Id));
            return;
        }
        if (!string.IsNullOrWhiteSpace(state.ActiveDistribution))
        {
            AddSession(new ExecutionLocation(HostKind.Wsl, "~", state.ActiveDistribution));
            return;
        }
        AddSession(ExecutionLocation.Home);
    }

    private void NewWslTerminal(string distribution, string? directory = null)
    {
        var wslDir = string.IsNullOrWhiteSpace(directory) ? "~" : WslPaths.ResolveWslDirectory(directory);
        AddSession(new ExecutionLocation(HostKind.Wsl, wslDir, distribution));
    }

    private void NewTerminal()
    {
        var project = state.Projects.FirstOrDefault(candidate => !candidate.IsArchived && candidate.Id == active?.ProjectId);
        if (project is not null)
        {
            AddSession(project.Location, project, active?.SpaceId);
            return;
        }

        if (active is not null && BelongsToMachine(active.Location, state.ActiveConnectionId, state.ActiveDistribution))
        {
            AddSession(active.Location, null, active.SpaceId);
            return;
        }

        ExecutionLocation fallbackLocation;
        if (state.ActiveConnectionId is Guid connId && state.Connections.FirstOrDefault(c => c.Id == connId) is { } conn)
            fallbackLocation = new ExecutionLocation(HostKind.Ssh, "~", ConnectionId: conn.Id);
        else if (!string.IsNullOrWhiteSpace(state.ActiveDistribution))
            fallbackLocation = new ExecutionLocation(HostKind.Wsl, "~", state.ActiveDistribution);
        else
            fallbackLocation = ExecutionLocation.Home;

        AddSession(fallbackLocation);
    }

    private SessionState AddSession(
        ExecutionLocation location,
        ProjectState? project = null,
        Guid? space = null,
        IsolatedWorktree? worktree = null,
        Guid? id = null,
        string? requestedName = null)
    {
        var name = project is null
            ? "Terminal"
            : $"{project.Name} {state.Sessions.Count(session => session.ProjectId == project.Id) + 1}";

        var model = new SessionState
        {
            Id = id ?? Guid.NewGuid(),
            Name = requestedName ?? name,
            Location = location,
            ProjectId = project?.Id,
            SpaceId = project?.SpaceId ?? space,
            Worktree = worktree,
            RemoteProjectPath = location.Kind == HostKind.Ssh
                ? project?.Location.Directory ?? location.Directory
                : null
        };
        state.Sessions.Add(model);

        if (project is not null)
            project.Collapsed = false;
        if (state.Spaces.FirstOrDefault(candidate => candidate.Id == model.SpaceId) is { } parent)
            parent.Collapsed = false;

        state.ActiveConnectionId = location.ConnectionId;
        state.ActiveDistribution = location.Kind == HostKind.Wsl ? location.Distribution : null;
        activeView = WorkspaceViewKind.Projects;

        RenderRail();
        RenderSidebar();
        SelectSession(model);
        return model;
    }

    private void RenderSession()
    {
        if (activeView != WorkspaceViewKind.Projects || active is not { } session)
            return;
        var focused = Keyboard.FocusedElement as UIElement;
        ParkBrowsers(body);
        body.Content = BuildDock(session, DockLayout.Ensure(session), underCaption: true);
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (focused?.IsVisible == true && IsActive && focused.IsDescendantOf(body))
                focused.Focus();
        }, DispatcherPriority.Loaded);
    }

    private FrameworkElement BuildPane(SessionState session, TerminalTabState tab, PaneNode node)
    {
        if (node.Pane is { } model)
        {
            var terminal = Pane(session, tab, model);
            Detach(terminal.View);
            return terminal.View;
        }

        if (node.Split is not { } split)
            return new Border();

        return BuildSplit(
            split.Vertical,
            split.Fraction,
            BuildPane(session, tab, split.First),
            BuildPane(session, tab, split.Second),
            fraction =>
            {
                split.Fraction = fraction;
                QueueSave();
            });
    }

    private static Grid BuildSplit(bool vertical, double fraction, UIElement first, UIElement second, Action<double> changed)
    {
        var grid = new Grid();
        var weight = Math.Clamp(fraction, 0.05, 0.95);
        GridLength A() => new(weight, GridUnitType.Star);
        GridLength B() => new(1 - weight, GridUnitType.Star);

        // A hairline to look at, with a wider invisible grip over it.
        const double grip = 7;
        var line = new Border { IsHitTestVisible = false };
        line.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
        var splitter = new GridSplitter
        {
            Background = Brushes.Transparent,
            ShowsPreview = true,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            ResizeBehavior = GridResizeBehavior.PreviousAndNext
        };
        Panel.SetZIndex(splitter, 1);

        if (vertical)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = A(), MinHeight = 45 });
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1) });
            grid.RowDefinitions.Add(new RowDefinition { Height = B(), MinHeight = 45 });
            splitter.ResizeDirection = GridResizeDirection.Rows;
            splitter.Margin = new Thickness(0, (1 - grip) / 2, 0, (1 - grip) / 2);
            Grid.SetRow(line, 1);
            Grid.SetRow(splitter, 1);
            Grid.SetRow(second, 2);
        }
        else
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = A(), MinWidth = 60 });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = B(), MinWidth = 60 });
            splitter.ResizeDirection = GridResizeDirection.Columns;
            splitter.Margin = new Thickness((1 - grip) / 2, 0, (1 - grip) / 2, 0);
            Grid.SetColumn(line, 1);
            Grid.SetColumn(splitter, 1);
            Grid.SetColumn(second, 2);
        }

        splitter.DragCompleted += (_, _) =>
        {
            var a = vertical ? grid.RowDefinitions[0].ActualHeight : grid.ColumnDefinitions[0].ActualWidth;
            var b = vertical ? grid.RowDefinitions[2].ActualHeight : grid.ColumnDefinitions[2].ActualWidth;
            if (a + b > 0)
                changed(a / (a + b));
        };

        grid.Children.Add(first);
        grid.Children.Add(line);
        grid.Children.Add(splitter);
        grid.Children.Add(second);
        return grid;
    }

    private TerminalPane Pane(SessionState session, TerminalTabState tab, PaneState model)
    {
        if (panes.TryGetValue(model.Id, out var existing))
            return existing;

        var pane = new TerminalPane(model, session, state);
        panes[model.Id] = pane;
        pane.ConfigureLaunch = (location, command) => ConfigureTerminal(location, model, command);
        pane.Focused = () =>
        {
            session.SelectedTab = tab.Id;
            tab.SelectedPane = model.Id;
            DockLayout.Select(session, tab.Id);
            RenderAgentsPanel();
            QueueSave();
        };
        pane.Changed = () =>
        {
            var title = session.Tabs
                .SelectMany(static value => value.Root.Panes())
                .Select(value => panes.GetValueOrDefault(value.Id)?.Title)
                .FirstOrDefault(static value => !string.IsNullOrEmpty(value));
            session.Conversation = title;
            session.AgentApplications = session.Tabs
                .SelectMany(static value => value.Root.Panes())
                .Select(value => panes.GetValueOrDefault(value.Id)?.AgentKind?.ToProgramApplication())
                .Where(static app => !string.IsNullOrEmpty(app))
                .Select(static app => app!)
                .Distinct(StringComparer.Ordinal)
                .ToList();

            UpdateSessionRow(session);
            RenderAgentsPanel();
            if (explorers.TryGetValue(session.Id, out var explorer))
                explorer.ReloadRoots();
            QueueSave();
        };
        pane.Link = url => OpenTerminalLink(session, url);
        pane.ChatableRequested = osc =>
        {
            var dir = !string.IsNullOrWhiteSpace(osc.ResolvedDirectory)
                ? osc.ResolvedDirectory
                : (pane.TryGetLiveDirectory() ?? session.Location.Directory);
            OpenChatable(
                session: session,
                group: null,
                agent: osc.Agent,
                directory: dir,
                initialPrompt: osc.ResolvedPrompt,
                splitBesideFocused: osc.Split == true,
                besideTabId: tab.Id);
        };

        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Copier", pane.Copy, "Ctrl+Shift+C"));
        menu.Items.Add(Ui.Item("Coller", pane.Paste, "Ctrl+Shift+V"));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Diviser à droite", () => Split(false, session, tab, model)));
        menu.Items.Add(Ui.Item("Diviser en bas", () => Split(true, session, tab, model)));
        menu.Items.Add(Ui.Item("Fermer le panneau", () => _ = ClosePane(session, tab, model)));
        menu.Items.Add(Ui.Item("Redémarrer le panneau", () =>
        {
            pane.Stop();
            pane.Activate();
        }));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Afficher dans l’Explorateur", () =>
        {
            var liveDir = pane.TryGetLiveDirectory() ?? session.Location.Directory;
            RevealLocationInExplorer(session.Location with { Directory = liveDir }, session);
        }));
        menu.Items.Add(Ui.Item("Créer un projet depuis ce dossier", () =>
            _ = CreateProjectFromPaneFolderAsync(session, model, pane)));

        pane.View.ContextMenu = menu;
        return pane;
    }

    private async Task CreateProjectFromPaneFolderAsync(SessionState session, PaneState model, TerminalPane pane)
    {
        var liveDir = pane.TryGetLiveDirectory() ?? session.Location.Directory;
        if (session.Location.Kind == HostKind.Ssh && pane.Running)
        {
            var remoteDir = await SshSessions.TryGetPaneDirectory(session.Location, state.Connections, model.Id);
            if (!string.IsNullOrWhiteSpace(remoteDir))
            {
                model.Directory = remoteDir;
                liveDir = remoteDir;
            }
        }
        else if (session.Location.Kind == HostKind.Wsl && pane.Running && !string.IsNullOrWhiteSpace(pane.Device))
        {
            var wslDir = await SshSessions.TryGetWslTtyDirectory(session.Location, pane.Device);
            if (!string.IsNullOrWhiteSpace(wslDir))
            {
                model.Directory = wslDir;
                liveDir = wslDir;
            }
        }

        try
        {
            var validated = await ProjectDirectories.Validate(
                session.Location with { Directory = liveDir },
                state.Connections);
            AttachOrSelectProjectLocation(validated, session.SpaceId, bindLooseSession: session);
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
    }

    private static void Detach(FrameworkElement element)
    {
        switch (element.Parent)
        {
            case Border border:
                border.Child = null;
                break;
            case Panel panel:
                panel.Children.Remove(element);
                break;
            case ContentControl host:
                host.Content = null;
                break;
        }
    }

    private static void ActivateWhenReady(TerminalPane pane) =>
        pane.View.Dispatcher.InvokeAsync(() =>
        {
            if (pane.View.IsVisible)
                pane.Activate();
        }, DispatcherPriority.Loaded);

    private TerminalPane? ActivePane() =>
        active is { } session ? Pane(session, session.ActiveTab, session.ActiveTab.ActivePane) : null;

    private async Task RecoverLiveWslThreads()
    {
        var groups = state.Sessions
            .Where(static session => session.Location.Kind == HostKind.Wsl)
            .SelectMany(session => session.Tabs.SelectMany(tab => tab.Root.Panes()).Select(model =>
                (session.Location, Model: model, Pane: panes.GetValueOrDefault(model.Id))))
            .Where(static target => target.Model.EffectiveConversation is null && target.Pane?.Running == true)
            .Select(static target => (target.Location, target.Model, Tty: target.Pane!.Device, Agent: target.Pane.AgentKind))
            .Where(static target => target.Tty.Length > 0)
            .GroupBy(static target => target.Location.Distribution, StringComparer.OrdinalIgnoreCase);

        await Task.WhenAll(groups.Select(async group =>
        {
            var entries = group.ToArray();
            var ttyAgents = new Dictionary<string, SessionAgentKind?>(StringComparer.Ordinal);
            foreach (var entry in entries)
                ttyAgents.TryAdd(entry.Tty, entry.Agent);

            var discovered = await AgentProcessIdentity.InspectWslConversationsAsync(entries[0].Location, ttyAgents);
            foreach (var entry in entries)
            {
                if (entry.Model.EffectiveConversation is null && discovered.TryGetValue(entry.Tty, out var saved))
                    entry.Model.EffectiveConversation = saved;
            }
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

        var sourceDir = panes.GetValueOrDefault(session.ActiveTab.ActivePane.Id)?.TryGetLiveDirectory()
                        ?? session.ActiveTab.ActivePane.Directory
                        ?? session.Location.Directory;
        var initialPane = new PaneState { Directory = sourceDir };
        var tab = new TerminalTabState
        {
            Name = "Terminal " + (session.Tabs.Count + 1),
            Root = new PaneNode { Pane = initialPane },
            SelectedPane = initialPane.Id
        };

        var target = group ?? DockLayout.FindLeaf(DockLayout.Ensure(session), session.FocusedDockTab ?? session.ActiveTab.Id);
        session.Tabs.Add(tab);
        session.SelectedTab = tab.Id;
        DockLayout.Add(session, tab.Id, target, select: true);
        RedrawSession(session);
        ActivateWhenReady(Pane(session, tab, tab.ActivePane));
        QueueSave();
    }

    private void Split(bool vertical, SessionState? session = null, TerminalTabState? tab = null, PaneState? source = null)
    {
        session ??= active;
        if (session is null)
            return;
        tab ??= session.ActiveTab;
        source ??= tab.ActivePane;

        var liveSourcePane = panes.GetValueOrDefault(source.Id);
        var inheritedDir = liveSourcePane?.TryGetLiveDirectory() ?? source.Directory ?? session.Location.Directory;
        var newPane = new PaneState { Directory = inheritedDir };

        if (!tab.Root.Divide(source.Id, vertical, newPane))
            return;

        tab.SelectedPane = newPane.Id;
        var createdTerminalPane = Pane(session, tab, newPane);
        if (session.Location.Kind == HostKind.Ssh && liveSourcePane?.Running == true)
            createdTerminalPane.InheritDirectoryFromPaneId = source.Id;
        else if (session.Location.Kind == HostKind.Wsl && liveSourcePane?.Running == true && !string.IsNullOrWhiteSpace(liveSourcePane.Device))
            createdTerminalPane.InheritWslTtyDevice = liveSourcePane.Device;

        RedrawSession(session);
        ActivateWhenReady(createdTerminalPane);
        QueueSave();
    }

    private async Task ClosePane(SessionState? session = null, TerminalTabState? tab = null, PaneState? model = null)
    {
        session ??= active;
        if (session is null)
            return;
        tab ??= session.ActiveTab;
        model ??= tab.ActivePane;
        if (tab.Root.Split is null)
            return;
        if (!await CloseRemote(session, [model.Id]))
            return;
        if (!tab.Root.Remove(model.Id))
            return;

        StopPanes(session, [model.Id], closeOwnedBrowsers: true);
        tab.SelectedPane = tab.ActivePane.Id;
        RedrawSession(session);
        RenderAgentsPanel();
        ActivateWhenReady(Pane(session, tab, tab.ActivePane));
        QueueSave();
    }

    private async Task CloseTab(TerminalTabState? tab = null, SessionState? session = null)
    {
        session ??= active;
        if (session is null)
            return;

        if (tab is null && session.FocusedDockTab is Guid focused && session.Tabs.All(item => item.Id != focused))
        {
            CloseDockTab(session, focused);
            return;
        }

        if (session.Tabs.Count <= 1)
            return;
        tab ??= session.ActiveTab;
        var ids = tab.Root.Panes().Select(static pane => pane.Id).ToArray();
        if (!await CloseRemote(session, ids))
            return;
        if (session.Tabs.Count <= 1 || !session.Tabs.Remove(tab))
            return;

        StopPanes(session, ids, closeOwnedBrowsers: true);
        DockLayout.Close(session, tab.Id);
        if (session.SelectedTab == tab.Id)
            session.SelectedTab = session.Tabs[0].Id;

        RedrawSession(session);
        RenderAgentsPanel();
        if (session.FocusedDockTab == session.ActiveTab.Id)
            ActivateWhenReady(Pane(session, session.ActiveTab, session.ActiveTab.ActivePane));
        QueueSave();
    }

    private void StopPanes(SessionState? session, IEnumerable<Guid> ids, bool closeOwnedBrowsers)
    {
        var idSet = ids.ToHashSet();
        foreach (var id in idSet)
        {
            browserTokens.Remove(id);
            BrowserAgentLaunch.CleanupPane(store.DirectoryPath, id);
            if (panes.Remove(id, out var terminal))
                terminal.Dispose();
        }

        if (closeOwnedBrowsers && session is not null)
            CloseOwnedBrowserTabs(session, idSet);
    }

    private async Task<bool> CloseRemote(SessionState session, IReadOnlyList<Guid> ids)
    {
        try
        {
            await SshSessions.Close(session.Location, state.Connections, ids);
            return true;
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
            return false;
        }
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

        var window = new Window
        {
            Owner = this,
            Title = $"{session.Name} — {Termiable.Core.Identity.AppChannel.Title}",
            Icon = Ui.CreateAppWindowIcon(),
            Width = 900,
            Height = 580,
            FontFamily = Ui.SansFont,
            WindowStartupLocation = WindowStartupLocation.CenterOwner
        };
        window.SetResourceReference(BackgroundProperty, Ui.KeyCanvas);
        window.SetResourceReference(ForegroundProperty, Ui.KeyText);
        Ui.ThemeTitleBar(window);

        floating[session.Id] = window;
        RedrawSession(session);
        if (active == session)
            SelectDefaultSessionForActiveMachine();

        window.Closing += (_, _) => ParkBrowsers(window);
        window.Closed += (_, _) =>
        {
            floating.Remove(session.Id);
            window.Content = null;
            if (closing || !state.Sessions.Contains(session))
                return;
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
            window.Content = BuildDock(session, DockLayout.Ensure(session), underCaption: false);
        }
        else if (active == session && activeView == WorkspaceViewKind.Projects)
        {
            RenderSession();
        }
    }
}
