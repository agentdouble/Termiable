using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Mimpli.Windows.Browser;
using Mimpli.Windows.Explorer;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly Dictionary<Guid, BrowserPane> browsers = [];
    private readonly Dictionary<Guid, FileExplorerPanel> explorers = [];
    private readonly Canvas parking = new() { IsHitTestVisible = false, Opacity = 0, ClipToBounds = true };
    private BrowserProfile? browserProfile;
    private const string DockFormat = "Mimpli.DockTab";
    private Point tabDragOrigin;

    private FrameworkElement BuildDock(SessionState session, DockNode node)
    {
        if (node.Split is { } split)
            return BuildSplit(split.Vertical, split.Fraction, BuildDock(session, split.First), BuildDock(session, split.Second),
                ratio => { split.Fraction = ratio; QueueSave(); });

        var group = new DockPanel { AllowDrop = true, Background = Brushes.Transparent };
        var header = new DockPanel();
        var add = Ui.Button("+", () => { }, "New tab");
        add.Click += (_, _) =>
        {
            var terminal = Ui.Item("Terminal", () => AddTerminalTab(session, node));
            var chrome = Ui.Item("Chrome", () => AddBrowser(session, node));
            chrome.IsEnabled = session.Location.Kind != HostKind.Ssh;
            Ui.Menu(add, terminal, chrome, Ui.Item("File Explorer", () => OpenExplorer(session, node)));
        };
        DockPanel.SetDock(add, Dock.Right);
        header.Children.Add(add);
        var strip = new StackPanel { Orientation = Orientation.Horizontal };
        var scroll = new ScrollViewer { Content = strip, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled };
        header.Children.Add(scroll);
        DockPanel.SetDock(header, Dock.Top);
        group.Children.Add(header);
        foreach (var id in node.Tabs) strip.Children.Add(TabButton(session, node, id));
        var content = new Border { BorderThickness = new Thickness(2), BorderBrush = Brushes.Transparent, AllowDrop = true };
        group.Children.Add(content);
        content.DragOver += (sender, e) =>
        {
            if (!UpdateDrag(session, e, out _)) return;
            content.BorderBrush = Ui.Brush(0x668ac9);
        };
        content.DragLeave += (_, _) => content.BorderBrush = Brushes.Transparent;
        content.Drop += (_, e) =>
        {
            content.BorderBrush = Brushes.Transparent;
            if (!UpdateDrag(session, e, out var tab)) return;
            DockLayout.Move(session, tab, node, DropZone(e.GetPosition(content), content.RenderSize), null);
            RedrawSession(session);
            QueueSave();
        };
        if (node.Selected is not Guid selected) return group;
        if (session.Tabs.FirstOrDefault(tab => tab.Id == selected) is { } terminalTab)
            content.Child = BuildPane(session, terminalTab, terminalTab.Root);
        else if (session.BrowserTabs.FirstOrDefault(tab => tab.Id == selected) is { } chromeTab)
        {
            var page = Browser(session, chromeTab);
            Detach(page.View);
            page.View.ClearValue(WidthProperty);
            page.View.ClearValue(HeightProperty);
            content.Child = page.View;
            if (page.View.IsLoaded) _ = OpenBrowser(page);
            else
            {
                RoutedEventHandler? loaded = null;
                loaded = (_, _) =>
                {
                    page.View.Loaded -= loaded;
                    _ = OpenBrowser(page);
                };
                page.View.Loaded += loaded;
            }
        }
        else if (session.Explorer.Open && session.Explorer.Id == selected)
        {
            if (!explorers.TryGetValue(session.Id, out var explorer))
            {
                explorer = new FileExplorerPanel(this, session, state, store, QueueSave);
                explorer.View.GotKeyboardFocus += (_, _) => { DockLayout.Select(session, session.Explorer.Id); QueueSave(); };
                explorers.Add(session.Id, explorer);
            }
            Detach(explorer.View);
            content.Child = explorer.View;
        }
        return group;
    }

    private Button TabButton(SessionState session, DockNode node, Guid id)
    {
        var terminal = session.Tabs.FirstOrDefault(tab => tab.Id == id);
        var chrome = session.BrowserTabs.FirstOrDefault(tab => tab.Id == id);
        var label = terminal?.Name ?? chrome?.Title ?? "File Explorer";
        var button = Ui.Button(label, () =>
        {
            DockLayout.Select(session, id);
            RedrawSession(session);
            if (terminal is not null) ActivateWhenReady(Pane(session, terminal, terminal.ActivePane));
            QueueSave();
        });
        button.MaxWidth = 200;
        button.FontWeight = node.Selected == id ? FontWeights.Bold : FontWeights.Normal;
        button.ToolTip = chrome?.Url ?? label;
        button.AllowDrop = true;
        button.PreviewMouseLeftButtonDown += (_, e) => tabDragOrigin = e.GetPosition(this);
        button.MouseMove += (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed) return;
            var point = e.GetPosition(this);
            if (Math.Abs(point.X - tabDragOrigin.X) < SystemParameters.MinimumHorizontalDragDistance &&
                Math.Abs(point.Y - tabDragOrigin.Y) < SystemParameters.MinimumVerticalDragDistance) return;
            DragDrop.DoDragDrop(button, new DataObject(DockFormat, new TabDrag(session.Id, id)), DragDropEffects.Move);
        };
        button.DragOver += (sender, e) => UpdateDrag(session, e, out _);
        button.Drop += (_, e) =>
        {
            if (!UpdateDrag(session, e, out var moved)) return;
            var index = node.Tabs.IndexOf(id);
            var right = e.GetPosition(button).X >= button.ActualWidth / 2;
            Guid? before = right ? index + 1 < node.Tabs.Count ? node.Tabs[index + 1] : null : id;
            DockLayout.Move(session, moved, node, DropEdge.Center, before);
            RedrawSession(session);
            QueueSave();
        };
        var menu = new ContextMenu();
        if (terminal is not null)
        {
            menu.Items.Add(Ui.Item("Rename…", () =>
            {
                if (Ui.Ask(this, "Rename tab", "Name", terminal.Name) is not { } name) return;
                terminal.Name = name;
                RedrawSession(session);
                QueueSave();
            }));
            if (session.Tabs.Count > 1) menu.Items.Add(Ui.Item("Close tab", () => _ = CloseTab(terminal, session)));
        }
        else menu.Items.Add(Ui.Item("Close tab", () => CloseDockTab(session, id)));
        button.ContextMenu = menu;
        if (chrome is not null) browserLabels[chrome.Id] = button;
        return button;
    }

    private readonly Dictionary<Guid, Button> browserLabels = [];
    private sealed record TabDrag(Guid Session, Guid Tab);

    private static bool UpdateDrag(SessionState session, DragEventArgs e, out Guid id)
    {
        id = default;
        if (e.Data.GetData(DockFormat) is not TabDrag data || data.Session != session.Id) return false;
        id = data.Tab;
        e.Effects = DragDropEffects.Move;
        e.Handled = true;
        return true;
    }

    private static DropEdge DropZone(Point point, Size size)
    {
        var horizontal = point.X / Math.Max(1, size.Width);
        var vertical = point.Y / Math.Max(1, size.Height);
        var margin = Math.Min(Math.Min(horizontal, 1 - horizontal), Math.Min(vertical, 1 - vertical));
        if (margin > 0.23) return DropEdge.Center;
        if (margin == horizontal) return DropEdge.Left;
        if (margin == 1 - horizontal) return DropEdge.Right;
        return margin == vertical ? DropEdge.Top : DropEdge.Bottom;
    }

    private void ParkBrowsers(DependencyObject parent)
    {
        foreach (var page in browsers.Values)
        {
            if (!page.View.IsDescendantOf(parent)) continue;
            Park(page);
        }
    }

    private void Park(BrowserPane page)
    {
        Detach(page.View);
        page.View.Width = 850;
        page.View.Height = 620;
        parking.Children.Add(page.View);
    }

    private BrowserPane Browser(SessionState session, BrowserTabState model)
    {
        if (browsers.TryGetValue(model.Id, out var page)) return page;
        browserProfile ??= new BrowserProfile(store.DirectoryPath);
        page = new BrowserPane(model, browserProfile, async owner =>
        {
            var group = DockLayout.Find(DockLayout.Ensure(session), model.Id)!;
            var popup = new BrowserTabState { OwnerPaneId = owner };
            session.BrowserTabs.Add(popup);
            group.Tabs.Add(popup.Id);
            var child = Browser(session, popup);
            Park(child);
            await child.Open(popupWindow: true);
            RedrawSession(session);
            QueueSave();
            return child;
        }, () =>
        {
            if (browserLabels.TryGetValue(model.Id, out var label))
            {
                label.Content = model.Title;
                label.ToolTip = model.Url;
            }
            QueueSave();
        }, () => { DockLayout.Select(session, model.Id); QueueSave(); });
        browsers[model.Id] = page;
        return page;
    }

    private static async Task OpenBrowser(BrowserPane browser)
    {
        try { await browser.Open(); }
        catch (Exception error) { browser.Report(error.GetBaseException().Message); }
    }

    private void AddBrowser(SessionState session, DockNode? group)
    {
        if (session.Location.Kind == HostKind.Ssh) return;
        var model = new BrowserTabState { OwnerPaneId = session.ActiveTab.ActivePane.Id };
        session.BrowserTabs.Add(model);
        DockLayout.Insert(session, group, model.Id);
        RedrawSession(session);
        QueueSave();
    }

    private void OpenExplorer(SessionState session, DockNode? group)
    {
        session.Explorer.Open = true;
        if (session.Dock is { } root && DockLayout.Find(root, session.Explorer.Id) is { })
            DockLayout.Select(session, session.Explorer.Id);
        else
            DockLayout.Insert(session, group, session.Explorer.Id);
        RedrawSession(session);
        QueueSave();
    }

    private void CloseDockTab(SessionState session, Guid id)
    {
        if (session.Explorer.Id == id)
        {
            session.Explorer.Open = false;
        }
        else if (session.BrowserTabs.FirstOrDefault(tab => tab.Id == id) is { } model)
        {
            session.BrowserTabs.Remove(model);
            if (browsers.Remove(model.Id, out var page))
            {
                Detach(page.View);
                _ = DisposeBrowser(page);
            }
            browserLabels.Remove(model.Id);
        }
        DockLayout.Close(session, id);
        RedrawSession(session);
        QueueSave();
    }

    private void DisposeSessionTabs(SessionState session)
    {
        if (explorers.Remove(session.Id, out var explorer)) explorer.Dispose();
        foreach (var tab in session.BrowserTabs)
        {
            if (browsers.Remove(tab.Id, out var page)) { Detach(page.View); _ = DisposeBrowser(page); }
            browserLabels.Remove(tab.Id);
        }
    }

    private async Task DisposeBrowser(BrowserPane page)
    {
        try
        {
            if (!closing && browserProfile is not null && browsers.Count == 0 && page.Core is { } core)
                await browserProfile.FlushSession(core.CookieManager).WaitAsync(TimeSpan.FromSeconds(2));
        }
        catch (Exception) { }
        finally { page.Dispose(); }
    }
}
