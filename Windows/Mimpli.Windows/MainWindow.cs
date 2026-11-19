using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Workspace;
using Mimpli.Windows.Control;

namespace Mimpli.Windows;

internal sealed partial class MainWindow : Window
{
    private readonly WorkspaceStore store;
    private readonly WorkspaceState state;
    private readonly DispatcherTimer saving;
    private readonly TreeView sidebar = new() { BorderThickness = new Thickness(0), Background = Brushes.Transparent,
        Padding = new Thickness(7, 5, 7, 8) };
    private readonly ContentControl body = new();
    private readonly TextBlock feedback = new() { Margin = new Thickness(8, 2, 8, 2), TextWrapping = TextWrapping.Wrap };
    private readonly Grid frame = new();
    private readonly WindowArtwork artwork = new();
    private readonly Dictionary<Guid, TerminalPane> panes = [];
    private readonly Dictionary<Guid, Window> floating = [];
    private readonly Dictionary<Guid, TreeViewItem> sidebarRows = [];
    private SessionState? active;
    private bool closing;
    private bool shutdownComplete;
    private bool updatingSidebar;

    internal MainWindow(WorkspaceStore store)
    {
        this.store = store;
        state = store.Load();
        Title = AppChannel.Title;
        Width = 1220;
        Height = 790;
        MinWidth = 720;
        MinHeight = 420;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        saving = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(350) };
        saving.Tick += (_, _) => { saving.Stop(); Save(); };
        SetupWindow();
        UpdateAppearance();
        RenderSidebar();
        Loaded += (_, _) =>
        {
            StartControl();
            var selected = state.Sessions.FirstOrDefault(session => session.Id == state.SelectedSession);
            if (selected is not null) SelectSession(selected);
            else Welcome();
            if (store.IsPrimary)
            {
                usageClock.Start();
                _ = RefreshUsage();
            }
        };
        PreviewKeyDown += HandleShortcut;
        Closing += OnClosing;
    }

    private void SetupWindow()
    {
        var outer = new DockPanel();
        var layers = new Grid();
        layers.Children.Add(artwork);
        layers.Children.Add(outer);
        Content = layers;
        var icon = new Uri(Path.Combine(AppContext.BaseDirectory, "Artwork", "Mimpli.ico"));
        Icon = System.Windows.Media.Imaging.BitmapFrame.Create(icon);
        var menu = new Menu { Padding = new Thickness(4, 3, 4, 3) };
        DockPanel.SetDock(menu, Dock.Top);
        outer.Children.Add(menu);
        var file = new MenuItem { Header = "_File" };
        file.Items.Add(Ui.Item("New terminal", NewTerminal, "Ctrl+Shift+N"));
        file.Items.Add(Ui.Item("New terminal window", OpenStandalone, "Ctrl+Alt+N"));
        file.Items.Add(Ui.Item("New project…", () => _ = AddProject(null, true)));
        file.Items.Add(Ui.Item("Existing folder…", () => _ = AddProject(null, false)));
        file.Items.Add(Ui.Item("New space…", NewSpace));
        file.Items.Add(new Separator());
        file.Items.Add(Ui.Item("Exit", Close));
        menu.Items.Add(file);
        var terminal = new MenuItem { Header = "_Terminal" };
        terminal.Items.Add(Ui.Item("New tab", AddTerminalTab, "Ctrl+Shift+T"));
        terminal.Items.Add(Ui.Item("Split right", () => Split(false), "Ctrl+Shift+D"));
        terminal.Items.Add(Ui.Item("Split down", () => Split(true), "Ctrl+Alt+D"));
        terminal.Items.Add(Ui.Item("Close pane", () => _ = ClosePane(), "Ctrl+Shift+K"));
        terminal.Items.Add(Ui.Item("Close tab", () => _ = CloseTab(), "Ctrl+Shift+W"));
        terminal.Items.Add(new Separator());
        terminal.Items.Add(Ui.Item("Restart pane", RestartPane));
        terminal.Items.Add(Ui.Item("Copy", () => ActivePane()?.Copy(), "Ctrl+Shift+C"));
        terminal.Items.Add(Ui.Item("Paste", () => ActivePane()?.Paste(), "Ctrl+Shift+V"));
        menu.Items.Add(terminal);
        var view = new MenuItem { Header = "_View" };
        view.Items.Add(Ui.Item("Sidebar", ToggleSidebar, "Ctrl+Shift+B"));
        view.Items.Add(Ui.Item("Agents", Agents));
        view.Items.Add(Ui.Item("Settings", Settings));
        menu.Items.Add(view);
        DockPanel.SetDock(feedback, Dock.Bottom);
        feedback.Visibility = Visibility.Collapsed;
        outer.Children.Add(feedback);
        outer.Children.Add(frame);
        frame.ColumnDefinitions.Add(new() { Width = new GridLength(252), MinWidth = 0 });
        frame.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        var left = new DockPanel();
        Grid.SetColumn(left, 0);
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(6, 4, 6, 4) };
        controls.Children.Add(Ui.Button("☰", ToggleSidebar, "Sidebar"));
        var add = Ui.Button("+ New", () => { });
        add.Click += (_, _) => Ui.Menu(add, Ui.Item("Space…", NewSpace),
            Ui.Item("New project…", () => _ = AddProject(null, true)),
            Ui.Item("Existing folder…", () => _ = AddProject(null, false)),
            Ui.Item("Terminal", () => _ = ChooseTerminal()));
        controls.Children.Add(add);
        DockPanel.SetDock(controls, Dock.Top);
        left.Children.Add(controls);
        var footer = new StackPanel { Margin = new Thickness(6, 4, 6, 7) };
        footer.Children.Add(BuildUsage());
        var footerNavigation = new StackPanel { Orientation = Orientation.Horizontal };
        footerNavigation.Children.Add(Ui.Button("Agents", Agents));
        footerNavigation.Children.Add(Ui.Button("Settings", Settings));
        footer.Children.Add(footerNavigation);
        DockPanel.SetDock(footer, Dock.Bottom);
        left.Children.Add(footer);
        left.Children.Add(sidebar);
        frame.Children.Add(left);
        var main = new DockPanel { Margin = new Thickness(5, 4, 7, 7) };
        Grid.SetColumn(main, 1);
        main.Children.Add(body);
        Grid.SetColumn(parking, 1);
        Panel.SetZIndex(parking, -1);
        KeyboardNavigation.SetTabNavigation(parking, KeyboardNavigationMode.None);
        frame.Children.Add(parking);
        frame.Children.Add(main);
        sidebar.SelectedItemChanged += (_, e) =>
        {
            if (!updatingSidebar && (e.NewValue as TreeViewItem)?.Tag is SessionState session)
                SelectSession(session, updateSidebar: false);
        };
    }

    private void UpdateAppearance()
    {
        var dark = state.Preferences.Dark;
        Background = Ui.Brush(dark ? 0x26364bu : 0xe0e8efu);
        Foreground = Ui.Brush(0xf0e6d3);
        artwork.SetNight(dark);
        var treeStyle = new Style(typeof(TreeViewItem));
        treeStyle.Setters.Add(new Setter(TreeViewItem.ForegroundProperty, Foreground));
        treeStyle.Setters.Add(new Setter(TreeViewItem.PaddingProperty, new Thickness(3, 3, 3, 3)));
        sidebar.ItemContainerStyle = treeStyle;
        frame.ColumnDefinitions[0].Width = new GridLength(state.Preferences.HideSidebar ? 0 : 252);
        foreach (var pane in panes.Values) pane.Appearance();
    }

    private void ToggleSidebar()
    {
        state.Preferences.HideSidebar = !state.Preferences.HideSidebar;
        UpdateAppearance();
        QueueSave();
    }

    private void Welcome()
    {
        ParkBrowsers(body);
        var panel = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        panel.Children.Add(new TextBlock { Text = "Mimpli", FontSize = 38, FontWeight = FontWeights.SemiBold,
            TextAlignment = TextAlignment.Center, Margin = new Thickness(0, 0, 0, 14) });
        panel.Children.Add(Ui.Button("Open a project", () => _ = AddProject(null, false)));
        panel.Children.Add(Ui.Button("New terminal", () => _ = ChooseTerminal()));
        body.Content = panel;
    }

    private void SelectSession(SessionState session, bool updateSidebar = true, Guid? paneId = null)
    {
        if (floating.TryGetValue(session.Id, out var window))
        {
            window.Activate();
            return;
        }
        active = session;
        state.SelectedSession = session.Id;
        if (paneId is Guid requested)
        {
            var tab = session.Tabs.FirstOrDefault(tab => tab.Root.Panes().Any(pane => pane.Id == requested));
            if (tab is not null)
            {
                session.SelectedTab = tab.Id;
                tab.SelectedPane = requested;
                DockLayout.Ensure(session);
                DockLayout.Select(session, tab.Id);
            }
        }
        RenderSession();
        if (updateSidebar && sidebarRows.TryGetValue(session.Id, out var row)) row.IsSelected = true;
        if (session.FocusedDockTab == session.ActiveTab.Id)
            ActivateWhenReady(Pane(session, session.ActiveTab, session.ActiveTab.ActivePane));
        if (store.IsPrimary && !state.Preferences.HideSidebar) _ = RefreshUsage();
        QueueSave();
    }

    private void QueueSave()
    {
        if (closing || saving.IsEnabled) return;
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
        if (shutdownComplete) return;
        args.Cancel = true;
        if (closing) return;
        if (controlBusy || changing.Count > 0)
        {
            Report("Mimpli is finishing a workspace operation.");
            return;
        }
        closing = true;
        saving.Stop();
        usageClock.Stop();
        await RecoverLiveWslThreads();
        try { store.Save(state); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            if (MessageBox.Show(this, error.Message + "\n\nClose without saving?", Title,
                    MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
            {
                closing = false;
                if (store.IsPrimary) usageClock.Start();
                return;
            }
        }
        try
        {
            if (browserProfile is not null && browsers.Values.Select(browser => browser.Core).FirstOrDefault(core => core is not null) is { } core)
                await browserProfile.FlushSession(core.CookieManager).WaitAsync(TimeSpan.FromSeconds(2));
        }
        catch (Exception) { }
        foreach (var pane in panes.Values) pane.Dispose();
        foreach (var session in state.Sessions) DisposeSessionTabs(session);
        control?.Dispose();
        shutdownComplete = true;
        _ = Dispatcher.InvokeAsync(Close, DispatcherPriority.Send);
    }

    private void Report(string? text)
    {
        feedback.Text = text ?? "";
        feedback.Visibility = string.IsNullOrEmpty(text) ? Visibility.Collapsed : Visibility.Visible;
    }

    private void OpenUrl(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
        catch (Win32Exception error) { Report(error.Message); }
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
            ? $"\\\\wsl.localhost\\{session.Location.Distribution}" + Uri.UnescapeDataString(url.AbsolutePath).Replace('/', '\\')
            : url.LocalPath;
        if (!Path.IsPathFullyQualified(path) || path.Any(char.IsControl)) return;
        try
        {
            var start = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"))
            {
                UseShellExecute = false
            };
            start.ArgumentList.Add("/select," + path);
            Process.Start(start);
        }
        catch (Win32Exception error) { Report(error.GetBaseException().Message); }
    }

    private void HandleShortcut(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        var modifiers = Keyboard.Modifiers;
        if (!modifiers.HasFlag(ModifierKeys.Control)) return;
        var shortcut = Shortcuts.FirstOrDefault(candidate =>
        {
            var gesture = ShortcutFor(candidate.Name);
            return gesture.Key == key && gesture.Modifiers == modifiers;
        });
        if (shortcut is null) return;
        switch (shortcut.Name)
        {
            case "New terminal": NewTerminal(); break;
            case "New window": OpenStandalone(); break;
            case "New tab": AddTerminalTab(); break;
            case "Split right": Split(false); break;
            case "Split down": Split(true); break;
            case "Close pane": _ = ClosePane(); break;
            case "Close tab": _ = CloseTab(); break;
            case "Sidebar": ToggleSidebar(); break;
            default:
                var agent = AgentPanes().Skip(shortcut.Name[^1] - '1').FirstOrDefault();
                if (agent.Session is not null) SelectSession(agent.Session, paneId: agent.Pane);
                break;
        }
        e.Handled = true;
    }
}
