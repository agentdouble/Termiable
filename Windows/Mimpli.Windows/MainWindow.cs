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
using Mimpli.Windows.Voice;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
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

    // Rail, sidebar and page
    private readonly Grid frame = new();
    private readonly StackPanel railTopStack = new() { Margin = new Thickness(0, 7, 0, 4) };
    private readonly StackPanel railBottomStack = new() { Margin = new Thickness(0, 4, 0, 8) };
    private readonly Border sidebarColumnBorder = new() { BorderThickness = new Thickness(0, 0, 1, 0) };
    private readonly ContentControl sidebarPrimaryHost = new();
    private readonly GridSplitter sidebarResizeSplitter = new()
    {
        Width = 5,
        HorizontalAlignment = HorizontalAlignment.Right,
        VerticalAlignment = VerticalAlignment.Stretch,
        Background = Brushes.Transparent,
        ShowsPreview = true,
        ResizeDirection = GridResizeDirection.Columns,
        ResizeBehavior = GridResizeBehavior.CurrentAndNext
    };
    private Border? sidebarHeader;
    private readonly ContentControl sidebarNewIcon = new() { Focusable = false, VerticalAlignment = VerticalAlignment.Center };
    private readonly Grid sidebarLayoutGrid = new();
    private readonly TreeView sidebar = new()
    {
        Style = Ui.ShellStyle("SidebarTree"),
        Padding = new Thickness(0, 2, 0, 8)
    };
    private readonly GridSplitter agentsSplitter = new()
    {
        Height = 5,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        VerticalAlignment = VerticalAlignment.Top,
        Background = Brushes.Transparent,
        ShowsPreview = true,
        ResizeDirection = GridResizeDirection.Rows,
        ResizeBehavior = GridResizeBehavior.PreviousAndCurrent
    };
    private readonly Border agentsPanelBorder = new() { BorderThickness = new Thickness(0, 1, 0, 0) };
    private readonly ScrollViewer agentsListScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
    };
    private readonly StackPanel agentsListStack = new() { Margin = new Thickness(6, 0, 6, 6) };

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

    /// <param name="dictationEngine">Stands in for the microphone and the speech model, in self-tests.</param>
    /// <param name="agentCatalog">Stands in for the models of the accounts of this PC, in previews and self-tests.</param>
    internal MainWindow(WorkspaceStore store, DictationEngine? dictationEngine = null, CtoAgentCatalog? agentCatalog = null)
    {
        this.agentCatalog = agentCatalog;
        this.store = store;
        dictation = new DictationService(Dispatcher, dictationEngine);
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
        StartGlobalDictation();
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
        UseLayoutRounding = true;
        InstallWindowChrome();

        frame.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });
        frame.ColumnDefinitions.Add(new ColumnDefinition { MaxWidth = 420 });
        frame.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 390 });
        frame.RowDefinitions.Add(new RowDefinition { Height = new GridLength(BandHeight) });
        frame.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var band = BuildTopBand();
        Grid.SetColumnSpan(band, 2);
        frame.Children.Add(band);

        var rail = BuildRailColumn();
        Grid.SetRow(rail, 1);
        frame.Children.Add(rail);

        BuildSidebarColumn();
        Grid.SetRow(sidebarColumnBorder, 1);
        Grid.SetColumn(sidebarColumnBorder, 1);
        frame.Children.Add(sidebarColumnBorder);

        // Hidden browsers wait behind the page, so WebView2 keeps its window.
        Grid.SetColumn(parking, 2);
        Grid.SetRowSpan(parking, 2);
        Panel.SetZIndex(parking, -1);
        KeyboardNavigation.SetTabNavigation(parking, KeyboardNavigationMode.None);
        frame.Children.Add(parking);

        var page = new Border { Child = body };
        page.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
        Grid.SetColumn(page, 2);
        Grid.SetRowSpan(page, 2);
        frame.Children.Add(page);

        sidebarResizeSplitter.DragCompleted += (_, _) =>
        {
            if (state.Preferences.HideSidebar) return;
            state.Preferences.SidebarWidth = Math.Clamp(frame.ColumnDefinitions[1].ActualWidth, 150, 380);
            ApplySidebarWidth();
            QueueSave();
        };
        Grid.SetColumn(sidebarResizeSplitter, 1);
        Grid.SetRow(sidebarResizeSplitter, 1);
        frame.Children.Add(sidebarResizeSplitter);

        var caption = BuildCaptionButtons();
        Grid.SetColumn(caption, 2);
        Panel.SetZIndex(caption, 10);
        frame.Children.Add(caption);

        chromeRoot.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        chromeRoot.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        chromeRoot.Children.Add(frame);
        BuildFeedbackBar();
        Grid.SetRow(feedbackBorder, 1);
        chromeRoot.Children.Add(feedbackBorder);
        Content = chromeRoot;

        BuildUsageMeters();

        sidebar.SelectedItemChanged += (_, e) =>
        {
            if (!updatingSidebar && (e.NewValue as TreeViewItem)?.Tag is SessionState session)
                SelectSession(session, updateSidebar: false);
        };
    }

    private void BuildFeedbackBar()
    {
        feedbackBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        feedbackBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        feedback.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        feedback.VerticalAlignment = VerticalAlignment.Center;
        var row = new DockPanel();
        var close = Ui.IconButton(Icons.Close, () => Report(null), "Masquer", iconSize: 11, size: 22);
        DockPanel.SetDock(close, Dock.Right);
        row.Children.Add(close);
        row.Children.Add(feedback);
        feedbackBorder.Child = row;
    }

    private Border BuildRailColumn()
    {
        var rail = new Border { BorderThickness = new Thickness(0, 0, 1, 0) };
        rail.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        rail.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var column = new DockPanel();
        DockPanel.SetDock(railBottomStack, Dock.Bottom);
        column.Children.Add(railBottomStack);
        column.Children.Add(new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Hidden,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Focusable = false,
            Content = railTopStack
        });
        rail.Child = column;
        return rail;
    }

    private void BuildSidebarColumn()
    {
        sidebarColumnBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        sidebarColumnBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var column = new DockPanel();
        column.Children.Add(BuildSidebarColumnHeader());

        sidebarLayoutGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star), MinHeight = 80 });
        sidebarLayoutGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(AgentsHeaderHeight + 1) });
        sidebarPrimaryHost.Content = sidebar;
        sidebarPrimaryHost.Focusable = false;
        sidebarLayoutGrid.Children.Add(sidebarPrimaryHost);

        BuildAgentsPanel();
        Grid.SetRow(agentsPanelBorder, 1);
        sidebarLayoutGrid.Children.Add(agentsPanelBorder);

        agentsSplitter.DragCompleted += (_, _) =>
        {
            state.Preferences.SidebarAgentsHeight = Math.Clamp(sidebarLayoutGrid.RowDefinitions[1].ActualHeight, 90, 520);
            RenderAgentsPanel();
            QueueSave();
        };
        Grid.SetRow(agentsSplitter, 1);
        sidebarLayoutGrid.Children.Add(agentsSplitter);

        column.Children.Add(sidebarLayoutGrid);
        sidebarColumnBorder.Child = column;
    }

    private void ApplySidebarWidth()
    {
        var hidden = state.Preferences.HideSidebar;
        frame.ColumnDefinitions[1].Width = new GridLength(hidden ? 0 : Math.Clamp(state.Preferences.SidebarWidth, 150, 380));
        sidebarColumnBorder.Visibility = hidden ? Visibility.Collapsed : Visibility.Visible;
        sidebarResizeSplitter.Visibility = sidebarColumnBorder.Visibility;
        if (appMenuButton is not null)
            appMenuButton.Visibility = sidebarColumnBorder.Visibility;
        RenderBandTitle();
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
        if (sidebarHeader is not null)
            sidebarHeader.Visibility = activeView == WorkspaceViewKind.Cto ? Visibility.Collapsed : Visibility.Visible;
        if (activeView == WorkspaceViewKind.Cto)
        {
            var ctoSide = EnsureCtoSidebarPanel();
            ctoSide.Refresh();
            sidebarPrimaryHost.Content = ctoSide.View;
        }
        else
        {
            sidebarPrimaryHost.Content = sidebar;
        }
        MarkCurrentSession();
    }

    private ArchivedProjectsPanel EnsureArchivedProjectsPanel() =>
        archivedProjectsPanel ??= new ArchivedProjectsPanel(
            workspace: state,
            onRestore: RestoreArchivedProject,
            onRemove: project => RemoveProject(project, confirm: true),
            machineColor: MachineColor);

    private void UpdateAppearance()
    {
        var palette = WorkspaceTheme.ForMode(state.Preferences.AppearanceMode);
        state.Preferences.Dark = palette.IsNight;
        Ui.ApplyTheme(palette);

        foreach (Window window in Application.Current.Windows)
            Ui.ThemeTitleBar(window);
        ApplySidebarWidth();
        UpdateSidebarModeForView();

        RenderRail();
        RenderSidebar();
        RenderAgentsPanel();
        RefreshUsageMeters();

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

    private void ToggleSidebar()
    {
        state.Preferences.HideSidebar = !state.Preferences.HideSidebar;
        ApplySidebarWidth();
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
            VerticalAlignment = VerticalAlignment.Center
        };
        var heading = Ui.Label("Aucune session", size: 18, mono: true);
        heading.FontWeight = FontWeights.Medium;
        heading.HorizontalAlignment = HorizontalAlignment.Center;
        heading.Margin = new Thickness(0, 0, 0, 14);
        panel.Children.Add(heading);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center };
        actions.Children.Add(Ui.PrimaryButton("Nouvelle session", NewHomeTerminal));
        actions.Children.Add(Ui.Button("Ouvrir un dossier…", () => _ = AddProject(null, create: false)));
        panel.Children.Add(actions);

        body.Content = panel;
        MarkCurrentSession();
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
            UpdateSidebarModeForView();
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
        MarkCurrentSession();
        RenderAgentsPanel();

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
            Report($"{AppChannel.Title} termine une opération en cours.");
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
                    error.Message + "\n\nFermer sans enregistrer ?",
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

        globalDictation?.Dispose();
        ctoPanel?.Dispose();
        dictation.Dispose();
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
        // The settings are listening for a new combination: it must not also run a command.
        if (choosingGlobalShortcut)
            return;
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
            case "Dictation":
                if (activeView != WorkspaceViewKind.Cto)
                    SwitchView(WorkspaceViewKind.Cto);
                EnsureCtoPanel().ToggleDictation();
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
