using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows.Explorer;

internal sealed class FileExplorerPanel : IDisposable
{
    private readonly Window owner;
    private readonly SessionState session;
    private readonly ExplorerFiles files;
    private readonly WorkspaceStore store;
    private readonly IReadOnlyList<SshConnection> connections;
    private readonly TreeView tree = new();
    private readonly TabControl primary = new();
    private readonly TabControl secondary = new();
    private readonly Grid area = new();
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(5) };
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
        refresh = new(DispatcherPriority.Background) { Interval = TimeSpan.FromSeconds(3) };
        refresh.Tick += (_, _) => _ = Reload();
        var toolbar = new StackPanel { Orientation = Orientation.Horizontal };
        toolbar.Children.Add(Ui.Button("Refresh", () => _ = Reload()));
        toolbar.Children.Add(Ui.Button("Save", () => _ = Save()));
        toolbar.Children.Add(Ui.Button("Split editor", () => _ = SplitEditor()));
        toolbar.Children.Add(Ui.Button("Close file", () => CloseActive()));
        DockPanel.SetDock(toolbar, Dock.Top);
        View.Children.Add(toolbar);
        DockPanel.SetDock(status, Dock.Bottom);
        View.Children.Add(status);
        status.Visibility = Visibility.Collapsed;
        area.ColumnDefinitions.Add(new() { Width = new GridLength(216), MinWidth = 90 });
        area.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star), MinWidth = 100 });
        area.ColumnDefinitions.Add(new() { Width = new GridLength(0) });
        Grid.SetColumn(primary, 1);
        Grid.SetColumn(secondary, 2);
        area.Children.Add(tree);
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
                await Open(document.File, document.Secondary, pinned: true, restore: true);
        };
        View.Unloaded += (_, _) => refresh.Stop();
        tree.SelectedItemChanged += (_, e) =>
        {
            if (e.NewValue is TreeViewItem row && nodes.TryGetValue(row, out var node) && !node.Directory)
                _ = Open(node.Location, false, pinned: false);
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

    internal void ReloadRoots()
    {
        var roots = session.Tabs.SelectMany(tab => tab.Root.Panes())
            .Select(pane => session.Location with { Directory = pane.Directory ?? session.Location.Directory })
            .Distinct().ToArray();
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
            if (tree.Items.Count == 1) row.IsExpanded = true;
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
                        if (paths.TryGetValue(pane.Id, out var path)) pane.Directory = path;
                }
                catch (Exception error) { Report(error.GetBaseException().Message); }
            }
            ReloadRoots();
            foreach (var row in nodes.Keys.Where(row => row.IsExpanded).ToArray())
                if (nodes.TryGetValue(row, out var node) && node.Directory)
                    await List(row, node.Location);
        }
        finally { loading = false; }
    }

    private async Task List(TreeViewItem row, ExecutionLocation location)
    {
        try
        {
            var entries = await files.List(location);
            if (disposed || !nodes.ContainsKey(row)) return;
            var previous = row.Items.OfType<TreeViewItem>().Where(nodes.ContainsKey).ToArray();
            if (previous.Select(item => (nodes[item].Location.Directory, nodes[item].Directory))
                    .SequenceEqual(entries.Select(entry => (entry.Path, entry.Directory))) && previous.Length == row.Items.Count)
                return;
            var old = previous
                .ToDictionary(item => nodes[item].Location.Directory);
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
            foreach (var removed in old.Values) Forget(removed);
        }
        catch (Exception error) { Report(error.Message); }
    }

    private TreeViewItem AddRow(ExecutionLocation location, bool directory)
    {
        var node = new Node(location, directory);
        var row = new TreeViewItem { Header = location.Name.Length == 0 ? location.Directory : location.Name,
            ToolTip = location.Directory, AllowDrop = directory };
        nodes[row] = node;
        if (directory)
        {
            row.Items.Add(new TreeViewItem { Header = "…" });
            row.Expanded += (_, e) => { if (e.Source == row) _ = List(row, location); };
        }
        var menu = new ContextMenu();
        if (directory)
        {
            menu.Items.Add(Ui.Item("New file…", () => _ = New(location, false)));
            menu.Items.Add(Ui.Item("New folder…", () => _ = New(location, true)));
        }
        else
        {
            menu.Items.Add(Ui.Item("Open", () => _ = Open(location, false, pinned: true)));
            menu.Items.Add(Ui.Item("Open to the side", () => _ = Open(location, true, pinned: true)));
        }
        menu.Items.Add(Ui.Item("Copy path", () => Clipboard.SetText(location.Directory)));
        if (location.Kind == HostKind.Windows)
            menu.Items.Add(Ui.Item("Open externally", () => System.Diagnostics.Process.Start(
                new System.Diagnostics.ProcessStartInfo(location.Directory) { UseShellExecute = true })));
        menu.Opened += (_, _) =>
        {
            if (row.Parent == tree) return;
            if (menu.Items.OfType<MenuItem>().Any(item => (string)item.Header == "Rename…")) return;
            menu.Items.Add(Ui.Item("Rename…", () => _ = Rename(node)));
            menu.Items.Add(Ui.Item("Move to trash…", () => _ = Trash(node)));
        };
        row.ContextMenu = menu;
        var origin = new Point();
        row.PreviewMouseLeftButtonDown += (_, e) => origin = e.GetPosition(row);
        row.MouseMove += (_, e) =>
        {
            if (e.Handled || e.LeftButton != MouseButtonState.Pressed || row.Parent == tree ||
                (e.GetPosition(row) - origin).Length < SystemParameters.MinimumHorizontalDragDistance) return;
            e.Handled = true;
            DragDrop.DoDragDrop(row, new DataObject(typeof(Node), node), DragDropEffects.Move);
        };
        row.Drop += (_, e) =>
        {
            if (!directory || e.Data.GetData(typeof(Node)) is not Node source ||
                source.Location.Kind != location.Kind || source.Location.Distribution != location.Distribution ||
                source.Location.ConnectionId != location.ConnectionId || source.Location == location) return;
            _ = Move(source, location.Combine(source.Location.Name));
            e.Handled = true;
        };
        return row;
    }

    private void Forget(TreeViewItem row)
    {
        foreach (var child in row.Items.OfType<TreeViewItem>()) Forget(child);
        nodes.Remove(row);
    }

    private async Task New(ExecutionLocation root, bool directory)
    {
        if (Ui.Ask(owner, directory ? "New folder" : "New file", "Name") is not { } name) return;
        try
        {
            ProjectDirectories.ValidateName(name, root.Kind);
            var location = root with { Directory = root.Combine(name) };
            await files.New(location, directory);
            await Reload();
            if (!directory) await Open(location, false, true);
        }
        catch (Exception error) { Report(error.Message); }
    }

    private async Task Rename(Node node)
    {
        if (Ui.Ask(owner, "Rename", "Name", node.Location.Name) is not { } name || name == node.Location.Name) return;
        try
        {
            ProjectDirectories.ValidateName(name, node.Location.Kind);
            var path = node.Location.Directory;
            var directory = node.Location.Kind == HostKind.Windows ? Path.GetDirectoryName(path)! : path[..path.LastIndexOf('/')];
            await Move(node, (node.Location with { Directory = directory }).Combine(name));
        }
        catch (Exception error) { Report(error.Message); }
    }

    private async Task Move(Node node, string destination)
    {
        if (destination == node.Location.Directory) return;
        try
        {
            await files.Move(node.Location, destination, node.Directory);
            await Reload();
        }
        catch (Exception error) { Report(error.Message); }
    }

    private async Task Trash(Node node)
    {
        if (MessageBox.Show(owner, $"Move {node.Location.Name} to the trash?", "File Explorer", MessageBoxButton.YesNo) != MessageBoxResult.Yes)
            return;
        try { await files.Trash(node.Location, node.Directory); await Reload(); }
        catch (Exception error) { Report(error.Message); }
    }

    private async Task Open(ExecutionLocation location, bool side, bool pinned, bool restore = false)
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
            if (previous is not null && !pinned) Remove(previous);
            var key = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes($"{location.Kind}:{location.Distribution}:{location.ConnectionId}:{location.Directory}:{side}")));
            var recovery = Path.Combine(store.DirectoryPath, "ExplorerRecovery", session.Id.ToString(), key + ".json");
            var document = new EditorDocument(location, revision, files, recovery,
                Path.Combine(store.DirectoryPath, "ExplorerPreview"), side, pinned);
            document.Changed += _ => SaveDocuments();
            documents.Add(document);
            control.Items.Add(document.Tab);
            control.SelectedItem = document.Tab;
            active = document;
            UpdateEditors();
            if (!restore) SaveDocuments();
            Report(null);
        }
        catch (Exception error) { Report(error.Message); }
    }

    internal void OpenLink(ExecutionLocation location) => _ = Open(location, false, pinned: true);

    private void UpdateEditors()
    {
        var open = secondary.Items.Count > 0;
        area.ColumnDefinitions[2].Width = new GridLength(open ? 1 : 0, open ? GridUnitType.Star : GridUnitType.Pixel);
    }

    private void ChangeActive(TabControl control)
    {
        if (documents.FirstOrDefault(document => document.Tab == control.SelectedItem) is { } document) active = document;
    }

    private async Task Save()
    {
        try { if (active is not null) await active.Save(); Report(null); }
        catch (Exception error) { Report(error.Message); }
    }

    private async Task SplitEditor()
    {
        if (active is { } document) await Open(document.Location, !document.Secondary, pinned: true);
    }

    private void CloseActive()
    {
        if (active is not { } document) return;
        if (document.Dirty && MessageBox.Show(owner, $"Discard changes to {document.Location.Name}?",
                "File Explorer", MessageBoxButton.YesNo) != MessageBoxResult.Yes) return;
        Remove(document);
        SaveDocuments();
    }

    private void Remove(EditorDocument document)
    {
        documents.Remove(document);
        (document.Secondary ? secondary : primary).Items.Remove(document.Tab);
        document.Dispose();
        document.ForgetRecovery();
        if (active == document) active = documents.LastOrDefault();
        UpdateEditors();
    }

    private void SaveDocuments()
    {
        session.Explorer.Documents = documents.Where(document => document.Pinned)
            .Select(document => new ExplorerDocumentState(document.Location, document.Secondary)).ToList();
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
        foreach (var document in documents) document.Dispose();
    }
}
