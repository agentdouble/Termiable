using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Terminal;

/// <summary>
/// 820×488 independent standalone terminal window (Ctrl+Alt+N) supporting recursive splits,
/// live CWD inheritance, clickable links, Open in File Manager, and Create Project from Folder.
/// </summary>
internal sealed class StandaloneTerminalWindow : IDisposable
{
    private readonly LinuxTerminalHostContext host;
    private readonly Action<StandaloneTerminalWindow> onClosed;
    private readonly PaneNode rootNode;
    private readonly Dictionary<Guid, LinuxTerminalPane> panes = [];
    private readonly nint contentBox;
    private readonly LinuxNative.BoolCb closeReqCb;
    private readonly LinuxNative.KeyCb keyCb;

    private Guid focusedPaneId;
    private bool disposed;

    public nint WindowHandle { get; }

    public StandaloneTerminalWindow(
        string initialDirectory,
        LinuxTerminalHostContext host,
        Action<StandaloneTerminalWindow> onClosed)
    {
        this.host = host;
        this.onClosed = onClosed;

        var initialPane = new PaneState { Directory = initialDirectory };
        rootNode = new PaneNode { Pane = initialPane };
        focusedPaneId = initialPane.Id;

        closeReqCb = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Dispose();
            return 0;
        });
        keyCb = GtkUi.Pin<LinuxNative.KeyCb>(OnWindowKey);

        WindowHandle = LinuxNative.tl_gtk_window_new(
            "Terminal — Termiable",
            width: 820,
            height: 488,
            minW: 480,
            minH: 280,
            onCloseReq: closeReqCb,
            onActiveChanged: null,
            userData: 0);
        LinuxNative.tl_gtk_attach_window_keys(WindowHandle, keyCb, 0);

        var outer = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-window");
        var toolbar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        var dirLabel = GtkUi.Label(initialDirectory, cssClass: "tl-mono tl-small tl-muted", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(dirLabel, 1, 0);

        LinuxNative.tl_gtk_box_append(toolbar, dirLabel);
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("◫ Split Right", () =>
        {
            if (panes.TryGetValue(focusedPaneId, out var p)) _ = SplitPaneAsync(p, vertical: false);
        }, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("⬓ Split Down", () =>
        {
            if (panes.TryGetValue(focusedPaneId, out var p)) _ = SplitPaneAsync(p, vertical: true);
        }, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("📁 File Manager", () =>
        {
            if (panes.TryGetValue(focusedPaneId, out var p)) GtkUi.OpenInFileManager(p.CurrentDirectory);
        }, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("+ Project", () =>
        {
            if (panes.TryGetValue(focusedPaneId, out var p)) host.OnCreateProjectFromFolder(p.CurrentDirectory);
        }, cssClass: "tl-btn-flat"));

        contentBox = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(contentBox, 1, 1);

        LinuxNative.tl_gtk_box_append(outer, toolbar);
        LinuxNative.tl_gtk_box_append(outer, contentBox);
        LinuxNative.tl_gtk_window_set_child(WindowHandle, outer);

        RebuildTree(dirLabel);
    }

    public void Present()
    {
        LinuxNative.tl_gtk_window_present(WindowHandle);
        if (panes.TryGetValue(focusedPaneId, out var pane))
            pane.Activate(focus: true);
    }

    public void SyncTheme()
    {
        foreach (var pane in panes.Values)
            pane.SyncTheme();
    }

    private void RebuildTree(nint? dirLabel = null)
    {
        DetachAllPaneWidgets();
        LinuxNative.tl_gtk_box_clear(contentBox);

        var totalPanes = rootNode.Panes().Count();
        var rootWidget = BuildNodeWidget(rootNode, totalPanes > 1, dirLabel);
        LinuxNative.tl_gtk_widget_set_expand(rootWidget, 1, 1);
        LinuxNative.tl_gtk_box_append(contentBox, rootWidget);

        foreach (var pane in panes.Values)
            pane.Activate(focus: pane.Id == focusedPaneId);
    }

    private readonly Dictionary<Guid, nint> paneSlotBoxes = [];

    private void DetachAllPaneWidgets()
    {
        foreach (var pane in panes.Values)
            LinuxNative.tl_gtk_widget_detach(pane.RootWidget);
        paneSlotBoxes.Clear();
    }

    private nint BuildNodeWidget(PaneNode node, bool allowClose, nint? dirLabel)
    {
        if (node.Split is { } split)
        {
            var paned = LinuxNative.tl_gtk_paned_new(split.Vertical ? 1 : 0);
            LinuxNative.tl_gtk_widget_set_expand(paned, 1, 1);
            var first = BuildNodeWidget(split.First, allowClose, dirLabel);
            var second = BuildNodeWidget(split.Second, allowClose, dirLabel);
            LinuxNative.tl_gtk_paned_set_children(paned, first, second, 1, 0, 1, 0);
            return paned;
        }

        var paneModel = node.Pane ?? new PaneState();
        node.Pane = paneModel;
        if (!panes.TryGetValue(paneModel.Id, out var termPane))
        {
            termPane = new LinuxTerminalPane(
                paneModel,
                new ExecutionLocation(HostKind.Local, paneModel.Directory ?? ExecutionLocation.Home.Directory),
                host,
                onSplitRequested: (src, vert) => _ = SplitPaneAsync(src, vert),
                onCloseRequested: ClosePane,
                onFocused: p =>
                {
                    focusedPaneId = p.Id;
                    if (dirLabel is { } lbl && lbl != 0)
                        LinuxNative.tl_gtk_label_set_text(lbl, p.CurrentDirectory);
                },
                onMetadataChanged: p =>
                {
                    if (p.Id == focusedPaneId && dirLabel is { } lbl && lbl != 0)
                        LinuxNative.tl_gtk_label_set_text(lbl, p.CurrentDirectory);
                },
                onOpenChatable: null,
                canClosePane: true);
            LinuxNative.tl_gtk_widget_retain(termPane.RootWidget);
            panes[paneModel.Id] = termPane;
        }

        var slot = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(slot, 1, 1);
        LinuxNative.tl_gtk_widget_detach(termPane.RootWidget);
        LinuxNative.tl_gtk_box_append(slot, termPane.RootWidget);
        paneSlotBoxes[paneModel.Id] = slot;
        return slot;
    }

    private async Task SplitPaneAsync(LinuxTerminalPane source, bool vertical)
    {
        var cwd = await source.QueryLiveSplitDirectoryAsync();
        GtkUi.Dispatch(() =>
        {
            if (disposed) return;
            var created = new PaneState { Directory = cwd };
            if (!rootNode.Divide(source.Id, vertical, created))
                return;
            focusedPaneId = created.Id;
            RebuildTree();
        });
    }

    private void ClosePane(LinuxTerminalPane target)
    {
        if (disposed) return;
        if (panes.Count <= 1)
        {
            LinuxNative.tl_gtk_window_close(WindowHandle);
            return;
        }
        if (!rootNode.Remove(target.Id))
            return;

        DetachAllPaneWidgets();
        if (panes.Remove(target.Id, out var removed))
        {
            LinuxNative.tl_gtk_widget_release(removed.RootWidget);
            removed.Dispose();
        }
        focusedPaneId = rootNode.Panes().First().Id;
        RebuildTree();
    }

    private int OnWindowKey(nint userData, uint keyval, uint keycode, uint state, int isRelease, nint utf8Ptr)
    {
        if (isRelease != 0) return 0;
        var ctrl = (state & (1u << 2)) != 0;
        var shift = (state & (1u << 0)) != 0;
        if (ctrl && shift && keyval is 'D' or 'd')
        {
            if (panes.TryGetValue(focusedPaneId, out var p))
                _ = SplitPaneAsync(p, vertical: false);
            return 1;
        }
        if (ctrl && shift && keyval is 'E' or 'e')
        {
            if (panes.TryGetValue(focusedPaneId, out var p))
                _ = SplitPaneAsync(p, vertical: true);
            return 1;
        }
        if (ctrl && shift && keyval is 'W' or 'w')
        {
            if (panes.TryGetValue(focusedPaneId, out var p))
                ClosePane(p);
            return 1;
        }
        return 0;
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        DetachAllPaneWidgets();
        foreach (var pane in panes.Values)
        {
            LinuxNative.tl_gtk_widget_release(pane.RootWidget);
            pane.Dispose();
        }
        panes.Clear();
        onClosed(this);
    }
}
