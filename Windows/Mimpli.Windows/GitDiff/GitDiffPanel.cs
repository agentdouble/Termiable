using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Termiable.Core.Execution;
using Termiable.Core.GitDiff;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.GitDiff;

internal sealed class GitDiffPanel : IDisposable
{
    private readonly Window owner;
    private readonly SessionState session;
    private readonly WorkspaceState workspace;
    private readonly Action queueSave;
    private readonly Action<ExecutionLocation> openInFileExplorer;
    private readonly GitDiffService service = new();
    private readonly GitDiffWatcher watcher = new();

    private readonly ComboBox repoCombo = new() { MinWidth = 130, MaxWidth = 220, Margin = new Thickness(0, 0, 6, 0) };
    private readonly TextBlock branchLabel = new() { FontFamily = Ui.MonoFont, FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border aheadBehindBadge = new()
    {
        CornerRadius = new CornerRadius(4),
        Padding = new Thickness(6, 2, 6, 2),
        Margin = new Thickness(6, 0, 8, 0),
        Visibility = Visibility.Collapsed
    };
    private readonly TextBlock aheadBehindText = new() { FontFamily = Ui.MonoFont, FontSize = 11.5 };
    private readonly Button scopeAllBtn;
    private readonly Button scopeUnstagedBtn;
    private readonly Button scopeStagedBtn;
    private readonly TextBlock totalsAddText = new() { FontFamily = Ui.MonoFont, FontSize = 12, FontWeight = FontWeights.SemiBold, Margin = new Thickness(8, 0, 4, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock totalsDelText = new() { FontFamily = Ui.MonoFont, FontSize = 12, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly Button modeUnifiedBtn;
    private readonly Button modeSplitBtn;

    private readonly Border findBarBorder = new()
    {
        BorderThickness = new Thickness(0, 0, 0, 1),
        Padding = new Thickness(8, 5, 8, 5),
        Visibility = Visibility.Collapsed
    };
    private readonly TextBox findInput = new() { MinWidth = 200, Margin = new Thickness(0, 0, 6, 0) };
    private readonly TextBlock findCountLabel = new() { FontSize = 11.5, Margin = new Thickness(4, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };

    private readonly TextBox fileFilterBox = new() { Margin = new Thickness(6, 6, 6, 4) };
    private readonly StackPanel fileListStack = new() { Margin = new Thickness(4, 2, 4, 6) };
    private readonly ContentControl diffHost = new();
    private readonly TextBlock statusBanner = new() { Margin = new Thickness(10, 5, 10, 5), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };

    private readonly List<FrameworkElement> hunkAnchors = [];
    private readonly List<FrameworkElement> findMatches = [];
    private ScrollViewer? activePrimaryScroll;
    private ScrollViewer? activeSecondaryScroll;
    private bool syncingSplitScroll;
    private int currentHunkIndex = -1;
    private int currentFindIndex = -1;

    private GitDiffSnapshot snapshot = GitDiffSnapshot.NotARepository();
    private bool suppressRepoCombo;
    private int refreshVersion;
    private bool disposed;

    internal DockPanel View { get; } = new();

    internal GitDiffPanel(
        Window owner,
        SessionState session,
        WorkspaceState workspace,
        Action queueSave,
        Action<ExecutionLocation> openInFileExplorer)
    {
        this.owner = owner;
        this.session = session;
        this.workspace = workspace;
        this.queueSave = queueSave;
        this.openInFileExplorer = openInFileExplorer;

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        statusBanner.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        branchLabel.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);
        aheadBehindBadge.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
        aheadBehindText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAccent);
        aheadBehindBadge.Child = aheadBehindText;
        findCountLabel.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);

        scopeAllBtn = Ui.FlatButton("All (0)", () => SetScope(GitDiffScope.All));
        scopeUnstagedBtn = Ui.FlatButton("Unstaged (0)", () => SetScope(GitDiffScope.Unstaged));
        scopeStagedBtn = Ui.FlatButton("Staged (0)", () => SetScope(GitDiffScope.Staged));

        modeUnifiedBtn = Ui.FlatButton("Unified", () => SetViewMode(GitDiffViewMode.Unified));
        modeSplitBtn = Ui.FlatButton("Split", () => SetViewMode(GitDiffViewMode.Split));

        BuildLayout();

        watcher.Changed += () =>
        {
            if (disposed) return;
            _ = View.Dispatcher.InvokeAsync(() => _ = RefreshAsync(), DispatcherPriority.Background);
        };

        View.Loaded += (_, _) =>
        {
            watcher.SetVisible(true);
            _ = RefreshAsync();
        };
        View.Unloaded += (_, _) => watcher.SetVisible(false);
        View.IsVisibleChanged += (_, _) => watcher.SetVisible(View.IsVisible);

        View.PreviewKeyDown += OnPreviewKeyDown;
    }

    internal void ApplyTheme() => RenderDiffArea();

    private void BuildLayout()
    {
        // Top toolbar
        var topBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(8, 5, 8, 5)
        };
        topBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        topBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var topBar = new DockPanel();

        var rightControls = new StackPanel { Orientation = Orientation.Horizontal };
        rightControls.Children.Add(modeUnifiedBtn);
        rightControls.Children.Add(modeSplitBtn);
        rightControls.Children.Add(Ui.FlatButton("↑", () => JumpHunk(-1), "Previous hunk (Alt+Up)"));
        rightControls.Children.Add(Ui.FlatButton("↓", () => JumpHunk(1), "Next hunk (Alt+Down)"));
        rightControls.Children.Add(Ui.FlatButton("Copy Diff", CopyActiveDiff, "Copy visible diff to clipboard"));
        rightControls.Children.Add(Ui.FlatButton("🔍", ShowFindBar, "Find in diff (Ctrl+F)"));
        rightControls.Children.Add(Ui.Button("⟳", () => _ = RefreshAsync(), "Refresh (Ctrl+R)"));
        DockPanel.SetDock(rightControls, Dock.Right);
        topBar.Children.Add(rightControls);

        var leftControls = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };
        repoCombo.SelectionChanged += (_, _) =>
        {
            if (suppressRepoCombo || repoCombo.SelectedItem is not RepoItem item)
                return;
            session.GitDiff.RepositoryRoot = item.Info.Root;
            session.GitDiff.SelectedPath = null;
            queueSave();
            _ = RefreshAsync();
        };
        leftControls.Children.Add(repoCombo);
        leftControls.Children.Add(branchLabel);
        leftControls.Children.Add(aheadBehindBadge);
        leftControls.Children.Add(scopeAllBtn);
        leftControls.Children.Add(scopeUnstagedBtn);
        leftControls.Children.Add(scopeStagedBtn);
        leftControls.Children.Add(totalsAddText);
        leftControls.Children.Add(totalsDelText);
        topBar.Children.Add(leftControls);

        topBorder.Child = topBar;
        DockPanel.SetDock(topBorder, Dock.Top);
        View.Children.Add(topBorder);

        // Find bar
        findBarBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        findBarBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        var findRow = new DockPanel();
        var closeFindBtn = Ui.FlatButton("✕", HideFindBar, "Close search");
        DockPanel.SetDock(closeFindBtn, Dock.Right);
        findRow.Children.Add(closeFindBtn);
        var nextFindBtn = Ui.Button("Next", () => StepFind(1));
        DockPanel.SetDock(nextFindBtn, Dock.Right);
        findRow.Children.Add(nextFindBtn);
        var prevFindBtn = Ui.Button("Prev", () => StepFind(-1));
        DockPanel.SetDock(prevFindBtn, Dock.Right);
        findRow.Children.Add(prevFindBtn);
        DockPanel.SetDock(findCountLabel, Dock.Right);
        findRow.Children.Add(findCountLabel);
        findRow.Children.Add(findInput);
        findBarBorder.Child = findRow;

        findInput.TextChanged += (_, _) =>
        {
            currentFindIndex = -1;
            RenderDiffArea();
            if (findMatches.Count > 0)
                StepFind(1);
        };
        findInput.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                StepFind(Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) ? -1 : 1);
                e.Handled = true;
            }
            else if (e.Key == Key.Escape)
            {
                HideFindBar();
                e.Handled = true;
            }
        };

        DockPanel.SetDock(findBarBorder, Dock.Top);
        View.Children.Add(findBarBorder);

        DockPanel.SetDock(statusBanner, Dock.Bottom);
        View.Children.Add(statusBanner);

        // Main split: Left changed-files list + Right diff canvas
        var bodyGrid = new Grid();
        bodyGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(256), MinWidth = 150 });
        bodyGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(5) });
        bodyGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 220 });

        var leftBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 1, 0)
        };
        leftBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        leftBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var leftDock = new DockPanel();
        fileFilterBox.ToolTip = "Filter changed files";
        fileFilterBox.TextChanged += (_, _) => RenderFileList();
        var filterHeader = new StackPanel();
        var filterHint = Ui.Label("Changed Files", size: 11, muted: true, bold: true);
        filterHint.Margin = new Thickness(8, 6, 8, 0);
        filterHeader.Children.Add(filterHint);
        filterHeader.Children.Add(fileFilterBox);
        DockPanel.SetDock(filterHeader, Dock.Top);
        leftDock.Children.Add(filterHeader);
        leftDock.Children.Add(new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = fileListStack
        });
        leftBorder.Child = leftDock;

        var splitter = new GridSplitter
        {
            Width = 5,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            Background = Brushes.Transparent,
            ResizeBehavior = GridResizeBehavior.PreviousAndNext
        };

        Grid.SetColumn(leftBorder, 0);
        Grid.SetColumn(splitter, 1);
        Grid.SetColumn(diffHost, 2);
        bodyGrid.Children.Add(leftBorder);
        bodyGrid.Children.Add(splitter);
        bodyGrid.Children.Add(diffHost);

        View.Children.Add(bodyGrid);
        SyncButtonStates();
    }

    private void OnPreviewKeyDown(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (Keyboard.Modifiers == ModifierKeys.Control && key == Key.R)
        {
            _ = RefreshAsync();
            e.Handled = true;
        }
        else if (Keyboard.Modifiers == ModifierKeys.Control && key == Key.F)
        {
            ShowFindBar();
            e.Handled = true;
        }
        else if (Keyboard.Modifiers == ModifierKeys.Alt && key == Key.Up)
        {
            JumpHunk(-1);
            e.Handled = true;
        }
        else if (Keyboard.Modifiers == ModifierKeys.Alt && key == Key.Down)
        {
            JumpHunk(1);
            e.Handled = true;
        }
    }

    private void ShowFindBar()
    {
        findBarBorder.Visibility = Visibility.Visible;
        findInput.Focus();
        findInput.SelectAll();
    }

    private void HideFindBar()
    {
        findBarBorder.Visibility = Visibility.Collapsed;
        if (findInput.Text.Length > 0)
        {
            findInput.Text = "";
            RenderDiffArea();
        }
    }

    private void StepFind(int delta)
    {
        if (findMatches.Count == 0)
        {
            findCountLabel.Text = "0 / 0";
            return;
        }
        currentFindIndex = (currentFindIndex + delta + findMatches.Count) % findMatches.Count;
        findCountLabel.Text = $"{currentFindIndex + 1} / {findMatches.Count}";
        findMatches[currentFindIndex].BringIntoView();
    }

    private void JumpHunk(int delta)
    {
        if (hunkAnchors.Count == 0)
            return;
        if (currentHunkIndex < 0)
            currentHunkIndex = delta > 0 ? 0 : hunkAnchors.Count - 1;
        else
            currentHunkIndex = Math.Clamp(currentHunkIndex + delta, 0, hunkAnchors.Count - 1);
        hunkAnchors[currentHunkIndex].BringIntoView();
    }

    private GitDiffScope ActiveScope => GitDiffModelExtensions.ParseScope(session.GitDiff.Scope);
    private GitDiffViewMode ActiveViewMode => GitDiffModelExtensions.ParseViewMode(session.GitDiff.ViewMode);

    private void SetScope(GitDiffScope scope)
    {
        session.GitDiff.Scope = scope.ToWireValue();
        SyncButtonStates();
        queueSave();
        _ = RefreshAsync();
    }

    private void SetViewMode(GitDiffViewMode mode)
    {
        session.GitDiff.ViewMode = mode.ToWireValue();
        SyncButtonStates();
        queueSave();
        RenderDiffArea();
    }

    private void SyncButtonStates()
    {
        var scope = ActiveScope;
        var mode = ActiveViewMode;
        Ui.SetButtonSelected(scopeAllBtn, scope == GitDiffScope.All);
        Ui.SetButtonSelected(scopeUnstagedBtn, scope == GitDiffScope.Unstaged);
        Ui.SetButtonSelected(scopeStagedBtn, scope == GitDiffScope.Staged);
        Ui.SetButtonSelected(modeUnifiedBtn, mode == GitDiffViewMode.Unified);
        Ui.SetButtonSelected(modeSplitBtn, mode == GitDiffViewMode.Split);
    }

    internal async Task RefreshAsync()
    {
        if (disposed) return;
        var req = ++refreshVersion;
        try
        {
            var candidateDirs = session.Tabs
                .SelectMany(t => t.Root.Panes())
                .Select(p => p.Directory ?? session.Location.Directory)
                .Append(session.Location.Directory)
                .Where(static d => !string.IsNullOrWhiteSpace(d))
                .Distinct(StringComparer.Ordinal)
                .ToArray();

            var paneIds = session.Tabs.SelectMany(t => t.Root.Panes()).Select(p => p.Id).ToArray();
            var next = await service.GetSnapshotAsync(
                location: session.Location,
                connections: workspace.Connections,
                candidateDirectories: candidateDirs,
                sshPanes: paneIds,
                preferredRoot: session.GitDiff.RepositoryRoot,
                scope: ActiveScope);

            if (disposed || req != refreshVersion)
                return;

            snapshot = next;
            if (snapshot.IsRepo && snapshot.RepositoryRoot is not null)
            {
                session.GitDiff.RepositoryRoot = snapshot.RepositoryRoot;
                watcher.Watch(snapshot.RepositoryRoot, snapshot.ActiveGitDir, session.Location.Kind);
            }
            else
            {
                watcher.Stop();
            }

            if (session.GitDiff.SelectedPath is { } sel &&
                !snapshot.Files.Any(f => string.Equals(f.Path, sel, StringComparison.Ordinal)))
            {
                session.GitDiff.SelectedPath = null;
            }

            ReportError(null);
            UpdateTopBar();
            RenderFileList();
            RenderDiffArea();
        }
        catch (Exception ex)
        {
            if (req == refreshVersion && !disposed)
                ReportError(ex.GetBaseException().Message);
        }
    }

    private void UpdateTopBar()
    {
        var palette = Ui.Theme;
        totalsAddText.Foreground = Ui.Brush(palette.IsNight ? 0x4ADE80u : 0x15803Du);
        totalsDelText.Foreground = Ui.Brush(palette.IsNight ? 0xFF6B57u : 0xDC2626u);

        scopeAllBtn.Content = $"All ({snapshot.ScopeCounts.All})";
        scopeUnstagedBtn.Content = $"Unstaged ({snapshot.ScopeCounts.Unstaged})";
        scopeStagedBtn.Content = $"Staged ({snapshot.ScopeCounts.Staged})";

        totalsAddText.Text = $"+{snapshot.TotalAdditions}";
        totalsDelText.Text = $"-{snapshot.TotalDeletions}";

        if (!snapshot.IsRepo)
        {
            repoCombo.Visibility = Visibility.Collapsed;
            branchLabel.Text = "Not a Git repository";
            aheadBehindBadge.Visibility = Visibility.Collapsed;
            return;
        }

        suppressRepoCombo = true;
        repoCombo.Items.Clear();
        RepoItem? selectedRepo = null;
        foreach (var repo in snapshot.Repositories)
        {
            var item = new RepoItem(repo);
            repoCombo.Items.Add(item);
            if (string.Equals(repo.Root, snapshot.RepositoryRoot, StringComparison.Ordinal))
                selectedRepo = item;
        }
        repoCombo.SelectedItem = selectedRepo ?? (repoCombo.Items.Count > 0 ? repoCombo.Items[0] : null);
        repoCombo.Visibility = snapshot.Repositories.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        suppressRepoCombo = false;

        branchLabel.Text = $"⎇ {snapshot.Branch ?? "HEAD"}";
        if (snapshot.Ahead > 0 || snapshot.Behind > 0)
        {
            var parts = new List<string>(2);
            if (snapshot.Ahead > 0) parts.Add($"↑{snapshot.Ahead}");
            if (snapshot.Behind > 0) parts.Add($"↓{snapshot.Behind}");
            aheadBehindText.Text = string.Join(' ', parts);
            aheadBehindBadge.Visibility = Visibility.Visible;
        }
        else
        {
            aheadBehindBadge.Visibility = Visibility.Collapsed;
        }
    }

    private void RenderFileList()
    {
        fileListStack.Children.Clear();
        if (!snapshot.IsRepo)
            return;

        var filter = fileFilterBox.Text.Trim();
        var visibleFiles = string.IsNullOrEmpty(filter)
            ? snapshot.Files
            : snapshot.Files.Where(f => f.DisplayPath.Contains(filter, StringComparison.OrdinalIgnoreCase)).ToArray();

        // "All Changes (N)" row
        var allSelected = session.GitDiff.SelectedPath is null;
        var allBtn = Ui.FlatButton($"All Changes ({snapshot.Files.Count})", () =>
        {
            session.GitDiff.SelectedPath = null;
            queueSave();
            RenderFileList();
            RenderDiffArea();
        });
        allBtn.HorizontalContentAlignment = HorizontalAlignment.Left;
        Ui.SetButtonSelected(allBtn, allSelected);
        fileListStack.Children.Add(allBtn);

        foreach (var file in visibleFiles)
        {
            var isSelected = string.Equals(session.GitDiff.SelectedPath, file.Path, StringComparison.Ordinal);
            var row = BuildFileRow(file, isSelected);
            fileListStack.Children.Add(row);
        }
    }

    private FrameworkElement BuildFileRow(GitChangedFile file, bool isSelected)
    {
        var palette = Ui.Theme;
        var border = new Border
        {
            CornerRadius = new CornerRadius(5),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(7, 5, 7, 5),
            Margin = new Thickness(2, 1, 2, 1),
            Cursor = Cursors.Hand
        };
        border.SetResourceReference(Border.BackgroundProperty, isSelected ? Ui.KeySelected : Ui.KeySidebar);
        border.SetResourceReference(Border.BorderBrushProperty, isSelected ? Ui.KeyAccent : Ui.KeySidebar);

        var dock = new DockPanel();

        var badgeColor = StatusColor(file.Status, palette.IsNight);
        var badge = new Border
        {
            Width = 18,
            Height = 18,
            CornerRadius = new CornerRadius(4),
            Background = Ui.Brush(badgeColor, 0.18),
            Margin = new Thickness(0, 0, 7, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = file.Status.BadgeText(),
                FontFamily = Ui.MonoFont,
                FontSize = 11,
                FontWeight = FontWeights.Bold,
                Foreground = Ui.Brush(badgeColor),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        DockPanel.SetDock(badge, Dock.Left);
        dock.Children.Add(badge);

        var counts = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
        if (file.Additions > 0)
        {
            counts.Children.Add(new TextBlock
            {
                Text = $"+{file.Additions}",
                FontFamily = Ui.MonoFont,
                FontSize = 11,
                Foreground = Ui.Brush(palette.IsNight ? 0x4ADE80u : 0x15803Du),
                Margin = new Thickness(0, 0, 3, 0)
            });
        }
        if (file.Deletions > 0)
        {
            counts.Children.Add(new TextBlock
            {
                Text = $"-{file.Deletions}",
                FontFamily = Ui.MonoFont,
                FontSize = 11,
                Foreground = Ui.Brush(palette.IsNight ? 0xFF6B57u : 0xDC2626u)
            });
        }
        DockPanel.SetDock(counts, Dock.Right);
        dock.Children.Add(counts);

        var names = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var fileName = Ui.Label(file.FileName, size: 12.5, bold: isSelected);
        fileName.TextTrimming = TextTrimming.CharacterEllipsis;
        names.Children.Add(fileName);
        if (!string.IsNullOrEmpty(file.ParentDirectory))
        {
            var dirLabel = Ui.Label(file.ParentDirectory, size: 10.5, muted: true);
            dirLabel.TextTrimming = TextTrimming.CharacterEllipsis;
            names.Children.Add(dirLabel);
        }
        dock.Children.Add(names);

        border.Child = dock;
        border.ToolTip = $"{file.Status.Label()} · {file.DisplayPath}";
        border.MouseLeftButtonUp += (_, _) =>
        {
            session.GitDiff.SelectedPath = file.Path;
            queueSave();
            RenderFileList();
            RenderDiffArea();
        };
        border.ContextMenu = BuildFileContextMenu(file);
        return border;
    }

    private ContextMenu BuildFileContextMenu(GitChangedFile file)
    {
        var menu = new ContextMenu();
        if (file.IsUnstaged || file.IsUntracked)
            menu.Items.Add(Ui.Item("Stage", () => _ = StageFileAsync(file)));
        if (file.IsStaged)
            menu.Items.Add(Ui.Item("Unstage", () => _ = UnstageFileAsync(file)));

        var discardLabel = file.IsUntracked || file.Status == GitFileChangeStatus.Untracked
            ? (session.Location.UsesWindowsPaths ? "Move to Recycle Bin…" : "Move to Trash…")
            : "Discard Changes…";
        menu.Items.Add(Ui.Item(discardLabel, () => _ = DiscardFileAsync(file)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Open in File Explorer", () => OpenChangedFileInExplorer(file.Path)));
        menu.Items.Add(Ui.Item("Copy Path", () =>
        {
            try { Clipboard.SetText(file.Path); } catch { }
        }));
        menu.Items.Add(Ui.Item("Copy File Diff", () =>
        {
            var diff = snapshot.Diffs.FirstOrDefault(d => string.Equals(d.Path, file.Path, StringComparison.Ordinal));
            if (diff is not null && !string.IsNullOrEmpty(diff.RawDiff))
            {
                try { Clipboard.SetText(diff.RawDiff); } catch { }
            }
        }));
        return menu;
    }

    private ExecutionLocation? RepoLocation =>
        snapshot.RepositoryRoot is { } root ? session.Location with { Directory = root } : null;

    private async Task StageFileAsync(GitChangedFile file)
    {
        if (RepoLocation is not { } repo) return;
        try
        {
            await service.StageAsync(repo, workspace.Connections, file);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task UnstageFileAsync(GitChangedFile file)
    {
        if (RepoLocation is not { } repo) return;
        try
        {
            await service.UnstageAsync(repo, workspace.Connections, file, snapshot.HasHead);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private async Task DiscardFileAsync(GitChangedFile file)
    {
        if (RepoLocation is not { } repo) return;
        var isUntracked = file.IsUntracked || file.Status == GitFileChangeStatus.Untracked;
        var prompt = isUntracked
            ? $"Move untracked file '{file.Path}' to {(session.Location.UsesWindowsPaths ? "the Recycle Bin" : "Trash")}?"
            : $"Discard {(ActiveScope == GitDiffScope.All ? "all" : ActiveScope.ToWireValue())} changes in '{file.DisplayPath}'?";

        if (!Ui.Confirm(owner, "Git Diff", prompt, isUntracked ? "Move" : "Discard", destructive: true))
            return;

        try
        {
            await service.DiscardAsync(repo, workspace.Connections, file, ActiveScope, snapshot.HasHead);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            ReportError(ex.GetBaseException().Message);
        }
    }

    private void OpenChangedFileInExplorer(string relativePath)
    {
        if (RepoLocation is not { } repo) return;
        var full = repo with { Directory = repo.Combine(relativePath) };
        openInFileExplorer(full);
    }

    private void CopyActiveDiff()
    {
        var diffs = VisibleDiffs();
        if (diffs.Count == 0) return;
        var combined = string.Join("\n", diffs.Select(static d => d.RawDiff).Where(static r => !string.IsNullOrEmpty(r)));
        if (combined.Length > 0)
        {
            try { Clipboard.SetText(combined); } catch { }
        }
    }

    private IReadOnlyList<GitFileDiff> VisibleDiffs()
    {
        if (!snapshot.IsRepo) return [];
        if (session.GitDiff.SelectedPath is { } selected)
            return snapshot.Diffs.Where(d => string.Equals(d.Path, selected, StringComparison.Ordinal)).ToArray();
        return snapshot.Diffs;
    }

    private void RenderDiffArea()
    {
        hunkAnchors.Clear();
        findMatches.Clear();
        currentHunkIndex = -1;
        activePrimaryScroll = null;
        activeSecondaryScroll = null;

        if (!snapshot.IsRepo)
        {
            diffHost.Content = BuildEmptyState("No Git repository detected in this session.");
            return;
        }

        var diffs = VisibleDiffs();
        if (diffs.Count == 0)
        {
            diffHost.Content = BuildEmptyState($"Working tree clean ({ActiveScope.Title()}).");
            return;
        }

        var query = findBarBorder.Visibility == Visibility.Visible ? findInput.Text.Trim() : "";

        if (ActiveViewMode == GitDiffViewMode.Split)
            diffHost.Content = BuildSplitDiffView(diffs, query);
        else
            diffHost.Content = BuildUnifiedDiffView(diffs, query);

        if (query.Length > 0)
            findCountLabel.Text = findMatches.Count == 0 ? "0 / 0" : $"{Math.Max(1, currentFindIndex + 1)} / {findMatches.Count}";
        else
            findCountLabel.Text = "";
    }

    private FrameworkElement BuildUnifiedDiffView(IReadOnlyList<GitFileDiff> diffs, string query)
    {
        var stack = new StackPanel { Margin = new Thickness(10, 8, 10, 14) };
        foreach (var diff in diffs)
        {
            var fileMeta = snapshot.Files.FirstOrDefault(f => string.Equals(f.Path, diff.Path, StringComparison.Ordinal));
            var card = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Margin = new Thickness(0, 0, 0, 12),
                ClipToBounds = true
            };
            card.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
            card.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

            var cardBody = new StackPanel();
            cardBody.Children.Add(BuildDiffFileHeader(diff, fileMeta));

            if (!string.IsNullOrEmpty(diff.Notice) && diff.Hunks.Count == 0)
            {
                var notice = Ui.Label(diff.Notice, size: 12.5, muted: true);
                notice.Margin = new Thickness(12, 10, 12, 10);
                cardBody.Children.Add(notice);
            }

            foreach (var line in diff.UnifiedLines)
            {
                if (line.Kind == GitDiffLineKind.Header)
                    continue;
                var lineEl = RenderUnifiedLine(line, query);
                if (line.Kind == GitDiffLineKind.HunkHeader)
                    hunkAnchors.Add(lineEl);
                cardBody.Children.Add(lineEl);
            }

            card.Child = cardBody;
            stack.Children.Add(card);
        }

        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = stack
        };
        activePrimaryScroll = scroll;
        return scroll;
    }

    /// <summary>
    /// Side-by-side Split Diff view with two synchronized vertical scrollbars and independent horizontal scrolling.
    /// </summary>
    private FrameworkElement BuildSplitDiffView(IReadOnlyList<GitFileDiff> diffs, string query)
    {
        var leftStack = new StackPanel { Margin = new Thickness(8, 8, 4, 14) };
        var rightStack = new StackPanel { Margin = new Thickness(4, 8, 8, 14) };

        foreach (var diff in diffs)
        {
            var fileMeta = snapshot.Files.FirstOrDefault(f => string.Equals(f.Path, diff.Path, StringComparison.Ordinal));
            leftStack.Children.Add(BuildDiffFileHeader(diff, fileMeta, compactRightActions: true));
            rightStack.Children.Add(BuildDiffFileHeader(diff, fileMeta, compactLeftTitle: true));

            if (!string.IsNullOrEmpty(diff.Notice) && diff.SplitRows.Count == 0)
            {
                var lNotice = Ui.Label(diff.Notice, size: 12, muted: true);
                lNotice.Margin = new Thickness(10, 8, 10, 8);
                var rNotice = Ui.Label(" ", size: 12, muted: true);
                rNotice.Margin = new Thickness(10, 8, 10, 8);
                leftStack.Children.Add(lNotice);
                rightStack.Children.Add(rNotice);
            }

            foreach (var splitRow in diff.SplitRows)
            {
                if (splitRow.IsHunkHeader)
                {
                    var hunkLine = new GitUnifiedLine(GitDiffLineKind.HunkHeader, null, null, splitRow.HunkHeaderText ?? "@@", []);
                    var leftHunk = RenderSplitSideLine(hunkLine, isRight: false, query);
                    var rightHunk = RenderSplitSideLine(hunkLine, isRight: true, query: "");
                    hunkAnchors.Add(leftHunk);
                    leftStack.Children.Add(leftHunk);
                    rightStack.Children.Add(rightHunk);
                    continue;
                }

                leftStack.Children.Add(RenderSplitSideLine(splitRow.Left, isRight: false, query));
                rightStack.Children.Add(RenderSplitSideLine(splitRow.Right, isRight: true, query));
            }
        }

        var leftScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = leftStack
        };
        var rightScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = rightStack
        };

        leftScroll.ScrollChanged += (_, e) =>
        {
            if (syncingSplitScroll || Math.Abs(e.VerticalChange) < 0.01) return;
            syncingSplitScroll = true;
            rightScroll.ScrollToVerticalOffset(e.VerticalOffset);
            syncingSplitScroll = false;
        };
        rightScroll.ScrollChanged += (_, e) =>
        {
            if (syncingSplitScroll || Math.Abs(e.VerticalChange) < 0.01) return;
            syncingSplitScroll = true;
            leftScroll.ScrollToVerticalOffset(e.VerticalOffset);
            syncingSplitScroll = false;
        };

        activePrimaryScroll = leftScroll;
        activeSecondaryScroll = rightScroll;

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var divider = new Border();
        divider.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);

        Grid.SetColumn(leftScroll, 0);
        Grid.SetColumn(divider, 1);
        Grid.SetColumn(rightScroll, 2);
        grid.Children.Add(leftScroll);
        grid.Children.Add(divider);
        grid.Children.Add(rightScroll);
        return grid;
    }

    private FrameworkElement BuildDiffFileHeader(
        GitFileDiff diff,
        GitChangedFile? fileMeta,
        bool compactRightActions = false,
        bool compactLeftTitle = false)
    {
        var palette = Ui.Theme;
        var header = new Border
        {
            Height = 36,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(10, 4, 8, 4)
        };
        header.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        header.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var row = new DockPanel();
        if (!compactRightActions && fileMeta is not null)
        {
            var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            if (fileMeta.IsUnstaged || fileMeta.IsUntracked)
            {
                var stageBtn = Ui.FlatButton("Stage", () => _ = StageFileAsync(fileMeta));
                stageBtn.MinHeight = 24;
                stageBtn.Padding = new Thickness(7, 2, 7, 2);
                actions.Children.Add(stageBtn);
            }
            if (fileMeta.IsStaged)
            {
                var unstageBtn = Ui.FlatButton("Unstage", () => _ = UnstageFileAsync(fileMeta));
                unstageBtn.MinHeight = 24;
                unstageBtn.Padding = new Thickness(7, 2, 7, 2);
                actions.Children.Add(unstageBtn);
            }
            var discardBtn = Ui.FlatButton(
                fileMeta.IsUntracked ? (session.Location.UsesWindowsPaths ? "Recycle" : "Trash") : "Discard",
                () => _ = DiscardFileAsync(fileMeta));
            discardBtn.MinHeight = 24;
            discardBtn.Padding = new Thickness(7, 2, 7, 2);
            actions.Children.Add(discardBtn);

            var openBtn = Ui.FlatButton("Open", () => OpenChangedFileInExplorer(diff.Path), "Open in File Explorer");
            openBtn.MinHeight = 24;
            openBtn.Padding = new Thickness(7, 2, 7, 2);
            actions.Children.Add(openBtn);

            DockPanel.SetDock(actions, Dock.Right);
            row.Children.Add(actions);
        }

        var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        if (!compactLeftTitle)
        {
            var color = StatusColor(diff.Status, palette.IsNight);
            left.Children.Add(new TextBlock
            {
                Text = diff.Status.BadgeText(),
                FontFamily = Ui.MonoFont,
                FontWeight = FontWeights.Bold,
                Foreground = Ui.Brush(color),
                Margin = new Thickness(0, 0, 8, 0),
                VerticalAlignment = VerticalAlignment.Center
            });
            left.Children.Add(Ui.Label(diff.DisplayPath, size: 12.5, bold: true, mono: true));
        }
        else
        {
            left.Children.Add(Ui.Label($"+{diff.Additions} / -{diff.Deletions}", size: 11.5, muted: true, mono: true));
        }
        row.Children.Add(left);
        header.Child = row;
        return header;
    }

    private FrameworkElement RenderUnifiedLine(GitUnifiedLine line, string query)
    {
        var palette = Ui.Theme;
        var rowBg = LineBackground(line.Kind, palette.IsNight, queryMatch: MatchesQuery(line.Text, query));
        var grid = new Grid { Background = rowBg, MinHeight = 19 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(46) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(46) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        if (line.Kind == GitDiffLineKind.HunkHeader)
        {
            var hunkText = new TextBlock
            {
                Text = line.Text,
                FontFamily = Ui.MonoFont,
                FontSize = 12,
                Foreground = Ui.Brush(palette.IsNight ? 0x93C5FDu : 0x1D4ED8u),
                Padding = new Thickness(10, 2, 10, 2)
            };
            Grid.SetColumnSpan(hunkText, 4);
            grid.Children.Add(hunkText);
            RegisterFindMatchIfAny(grid, line.Text, query);
            return grid;
        }

        var oldNum = BuildLineNumberText(line.OldLineNumber);
        var newNum = BuildLineNumberText(line.NewLineNumber);
        Grid.SetColumn(oldNum, 0);
        Grid.SetColumn(newNum, 1);
        grid.Children.Add(oldNum);
        grid.Children.Add(newNum);

        var markerChar = line.Kind switch
        {
            GitDiffLineKind.Addition => "+",
            GitDiffLineKind.Deletion => "-",
            _ => " "
        };
        var marker = new TextBlock
        {
            Text = markerChar,
            FontFamily = Ui.MonoFont,
            FontSize = 12.5,
            Foreground = Ui.Brush(LineForeground(line.Kind, palette.IsNight)),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        Grid.SetColumn(marker, 2);
        grid.Children.Add(marker);

        var body = BuildHighlightedDiffText(line, palette.IsNight, query);
        Grid.SetColumn(body, 3);
        grid.Children.Add(body);

        RegisterFindMatchIfAny(grid, line.Text, query);
        return grid;
    }

    private FrameworkElement RenderSplitSideLine(GitUnifiedLine? line, bool isRight, string query)
    {
        var palette = Ui.Theme;
        if (line is null)
        {
            return new Border
            {
                Height = 19,
                Background = Ui.Brush(palette.Sidebar, 0.55)
            };
        }

        var rowBg = LineBackground(line.Kind, palette.IsNight, queryMatch: MatchesQuery(line.Text, query));
        var grid = new Grid { Background = rowBg, Height = 19 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(46) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(16) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        if (line.Kind == GitDiffLineKind.HunkHeader)
        {
            var hunkText = new TextBlock
            {
                Text = line.Text,
                FontFamily = Ui.MonoFont,
                FontSize = 12,
                Foreground = Ui.Brush(palette.IsNight ? 0x93C5FDu : 0x1D4ED8u),
                Padding = new Thickness(8, 1, 8, 1),
                VerticalAlignment = VerticalAlignment.Center
            };
            Grid.SetColumnSpan(hunkText, 3);
            grid.Children.Add(hunkText);
            return grid;
        }

        var num = BuildLineNumberText(isRight ? line.NewLineNumber : line.OldLineNumber);
        Grid.SetColumn(num, 0);
        grid.Children.Add(num);

        var markerChar = line.Kind switch
        {
            GitDiffLineKind.Addition => "+",
            GitDiffLineKind.Deletion => "-",
            _ => " "
        };
        var marker = new TextBlock
        {
            Text = markerChar,
            FontFamily = Ui.MonoFont,
            FontSize = 12.5,
            Foreground = Ui.Brush(LineForeground(line.Kind, palette.IsNight)),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        Grid.SetColumn(marker, 1);
        grid.Children.Add(marker);

        var body = BuildHighlightedDiffText(line, palette.IsNight, query);
        Grid.SetColumn(body, 2);
        grid.Children.Add(body);

        RegisterFindMatchIfAny(grid, line.Text, query);
        return grid;
    }

    private static TextBlock BuildLineNumberText(int? number) => new()
    {
        Text = number.HasValue ? number.Value.ToString(CultureInfo.InvariantCulture) : "",
        FontFamily = Ui.MonoFont,
        FontSize = 11.5,
        Foreground = Ui.Brush(Ui.Theme.Muted),
        TextAlignment = TextAlignment.Right,
        Padding = new Thickness(4, 1, 6, 1),
        VerticalAlignment = VerticalAlignment.Center
    };

    private static TextBlock BuildHighlightedDiffText(GitUnifiedLine line, bool isNight, string query)
    {
        var text = (line.Text ?? "").Replace("\t", "    ", StringComparison.Ordinal);
        var tb = new TextBlock
        {
            FontFamily = Ui.MonoFont,
            FontSize = 12.5,
            Foreground = Ui.Brush(LineForeground(line.Kind, isNight)),
            Padding = new Thickness(4, 1, 10, 1),
            VerticalAlignment = VerticalAlignment.Center,
            TextWrapping = TextWrapping.NoWrap
        };

        if (string.IsNullOrEmpty(text))
            return tb;

        // If find query matches this line, highlight query match; otherwise apply intraline GitDiffSpan highlights.
        if (!string.IsNullOrEmpty(query))
        {
            var idx = text.IndexOf(query, StringComparison.OrdinalIgnoreCase);
            if (idx >= 0)
            {
                if (idx > 0)
                    tb.Inlines.Add(new Run(text[..idx]));
                tb.Inlines.Add(new Run(text.Substring(idx, query.Length))
                {
                    Background = Ui.Brush(isNight ? 0xFF8204u : 0xFA500Fu, 0.45),
                    FontWeight = FontWeights.SemiBold
                });
                if (idx + query.Length < text.Length)
                    tb.Inlines.Add(new Run(text[(idx + query.Length)..]));
                return tb;
            }
        }

        if (line.Highlights.Count == 0 || (line.Text?.Contains('\t') == true))
        {
            tb.Text = text;
            return tb;
        }

        var highlightBg = line.Kind == GitDiffLineKind.Addition
            ? Ui.Brush(isNight ? 0x22C55Eu : 0x16A34Au, isNight ? 0.35 : 0.28)
            : Ui.Brush(isNight ? 0xEF4444u : 0xDC2626u, isNight ? 0.38 : 0.26);

        var raw = line.Text ?? "";
        var cursor = 0;
        foreach (var span in line.Highlights)
        {
            var start = Math.Clamp(span.Start, cursor, raw.Length);
            var end = Math.Clamp(span.End, start, raw.Length);
            if (start > cursor)
                tb.Inlines.Add(new Run(raw[cursor..start]));
            if (end > start)
                tb.Inlines.Add(new Run(raw[start..end]) { Background = highlightBg });
            cursor = end;
        }
        if (cursor < raw.Length)
            tb.Inlines.Add(new Run(raw[cursor..]));

        return tb;
    }

    private void RegisterFindMatchIfAny(FrameworkElement row, string? text, string query)
    {
        if (MatchesQuery(text, query))
            findMatches.Add(row);
    }

    private static bool MatchesQuery(string? text, string query) =>
        !string.IsNullOrEmpty(query) &&
        !string.IsNullOrEmpty(text) &&
        text.Contains(query, StringComparison.OrdinalIgnoreCase);

    private static Brush LineBackground(GitDiffLineKind kind, bool isNight, bool queryMatch)
    {
        if (queryMatch)
            return Ui.Brush(isNight ? 0xFF8204u : 0xFA500Fu, 0.16);
        return kind switch
        {
            GitDiffLineKind.Addition => Ui.Brush(isNight ? 0x16A34Au : 0x22C55Eu, isNight ? 0.18 : 0.14),
            GitDiffLineKind.Deletion => Ui.Brush(isNight ? 0xDC2626u : 0xEF4444u, isNight ? 0.18 : 0.13),
            GitDiffLineKind.HunkHeader => Ui.Brush(isNight ? 0x2563EBu : 0x3B82F6u, isNight ? 0.16 : 0.11),
            GitDiffLineKind.Notice => Ui.Brush(Ui.Theme.Sidebar),
            _ => Brushes.Transparent
        };
    }

    private static uint LineForeground(GitDiffLineKind kind, bool isNight) => kind switch
    {
        GitDiffLineKind.Addition => isNight ? 0xBBF7D0u : 0x14532Du,
        GitDiffLineKind.Deletion => isNight ? 0xFECACAu : 0x7F1D1Du,
        GitDiffLineKind.Notice => Ui.Theme.Muted,
        _ => Ui.Theme.Text
    };

    private static uint StatusColor(GitFileChangeStatus status, bool isNight) => status switch
    {
        GitFileChangeStatus.Added => isNight ? 0x4ADE80u : 0x16A34Au,
        GitFileChangeStatus.Deleted => isNight ? 0xFF6B57u : 0xDC2626u,
        GitFileChangeStatus.Renamed or GitFileChangeStatus.Copied => isNight ? 0x60A5FAu : 0x2563EBu,
        GitFileChangeStatus.Untracked => isNight ? 0x2DD4BFu : 0x0D9488u,
        GitFileChangeStatus.Unmerged => isNight ? 0xFF5229u : 0xE10500u,
        _ => isNight ? 0xFBBF24u : 0xD97706u
    };

    private static FrameworkElement BuildEmptyState(string message)
    {
        var label = Ui.Label(message, size: 13.5, muted: true);
        label.HorizontalAlignment = HorizontalAlignment.Center;
        label.VerticalAlignment = VerticalAlignment.Center;
        return new Grid { Children = { label } };
    }

    private void ReportError(string? message)
    {
        statusBanner.Text = message ?? "";
        statusBanner.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    private sealed record RepoItem(GitRepositoryInfo Info)
    {
        public override string ToString() => Info.Name;
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        watcher.Dispose();
    }
}
