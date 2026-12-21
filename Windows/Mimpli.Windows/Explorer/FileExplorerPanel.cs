using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Explorer;

internal sealed class FileExplorerPanel : IDisposable
{
    private readonly Window owner;
    private readonly SessionState session;
    private readonly ExplorerFiles files;
    private readonly ExplorerRecovery recoveryStore;
    private readonly WorkspaceStore store;
    private readonly IReadOnlyList<SshConnection> connections;
    private readonly TreeView tree = new()
    {
        BorderThickness = new Thickness(0),
        Background = Brushes.Transparent,
        Padding = new Thickness(4)
    };
    private readonly TabControl primary = new();
    private readonly TabControl secondary = new();
    private readonly Grid area = new();
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(8, 4, 8, 4) };
    private readonly Dictionary<TreeViewItem, Node> nodes = [];
    private readonly List<EditorDocument> documents = [];
    private readonly DispatcherTimer refresh;
    private readonly Action changed;
    private EditorDocument? active;
    private int openRequest;
    private bool loaded;
    private bool loading;
    private bool disposed;

    internal DockPanel View { get; } = new();
    private sealed record Node(ExecutionLocation Location, bool Directory);

    internal FileExplorerPanel(Window owner, SessionState session, WorkspaceState state, WorkspaceStore store, Action changed)
    {
        this.owner = owner;
        this.session = session;
        this.store = store;
        connections = state.Connections;
        this.changed = changed;
        files = new ExplorerFiles(state.Connections);
        recoveryStore = new ExplorerRecovery(store.DirectoryPath, session.Id);

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        ApplyTreeStyle();

        refresh = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromSeconds(3.5) };
        refresh.Tick += (_, _) => _ = Reload();

        var toolbarBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(6, 4, 6, 4)
        };
        toolbarBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        toolbarBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var toolbar = new StackPanel { Orientation = Orientation.Horizontal };
        toolbar.Children.Add(Ui.FlatButton("⟳ Refresh", () => _ = Reload(), "Refresh file tree"));
        toolbar.Children.Add(Ui.Button("Save", () => _ = Save(), "Save active file (Ctrl+S)"));
        toolbar.Children.Add(Ui.FlatButton("Split Editor", () => _ = SplitEditor(), "Open file in side editor"));
        toolbar.Children.Add(Ui.FlatButton("Close File", CloseActive, "Close active file (Ctrl+W)"));
        toolbarBorder.Child = toolbar;

        DockPanel.SetDock(toolbarBorder, Dock.Top);
        View.Children.Add(toolbarBorder);
        DockPanel.SetDock(status, Dock.Bottom);
        View.Children.Add(status);
        status.Visibility = Visibility.Collapsed;

        area.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(228), MinWidth = 110 });
        area.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(5) });
        area.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 120 });
        area.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(0) });

        var treeBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 1, 0),
            Child = tree
        };
        treeBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        treeBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var splitter = new GridSplitter
        {
            Width = 5,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            Background = Brushes.Transparent,
            ResizeBehavior = GridResizeBehavior.PreviousAndNext
        };

        Grid.SetColumn(treeBorder, 0);
        Grid.SetColumn(splitter, 1);
        Grid.SetColumn(primary, 2);
        Grid.SetColumn(secondary, 3);
        area.Children.Add(treeBorder);
        area.Children.Add(splitter);
        area.Children.Add(primary);
        area.Children.Add(secondary);
        View.Children.Add(area);

        View.Loaded += async (_, _) =>
        {
            ReloadRoots();
            refresh.Start();
            if (loaded) return;
            loaded = true;
            var snapshot = session.Explorer.Documents.ToArray();
            foreach (var document in snapshot)
                await Open(document.File, document.Secondary, pinned: document.Pinned, restore: true);
        };
        View.Unloaded += (_, _) => refresh.Stop();

        tree.SelectedItemChanged += (_, e) =>
        {
            if (e.NewValue is TreeViewItem row && nodes.TryGetValue(row, out var node))
            {
                session.Explorer.SelectedPath = node.Location.Directory;
                if (!node.Directory)
                    _ = Open(node.Location, false, pinned: false);
            }
        };
        tree.MouseDoubleClick += (_, _) =>
        {
            if (tree.SelectedItem is TreeViewItem row && nodes.TryGetValue(row, out var node) && !node.Directory)
                _ = Open(node.Location, false, pinned: true);
        };

        primary.SelectionChanged += (_, _) => ChangeActive(primary);
        secondary.SelectionChanged += (_, _) => ChangeActive(secondary);
        primary.GotKeyboardFocus += (_, _) => ChangeActive(primary);
        secondary.GotKeyboardFocus += (_, _) => ChangeActive(secondary);

        View.PreviewKeyDown += (_, e) =>
        {
            if (Keyboard.Modifiers != ModifierKeys.Control) return;
            if (e.Key == Key.S) _ = Save();
            else if (e.Key == Key.W) CloseActive();
            else return;
            e.Handled = true;
        };
    }

    internal void ApplyTheme()
    {
        ApplyTreeStyle();
        foreach (var doc in documents)
            doc.ApplyTheme();
    }

    private void ApplyTreeStyle()
    {
        var itemStyle = new Style(typeof(TreeViewItem));
        itemStyle.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(Ui.KeyText)));
        itemStyle.Setters.Add(new Setter(Control.FontFamilyProperty, Ui.SansFont));
        itemStyle.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        itemStyle.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(4, 3, 4, 3)));
        tree.ItemContainerStyle = itemStyle;
    }

    internal void ReloadRoots()
    {
        var roots = session.Tabs
            .SelectMany(tab => tab.Root.Panes())
            .Select(pane => session.Location with { Directory = pane.Directory ?? session.Location.Directory })
            .Distinct()
            .ToArray();

        var current = tree.Items.OfType<TreeViewItem>().ToArray();
        foreach (var row in current.Where(row => !roots.Contains(nodes[row].Location)))
        {
            tree.Items.Remove(row);
            Forget(row);
        }
        foreach (var root in roots.Where(root => !current.Any(row => nodes.TryGetValue(row, out var node) && node.Location == root)))
        {
            var row = AddRow(root, true);
            tree.Items.Add(row);
            if (tree.Items.Count == 1)
                row.IsExpanded = true;
        }
    }

    private async Task Reload()
    {
        if (loading || disposed) return;
        loading = true;
        try
        {
            if (session.Location.Kind == HostKind.Ssh)
            {
                var panes = session.Tabs.SelectMany(tab => tab.Root.Panes()).ToArray();
                try
                {
                    var paths = await SshSessions.Directories(session.Location, connections, panes.Select(pane => pane.Id));
                    foreach (var pane in panes)
                    {
                        if (paths.TryGetValue(pane.Id, out var path))
                            pane.Directory = path;
                    }
                }
                catch (Exception error)
                {
                    Report(error.GetBaseException().Message);
                }
            }

            ReloadRoots();
            foreach (var row in nodes.Keys.Where(row => row.IsExpanded).ToArray())
            {
                if (nodes.TryGetValue(row, out var node) && node.Directory)
                    await List(row, node.Location);
            }
        }
        finally
        {
            loading = false;
        }
    }

    private async Task List(TreeViewItem row, ExecutionLocation location)
    {
        try
        {
            var entries = await files.List(location);
            if (disposed || !nodes.ContainsKey(row)) return;
            var previous = row.Items.OfType<TreeViewItem>().Where(nodes.ContainsKey).ToArray();
            if (previous.Select(item => (nodes[item].Location.Directory, nodes[item].Directory))
                    .SequenceEqual(entries.Select(entry => (entry.Path, entry.Directory))) &&
                previous.Length == row.Items.Count)
            {
                return;
            }

            var old = previous.ToDictionary(item => nodes[item].Location.Directory);
            row.Items.Clear();
            foreach (var entry in entries)
            {
                if (!old.Remove(entry.Path, out var child) || nodes[child].Directory != entry.Directory)
                {
                    if (child is not null) Forget(child);
                    child = AddRow(location with { Directory = entry.Path }, entry.Directory);
                }
                row.Items.Add(child);
            }
            foreach (var removed in old.Values)
                Forget(removed);
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    private TreeViewItem AddRow(ExecutionLocation location, bool directory)
    {
        var node = new Node(location, directory);
        var label = location.Name.Length == 0 ? location.Directory : location.Name;
        var prefix = directory ? "▸ " : "  ";
        var row = new TreeViewItem
        {
            Header = directory ? label : label,
            ToolTip = location.Directory,
            AllowDrop = directory
        };
        _ = prefix;
        nodes[row] = node;

        if (directory)
        {
            row.Items.Add(new TreeViewItem { Header = "…" });
            row.Expanded += (_, e) =>
            {
                if (e.Source == row)
                    _ = List(row, location);
            };
        }

        var menu = new ContextMenu();
        if (directory)
        {
            menu.Items.Add(Ui.Item("New File…", () => _ = New(location, false)));
            menu.Items.Add(Ui.Item("New Folder…", () => _ = New(location, true)));
        }
        else
        {
            menu.Items.Add(Ui.Item("Open", () => _ = Open(location, false, pinned: true)));
            menu.Items.Add(Ui.Item("Open to the Side", () => _ = Open(location, true, pinned: true)));
        }

        menu.Items.Add(Ui.Item("Copy Path", () =>
        {
            try { Clipboard.SetText(location.Directory); } catch { }
        }));

        if (location.Kind is HostKind.Local or HostKind.Wsl)
        {
            menu.Items.Add(Ui.Item("Open Externally", () => OpenExternally(location)));
            menu.Items.Add(Ui.Item("Reveal in Explorer", () => RevealInExplorer(location, directory)));
        }

        menu.Opened += (_, _) =>
        {
            if (row.Parent == tree) return;
            if (menu.Items.OfType<MenuItem>().Any(item => item.Header as string == "Rename…")) return;
            menu.Items.Add(new Separator());
            menu.Items.Add(Ui.Item("Rename…", () => _ = Rename(node)));
            var trashLabel = location.UsesWindowsPaths ? "Move to Recycle Bin…" : "Move to Trash…";
            menu.Items.Add(Ui.Item(trashLabel, () => _ = Trash(node)));
        };

        row.ContextMenu = menu;
        var origin = new Point();
        row.PreviewMouseLeftButtonDown += (_, e) => origin = e.GetPosition(row);
        row.MouseMove += (_, e) =>
        {
            if (e.Handled || e.LeftButton != MouseButtonState.Pressed || row.Parent == tree ||
                (e.GetPosition(row) - origin).Length < SystemParameters.MinimumHorizontalDragDistance)
            {
                return;
            }
            e.Handled = true;
            DragDrop.DoDragDrop(row, new DataObject(typeof(Node), node), DragDropEffects.Move);
        };
        row.Drop += (_, e) =>
        {
            if (!directory || e.Data.GetData(typeof(Node)) is not Node source ||
                source.Location.Kind != location.Kind ||
                source.Location.Distribution != location.Distribution ||
                source.Location.ConnectionId != location.ConnectionId ||
                source.Location == location)
            {
                return;
            }
            _ = Move(source, location.Combine(source.Location.Name));
            e.Handled = true;
        };
        return row;
    }

    internal static string? TryResolveHostWindowsPath(ExecutionLocation location)
    {
        if (location.Kind == HostKind.Local)
            return Termiable.Core.Identity.AppChannel.ExpandHome(location.Directory);
        if (location.Kind == HostKind.Wsl && !string.IsNullOrWhiteSpace(location.Distribution) && location.Directory.StartsWith('/'))
            return $"\\\\wsl.localhost\\{location.Distribution}" + location.Directory.Replace('/', '\\');
        return null;
    }

    private void OpenExternally(ExecutionLocation location)
    {
        if (TryResolveHostWindowsPath(location) is not { } winPath) return;
        try
        {
            Process.Start(new ProcessStartInfo(winPath) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            Report(ex.GetBaseException().Message);
        }
    }

    internal static void RevealInExplorer(ExecutionLocation location, bool isDirectory = false)
    {
        if (TryResolveHostWindowsPath(location) is not { } winPath)
            return;
        try
        {
            var explorerExe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            var start = new ProcessStartInfo(explorerExe) { UseShellExecute = false };
            if (isDirectory)
                start.ArgumentList.Add(winPath);
            else
                start.ArgumentList.Add("/select," + winPath);
            Process.Start(start);
        }
        catch
        {
            // Ignore shell launch failure.
        }
    }

    private void Forget(TreeViewItem row)
    {
        foreach (var child in row.Items.OfType<TreeViewItem>())
            Forget(child);
        nodes.Remove(row);
    }

    private async Task New(ExecutionLocation root, bool directory)
    {
        if (Ui.Ask(owner, directory ? "New Folder" : "New File", "Name") is not { } name)
            return;
        try
        {
            ExplorerFiles.ValidateName(name, root.UsesWindowsPaths);
            var location = root with { Directory = root.Combine(name) };
            await files.New(location, directory);
            await Reload();
            if (!directory)
                await Open(location, false, true);
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    private async Task Rename(Node node)
    {
        if (Ui.Ask(owner, "Rename", "Name", node.Location.Name) is not { } name || name == node.Location.Name)
            return;
        try
        {
            ExplorerFiles.ValidateName(name, node.Location.UsesWindowsPaths);
            var path = node.Location.Directory;
            var parentDir = node.Location.UsesWindowsPaths
                ? Path.GetDirectoryName(path)!
                : path[..Math.Max(1, path.LastIndexOf('/'))];
            await Move(node, (node.Location with { Directory = parentDir }).Combine(name));
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    private async Task Move(Node node, string destination)
    {
        if (destination == node.Location.Directory) return;
        try
        {
            await files.Move(node.Location, destination, node.Directory);
            await Reload();
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    private async Task Trash(Node node)
    {
        var actionWord = node.Location.UsesWindowsPaths ? "Recycle Bin" : "Trash";
        if (!Ui.Confirm(owner, "File Explorer", $"Move '{node.Location.Name}' to {actionWord}?", "Move", destructive: true))
            return;
        try
        {
            await files.Trash(node.Location, node.Directory);
            await Reload();
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    internal async Task Open(ExecutionLocation location, bool side, bool pinned, bool restore = false)
    {
        if (disposed) return;
        var request = restore ? openRequest : ++openRequest;
        var control = side ? secondary : primary;
        var present = documents.FirstOrDefault(document => document.Location == location && document.Secondary == side);
        if (present is not null)
        {
            if (pinned) present.Pin();
            control.SelectedItem = present.Tab;
            return;
        }
        try
        {
            var revision = await files.Read(location);
            if (disposed || request != openRequest) return;
            var previous = documents.FirstOrDefault(document => !document.Pinned && !document.Dirty && document.Secondary == side);
            if (previous is not null && !pinned)
                Remove(previous);

            var document = new EditorDocument(
                location,
                revision,
                files,
                recoveryStore,
                Path.Combine(store.DirectoryPath, "ExplorerPreview"),
                side,
                pinned);
            document.Changed += _ => SaveDocuments();
            documents.Add(document);
            control.Items.Add(document.Tab);
            control.SelectedItem = document.Tab;
            active = document;
            UpdateEditors();
            if (!restore)
                SaveDocuments();
            Report(null);
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    internal void OpenLink(ExecutionLocation location) => _ = Open(location, false, pinned: true);

    private void UpdateEditors()
    {
        var open = secondary.Items.Count > 0;
        area.ColumnDefinitions[3].Width = new GridLength(open ? 1 : 0, open ? GridUnitType.Star : GridUnitType.Pixel);
    }

    private void ChangeActive(TabControl control)
    {
        if (documents.FirstOrDefault(document => document.Tab == control.SelectedItem) is { } document)
            active = document;
    }

    private async Task Save()
    {
        try
        {
            if (active is not null)
                await active.Save();
            Report(null);
        }
        catch (Exception error)
        {
            Report(error.Message);
        }
    }

    private async Task SplitEditor()
    {
        if (active is { } document)
            await Open(document.Location, !document.Secondary, pinned: true);
    }

    private void CloseActive()
    {
        if (active is not { } document) return;
        if (document.Dirty && !Ui.Confirm(owner, "File Explorer", $"Discard unsaved changes to '{document.Location.Name}'?", "Discard", destructive: true))
            return;
        Remove(document);
        SaveDocuments();
    }

    private void Remove(EditorDocument document)
    {
        documents.Remove(document);
        (document.Secondary ? secondary : primary).Items.Remove(document.Tab);
        document.Dispose();
        document.ForgetRecovery();
        if (active == document)
            active = documents.LastOrDefault();
        UpdateEditors();
    }

    private void SaveDocuments()
    {
        session.Explorer.Documents = documents
            .Where(document => document.Pinned)
            .Select(document => new ExplorerDocumentState(document.Location, document.Secondary, document.Pinned))
            .ToList();
        changed();
    }

    private void Report(string? message)
    {
        status.Text = message ?? "";
        status.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    public void Dispose()
    {
        disposed = true;
        refresh.Stop();
        foreach (var document in documents)
            document.Dispose();
    }
}
