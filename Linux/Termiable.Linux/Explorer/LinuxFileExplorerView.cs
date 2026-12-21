using System.Text;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Explorer;

internal sealed class LinuxFileExplorerView : IDisposable
{
    private enum TextFileEncoding
    {
        Utf8NoBom,
        Utf8Bom,
        Utf16LeBom,
        Utf16BeBom
    }

    private sealed class OpenBuffer
    {
        public required ExecutionLocation Location { get; set; }
        public required byte[] OriginalBytes { get; set; }
        public required string ExpectedFingerprint { get; set; }
        public required string CurrentText { get; set; }
        public required string CleanText { get; set; }
        public required TextFileEncoding EncodingKind { get; init; }
        public required bool UsesCrlf { get; init; }
        public required bool IsImage { get; init; }
        public required bool IsPdf { get; init; }
        public required bool IsBinary { get; init; }
        public bool Secondary { get; set; }
        public bool Pinned { get; set; } = true;
        public bool HasRecoveredDraft { get; set; }
        public bool IsDirty => !IsImage && !IsPdf && !IsBinary &&
                               !string.Equals(CurrentText, CleanText, StringComparison.Ordinal);
    }

    private sealed class EditorPaneWidgets
    {
        public required bool IsSecondary { get; init; }
        public required nint Container { get; init; }
        public required nint TabsRow { get; init; }
        public required nint RecoveryBanner { get; init; }
        public required nint RecoveryLabel { get; init; }
        public required nint BodySlot { get; init; }
        public required nint CodeSplitBox { get; init; }
        public required nint GutterScroll { get; init; }
        public required nint GutterTextView { get; init; }
        public required nint CodeScroll { get; init; }
        public required nint CodeTextView { get; init; }
        public string? ActivePath { get; set; }
        public bool SuppressChange { get; set; }
    }

    private readonly SessionState session;
    private readonly nint parentWindow;
    private readonly Func<IReadOnlyList<SshConnection>> connectionsProvider;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Func<IReadOnlyList<string>> candidateRootsProvider;
    private readonly Action onWorkspaceDirty;
    private readonly ExplorerRecovery recovery;

    private readonly nint treeBox;
    private readonly nint findBar;
    private readonly nint findEntry;
    private readonly nint findCountLabel;
    private readonly nint statusLabel;
    private readonly nint editorsHost;
    private readonly EditorPaneWidgets primaryPane;
    private readonly EditorPaneWidgets secondaryPane;

    private readonly Dictionary<string, FileEntry[]> directoryCache = new(StringComparer.Ordinal);
    private readonly HashSet<string> expandedPaths;
    private readonly List<OpenBuffer> openBuffers = [];
    private IReadOnlyList<string> activeRoots = [];

    private uint highlightDebounceTimer;
    private uint recoveryDebounceTimer;
    private string findQuery = "";
    private int findMatchIndex;
    private bool focusedSecondary;
    private bool disposed;

    public nint RootWidget { get; }

    public LinuxFileExplorerView(
        SessionState session,
        string profileDirectory,
        nint parentWindow,
        Func<IReadOnlyList<SshConnection>> connectionsProvider,
        Func<ThemePalette> paletteProvider,
        Func<IReadOnlyList<string>> candidateRootsProvider,
        Action onWorkspaceDirty)
    {
        this.session = session;
        this.parentWindow = parentWindow;
        this.connectionsProvider = connectionsProvider;
        this.paletteProvider = paletteProvider;
        this.candidateRootsProvider = candidateRootsProvider;
        this.onWorkspaceDirty = onWorkspaceDirty;
        recovery = new ExplorerRecovery(profileDirectory, session.Id);
        expandedPaths = new HashSet<string>(session.Explorer.ExpandedPaths, StringComparer.Ordinal);

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // Top toolbar
        var toolbar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Label("EXPLORER", cssClass: "tl-section-title"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("↻ Refresh", () => _ = RefreshRootsAndTreeAsync(forceReload: true), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("+ File", () => _ = CreateEntryInteractiveAsync(ResolveDefaultParentDir(), isDir: false), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("+ Folder", () => _ = CreateEntryInteractiveAsync(ResolveDefaultParentDir(), isDir: true), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("🔍 Find", ToggleFindBar, "Ctrl+F", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("💾 Save", () => _ = SaveActiveBufferAsync(), "Ctrl+S", "tl-btn-primary"));
        statusLabel = GtkUi.Label("", cssClass: "tl-muted tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(statusLabel, 1, 0);
        LinuxNative.tl_gtk_box_append(toolbar, statusLabel);
        LinuxNative.tl_gtk_box_append(RootWidget, toolbar);

        // Collapsible Ctrl+F Find bar
        findBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        findEntry = GtkUi.Entry("", "Find in active file…",
            onChanged: q => { findQuery = q; findMatchIndex = 0; ApplyEditorHighlights(ActivePane()); },
            onActivate: () => StepFindMatch(1));
        LinuxNative.tl_gtk_widget_set_size_request(findEntry, 240, -1);
        findCountLabel = GtkUi.Label("0 matches", cssClass: "tl-muted tl-small tl-mono");
        LinuxNative.tl_gtk_box_append(findBar, GtkUi.Label("Find:", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(findBar, findEntry);
        LinuxNative.tl_gtk_box_append(findBar, GtkUi.Button("↑", () => StepFindMatch(-1), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(findBar, GtkUi.Button("↓", () => StepFindMatch(1), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(findBar, findCountLabel);
        LinuxNative.tl_gtk_box_append(findBar, GtkUi.Button("✕", HideFindBar, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_widget_set_visible(findBar, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, findBar);

        // Main horizontal split: Left directory tree (250px) | Right primary + secondary split editor
        var mainPaned = LinuxNative.tl_gtk_paned_new(vertical: 0);
        LinuxNative.tl_gtk_widget_set_expand(mainPaned, 1, 1);

        treeBox = GtkUi.Box(vertical: true, spacing: 2, cssClass: "tl-sidebar");
        LinuxNative.tl_gtk_widget_set_margins(treeBox, 6, 6, 6, 6);
        var treeScroll = GtkUi.Scrolled(treeBox);
        LinuxNative.tl_gtk_widget_set_size_request(treeScroll, 230, -1);

        editorsHost = GtkUi.Box(vertical: false, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(editorsHost, 1, 1);

        primaryPane = CreateEditorPaneWidgets(isSecondary: false);
        secondaryPane = CreateEditorPaneWidgets(isSecondary: true);

        LinuxNative.tl_gtk_paned_set_children(mainPaned, treeScroll, editorsHost, 0, 0, 1, 0);
        LinuxNative.tl_gtk_paned_set_position(mainPaned, 250);
        LinuxNative.tl_gtk_box_append(RootWidget, mainPaned);

        RebuildEditorsLayout();
        _ = InitializeAsync();
    }

    private ExplorerFiles CreateFilesClient() => new(connectionsProvider());

    private EditorPaneWidgets ActivePane() =>
        focusedSecondary && openBuffers.Any(b => b.Secondary) ? secondaryPane : primaryPane;

    private async Task InitializeAsync()
    {
        await RefreshRootsAndTreeAsync(forceReload: true);

        // Restore persisted open documents & crash recovery drafts
        var persistedDocs = session.Explorer.Documents.ToArray();
        foreach (var doc in persistedDocs)
            await OpenFileInternalAsync(doc.File.Directory, doc.Secondary, doc.Pinned, saveState: false);

        foreach (var draft in recovery.ListAll())
        {
            if (openBuffers.All(b => !string.Equals(b.Location.Directory, draft.Path, StringComparison.Ordinal)))
                await OpenFileInternalAsync(draft.Path, secondary: false, pinned: true, saveState: false);
        }

        SyncExplorerStateToSession();
    }

    public async Task RevealPathAsync(string fullPath, bool toSide = false)
    {
        await RefreshRootsAndTreeAsync(forceReload: false);
        await OpenFileInternalAsync(fullPath, secondary: toSide, pinned: true, saveState: true);
    }

    public void RefreshTheme()
    {
        ApplyEditorHighlights(primaryPane);
        ApplyEditorHighlights(secondaryPane);
    }

    public bool HandleShortcut(uint keyval, bool ctrl, bool shift, bool alt)
    {
        if (!ctrl || alt) return false;
        if (!shift && keyval is 's' or 'S')
        {
            _ = SaveActiveBufferAsync();
            return true;
        }
        if (!shift && keyval is 'f' or 'F')
        {
            ToggleFindBar();
            return true;
        }
        if (!shift && keyval is 'w' or 'W')
        {
            var pane = ActivePane();
            if (pane.ActivePath is { } activePath)
                _ = CloseBufferAsync(activePath, pane.IsSecondary);
            return true;
        }
        return false;
    }

    public async Task RefreshRootsAndTreeAsync(bool forceReload = false)
    {
        if (disposed) return;
        try
        {
            var files = CreateFilesClient();
            IReadOnlyList<string> roots;
            if (session.Location.Kind == HostKind.Ssh)
            {
                var paneIds = session.Tabs.SelectMany(t => t.Root.Panes()).Select(p => p.Id).ToArray();
                roots = await files.RemoteRoots(session.Location, paneIds);
            }
            else
            {
                var candidates = candidateRootsProvider()
                    .Where(d => !string.IsNullOrWhiteSpace(d))
                    .Select(d => Path.GetFullPath(AppChannel.ExpandHome(d)))
                    .Where(Directory.Exists)
                    .Distinct(StringComparer.Ordinal)
                    .ToList();
                if (candidates.Count == 0)
                {
                    var fallback = Path.GetFullPath(AppChannel.ExpandHome(session.Location.Directory));
                    if (Directory.Exists(fallback))
                        candidates.Add(fallback);
                }
                roots = candidates;
            }

            if (forceReload)
                directoryCache.Clear();

            activeRoots = roots;
            foreach (var r in roots)
                expandedPaths.Add(r);

            var dirsToLoad = expandedPaths
                .Where(p => !directoryCache.ContainsKey(p))
                .Distinct(StringComparer.Ordinal)
                .ToArray();

            if (dirsToLoad.Length > 0)
            {
                var batch = await files.ListDirectories(session.Location, dirsToLoad);
                foreach (var item in batch)
                {
                    if (item.IsSuccess && item.Entries is not null)
                        directoryCache[item.Path] = item.Entries.ToArray();
                }
            }

            GtkUi.Dispatch(RenderTree);
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() => SetStatus(ex.Message));
        }
    }

    private void RenderTree()
    {
        if (disposed) return;
        LinuxNative.tl_gtk_box_clear(treeBox);

        if (activeRoots.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(treeBox, GtkUi.Label("No folder available.", cssClass: "tl-muted tl-small"));
            return;
        }

        foreach (var rootPath in activeRoots)
        {
            var rootName = Path.GetFileName(rootPath.TrimEnd('/'));
            if (string.IsNullOrEmpty(rootName)) rootName = rootPath;
            var isExpanded = expandedPaths.Contains(rootPath);

            var hdrBtn = GtkUi.Button($"{(isExpanded ? "▾" : "▸")}  {rootName.ToUpperInvariant()}",
                () => ToggleDirectory(rootPath),
                tooltip: rootPath,
                cssClass: "tl-btn-flat tl-section-title");
            LinuxNative.tl_gtk_widget_set_align(hdrBtn, 0, 1);
            var capturedRoot = rootPath;
            GtkUi.AttachRightClick(hdrBtn, (x, y) => ShowTreeContextMenu(hdrBtn, capturedRoot, isDirectory: true, x, y));
            LinuxNative.tl_gtk_box_append(treeBox, hdrBtn);

            if (isExpanded && directoryCache.TryGetValue(rootPath, out var children))
                RenderDirectoryEntries(children, depth: 1);
        }
    }

    private void RenderDirectoryEntries(FileEntry[] entries, int depth)
    {
        var indentPx = depth * 14;
        foreach (var entry in entries)
        {
            var captured = entry;
            var isSelected = string.Equals(session.Explorer.SelectedPath, entry.Path, StringComparison.Ordinal);
            var isExpanded = entry.Directory && expandedPaths.Contains(entry.Path);
            var icon = entry.Directory ? (isExpanded ? "▾ 📁" : "▸ 📁") : "  📄";
            var css = isSelected ? "tl-btn-flat tl-row-selected" : "tl-btn-flat";

            var rowBtn = GtkUi.Button($"{icon} {entry.Name}", () =>
            {
                session.Explorer.SelectedPath = captured.Path;
                if (captured.Directory)
                    ToggleDirectory(captured.Path);
                else
                    _ = OpenFileInternalAsync(captured.Path, secondary: false, pinned: true, saveState: true);
            }, tooltip: entry.Path, cssClass: css);
            LinuxNative.tl_gtk_widget_set_margins(rowBtn, 0, 0, indentPx, 0);
            GtkUi.AttachRightClick(rowBtn, (x, y) => ShowTreeContextMenu(rowBtn, captured.Path, captured.Directory, x, y));
            LinuxNative.tl_gtk_box_append(treeBox, rowBtn);

            if (isExpanded && directoryCache.TryGetValue(entry.Path, out var subEntries))
                RenderDirectoryEntries(subEntries, depth + 1);
        }
    }

    private void ToggleDirectory(string dirPath)
    {
        if (!expandedPaths.Remove(dirPath))
        {
            expandedPaths.Add(dirPath);
            SyncExplorerStateToSession();
            _ = LoadSingleDirectoryAsync(dirPath);
        }
        else
        {
            SyncExplorerStateToSession();
            RenderTree();
        }
    }

    private async Task LoadSingleDirectoryAsync(string dirPath)
    {
        try
        {
            var entries = await CreateFilesClient().List(session.Location with { Directory = dirPath });
            GtkUi.Dispatch(() =>
            {
                directoryCache[dirPath] = entries;
                RenderTree();
            });
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() => SetStatus(ex.Message));
        }
    }

    private void ShowTreeContextMenu(nint anchor, string targetPath, bool isDirectory, double x, double y)
    {
        var parentFolder = isDirectory ? targetPath : (PosixParent(targetPath) ?? ResolveDefaultParentDir());
        var isLocal = session.Location.Kind == HostKind.Local;

        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("New File…", () => _ = CreateEntryInteractiveAsync(parentFolder, isDir: false), true),
            ("New Folder…", () => _ = CreateEntryInteractiveAsync(parentFolder, isDir: true), true),
            ("---", null, false)
        };

        if (!isDirectory)
        {
            items.Add(("Open", () => _ = OpenFileInternalAsync(targetPath, secondary: false, pinned: true, saveState: true), true));
            items.Add(("Open to the Side", () => _ = OpenFileInternalAsync(targetPath, secondary: true, pinned: true, saveState: true), true));
            items.Add(("---", null, false));
        }

        items.Add(("Copy Path", () => LinuxNative.tl_gtk_clipboard_set_text(targetPath), true));
        items.Add(("Open Externally", () => GtkUi.OpenExternally(AppChannel.ExpandHome(targetPath)), isLocal));
        items.Add(("---", null, false));
        items.Add(("Rename…", () => _ = RenameEntryInteractiveAsync(targetPath, isDirectory), true));
        items.Add(("Move…", () => _ = MoveEntryInteractiveAsync(targetPath, isDirectory), true));
        items.Add(("Move to Trash", () => _ = TrashEntryInteractiveAsync(targetPath, isDirectory), true));

        GtkUi.ShowMenu(anchor, items, x, y);
    }

    private async Task CreateEntryInteractiveAsync(string parentFolder, bool isDir)
    {
        var name = await GtkDialogs.PromptTextAsync(
            parentWindow,
            isDir ? "New Folder" : "New File",
            $"Create {(isDir ? "folder" : "file")} inside {parentFolder}:",
            placeholder: isDir ? "folder-name" : "filename.ts",
            confirmLabel: "Create");
        if (string.IsNullOrWhiteSpace(name)) return;

        try
        {
            var createdPath = await CreateFilesClient().Create(
                session.Location with { Directory = parentFolder },
                name.Trim(),
                isDir);
            expandedPaths.Add(parentFolder);
            directoryCache.Remove(parentFolder);
            await LoadSingleDirectoryAsync(parentFolder);
            if (!isDir)
                await OpenFileInternalAsync(createdPath, secondary: false, pinned: true, saveState: true);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Explorer Error", ex.Message);
        }
    }

    private async Task RenameEntryInteractiveAsync(string path, bool isDirectory)
    {
        var oldName = Path.GetFileName(path.TrimEnd('/'));
        var nextName = await GtkDialogs.PromptTextAsync(
            parentWindow,
            "Rename",
            $"New name for '{oldName}':",
            initialText: oldName,
            confirmLabel: "Rename");
        if (string.IsNullOrWhiteSpace(nextName) || nextName.Trim() == oldName) return;

        try
        {
            ExplorerFiles.ValidateName(nextName.Trim());
            var parent = PosixParent(path) ?? ".";
            var dest = (session.Location with { Directory = parent }).Combine(nextName.Trim());
            await CreateFilesClient().Move(session.Location with { Directory = path }, dest, isDirectory);
            UpdateOpenBufferPathsOnMove(path, dest);
            directoryCache.Remove(parent);
            await RefreshRootsAndTreeAsync(forceReload: true);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Rename Failed", ex.Message);
        }
    }

    private async Task MoveEntryInteractiveAsync(string path, bool isDirectory)
    {
        var dest = await GtkDialogs.PromptTextAsync(
            parentWindow,
            "Move",
            "Destination path:",
            initialText: path,
            confirmLabel: "Move");
        if (string.IsNullOrWhiteSpace(dest) || dest.Trim() == path) return;

        try
        {
            await CreateFilesClient().Move(session.Location with { Directory = path }, dest.Trim(), isDirectory);
            UpdateOpenBufferPathsOnMove(path, dest.Trim());
            await RefreshRootsAndTreeAsync(forceReload: true);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Move Failed", ex.Message);
        }
    }

    private async Task TrashEntryInteractiveAsync(string path, bool isDirectory)
    {
        var name = Path.GetFileName(path.TrimEnd('/'));
        var ok = await GtkDialogs.ConfirmAsync(
            parentWindow,
            "Move to Trash",
            $"Move '{name}' to Trash?",
            confirmLabel: "Move to Trash",
            destructive: true);
        if (!ok) return;

        try
        {
            await CreateFilesClient().Trash(session.Location with { Directory = path }, isDirectory);
            openBuffers.RemoveAll(b => string.Equals(b.Location.Directory, path, StringComparison.Ordinal));
            recovery.Remove(path);
            RebuildEditorsLayout();
            await RefreshRootsAndTreeAsync(forceReload: true);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Trash Failed", ex.Message);
        }
    }

    private void UpdateOpenBufferPathsOnMove(string oldPath, string newPath)
    {
        foreach (var buf in openBuffers)
        {
            if (string.Equals(buf.Location.Directory, oldPath, StringComparison.Ordinal))
            {
                recovery.Remove(oldPath);
                buf.Location = buf.Location with { Directory = newPath };
            }
        }
        if (primaryPane.ActivePath == oldPath) primaryPane.ActivePath = newPath;
        if (secondaryPane.ActivePath == oldPath) secondaryPane.ActivePath = newPath;
        RebuildEditorsLayout();
        SyncExplorerStateToSession();
    }

    // -------------------------------------------------------------------------
    // Editor Panes, Syntax Highlighting, Line Gutter, Encoding & Recovery
    // -------------------------------------------------------------------------

    private EditorPaneWidgets CreateEditorPaneWidgets(bool isSecondary)
    {
        var container = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(container, 1, 1);

        var tabsRow = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-tabbar");
        var tabsScroll = GtkUi.Scrolled(tabsRow, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_box_append(container, tabsScroll);

        var recoveryBanner = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card-attention");
        LinuxNative.tl_gtk_widget_set_margins(recoveryBanner, 4, 4, 6, 6);
        var recoveryLabel = GtkUi.Label("Unsaved crash-recovery draft restored.", wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(recoveryLabel, 1, 0);
        LinuxNative.tl_gtk_box_append(recoveryBanner, recoveryLabel);

        EditorPaneWidgets? paneRef = null;
        LinuxNative.tl_gtk_box_append(recoveryBanner, GtkUi.Button("Keep Draft", () =>
        {
            if (paneRef?.ActivePath is { } p && FindBuffer(p, isSecondary) is { } b)
            {
                b.HasRecoveredDraft = false;
                LinuxNative.tl_gtk_widget_set_visible(recoveryBanner, 0);
            }
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(recoveryBanner, GtkUi.Button("Discard Draft", () =>
        {
            if (paneRef?.ActivePath is { } p && FindBuffer(p, isSecondary) is { } b)
            {
                b.HasRecoveredDraft = false;
                b.CurrentText = b.CleanText;
                recovery.Remove(b.Location.Directory);
                RenderPaneContent(paneRef);
                RenderPaneTabs(paneRef);
            }
        }));
        LinuxNative.tl_gtk_widget_set_visible(recoveryBanner, 0);
        LinuxNative.tl_gtk_box_append(container, recoveryBanner);

        var bodySlot = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(bodySlot, 1, 1);
        LinuxNative.tl_gtk_box_append(container, bodySlot);

        var codeSplitBox = GtkUi.Box(vertical: false, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(codeSplitBox, 1, 1);

        var gutterTv = GtkUi.TextView(monospace: true, editable: false, wrap: false, cssClass: "tl-gutter");
        var gutterScroll = GtkUi.Scrolled(gutterTv, hPolicy: 1, vPolicy: 1, hexpand: false, vexpand: true);
        LinuxNative.tl_gtk_widget_set_size_request(gutterScroll, 54, -1);

        var codeTv = GtkUi.TextView(monospace: true, editable: true, wrap: false, onChanged: () =>
        {
            if (paneRef is not null)
                OnCodeBufferChanged(paneRef);
        });
        var codeScroll = GtkUi.Scrolled(codeTv, hPolicy: 0, vPolicy: 0, hexpand: true, vexpand: true);
        LinuxNative.tl_gtk_scrolled_sync_vertical(gutterScroll, codeScroll);

        var focusClick = GtkUi.Pin<LinuxNative.MouseBtnCb>((_, _, _, _, _, _, isRel) =>
        {
            if (isRel == 0) focusedSecondary = isSecondary;
        });
        LinuxNative.tl_gtk_attach_mouse(codeTv, focusClick, null, null, 0);

        LinuxNative.tl_gtk_box_append(codeSplitBox, gutterScroll);
        LinuxNative.tl_gtk_box_append(codeSplitBox, codeScroll);
        LinuxNative.tl_gtk_widget_retain(container);
        LinuxNative.tl_gtk_widget_retain(codeSplitBox);

        paneRef = new EditorPaneWidgets
        {
            IsSecondary = isSecondary,
            Container = container,
            TabsRow = tabsRow,
            RecoveryBanner = recoveryBanner,
            RecoveryLabel = recoveryLabel,
            BodySlot = bodySlot,
            CodeSplitBox = codeSplitBox,
            GutterScroll = gutterScroll,
            GutterTextView = gutterTv,
            CodeScroll = codeScroll,
            CodeTextView = codeTv
        };
        return paneRef;
    }

    private OpenBuffer? FindBuffer(string path, bool secondary) =>
        openBuffers.FirstOrDefault(b => b.Secondary == secondary && string.Equals(b.Location.Directory, path, StringComparison.Ordinal));

    private async Task OpenFileInternalAsync(string path, bool secondary, bool pinned, bool saveState)
    {
        var existing = FindBuffer(path, secondary);
        if (existing is not null)
        {
            existing.Pinned |= pinned;
            var targetPane = secondary ? secondaryPane : primaryPane;
            targetPane.ActivePath = path;
            focusedSecondary = secondary;
            RebuildEditorsLayout();
            if (saveState) SyncExplorerStateToSession();
            return;
        }

        try
        {
            var fileLoc = session.Location with { Directory = path };
            var rev = await CreateFilesClient().Read(fileLoc);
            var ext = Path.GetExtension(path).TrimStart('.').ToLowerInvariant();
            var isImage = ext is "png" or "jpg" or "jpeg" or "webp" or "gif" or "svg" or "bmp" or "ico";
            var isPdf = ext == "pdf";
            var (isBinary, encKind, usesCrlf, decodedText) = DecodeBufferBytes(rev.Bytes, isImage || isPdf);

            var currentText = decodedText;
            var recoveredDraft = false;
            if (!isImage && !isPdf && !isBinary && recovery.Load(path) is { } draft)
            {
                var (_, _, _, draftText) = DecodeBufferBytes(draft.GetEditedBytes(), skipText: false);
                if (!string.Equals(draftText, decodedText, StringComparison.Ordinal))
                {
                    currentText = draftText;
                    recoveredDraft = true;
                }
            }

            var buf = new OpenBuffer
            {
                Location = fileLoc,
                OriginalBytes = rev.Bytes,
                ExpectedFingerprint = rev.Fingerprint,
                CleanText = decodedText,
                CurrentText = currentText,
                EncodingKind = encKind,
                UsesCrlf = usesCrlf,
                IsImage = isImage,
                IsPdf = isPdf,
                IsBinary = isBinary,
                Secondary = secondary,
                Pinned = pinned,
                HasRecoveredDraft = recoveredDraft
            };

            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                openBuffers.Add(buf);
                var pane = secondary ? secondaryPane : primaryPane;
                pane.ActivePath = path;
                focusedSecondary = secondary;
                session.Explorer.SelectedPath = path;
                RebuildEditorsLayout();
                RenderTree();
                SetStatus($"{Path.GetFileName(path)} ({FormatBytes(rev.Bytes.LongLength)})");
                if (saveState) SyncExplorerStateToSession();
            });
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() => SetStatus($"Failed to open {Path.GetFileName(path)}: {ex.Message}"));
        }
    }

    private void RebuildEditorsLayout()
    {
        DetachEditorContainers();
        LinuxNative.tl_gtk_box_clear(editorsHost);

        var hasPrimary = openBuffers.Any(b => !b.Secondary);
        var hasSecondary = openBuffers.Any(b => b.Secondary);

        if (hasPrimary && primaryPane.ActivePath is null)
            primaryPane.ActivePath = openBuffers.First(b => !b.Secondary).Location.Directory;
        if (hasSecondary && secondaryPane.ActivePath is null)
            secondaryPane.ActivePath = openBuffers.First(b => b.Secondary).Location.Directory;

        RenderPaneTabs(primaryPane);
        RenderPaneContent(primaryPane);

        if (hasSecondary)
        {
            RenderPaneTabs(secondaryPane);
            RenderPaneContent(secondaryPane);
            var split = LinuxNative.tl_gtk_paned_new(vertical: 0);
            LinuxNative.tl_gtk_widget_set_expand(split, 1, 1);
            LinuxNative.tl_gtk_paned_set_children(split, primaryPane.Container, secondaryPane.Container, 1, 0, 1, 0);
            LinuxNative.tl_gtk_paned_set_position(split, 480);
            editorPanedParent = split;
            LinuxNative.tl_gtk_box_append(editorsHost, split);
        }
        else
        {
            editorPanedParent = 0;
            LinuxNative.tl_gtk_box_append(editorsHost, primaryPane.Container);
        }
    }

    private nint editorPanedParent;

    private void DetachEditorContainers()
    {
        if (editorPanedParent != 0)
        {
            LinuxNative.tl_gtk_paned_set_children(editorPanedParent, 0, 0, 1, 0, 1, 0);
            editorPanedParent = 0;
        }
        LinuxNative.tl_gtk_widget_detach(primaryPane.Container);
        LinuxNative.tl_gtk_widget_detach(secondaryPane.Container);
    }

    private void RenderPaneTabs(EditorPaneWidgets pane)
    {
        LinuxNative.tl_gtk_box_clear(pane.TabsRow);
        var list = openBuffers.Where(b => b.Secondary == pane.IsSecondary).ToArray();
        foreach (var buf in list)
        {
            var path = buf.Location.Directory;
            var fileName = Path.GetFileName(path);
            var dirtyPrefix = buf.IsDirty ? "● " : "";
            var active = string.Equals(pane.ActivePath, path, StringComparison.Ordinal);

            var pill = GtkUi.Box(vertical: false, spacing: 2);
            var selectBtn = GtkUi.Button($"{dirtyPrefix}{fileName}", () =>
            {
                pane.ActivePath = path;
                focusedSecondary = pane.IsSecondary;
                RenderPaneTabs(pane);
                RenderPaneContent(pane);
            }, tooltip: path, cssClass: active ? "tl-tab tl-tab-active" : "tl-tab");

            var closeBtn = GtkUi.Button("×", () => _ = CloseBufferAsync(path, pane.IsSecondary), "Close (Ctrl+W)", "tl-btn-flat tl-small");
            LinuxNative.tl_gtk_box_append(pill, selectBtn);
            LinuxNative.tl_gtk_box_append(pill, closeBtn);
            LinuxNative.tl_gtk_box_append(pane.TabsRow, pill);
        }
    }

    private void RenderPaneContent(EditorPaneWidgets pane)
    {
        LinuxNative.tl_gtk_widget_detach(pane.CodeSplitBox);
        LinuxNative.tl_gtk_box_clear(pane.BodySlot);

        var buf = pane.ActivePath is not null ? FindBuffer(pane.ActivePath, pane.IsSecondary) : null;
        if (buf is null)
        {
            LinuxNative.tl_gtk_widget_set_visible(pane.RecoveryBanner, 0);
            var empty = GtkUi.Label("Select a file in the Explorer tree to view or edit.", cssClass: "tl-muted", xalign: 0.5f);
            LinuxNative.tl_gtk_widget_set_expand(empty, 1, 1);
            LinuxNative.tl_gtk_widget_set_align(empty, 3, 3);
            LinuxNative.tl_gtk_box_append(pane.BodySlot, empty);
            return;
        }

        LinuxNative.tl_gtk_widget_set_visible(pane.RecoveryBanner, buf.HasRecoveredDraft ? 1 : 0);

        if (buf.IsImage)
        {
            var imgBox = GtkUi.Box(vertical: true, spacing: 10);
            LinuxNative.tl_gtk_widget_set_margins(imgBox, 16, 16, 16, 16);
            LinuxNative.tl_gtk_widget_set_align(imgBox, 3, 3);
            var pic = GtkUi.PictureFromBytes(buf.OriginalBytes);
            LinuxNative.tl_gtk_widget_set_expand(pic, 1, 1);
            LinuxNative.tl_gtk_box_append(imgBox, pic);
            LinuxNative.tl_gtk_box_append(imgBox, GtkUi.Label(
                $"{Path.GetFileName(buf.Location.Directory)} · {FormatBytes(buf.OriginalBytes.LongLength)}",
                cssClass: "tl-muted tl-small", xalign: 0.5f));
            if (session.Location.Kind == HostKind.Local)
            {
                var p = AppChannel.ExpandHome(buf.Location.Directory);
                LinuxNative.tl_gtk_box_append(imgBox, GtkUi.Button("Open Externally", () => GtkUi.OpenExternally(p)));
            }
            LinuxNative.tl_gtk_box_append(pane.BodySlot, GtkUi.Scrolled(imgBox));
            return;
        }

        if (buf.IsPdf || buf.IsBinary)
        {
            var card = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-card");
            LinuxNative.tl_gtk_widget_set_margins(card, 24, 24, 24, 24);
            LinuxNative.tl_gtk_widget_set_align(card, 3, 3);
            var kindTitle = buf.IsPdf ? "PDF Document" : "Binary File";
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label($"📄 {kindTitle}: {Path.GetFileName(buf.Location.Directory)}", cssClass: "tl-h2"));
            var info = $"{FormatBytes(buf.OriginalBytes.LongLength)} · SHA-256 {buf.ExpectedFingerprint[..12]}";
            if (buf.IsPdf)
            {
                var pageEst = CountPdfPagesEstimate(buf.OriginalBytes);
                if (pageEst > 0) info += $" · ~{pageEst} page(s)";
            }
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label(info, cssClass: "tl-muted tl-mono tl-small"));
            if (session.Location.Kind == HostKind.Local)
            {
                var localPath = AppChannel.ExpandHome(buf.Location.Directory);
                var openBtn = GtkUi.Button(buf.IsPdf ? "Open PDF Viewer (xdg-open)" : "Open Externally",
                    () => GtkUi.OpenExternally(localPath),
                    cssClass: "tl-btn-primary");
                LinuxNative.tl_gtk_widget_set_align(openBtn, 1, 3);
                LinuxNative.tl_gtk_box_append(card, openBtn);
            }
            LinuxNative.tl_gtk_box_append(pane.BodySlot, card);
            return;
        }

        LinuxNative.tl_gtk_box_append(pane.BodySlot, pane.CodeSplitBox);
        pane.SuppressChange = true;
        try
        {
            LinuxNative.tl_gtk_textview_set_text(pane.CodeTextView, buf.CurrentText);
        }
        finally
        {
            pane.SuppressChange = false;
        }

        UpdateLineGutter(pane, buf.CurrentText);
        ApplyEditorHighlights(pane);
    }

    private void OnCodeBufferChanged(EditorPaneWidgets pane)
    {
        if (pane.SuppressChange || pane.ActivePath is null) return;
        if (FindBuffer(pane.ActivePath, pane.IsSecondary) is not { } buf) return;

        buf.CurrentText = GtkUi.GetTextViewText(pane.CodeTextView);
        UpdateLineGutter(pane, buf.CurrentText);
        RenderPaneTabs(pane);

        // Debounced syntax highlighting (90ms)
        GtkUi.StopTimer(ref highlightDebounceTimer);
        highlightDebounceTimer = GtkUi.StartTimer(90, () =>
        {
            highlightDebounceTimer = 0;
            if (!disposed) ApplyEditorHighlights(pane);
            return false;
        });

        // Debounced crash-recovery draft persistence (450ms)
        GtkUi.StopTimer(ref recoveryDebounceTimer);
        recoveryDebounceTimer = GtkUi.StartTimer(450, () =>
        {
            recoveryDebounceTimer = 0;
            if (!disposed) PersistRecoveryDraft(buf);
            return false;
        });
    }

    private void PersistRecoveryDraft(OpenBuffer buf)
    {
        try
        {
            if (!buf.IsDirty)
            {
                recovery.Remove(buf.Location.Directory);
                return;
            }
            var encoded = EncodeBufferBytes(buf.CurrentText, buf.EncodingKind, buf.UsesCrlf);
            recovery.Save(buf.Location.Directory, buf.OriginalBytes, encoded);
        }
        catch { }
    }

    private static void UpdateLineGutter(EditorPaneWidgets pane, string text)
    {
        var lines = 1;
        foreach (var ch in text)
        {
            if (ch == '\n') lines++;
        }
        var sb = new StringBuilder(lines * 5);
        for (var i = 1; i <= lines; i++)
        {
            if (i > 1) sb.Append('\n');
            sb.Append(i.ToString().PadLeft(4));
        }
        LinuxNative.tl_gtk_textview_set_text(pane.GutterTextView, sb.ToString());
    }

    private void ApplyEditorHighlights(EditorPaneWidgets pane)
    {
        if (pane.ActivePath is null || FindBuffer(pane.ActivePath, pane.IsSecondary) is not { } buf)
            return;
        if (buf.IsImage || buf.IsPdf || buf.IsBinary)
            return;

        var pal = paletteProvider();
        var text = buf.CurrentText;
        var syntaxSpans = SyntaxHighlighter.Highlight(text, buf.Location.Directory);
        var styleSpans = new List<GtkTextStyleSpan>(syntaxSpans.Count + 16);

        foreach (var sp in syntaxSpans)
        {
            styleSpans.Add(new GtkTextStyleSpan(
                sp.Start,
                sp.End,
                ForegroundRgb: SyntaxHighlighter.RgbFor(sp.Kind, pal.IsNight),
                Bold: sp.Kind is SyntaxTokenKind.Keyword or SyntaxTokenKind.Heading,
                Italic: sp.Kind == SyntaxTokenKind.Comment));
        }

        // Overlay Find query highlights if active
        var matches = 0;
        if (!string.IsNullOrEmpty(findQuery))
        {
            var idx = 0;
            while (idx < text.Length)
            {
                var hit = text.IndexOf(findQuery, idx, StringComparison.OrdinalIgnoreCase);
                if (hit < 0) break;
                var isCurrent = matches == (findMatchIndex >= 0 ? findMatchIndex : 0);
                styleSpans.Add(new GtkTextStyleSpan(
                    hit,
                    hit + findQuery.Length,
                    ForegroundRgb: 0x101013u,
                    BackgroundRgb: isCurrent ? pal.Accent : 0xFBBF24u,
                    Bold: isCurrent));
                matches++;
                idx = hit + Math.Max(1, findQuery.Length);
            }
            LinuxNative.tl_gtk_label_set_text(findCountLabel,
                matches == 0 ? "0 matches" : $"{(findMatchIndex % matches + matches) % matches + 1}/{matches}");
        }
        else
        {
            LinuxNative.tl_gtk_label_set_text(findCountLabel, "");
        }

        GtkUi.ApplyTextViewSpans(pane.CodeTextView, text, styleSpans);
    }

    private void ToggleFindBar()
    {
        LinuxNative.tl_gtk_widget_set_visible(findBar, 1);
        LinuxNative.tl_gtk_widget_grab_focus(findEntry);
    }

    private void HideFindBar()
    {
        findQuery = "";
        LinuxNative.tl_gtk_entry_set_text(findEntry, "");
        LinuxNative.tl_gtk_widget_set_visible(findBar, 0);
        ApplyEditorHighlights(ActivePane());
    }

    private void StepFindMatch(int delta)
    {
        findMatchIndex = Math.Max(0, findMatchIndex + delta);
        ApplyEditorHighlights(ActivePane());
    }

    public async Task SaveActiveBufferAsync()
    {
        var pane = ActivePane();
        if (pane.ActivePath is null || FindBuffer(pane.ActivePath, pane.IsSecondary) is not { } buf)
            return;
        if (buf.IsImage || buf.IsPdf || buf.IsBinary)
            return;

        var encoded = EncodeBufferBytes(buf.CurrentText, buf.EncodingKind, buf.UsesCrlf);
        try
        {
            var newFp = await CreateFilesClient().Save(buf.Location, encoded, buf.ExpectedFingerprint);
            buf.OriginalBytes = encoded;
            buf.ExpectedFingerprint = newFp;
            buf.CleanText = buf.CurrentText;
            buf.HasRecoveredDraft = false;
            recovery.Remove(buf.Location.Directory);

            GtkUi.Dispatch(() =>
            {
                LinuxNative.tl_gtk_widget_set_visible(pane.RecoveryBanner, 0);
                RenderPaneTabs(pane);
                SetStatus($"Saved {Path.GetFileName(buf.Location.Directory)}");
            });
        }
        catch (IOException ex) when (ex.Message.Contains("changed on disk", StringComparison.OrdinalIgnoreCase))
        {
            var overwrite = await GtkDialogs.ConfirmAsync(
                parentWindow,
                "Conflict on Disk",
                $"'{Path.GetFileName(buf.Location.Directory)}' was modified on disk outside Termiable.\n\nOverwrite disk changes with your editor buffer, or Cancel to reload?",
                confirmLabel: "Overwrite Disk",
                destructive: true);

            if (overwrite)
            {
                var latest = await CreateFilesClient().Read(buf.Location);
                var forcedFp = await CreateFilesClient().Save(buf.Location, encoded, latest.Fingerprint);
                buf.OriginalBytes = encoded;
                buf.ExpectedFingerprint = forcedFp;
                buf.CleanText = buf.CurrentText;
                buf.HasRecoveredDraft = false;
                recovery.Remove(buf.Location.Directory);
                GtkUi.Dispatch(() =>
                {
                    LinuxNative.tl_gtk_widget_set_visible(pane.RecoveryBanner, 0);
                    RenderPaneTabs(pane);
                    SetStatus($"Overwrote {Path.GetFileName(buf.Location.Directory)}");
                });
            }
            else
            {
                var reload = await GtkDialogs.ConfirmAsync(
                    parentWindow,
                    "Reload from Disk",
                    "Discard unsaved edits and reload the latest file from disk?",
                    confirmLabel: "Reload",
                    destructive: true);
                if (reload)
                {
                    var latest = await CreateFilesClient().Read(buf.Location);
                    var (_, _, _, freshText) = DecodeBufferBytes(latest.Bytes, skipText: false);
                    buf.OriginalBytes = latest.Bytes;
                    buf.ExpectedFingerprint = latest.Fingerprint;
                    buf.CleanText = freshText;
                    buf.CurrentText = freshText;
                    buf.HasRecoveredDraft = false;
                    recovery.Remove(buf.Location.Directory);
                    GtkUi.Dispatch(() =>
                    {
                        RenderPaneContent(pane);
                        RenderPaneTabs(pane);
                        SetStatus($"Reloaded {Path.GetFileName(buf.Location.Directory)}");
                    });
                }
            }
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Save Failed", ex.Message);
        }
    }

    private async Task CloseBufferAsync(string path, bool secondary)
    {
        if (FindBuffer(path, secondary) is not { } buf)
            return;

        if (buf.IsDirty)
        {
            var discard = await GtkDialogs.ConfirmAsync(
                parentWindow,
                "Unsaved Changes",
                $"Discard unsaved changes to '{Path.GetFileName(path)}'?",
                confirmLabel: "Discard Changes",
                destructive: true);
            if (!discard) return;
        }

        openBuffers.Remove(buf);
        recovery.Remove(path);
        var pane = secondary ? secondaryPane : primaryPane;
        if (pane.ActivePath == path)
            pane.ActivePath = openBuffers.FirstOrDefault(b => b.Secondary == secondary)?.Location.Directory;

        RebuildEditorsLayout();
        SyncExplorerStateToSession();
    }

    private void SyncExplorerStateToSession()
    {
        session.Explorer.ExpandedPaths = [.. expandedPaths];
        session.Explorer.Documents = openBuffers
            .Select(b => new ExplorerDocumentState(b.Location, b.Secondary, b.Pinned))
            .ToList();
        onWorkspaceDirty();
    }

    private static (bool IsBinary, TextFileEncoding Encoding, bool UsesCrlf, string Text) DecodeBufferBytes(
        byte[] bytes,
        bool skipText)
    {
        if (skipText || bytes.Length == 0)
            return (false, TextFileEncoding.Utf8NoBom, false, "");

        TextFileEncoding kind;
        string raw;
        if (bytes.Length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE)
        {
            kind = TextFileEncoding.Utf16LeBom;
            raw = Encoding.Unicode.GetString(bytes, 2, bytes.Length - 2);
        }
        else if (bytes.Length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF)
        {
            kind = TextFileEncoding.Utf16BeBom;
            raw = Encoding.BigEndianUnicode.GetString(bytes, 2, bytes.Length - 2);
        }
        else if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
        {
            kind = TextFileEncoding.Utf8Bom;
            raw = Encoding.UTF8.GetString(bytes, 3, bytes.Length - 3);
        }
        else
        {
            var probeLen = Math.Min(bytes.Length, 8192);
            if (bytes.AsSpan(0, probeLen).IndexOf((byte)0) >= 0)
                return (true, TextFileEncoding.Utf8NoBom, false, "");
            kind = TextFileEncoding.Utf8NoBom;
            raw = Encoding.UTF8.GetString(bytes);
        }

        var hasCrlf = raw.Contains("\r\n", StringComparison.Ordinal);
        var normalized = raw.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        return (false, kind, hasCrlf, normalized);
    }

    private static byte[] EncodeBufferBytes(string normalizedText, TextFileEncoding kind, bool usesCrlf)
    {
        var lineAdjusted = usesCrlf
            ? normalizedText.Replace("\r\n", "\n", StringComparison.Ordinal).Replace("\n", "\r\n", StringComparison.Ordinal)
            : normalizedText;

        return kind switch
        {
            TextFileEncoding.Utf8Bom => [0xEF, 0xBB, 0xBF, .. Encoding.UTF8.GetBytes(lineAdjusted)],
            TextFileEncoding.Utf16LeBom => [0xFF, 0xFE, .. Encoding.Unicode.GetBytes(lineAdjusted)],
            TextFileEncoding.Utf16BeBom => [0xFE, 0xFF, .. Encoding.BigEndianUnicode.GetBytes(lineAdjusted)],
            _ => Encoding.UTF8.GetBytes(lineAdjusted)
        };
    }

    private static int CountPdfPagesEstimate(byte[] pdfBytes)
    {
        var ascii = Encoding.Latin1.GetString(pdfBytes, 0, Math.Min(pdfBytes.Length, 512 * 1024));
        var count = 0;
        var idx = 0;
        while ((idx = ascii.IndexOf("/Type /Page", idx, StringComparison.Ordinal)) >= 0)
        {
            var after = idx + "/Type /Page".Length;
            if (after >= ascii.Length || ascii[after] != 's')
                count++;
            idx = after;
        }
        return count;
    }

    private string ResolveDefaultParentDir() =>
        activeRoots.FirstOrDefault() ?? session.Location.Directory;

    private static string? PosixParent(string path)
    {
        var trimmed = path.TrimEnd('/');
        var slash = trimmed.LastIndexOf('/');
        return slash <= 0 ? (path.StartsWith('/') ? "/" : null) : trimmed[..slash];
    }

    private static string FormatBytes(long size)
    {
        if (size >= 1024 * 1024) return $"{size / (1024.0 * 1024.0):F1} MB";
        if (size >= 1024) return $"{size / 1024.0:F1} KB";
        return $"{size} B";
    }

    private void SetStatus(string msg) => LinuxNative.tl_gtk_label_set_text(statusLabel, msg);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        GtkUi.StopTimer(ref highlightDebounceTimer);
        GtkUi.StopTimer(ref recoveryDebounceTimer);
        foreach (var buf in openBuffers)
            PersistRecoveryDraft(buf);
        LinuxNative.tl_gtk_widget_detach(primaryPane.CodeSplitBox);
        LinuxNative.tl_gtk_widget_detach(secondaryPane.CodeSplitBox);
        DetachEditorContainers();
        LinuxNative.tl_gtk_widget_release(primaryPane.CodeSplitBox);
        LinuxNative.tl_gtk_widget_release(secondaryPane.CodeSplitBox);
        LinuxNative.tl_gtk_widget_release(primaryPane.Container);
        LinuxNative.tl_gtk_widget_release(secondaryPane.Container);
    }
}
