using System.Text;
using Termiable.Core.Execution;
using Termiable.Core.GitDiff;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.GitDiff;

internal sealed class LinuxGitDiffView : IDisposable
{
    private readonly SessionState session;
    private readonly nint parentWindow;
    private readonly Func<IReadOnlyList<SshConnection>> connectionsProvider;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Func<IReadOnlyList<string>> candidateDirectoriesProvider;
    private readonly Action<string> onOpenInFileExplorer;
    private readonly Action onWorkspaceDirty;

    private readonly GitDiffService service = new();
    private readonly GitDiffWatcher watcher = new();

    private readonly nint repoDropdown;
    private readonly nint branchLabel;
    private readonly nint allScopeBtn;
    private readonly nint unstagedScopeBtn;
    private readonly nint stagedScopeBtn;
    private readonly nint totalsAddLabel;
    private readonly nint totalsDelLabel;
    private readonly nint unifiedModeBtn;
    private readonly nint splitModeBtn;
    private readonly nint findBar;
    private readonly nint findEntry;
    private readonly nint findCountLabel;
    private readonly nint fileFilterEntry;
    private readonly nint filesListBox;
    private readonly nint diffHostBox;
    private readonly nint unifiedScroll;
    private readonly nint unifiedTextView;
    private readonly nint splitPaned;
    private readonly nint splitLeftScroll;
    private readonly nint splitLeftTextView;
    private readonly nint splitRightScroll;
    private readonly nint splitRightTextView;

    private GitDiffSnapshot snapshot = GitDiffSnapshot.NotARepository();
    private IReadOnlyList<GitRepositoryInfo> currentRepos = [];
    private readonly List<int> hunkLineOffsets = [];
    private int currentHunkIndex = -1;
    private string fileFilter = "";
    private string findQuery = "";
    private int refreshInFlight;
    private int refreshQueued;
    private bool suppressRepoDropdown;
    private bool disposed;

    public nint RootWidget { get; }

    public LinuxGitDiffView(
        SessionState session,
        nint parentWindow,
        Func<IReadOnlyList<SshConnection>> connectionsProvider,
        Func<ThemePalette> paletteProvider,
        Func<IReadOnlyList<string>> candidateDirectoriesProvider,
        Action<string> onOpenInFileExplorer,
        Action onWorkspaceDirty)
    {
        this.session = session;
        this.parentWindow = parentWindow;
        this.connectionsProvider = connectionsProvider;
        this.paletteProvider = paletteProvider;
        this.candidateDirectoriesProvider = candidateDirectoriesProvider;
        this.onOpenInFileExplorer = onOpenInFileExplorer;
        this.onWorkspaceDirty = onWorkspaceDirty;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // Top Toolbar
        var toolbar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        repoDropdown = GtkUi.DropDown(["Repository"], 0, idx =>
        {
            if (suppressRepoDropdown || idx < 0 || idx >= currentRepos.Count) return;
            session.GitDiff.RepositoryRoot = currentRepos[idx].Root;
            onWorkspaceDirty();
            _ = RefreshAsync();
        });
        branchLabel = GtkUi.Label("⎇ —", cssClass: "tl-pill tl-mono");

        allScopeBtn = GtkUi.Button("All (0)", () => SetScope(GitDiffScope.All), cssClass: "tl-btn-flat");
        unstagedScopeBtn = GtkUi.Button("Unstaged (0)", () => SetScope(GitDiffScope.Unstaged), cssClass: "tl-btn-flat");
        stagedScopeBtn = GtkUi.Button("Staged (0)", () => SetScope(GitDiffScope.Staged), cssClass: "tl-btn-flat");

        totalsAddLabel = GtkUi.Label("+0", cssClass: "tl-add tl-mono tl-small");
        totalsDelLabel = GtkUi.Label("-0", cssClass: "tl-del tl-mono tl-small");

        unifiedModeBtn = GtkUi.Button("Unified", () => SetViewMode(GitDiffViewMode.Unified), cssClass: "tl-btn-flat");
        splitModeBtn = GtkUi.Button("Split", () => SetViewMode(GitDiffViewMode.Split), cssClass: "tl-btn-flat");

        LinuxNative.tl_gtk_box_append(toolbar, repoDropdown);
        LinuxNative.tl_gtk_box_append(toolbar, branchLabel);
        LinuxNative.tl_gtk_box_append(toolbar, allScopeBtn);
        LinuxNative.tl_gtk_box_append(toolbar, unstagedScopeBtn);
        LinuxNative.tl_gtk_box_append(toolbar, stagedScopeBtn);
        LinuxNative.tl_gtk_box_append(toolbar, totalsAddLabel);
        LinuxNative.tl_gtk_box_append(toolbar, totalsDelLabel);

        var spacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(spacer, 1, 0);
        LinuxNative.tl_gtk_box_append(toolbar, spacer);

        LinuxNative.tl_gtk_box_append(toolbar, unifiedModeBtn);
        LinuxNative.tl_gtk_box_append(toolbar, splitModeBtn);
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("↑ Hunk", () => JumpHunk(-1), "Alt+Up", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("↓ Hunk", () => JumpHunk(1), "Alt+Down", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("Copy Diff", CopyActiveDiff, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("🔍", ToggleFindBar, "Find (Ctrl+F)", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(toolbar, GtkUi.Button("↻", () => _ = RefreshAsync(), "Refresh (Ctrl+R)", "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(RootWidget, toolbar);

        // Collapsible Find bar
        findBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        findEntry = GtkUi.Entry("", "Find in diff…", onChanged: q =>
        {
            findQuery = q;
            RenderDiffContent();
        });
        LinuxNative.tl_gtk_widget_set_size_request(findEntry, 240, -1);
        findCountLabel = GtkUi.Label("", cssClass: "tl-muted tl-mono tl-small");
        LinuxNative.tl_gtk_box_append(findBar, GtkUi.Label("Find:", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(findBar, findEntry);
        LinuxNative.tl_gtk_box_append(findBar, findCountLabel);
        LinuxNative.tl_gtk_box_append(findBar, GtkUi.Button("✕", () =>
        {
            findQuery = "";
            LinuxNative.tl_gtk_entry_set_text(findEntry, "");
            LinuxNative.tl_gtk_widget_set_visible(findBar, 0);
            RenderDiffContent();
        }, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_widget_set_visible(findBar, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, findBar);

        // Left changed-files list | Right diff viewer
        var mainPaned = LinuxNative.tl_gtk_paned_new(vertical: 0);
        LinuxNative.tl_gtk_widget_set_expand(mainPaned, 1, 1);

        var leftCol = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-sidebar");
        LinuxNative.tl_gtk_widget_set_margins(leftCol, 6, 6, 6, 6);
        fileFilterEntry = GtkUi.Entry("", "Filter changed files…", onChanged: f =>
        {
            fileFilter = f.Trim();
            RenderFileList();
        });
        filesListBox = GtkUi.Box(vertical: true, spacing: 2);
        LinuxNative.tl_gtk_box_append(leftCol, fileFilterEntry);
        LinuxNative.tl_gtk_box_append(leftCol, GtkUi.Scrolled(filesListBox));
        LinuxNative.tl_gtk_widget_set_size_request(leftCol, 260, -1);

        diffHostBox = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(diffHostBox, 1, 1);

        unifiedTextView = GtkUi.TextView(monospace: true, editable: false, wrap: false);
        unifiedScroll = GtkUi.Scrolled(unifiedTextView);

        splitPaned = LinuxNative.tl_gtk_paned_new(vertical: 0);
        LinuxNative.tl_gtk_widget_set_expand(splitPaned, 1, 1);
        splitLeftTextView = GtkUi.TextView(monospace: true, editable: false, wrap: false);
        splitRightTextView = GtkUi.TextView(monospace: true, editable: false, wrap: false);
        splitLeftScroll = GtkUi.Scrolled(splitLeftTextView);
        splitRightScroll = GtkUi.Scrolled(splitRightTextView);
        LinuxNative.tl_gtk_scrolled_sync_vertical(splitLeftScroll, splitRightScroll);
        LinuxNative.tl_gtk_paned_set_children(splitPaned, splitLeftScroll, splitRightScroll, 1, 0, 1, 0);
        LinuxNative.tl_gtk_paned_set_position(splitPaned, 420);
        LinuxNative.tl_gtk_widget_retain(unifiedScroll);
        LinuxNative.tl_gtk_widget_retain(splitPaned);

        LinuxNative.tl_gtk_paned_set_children(mainPaned, leftCol, diffHostBox, 0, 0, 1, 0);
        LinuxNative.tl_gtk_paned_set_position(mainPaned, 270);
        LinuxNative.tl_gtk_box_append(RootWidget, mainPaned);

        watcher.Changed += () => GtkUi.Dispatch(() => _ = RefreshAsync());
        UpdateToolbarButtonStates();
        _ = RefreshAsync();
    }

    private GitDiffScope ActiveScope => GitDiffModelExtensions.ParseScope(session.GitDiff.Scope);
    private GitDiffViewMode ActiveViewMode => GitDiffModelExtensions.ParseViewMode(session.GitDiff.ViewMode);

    public void SetVisible(bool visible) => watcher.SetVisible(visible);

    public void RefreshTheme() => RenderDiffContent();

    public bool HandleShortcut(uint keyval, bool ctrl, bool shift, bool alt)
    {
        if (ctrl && !shift && !alt && keyval is 'r' or 'R')
        {
            _ = RefreshAsync();
            return true;
        }
        if (ctrl && !shift && !alt && keyval is 'f' or 'F')
        {
            ToggleFindBar();
            return true;
        }
        if (alt && !ctrl && !shift && keyval == 0xFF52) // Alt+Up
        {
            JumpHunk(-1);
            return true;
        }
        if (alt && !ctrl && !shift && keyval == 0xFF54) // Alt+Down
        {
            JumpHunk(1);
            return true;
        }
        return false;
    }

    private void ToggleFindBar()
    {
        LinuxNative.tl_gtk_widget_set_visible(findBar, 1);
        LinuxNative.tl_gtk_widget_grab_focus(findEntry);
    }

    private void SetScope(GitDiffScope scope)
    {
        session.GitDiff.Scope = scope.ToWireValue();
        onWorkspaceDirty();
        UpdateToolbarButtonStates();
        _ = RefreshAsync();
    }

    private void SetViewMode(GitDiffViewMode mode)
    {
        session.GitDiff.ViewMode = mode.ToWireValue();
        onWorkspaceDirty();
        UpdateToolbarButtonStates();
        RenderDiffContent();
    }

    private void UpdateToolbarButtonStates()
    {
        SetSelectedClass(allScopeBtn, ActiveScope == GitDiffScope.All);
        SetSelectedClass(unstagedScopeBtn, ActiveScope == GitDiffScope.Unstaged);
        SetSelectedClass(stagedScopeBtn, ActiveScope == GitDiffScope.Staged);
        SetSelectedClass(unifiedModeBtn, ActiveViewMode == GitDiffViewMode.Unified);
        SetSelectedClass(splitModeBtn, ActiveViewMode == GitDiffViewMode.Split);
    }

    private static void SetSelectedClass(nint widget, bool selected)
    {
        if (selected) LinuxNative.tl_gtk_widget_add_css_class(widget, "tl-btn-selected");
        else LinuxNative.tl_gtk_widget_remove_css_class(widget, "tl-btn-selected");
    }

    public async Task RefreshAsync()
    {
        if (disposed) return;
        if (Interlocked.Exchange(ref refreshInFlight, 1) != 0)
        {
            Interlocked.Exchange(ref refreshQueued, 1);
            return;
        }

        try
        {
            do
            {
                Interlocked.Exchange(ref refreshQueued, 0);
                var dirs = candidateDirectoriesProvider();
                var paneIds = session.Tabs.SelectMany(t => t.Root.Panes()).Select(p => p.Id).ToArray();
                var snap = await service.GetSnapshotAsync(
                    session.Location,
                    connectionsProvider(),
                    dirs,
                    paneIds,
                    session.GitDiff.RepositoryRoot,
                    ActiveScope);

                GtkUi.Dispatch(() =>
                {
                    if (disposed) return;
                    snapshot = snap;
                    if (snap.IsRepo && snap.RepositoryRoot is not null)
                        watcher.Watch(snap.RepositoryRoot, snap.ActiveGitDir, session.Location.Kind);
                    else
                        watcher.Stop();

                    ApplySnapshotToUi();
                });
            }
            while (!disposed && Interlocked.Exchange(ref refreshQueued, 0) != 0);
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() =>
            {
                if (!disposed)
                    LinuxNative.tl_gtk_label_set_text(branchLabel, $"⚠ {ex.Message}");
            });
        }
        finally
        {
            Interlocked.Exchange(ref refreshInFlight, 0);
        }
    }

    private void ApplySnapshotToUi()
    {
        currentRepos = snapshot.Repositories;
        suppressRepoDropdown = true;
        try
        {
            if (currentRepos.Count == 0)
            {
                GtkUi.SetDropDownItems(repoDropdown, ["Not a Git repository"], 0);
            }
            else
            {
                var labels = currentRepos.Select(r => r.Name).ToArray();
                var selIdx = Math.Max(0, currentRepos.ToList().FindIndex(r => r.Root == snapshot.RepositoryRoot));
                GtkUi.SetDropDownItems(repoDropdown, labels, selIdx);
            }
        }
        finally
        {
            suppressRepoDropdown = false;
        }

        if (!snapshot.IsRepo)
        {
            LinuxNative.tl_gtk_label_set_text(branchLabel, "Not a Git repo");
            LinuxNative.tl_gtk_button_set_label(allScopeBtn, "All (0)");
            LinuxNative.tl_gtk_button_set_label(unstagedScopeBtn, "Unstaged (0)");
            LinuxNative.tl_gtk_button_set_label(stagedScopeBtn, "Staged (0)");
            LinuxNative.tl_gtk_label_set_text(totalsAddLabel, "+0");
            LinuxNative.tl_gtk_label_set_text(totalsDelLabel, "-0");
            RenderFileList();
            RenderDiffContent();
            return;
        }

        var ab = new StringBuilder($"⎇ {snapshot.Branch ?? "HEAD"}");
        if (snapshot.Ahead > 0) ab.Append($" ↑{snapshot.Ahead}");
        if (snapshot.Behind > 0) ab.Append($" ↓{snapshot.Behind}");
        LinuxNative.tl_gtk_label_set_text(branchLabel, ab.ToString());

        LinuxNative.tl_gtk_button_set_label(allScopeBtn, $"All ({snapshot.ScopeCounts.All})");
        LinuxNative.tl_gtk_button_set_label(unstagedScopeBtn, $"Unstaged ({snapshot.ScopeCounts.Unstaged})");
        LinuxNative.tl_gtk_button_set_label(stagedScopeBtn, $"Staged ({snapshot.ScopeCounts.Staged})");
        LinuxNative.tl_gtk_label_set_text(totalsAddLabel, $"+{snapshot.TotalAdditions}");
        LinuxNative.tl_gtk_label_set_text(totalsDelLabel, $"-{snapshot.TotalDeletions}");

        if (session.GitDiff.SelectedPath is { } sel &&
            snapshot.Files.All(f => !string.Equals(f.Path, sel, StringComparison.Ordinal)))
        {
            session.GitDiff.SelectedPath = null;
        }

        RenderFileList();
        RenderDiffContent();
    }

    private void RenderFileList()
    {
        LinuxNative.tl_gtk_box_clear(filesListBox);
        if (!snapshot.IsRepo)
        {
            LinuxNative.tl_gtk_box_append(filesListBox,
                GtkUi.Label("Open a Git repository folder to inspect changed files.", cssClass: "tl-muted tl-small", wrap: true));
            return;
        }

        var allSelected = string.IsNullOrEmpty(session.GitDiff.SelectedPath);
        var allBtn = GtkUi.Button($"All Changes ({snapshot.Files.Count})", () =>
        {
            session.GitDiff.SelectedPath = null;
            onWorkspaceDirty();
            RenderFileList();
            RenderDiffContent();
        }, cssClass: allSelected ? "tl-btn-flat tl-row-selected tl-bold" : "tl-btn-flat tl-bold");
        LinuxNative.tl_gtk_box_append(filesListBox, allBtn);

        var visibleFiles = string.IsNullOrEmpty(fileFilter)
            ? snapshot.Files
            : snapshot.Files.Where(f => f.DisplayPath.Contains(fileFilter, StringComparison.OrdinalIgnoreCase)).ToArray();

        foreach (var file in visibleFiles)
        {
            var captured = file;
            var isSelected = string.Equals(session.GitDiff.SelectedPath, file.Path, StringComparison.Ordinal);
            var row = GtkUi.Box(vertical: false, spacing: 4, cssClass: isSelected ? "tl-sidebar-row tl-sidebar-row-selected" : "tl-sidebar-row");

            var badgeCss = file.Status switch
            {
                GitFileChangeStatus.Added or GitFileChangeStatus.Untracked => "tl-add tl-mono tl-small",
                GitFileChangeStatus.Deleted or GitFileChangeStatus.Unmerged => "tl-del tl-mono tl-small",
                _ => "tl-accent tl-mono tl-small"
            };
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label($"[{file.Badge}]", cssClass: badgeCss));

            var labelText = string.IsNullOrEmpty(file.ParentDirectory)
                ? file.FileName
                : $"{file.FileName}  ·  {file.ParentDirectory}";
            var selectBtn = GtkUi.Button(labelText, () =>
            {
                session.GitDiff.SelectedPath = captured.Path;
                onWorkspaceDirty();
                RenderFileList();
                RenderDiffContent();
            }, tooltip: $"{file.DisplayPath} (+{file.Additions} / -{file.Deletions})", cssClass: "tl-btn-flat");
            LinuxNative.tl_gtk_widget_set_expand(selectBtn, 1, 0);
            LinuxNative.tl_gtk_box_append(row, selectBtn);

            if (ActiveScope == GitDiffScope.Staged || (file.IsStaged && !file.IsUnstaged))
            {
                LinuxNative.tl_gtk_box_append(row, GtkUi.Button("−", () => _ = UnstageFileAsync(captured), "Unstage", "tl-btn-flat tl-small"));
            }
            else
            {
                LinuxNative.tl_gtk_box_append(row, GtkUi.Button("+", () => _ = StageFileAsync(captured), "Stage", "tl-btn-flat tl-small"));
            }

            GtkUi.AttachRightClick(row, (x, y) => ShowFileContextMenu(row, captured, x, y));
            GtkUi.AttachRightClick(selectBtn, (x, y) => ShowFileContextMenu(selectBtn, captured, x, y));
            LinuxNative.tl_gtk_box_append(filesListBox, row);
        }
    }

    private void ShowFileContextMenu(nint anchor, GitChangedFile file, double x, double y)
    {
        var repoRoot = snapshot.RepositoryRoot ?? session.Location.Directory;
        var fullPath = (session.Location with { Directory = repoRoot }).Combine(file.Path);
        var items = new List<(string Label, Action? Handler, bool Enabled)>();

        if (file.IsUnstaged || file.IsUntracked)
            items.Add(("Stage File", () => _ = StageFileAsync(file), true));
        if (file.IsStaged)
            items.Add(("Unstage File", () => _ = UnstageFileAsync(file), true));

        var discardLabel = file.IsUntracked ? "Move to Trash…" : "Discard Changes…";
        items.Add((discardLabel, () => _ = DiscardFileAsync(file), true));
        items.Add(("---", null, false));
        items.Add(("Open in File Explorer", () => onOpenInFileExplorer(fullPath), true));
        items.Add(("Copy Relative Path", () => LinuxNative.tl_gtk_clipboard_set_text(file.Path), true));
        items.Add(("Copy Full Path", () => LinuxNative.tl_gtk_clipboard_set_text(fullPath), true));
        items.Add(("Copy File Diff", () =>
        {
            var diff = snapshot.Diffs.FirstOrDefault(d => d.Path == file.Path);
            if (diff is not null && !string.IsNullOrEmpty(diff.RawDiff))
                LinuxNative.tl_gtk_clipboard_set_text(diff.RawDiff);
        }, true));

        GtkUi.ShowMenu(anchor, items, x, y);
    }

    private async Task StageFileAsync(GitChangedFile file)
    {
        if (snapshot.RepositoryRoot is not { } root) return;
        try
        {
            await service.StageAsync(session.Location with { Directory = root }, connectionsProvider(), file);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Git Stage Failed", ex.Message);
        }
    }

    private async Task UnstageFileAsync(GitChangedFile file)
    {
        if (snapshot.RepositoryRoot is not { } root) return;
        try
        {
            await service.UnstageAsync(session.Location with { Directory = root }, connectionsProvider(), file, snapshot.HasHead);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Git Unstage Failed", ex.Message);
        }
    }

    private async Task DiscardFileAsync(GitChangedFile file)
    {
        if (snapshot.RepositoryRoot is not { } root) return;
        var verb = file.IsUntracked ? "Move untracked file to Trash" : "Discard changes";
        var ok = await GtkDialogs.ConfirmAsync(
            parentWindow,
            verb,
            $"{verb} for '{file.DisplayPath}'?",
            confirmLabel: file.IsUntracked ? "Move to Trash" : "Discard",
            destructive: true);
        if (!ok) return;

        try
        {
            await service.DiscardAsync(session.Location with { Directory = root }, connectionsProvider(), file, ActiveScope, snapshot.HasHead);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Git Discard Failed", ex.Message);
        }
    }

    private IReadOnlyList<GitFileDiff> ActiveFileDiffs()
    {
        if (!string.IsNullOrEmpty(session.GitDiff.SelectedPath))
            return snapshot.Diffs.Where(d => string.Equals(d.Path, session.GitDiff.SelectedPath, StringComparison.Ordinal)).ToArray();
        return snapshot.Diffs;
    }

    private void RenderDiffContent()
    {
        LinuxNative.tl_gtk_widget_detach(unifiedScroll);
        LinuxNative.tl_gtk_widget_detach(splitPaned);
        LinuxNative.tl_gtk_box_clear(diffHostBox);
        hunkLineOffsets.Clear();
        currentHunkIndex = -1;

        var pal = paletteProvider();
        var diffs = ActiveFileDiffs();
        if (!snapshot.IsRepo || diffs.Count == 0)
        {
            var msg = !snapshot.IsRepo ? "No Git repository detected in this session." : "Working tree is clean for the selected scope.";
            var empty = GtkUi.Label(msg, cssClass: "tl-muted", xalign: 0.5f);
            LinuxNative.tl_gtk_widget_set_expand(empty, 1, 1);
            LinuxNative.tl_gtk_widget_set_align(empty, 3, 3);
            LinuxNative.tl_gtk_box_append(diffHostBox, empty);
            return;
        }

        var addRowBg = pal.IsNight ? 0x132B1Eu : 0xDCFCE7u;
        var addWordBg = pal.IsNight ? 0x1F5736u : 0x86EFACu;
        var delRowBg = pal.IsNight ? 0x2F1619u : 0xFEE2E2u;
        var delWordBg = pal.IsNight ? 0x69262Cu : 0xFCA5A5u;
        var hunkBg = pal.IsNight ? 0x1A2234u : 0xE0E7FFu;
        var hunkFg = pal.IsNight ? 0x93C5FDu : 0x1D4ED8u;

        if (ActiveViewMode == GitDiffViewMode.Unified)
        {
            LinuxNative.tl_gtk_box_append(diffHostBox, unifiedScroll);
            var sb = new StringBuilder(16384);
            var spans = new List<GtkTextStyleSpan>();
            var lineNo = 0;

            foreach (var diff in diffs)
            {
                AppendFileBanner(sb, spans, diff, pal, ref lineNo);
                foreach (var uLine in diff.UnifiedLines)
                {
                    if (uLine.Kind == GitDiffLineKind.Header)
                        continue;

                    var lineStart = sb.Length;
                    if (uLine.Kind == GitDiffLineKind.HunkHeader)
                    {
                        hunkLineOffsets.Add(lineNo);
                        sb.Append(uLine.Text).Append('\n');
                        spans.Add(new GtkTextStyleSpan(lineStart, sb.Length - 1, hunkFg, hunkBg, Bold: true));
                        lineNo++;
                        continue;
                    }

                    if (uLine.Kind == GitDiffLineKind.Notice)
                    {
                        sb.Append("          ").Append(uLine.Text).Append('\n');
                        spans.Add(new GtkTextStyleSpan(lineStart, sb.Length - 1, pal.Muted, Italic: true));
                        lineNo++;
                        continue;
                    }

                    var oldNum = uLine.OldLineNumber?.ToString().PadLeft(4) ?? "    ";
                    var newNum = uLine.NewLineNumber?.ToString().PadLeft(4) ?? "    ";
                    var sign = uLine.Kind switch
                    {
                        GitDiffLineKind.Addition => '+',
                        GitDiffLineKind.Deletion => '-',
                        _ => ' '
                    };
                    var gutterPrefix = $"{oldNum} {newNum} {sign} ";
                    sb.Append(gutterPrefix);
                    var contentStart = sb.Length;
                    sb.Append(uLine.Text).Append('\n');
                    var lineEnd = sb.Length - 1;

                    if (uLine.Kind == GitDiffLineKind.Addition)
                    {
                        spans.Add(new GtkTextStyleSpan(lineStart, lineEnd, BackgroundRgb: addRowBg));
                        foreach (var hl in uLine.Highlights)
                            spans.Add(new GtkTextStyleSpan(contentStart + hl.Start, contentStart + hl.End, BackgroundRgb: addWordBg, Bold: true));
                    }
                    else if (uLine.Kind == GitDiffLineKind.Deletion)
                    {
                        spans.Add(new GtkTextStyleSpan(lineStart, lineEnd, BackgroundRgb: delRowBg));
                        foreach (var hl in uLine.Highlights)
                            spans.Add(new GtkTextStyleSpan(contentStart + hl.Start, contentStart + hl.End, BackgroundRgb: delWordBg, Bold: true));
                    }
                    else
                    {
                        spans.Add(new GtkTextStyleSpan(lineStart, lineStart + 9, ForegroundRgb: pal.Muted));
                    }
                    lineNo++;
                }
                sb.Append('\n');
                lineNo++;
            }

            var text = sb.ToString();
            var findHits = OverlayFindSpans(text, spans, pal);
            LinuxNative.tl_gtk_label_set_text(findCountLabel, string.IsNullOrEmpty(findQuery) ? "" : $"{findHits} matches");
            LinuxNative.tl_gtk_textview_set_text(unifiedTextView, text);
            GtkUi.ApplyTextViewSpans(unifiedTextView, text, spans);
        }
        else
        {
            LinuxNative.tl_gtk_box_append(diffHostBox, splitPaned);
            var leftSb = new StringBuilder(8192);
            var rightSb = new StringBuilder(8192);
            var leftSpans = new List<GtkTextStyleSpan>();
            var rightSpans = new List<GtkTextStyleSpan>();
            var lineNo = 0;

            foreach (var diff in diffs)
            {
                var lHead = leftSb.Length;
                var rHead = rightSb.Length;
                var banner = $"── {diff.DisplayPath} (+{diff.Additions} / -{diff.Deletions}) ──\n";
                leftSb.Append(banner);
                rightSb.Append(banner);
                leftSpans.Add(new GtkTextStyleSpan(lHead, leftSb.Length - 1, pal.Accent, pal.Selected, Bold: true));
                rightSpans.Add(new GtkTextStyleSpan(rHead, rightSb.Length - 1, pal.Accent, pal.Selected, Bold: true));
                lineNo++;

                if (!string.IsNullOrEmpty(diff.Notice) && diff.SplitRows.Count == 0)
                {
                    var ln = leftSb.Length;
                    var rn = rightSb.Length;
                    leftSb.Append(diff.Notice).Append('\n');
                    rightSb.Append(diff.Notice).Append('\n');
                    leftSpans.Add(new GtkTextStyleSpan(ln, leftSb.Length - 1, pal.Muted, Italic: true));
                    rightSpans.Add(new GtkTextStyleSpan(rn, rightSb.Length - 1, pal.Muted, Italic: true));
                    lineNo++;
                }

                foreach (var row in diff.SplitRows)
                {
                    if (row.IsHunkHeader)
                    {
                        hunkLineOffsets.Add(lineNo);
                        var hText = (row.HunkHeaderText ?? "@@") + "\n";
                        var ls = leftSb.Length;
                        var rs = rightSb.Length;
                        leftSb.Append(hText);
                        rightSb.Append(hText);
                        leftSpans.Add(new GtkTextStyleSpan(ls, leftSb.Length - 1, hunkFg, hunkBg, Bold: true));
                        rightSpans.Add(new GtkTextStyleSpan(rs, rightSb.Length - 1, hunkFg, hunkBg, Bold: true));
                        lineNo++;
                        continue;
                    }

                    AppendSplitSide(leftSb, leftSpans, row.Left, isLeft: true, pal, addRowBg, addWordBg, delRowBg, delWordBg);
                    AppendSplitSide(rightSb, rightSpans, row.Right, isLeft: false, pal, addRowBg, addWordBg, delRowBg, delWordBg);
                    lineNo++;
                }

                leftSb.Append('\n');
                rightSb.Append('\n');
                lineNo++;
            }

            var leftText = leftSb.ToString();
            var rightText = rightSb.ToString();
            var hits = OverlayFindSpans(leftText, leftSpans, pal) + OverlayFindSpans(rightText, rightSpans, pal);
            LinuxNative.tl_gtk_label_set_text(findCountLabel, string.IsNullOrEmpty(findQuery) ? "" : $"{hits} matches");

            LinuxNative.tl_gtk_textview_set_text(splitLeftTextView, leftText);
            LinuxNative.tl_gtk_textview_set_text(splitRightTextView, rightText);
            GtkUi.ApplyTextViewSpans(splitLeftTextView, leftText, leftSpans);
            GtkUi.ApplyTextViewSpans(splitRightTextView, rightText, rightSpans);
        }
    }

    private static void AppendFileBanner(
        StringBuilder sb,
        List<GtkTextStyleSpan> spans,
        GitFileDiff diff,
        ThemePalette pal,
        ref int lineNo)
    {
        var start = sb.Length;
        sb.Append($"── [{diff.Status.Badge()}] {diff.DisplayPath}  (+{diff.Additions} / -{diff.Deletions}) ──\n");
        spans.Add(new GtkTextStyleSpan(start, sb.Length - 1, pal.Accent, pal.Selected, Bold: true));
        lineNo++;

        if (!string.IsNullOrEmpty(diff.Notice) && diff.Hunks.Count == 0)
        {
            var ns = sb.Length;
            sb.Append("   ").Append(diff.Notice).Append('\n');
            spans.Add(new GtkTextStyleSpan(ns, sb.Length - 1, pal.Muted, Italic: true));
            lineNo++;
        }
    }

    private static void AppendSplitSide(
        StringBuilder sb,
        List<GtkTextStyleSpan> spans,
        GitUnifiedLine? side,
        bool isLeft,
        ThemePalette pal,
        uint addRowBg,
        uint addWordBg,
        uint delRowBg,
        uint delWordBg)
    {
        var start = sb.Length;
        if (side is null)
        {
            sb.Append("       \n");
            spans.Add(new GtkTextStyleSpan(start, sb.Length - 1, BackgroundRgb: pal.Sidebar));
            return;
        }

        var num = (isLeft ? side.OldLineNumber : side.NewLineNumber)?.ToString().PadLeft(4) ?? "    ";
        var sign = side.Kind switch
        {
            GitDiffLineKind.Addition => '+',
            GitDiffLineKind.Deletion => '-',
            _ => ' '
        };
        sb.Append($"{num} {sign} ");
        var contentStart = sb.Length;
        sb.Append(side.Text).Append('\n');
        var end = sb.Length - 1;

        if (side.Kind == GitDiffLineKind.Addition)
        {
            spans.Add(new GtkTextStyleSpan(start, end, BackgroundRgb: addRowBg));
            foreach (var hl in side.Highlights)
                spans.Add(new GtkTextStyleSpan(contentStart + hl.Start, contentStart + hl.End, BackgroundRgb: addWordBg, Bold: true));
        }
        else if (side.Kind == GitDiffLineKind.Deletion)
        {
            spans.Add(new GtkTextStyleSpan(start, end, BackgroundRgb: delRowBg));
            foreach (var hl in side.Highlights)
                spans.Add(new GtkTextStyleSpan(contentStart + hl.Start, contentStart + hl.End, BackgroundRgb: delWordBg, Bold: true));
        }
        else
        {
            spans.Add(new GtkTextStyleSpan(start, start + 4, ForegroundRgb: pal.Muted));
        }
    }

    private int OverlayFindSpans(string text, List<GtkTextStyleSpan> spans, ThemePalette pal)
    {
        if (string.IsNullOrEmpty(findQuery)) return 0;
        var count = 0;
        var idx = 0;
        while (idx < text.Length)
        {
            var hit = text.IndexOf(findQuery, idx, StringComparison.OrdinalIgnoreCase);
            if (hit < 0) break;
            spans.Add(new GtkTextStyleSpan(hit, hit + findQuery.Length, 0x101013u, pal.Accent, Bold: true));
            count++;
            idx = hit + Math.Max(1, findQuery.Length);
        }
        return count;
    }

    private void JumpHunk(int delta)
    {
        if (hunkLineOffsets.Count == 0) return;
        currentHunkIndex = currentHunkIndex < 0
            ? (delta >= 0 ? 0 : hunkLineOffsets.Count - 1)
            : (currentHunkIndex + delta + hunkLineOffsets.Count) % hunkLineOffsets.Count;

        var targetLine = hunkLineOffsets[currentHunkIndex];
        var approxPixelY = Math.Max(0.0, targetLine * 19.0 - 24.0);
        var targetScroll = ActiveViewMode == GitDiffViewMode.Unified ? unifiedScroll : splitLeftScroll;
        LinuxNative.tl_gtk_scrolled_set_vvalue(targetScroll, approxPixelY);
    }

    private void CopyActiveDiff()
    {
        var diffs = ActiveFileDiffs();
        if (diffs.Count == 0) return;
        var raw = string.Join("\n", diffs.Select(d => d.RawDiff).Where(s => !string.IsNullOrEmpty(s)));
        if (!string.IsNullOrEmpty(raw))
            LinuxNative.tl_gtk_clipboard_set_text(raw);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        watcher.Dispose();
        LinuxNative.tl_gtk_widget_detach(unifiedScroll);
        LinuxNative.tl_gtk_widget_detach(splitPaned);
        LinuxNative.tl_gtk_widget_release(unifiedScroll);
        LinuxNative.tl_gtk_widget_release(splitPaned);
    }
}
