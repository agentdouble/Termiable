using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Win32;
using Mimpli.Windows.Terminal;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow : Window
{
    private readonly WorkspaceStore store;
    private readonly WorkspaceState state;
    private readonly ChatableStore chatableStore;
    private readonly RemoteReconnectMonitor reconnectMonitor = new();
    private readonly DispatcherTimer saving;
    private readonly DispatcherTimer agentsClock;

    // 3-Column Mistral Layout Elements
    private readonly Grid frame = new();
    private readonly StackPanel railTopStack = new() { Margin = new Thickness(0, 8, 0, 4) };
    private readonly StackPanel railBottomStack = new() { Margin = new Thickness(0, 4, 0, 8) };
    private readonly Border sidebarColumnBorder = new() { BorderThickness = new Thickness(0, 0, 1, 0) };
    private readonly ContentControl sidebarPrimaryHost = new();
    private readonly GridSplitter sidebarResizeSplitter = new()
    {
        Width = 4,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        VerticalAlignment = VerticalAlignment.Stretch,
        Background = Brushes.Transparent,
        ShowsPreview = true,
        ResizeDirection = GridResizeDirection.Columns,
        ResizeBehavior = GridResizeBehavior.PreviousAndNext
    };
    private Border? sidebarHeaderBorder;
    private readonly Grid sidebarLayoutGrid = new();
    private readonly TextBlock activeMachineTitleLabel = new()
    {
        FontFamily = Ui.MonoFont,
        FontSize = 11.5,
        FontWeight = FontWeights.Bold,
        VerticalAlignment = VerticalAlignment.Center,
        TextTrimming = TextTrimming.CharacterEllipsis
    };
    private readonly TreeView sidebar = new()
    {
        BorderThickness = new Thickness(0),
        Background = Brushes.Transparent,
        Padding = new Thickness(6, 4, 6, 8)
    };
    private readonly GridSplitter agentsSplitter = new()
    {
        Height = 5,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        VerticalAlignment = VerticalAlignment.Stretch,
        Background = Brushes.Transparent,
        ShowsPreview = true,
        ResizeDirection = GridResizeDirection.Rows,
        ResizeBehavior = GridResizeBehavior.PreviousAndNext
    };
    private readonly Border agentsPanelBorder = new() { BorderThickness = new Thickness(0, 1, 0, 0) };
    private readonly TextBlock agentsCountBadge = new()
    {
        FontFamily = Ui.MonoFont,
        FontSize = 11,
        FontWeight = FontWeights.SemiBold,
        VerticalAlignment = VerticalAlignment.Center
    };
    private Button? agentsSortButton;
    private readonly ScrollViewer agentsListScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
    };
    private readonly StackPanel agentsListStack = new() { Margin = new Thickness(6, 2, 6, 6) };

    private readonly ContentControl body = new();
    private readonly Border feedbackBorder = new()
    {
        BorderThickness = new Thickness(0, 1, 0, 0),
        Padding = new Thickness(12, 5, 12, 5),
        Visibility = Visibility.Collapsed
    };
    private readonly TextBlock feedback = new() { TextWrapping = TextWrapping.Wrap, FontSize = 12 };

    private readonly Dictionary<Guid, TerminalPane> panes = [];
    private readonly Dictionary<Guid, Window> floating = [];
    private readonly Dictionary<Guid, TreeViewItem> sidebarRows = [];
    private readonly List<string> discoveredWslDistributions = [];
    private readonly List<WslDistributionInfo> discoveredWslInfo = [];

    private WorkspaceViewKind activeView = WorkspaceViewKind.Projects;
    private ArchivedProjectsPanel? archivedProjectsPanel;
    private SessionState? active;
    private bool systemEventsSubscribed;
    private bool closing;
    private bool shutdownComplete;
    private bool updatingSidebar;

    internal MainWindow(WorkspaceStore store)
    {
        this.store = store;
        state = store.Load();
        chatableStore = new ChatableStore(store.DirectoryPath);

        Title = AppChannel.Title;
        Icon = Ui.CreateAppWindowIcon();
        Width = 1320;
        Height = 830;
        MinWidth = 780;
        MinHeight = 460;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;

        saving = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(350) };
        saving.Tick += (_, _) =>
        {
            saving.Stop();
            Save();
        };

        agentsClock = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromSeconds(15) };
        agentsClock.Tick += (_, _) =>
        {
            if (IsVisible && WindowState != WindowState.Minimized && !state.Preferences.HideSidebar)
                RenderAgentsPanel();
        };

        reconnectMonitor.WakeOrNetworkChanged += wokeFromSleep =>
        {
            _ = Dispatcher.InvokeAsync(() =>
            {
                if (closing) return;
                foreach (var pane in panes.Values)
                    pane.RecycleAfterWake(wokeFromSleep);
            }, DispatcherPriority.Background);
        };

        NormalizeActiveMachineScope();
        SetupWindow();
        UpdateAppearance();

        Loaded += OnWindowLoaded;
        PreviewKeyDown += HandleShortcut;
        Closing += OnClosing;
    }

    private void OnWindowLoaded(object sender, RoutedEventArgs e)
    {
        if (OperatingSystem.IsWindows() && !systemEventsSubscribed)
        {
            SystemEvents.UserPreferenceChanged += OnSystemUserPreferenceChanged;
            systemEventsSubscribed = true;
        }

        var activeSessionIds = state.Sessions.Select(static s => s.Id).ToHashSet();
        ExplorerRecovery.PruneOrphanedSessions(store.DirectoryPath, activeSessionIds);
        var activePaneIds = state.Sessions
            .SelectMany(static s => s.Tabs)
            .SelectMany(static t => t.Root.Panes())
            .Select(static p => p.Id)
            .ToHashSet();
        BrowserAgentLaunch.CleanupStale(store.DirectoryPath, activePaneIds);

        StartControl();
        agentsClock.Start();

        var selected = state.Sessions.FirstOrDefault(session => session.Id == state.SelectedSession);
        if (selected is not null && !IsSessionProjectArchived(selected))
        {
            state.ActiveConnectionId = selected.Location.ConnectionId;
            state.ActiveDistribution = selected.Location.Kind == HostKind.Wsl ? selected.Location.Distribution : null;
            RenderRail();
            RenderSidebar();
            SelectSession(selected);
        }
        else
        {
            SelectDefaultSessionForActiveMachine();
        }

        RenderAgentsPanel();

        if (store.IsPrimary)
        {
            usageClock.Start();
            _ = RefreshUsage();
        }

        _ = DiscoverWslDistributionsAsync();
    }

    private void OnSystemUserPreferenceChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        if (closing) return;
        if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
        {
            _ = Dispatcher.InvokeAsync(() =>
            {
                if (!closing && state.Preferences.AppearanceMode == InterfaceAppearanceMode.System)
                    UpdateAppearance();
            }, DispatcherPriority.Background);
        }
    }

    internal async Task DiscoverWslDistributionsAsync()
    {
        try
        {
            var found = await CommandRunner.WslDistributionsVerboseAsync();
            if (closing)
                return;

            var changed = found.Count != discoveredWslInfo.Count ||
                          !found.Select(static d => d.Name).SequenceEqual(discoveredWslDistributions, StringComparer.OrdinalIgnoreCase);

            discoveredWslInfo.Clear();
            discoveredWslInfo.AddRange(found);

            foreach (var distro in found)
            {
                if (!string.IsNullOrWhiteSpace(distro.Name) &&
                    !discoveredWslDistributions.Contains(distro.Name, StringComparer.OrdinalIgnoreCase))
                {
                    discoveredWslDistributions.Add(distro.Name);
                    changed = true;
                }
            }

            if (changed)
            {
                RenderRail();
                ctoSidebarPanel?.Refresh();
                ctoPanel?.RefreshRuntimeOptions();
            }
        }
        catch
        {
            // WSL is optional on Windows machines without Windows Subsystem for Linux enabled.
        }
    }

    internal IReadOnlyList<WslDistributionInfo> GetDiscoveredWslInfo() => discoveredWslInfo.ToArray();

    internal IReadOnlyList<string> GetKnownWslDistributions()
    {
        var set = new HashSet<string>(discoveredWslDistributions, StringComparer.OrdinalIgnoreCase);
        foreach (var space in state.Spaces)
        {
            if (!string.IsNullOrWhiteSpace(space.Distribution))
                set.Add(space.Distribution);
        }
        foreach (var project in state.Projects)
        {
            if (project.Location.Kind == HostKind.Wsl && !string.IsNullOrWhiteSpace(project.Location.Distribution))
                set.Add(project.Location.Distribution);
        }
        foreach (var session in state.Sessions)
        {
            if (session.Location.Kind == HostKind.Wsl && !string.IsNullOrWhiteSpace(session.Location.Distribution))
                set.Add(session.Location.Distribution);
        }
        if (!string.IsNullOrWhiteSpace(state.ActiveDistribution))
            set.Add(state.ActiveDistribution);
        return set.OrderBy(static d => d, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private void SetupWindow()
    {
        SetResourceReference(BackgroundProperty, Ui.KeyCanvas);
        SetResourceReference(ForegroundProperty, Ui.KeyText);
        FontFamily = Ui.SansFont;

        var outer = new DockPanel();

        // Top Menu Bar
        var menu = new Menu { Padding = new Thickness(6, 3, 6, 3) };
        DockPanel.SetDock(menu, Dock.Top);
        outer.Children.Add(menu);

        var file = new MenuItem { Header = "_Fichier" };
        file.Items.Add(Ui.Item("Nouveau terminal", NewHomeTerminal, "Ctrl+T"));
        file.Items.Add(Ui.Item("Nouveau terminal (projet)", NewTerminal, "Ctrl+Shift+N"));
        file.Items.Add(Ui.Item("Nouveau Chatable", () =>
        {
            if (active is { } s)
            {
                SwitchView(WorkspaceViewKind.Projects);
                OpenChatable(s, null);
            }
        }));
        file.Items.Add(Ui.Item("Nouvelle fenêtre terminal", OpenStandalone, "Ctrl+Alt+N"));
        file.Items.Add(new Separator());
        file.Items.Add(Ui.Item("Nouveau projet…", () => _ = AddProject(null, create: true)));
        file.Items.Add(Ui.Item("Ouvrir un dossier…", () => _ = AddProject(null, create: false)));
        file.Items.Add(Ui.Item("Nouvel espace…", () => NewSpaceForMachine(state.ActiveConnectionId, state.ActiveDistribution)));
        file.Items.Add(new Separator());
        file.Items.Add(Ui.Item("Quitter", Close));
        menu.Items.Add(file);

        var terminal = new MenuItem { Header = "_Terminal" };
        terminal.Items.Add(Ui.Item("Nouvel onglet", AddTerminalTab, "Ctrl+Shift+T"));
        terminal.Items.Add(Ui.Item("Diviser à droite", () => Split(false), "Ctrl+Shift+D"));
        terminal.Items.Add(Ui.Item("Diviser en bas", () => Split(true), "Ctrl+Alt+D"));
        terminal.Items.Add(Ui.Item("Fermer le panneau", () => _ = ClosePane(), "Ctrl+Shift+K"));
        terminal.Items.Add(Ui.Item("Fermer l’onglet", () => _ = CloseTab(), "Ctrl+W"));
        terminal.Items.Add(new Separator());
        terminal.Items.Add(Ui.Item("Redémarrer le panneau", RestartPane));
        terminal.Items.Add(Ui.Item("Copier", () => ActivePane()?.Copy(), "Ctrl+Shift+C"));
        terminal.Items.Add(Ui.Item("Coller", () => ActivePane()?.Paste(), "Ctrl+Shift+V"));
        menu.Items.Add(terminal);

        var view = new MenuItem { Header = "_Affichage" };
        view.Items.Add(Ui.Item("Afficher/masquer la barre latérale", ToggleSidebar, "Ctrl+Shift+B"));
        view.Items.Add(new Separator());
        view.Items.Add(Ui.Item("Projets", () => SwitchView(WorkspaceViewKind.Projects)));
        view.Items.Add(Ui.Item("CTO", () => SwitchView(WorkspaceViewKind.Cto)));
        view.Items.Add(Ui.Item("Projets archivés", () => SwitchView(WorkspaceViewKind.ArchivedProjects)));
        view.Items.Add(Ui.Item("Réglages", () => SwitchView(WorkspaceViewKind.Settings)));
        menu.Items.Add(view);

        // Bottom Feedback Bar
        feedbackBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        feedbackBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        feedback.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        var fbDock = new DockPanel();
        var closeFb = Ui.FlatButton("✕", () => Report(null), "Dismiss");
        closeFb.Padding = new Thickness(6, 1, 6, 1);
        closeFb.MinHeight = 20;
        DockPanel.SetDock(closeFb, Dock.Right);
        fbDock.Children.Add(closeFb);
        fbDock.Children.Add(feedback);
        feedbackBorder.Child = fbDock;
        DockPanel.SetDock(feedbackBorder, Dock.Bottom);
        outer.Children.Add(feedbackBorder);

        // 3-Column Frame: [Col 0: 48px Rail] [Col 1: Resizable Sidebar + Agents] [Col 2: 4px Splitter] [Col 3: * Canvas]
        var initialSidebarWidth = Math.Clamp(state.Preferences.SidebarWidth, 150, 380);
        frame.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });
        frame.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(initialSidebarWidth), MinWidth = 0, MaxWidth = 420 });
        frame.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(4) });
        frame.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 390 });

        // Column 0: Fixed 48px Workspace Rail (always visible even when sidebar is collapsed)
        var railBorder = new Border
        {
            Width = 48,
            BorderThickness = new Thickness(0, 0, 1, 0)
        };
        railBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        railBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var railDock = new DockPanel { LastChildFill = true };
        DockPanel.SetDock(railBottomStack, Dock.Bottom);
        railDock.Children.Add(railBottomStack);
        var railTopScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Hidden,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = railTopStack
        };
        railDock.Children.Add(railTopScroll);
        railBorder.Child = railDock;
        Grid.SetColumn(railBorder, 0);
        frame.Children.Add(railBorder);

        // Column 1: Collapsible 252px Machine-Scoped Sidebar + Draggable Splitter + Running Agents Panel
        sidebarColumnBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        sidebarColumnBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var sidebarOuterDock = new DockPanel();
        sidebarOuterDock.Children.Add(BuildSidebarColumnHeader());

        sidebarLayoutGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star), MinHeight = 80 });
        sidebarLayoutGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(0) });
        sidebarLayoutGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(34) });

        sidebarPrimaryHost.Content = sidebar;
        Grid.SetRow(sidebarPrimaryHost, 0);
        sidebarLayoutGrid.Children.Add(sidebarPrimaryHost);

        agentsSplitter.DragCompleted += (_, _) =>
        {
            var newHeight = sidebarLayoutGrid.RowDefinitions[2].ActualHeight;
            if (newHeight >= 72)
            {
                state.Preferences.SidebarAgentsHeight = Math.Clamp(newHeight, 90, 520);
                QueueSave();
            }
        };
        Grid.SetRow(agentsSplitter, 1);
        sidebarLayoutGrid.Children.Add(agentsSplitter);

        BuildAgentsPanel();
        Grid.SetRow(agentsPanelBorder, 2);
        sidebarLayoutGrid.Children.Add(agentsPanelBorder);

        sidebarOuterDock.Children.Add(sidebarLayoutGrid);
        sidebarColumnBorder.Child = sidebarOuterDock;
        Grid.SetColumn(sidebarColumnBorder, 1);
        frame.Children.Add(sidebarColumnBorder);

        sidebarResizeSplitter.DragCompleted += (_, _) =>
        {
            if (state.Preferences.HideSidebar) return;
            var w = Math.Clamp(frame.ColumnDefinitions[1].ActualWidth, 150, 380);
            state.Preferences.SidebarWidth = w;
            frame.ColumnDefinitions[1].Width = new GridLength(w);
            QueueSave();
        };
        Grid.SetColumn(sidebarResizeSplitter, 2);
        frame.Children.Add(sidebarResizeSplitter);

        // Column 3: Main Canvas + Hidden WebView2 Parking Surface
        Grid.SetColumn(parking, 3);
        Panel.SetZIndex(parking, -1);
        KeyboardNavigation.SetTabNavigation(parking, KeyboardNavigationMode.None);
        frame.Children.Add(parking);

        var mainSurface = new Border { Padding = new Thickness(0), Child = body };
        mainSurface.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
        Grid.SetColumn(mainSurface, 3);
        frame.Children.Add(mainSurface);

        outer.Children.Add(frame);
        Content = outer;

        BuildUsageRings();

        sidebar.SelectedItemChanged += (_, e) =>
        {
            if (!updatingSidebar && (e.NewValue as TreeViewItem)?.Tag is SessionState session)
            {
                SwitchView(WorkspaceViewKind.Projects);
                SelectSession(session, updateSidebar: false);
            }
        };
    }

    internal void SwitchView(WorkspaceViewKind nextView, int? settingsTabIndex = null)
    {
        if (activeView == WorkspaceViewKind.Projects && nextView != WorkspaceViewKind.Projects)
            ParkBrowsers(body);

        activeView = nextView;
        UpdateSidebarModeForView();
        RenderRail();

        switch (nextView)
        {
            case WorkspaceViewKind.Projects:
                if (active is not null && state.Sessions.Contains(active) && !IsSessionProjectArchived(active))
                    RenderSession();
                else
                    SelectDefaultSessionForActiveMachine();
                break;

            case WorkspaceViewKind.Cto:
                var cto = EnsureCtoPanel();
                EnsureCtoSidebarPanel().Refresh();
                cto.RefreshScope();
                cto.RefreshWorkersUi();
                cto.RefreshRuntimeOptions();
                body.Content = cto.View;
                _ = Dispatcher.InvokeAsync(cto.FocusComposer, DispatcherPriority.Loaded);
                break;

            case WorkspaceViewKind.ArchivedProjects:
                var archived = EnsureArchivedProjectsPanel();
                archived.Refresh();
                body.Content = archived.View;
                break;

            case WorkspaceViewKind.Settings:
                body.Content = BuildInlineSettingsView(settingsTabIndex);
                break;
        }
    }

    private void UpdateSidebarModeForView()
    {
        if (activeView == WorkspaceViewKind.Cto)
        {
            if (sidebarHeaderBorder is not null)
                sidebarHeaderBorder.Visibility = Visibility.Collapsed;
            var ctoSide = EnsureCtoSidebarPanel();
            ctoSide.Refresh();
            sidebarPrimaryHost.Content = ctoSide.View;
        }
        else
        {
            if (sidebarHeaderBorder is not null)
                sidebarHeaderBorder.Visibility = activeView == WorkspaceViewKind.Projects
                    ? Visibility.Visible
                    : Visibility.Collapsed;
            sidebarPrimaryHost.Content = sidebar;
        }
    }

    private ArchivedProjectsPanel EnsureArchivedProjectsPanel() =>
        archivedProjectsPanel ??= new ArchivedProjectsPanel(
            workspace: state,
            onRestore: RestoreArchivedProject,
            onRemove: project => RemoveProject(project, confirm: true));

    private void UpdateAppearance()
    {
        var palette = WorkspaceTheme.ForMode(state.Preferences.AppearanceMode);
        state.Preferences.Dark = palette.IsNight;
        Ui.ApplyTheme(palette);

        var treeStyle = new Style(typeof(TreeViewItem));
        treeStyle.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(Ui.KeyText)));
        treeStyle.Setters.Add(new Setter(Control.FontFamilyProperty, Ui.SansFont));
        treeStyle.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        treeStyle.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(3, 2, 3, 2)));
        sidebar.ItemContainerStyle = treeStyle;

        var sidebarWidth = Math.Clamp(state.Preferences.SidebarWidth, 150, 380);
        frame.ColumnDefinitions[1].Width = new GridLength(state.Preferences.HideSidebar ? 0 : sidebarWidth);
        frame.ColumnDefinitions[2].Width = new GridLength(state.Preferences.HideSidebar ? 0 : 4);
        sidebarColumnBorder.Visibility = state.Preferences.HideSidebar ? Visibility.Collapsed : Visibility.Visible;
        sidebarResizeSplitter.Visibility = state.Preferences.HideSidebar ? Visibility.Collapsed : Visibility.Visible;
        UpdateSidebarModeForView();

        RenderRail();
        RenderSidebar();
        RenderAgentsPanel();
        RefreshUsageRingVisuals();

        foreach (var pane in panes.Values)
            pane.Appearance();
        foreach (var explorer in explorers.Values)
            explorer.ApplyTheme();
        foreach (var diff in gitDiffs.Values)
            diff.ApplyTheme();
        foreach (var chat in chatables.Values)
            chat.ApplyTheme();
        ctoPanel?.ApplyTheme();
        ctoSidebarPanel?.Refresh();
        archivedProjectsPanel?.ApplyTheme();

        if (activeView == WorkspaceViewKind.Projects)
        {
            if (active is not null)
                RenderSession();
            else
                Welcome();
        }
    }

    private void ToggleDayNightQuick()
    {
        var currentlyNight = Ui.Theme.IsNight;
        state.Preferences.AppearanceMode = currentlyNight
            ? InterfaceAppearanceMode.Day
            : InterfaceAppearanceMode.Night;
        UpdateAppearance();
        QueueSave();
    }

    private void ToggleSidebar()
    {
        state.Preferences.HideSidebar = !state.Preferences.HideSidebar;
        var w = Math.Clamp(state.Preferences.SidebarWidth, 150, 380);
        frame.ColumnDefinitions[1].Width = new GridLength(state.Preferences.HideSidebar ? 0 : w);
        frame.ColumnDefinitions[2].Width = new GridLength(state.Preferences.HideSidebar ? 0 : 4);
        sidebarColumnBorder.Visibility = state.Preferences.HideSidebar ? Visibility.Collapsed : Visibility.Visible;
        sidebarResizeSplitter.Visibility = state.Preferences.HideSidebar ? Visibility.Collapsed : Visibility.Visible;
        if (!state.Preferences.HideSidebar)
            RenderAgentsPanel();
        QueueSave();
    }

    private void Welcome()
    {
        ParkBrowsers(body);
        var panel = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            MaxWidth = 420
        };

        var iconImg = new Image
        {
            Source = Ui.CreateAppWindowIcon(),
            Width = 56,
            Height = 56,
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 14)
        };
        RenderOptions.SetBitmapScalingMode(iconImg, BitmapScalingMode.HighQuality);
        panel.Children.Add(iconImg);

        var heading = Ui.Label(AppChannel.Title, size: 28, bold: true);
        heading.HorizontalAlignment = HorizontalAlignment.Center;
        panel.Children.Add(heading);

        var machineTag = Ui.Label(ActiveMachineDisplayTitle(), size: 12, muted: true, mono: true);
        machineTag.HorizontalAlignment = HorizontalAlignment.Center;
        machineTag.Margin = new Thickness(0, 4, 0, 18);
        panel.Children.Add(machineTag);

        var actions = new WrapPanel { HorizontalAlignment = HorizontalAlignment.Center };
        actions.Children.Add(Ui.PrimaryButton("Ouvrir un dossier…", () => _ = AddProject(null, create: false)));
        actions.Children.Add(Ui.Button("Nouveau projet…", () => _ = AddProject(null, create: true)));
        actions.Children.Add(Ui.Button("Nouveau terminal", NewHomeTerminal));
        actions.Children.Add(Ui.Button("Ouvrir CTO", () => SwitchView(WorkspaceViewKind.Cto)));
        panel.Children.Add(actions);

        body.Content = panel;
    }

    private void SelectSession(SessionState session, bool updateSidebar = true, Guid? paneId = null, Guid? dockTabId = null)
    {
        if (floating.TryGetValue(session.Id, out var window))
        {
            window.Activate();
            return;
        }

        if (activeView != WorkspaceViewKind.Projects)
        {
            activeView = WorkspaceViewKind.Projects;
            RenderRail();
        }

        active = session;
        state.SelectedSession = session.Id;

        if (!BelongsToMachine(session.Location, state.ActiveConnectionId, state.ActiveDistribution))
        {
            state.ActiveConnectionId = session.Location.ConnectionId;
            state.ActiveDistribution = session.Location.Kind == HostKind.Wsl ? session.Location.Distribution : null;
            RenderRail();
            RenderSidebar();
        }

        if (paneId is Guid requestedPane)
        {
            var tab = session.Tabs.FirstOrDefault(t => t.Root.Panes().Any(p => p.Id == requestedPane));
            if (tab is not null)
            {
                session.SelectedTab = tab.Id;
                tab.SelectedPane = requestedPane;
                DockLayout.Ensure(session);
                DockLayout.Select(session, tab.Id);
            }
        }
        else if (dockTabId is Guid requestedTab)
        {
            DockLayout.Ensure(session);
            DockLayout.Select(session, requestedTab);
        }

        RenderSession();
        if (updateSidebar && sidebarRows.TryGetValue(session.Id, out var row))
            row.IsSelected = true;

        if (session.FocusedDockTab == session.ActiveTab.Id)
            ActivateWhenReady(Pane(session, session.ActiveTab, session.ActiveTab.ActivePane));
        else if (session.FocusedDockTab is Guid chatId && chatables.TryGetValue(chatId, out var chatPanel))
            _ = Dispatcher.InvokeAsync(chatPanel.FocusComposer, DispatcherPriority.Loaded);

        if (store.IsPrimary && !state.Preferences.HideSidebar)
            _ = RefreshUsage();
        QueueSave();
    }

    private void QueueSave()
    {
        if (closing || saving.IsEnabled)
            return;
        saving.Start();
    }

    private void Save()
    {
        try
        {
            store.Save(state);
            _ = PublishRemoteLayouts();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Report(error.Message);
        }
    }

    private async void OnClosing(object? sender, CancelEventArgs args)
    {
        if (shutdownComplete)
            return;
        args.Cancel = true;
        if (closing)
            return;
        if (controlBusy || changing.Count > 0)
        {
            Report($"{AppChannel.Title} is finishing a workspace operation.");
            return;
        }

        closing = true;
        saving.Stop();
        usageClock.Stop();
        agentsClock.Stop();

        if (OperatingSystem.IsWindows() && systemEventsSubscribed)
        {
            SystemEvents.UserPreferenceChanged -= OnSystemUserPreferenceChanged;
            systemEventsSubscribed = false;
        }

        await RecoverLiveWslThreads();

        try
        {
            store.Save(state);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            if (MessageBox.Show(
                    this,
                    error.Message + "\n\nClose without saving?",
                    Title,
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning) != MessageBoxResult.Yes)
            {
                closing = false;
                agentsClock.Start();
                if (store.IsPrimary)
                    usageClock.Start();
                return;
            }
        }

        try
        {
            if (browserProfile is not null &&
                browsers.Values.Select(static browser => browser.Core).FirstOrDefault(static core => core is not null) is { } core)
            {
                await browserProfile.FlushSession(core.CookieManager).WaitAsync(TimeSpan.FromSeconds(2));
            }
        }
        catch
        {
            // Best-effort cookie flush on shutdown.
        }

        reconnectMonitor.Dispose();
        foreach (var pane in panes.Values)
            pane.Dispose();
        foreach (var session in state.Sessions)
            DisposeSessionTabs(session, detachRemoteChatableOnly: true);

        ctoPanel?.Dispose();
        ctoWorkerManager?.Dispose();
        control?.Dispose();

        shutdownComplete = true;
        _ = Dispatcher.InvokeAsync(Close, DispatcherPriority.Send);
    }

    private void Report(string? text)
    {
        feedback.Text = text ?? "";
        feedbackBorder.Visibility = string.IsNullOrWhiteSpace(text) ? Visibility.Collapsed : Visibility.Visible;
    }

    private void OpenUrl(string url)
    {
        if (string.IsNullOrWhiteSpace(url))
            return;
        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch (Win32Exception error)
        {
            Report(error.Message);
        }
    }

    private void RevealLocationInExplorer(ExecutionLocation location, SessionState? fallbackSession = null)
    {
        if (location.Kind == HostKind.Ssh)
        {
            var targetSession = fallbackSession
                ?? state.Sessions.FirstOrDefault(s => s.Location.Kind == HostKind.Ssh && s.Location.ConnectionId == location.ConnectionId);
            if (targetSession is not null)
            {
                SelectSession(targetSession);
                OpenExplorer(targetSession, null);
            }
            return;
        }

        var winPath = location.Kind == HostKind.Wsl
            ? WslPaths.ToWindowsPath(location.Directory, location.Distribution)
            : AppChannel.ExpandHome(location.Directory);

        if (string.IsNullOrWhiteSpace(winPath) || winPath.Any(char.IsControl))
            return;

        try
        {
            var explorerExe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            var start = new ProcessStartInfo(explorerExe) { UseShellExecute = false };
            if (File.Exists(winPath))
                start.ArgumentList.Add("/select," + winPath);
            else
                start.ArgumentList.Add(winPath);
            Process.Start(start);
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
    }

    private void OpenTerminalLink(SessionState session, string address)
    {
        if (!Uri.TryCreate(address, UriKind.Absolute, out var url) || !url.IsFile)
        {
            OpenUrl(address);
            return;
        }

        if (session.Location.Kind == HostKind.Ssh)
        {
            OpenExplorer(session, null);
            if (explorers.TryGetValue(session.Id, out var explorer))
                explorer.OpenLink(session.Location with { Directory = Uri.UnescapeDataString(url.AbsolutePath) });
            return;
        }

        var path = session.Location.Kind == HostKind.Wsl
            ? WslPaths.ToWindowsPath(Uri.UnescapeDataString(url.AbsolutePath), session.Location.Distribution)
            : url.LocalPath;
        if (string.IsNullOrWhiteSpace(path) || !Path.IsPathFullyQualified(path) || path.Any(char.IsControl))
            return;

        try
        {
            var start = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"))
            {
                UseShellExecute = false
            };
            start.ArgumentList.Add(File.Exists(path) ? "/select," + path : path);
            Process.Start(start);
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
    }

    private void HandleShortcut(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        var modifiers = Keyboard.Modifiers;
        if (!modifiers.HasFlag(ModifierKeys.Control))
            return;

        var shortcut = Shortcuts.FirstOrDefault(candidate =>
        {
            var gesture = ShortcutFor(candidate.Name);
            return gesture.Key == key && gesture.Modifiers == modifiers;
        });
        if (shortcut is null)
            return;

        switch (shortcut.Name)
        {
            case "Quick terminal":
                NewHomeTerminal();
                break;
            case "New terminal":
                NewTerminal();
                break;
            case "New window":
                OpenStandalone();
                break;
            case "New tab":
                AddTerminalTab();
                break;
            case "Split right":
                Split(false);
                break;
            case "Split down":
                Split(true);
                break;
            case "Close pane":
                _ = ClosePane();
                break;
            case "Close tab":
                _ = CloseTab();
                break;
            case "Sidebar":
                ToggleSidebar();
                break;
            default:
                if (shortcut.Name.StartsWith("Agent ", StringComparison.Ordinal) &&
                    int.TryParse(shortcut.Name.AsSpan(6), out var agentNumber))
                {
                    var ordered = SidebarAgentsAggregator.OrderedForShortcuts(
                        BuildLiveAgentEntries(),
                        state.Preferences.SidebarAgentsSortRecent);
                    if (SidebarAgentsAggregator.GetShortcutTarget(ordered, agentNumber) is { } target)
                        JumpToAgent(target);
                }
                break;
        }
        e.Handled = true;
    }
}
