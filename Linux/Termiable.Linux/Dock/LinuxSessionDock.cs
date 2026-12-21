using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Browser;
using Termiable.Linux.Chatable;
using Termiable.Linux.Explorer;
using Termiable.Linux.GitDiff;
using Termiable.Linux.Native;
using Termiable.Linux.Terminal;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Dock;

internal sealed class LinuxSessionDock : IDisposable
{
    private readonly SessionState session;
    private readonly LinuxTerminalHostContext terminalHost;
    private readonly LinuxBrowserProfile browserProfile;
    private readonly ChatableStore chatableStore;
    private readonly nint parentWindow;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Action onChanged;
    private readonly Action onRemoteLayoutPublished;

    private readonly nint dockContentHost;
    private readonly nint offscreenKeeperBox;
    private readonly nint browserKeeperBox;

    private readonly Dictionary<Guid, LinuxTerminalPane> terminalPanes = [];
    private readonly Dictionary<Guid, LinuxBrowserPane> browserPanes = [];
    private readonly Dictionary<Guid, LinuxChatableView> chatableViews = [];
    private LinuxFileExplorerView? explorerView;
    private LinuxGitDiffView? gitDiffView;

    // Strong native GObject references for reusable dock views so GTK4 reparenting never drops ref_count to 0
    private readonly HashSet<nint> retainedWidgets = [];
    private bool isVisibleInWindow;
    private bool disposed;

    public SessionState Session => session;
    public nint RootWidget { get; }

    public IReadOnlyDictionary<Guid, LinuxTerminalPane> TerminalPanes => terminalPanes;
    public IReadOnlyDictionary<Guid, LinuxBrowserPane> BrowserPanes => browserPanes;
    public IReadOnlyDictionary<Guid, LinuxChatableView> ChatableViews => chatableViews;

    public LinuxSessionDock(
        SessionState session,
        LinuxTerminalHostContext terminalHost,
        LinuxBrowserProfile browserProfile,
        ChatableStore chatableStore,
        nint parentWindow,
        Func<ThemePalette> paletteProvider,
        Action onChanged,
        Action onRemoteLayoutPublished)
    {
        this.session = session;
        this.terminalHost = terminalHost;
        this.browserProfile = browserProfile;
        this.chatableStore = chatableStore;
        this.parentWindow = parentWindow;
        this.paletteProvider = paletteProvider;
        this.onChanged = onChanged;
        this.onRemoteLayoutPublished = onRemoteLayoutPublished;

        RootWidget = LinuxNative.tl_gtk_overlay_new();
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        var mainLayer = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(mainLayer, 1, 1);

        // Hidden offscreen container keeping non-browser views alive across tab/session switches
        offscreenKeeperBox = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_visible(offscreenKeeperBox, 0);
        LinuxNative.tl_gtk_box_append(mainLayer, offscreenKeeperBox);

        dockContentHost = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(dockContentHost, 1, 1);
        LinuxNative.tl_gtk_box_append(mainLayer, dockContentHost);
        LinuxNative.tl_gtk_overlay_set_child(RootWidget, mainLayer);

        // Mapped zero-opacity click-through overlay keeping background WebKitWebView tabs allocated
        // with real viewport geometry for agent browser_read / browser_click / browser_screenshot!
        browserKeeperBox = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(browserKeeperBox, 1, 1);
        LinuxNative.tl_gtk_widget_set_passive(browserKeeperBox, 1);
        LinuxNative.tl_gtk_overlay_add_overlay(RootWidget, browserKeeperBox);

        EnsureViewsMaterialized();
        RebuildDockLayout();
    }

    public void SetVisibleInWindow(bool visible, bool focusActive = false)
    {
        isVisibleInWindow = visible;
        gitDiffView?.SetVisible(visible && IsDockTabCurrentlyVisible(session.GitDiff.Id));
        if (visible)
        {
            ActivateVisibleTerminalPanes(focusActive);
        }
    }

    public void SyncTheme()
    {
        foreach (var tp in terminalPanes.Values) tp.SyncTheme();
        foreach (var cv in chatableViews.Values) cv.RefreshTheme();
        explorerView?.RefreshTheme();
        gitDiffView?.RefreshTheme();
    }

    public bool HandleFocusedViewShortcut(uint keyval, bool ctrl, bool shift, bool alt)
    {
        if (session.FocusedDockTab == session.Explorer.Id && session.Explorer.Open && explorerView is not null)
            return explorerView.HandleShortcut(keyval, ctrl, shift, alt);
        if (session.FocusedDockTab == session.GitDiff.Id && session.GitDiff.Open && gitDiffView is not null)
            return gitDiffView.HandleShortcut(keyval, ctrl, shift, alt);

        if (ctrl && shift && !alt && keyval is 'D' or 'd')
        {
            if (FocusedTerminalPane() is { } p) _ = SplitTerminalPaneInteractiveAsync(p, vertical: false);
            return true;
        }
        if (ctrl && shift && !alt && keyval is 'E' or 'e')
        {
            if (FocusedTerminalPane() is { } p) _ = SplitTerminalPaneInteractiveAsync(p, vertical: true);
            return true;
        }
        return false;
    }

    public LinuxTerminalPane? FocusedTerminalPane()
    {
        var tab = session.Tabs.FirstOrDefault(t => t.Id == session.FocusedDockTab) ?? session.ActiveTab;
        var paneId = tab.SelectedPane ?? tab.ActivePane.Id;
        return terminalPanes.GetValueOrDefault(paneId);
    }

    public string FocusedWorkingDirectory()
    {
        if (session.FocusedDockTab is { } focusedId)
        {
            if (chatableViews.TryGetValue(focusedId, out var cv) && !string.IsNullOrWhiteSpace(cv.Model.Directory))
                return cv.Model.Directory;
            if (session.Tabs.FirstOrDefault(t => t.Id == focusedId) is { } termTab)
            {
                var pId = termTab.SelectedPane ?? termTab.ActivePane.Id;
                if (terminalPanes.TryGetValue(pId, out var tp))
                    return tp.CurrentDirectory;
            }
        }
        return FocusedTerminalPane()?.CurrentDirectory ?? session.Location.Directory;
    }

    public IReadOnlyList<string> CandidateWorkingDirectories()
    {
        var dirs = new List<string>();
        foreach (var tp in terminalPanes.Values)
        {
            if (!string.IsNullOrWhiteSpace(tp.CurrentDirectory))
                dirs.Add(tp.CurrentDirectory);
        }
        if (!string.IsNullOrWhiteSpace(session.Location.Directory))
            dirs.Add(session.Location.Directory);
        return dirs.Distinct(StringComparer.Ordinal).ToArray();
    }

    public void CollectLiveAgents(
        Dictionary<Guid, LivePaneAgentInfo> paneMap,
        Dictionary<Guid, LiveChatableAgentInfo> chatMap)
    {
        foreach (var (id, pane) in terminalPanes)
        {
            if (pane.LiveAgentInfo is { } info)
                paneMap[id] = info;
        }
        foreach (var (id, chat) in chatableViews)
            chatMap[id] = chat.LiveAgentInfo;
    }

    // -------------------------------------------------------------------------
    // View Materialization & Safe GTK4 Offscreen Reparenting
    // -------------------------------------------------------------------------

    private void ParkWidgetOffscreen(nint widget, bool keepMappedForWebKit = false)
    {
        if (widget == 0) return;
        if (retainedWidgets.Add(widget))
            LinuxNative.tl_gtk_widget_retain(widget);
        LinuxNative.tl_gtk_widget_detach(widget);
        LinuxNative.tl_gtk_box_append(keepMappedForWebKit ? browserKeeperBox : offscreenKeeperBox, widget);
    }

    private void AttachWidgetToSlot(nint slotBox, nint widget)
    {
        if (widget == 0 || slotBox == 0) return;
        if (retainedWidgets.Add(widget))
            LinuxNative.tl_gtk_widget_retain(widget);
        LinuxNative.tl_gtk_widget_detach(widget);
        LinuxNative.tl_gtk_box_append(slotBox, widget);
    }

    private void UnregisterWidget(nint widget)
    {
        if (widget == 0) return;
        LinuxNative.tl_gtk_widget_detach(widget);
        if (retainedWidgets.Remove(widget))
            LinuxNative.tl_gtk_widget_release(widget);
    }

    private void EnsureViewsMaterialized()
    {
        if (session.Tabs.Count == 0)
            session.Tabs.Add(new TerminalTabState());

        // 1. Terminal panes
        var activePaneIds = new HashSet<Guid>();
        foreach (var tab in session.Tabs)
        {
            var tabPanes = tab.Root.Panes().ToArray();
            var canCloseInTab = session.Tabs.Count > 1 || tabPanes.Length > 1;
            foreach (var paneState in tabPanes)
            {
                activePaneIds.Add(paneState.Id);
                if (!terminalPanes.ContainsKey(paneState.Id))
                {
                    var capturedTab = tab;
                    var tp = new LinuxTerminalPane(
                        paneState,
                        session.Location,
                        terminalHost,
                        onSplitRequested: (src, vert) => _ = SplitTerminalPaneInteractiveAsync(src, vert),
                        onCloseRequested: CloseTerminalPaneInteractive,
                        onFocused: p =>
                        {
                            capturedTab.SelectedPane = p.Id;
                            session.SelectedTab = capturedTab.Id;
                            session.FocusedDockTab = capturedTab.Id;
                            onChanged();
                        },
                        onMetadataChanged: _ => SyncSessionAgentSummary(),
                        onOpenChatable: (srcPane, payload) =>
                        {
                            OpenChatableTab(
                                directory: payload.ResolvedDirectory ?? srcPane.CurrentDirectory,
                                agent: payload.ResolvedAgent,
                                initialPrompt: payload.ResolvedPrompt,
                                sourcePaneId: srcPane.Id,
                                splitBeside: payload.Split == true);
                        },
                        canClosePane: canCloseInTab || session.Tabs.SelectMany(t => t.Root.Panes()).Count() > 1);
                    terminalPanes[paneState.Id] = tp;
                    ParkWidgetOffscreen(tp.RootWidget);
                }
            }
        }

        // Clean up any removed terminal panes
        foreach (var staleId in terminalPanes.Keys.Where(id => !activePaneIds.Contains(id)).ToArray())
        {
            if (terminalPanes.Remove(staleId, out var removedPane))
            {
                UnregisterWidget(removedPane.RootWidget);
                removedPane.Dispose();
            }
        }

        // 2. Chatable tabs
        var activeChatIds = session.ChatableTabs.Select(c => c.Id).ToHashSet();
        foreach (var chatState in session.ChatableTabs)
        {
            if (!chatableViews.ContainsKey(chatState.Id))
            {
                var cv = new LinuxChatableView(
                    chatState,
                    session,
                    chatableStore,
                    parentWindow,
                    terminalHost.ConnectionsProvider,
                    paletteProvider,
                    onResumeInTerminal: (st, cmd) =>
                    {
                        var termTab = OpenTerminalTab(directory: st.Directory, initialCommand: cmd);
                        SelectDockTab(termTab.Id, focus: true);
                    },
                    onChanged: () =>
                    {
                        RebuildTabBarsOnly();
                        onChanged();
                    });
                chatableViews[chatState.Id] = cv;
                ParkWidgetOffscreen(cv.RootWidget);
            }
        }
        foreach (var staleChat in chatableViews.Keys.Where(id => !activeChatIds.Contains(id)).ToArray())
        {
            if (chatableViews.Remove(staleChat, out var removedChat))
            {
                UnregisterWidget(removedChat.RootWidget);
                removedChat.Dispose();
            }
        }

        // 3. Browser tabs (local sessions only)
        if (session.Location.Kind != HostKind.Local && session.BrowserTabs.Count > 0)
            session.BrowserTabs.Clear();

        var activeBrowserIds = session.BrowserTabs.Select(b => b.Id).ToHashSet();
        foreach (var bState in session.BrowserTabs)
        {
            if (!browserPanes.ContainsKey(bState.Id))
            {
                var capturedId = bState.Id;
                var bp = new LinuxBrowserPane(
                    bState,
                    browserProfile,
                    createPopup: (ownerId, parentWv, uri) =>
                        OpenBrowserTab(uri, ownerId, select: ownerId is null, relatedParentWebView: parentWv),
                    onChanged: () =>
                    {
                        RebuildTabBarsOnly();
                        onChanged();
                    },
                    onCloseTab: () => CloseDockTabImmediate(capturedId));
                browserPanes[bState.Id] = bp;
                ParkWidgetOffscreen(bp.RootWidget, keepMappedForWebKit: true);
            }
        }
        foreach (var staleBrowser in browserPanes.Keys.Where(id => !activeBrowserIds.Contains(id)).ToArray())
        {
            if (browserPanes.Remove(staleBrowser, out var removedBrowser))
            {
                UnregisterWidget(removedBrowser.RootWidget);
                removedBrowser.Dispose();
            }
        }

        // 4. File Explorer singleton
        if (session.Explorer.Open && explorerView is null)
        {
            explorerView = new LinuxFileExplorerView(
                session,
                terminalHost.ProfileDirectory,
                parentWindow,
                terminalHost.ConnectionsProvider,
                paletteProvider,
                CandidateWorkingDirectories,
                onChanged);
            ParkWidgetOffscreen(explorerView.RootWidget);
        }
        else if (!session.Explorer.Open && explorerView is not null)
        {
            UnregisterWidget(explorerView.RootWidget);
            explorerView.Dispose();
            explorerView = null;
        }

        // 5. Git Diff singleton
        if (session.GitDiff.Open && gitDiffView is null)
        {
            gitDiffView = new LinuxGitDiffView(
                session,
                parentWindow,
                terminalHost.ConnectionsProvider,
                paletteProvider,
                CandidateWorkingDirectories,
                onOpenInFileExplorer: path => OpenExplorerTab(revealFilePath: path),
                onWorkspaceDirty: onChanged);
            ParkWidgetOffscreen(gitDiffView.RootWidget);
        }
        else if (!session.GitDiff.Open && gitDiffView is not null)
        {
            UnregisterWidget(gitDiffView.RootWidget);
            gitDiffView.Dispose();
            gitDiffView = null;
        }
    }

    private void SyncSessionAgentSummary()
    {
        var apps = new List<string>();
        string? latestConvTitle = null;

        foreach (var pane in terminalPanes.Values)
        {
            if (pane.ProgramApplication is { } app && !apps.Contains(app, StringComparer.Ordinal))
                apps.Add(app);
            if (pane.LiveAgentInfo?.ConversationTitle is { Length: > 0 } title)
                latestConvTitle = title;
        }

        session.AgentApplications = apps;
        session.Conversation = latestConvTitle;
        onChanged();
    }

    // -------------------------------------------------------------------------
    // Recursive DockNode Split Tree Construction
    // -------------------------------------------------------------------------

    private readonly List<(DockNode Group, nint TabBarBox)> liveGroupBars = [];

    private void ParkAllViewsOffscreen()
    {
        foreach (var tp in terminalPanes.Values) ParkWidgetOffscreen(tp.RootWidget);
        foreach (var bp in browserPanes.Values) ParkWidgetOffscreen(bp.RootWidget, keepMappedForWebKit: true);
        foreach (var cv in chatableViews.Values) ParkWidgetOffscreen(cv.RootWidget);
        if (explorerView is not null) ParkWidgetOffscreen(explorerView.RootWidget);
        if (gitDiffView is not null) ParkWidgetOffscreen(gitDiffView.RootWidget);
    }

    public void RebuildDockLayout(bool focusActive = false)
    {
        if (disposed) return;
        EnsureViewsMaterialized();
        var rootDock = DockLayout.Ensure(session);

        ParkAllViewsOffscreen();
        liveGroupBars.Clear();
        LinuxNative.tl_gtk_box_clear(dockContentHost);

        var treeWidget = BuildDockNodeWidget(rootDock);
        LinuxNative.tl_gtk_widget_set_expand(treeWidget, 1, 1);
        LinuxNative.tl_gtk_box_append(dockContentHost, treeWidget);

        gitDiffView?.SetVisible(isVisibleInWindow && IsDockTabCurrentlyVisible(session.GitDiff.Id));
        if (isVisibleInWindow)
            ActivateVisibleTerminalPanes(focusActive);
    }

    private void RebuildTabBarsOnly()
    {
        foreach (var (group, bar) in liveGroupBars)
            PopulateGroupTabBar(group, bar);
    }

    private nint BuildDockNodeWidget(DockNode node)
    {
        if (node.Split is { } split)
        {
            var paned = LinuxNative.tl_gtk_paned_new(split.Vertical ? 1 : 0);
            LinuxNative.tl_gtk_widget_set_expand(paned, 1, 1);
            var first = BuildDockNodeWidget(split.First);
            var second = BuildDockNodeWidget(split.Second);
            LinuxNative.tl_gtk_paned_set_children(paned, first, second, 1, 0, 1, 0);
            ApplyInitialPanedFraction(paned, split.Vertical, split.Fraction);
            return paned;
        }

        var groupBox = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(groupBox, 1, 1);

        // Group tab bar
        var headerBar = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-tabbar");
        var tabsRow = GtkUi.Box(vertical: false, spacing: 4);
        liveGroupBars.Add((node, tabsRow));
        PopulateGroupTabBar(node, tabsRow);

        var tabsScroll = GtkUi.Scrolled(tabsRow, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_box_append(headerBar, tabsScroll);

        nint plusBtn = 0;
        plusBtn = GtkUi.Button("+", () => ShowNewTabMenu(plusBtn, node), "Open Tab in Group", "tl-btn-flat tl-bold");
        LinuxNative.tl_gtk_box_append(headerBar, plusBtn);
        LinuxNative.tl_gtk_box_append(groupBox, headerBar);

        // Selected tab content slot
        var bodySlot = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(bodySlot, 1, 1);

        var selectedTabId = node.Selected ?? node.Tabs.FirstOrDefault();
        AttachDockTabContent(bodySlot, selectedTabId);
        LinuxNative.tl_gtk_box_append(groupBox, bodySlot);
        return groupBox;
    }

    private void PopulateGroupTabBar(DockNode group, nint tabsRow)
    {
        LinuxNative.tl_gtk_box_clear(tabsRow);
        var totalValidTabs = DockLayout.ValidTabs(session).Count;

        foreach (var tabId in group.Tabs)
        {
            var capturedTabId = tabId;
            var isSelectedInGroup = group.Selected == tabId;
            var isFocusedGlobal = session.FocusedDockTab == tabId;
            var (icon, title, needsAttention, canClose) = DescribeTab(tabId, totalValidTabs);

            var pill = GtkUi.Box(vertical: false, spacing: 2);
            var labelText = needsAttention ? $"{icon} {title} ●" : $"{icon} {title}";
            var css = isSelectedInGroup
                ? (isFocusedGlobal ? "tl-tab tl-tab-active tl-btn-selected" : "tl-tab tl-tab-active")
                : (needsAttention ? "tl-tab tl-attention" : "tl-tab");

            var tabBtn = GtkUi.Button(labelText, () => SelectDockTab(capturedTabId, focus: true), tooltip: title, cssClass: css);
            GtkUi.AttachRightClick(tabBtn, (x, y) => ShowTabContextMenu(tabBtn, group, capturedTabId, canClose, x, y));
            LinuxNative.tl_gtk_box_append(pill, tabBtn);

            if (canClose)
            {
                var closeBtn = GtkUi.Button("×", () => CloseDockTabImmediate(capturedTabId), "Close Tab", "tl-btn-flat tl-small");
                LinuxNative.tl_gtk_box_append(pill, closeBtn);
            }

            LinuxNative.tl_gtk_box_append(tabsRow, pill);
        }
    }

    private (string Icon, string Title, bool Attention, bool CanClose) DescribeTab(Guid tabId, int totalValidTabs)
    {
        if (session.Tabs.FirstOrDefault(t => t.Id == tabId) is { } termTab)
        {
            var canClose = session.Tabs.Count > 1;
            return ("❯_", termTab.Name, false, canClose);
        }
        if (session.ChatableTabs.FirstOrDefault(c => c.Id == tabId) is { } chatTab)
        {
            return ("✦", chatTab.GetTabTitle(), false, totalValidTabs > 1 || session.Tabs.Count >= 1);
        }
        if (session.BrowserTabs.FirstOrDefault(b => b.Id == tabId) is { } browserTab)
        {
            var title = browserTab.Title.Length > 28 ? browserTab.Title[..25] + "…" : browserTab.Title;
            return ("🌐", title, browserTab.NeedsApproval, true);
        }
        if (session.Explorer.Open && session.Explorer.Id == tabId)
        {
            return ("📁", "Files", false, true);
        }
        if (session.GitDiff.Open && session.GitDiff.Id == tabId)
        {
            return ("⎇", "Git Diff", false, true);
        }
        return ("•", "Tab", false, true);
    }

    private void AttachDockTabContent(nint bodySlot, Guid tabId)
    {
        if (session.Tabs.FirstOrDefault(t => t.Id == tabId) is { } termTab)
        {
            var panesWidget = BuildTerminalPaneTreeWidget(termTab.Root);
            LinuxNative.tl_gtk_widget_set_expand(panesWidget, 1, 1);
            LinuxNative.tl_gtk_box_append(bodySlot, panesWidget);
            return;
        }
        if (chatableViews.TryGetValue(tabId, out var cv))
        {
            AttachWidgetToSlot(bodySlot, cv.RootWidget);
            return;
        }
        if (browserPanes.TryGetValue(tabId, out var bp))
        {
            AttachWidgetToSlot(bodySlot, bp.RootWidget);
            _ = bp.EnsureOpenAsync();
            return;
        }
        if (session.Explorer.Open && session.Explorer.Id == tabId && explorerView is not null)
        {
            AttachWidgetToSlot(bodySlot, explorerView.RootWidget);
            _ = explorerView.RefreshRootsAndTreeAsync();
            return;
        }
        if (session.GitDiff.Open && session.GitDiff.Id == tabId && gitDiffView is not null)
        {
            AttachWidgetToSlot(bodySlot, gitDiffView.RootWidget);
            _ = gitDiffView.RefreshAsync();
        }
    }

    private nint BuildTerminalPaneTreeWidget(PaneNode node)
    {
        if (node.Split is { } split)
        {
            var paned = LinuxNative.tl_gtk_paned_new(split.Vertical ? 1 : 0);
            LinuxNative.tl_gtk_widget_set_expand(paned, 1, 1);
            var first = BuildTerminalPaneTreeWidget(split.First);
            var second = BuildTerminalPaneTreeWidget(split.Second);
            LinuxNative.tl_gtk_paned_set_children(paned, first, second, 1, 0, 1, 0);
            ApplyInitialPanedFraction(paned, split.Vertical, split.Fraction);
            return paned;
        }

        var slot = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(slot, 1, 1);
        if (node.Pane is { } p && terminalPanes.TryGetValue(p.Id, out var tp))
            AttachWidgetToSlot(slot, tp.RootWidget);
        return slot;
    }

    private void ApplyInitialPanedFraction(nint paned, bool vertical, double fraction)
    {
        var clamped = Math.Clamp(fraction <= 0.05 || fraction >= 0.95 ? 0.5 : fraction, 0.15, 0.85);
        var hostW = LinuxNative.tl_gtk_widget_get_width(dockContentHost);
        var hostH = LinuxNative.tl_gtk_widget_get_height(dockContentHost);
        var span = vertical
            ? (hostH > 120 ? hostH : 780)
            : (hostW > 200 ? hostW : 1110);
        LinuxNative.tl_gtk_paned_set_position(paned, (int)Math.Round(span * clamped));
    }

    private bool IsDockTabCurrentlyVisible(Guid tabId)
    {
        if (session.Dock is null) return false;
        return DockLayout.Groups(session.Dock).Any(g => g.Selected == tabId);
    }

    private void ActivateVisibleTerminalPanes(bool focusActive)
    {
        if (session.Dock is null) return;
        foreach (var group in DockLayout.Groups(session.Dock))
        {
            if (group.Selected is not { } selId) continue;
            if (session.Tabs.FirstOrDefault(t => t.Id == selId) is { } termTab)
            {
                var targetFocusPaneId = termTab.SelectedPane ?? termTab.ActivePane.Id;
                foreach (var p in termTab.Root.Panes())
                {
                    if (terminalPanes.TryGetValue(p.Id, out var tp))
                    {
                        var shouldFocus = focusActive && session.FocusedDockTab == termTab.Id && p.Id == targetFocusPaneId;
                        tp.Activate(focus: shouldFocus);
                    }
                }
            }
            else if (focusActive && session.FocusedDockTab == selId && chatableViews.TryGetValue(selId, out var cv))
            {
                cv.FocusComposer();
            }
        }
    }

    // -------------------------------------------------------------------------
    // Menus & Dock Tab / Terminal Split Operations
    // -------------------------------------------------------------------------

    private void ShowNewTabMenu(nint anchor, DockNode targetGroup)
    {
        var isLocal = session.Location.Kind == HostKind.Local;
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("❯_  Terminal", () => OpenTerminalTab(targetGroup), true),
            ("✦  Chatable", () => OpenChatableTab(targetGroup: targetGroup), true),
            ("🌐  Chrome", () => OpenBrowserTab("https://www.google.com", ownerPaneId: null, select: true, targetGroup: targetGroup), isLocal),
            ("---", null, false),
            ("📁  File Explorer", () => OpenExplorerTab(targetGroup), true),
            ("⎇  Git Diff", () => OpenGitDiffTab(targetGroup), true)
        };
        GtkUi.ShowMenu(anchor, items);
    }

    private void ShowTabContextMenu(nint anchor, DockNode currentGroup, Guid tabId, bool canClose, double x, double y)
    {
        var allGroups = session.Dock is not null ? DockLayout.Groups(session.Dock).ToArray() : [currentGroup];
        var canSplitOut = currentGroup.Tabs.Count > 1 || allGroups.Length > 1;
        var isLocal = session.Location.Kind == HostKind.Local;

        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Split Left", () => MoveTabToEdge(tabId, currentGroup, DropEdge.Left), canSplitOut),
            ("Split Right", () => MoveTabToEdge(tabId, currentGroup, DropEdge.Right), canSplitOut),
            ("Split Top", () => MoveTabToEdge(tabId, currentGroup, DropEdge.Top), canSplitOut),
            ("Split Bottom", () => MoveTabToEdge(tabId, currentGroup, DropEdge.Bottom), canSplitOut)
        };

        var otherGroups = allGroups.Where(g => g.Id != currentGroup.Id).ToArray();
        for (var i = 0; i < otherGroups.Length; i++)
        {
            var dst = otherGroups[i];
            items.Add(($"Merge into Group {i + 1}", () => MoveTabToEdge(tabId, dst, DropEdge.Center), true));
        }

        items.Add(("---", null, false));
        items.Add(("Open in File Manager", () => GtkUi.OpenInFileManager(FocusedWorkingDirectory()), isLocal));
        items.Add(("Close Tab", () => CloseDockTabImmediate(tabId), canClose));

        GtkUi.ShowMenu(anchor, items, x, y);
    }

    public void MoveTabToEdge(Guid tabId, DockNode targetGroup, DropEdge edge)
    {
        DockLayout.Move(session, tabId, targetGroup, edge, null);
        RebuildDockLayout(focusActive: true);
        onChanged();
    }

    public TerminalTabState OpenTerminalTab(DockNode? targetGroup = null, string? directory = null, string? initialCommand = null)
    {
        var dir = !string.IsNullOrWhiteSpace(directory) ? directory : FocusedWorkingDirectory();
        var pane = new PaneState { Directory = dir };
        var tab = new TerminalTabState
        {
            Name = $"Terminal {session.Tabs.Count + 1}",
            Root = new PaneNode { Pane = pane },
            SelectedPane = pane.Id
        };
        session.Tabs.Add(tab);
        session.SelectedTab = tab.Id;
        DockLayout.Add(session, tab.Id, targetGroup, select: true);

        RebuildDockLayout(focusActive: true);
        onChanged();
        onRemoteLayoutPublished();

        if (!string.IsNullOrWhiteSpace(initialCommand) && terminalPanes.TryGetValue(pane.Id, out var livePane))
        {
            livePane.Activate(focus: true);
            var cmdToSend = initialCommand + "\r";
            uint waitTimer = 0;
            var tries = 0;
            waitTimer = GtkUi.StartTimer(120, () =>
            {
                tries++;
                if (disposed || tries > 40) return false;
                if (livePane.SendInput(cmdToSend))
                {
                    waitTimer = 0;
                    return false;
                }
                return true;
            });
            _ = waitTimer;
        }

        return tab;
    }

    private async Task SplitTerminalPaneInteractiveAsync(LinuxTerminalPane source, bool vertical)
    {
        var inheritedDir = await source.QueryLiveSplitDirectoryAsync();
        GtkUi.Dispatch(() =>
        {
            if (disposed) return;
            _ = SplitPaneImmediate(source.Id, vertical, inheritedDir);
        });
    }

    public PaneState? SplitPaneImmediate(Guid sourcePaneId, bool vertical, string? inheritedDirectory = null)
    {
        var tab = session.Tabs.FirstOrDefault(t => t.Root.Panes().Any(p => p.Id == sourcePaneId));
        if (tab is null) return null;

        var dir = inheritedDirectory;
        if (string.IsNullOrWhiteSpace(dir))
            dir = terminalPanes.TryGetValue(sourcePaneId, out var liveSrc) ? liveSrc.CurrentDirectory : session.Location.Directory;

        var created = new PaneState { Directory = dir };
        if (!tab.Root.Divide(sourcePaneId, vertical, created))
            return null;

        tab.SelectedPane = created.Id;
        session.SelectedTab = tab.Id;
        DockLayout.Select(session, tab.Id);
        RebuildDockLayout(focusActive: true);
        onChanged();
        onRemoteLayoutPublished();
        return created;
    }

    private void CloseTerminalPaneInteractive(LinuxTerminalPane pane)
    {
        _ = RemoveTerminalPane(pane.Id);
    }

    public bool RemoveTerminalPane(Guid paneId)
    {
        var totalPanes = session.Tabs.SelectMany(t => t.Root.Panes()).Count();
        if (totalPanes <= 1) return false;

        var ownerTab = session.Tabs.FirstOrDefault(t => t.Root.Panes().Any(p => p.Id == paneId));
        if (ownerTab is null) return false;

        if (ownerTab.Root.Panes().Count() <= 1)
        {
            if (session.Tabs.Count <= 1) return false;
            CloseDockTabImmediate(ownerTab.Id);
            return true;
        }

        if (!ownerTab.Root.Remove(paneId))
            return false;

        if (session.Location.Kind == HostKind.Ssh)
            _ = SshSessions.Close(session.Location, terminalHost.ConnectionsProvider(), [paneId]);

        CloseOwnedBrowserTabs(paneId);
        ownerTab.SelectedPane = ownerTab.Root.Panes().First().Id;
        RebuildDockLayout(focusActive: true);
        onChanged();
        onRemoteLayoutPublished();
        return true;
    }

    public ChatableTabState OpenChatableTab(
        string? directory = null,
        ChatableAgentKind? agent = null,
        string? initialPrompt = null,
        Guid? sourcePaneId = null,
        bool splitBeside = false,
        DockNode? targetGroup = null)
    {
        var resolvedDir = !string.IsNullOrWhiteSpace(directory) ? directory.Trim() : FocusedWorkingDirectory();
        var resolvedAgent = agent ?? ChatableAgentKind.Agy;

        var chatState = new ChatableTabState
        {
            Directory = resolvedDir,
            Agent = resolvedAgent.ToWireName()
        };
        session.ChatableTabs.Add(chatState);
        session.SelectedChatableTab = chatState.Id;

        var root = DockLayout.Ensure(session);
        DockNode? anchorGroup = targetGroup;
        if (anchorGroup is null && sourcePaneId is { } spId &&
            session.Tabs.FirstOrDefault(t => t.Root.Panes().Any(p => p.Id == spId)) is { } srcTab)
        {
            anchorGroup = DockLayout.FindLeaf(root, srcTab.Id);
        }

        DockLayout.Add(session, chatState.Id, anchorGroup, select: true);
        if (splitBeside)
        {
            var leaf = DockLayout.FindLeaf(root, chatState.Id);
            if (leaf is not null && leaf.Tabs.Count > 1)
                DockLayout.Move(session, chatState.Id, leaf, DropEdge.Right, null);
        }

        RebuildDockLayout(focusActive: true);
        onChanged();

        if (!string.IsNullOrWhiteSpace(initialPrompt) && chatableViews.TryGetValue(chatState.Id, out var view))
            view.SubmitExternalPrompt(initialPrompt);

        return chatState;
    }

    public LinuxBrowserPane OpenBrowserTab(
        string url = "https://www.google.com",
        Guid? ownerPaneId = null,
        bool select = true,
        DockNode? targetGroup = null,
        nint relatedParentWebView = 0)
    {
        if (session.Location.Kind != HostKind.Local)
            throw new InvalidOperationException("Embedded Chrome tabs are only supported in local sessions.");
        if (!LinuxBrowserPane.Allowed(url))
            throw new InvalidOperationException("Use an HTTP or HTTPS address, or about:blank.");

        var previousFocused = session.FocusedDockTab;
        var bState = new BrowserTabState
        {
            Url = url,
            Title = "Chrome",
            OwnerPaneId = ownerPaneId
        };
        session.BrowserTabs.Add(bState);

        var capturedId = bState.Id;
        var pane = new LinuxBrowserPane(
            bState,
            browserProfile,
            createPopup: (owner, parentWv, popupUri) =>
                OpenBrowserTab(popupUri, owner, select: owner is null, relatedParentWebView: parentWv),
            onChanged: () =>
            {
                RebuildTabBarsOnly();
                onChanged();
            },
            onCloseTab: () => CloseDockTabImmediate(capturedId),
            relatedParentWebView: relatedParentWebView);
        browserPanes[bState.Id] = pane;
        ParkWidgetOffscreen(pane.RootWidget, keepMappedForWebKit: true);

        // Background agent browser tabs must NOT steal active terminal focus!
        DockLayout.Add(session, bState.Id, targetGroup, select: select);
        if (!select && previousFocused.HasValue)
            session.FocusedDockTab = previousFocused;

        RebuildDockLayout(focusActive: select);
        onChanged();
        return pane;
    }

    public void OpenExplorerTab(DockNode? targetGroup = null, string? revealFilePath = null)
    {
        session.Explorer.Open = true;
        DockLayout.Add(session, session.Explorer.Id, targetGroup, select: true);
        RebuildDockLayout(focusActive: true);
        onChanged();

        if (!string.IsNullOrWhiteSpace(revealFilePath) && explorerView is not null)
            _ = explorerView.RevealPathAsync(revealFilePath);
    }

    public void OpenGitDiffTab(DockNode? targetGroup = null)
    {
        session.GitDiff.Open = true;
        DockLayout.Add(session, session.GitDiff.Id, targetGroup, select: true);
        RebuildDockLayout(focusActive: true);
        onChanged();
    }

    public bool SelectDockTab(Guid tabId, bool focus = true)
    {
        if (!DockLayout.ValidTabs(session).Contains(tabId))
            return false;

        DockLayout.Select(session, tabId);
        if (session.Tabs.Any(t => t.Id == tabId))
            session.SelectedTab = tabId;
        else if (session.ChatableTabs.Any(c => c.Id == tabId))
            session.SelectedChatableTab = tabId;

        RebuildDockLayout(focusActive: focus);
        onChanged();
        return true;
    }

    public bool SelectPane(Guid paneId, bool focus = true)
    {
        var tab = session.Tabs.FirstOrDefault(t => t.Root.Panes().Any(p => p.Id == paneId));
        if (tab is null) return false;
        tab.SelectedPane = paneId;
        session.SelectedTab = tab.Id;
        DockLayout.Select(session, tab.Id);
        RebuildDockLayout(focusActive: focus);
        onChanged();
        return true;
    }

    public bool CloseDockTabImmediate(Guid tabId)
    {
        if (session.Explorer.Open && session.Explorer.Id == tabId)
        {
            session.Explorer.Open = false;
            DockLayout.Close(session, tabId);
            RebuildDockLayout(focusActive: true);
            onChanged();
            return true;
        }
        if (session.GitDiff.Open && session.GitDiff.Id == tabId)
        {
            session.GitDiff.Open = false;
            DockLayout.Close(session, tabId);
            RebuildDockLayout(focusActive: true);
            onChanged();
            return true;
        }
        if (session.ChatableTabs.FirstOrDefault(c => c.Id == tabId) is { } chatTab)
        {
            if (chatableViews.Remove(tabId, out var cv))
            {
                UnregisterWidget(cv.RootWidget);
                cv.Dispose();
            }
            var loc = session.Location with { Directory = string.IsNullOrEmpty(chatTab.Directory) ? session.Location.Directory : chatTab.Directory };
            var doc = chatableStore.LoadTranscript(tabId);
            if (doc.Messages.Count > 0)
                chatableStore.ArchiveTabTranscript(loc, chatTab, doc);
            chatableStore.DeleteTranscript(tabId, loc);

            session.ChatableTabs.Remove(chatTab);
            if (session.SelectedChatableTab == tabId)
                session.SelectedChatableTab = session.ChatableTabs.LastOrDefault()?.Id;
            DockLayout.Close(session, tabId);
            RebuildDockLayout(focusActive: true);
            onChanged();
            return true;
        }
        if (session.BrowserTabs.FirstOrDefault(b => b.Id == tabId) is { } browserTab)
        {
            if (browserTab.OwnerPaneId is { } ownerId && PasswordBrokerClient.IsAvailable())
            {
                _ = Task.Run(async () =>
                {
                    try { await PasswordBrokerClient.SendAsync("release", new { owner = ownerId.ToString("D"), tab = tabId.ToString("D") }); }
                    catch { }
                });
            }
            if (browserPanes.Remove(tabId, out var bp))
            {
                UnregisterWidget(bp.RootWidget);
                bp.Dispose();
            }
            session.BrowserTabs.Remove(browserTab);
            DockLayout.Close(session, tabId);
            RebuildDockLayout(focusActive: true);
            onChanged();
            return true;
        }
        if (session.Tabs.FirstOrDefault(t => t.Id == tabId) is { } termTab)
        {
            if (session.Tabs.Count <= 1)
                return false;

            var closingPanes = termTab.Root.Panes().Select(p => p.Id).ToArray();
            if (session.Location.Kind == HostKind.Ssh)
                _ = SshSessions.Close(session.Location, terminalHost.ConnectionsProvider(), closingPanes);

            foreach (var pid in closingPanes)
                CloseOwnedBrowserTabs(pid, rebuild: false);

            session.Tabs.Remove(termTab);
            if (session.SelectedTab == tabId)
                session.SelectedTab = session.Tabs[0].Id;
            DockLayout.Close(session, tabId);
            RebuildDockLayout(focusActive: true);
            onChanged();
            onRemoteLayoutPublished();
            return true;
        }
        return false;
    }

    public void CloseOwnedBrowserTabs(Guid ownerPaneId, bool rebuild = true)
    {
        var owned = session.BrowserTabs.Where(b => b.OwnerPaneId == ownerPaneId).Select(b => b.Id).ToArray();
        if (owned.Length == 0) return;

        foreach (var tabId in owned)
        {
            if (PasswordBrokerClient.IsAvailable())
            {
                _ = Task.Run(async () =>
                {
                    try { await PasswordBrokerClient.SendAsync("release", new { owner = ownerPaneId.ToString("D"), tab = tabId.ToString("D") }); }
                    catch { }
                });
            }
            if (browserPanes.Remove(tabId, out var bp))
            {
                UnregisterWidget(bp.RootWidget);
                bp.Dispose();
            }
            session.BrowserTabs.RemoveAll(b => b.Id == tabId);
            DockLayout.Close(session, tabId);
        }

        if (rebuild && !disposed)
        {
            RebuildDockLayout(focusActive: false);
            onChanged();
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        ParkAllViewsOffscreen();

        foreach (var tp in terminalPanes.Values)
        {
            UnregisterWidget(tp.RootWidget);
            tp.Dispose();
        }
        terminalPanes.Clear();
        foreach (var bp in browserPanes.Values)
        {
            UnregisterWidget(bp.RootWidget);
            bp.Dispose();
        }
        browserPanes.Clear();
        foreach (var cv in chatableViews.Values)
        {
            UnregisterWidget(cv.RootWidget);
            cv.Dispose();
        }
        chatableViews.Clear();

        if (explorerView is not null)
        {
            UnregisterWidget(explorerView.RootWidget);
            explorerView.Dispose();
            explorerView = null;
        }
        if (gitDiffView is not null)
        {
            UnregisterWidget(gitDiffView.RootWidget);
            gitDiffView.Dispose();
            gitDiffView = null;
        }
        retainedWidgets.Clear();
    }
}
