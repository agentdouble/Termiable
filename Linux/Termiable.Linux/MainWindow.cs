using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;
using Termiable.Linux.Browser;
using Termiable.Linux.Control;
using Termiable.Linux.Dock;
using Termiable.Linux.Kanban;
using Termiable.Linux.Native;
using Termiable.Linux.SoftwareFactory;
using Termiable.Linux.Terminal;
using Termiable.Linux.Ui;
using Termiable.Linux.Views;

namespace Termiable.Linux;

/// <summary>
/// Primary GTK4 Linux Desktop Main Window implementing the 3-Column Mistral Architectural Layout:
/// - Column 0: 48px fixed WorkspaceRail (Monolith T emblem, Ce PC, dynamic SSH machines, Kanban, SoftwareFactory,
///   3 Cairo UsageRingWidgets for Codex/Claude/AGY, one-click Day/Night toggle, Archived Projects, Settings)
/// - Column 1: Collapsible 252px Machine-Scoped Project Sidebar + persistent bottom Running Agents Panel
/// - Column 2: Right Workspace Canvas hosting cached Session Split Docks, Kanban, SoftwareFactory, Archived Projects &amp; Settings.
/// </summary>
internal sealed partial class MainWindow : IDisposable
{
    private readonly WorkspaceStore store;
    private readonly WorkspaceState state;
    private readonly string channel;

    private readonly Worktrees worktrees;
    private readonly SkillInstaller skillInstaller;
    private readonly AgentUsageService usageService = new();
    private readonly RemoteReconnectMonitor reconnectMonitor = new();
    private readonly LinuxBrowserProfile browserProfile;
    private readonly ChatableStore chatableStore;
    private readonly KanbanStore localKanbanStore;
    private readonly ControlServer controlServer;
    private readonly LinuxControlDispatcher controlDispatcher;
    private readonly LinuxTerminalHostContext terminalHost;

    private readonly Dictionary<Guid, LinuxSessionDock> sessionDocks = [];
    private readonly List<StandaloneTerminalWindow> standaloneWindows = [];
    private readonly ConcurrentDictionary<Guid, byte[]> browserTokens = new();

    // Strong native GObject references for reusable Column 2 right workspace canvas views
    private readonly HashSet<nint> retainedCanvasWidgets = [];

    private readonly LinuxNative.BoolCb closeReqCb;
    private readonly LinuxNative.KeyCb windowKeyCb;

    // Column 0 (48px Left Machine Rail) widgets
    private readonly nint railBox;
    private readonly nint railMachinesBox;
    private readonly nint localRailBtn;
    private readonly nint kanbanRailBtn;
    private readonly nint factoryRailBtn;
    private readonly nint themeToggleRailBtn;
    private readonly nint archivedRailBtn;
    private readonly nint settingsRailBtn;
    private readonly Dictionary<SessionAgentKind, UsageRingWidget> usageRings = [];

    // Column 1 & Column 2 layout containers
    private readonly nint mainHorizontalPaned;
    private readonly nint rightCanvasRoot;
    private readonly nint canvasOffscreenKeeper;
    private readonly nint canvasActiveSlot;
    private readonly nint emptyWorkspaceView;
    private readonly nint emptyTitleLabel;
    private readonly nint emptySubtitleLabel;

    // Views
    private readonly LinuxKanbanView kanbanView;
    private readonly LinuxSoftwareFactoryView softwareFactoryView;
    private readonly LinuxArchivedProjectsView archivedProjectsView;
    private readonly LinuxSettingsView settingsView;

    private WorkspaceViewKind activeView = WorkspaceViewKind.Projects;
    private string selectedItemKind = "none";
    private Guid? selectedItemId;

    private uint saveDebounceTimerId;
    private uint agentsTickTimerId;
    private uint usageRefreshTimerId;
    private bool shuttingDown;
    private bool disposed;

    public nint WindowHandle { get; }
    public WorkspaceState State => state;
    public WorkspaceStore Store => store;
    public string Channel => channel;
    public WorkspaceViewKind ActiveView => activeView;
    public string SelectedItemKind => selectedItemKind;
    public Guid? SelectedItemId => selectedItemId;
    public KanbanStore LocalKanbanStore => localKanbanStore;
    public LinuxKanbanView KanbanView => kanbanView;
    public IReadOnlyDictionary<Guid, LinuxSessionDock> OpenSessionDocks => sessionDocks;

    public MainWindow(WorkspaceStore store, WorkspaceState state, string channel)
    {
        this.store = store;
        this.state = state;
        this.channel = channel;

        worktrees = new Worktrees(state, store);
        browserProfile = new LinuxBrowserProfile(store.DirectoryPath);
        chatableStore = new ChatableStore(store.DirectoryPath);

        var kanbanPath = AppChannel.KanbanFilePath(channel, store.DirectoryPath, store.IsPrimary);
        localKanbanStore = new KanbanStore(kanbanPath);

        controlDispatcher = new LinuxControlDispatcher(this);
        controlServer = new ControlServer(
            store.DirectoryPath,
            controlDispatcher.HandleAsync,
            preferUnixSocket: true);
        skillInstaller = new SkillInstaller(controlServer);

        terminalHost = new LinuxTerminalHostContext
        {
            ProfileDirectory = store.DirectoryPath,
            ControlConfigPath = controlServer.Registration,
            PreferencesProvider = () => this.state.Preferences,
            ConnectionsProvider = () => this.state.Connections,
            PaletteProvider = CurrentTerminalPalette,
            ReconnectMonitor = reconnectMonitor,
            RegisterBrowserToken = RegisterBrowserToken,
            OnPaneClosed = OnTerminalPaneClosed,
            OnCreateProjectFromFolder = dir => _ = CreateProjectFromFolderInteractiveAsync(dir)
        };

        // Apply initial Mistral Architectural Day/Night CSS theme before widget realization
        GtkUi.ApplyMistralTheme(CurrentThemePalette());

        closeReqCb = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            RequestGracefulShutdown();
            return 1;
        });
        windowKeyCb = GtkUi.Pin<LinuxNative.KeyCb>(OnWindowKeyPressed);

        WindowHandle = LinuxNative.tl_gtk_window_new(
            BuildWindowTitle(),
            width: 1420,
            height: 880,
            minW: 860,
            minH: 540,
            onCloseReq: closeReqCb,
            onActiveChanged: null,
            userData: 0);
        LinuxNative.tl_gtk_attach_window_keys(WindowHandle, windowKeyCb, 0);

        var windowRootRow = GtkUi.Box(vertical: false, spacing: 0, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_expand(windowRootRow, 1, 1);

        // =====================================================================
        // COLUMN 0: 48px FIXED WORKSPACE RAIL
        // =====================================================================
        railBox = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-rail");
        LinuxNative.tl_gtk_widget_set_size_request(railBox, 48, -1);
        LinuxNative.tl_gtk_widget_set_expand(railBox, 0, 1);
        LinuxNative.tl_gtk_widget_set_margins(railBox, 0, 0, 0, 0);

        var railInner = GtkUi.Box(vertical: true, spacing: 6);
        LinuxNative.tl_gtk_widget_set_margins(railInner, 8, 8, 6, 6);
        LinuxNative.tl_gtk_widget_set_expand(railInner, 1, 1);

        // 1. Monolith T App Emblem Badge
        var monolithSvg = MonolithIconRenderer.BuildSvg(isProd: channel == "prod");
        var emblemPic = GtkUi.PictureFromSvg(monolithSvg, 30, 30);
        var emblemBtn = GtkUi.IconButton(
            emblemPic,
            () => ToggleSidebar(),
            tooltip: $"{AppChannel.DisplayName} · Toggle Sidebar (Ctrl+B)",
            cssClass: "tl-rail-btn");
        LinuxNative.tl_gtk_widget_set_align(emblemBtn, 3, 3);
        LinuxNative.tl_gtk_box_append(railInner, emblemBtn);

        // 2. Local Machine ("Ce PC") + Dynamic SSH Machine Rail Buttons
        localRailBtn = GtkUi.Button(
            "PC",
            () =>
            {
                SelectMachine(null);
                SwitchView(WorkspaceViewKind.Projects);
            },
            tooltip: "Ce PC (Local Machine)",
            cssClass: "tl-rail-btn tl-mono");
        GtkUi.AttachRightClick(localRailBtn, (x, y) => ShowRailContextMenu(localRailBtn, null, x, y));
        LinuxNative.tl_gtk_box_append(railInner, localRailBtn);

        railMachinesBox = GtkUi.Box(vertical: true, spacing: 4);
        LinuxNative.tl_gtk_box_append(railInner, railMachinesBox);

        LinuxNative.tl_gtk_box_append(railInner, GtkUi.Divider());

        // 3. Kanban & SoftwareFactory Hub Buttons
        kanbanRailBtn = GtkUi.Button(
            "▦",
            () => SwitchView(WorkspaceViewKind.Kanban),
            tooltip: "Kanban Board (Ctrl+Shift+K)",
            cssClass: "tl-rail-btn");
        factoryRailBtn = GtkUi.Button(
            "⚙",
            () => SwitchView(WorkspaceViewKind.Factory),
            tooltip: "SoftwareFactory Hub (Ctrl+Shift+F)",
            cssClass: "tl-rail-btn");
        LinuxNative.tl_gtk_box_append(railInner, kanbanRailBtn);
        LinuxNative.tl_gtk_box_append(railInner, factoryRailBtn);

        // Expanding vertical spacer pushing usage rings & utilities to the bottom
        var railSpacer = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(railSpacer, 0, 1);
        LinuxNative.tl_gtk_box_append(railInner, railSpacer);

        // 4. Bottom Stack: 3 Cairo Circular Progress Rings (Codex, Claude, AGY)
        foreach (var agent in SessionAgentKindExtensions.All)
        {
            var ring = new UsageRingWidget(agent, CurrentThemePalette, kind => _ = RefreshAgentUsageAsync(kind));
            usageRings[agent] = ring;
            LinuxNative.tl_gtk_box_append(railInner, ring.Widget);
        }

        LinuxNative.tl_gtk_box_append(railInner, GtkUi.Divider());

        // 5. One-Click Day/Night Toggle + Archived Projects + Settings
        themeToggleRailBtn = GtkUi.Button(
            ThemeGlyph(),
            ToggleDayNightOneClick,
            tooltip: "Toggle Day / Night Theme (Right-click for System/Day/Night)",
            cssClass: "tl-rail-btn");
        GtkUi.AttachRightClick(themeToggleRailBtn, (x, y) => ShowThemeModeMenu(themeToggleRailBtn, x, y));

        archivedRailBtn = GtkUi.Button(
            "▣",
            () => SwitchView(WorkspaceViewKind.ArchivedProjects),
            tooltip: "Archived Projects",
            cssClass: "tl-rail-btn");

        settingsRailBtn = GtkUi.Button(
            "☰",
            () => SwitchView(WorkspaceViewKind.Settings),
            tooltip: "Settings (Ctrl+,)",
            cssClass: "tl-rail-btn");

        LinuxNative.tl_gtk_box_append(railInner, themeToggleRailBtn);
        LinuxNative.tl_gtk_box_append(railInner, archivedRailBtn);
        LinuxNative.tl_gtk_box_append(railInner, settingsRailBtn);
        LinuxNative.tl_gtk_box_append(railBox, railInner);
        LinuxNative.tl_gtk_box_append(windowRootRow, railBox);

        // =====================================================================
        // COLUMN 1: COLLAPSIBLE 252px MACHINE-SCOPED SIDEBAR + RUNNING AGENTS
        // =====================================================================
        BuildSidebarColumn();

        // =====================================================================
        // COLUMN 2: RIGHT WORKSPACE CANVAS
        // =====================================================================
        rightCanvasRoot = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(rightCanvasRoot, 1, 1);

        canvasOffscreenKeeper = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_visible(canvasOffscreenKeeper, 0);
        LinuxNative.tl_gtk_box_append(rightCanvasRoot, canvasOffscreenKeeper);

        canvasActiveSlot = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(canvasActiveSlot, 1, 1);
        LinuxNative.tl_gtk_box_append(rightCanvasRoot, canvasActiveSlot);

        // Empty workspace card when no session is selected on the active machine
        emptyWorkspaceView = BuildEmptyWorkspaceView(out emptyTitleLabel, out emptySubtitleLabel);
        ParkCanvasWidget(emptyWorkspaceView);

        // Secondary full-canvas views
        kanbanView = new LinuxKanbanView(
            state,
            localKanbanStore,
            WindowHandle,
            CurrentThemePalette,
            onOpenSfSettings: () =>
            {
                SwitchView(WorkspaceViewKind.Settings);
                settingsView?.SelectTab(4);
            },
            onWorkspaceDirty: MarkWorkspaceDirty);
        ParkCanvasWidget(kanbanView.RootWidget);

        softwareFactoryView = new LinuxSoftwareFactoryView(
            state,
            WindowHandle,
            CurrentThemePalette,
            onWorkspaceDirty: MarkWorkspaceDirty);
        ParkCanvasWidget(softwareFactoryView.RootWidget);

        archivedProjectsView = new LinuxArchivedProjectsView(
            state,
            onRestoreProject: proj => SetArchiveProject(proj, archived: false),
            onRemoveProject: proj => _ = RemoveProjectInteractiveAsync(proj));
        ParkCanvasWidget(archivedProjectsView.RootWidget);

        settingsView = new LinuxSettingsView(
            state,
            store,
            skillInstaller,
            WindowHandle,
            CurrentTerminalPalette,
            onAppearanceChanged: SyncAllThemesLive,
            onConnectionsChanged: () =>
            {
                RebuildRailMachineButtons();
                RebuildSidebarHeaderAndTree();
                kanbanView.RebuildMachineDropdown();
                softwareFactoryView.RebuildMachineDropdown();
            },
            onWorkspaceDirty: MarkWorkspaceDirty);
        ParkCanvasWidget(settingsView.RootWidget);

        // Resizable horizontal paned between Column 1 (Sidebar) and Column 2 (Right Canvas)
        mainHorizontalPaned = LinuxNative.tl_gtk_paned_new(0);
        LinuxNative.tl_gtk_widget_set_expand(mainHorizontalPaned, 1, 1);
        LinuxNative.tl_gtk_paned_set_children(
            mainHorizontalPaned,
            sidebarColumnRoot,
            rightCanvasRoot,
            resizeStart: 0,
            shrinkStart: 0,
            resizeEnd: 1,
            shrinkEnd: 0);
        LinuxNative.tl_gtk_paned_set_position(mainHorizontalPaned, 252);
        LinuxNative.tl_gtk_widget_set_visible(sidebarColumnRoot, state.Preferences.HideSidebar ? 0 : 1);

        LinuxNative.tl_gtk_box_append(windowRootRow, mainHorizontalPaned);
        LinuxNative.tl_gtk_window_set_child(WindowHandle, windowRootRow);

        // Initial UI hydration
        RebuildRailMachineButtons();
        EnsureValidInitialSelection();
        RebuildSidebarHeaderAndTree();
        RefreshRunningAgentsPanel();
        MountActiveCanvasView();

        // Background startup tasks: stale browser workspace cleanup, orphan explorer draft prune, skills enrollment, quota fetch
        _ = RunStartupMaintenanceAsync();

        // 1-second timer updating live elapsed agent durations & sidebar agent panel
        agentsTickTimerId = GtkUi.StartTimer(1000, () =>
        {
            if (disposed) return false;
            RefreshRunningAgentsPanel();
            return true;
        });

        // 5-minute periodic quota ring refresh
        usageRefreshTimerId = GtkUi.StartTimer(300_000, () =>
        {
            if (disposed) return false;
            _ = RefreshAllAgentUsagesAsync();
            return true;
        });
    }

    public void Present() => LinuxNative.tl_gtk_window_present(WindowHandle);

    // =========================================================================
    // THEME, PALETTE & RAIL HELPERS
    // =========================================================================

    public ThemePalette CurrentThemePalette() =>
        WorkspaceTheme.ForMode(state.Preferences.AppearanceMode);

    public TerminalPalette CurrentTerminalPalette() =>
        TerminalPalette.Create(
            state.Preferences.TerminalTheme,
            state.Preferences.EffectiveDark,
            state.Preferences.CustomColors);

    private string ThemeGlyph() =>
        state.Preferences.AppearanceMode switch
        {
            InterfaceAppearanceMode.Day => "☀",
            InterfaceAppearanceMode.Night => "☾",
            _ => CurrentThemePalette().IsNight ? "◐" : "◑"
        };

    private void ToggleDayNightOneClick()
    {
        var currentlyNight = CurrentThemePalette().IsNight;
        state.Preferences.AppearanceMode = currentlyNight
            ? InterfaceAppearanceMode.Day
            : InterfaceAppearanceMode.Night;
        MarkWorkspaceDirty();
        SyncAllThemesLive();
    }

    private void ShowThemeModeMenu(nint anchor, double x, double y)
    {
        var cur = state.Preferences.AppearanceMode;
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ($"{(cur == InterfaceAppearanceMode.System ? "● " : "   ")}System Automatic", () => SetAppearanceMode(InterfaceAppearanceMode.System), true),
            ($"{(cur == InterfaceAppearanceMode.Day ? "● " : "   ")}Day (Warm Paper)", () => SetAppearanceMode(InterfaceAppearanceMode.Day), true),
            ($"{(cur == InterfaceAppearanceMode.Night ? "● " : "   ")}Night (Carbon Obsidian)", () => SetAppearanceMode(InterfaceAppearanceMode.Night), true)
        };
        GtkUi.ShowMenu(anchor, items, x, y);
    }

    private void SetAppearanceMode(InterfaceAppearanceMode mode)
    {
        state.Preferences.AppearanceMode = mode;
        MarkWorkspaceDirty();
        SyncAllThemesLive();
    }

    public void SyncAllThemesLive()
    {
        var pal = CurrentThemePalette();
        GtkUi.ApplyMistralTheme(pal);
        LinuxNative.tl_gtk_button_set_label(themeToggleRailBtn, ThemeGlyph());

        RebuildRailMachineButtons();
        RebuildSidebarHeaderAndTree();
        RefreshRunningAgentsPanel(forceRebuild: true);

        foreach (var ring in usageRings.Values)
            LinuxNative.tl_gtk_widget_queue_draw(ring.Widget);

        foreach (var dock in sessionDocks.Values)
            dock.SyncTheme();

        foreach (var win in standaloneWindows)
            win.SyncTheme();

        kanbanView.RefreshTheme();
        softwareFactoryView.RefreshTheme();
        if (activeView == WorkspaceViewKind.Settings)
            settingsView.RefreshCurrentTab();
    }

    private void RebuildRailMachineButtons()
    {
        LinuxNative.tl_gtk_box_clear(railMachinesBox);

        var isProjects = activeView == WorkspaceViewKind.Projects;
        SetRailButtonActive(localRailBtn, isProjects && state.ActiveConnectionId is null);
        SetRailButtonActive(kanbanRailBtn, activeView == WorkspaceViewKind.Kanban);
        SetRailButtonActive(factoryRailBtn, activeView == WorkspaceViewKind.Factory);
        SetRailButtonActive(archivedRailBtn, activeView == WorkspaceViewKind.ArchivedProjects);
        SetRailButtonActive(settingsRailBtn, activeView == WorkspaceViewKind.Settings);

        for (var i = 0; i < state.Connections.Count; i++)
        {
            var conn = state.Connections[i];
            var captured = conn;
            var accentIdx = i % WorkspaceTheme.MachineAccents.Length;
            var monogram = WorkspaceTheme.Monogram(conn.Name);
            var isActiveMachine = isProjects && state.ActiveConnectionId == conn.Id;

            var css = isActiveMachine
                ? $"tl-rail-btn tl-machine-rail-active-{accentIdx}"
                : $"tl-rail-btn tl-machine-rail-{accentIdx}";

            var targetSpec = string.IsNullOrEmpty(conn.User) ? conn.Host : $"{conn.User}@{conn.Host}";
            var btn = GtkUi.Button(
                monogram,
                () =>
                {
                    SelectMachine(captured.Id);
                    SwitchView(WorkspaceViewKind.Projects);
                },
                tooltip: $"{conn.Name} ({targetSpec})",
                cssClass: css);

            GtkUi.AttachRightClick(btn, (x, y) => ShowRailContextMenu(btn, captured, x, y));
            LinuxNative.tl_gtk_box_append(railMachinesBox, btn);
        }
    }

    private static void SetRailButtonActive(nint btn, bool active)
    {
        if (active)
            LinuxNative.tl_gtk_widget_add_css_class(btn, "tl-rail-btn-active");
        else
            LinuxNative.tl_gtk_widget_remove_css_class(btn, "tl-rail-btn-active");
    }

    private void ShowRailContextMenu(nint anchor, SshConnection? conn, double x, double y)
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>();
        if (conn is null)
        {
            items.Add(("New Local Project…", () => { SelectMachine(null); _ = PromptCreateProjectAsync(null); }, true));
            items.Add(("Attach Local Folder…", () => { SelectMachine(null); _ = PromptAttachFolderAsync(null); }, true));
            items.Add(("New Local Terminal", () => { SelectMachine(null); _ = CreateAndSelectSessionInteractiveAsync(null, null, false); }, true));
            items.Add(("---", null, false));
            items.Add(("+ Add SSH Machine…", () =>
            {
                SwitchView(WorkspaceViewKind.Settings);
                settingsView.SelectTab(2);
                settingsView.ShowConnectionEditorModal(null);
            }, true));
        }
        else
        {
            items.Add(($"Switch to {conn.Name}", () => { SelectMachine(conn.Id); SwitchView(WorkspaceViewKind.Projects); }, true));
            items.Add(($"New Project on {conn.Name}…", () => { SelectMachine(conn.Id); _ = PromptCreateProjectAsync(null); }, true));
            items.Add(($"New Terminal on {conn.Name}", () => { SelectMachine(conn.Id); _ = CreateAndSelectSessionInteractiveAsync(null, null, false); }, true));
            items.Add(($"Open {conn.Name} Kanban", () =>
            {
                kanbanView.SelectMachine(conn.Id);
                SwitchView(WorkspaceViewKind.Kanban);
            }, true));
            items.Add(("---", null, false));
            items.Add(($"Edit {conn.Name}…", () =>
            {
                SwitchView(WorkspaceViewKind.Settings);
                settingsView.SelectTab(2);
                settingsView.ShowConnectionEditorModal(conn);
            }, true));
            items.Add(("+ Add SSH Machine…", () =>
            {
                SwitchView(WorkspaceViewKind.Settings);
                settingsView.SelectTab(2);
                settingsView.ShowConnectionEditorModal(null);
            }, true));
        }
        GtkUi.ShowMenu(anchor, items, x, y);
    }

    // =========================================================================
    // COLUMN 2 CANVAS REPARENTING & VIEW MOUNTING
    // =========================================================================

    private void ParkCanvasWidget(nint widget)
    {
        if (widget == 0) return;
        if (retainedCanvasWidgets.Add(widget))
            LinuxNative.tl_gtk_widget_retain(widget);
        LinuxNative.tl_gtk_widget_detach(widget);
        LinuxNative.tl_gtk_box_append(canvasOffscreenKeeper, widget);
    }

    private void AttachCanvasWidget(nint widget)
    {
        if (widget == 0) return;
        if (retainedCanvasWidgets.Add(widget))
            LinuxNative.tl_gtk_widget_retain(widget);
        LinuxNative.tl_gtk_widget_detach(widget);
        LinuxNative.tl_gtk_box_append(canvasActiveSlot, widget);
    }

    private void UnregisterCanvasWidget(nint widget)
    {
        if (widget == 0) return;
        LinuxNative.tl_gtk_widget_detach(widget);
        if (retainedCanvasWidgets.Remove(widget))
            LinuxNative.tl_gtk_widget_release(widget);
    }

    private void MountActiveCanvasView(bool focusTerminal = false)
    {
        if (disposed) return;

        // Park all views offscreen first so GTK4 never double-parents any widget
        foreach (var dock in sessionDocks.Values)
        {
            dock.SetVisibleInWindow(false);
            ParkCanvasWidget(dock.RootWidget);
        }
        kanbanView.SetVisible(false);
        softwareFactoryView.SetVisible(false);
        ParkCanvasWidget(kanbanView.RootWidget);
        ParkCanvasWidget(softwareFactoryView.RootWidget);
        ParkCanvasWidget(archivedProjectsView.RootWidget);
        ParkCanvasWidget(settingsView.RootWidget);
        ParkCanvasWidget(emptyWorkspaceView);
        LinuxNative.tl_gtk_box_clear(canvasActiveSlot);

        switch (activeView)
        {
            case WorkspaceViewKind.Kanban:
                AttachCanvasWidget(kanbanView.RootWidget);
                kanbanView.SetVisible(true);
                break;

            case WorkspaceViewKind.Factory:
                AttachCanvasWidget(softwareFactoryView.RootWidget);
                softwareFactoryView.SetVisible(true);
                break;

            case WorkspaceViewKind.ArchivedProjects:
                archivedProjectsView.Refresh();
                AttachCanvasWidget(archivedProjectsView.RootWidget);
                break;

            case WorkspaceViewKind.Settings:
                settingsView.RefreshCurrentTab();
                AttachCanvasWidget(settingsView.RootWidget);
                break;

            case WorkspaceViewKind.Projects:
            default:
            {
                var selected = GetSelectedScopedSession();
                if (selected is not null)
                {
                    var dock = EnsureSessionDock(selected);
                    AttachCanvasWidget(dock.RootWidget);
                    dock.SetVisibleInWindow(true, focusActive: focusTerminal);
                }
                else
                {
                    UpdateEmptyWorkspaceLabels();
                    AttachCanvasWidget(emptyWorkspaceView);
                }
                break;
            }
        }

        RebuildRailMachineButtons();
        LinuxNative.tl_gtk_window_set_title(WindowHandle, BuildWindowTitle());
    }

    private nint BuildEmptyWorkspaceView(out nint titleLbl, out nint subLbl)
    {
        var outer = GtkUi.Box(vertical: true, spacing: 12, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(outer, 1, 1);
        LinuxNative.tl_gtk_widget_set_align(outer, 3, 3);

        var card = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_size_request(card, 440, -1);
        LinuxNative.tl_gtk_widget_set_margins(card, 20, 20, 20, 20);

        titleLbl = GtkUi.Label("Workspace", cssClass: "tl-h2");
        subLbl = GtkUi.Label("", cssClass: "tl-muted", wrap: true);
        LinuxNative.tl_gtk_widget_set_visible(subLbl, 0);

        var actions = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("+ New Project…", () => _ = PromptCreateProjectAsync(null), cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Attach Folder…", () => _ = PromptAttachFolderAsync(null)));
        LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Open Terminal", () => _ = CreateAndSelectSessionInteractiveAsync(null, null, false)));

        LinuxNative.tl_gtk_box_append(card, titleLbl);
        LinuxNative.tl_gtk_box_append(card, subLbl);
        LinuxNative.tl_gtk_box_append(card, actions);
        LinuxNative.tl_gtk_box_append(outer, card);
        return outer;
    }

    private void UpdateEmptyWorkspaceLabels()
    {
        var machineName = ActiveMachineDisplayName();
        LinuxNative.tl_gtk_label_set_text(emptyTitleLabel, machineName);
    }

    private string BuildWindowTitle()
    {
        var appTitle = AppChannel.DisplayName;
        return activeView switch
        {
            WorkspaceViewKind.Kanban => $"Kanban — {appTitle}",
            WorkspaceViewKind.Factory => $"SoftwareFactory — {appTitle}",
            WorkspaceViewKind.ArchivedProjects => $"Archived Projects — {appTitle}",
            WorkspaceViewKind.Settings => $"Settings — {appTitle}",
            _ when GetSelectedScopedSession() is { } s => $"{(!string.IsNullOrWhiteSpace(s.Conversation) ? s.Conversation : s.Name)} — {appTitle}",
            _ => $"{ActiveMachineDisplayName()} — {appTitle}"
        };
    }

    // =========================================================================
    // GLOBAL KEYBOARD SHORTCUTS & STANDALONE TERMINAL WINDOW
    // =========================================================================

    private int OnWindowKeyPressed(nint userData, uint keyval, uint keycode, uint modState, int isRelease, nint utf8Ptr)
    {
        if (isRelease != 0 || disposed)
            return 0;

        var ctrl = (modState & (1u << 2)) != 0;
        var shift = (modState & (1u << 0)) != 0;
        var alt = (modState & (1u << 3)) != 0;

        // Ctrl+Alt+N -> Launch 820×488 StandaloneTerminalWindow
        if (ctrl && alt && !shift && keyval is 'n' or 'N')
        {
            OpenStandaloneTerminalWindow();
            return 1;
        }

        // Ctrl+B -> Toggle Project Sidebar
        if (ctrl && !shift && !alt && keyval is 'b' or 'B')
        {
            ToggleSidebar();
            return 1;
        }

        // Ctrl+, -> Open Settings
        if (ctrl && !shift && !alt && keyval == ',')
        {
            SwitchView(WorkspaceViewKind.Settings);
            return 1;
        }

        // Ctrl+Shift+K -> Kanban Board
        if (ctrl && shift && !alt && keyval is 'k' or 'K')
        {
            SwitchView(WorkspaceViewKind.Kanban);
            return 1;
        }

        // Ctrl+Shift+F -> SoftwareFactory Hub
        if (ctrl && shift && !alt && keyval is 'f' or 'F')
        {
            SwitchView(WorkspaceViewKind.Factory);
            return 1;
        }

        // Ctrl+1..9 -> Jump to Running Agent 1..9
        if (ctrl && !shift && !alt && keyval is >= '1' and <= '9')
        {
            var number = (int)(keyval - '0');
            if (JumpToAgentShortcut(number))
                return 1;
        }

        // Ctrl+T / Ctrl+Shift+T inside Projects view
        if (activeView == WorkspaceViewKind.Projects && ctrl && !alt && keyval is 't' or 'T')
        {
            if (GetSelectedScopedSession() is { } session)
            {
                var dock = EnsureSessionDock(session);
                if (shift)
                    dock.OpenChatableTab();
                else
                    dock.OpenTerminalTab();
                return 1;
            }
        }

        // Delegate view-specific shortcuts (Ctrl+S, Ctrl+F, Ctrl+W, Ctrl+R, Alt+Up/Down, N on Kanban)
        if (activeView == WorkspaceViewKind.Kanban && kanbanView.HandleKey(keyval, ctrl, shift, alt))
            return 1;

        if (activeView == WorkspaceViewKind.Projects &&
            GetSelectedScopedSession() is { } activeSession &&
            sessionDocks.TryGetValue(activeSession.Id, out var activeDock) &&
            activeDock.HandleFocusedViewShortcut(keyval, ctrl, shift, alt))
        {
            return 1;
        }

        return 0;
    }

    public void OpenStandaloneTerminalWindow(string? initialDirectory = null)
    {
        var startDir = initialDirectory;
        if (string.IsNullOrWhiteSpace(startDir))
        {
            var curSession = GetSelectedScopedSession();
            if (curSession is not null && curSession.Location.Kind == HostKind.Local &&
                sessionDocks.TryGetValue(curSession.Id, out var dock))
            {
                startDir = dock.FocusedWorkingDirectory();
            }
            else
            {
                startDir = ExecutionLocation.Home.Directory;
            }
        }

        var win = new StandaloneTerminalWindow(
            startDir,
            terminalHost,
            closed => standaloneWindows.Remove(closed));
        standaloneWindows.Add(win);
        win.Present();
    }

    // =========================================================================
    // STARTUP MAINTENANCE, QUOTA RINGS & WINDOW SCREENSHOT CAPTURE
    // =========================================================================

    private async Task RunStartupMaintenanceAsync()
    {
        try
        {
            BrowserAgentLaunch.CleanupStale(store.DirectoryPath);
            ExplorerRecovery.PruneOrphanedSessions(store.DirectoryPath, state.Sessions.Select(s => s.Id).ToHashSet());
        }
        catch { /* Non-fatal cleanup */ }

        try
        {
            await skillInstaller.EnrollAsync(ExecutionLocation.Home).ConfigureAwait(false);
        }
        catch { /* Non-fatal skill enrollment */ }

        await RefreshAllAgentUsagesAsync().ConfigureAwait(false);
    }

    private async Task RefreshAllAgentUsagesAsync()
    {
        GtkUi.Dispatch(() =>
        {
            foreach (var ring in usageRings.Values)
                ring.SetLoading(true);
        });

        try
        {
            var snapshots = await usageService.QueryAllAsync().ConfigureAwait(false);
            var map = snapshots.ToDictionary(s => s.Agent);
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                foreach (var (kind, ring) in usageRings)
                    ring.Update(map.GetValueOrDefault(kind));
            });
        }
        catch
        {
            GtkUi.Dispatch(() =>
            {
                foreach (var ring in usageRings.Values)
                    ring.SetLoading(false);
            });
        }
    }

    private async Task RefreshAgentUsageAsync(SessionAgentKind agent)
    {
        if (usageRings.TryGetValue(agent, out var ring))
            ring.SetLoading(true);

        try
        {
            var snap = await usageService.QueryAsync(agent).ConfigureAwait(false);
            GtkUi.Dispatch(() =>
            {
                if (!disposed && usageRings.TryGetValue(agent, out var r))
                    r.Update(snap);
            });
        }
        catch
        {
            GtkUi.Dispatch(() =>
            {
                if (!disposed && usageRings.TryGetValue(agent, out var r))
                    r.SetLoading(false);
            });
        }
    }

    /// <summary>
    /// Captures a live GTK4 PNG snapshot of the entire <see cref="MainWindow"/> for automated visual verification.
    /// </summary>
    public bool CaptureWindowPng(string outputPath)
    {
        if (disposed || WindowHandle == 0 || string.IsNullOrWhiteSpace(outputPath))
            return false;

        try
        {
            var png = GtkUi.SnapshotPng(WindowHandle);
            if (png is null || png.Length == 0)
                return false;

            var full = Path.GetFullPath(AppChannel.ExpandHome(outputPath));
            if (Path.GetDirectoryName(full) is { Length: > 0 } dir)
                Directory.CreateDirectory(dir);
            File.WriteAllBytes(full, png);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public void MaybeCaptureAutoScreenshot(string tag)
    {
        var dir = Environment.GetEnvironmentVariable("TERMIABLE_SCREENSHOT_DIR")
                  ?? Environment.GetEnvironmentVariable("TERMIABLE_SCREENSHOT_ON_VIEW_DIR");
        if (string.IsNullOrWhiteSpace(dir))
            return;

        // Defer 80ms on the GTK main loop so the newly mounted view finishes layout & paint before snapshotting
        var safeTag = string.Concat(tag.Select(ch => char.IsLetterOrDigit(ch) || ch is '-' or '_' ? ch : '_'));
        uint shotTimer = 0;
        shotTimer = GtkUi.StartTimer(80, () =>
        {
            shotTimer = 0;
            if (!disposed)
            {
                CaptureWindowPng(Path.Combine(dir, $"{safeTag}.png"));
                CaptureWindowPng(Path.Combine(dir, "latest.png"));
            }
            return false;
        });
        _ = shotTimer;
    }

    // =========================================================================
    // PERSISTENCE & CLEAN SHUTDOWN
    // =========================================================================

    public void MarkWorkspaceDirty()
    {
        if (disposed) return;
        if (saveDebounceTimerId != 0)
            return;

        saveDebounceTimerId = GtkUi.StartTimer(350, () =>
        {
            saveDebounceTimerId = 0;
            if (!disposed)
            {
                try { store.Save(state); }
                catch (Exception ex) { Console.Error.WriteLine($"[Termiable] Workspace save error: {ex.Message}"); }
            }
            return false;
        });
    }

    public void RequestGracefulShutdown()
    {
        if (shuttingDown || disposed) return;
        shuttingDown = true;
        _ = ShutdownAndQuitAsync();
    }

    private async Task ShutdownAndQuitAsync()
    {
        try
        {
            await browserProfile.FlushSessionAsync().ConfigureAwait(false);
        }
        catch { }

        GtkUi.Dispatch(() =>
        {
            Dispose();
            LinuxNative.tl_gtk_main_quit();
        });
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;

        GtkUi.StopTimer(ref saveDebounceTimerId);
        GtkUi.StopTimer(ref agentsTickTimerId);
        GtkUi.StopTimer(ref usageRefreshTimerId);

        try { store.Save(state); } catch { }

        foreach (var win in standaloneWindows.ToArray())
            win.Dispose();
        standaloneWindows.Clear();

        foreach (var dock in sessionDocks.Values)
        {
            dock.Dispose();
            UnregisterCanvasWidget(dock.RootWidget);
        }
        sessionDocks.Clear();

        kanbanView.Dispose();
        UnregisterCanvasWidget(kanbanView.RootWidget);
        softwareFactoryView.Dispose();
        UnregisterCanvasWidget(softwareFactoryView.RootWidget);
        UnregisterCanvasWidget(archivedProjectsView.RootWidget);
        UnregisterCanvasWidget(settingsView.RootWidget);
        UnregisterCanvasWidget(emptyWorkspaceView);
        localKanbanStore.Dispose();
        reconnectMonitor.Dispose();
        controlServer.Dispose();
        if (WindowHandle != 0)
        {
            try { LinuxNative.tl_gtk_window_destroy(WindowHandle); } catch { }
        }
    }
}
